-- A BATCH IS ONE ORDER FOR A WINDOW, AND A STREAMED ORDER MAY HAVE ONE BILL-TO
--
-- Three settings the roaster chooses per connected store, and the parked state
-- batching needs.
--
-- 1. bill_to_customer_id. A Shopify storefront may sell to the public (every
--    order its own buyer) or be one wholesale account's ordering page. MCR's
--    Beans World store is the second: every order belongs to ONE STRATA
--    customer, and matching the buyer's email would mint a customer per
--    checkout. Null keeps today's behaviour -- match on email, create when
--    nothing matches -- so this is opt-in.
--
--    Deliberately NOT a foreign key to customers. `on delete set null` would
--    flip a batching store back to minting a customer per checkout the moment
--    somebody deleted that customer, silently; `on delete restrict` would make
--    an unrelated screen fail with a 23503. Instead the setting is checked when
--    it is SAVED, and a streamed order whose bill-to no longer resolves parks
--    as failed saying so, where the roaster can see it.
--
-- 2. batch_enabled + batch_weekdays. Off by default. On, every streamed order
--    parks as 'awaiting_batch' and the orders of one window arrive as a single
--    STRATA order on each weekday chosen -- once a week is one day, twice a
--    week is two. 0 = Sunday, matching both Postgres `extract(dow)` and JS
--    `getDay()`, so no code has to translate between them.
--
-- 3. last_batched_on. The idempotency key, and the only reason a 5-minute cron
--    can build a once-a-day batch: the tenant-local date the last batch was
--    built for this connection. Without it the cron on a batch day would build
--    288 batches.
--
-- No new permission key: these are columns on shopify_connections, whose
-- UPDATE policy already requires config.shopify (and 20261209000002 is what
-- makes every role that could import data hold it).

begin;

-- 🔴 THE SAME 5s CEILING MIGRATION 1 AND THE PREVIOUS SEVEN RELEASES SET.
-- The four ADD COLUMNs and both ADD CONSTRAINT CHECKs below take
-- AccessExclusiveLock on public.shopify_connections. Without a ceiling, a
-- release landing while any transaction holds a conflicting lock queues behind
-- it unbounded, and `authenticator` gives up at 8s -- the app fails, not the
-- migration. `set local` lasts to commit and no further.
-- [[gotcha_a_lock_timeout_bounds_the_wait_not_the_hold]]
set local lock_timeout = '5s';

alter table public.shopify_connections
  add column if not exists bill_to_customer_id text,
  add column if not exists batch_enabled       boolean  not null default false,
  add column if not exists batch_weekdays      smallint[] not null default '{}'::smallint[],
  add column if not exists last_batched_on     date;

comment on column public.shopify_connections.bill_to_customer_id is
  'The ONE STRATA customer every order from this store is billed to. Null means '
  'match the buyer by email and create a customer when none matches. Checked on '
  'save; a streamed order whose bill-to no longer resolves parks as failed.';

comment on column public.shopify_connections.batch_weekdays is
  'Weekdays a batch is built, 0 = Sunday. Empty unless batch_enabled.';

comment on column public.shopify_connections.last_batched_on is
  'Tenant-local date of the last batch built for this connection. The cron runs '
  'every 5 minutes; this is what makes a batch day produce ONE batch.';

-- A weekday outside 0..6 would simply never fire, which reads as "batching is
-- broken" with nothing to see. Refuse it at the column instead.
do $$
begin
  if not exists (
    select 1 from pg_constraint
     where conrelid = 'public.shopify_connections'::regclass
       and conname  = 'shopify_connections_batch_weekdays_range'
  ) then
    alter table public.shopify_connections
      add constraint shopify_connections_batch_weekdays_range
      check (batch_weekdays <@ array[0,1,2,3,4,5,6]::smallint[]);
  end if;
end $$;

-- Batching on with no day chosen parks every order for ever and says nothing.
do $$
begin
  if not exists (
    select 1 from pg_constraint
     where conrelid = 'public.shopify_connections'::regclass
       and conname  = 'shopify_connections_batch_needs_a_day'
  ) then
    alter table public.shopify_connections
      add constraint shopify_connections_batch_needs_a_day
      check (not batch_enabled or coalesce(array_length(batch_weekdays, 1), 0) >= 1);
  end if;
end $$;

-- The parked state. Swapped rather than edited into 20261209000001, so this
-- lands the same way whether or not that file has already been applied.
alter table public.shopify_order_events
  drop constraint if exists shopify_order_events_state_check;

