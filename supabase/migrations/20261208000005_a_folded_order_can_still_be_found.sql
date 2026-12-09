-- A FOLDED ORDER CAN STILL BE FOUND
--
-- When a store batches, the create delivery for a Shopify order is parked
-- awaiting_batch and on batch day folded, with the others of its window, into
-- ONE STRATA order (20261207000003). That order carries no shopify_order_id:
-- one column cannot hold N. So when Shopify later sends orders/updated for a
-- cancellation, an edit or a refund, or orders/delete, the drain looks for an
-- orders row with that shopify_order_id, finds none, and:
--
--   update  -> awaiting_create ("has not been imported"), retried to the cap
--              and abandoned about 100 minutes later. The batch order keeps
--              the cancelled coffee and the customer is billed for it.
--   delete  -> done, "deleted in Shopify, never imported here". It was batched.
--
-- And BEFORE batch day the same: an update of a held order parks as
-- awaiting_create and is abandoned, while the held create -- the ORIGINAL
-- version -- is what gets folded. A buyer who cancelled on Tuesday is billed
-- on Monday.
--
-- The event row is the one record that can know both ids. order_id already
-- holds the STRATA order an event became or was folded into (insertBatchOrder
-- writes it); this adds Shopify's id beside it, written by the drain on every
-- outcome it records, so a later delivery for the same Shopify order can find
-- its siblings: a held create (park beside it; the builder folds the newest
-- version), or a done one with an order_id (the batch order to adjust).
--
-- A column and not a jsonb path, so the lookup is indexed and never scans
-- payloads. Nullable, because a row written before this release, or one whose
-- payload carried no id, has nothing to be found by.

begin;

set local lock_timeout = '5s';

alter table public.shopify_order_events
  add column shopify_order_id text;

-- The lookup: every delivery for this Shopify order at this facility.
create index shopify_order_events_order_idx
  on public.shopify_order_events (facility_id, shopify_order_id)
  where shopify_order_id is not null;

comment on column public.shopify_order_events.shopify_order_id is
  'Shopify''s own id for the order this delivery is about (legacyResourceId, or '
  'the classic numeric id), written by the drain on every outcome it records. '
  'The join between the deliveries of one Shopify order: a cancellation, edit, '
  'refund or delete arriving after the order was folded into a batch finds its '
  'siblings here, because the batch order carries no shopify_order_id of its own.';

comment on column public.shopify_order_events.order_id is
  'The STRATA order this delivery became, was folded into (a batch order; '
  'state_reason says so), or was applied to. Null while parked, and null on a '
  'done row that made no order: a test order, or a delete of one never imported.';

-- ─────────────────────────────────────────────────────────────────────────────
-- Verify, from the catalog, that what was written is what the code will read.
-- Every assertion here is made true by THIS file, so the block can only pass
-- or name a drift. [[gotcha_a_verify_block_that_can_only_raise]]
-- ─────────────────────────────────────────────────────────────────────────────
do $$
declare
  def text;
  tbl constant regclass := 'public.shopify_order_events'::regclass;
begin
  -- 1. the column: nullable text.
  if not exists (
    select 1 from pg_attribute a
     where a.attrelid = tbl and a.attname = 'shopify_order_id'
       and a.atttypid = 'text'::regtype and not a.attnotnull and not a.attisdropped
  ) then
    raise exception 'shopify_order_events.shopify_order_id is not a nullable text column';
  end if;

  -- 2. the index: the two columns the drain filters by, and the predicate its
  --    reads satisfy (they always pass a non-null id). Read back from the
  --    catalog, not assumed from the statement above.
  select pg_get_indexdef(i.indexrelid) into def
    from pg_index i
    join pg_class c on c.oid = i.indexrelid
   where i.indrelid = tbl and c.relname = 'shopify_order_events_order_idx';
  if def is null then
    raise exception 'shopify_order_events_order_idx was not created';
  end if;
  if def not like '%(facility_id, shopify_order_id)%' then
    raise exception 'shopify_order_events_order_idx does not key (facility_id, shopify_order_id): %', def;
  end if;
  if def not like '%WHERE (shopify_order_id IS NOT NULL)%' then
    raise exception 'shopify_order_events_order_idx lacks the expected predicate: %', def;
  end if;

  -- 3. the grants. A new column inherits the TABLE's privileges and none of its
  --    own [[gotcha_a_new_column_inherits_no_column_privilege]], and the table
  --    was revoked from authenticated on creation (20261207000001): the drain,
  --    as service_role, must be able to write it, and no tenant role may read
  --    it. payload is the control on each side -- an existing column with the
  --    same answers -- so a false below is the privilege and not the probe.
  if not has_column_privilege('service_role', tbl, 'shopify_order_id', 'UPDATE') then
    raise exception 'service_role cannot write shopify_order_events.shopify_order_id; the drain would fail every outcome';
  end if;
  if not has_column_privilege('service_role', tbl, 'payload', 'SELECT') then
    raise exception 'control failed: service_role cannot read shopify_order_events.payload';
  end if;
  if has_column_privilege('authenticated', tbl, 'shopify_order_id', 'SELECT') then
    raise exception 'authenticated can read shopify_order_events.shopify_order_id; the table revoke no longer holds';
  end if;
  if has_column_privilege('authenticated', tbl, 'payload', 'SELECT') then
    raise exception 'control failed: authenticated can read shopify_order_events.payload; the 20261207000001 revoke has been undone';
  end if;
  if has_column_privilege('anon', tbl, 'shopify_order_id', 'SELECT') then
    raise exception 'anon can read shopify_order_events.shopify_order_id';
  end if;
end $$;

commit;
