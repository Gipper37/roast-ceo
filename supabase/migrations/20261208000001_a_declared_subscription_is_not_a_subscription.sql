-- A DECLARED SUBSCRIPTION IS NOT A SUBSCRIPTION
--
-- Three columns so the app can record whether a roaster's store is actually
-- delivering its orders to us, and re-assert it when it is not.
--
-- 🔴 WHY THIS IS NEEDED AT ALL, WHICH IS THE WHOLE POINT OF THE RELEASE. The
-- order stream was declared only in shopify.app.toml, as an app-specific Events
-- subscription. Shopify is explicit that those can be declared nowhere else and
-- reach installed shops only on `shopify app deploy`, run against the app named
-- by that file's client_id -- STRATA's own app, in STRATA's organization. But
-- the shipped flow has the ROASTER create the app, in the ROASTER's own Dev
-- Dashboard, in the ROASTER's organization (app_kind 'merchant_org'). STRATA
-- cannot deploy into it.
--
-- So nothing subscribed any tenant to anything. A roaster could finish all six
-- setup steps, see the green Connected pill -- which only ever proved a token
-- could be minted -- and have the feed deliver nothing, for ever, with
-- shopify_order_events empty and the 5-minute cron reporting considered: 0.
-- There was no error to find, because no request was ever made.
--
-- The app now creates the subscriptions itself through the Admin API
-- (lib/shopify/webhookSubscriptions.ts). The trade that makes, stated plainly:
-- Shopify removes an API-created subscription after eight consecutive delivery
-- failures in four hours, where a TOML one cannot be removed. order_feed_* is
-- what makes that survivable -- the cron re-asserts a stale or broken feed, and
-- the setup card reports what is live rather than what was attempted.
--
-- WHY ON shopify_app_credentials AND NOT shopify_connections. Same reason the
-- secrets are there: shopify_connections took the prod default ACL and
-- `authenticated` holds table-level SELECT on it. order_feed_error can quote
-- Shopify's own refusal, which names scopes and endpoints, and
-- order_feed_topics says exactly which parts of a tenant's feed are down.
-- Neither belongs in the browser. shopify_app_credentials is revoked from
-- public, anon and authenticated, and is read by the server only.
--
-- No new permission key: these columns are written by the server through
-- createAdminClient() on paths already gated by config.shopify (the setup
-- action) or by CRON_SECRET (the cron). A key that no policy consults would be
-- a key that lies.

begin;

-- 🔴 THE SAME 5s CEILING THE PREVIOUS NINE RELEASES SET. Three ADD COLUMNs take
-- AccessExclusiveLock on public.shopify_app_credentials. The table is small and
-- these are all metadata-only in PG 11+, but the LOCK is the hazard, not the
-- rewrite: without a ceiling a release landing while any transaction holds a
-- conflicting lock queues behind it and every later reader queues behind the
-- queued DDL, which is how `authenticator` reaches its 8s timeout and the whole
-- tenant 503s. [[gotcha_a_lock_timeout_bounds_the_wait_not_the_hold]]
set local lock_timeout = '5s';

alter table public.shopify_app_credentials
  add column if not exists order_feed_topics     text[],
  add column if not exists order_feed_checked_at timestamp with time zone,
  add column if not exists order_feed_error      text;

comment on column public.shopify_app_credentials.order_feed_topics is
  'The Shopify webhook topics CONFIRMED live for this store by a read taken '
  'after the subscribe call -- never the list we tried to create. Null means '
  'never asserted; an empty array means asserted and nothing is subscribed, '
  'which is a dead feed and not the same thing. [[feedback_a_filter_is_not_a_verdict]]';

comment on column public.shopify_app_credentials.order_feed_checked_at is
  'When the app last asked Shopify what this store is subscribed to. The cron '
  'uses it to re-assert a stale feed, which is the answer to Shopify deleting '
  'an API-created subscription after eight consecutive failures in four hours. '
  'Null means never asked.';

comment on column public.shopify_app_credentials.order_feed_error is
  'Shopify''s own last refusal, verbatim, or null when the feed is whole. Kept '
  'on this table rather than shopify_connections because it can name scopes '
  'and endpoints and `authenticated` can SELECT that table.';