alter table public.shopify_order_events
  add constraint shopify_order_events_state_check
  check (state in ('queued',                -- not looked at yet
                   'done',                  -- an order exists for it
                   'needs_mapping',          -- no variant on it maps to a product
                   'awaiting_acceptance',    -- the connection has auto_accept off
                   'awaiting_create',        -- an update that overtook its create
                   'awaiting_batch',         -- held for this store's next batch day
                   'unknown_shop',           -- no active connection claims the domain
                   'failed',                 -- the drain raised; state_reason says what
                   'abandoned'));            -- retried to the cap and gave up; terminal

-- The batch builder's own read: everything held for one store, oldest first.
create index if not exists shopify_order_events_awaiting_batch_idx
    on public.shopify_order_events (facility_id, received_at)
    where state = 'awaiting_batch';

-- ── Verify ────────────────────────────────────────────────────────────────────
-- Each assertion has a CONTROL that must hold for it to mean anything: a check
-- that can only pass proves nothing about this migration.
--
-- 🔴 WHY THE CONNECTION CHECKS ARE NOT PROVED BY INSERTING A ROW.
-- shopify_connections carries FKs to companies and facilities and a UNIQUE on
-- facility_id, so a made-up row is refused with 23503 before any CHECK is
-- reached -- a test that errors for the wrong reason and reads as a pass. A
-- real tenant's row would collide on the unique, and minting a company plus a
-- facility fires their triggers. So a CHECK is proved the way a CHECK is
-- defined: the constraint is attached and validated, its definition is the
-- predicate, and the predicate itself is evaluated for the case it must refuse
-- AND the case it must admit. shopify_order_events has neither FKs nor a
-- guard, so its states are proved by inserting them.
do $$
declare
  n       integer;
  txt     text;
  def     text;
  expr    text;
  verdict boolean;
  st      text;
