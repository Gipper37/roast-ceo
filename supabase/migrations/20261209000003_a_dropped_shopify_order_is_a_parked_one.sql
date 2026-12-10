-- a dropped Shopify order is a parked one
--
-- 🔴 RENUMBERED 2026-12-09: this file was 20261207000001 until then. STAGING RAN IT
-- UNDER THAT NUMBER on 2026-12-08 (a workflow_dispatch of db-push-staging at
-- 07:28Z, commit 354c489, this file alone), and main then took that number for
-- the tombstone of the money-views migration staging had skipped because of it.
-- So on staging this version is NEW while both tables ALREADY EXIST, and on prod
-- neither is true. Hence `if not exists` on every create below, and a verify
-- block that reads both tables' columns out of the catalog instead of trusting
-- the create: a `create table if not exists` that skipped a drifted table would
-- otherwise pass in silence. The DDL is unchanged since 354c489 (this header,
-- the verify block and column comments are all that moved), so the skip is a
-- true no-op on staging; the assertion is what proves it on the day.
--
-- THE HOLE. app/api/shopify/webhook/route.ts acknowledges every delivery with
-- {ok:true} and then returns early on three separate conditions, keeping
-- nothing:
--
--   * `if (!conn.auto_accept) return`  -- and auto_accept DEFAULTS FALSE, so a
--     roaster who has just connected their store discards every order that
--     arrives until somebody finds the toggle.
--   * `if (mappedItems.length === 0) return`  -- an order whose variants are not
--     mapped yet is dropped WHOLE. The orders that land while the roaster is
--     still doing the mapping are gone, and mapping the variant afterwards does
--     not bring them back: there is no queue and no re-drive.
--   * handleOrderUpdated's `if (!existing) return`  -- Shopify does not
--     guarantee ordering ("it's possible that a products/update webhook might be
--     delivered before a products/create webhook"), so an update that overtakes
--     its own create is discarded too.
--
-- All three answer 200, so Shopify never retries, and because the route returns
-- a value rather than throwing, nothing reaches /dev/errors either
-- ([[gotcha_a_returned_ok_false_never_reaches_dev_errors]]). The roaster's order
-- is simply not there, and no screen in the app can say why.
--
-- WHAT THIS MIGRATION DOES. It gives the webhook somewhere to put a delivery
-- before it decides anything, so the route can do what Shopify asks of it --
-- "Respond with a 200 OK quickly ... Shopify has a one-second connection
-- timeout and a five-second timeout for the entire request" -- and leave the
-- deciding to a drain that is allowed to take its time. A delivery it cannot act
-- on yet is PARKED with the reason, not dropped, and three of the four reasons
-- are recoverable by the drain alone once the tenant's data catches up.
--
-- WHY A `state` AND NOT payment_webhook_events' `processed boolean`. That table
-- is the right precedent for everything else here and the wrong one for this
-- column: a boolean can say "not done", and cannot say "come back when the
-- variant is mapped". Four reasons, three of them self-healing, need a name
-- each.
--
-- WHY THE PAYLOAD IS KEPT. The drain re-reads it, and so does a re-drive after a
-- mapping lands. Shopify's own instruction is "Treat the latest delivery as
-- truth. Every payload is the full current state", which is exactly what makes
-- storing it sufficient -- no merging of earlier deliveries.
--
-- WHY NO FOREIGN KEYS ON company_id / facility_id, and why they are nullable.
-- The insert's whole job is to never fail. A delivery can arrive for a shop no
-- connection row claims (an uninstall that raced, a stale subscription), and if
-- this insert can raise 23503 then the route 500s, Shopify retries, and after
-- eight consecutive failures in four hours it DELETES an Admin-API-created
-- subscription and the tenant's feed is gone. A log of what arrived must be
-- insertable before anything is known to be valid. The drain resolves the
-- tenant and says so in state_reason.
--
-- WHY A SECOND TABLE FOR THE SECRETS instead of columns on shopify_connections.
-- shopify_connections carries no explicit GRANT, so it took the prod default ACL
-- ([[gotcha_a_new_table_in_public_grants_authenticated_by_default]]) and
-- `authenticated` holds table-level SELECT on it. A column is not a grant
-- boundary there: adding client_secret or refresh_token to that table publishes
-- them to every manager of that tenant through createUserClient(), and from
-- there into React props, a client cache and anything that logs them. The
-- merchant-organization app path this is for means one client_id/client_secret
-- PER TENANT, which is precisely the thing that must not be selectable by the
-- browser. So: its own table, RLS on, no policy, every default-ACL privilege
-- revoked, read only by the server through createAdminClient().
--
-- shopify_connections.access_token and .webhook_secret are superseded by it and
-- left in place deliberately -- they are not dropped here because nothing has
-- yet proved on prod that no reader remains, and a column comment is cheaper to
-- reverse than a drop. The drop belongs in its own migration once the new path
-- has run.

begin;

set local lock_timeout = '5s';

-- ─────────────────────────────────────────────────────────────────────────────
-- 1. The per-tenant app credentials, server-only.
-- ─────────────────────────────────────────────────────────────────────────────

create table if not exists public.shopify_app_credentials (
    connection_id            uuid primary key
                               references public.shopify_connections(id) on delete cascade,
    company_id               text not null,
    app_kind                 text not null,
    client_id                text,
    client_secret            text,
    previous_client_secret   text,
    access_token             text,
    refresh_token            text,
    access_token_expires_at  timestamp with time zone,
    scopes                   text,
    created_at               timestamp with time zone not null default now(),
    updated_at               timestamp with time zone not null default now(),
    constraint shopify_app_credentials_app_kind_check
      check (app_kind in ('merchant_org', 'public', 'custom')),
    -- A merchant-organization or custom app is its own app: it has no entry in
    -- our env, so its pair has to be here. The platform's public app is the one
    -- kind that may leave them null and fall back to SHOPIFY_CLIENT_ID/SECRET.
    constraint shopify_app_credentials_own_pair_check
      check (app_kind = 'public'
             or (client_id is not null and client_secret is not null))
);

alter table public.shopify_app_credentials enable row level security;
revoke all on table public.shopify_app_credentials from public, anon, authenticated;

comment on table public.shopify_app_credentials is
  'One row per shopify_connections row, holding that store''s OAuth app pair and '
  'its tokens. Separate from shopify_connections because that table took the '
  'prod default ACL and `authenticated` has table-level SELECT on it, so a '
  'client_secret stored there would be readable by every manager of the tenant '
  'through createUserClient() and could reach the browser. Nothing here is '
  'granted to any tenant role; the server reads it with createAdminClient(). '
  'app_kind ''merchant_org'' is the app the ROASTER creates in their own Dev '
  'Dashboard -- no Shopify review, PCD levels 1 and 2 always available -- and is '
  'why the pair is per-tenant at all. previous_client_secret exists because '
  'Shopify signs each outbound webhook with the OLDEST active secret, so a '
  'rotation leaves both valid and the HMAC check has to try both.';

comment on column public.shopify_app_credentials.client_secret is
  'SEALED, never plaintext: an AES-256-GCM envelope written by '
  'lib/crypto/envelope.ts under purpose shopify-app (key SHOPIFY_CREDENTIAL_KEY), '
  'stored base64. A deployment without that key can neither store nor read it '
  'and says so; a value that does not open is a fault, never read as plaintext. '
  'Opened on every webhook to verify the HMAC and on every token mint.';

comment on column public.shopify_app_credentials.previous_client_secret is
  'The superseded secret, SEALED the same way and kept as stored through a '
  'rotation, because Shopify signs with the OLDEST active secret.';

comment on column public.shopify_app_credentials.access_token is
  'SEALED the same way (lib/shopify/secrets.ts). Short-lived and minted on '
  'demand from the client secret, so one that does not open is minted again.';

comment on column public.shopify_app_credentials.access_token_expires_at is
  'Set for every app created on or after 2026-12-01, which Shopify requires to '
  'use expiring offline access tokens. Null means a non-expiring legacy token.';

comment on column public.shopify_connections.access_token is
  'SUPERSEDED by shopify_app_credentials.access_token, which is not readable by '
  'any tenant role. Left in place until prod proves no reader remains; the drop '
  'is its own migration.';

comment on column public.shopify_connections.webhook_secret is
  'DEAD. Generated at OAuth callback and never read: HMAC verification uses the '
  'app client secret, which is correct. Superseded by shopify_app_credentials.';

-- ─────────────────────────────────────────────────────────────────────────────
-- 2. The delivery queue.
-- ─────────────────────────────────────────────────────────────────────────────

create table if not exists public.shopify_order_events (
    event_row_id      uuid primary key default gen_random_uuid(),
    shop_domain       text not null,
    webhook_id        text not null,
    shopify_event_id  text,
    topic             text not null,
    api_version       text,
    triggered_at      timestamp with time zone,
    company_id        text,
    facility_id       text,
    payload           jsonb not null,
    received_at       timestamp with time zone not null default now(),
    state             text not null default 'queued',
    state_reason      text,
    attempts          integer not null default 0,
    last_attempt_at   timestamp with time zone,
    processed_at      timestamp with time zone,
    order_id          text,
    constraint shopify_order_events_state_check
      check (state in ('queued',                -- not looked at yet
                       'done',                  -- an order exists for it
                       'needs_mapping',          -- no variant on it maps to a product
                       'awaiting_acceptance',    -- the connection has auto_accept off
                       'awaiting_create',        -- an update that overtook its create
                       'unknown_shop',           -- no active connection claims the domain
                       'failed',                 -- the drain raised; state_reason says what
                       'abandoned'))             -- retried to the cap and gave up; terminal
);

-- THE DEDUPE, and the only thing that decides it. The route inserts with
-- `on conflict do nothing` and acts only if a row comes back, so two concurrent
-- deliveries of one webhook get exactly one row between them and a redelivery a
-- day later gets none -- the same shape as payment_webhook_events' unique key,
-- for the same reason.
--
-- It is webhook_id and NOT shopify_event_id on purpose. Shopify: "If you have
-- more than one subscription for the same topic, you'll receive a separate
-- delivery per subscription. Each has a different X-Shopify-Webhook-Id but
-- shares the same X-Shopify-Event-Id." webhook_id is therefore the identity of a
-- DELIVERY, which is what must not be processed twice. Collapsing two
-- subscriptions' deliveries of one action is a different job and already has an
-- owner: the partial unique index on orders(facility_id, shopify_order_id).
create unique index if not exists shopify_order_events_webhook_id_key
    on public.shopify_order_events (webhook_id);

-- The drain's work queue. Partial, because 'done' is almost the whole table
-- after a week and the states that need another look are a handful.
create index if not exists shopify_order_events_pending_idx
    on public.shopify_order_events (received_at)
    where state not in ('done', 'abandoned');

-- Re-drive after a mapping lands, and the per-tenant view of what is parked.
create index if not exists shopify_order_events_tenant_idx
    on public.shopify_order_events (facility_id, state)
    where facility_id is not null;

create index if not exists shopify_order_events_shop_domain_idx
    on public.shopify_order_events (shop_domain);

-- Correlating the deliveries of one merchant action, when one has to be chased.
create index if not exists shopify_order_events_event_id_idx
    on public.shopify_order_events (shopify_event_id)
    where shopify_event_id is not null;

alter table public.shopify_order_events enable row level security;
revoke all on table public.shopify_order_events from public, anon, authenticated;

comment on table public.shopify_order_events is
  'Every Shopify order delivery as it arrived, parked before anything is decided '
  'about it, so the webhook route can answer 200 inside Shopify''s 1s connect / '
  '5s total budget and a drain can do the work. RLS on and NO POLICY, on '
  'purpose: payload holds the buyer''s name, email and addresses, so no tenant '
  'role has any privilege here and the staff-facing view of what is parked must '
  'go through a definer function that selects no PII. The states other than '
  'done and failed are RECOVERABLE -- needs_mapping clears when the variant is '
  'mapped, awaiting_acceptance when auto_accept is turned on, awaiting_create '
  'when the create delivery lands -- which is the whole difference between this '
  'and the three early returns it replaces, each of which dropped the order and '
  'answered 200. abandoned is the ONE terminal state besides done: a delivery '
  'the drain retried to its cap and stopped retrying, which exists so a row '
  'nothing can ever fix stops consuming a queue slot every tick -- and it is a '
  'state and not a deletion so the order is still there to be found. No FK on company_id or facility_id and both nullable: this '
  'insert must not be able to raise, because a 500 here makes Shopify retry and '
  'eight consecutive failures in four hours deletes the subscription.';

comment on column public.shopify_order_events.webhook_id is
  'X-Shopify-Webhook-Id. Unique, and that index IS the delivery dedupe.';

comment on column public.shopify_order_events.payload is
  'The delivery verbatim. Re-read by the drain and by a re-drive; safe to use as '
  'the whole truth because Shopify sends full current state every time.';

-- ─────────────────────────────────────────────────────────────────────────────
-- 3. Verify.
-- ─────────────────────────────────────────────────────────────────────────────

do $verify$
declare
  v_n   integer;
  v_txt text;
begin
  -- Both tables exist with RLS on and no policy.
  select count(*) into v_n
    from pg_class c join pg_namespace n on n.oid = c.relnamespace
   where n.nspname = 'public'
     and c.relname in ('shopify_app_credentials', 'shopify_order_events')
     and c.relrowsecurity;
  if v_n <> 2 then
    raise exception 'expected both new tables to have RLS enabled, found %', v_n;
  end if;

  select count(*) into v_n
    from pg_policies
   where schemaname = 'public'
     and tablename in ('shopify_app_credentials', 'shopify_order_events');
  if v_n <> 0 then
    raise exception 'expected NO policy on either new table (server-only, payload holds buyer PII), found %', v_n;
  end if;

  -- 🔴 THE COLUMNS, READ FROM THE CATALOG. On staging both tables already exist
  -- (this file ran there as 20261207000001; see the header), so `if not exists`
  -- skips the create in silence and the create proves nothing about their shape
  -- there. Both lists were read out of pg_attribute after a fresh apply of this
  -- file (rehearsal, 2026-12-09), not typed from the create statements.
  select string_agg(attname, ',' order by attnum) into v_txt
    from pg_attribute
   where attrelid = 'public.shopify_app_credentials'::regclass
     and attnum > 0 and not attisdropped;
  if v_txt is distinct from 'connection_id,company_id,app_kind,client_id,client_secret,previous_client_secret,access_token,refresh_token,access_token_expires_at,scopes,created_at,updated_at' then
    raise exception 'shopify_app_credentials does not have the columns this file declares (an earlier copy of the table is in the way): %', coalesce(v_txt, '<none>');
  end if;

  select string_agg(attname, ',' order by attnum) into v_txt
    from pg_attribute
   where attrelid = 'public.shopify_order_events'::regclass
     and attnum > 0 and not attisdropped;
  if v_txt is distinct from 'event_row_id,shop_domain,webhook_id,shopify_event_id,topic,api_version,triggered_at,company_id,facility_id,payload,received_at,state,state_reason,attempts,last_attempt_at,processed_at,order_id' then
    raise exception 'shopify_order_events does not have the columns this file declares (an earlier copy of the table is in the way): %', coalesce(v_txt, '<none>');
  end if;

  -- 🔴 THE REVOKE, on every privilege the prod default ACL hands out. RLS with
  -- no policy and a surviving grant is still a table `authenticated` can be
  -- pointed at, and `revoke ... from public, anon` alone would leave
  -- `authenticated` holding all six.
  --
  -- 🔴 CROSS JOIN, NOT TWO unnest()s IN ONE SELECT LIST. Postgres zips multiple
  -- set-returning functions in a select list in LOCKSTEP, padding the shorter
  -- with NULLs -- it does NOT cross-join them. The first draft of this block
  -- was exactly that, so it graded (credentials x select) and (events x insert)
  -- and FOUR rows of (NULL x privilege), where 'public.' || NULL is NULL and
  -- has_table_privilege returns NULL. Ten of the twelve pairs went unchecked
  -- while the message said 'found % grant(s)'. Caught by handing authenticated
  -- SELECT on shopify_order_events and watching the block stay silent.
  select count(*), string_agg(x.t || '.' || x.p, ', ' order by x.t, x.p)
    into v_n, v_txt
    from unnest(array['shopify_app_credentials','shopify_order_events']) as t
   cross join unnest(array['select','insert','update','delete','references','maintain']) as p
   cross join lateral (select t as t, p as p) x
   where has_table_privilege('authenticated', 'public.' || x.t, x.p)
      or has_table_privilege('anon',          'public.' || x.t, x.p);
  if v_n <> 0 then
    raise exception 'tenant roles still reach the new tables: %', v_txt;
  end if;

  -- CONTROL ON THE CONTROL: the cross join really is 2 x 6. If someone
  -- reintroduces the lockstep zip this says so, instead of passing quietly.
  select count(*) into v_n
    from unnest(array['shopify_app_credentials','shopify_order_events']) as t
   cross join unnest(array['select','insert','update','delete','references','maintain']) as p;
  if v_n <> 12 then
    raise exception 'control failed: the privilege sweep covers % pairs, not 12, so it grades almost nothing', v_n;
  end if;

  -- CONTROL: the revoke above is real and not an artefact of has_table_privilege
  -- always answering false here. authenticated MUST still reach
  -- shopify_connections, which is the table the connect UI reads.
  if not has_table_privilege('authenticated', 'public.shopify_connections', 'select') then
    raise exception 'control failed: authenticated cannot select shopify_connections, so the privilege assertions above prove nothing';
  end if;

  -- The dedupe is unique, and on webhook_id.
  select count(*) into v_n
    from pg_indexes
   where schemaname = 'public'
     and tablename = 'shopify_order_events'
     and indexname = 'shopify_order_events_webhook_id_key'
     and indexdef like '%UNIQUE%'
     and indexdef like '%(webhook_id)%';
  if v_n <> 1 then
    raise exception 'expected a UNIQUE index on shopify_order_events(webhook_id) -- it is the delivery dedupe, found %', v_n;
  end if;

  -- Every recoverable state the drain and the re-drive rely on is admitted. A
  -- check constraint that silently lost one of these would turn a parked order
  -- back into a dropped one at insert time.
  begin
    insert into public.shopify_order_events
      (shop_domain, webhook_id, topic, payload, state)
    values ('verify.myshopify.com', 'verify-probe', 'orders/create', '{}'::jsonb, 'needs_mapping');
    insert into public.shopify_order_events
      (shop_domain, webhook_id, topic, payload, state)
    values ('verify.myshopify.com', 'verify-probe-2', 'orders/updated', '{}'::jsonb, 'awaiting_create');
    insert into public.shopify_order_events
      (shop_domain, webhook_id, topic, payload, state)
    values ('verify.myshopify.com', 'verify-probe-3', 'orders/create', '{}'::jsonb, 'awaiting_acceptance');
    insert into public.shopify_order_events
      (shop_domain, webhook_id, topic, payload, state)
    values ('verify.myshopify.com', 'verify-probe-4', 'orders/updated', '{}'::jsonb, 'abandoned');
  exception when check_violation then
    raise exception 'the state check rejected a state the drain depends on -- a parked order would become a dropped one';
  end;

  -- CONTROL for that: a state nobody implements must still be refused, or the
  -- three inserts above passed a constraint that admits anything.
  begin
    insert into public.shopify_order_events
      (shop_domain, webhook_id, topic, payload, state)
    values ('verify.myshopify.com', 'verify-probe-bad', 'orders/create', '{}'::jsonb, 'not_a_state');
    raise exception 'control failed: the state check admitted ''not_a_state'', so it admits anything';
  exception when check_violation then
    null;  -- correct
  end;

  -- The dedupe actually dedupes. Same webhook_id twice must conflict.
  begin
    insert into public.shopify_order_events
      (shop_domain, webhook_id, topic, payload)
    values ('verify.myshopify.com', 'verify-probe', 'orders/create', '{}'::jsonb);
    raise exception 'control failed: a second delivery with the same webhook_id inserted, so the dedupe does not dedupe';
  exception when unique_violation then
    null;  -- correct
  end;

  delete from public.shopify_order_events where shop_domain = 'verify.myshopify.com';

  -- The work queue's index must exclude BOTH terminal states, because the
  -- drain's selection is written to match this predicate exactly. If they drift,
  -- every tick seq-scans a table that is 99% done.
  --
  -- 🔴 THE LITERALS ARE QUOTED, AND THAT IS THE WHOLE TEST. This read
  -- `indexdef like '%done%' and indexdef like '%abandoned%'`, and
  -- position('done' in 'abandoned') = 5 -- "aban" + "done" + "d" -- so the
  -- first term was logically SUBSUMED by the second and added no discriminating
  -- power at all. An index that excluded only 'abandoned' would have passed.
  -- Including the quotes breaks the overlap: position('''done''::text' in
  -- '''abandoned''::text') = 0, both checked on Postgres 17.
  -- [[gotcha_a_positive_substring_test_passes_its_own_negation]]
  --
  -- The ALL (ARRAY[ term is what refuses a drift to a single-state predicate
  -- such as `state <> 'done'`, which both quoted literals alone would miss.
  select count(*) into v_n
    from pg_indexes
   where schemaname = 'public'
     and indexname = 'shopify_order_events_pending_idx'
     and indexdef like '%ALL (ARRAY[%'
     and indexdef like '%''done''::text%'
     and indexdef like '%''abandoned''::text%';
  if v_n <> 1 then
    raise exception 'shopify_order_events_pending_idx must be partial on state <> ALL (ARRAY[done, abandoned]) to match the drain selection, found %', v_n;
  end if;

  -- CONTROL ON THE CONTROL: the quoted test really does distinguish the two
  -- states, so the check above cannot be passing on an overlap the way its
  -- predecessor did.
  if position('''done''::text' in '''abandoned''::text') <> 0 then
    raise exception 'control failed: the quoted literal test is subsumed too, so the index guard proves nothing';
  end if;
  if position('done' in 'abandoned') = 0 then
    raise exception 'control failed: the unquoted overlap this guard exists to avoid does not exist, so the reasoning above is wrong';
  end if;

  -- A merchant-org app may not be stored without its own pair; the platform's
  -- public app may.
  select count(*) into v_n
    from pg_constraint
   where conrelid = 'public.shopify_app_credentials'::regclass
     and conname in ('shopify_app_credentials_app_kind_check',
                     'shopify_app_credentials_own_pair_check');
  if v_n <> 2 then
    raise exception 'expected both app_kind and own_pair checks on shopify_app_credentials, found %', v_n;
  end if;

  -- The credentials row dies with its connection.
  select count(*) into v_n
    from pg_constraint
   where conrelid = 'public.shopify_app_credentials'::regclass
     and contype = 'f'
     and confrelid = 'public.shopify_connections'::regclass
     and confdeltype = 'c';
  if v_n <> 1 then
    raise exception 'expected shopify_app_credentials.connection_id to FK shopify_connections ON DELETE CASCADE, found %', v_n;
  end if;

  -- And the queue must have NO FK, for the reason in the header.
  select count(*) into v_n
    from pg_constraint
   where conrelid = 'public.shopify_order_events'::regclass
     and contype = 'f';
  if v_n <> 0 then
    raise exception 'expected NO foreign key on shopify_order_events -- the insert must not be able to raise, found %', v_n;
  end if;

  raise notice 'shopify_order_events: unique webhook_id IS the dedupe (proved by a second insert raising), 8 states with the 3 recoverable ones and the terminal abandoned proved insertable and a bogus one proved refused, no FK so the ack cannot fail; shopify_app_credentials: per-tenant pair for the merchant-org app, FK cascade, both checks; both tables closed to authenticated and anon on all 6 default-ACL privileges (control: authenticated CAN still select shopify_connections)';
end
$verify$;

commit;
