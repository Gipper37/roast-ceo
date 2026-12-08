-- ─────────────────────────────────────────────────────────────────────────────
-- A merchant-organization app carries no webhook secret, and no stored token.
-- ─────────────────────────────────────────────────────────────────────────────
--
-- WHAT CHANGED, AND WHY THE OLD SHAPE CANNOT HOLD IT.
--
-- `shopify_connections` was built for the OAuth authorization-code flow: the
-- merchant clicks Connect, Shopify redirects back with a code, we exchange it
-- for a LONG-LIVED access token and we invent a webhook_secret of our own. Both
-- columns are NOT NULL because, in that flow, a connection cannot exist before
-- both values do.
--
-- The app we actually ship is a MERCHANT-ORGANIZATION app: the roaster creates
-- it in their OWN Shopify organization, so there is no Distribution card and
-- nothing to submit for review. Shopify:
--
--   "The Distribution card appears only for apps that belong to a Partner
--    organization. If you created the app in your store's organization, then
--    install it from the app's Installs card instead."
--
-- That app authenticates with the CLIENT CREDENTIALS GRANT, which Shopify
-- describes as taking "the least setup: your app exchanges its own client ID
-- and secret for a token, with no redirect flow to implement." Two consequences
-- land on this table:
--
--   1. THERE IS NO WEBHOOK SECRET. App-specific subscriptions are signed with
--      the app's CLIENT SECRET, which lives per-connection in
--      `shopify_app_credentials` and is what `readSigningContext` already tries
--      first. `webhook_secret` is a value this path never produces.
--
--   2. THERE IS NO LONG-LIVED TOKEN. A client-credentials token for a store in
--      your own organization is valid for 24 hours (`expires_in` 86399) and is
--      refreshed by repeating the request. Storing one in a NOT NULL column
--      invites exactly the bug it looks like it prevents: a token that is
--      present, non-null, and expired. The live token belongs beside its
--      expiry, in `shopify_app_credentials.access_token` /
--      `access_token_expires_at`.
--
-- So both columns become NULLABLE. Neither is dropped: the OAuth callback still
-- writes them for a public-app connection, and `app_kind` on
-- `shopify_app_credentials` is what tells the two paths apart.
--
-- 🔴 WHY RELAXING NOT NULL IS SAFE HERE. Dropping NOT NULL takes no table
-- rewrite and no AccessExclusiveLock beyond the catalogue update, and it cannot
-- invalidate an existing row: every row that satisfied the constraint still
-- satisfies the absence of it. Both tables carry 0 rows on prod. The readers
-- were enumerated rather than assumed -- `app/api/shopify/products/route.ts`,
-- `oauth/disconnect/route.ts` and `oauth/callback/route.ts` are the three that
-- touch `access_token`, and the first two move onto the mint-on-demand helper
-- in the same change. A NULL reaching Shopify as a token is a 401 from Shopify,
-- which is loud, not a silent wrong answer.
-- [[gotcha_a_windowed_anchor_is_a_reset_not_a_filter]] -- read EVERY reader.
--
-- ── AND THE PERMISSION MISMATCH THAT WOULD HAVE 403'd EVERY BUTTON ──────────
--
-- The Settings card that reveals the Shopify integration is gated on
-- `config.import_data`. Every /api/shopify/* route, and every RLS write policy
-- on `shopify_connections` and `shopify_product_mappings`
-- (20260910000025:436-458), gates on `config.shopify`. Those are two
-- independently granted keys, and their role sets DISAGREE:
-- `_archive/20260506000003:151-152` granted roastmaster `config.import_data`
-- and `config.connections` and never granted it `config.shopify`.
--
-- So a roastmaster would see the card and every button behind it would refuse.
-- Harmless only while the card is a static placeholder; live the moment it is
-- mounted, which is what this release does.
-- [[gotcha_the_button_key_and_the_allocator_key_must_agree]]
--
-- The fix MIRRORS the row rather than asserting a value: whatever
-- `config.import_data` grants roastmaster, `config.shopify` grants too. If the
-- two ever diverge again the verify block below fails, for every role, not just
-- this one.
--
-- 🔴 `role_permissions` carries `deny_message`; `plan_permissions` carries
-- `updated_reason`/`updated_by` and has no `deny_message` at all. Writing one
-- table's shape into the other killed a staging push on 42703
-- (20261128000005:136-141). Only role rows are touched here -- the PLAN gate on
-- `config.shopify` is deliberately left alone: Enterprise and Enterprise+ only
-- is what is being sold.
-- ─────────────────────────────────────────────────────────────────────────────

begin;

-- ── 1. A pending connection is a legal connection ─────────────────────────

alter table public.shopify_connections
  alter column access_token   drop not null,
  alter column webhook_secret drop not null;

comment on column public.shopify_connections.access_token is
  'ONLY the OAuth authorization-code path (public app) stores a token here. A '
  'merchant-organization connection leaves this NULL and mints a 24h '
  'client-credentials token on demand into shopify_app_credentials.access_token, '
  'beside its access_token_expires_at. A non-null value here is not evidence '
  'that the token still works.';

comment on column public.shopify_connections.webhook_secret is
  'LEGACY, and NULL for every merchant-organization connection. App-specific '
  'Events subscriptions are signed with the app CLIENT SECRET, which lives in '
  'shopify_app_credentials.client_secret; readSigningContext tries that first '
  'and falls back to the platform secret. Nothing in the merchant-org path '
  'produces a value for this column.';

-- ── 2. The key that the card reveals must admit the roles the card admits ──

insert into public.role_permissions (role_id, permission_id, granted, deny_message)
select rp.role_id, 'config.shopify', rp.granted, rp.deny_message
  from public.role_permissions rp
 where rp.permission_id = 'config.import_data'
on conflict (role_id, permission_id) do nothing;

-- ── 3. Verify ─────────────────────────────────────────────────────────────

do $$
declare
  n   integer;
  bad text;
begin
  -- 3a. Both columns are nullable now.
  select count(*) into n
    from information_schema.columns
   where table_schema = 'public'
     and table_name   = 'shopify_connections'
     and column_name in ('access_token', 'webhook_secret')
     and is_nullable  = 'YES';
  if n <> 2 then
    raise exception
      'shopify_connections: expected access_token and webhook_secret to be '
      'nullable, found % of 2. A merchant-org connection cannot be created '
      'while either is NOT NULL.', n;
  end if;

  -- 3a CONTROL: and the assertion is not an artefact of is_nullable answering
  -- YES for everything on this table. shop_domain MUST still be NOT NULL --
  -- a connection with no shop is not a connection.
  select count(*) into n
    from information_schema.columns
   where table_schema = 'public'
     and table_name   = 'shopify_connections'
     and column_name  = 'shop_domain'
     and is_nullable  = 'NO';
  if n <> 1 then
    raise exception
      'control failed: shopify_connections.shop_domain is no longer NOT NULL, '
      'so the nullability check above proves nothing.';
  end if;

  -- 3b. THE REAL INVARIANT: no role may hold config.import_data (which reveals
  -- the card) without holding config.shopify (which authorises every button on
  -- it). Checked for EVERY role, so a future divergence fails here too.
  select string_agg(rp.role_id, ', ' order by rp.role_id) into bad
    from public.role_permissions rp
   where rp.permission_id = 'config.import_data'
     and rp.granted
     and not exists (
           select 1
             from public.role_permissions s
            where s.role_id       = rp.role_id
              and s.permission_id = 'config.shopify'
              and s.granted);
  if bad is not null then
    raise exception
      'role(s) % hold config.import_data but not config.shopify: they would '
      'see the Shopify card and every button behind it would 403.', bad;
  end if;

  -- 3b CONTROL: that query can return a non-empty answer at all, so an empty
  -- result means "they agree" and not "config.import_data grants nobody".
  select count(*) into n
    from public.role_permissions
   where permission_id = 'config.import_data'
     and granted;
  if n = 0 then
    raise exception
      'control failed: config.import_data is granted to no role, so the '
      'agreement check above is vacuous.';
  end if;

  -- 3c. And roastmaster specifically, the role that was missing, now holds it.
  select count(*) into n
    from public.role_permissions
   where role_id       = 'roastmaster'
     and permission_id = 'config.shopify'
     and granted;
  if n <> 1 then
    raise exception
      'roastmaster still does not hold config.shopify (found % granted rows). '
      'It holds config.import_data, so the card would render for it.', n;
  end if;

  -- 3d. The PLAN gate is untouched: Enterprise and Enterprise+ only, which is
  -- what is being sold. If a later file quietly opens it, this fails.
  select string_agg(plan_id, ', ' order by plan_id) into bad
    from public.plan_permissions
   where permission_id = 'config.shopify'
     and granted
     and plan_id not in ('enterprise', 'enterprise_plus');
  if bad is not null then
    raise exception
      'config.shopify is granted on plan(s) %, but the integration is sold on '
      'Enterprise and Enterprise+ only.', bad;
  end if;
end $$;

commit;