begin
  -- 1. the columns exist, with the defaults that make batching opt-in.
  select count(*) into n
    from information_schema.columns
   where table_schema = 'public' and table_name = 'shopify_connections'
     and column_name in ('bill_to_customer_id', 'batch_enabled', 'batch_weekdays', 'last_batched_on');
  if n <> 4 then
    raise exception 'expected 4 new columns on shopify_connections, found %', n;
  end if;

  select is_nullable into txt
    from information_schema.columns
   where table_schema = 'public' and table_name = 'shopify_connections'
     and column_name = 'bill_to_customer_id';
  if txt <> 'YES' then
    raise exception 'bill_to_customer_id must be nullable: null is how a store keeps matching by email';
  end if;

  select column_default into txt
    from information_schema.columns
   where table_schema = 'public' and table_name = 'shopify_connections'
     and column_name = 'batch_enabled';
  if txt is null or position('false' in txt) = 0 then
    raise exception 'batch_enabled must default to false; batching is opt-in. default is %', coalesce(txt, '(none)');
  end if;

  -- CONTROL: a column this migration did not add is still where it was, so the
  -- reads above are hitting the table this migration touched.
  if not exists (
    select 1 from information_schema.columns
     where table_schema = 'public' and table_name = 'shopify_connections'
       and column_name = 'auto_accept' and is_nullable = 'NO'
  ) then
    raise exception 'control failed: auto_accept is not a NOT NULL column on shopify_connections, so this is not the table under test';
  end if;

  -- 2. batching on with no day chosen is refused -- by the predicate THE TABLE
  --    HOLDS. The constraint's text is read back from the catalog and executed
  --    against the row it must refuse, then against the rows it must admit. A
  --    hand-typed copy of the predicate proves the copy and not the table
  --    [[gotcha_a_hand_written_fixture_validates_the_assumption]], and an
  --    insert cannot prove it here because a made-up row dies on the company
  --    FK before any check is reached.
  select pg_get_constraintdef(oid) into def
    from pg_constraint
   where conrelid = 'public.shopify_connections'::regclass
     and conname  = 'shopify_connections_batch_needs_a_day'
     and contype  = 'c'
     and convalidated;
  if def is null then
    raise exception 'shopify_connections_batch_needs_a_day is missing, or was added NOT VALID';
  end if;
  if def not like 'CHECK (%' then
    raise exception 'shopify_connections_batch_needs_a_day is not a CHECK: %', def;
  end if;
  expr := substr(def, 7);
  execute format('select %s from (select true as batch_enabled, %L::smallint[] as batch_weekdays) as r', expr, '{}')
     into verdict;
  if verdict is distinct from false then
    raise exception 'the batch_needs_a_day predicate the table holds admits batching with no weekday: %', def;
  end if;
  -- CONTROL: the same text admits batching WITH a day, so the refusal above
  -- came from the empty array and not from a predicate that refuses everything.
  execute format('select %s from (select true as batch_enabled, %L::smallint[] as batch_weekdays) as r', expr, '{1}')
     into verdict;
  if verdict is distinct from true then
    raise exception 'control failed: the batch_needs_a_day predicate the table holds refuses a legal weekday too: %', def;
  end if;
  -- CONTROL: batching OFF with no day is admitted; that is what makes the
  -- feature opt-in rather than a required field.
  execute format('select %s from (select false as batch_enabled, %L::smallint[] as batch_weekdays) as r', expr, '{}')
     into verdict;
  if verdict is distinct from true then
    raise exception 'control failed: the batch_needs_a_day predicate the table holds refuses a row with batching off: %', def;
  end if;

  -- 3. a weekday outside 0..6 is refused, proved the same way.
  select pg_get_constraintdef(oid) into def
    from pg_constraint
   where conrelid = 'public.shopify_connections'::regclass
     and conname  = 'shopify_connections_batch_weekdays_range'
     and contype  = 'c'
     and convalidated;
  if def is null then
    raise exception 'shopify_connections_batch_weekdays_range is missing, or was added NOT VALID';
  end if;
  if def not like 'CHECK (%' then
    raise exception 'shopify_connections_batch_weekdays_range is not a CHECK: %', def;
  end if;
  expr := substr(def, 7);
  execute format('select %s from (select true as batch_enabled, %L::smallint[] as batch_weekdays) as r', expr, '{7}')
     into verdict;
  if verdict is distinct from false then
    raise exception 'the weekday range predicate the table holds admits 7: %', def;
  end if;
  -- CONTROL: both ends of the legal range pass.
  execute format('select %s from (select true as batch_enabled, %L::smallint[] as batch_weekdays) as r', expr, '{0,6}')
     into verdict;
  if verdict is distinct from true then
    raise exception 'control failed: the weekday range predicate the table holds refuses 0 and 6: %', def;
  end if;

  -- 4. awaiting_batch is a legal state AND every state the drain already
  --    writes still is. Proved by inserting each one: a check holding only
  --    awaiting_batch would satisfy a substring test and park everything.
  foreach st in array array['queued','done','needs_mapping','awaiting_acceptance',
                            'awaiting_create','awaiting_batch','unknown_shop',
                            'failed','abandoned']
  loop
    begin
      insert into public.shopify_order_events (shop_domain, webhook_id, topic, payload, state)
      values ('__verify__.myshopify.com', '__verify__-' || st, 'orders/create', '{}'::jsonb, st);
    exception
      when check_violation then
        raise exception 'the state swap dropped %, which the drain writes', st;
    end;
  end loop;

  -- CONTROL: a state that was never legal is still refused, so the nine inserts
  -- above were admitted by the constraint rather than by its absence.
  begin
    insert into public.shopify_order_events (shop_domain, webhook_id, topic, payload, state)
    values ('__verify__.myshopify.com', '__verify__-nonsense', 'orders/create', '{}'::jsonb, 'not_a_state');
    raise exception 'control failed: an unknown state was accepted, so the state check is not enforcing anything';
  exception
    when check_violation then null;   -- what must happen
  end;

  delete from public.shopify_order_events where shop_domain = '__verify__.myshopify.com';
  select count(*) into n
    from public.shopify_order_events where shop_domain = '__verify__.myshopify.com';
  if n <> 0 then
    raise exception 'the % verify event rows could not be removed', n;
  end if;

  -- 5. the key these columns are written under exists and is gated. Without it
  --    the settings screen saves nothing and says nothing: an unknown key is
  --    denied silently.
  if not exists (select 1 from public.permissions where permission_id = 'config.shopify') then
    raise exception 'config.shopify is not a permission; the settings screen would deny silently';
  end if;
  select count(*) into n
    from public.plan_permissions
   where permission_id = 'config.shopify' and granted = true;
  if n = 0 then
    raise exception 'config.shopify is granted to no plan, so no tenant can reach these settings';
  end if;
  -- CONTROL: plan_permissions is populated at all, so the count above is
  -- reading rows and not an empty table.
  select count(*) into n from public.plan_permissions where granted = true;
  if n = 0 then
    raise exception 'control failed: plan_permissions holds no granted rows, so the check above is vacuous';
  end if;
end $$;

commit;