-- ─────────────────────────────────────────────────────────────────────────────
-- Verify. Every assertion has a control that would fail if it graded nothing.
-- ─────────────────────────────────────────────────────────────────────────────
do $$
declare
  n int;
  v_type text;
begin
  -- 1. the three columns exist, with the types the app writes.
  select count(*) into n
    from information_schema.columns
   where table_schema = 'public'
     and table_name = 'shopify_app_credentials'
     and column_name in ('order_feed_topics', 'order_feed_checked_at', 'order_feed_error');
  if n <> 3 then
    raise exception 'expected 3 order_feed_* columns on shopify_app_credentials, found %', n;
  end if;

  select data_type into v_type
    from information_schema.columns
   where table_schema = 'public' and table_name = 'shopify_app_credentials'
     and column_name = 'order_feed_topics';
  if v_type <> 'ARRAY' then
    raise exception 'order_feed_topics must be an array so a partial feed can be recorded per topic, found %', v_type;
  end if;

  select data_type into v_type
    from information_schema.columns
   where table_schema = 'public' and table_name = 'shopify_app_credentials'
     and column_name = 'order_feed_checked_at';
  if v_type <> 'timestamp with time zone' then
    raise exception 'order_feed_checked_at must be timestamptz or the cron''s staleness test is wrong by a timezone, found %', v_type;
  end if;

  -- 2. 🔴 THE NEW COLUMNS ARE NOT REACHABLE BY A TENANT ROLE.
  --
  -- A new column does NOT inherit a column-level privilege, but it DOES inherit
  -- the table-level one -- so the thing to prove is that no table-level grant
  -- exists to inherit. [[gotcha_a_new_column_inherits_no_column_privilege]]
  select count(*) into n
    from (
      select r.rolname, c.column_name, p.priv
        from (values ('authenticated'), ('anon')) r(rolname)
        cross join (values ('order_feed_topics'), ('order_feed_checked_at'), ('order_feed_error')) c(column_name)
        cross join (values ('select'), ('insert'), ('update'), ('references')) p(priv)
       where has_column_privilege(r.rolname, 'public.shopify_app_credentials', c.column_name, p.priv)
    ) leaks;
  if n <> 0 then
    raise exception '% tenant-role privileges reach the new order_feed_* columns; Shopify''s refusal text would be readable in the browser', n;
  end if;

  -- CONTROL on that zero. has_column_privilege must be capable of returning
  -- true in this transaction, or "0 leaks" is a probe that matches nothing
  -- [[gotcha_a_regex_probe_with_backslash_b_matches_nothing]]. authenticated
  -- holds table-level SELECT on shopify_connections, which is the very reason
  -- these columns are not there.
  if not has_column_privilege('authenticated', 'public.shopify_connections', 'shop_domain', 'select') then
    raise exception 'control failed: authenticated cannot select shopify_connections.shop_domain, so the 0-leak count above proves nothing';
  end if;

  -- 3. the table is still RLS-enabled with no policy, which is what makes the
  --    admin client the only reader even if a grant is ever added by accident.
  if not exists (
    select 1 from pg_class
     where oid = 'public.shopify_app_credentials'::regclass and relrowsecurity
  ) then
    raise exception 'row level security is off on shopify_app_credentials';
  end if;
  select count(*) into n from pg_policies
   where schemaname = 'public' and tablename = 'shopify_app_credentials';
  if n <> 0 then
    raise exception 'shopify_app_credentials has % policies; it is meant to have none', n;
  end if;

  -- 4. the columns actually accept what the app writes. An ALTER that succeeds
  --    is not proof the write will: order_feed_topics takes a text[] of topic
  --    names, and a verify that never writes one has graded the catalogue, not
  --    the column. [[gotcha_a_hand_written_fixture_validates_the_assumption]]
  --
  --    🔴 WRITTEN TO A COPY, AND THE FIRST REHEARSAL IS WHY. The first draft of
  --    this block inserted a '__verify__' row into shopify_connections the way
  --    20261207000003's does. shopify_order_events has no FK by design, so that
  --    one gets away with it; shopify_connections.company_id FKs companies, so
  --    this one raised 23503 and ROLLED BACK THE WHOLE RELEASE. A verify block
  --    may not depend on tenant data existing, and it may not mint a tenant to
  --    get some. [[gotcha_a_verify_block_that_can_only_raise]]
  --
  --    `LIKE ... INCLUDING ALL` is the way out, and it is not a hand-typed
  --    fixture: Postgres derives it from the real definition. Measured on the
  --    rehearsal database -- 12 columns, both CHECK constraints and the primary
  --    key copied, ZERO foreign keys. So this grades the real column types and
  --    the real constraints, parentless.
  create temp table order_feed_probe
    (like public.shopify_app_credentials including all) on commit drop;

  -- CONTROL on the copy: if LIKE ever starts copying the FK, this block would
  -- fail for the original reason and the control says which.
  select count(*) into n
    from pg_constraint where conrelid = 'order_feed_probe'::regclass and contype = 'f';
  if n <> 0 then
    raise exception 'control failed: the probe copied % foreign keys, so it cannot be written parentless', n;
  end if;
  select count(*) into n
    from pg_constraint where conrelid = 'order_feed_probe'::regclass and contype = 'c';
  if n < 2 then
    raise exception 'control failed: the probe copied % check constraints, so it is not the real definition', n;
  end if;

  insert into order_feed_probe
    (connection_id, company_id, app_kind, client_id, client_secret,
     order_feed_topics, order_feed_checked_at, order_feed_error)
  values (gen_random_uuid(), '__verify__', 'merchant_org', '__verify__', '__verify__',
          array['ORDERS_CREATE', 'ORDERS_UPDATED', 'ORDERS_CANCELLED', 'ORDERS_DELETE'],
          now(), null);

  select array_length(order_feed_topics, 1) into n from order_feed_probe;
  if n is distinct from 4 then
    raise exception 'order_feed_topics did not hold the 4 topics written to it, read back %', n;
  end if;

  -- A partial feed is recordable, which is the state the cron has to be able to
  -- write: subscribed to some topics, with Shopify's reason for the rest.
  update order_feed_probe
     set order_feed_topics = array['ORDERS_CREATE'],
         order_feed_error  = 'ORDERS_DELETE: Address for this topic has already been taken';
  select array_length(order_feed_topics, 1) into n
    from order_feed_probe where order_feed_error is not null;
  if n is distinct from 1 then
    raise exception 'a partial order feed could not be recorded, read back %', n;
  end if;

  -- An empty array must be distinguishable from null: "asserted, nothing
  -- subscribed" is a dead feed, "never asserted" is a store nobody has set up.
  -- 🔴 array_length of an empty array is NULL, not 0, which is exactly how the
  -- two states get confused in a reader; the test is `is not null` on the
  -- COLUMN, never on its length.
  update order_feed_probe set order_feed_topics = array[]::text[];
  select count(*) into n
    from order_feed_probe
   where order_feed_topics is not null and array_length(order_feed_topics, 1) is null;
  if n <> 1 then
    raise exception 'an empty order_feed_topics is not distinguishable from null, so a dead feed reads as an unconfigured one';
  end if;

  -- And the other direction: a null column is NOT reported as an empty feed.
  update order_feed_probe set order_feed_topics = null;
  select count(*) into n from order_feed_probe where order_feed_topics is not null;
  if n <> 0 then
    raise exception 'control failed: a null order_feed_topics still reads as set';
  end if;

  raise notice 'order_feed_topics/checked_at/error added to shopify_app_credentials: types asserted from information_schema; a full feed, a partial feed, an empty-not-null feed and a null feed all proved writable and readable back on a LIKE INCLUDING ALL copy (0 FKs, 2 CHECKs copied -- both asserted, because a verify block may not mint a tenant to get a parent row); no tenant-role privilege reaches any of the three columns (control: authenticated CAN still select shopify_connections.shop_domain); RLS on with 0 policies';
end $$;

commit;
