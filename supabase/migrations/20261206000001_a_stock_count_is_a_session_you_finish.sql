-- A stock count is a session you finish.
--
-- Owner, 2026-12-06: "when i counted the bins i left the ones that were zero
-- blank on purposed thinking that would zero them", "that also applies to bag
-- counts", and on how it has to work: "the flow for the use in reality is
-- filter 5lbs bags in count page, count them, save. filter 1lb bags, count
-- them, save etc etc. it seems the best way to resolve this is a count session
-- flow. and then when the session is closed ... it asks you to confirm that all
-- has been counted and the rest is zeroed ... an option to reopen the session
-- and continue it ... and then again confirm everything else is zero
-- essentially making the 28 days obolete ... and when they end the
-- session/confirm the zeroed it would let them know that it can be reopened if
-- needed."
--
-- WHAT WAS WRONG. Every save on Plan Inputs wrote only the cells that had a
-- number, and a blank wrote nothing, so a bin or a shelf left blank because it
-- was empty kept whatever its last count said. That was my default from
-- 2026-05-04, never his. On 2026-12-04 MCR saved 58 bag rows in 8 saves and 6
-- bin rows in 4 saves, typed no zeros, and 44 products counted on 11-27 kept
-- their 11-27 figures (806 bags on 11 of them). A rule that zeroed blanks on
-- each save would have wiped the earlier saves of the same sitting.
--
-- THE MODEL, the stocktake every system agrees on (Shopify stock counts,
-- Stocky's Missed list, Lightspeed, Cin7): a count is one document, saved to
-- in as many sittings as it takes, and finished once. Blank means "not
-- counted" until the finish, which lists what was not counted and records it
-- as empty when the counter confirms.
--
--   stock_count             one per sitting, at most one open per facility
--   the first save          opens it (no Start button: saving IS starting)
--   every count row         is attached to the open count by trigger
--   Finish                  writes a 0 row, left_blank = true, for each item
--                           the counter confirms was empty, then closes it
--   Reopen                  the newest count, this roast week: saves attach
--                           to it again, and Finish asks again about anything
--                           still not counted
--   a new roast week        an open count started before it is lapsed by the
--                           next save, which starts a new one; nothing it left
--                           blank is recorded
--
-- THE 28-DAY WINDOW is left alone. A finished count writes a row for every item
-- on the page, typed or empty, so every item's newest row is the last count and
-- the window never reaches past it while counts are finished at least every
-- four weeks.
--
-- NO NEW PERMISSION KEY. Opening, finishing and reopening a count are part of
-- counting: the RPCs run as the caller, so every row they write passes the
-- same policies a typed count does (roast_stock.edit for bins, pack.count for
-- bags), and the session row needs one or the other.
--
-- 🔴 A COUNT IS NEVER REFUSED (owner, 2026-11-23). The attach trigger never
-- raises: a row saved while no count is open is saved unattached, exactly as
-- before this migration.

begin;

-- ── The count ───────────────────────────────────────────────────────────────
create table if not exists public.stock_count (
  stock_count_id uuid primary key default gen_random_uuid(),
  company_id     text not null references public.companies(company_id) on delete cascade,
  facility_id    text not null references public.facilities(facility_id) on delete cascade,
  started_at     timestamptz not null default now(),
  started_by     text,
  finished_at    timestamptz,
  finished_by    text,
  reopened_at    timestamptz,
  reopened_by    text,
  lapsed_at      timestamptz,
  constraint stock_count_finished_or_lapsed check (finished_at is null or lapsed_at is null)
);

comment on table public.stock_count is
  'One stock count on Plan Inputs: opened by the first save, saved to in as many sittings as it takes, finished once. Finishing records what was left blank as empty (left_blank rows). Open = finished_at and lapsed_at both null; at most one per facility.';
comment on column public.stock_count.lapsed_at is
  'Never finished: still open when a save in a later roast week started a new count. Nothing it left blank was recorded.';
comment on column public.stock_count.reopened_at is
  'The last time a finished count was reopened to add what was missed. finished_at is cleared on reopen and set again by the next finish.';

create unique index if not exists stock_count_one_open
  on public.stock_count (facility_id) where finished_at is null and lapsed_at is null;
create index if not exists stock_count_facility_started
  on public.stock_count (facility_id, started_at desc);

alter table public.stock_count enable row level security;

drop policy if exists stock_count_read on public.stock_count;
create policy stock_count_read on public.stock_count
  for select to authenticated
  using (company_id in (select public.auth_company_ids()));

-- The facility must be the company's own: a count naming another tenant's
-- facility would hold that facility's one open slot.
drop policy if exists stock_count_write_insert on public.stock_count;
create policy stock_count_write_insert on public.stock_count
  for insert to authenticated
  with check (
    company_id in (select public.auth_company_ids())
    and (public.auth_has_permission('roast_stock.edit', company_id)
         or public.auth_has_permission('pack.count', company_id))
    and exists (select 1 from public.facilities f
                 where f.facility_id = stock_count.facility_id and f.company_id = stock_count.company_id));

drop policy if exists stock_count_write_update on public.stock_count;
create policy stock_count_write_update on public.stock_count
  for update to authenticated
  using (
    company_id in (select public.auth_company_ids())
    and (public.auth_has_permission('roast_stock.edit', company_id)
         or public.auth_has_permission('pack.count', company_id)))
  with check (
    company_id in (select public.auth_company_ids())
    and (public.auth_has_permission('roast_stock.edit', company_id)
         or public.auth_has_permission('pack.count', company_id))
    and exists (select 1 from public.facilities f
                 where f.facility_id = stock_count.facility_id and f.company_id = stock_count.company_id));

revoke all on public.stock_count from public, anon;
grant select, insert, update on public.stock_count to authenticated;
grant all on public.stock_count to service_role;

drop trigger if exists zzz_guard_demo_readonly on public.stock_count;
create trigger zzz_guard_demo_readonly
  before insert or update or delete on public.stock_count
  for each row execute function public.guard_demo_readonly();

-- ── Every count row knows its count ─────────────────────────────────────────
alter table public.roast_stock_log
  add column if not exists stock_count_id uuid references public.stock_count(stock_count_id) on delete set null,
  add column if not exists left_blank boolean not null default false;
alter table public.pack_stock_count
  add column if not exists stock_count_id uuid references public.stock_count(stock_count_id) on delete set null,
  add column if not exists left_blank boolean not null default false;

comment on column public.roast_stock_log.stock_count_id is
  'The stock count this row was saved in, attached by trg_roast_stock_log_attach_count. NULL: saved while no count was open.';
comment on column public.roast_stock_log.left_blank is
  'True when nobody typed this figure: it was left blank and recorded as empty (0) when the count was finished.';
comment on column public.pack_stock_count.stock_count_id is
  'The stock count this row was saved in, attached by trg_pack_stock_count_attach_count. NULL: saved while no count was open.';
comment on column public.pack_stock_count.left_blank is
  'True when nobody typed this figure: it was left blank and recorded as empty (0 bags) when the count was finished.';

create index if not exists roast_stock_log_stock_count_idx
  on public.roast_stock_log (stock_count_id) where stock_count_id is not null;
create index if not exists pack_stock_count_stock_count_idx
  on public.pack_stock_count (stock_count_id) where stock_count_id is not null;

-- 🔴 THE DATABASE ATTACHES, NOT THE CALLER. Whatever the client sent is
-- replaced by the facility's open count of the same company, or by NULL when
-- none is open, so no row can name another tenant's count or a finished one,
-- and a save that races a Finish is saved unattached instead of refused.
create or replace function public.stock_count_attach()
returns trigger
language plpgsql
set search_path = public, pg_temp
as $fn$
begin
  select sc.stock_count_id into new.stock_count_id
    from public.stock_count sc
   where sc.facility_id = new.facility_id
     and sc.company_id = new.company_id
     and sc.finished_at is null
     and sc.lapsed_at is null;
  return new;
end
$fn$;

comment on function public.stock_count_attach() is
  'Trigger: attaches a new roast_stock_log / pack_stock_count row to its facility''s open stock count, or to none. Never raises.';

drop trigger if exists trg_roast_stock_log_attach_count on public.roast_stock_log;
create trigger trg_roast_stock_log_attach_count
  before insert on public.roast_stock_log
  for each row execute function public.stock_count_attach();

drop trigger if exists trg_pack_stock_count_attach_count on public.pack_stock_count;
create trigger trg_pack_stock_count_attach_count
  before insert on public.pack_stock_count
  for each row execute function public.stock_count_attach();

-- ── Open: the first save of a sitting ───────────────────────────────────────
-- Returns the facility's open count, opening one if there is none. An open
-- count started before this roast week is lapsed first: a count left open
-- since last week is not this week's count.
create or replace function public.stock_count_open(p_facility_id text, p_by text)
returns uuid
language plpgsql
set search_path = public, pg_temp
as $fn$
declare
  v_company text;
  v_tz      text;
  v_week    date;
  v_id      uuid;
begin
  select f.company_id, coalesce(nullif(f.time_zone, ''), 'Pacific/Honolulu')
    into v_company, v_tz
    from public.facilities f
   where f.facility_id = p_facility_id;
  if v_company is null then
    raise exception 'Unknown facility' using errcode = 'P0002';
  end if;
  select ws.roast_week_start into v_week from public.facility_week_starts(p_facility_id) ws;

  update public.stock_count sc
     set lapsed_at = now()
   where sc.facility_id = p_facility_id
     and sc.finished_at is null and sc.lapsed_at is null
     and (sc.started_at at time zone v_tz)::date < v_week;

  insert into public.stock_count (company_id, facility_id, started_by)
  values (v_company, p_facility_id, p_by)
  on conflict (facility_id) where finished_at is null and lapsed_at is null do nothing;

  select sc.stock_count_id into v_id
    from public.stock_count sc
   where sc.facility_id = p_facility_id
     and sc.finished_at is null and sc.lapsed_at is null;
  return v_id;
end
$fn$;

comment on function public.stock_count_open(text, text) is
  'The facility''s open stock count, opened if there is none; lapses one left open since before this roast week. Runs as the caller.';

-- ── Finish: what was left blank is recorded as empty ────────────────────────
-- p_bins: [{"stock_type":"blend","id":recipe_id}, {"stock_type":"origin","id":origin_id},
--          {"stock_type":"component","id":recipe_id,"origin_id":origin_id}]
-- p_bags: [{"product_id":..., "prep":grind or null, "system_bags":n}]
-- Each item gets a 0 row only if this count has no row for it yet, so a
-- count typed after the list was drawn, or an item already recorded empty at
-- an earlier finish, is left as it is. Only the company's own recipes, coffees
-- and products are written.
create or replace function public.stock_count_finish(p_stock_count_id uuid, p_bins jsonb, p_bags jsonb, p_by text)
returns jsonb
language plpgsql
set search_path = public, pg_temp
as $fn$
declare
  v_sc   public.stock_count%rowtype;
  v_bins integer := 0;
  v_bags integer := 0;
begin
  select * into v_sc from public.stock_count where stock_count_id = p_stock_count_id for update;
  if not found then
    raise exception 'That count was not found' using errcode = 'P0002';
  end if;
  if v_sc.finished_at is not null or v_sc.lapsed_at is not null then
    raise exception 'This count is already finished' using errcode = 'P0001';
  end if;

  insert into public.roast_stock_log
         (stock_type, blend_id, origin_id, facility_id, company_id, lbs_in_stock, created_by, updated_by, left_blank)
  select x.stock_type,
         case when x.stock_type = 'origin' then null else x.id end,
         case when x.stock_type = 'blend' then null when x.stock_type = 'origin' then x.id else x.origin_id end,
         v_sc.facility_id, v_sc.company_id, 0, p_by, p_by, true
    from (select distinct e->>'stock_type' as stock_type, e->>'id' as id, e->>'origin_id' as origin_id
            from jsonb_array_elements(coalesce(p_bins, '[]'::jsonb)) e) x
   where x.stock_type in ('blend', 'origin', 'component')
     and x.id is not null
     and (x.stock_type <> 'component' or x.origin_id is not null)
     and (x.stock_type = 'origin'
          or exists (select 1 from public.roast_recipes r where r.recipe_id = x.id and r.company_id = v_sc.company_id))
     and (x.stock_type = 'blend'
          or exists (select 1 from public.coffee_inventory ci
                      where ci.origin_id = case when x.stock_type = 'origin' then x.id else x.origin_id end
                        and ci.company_id = v_sc.company_id))
     and not exists (
       select 1 from public.roast_stock_log l
        where l.stock_count_id = v_sc.stock_count_id
          and l.stock_type = x.stock_type
          and l.blend_id is not distinct from (case when x.stock_type = 'origin' then null else x.id end)
          and l.origin_id is not distinct from (case when x.stock_type = 'blend' then null when x.stock_type = 'origin' then x.id else x.origin_id end));
  get diagnostics v_bins = row_count;

  insert into public.pack_stock_count
         (company_id, facility_id, product_id, coffee_prep, counted_bags, system_bags, reason, counted_by, left_blank)
  select v_sc.company_id, v_sc.facility_id, x.product_id, x.prep, 0,
         greatest(0, coalesce(x.system_bags, 0)),
         case when greatest(0, coalesce(x.system_bags, 0)) <> 0 then 'Left blank: recorded as empty when the count was finished' end,
         p_by, true
    from (select distinct on (e->>'product_id', nullif(e->>'prep', ''))
                 e->>'product_id' as product_id, nullif(e->>'prep', '') as prep,
                 case when jsonb_typeof(e->'system_bags') = 'number' then (e->>'system_bags')::numeric end as system_bags
            from jsonb_array_elements(coalesce(p_bags, '[]'::jsonb)) e
           order by e->>'product_id', nullif(e->>'prep', '')) x
   where x.product_id is not null
     and exists (select 1 from public.products p where p.product_id = x.product_id and p.company_id = v_sc.company_id)
     and not exists (
       select 1 from public.pack_stock_count c
        where c.stock_count_id = v_sc.stock_count_id
          and c.product_id = x.product_id
          and c.coffee_prep is not distinct from x.prep);
  get diagnostics v_bags = row_count;

  update public.stock_count
     set finished_at = now(), finished_by = p_by
   where stock_count_id = v_sc.stock_count_id;

  return jsonb_build_object('bins', v_bins, 'bags', v_bags);
end
$fn$;

comment on function public.stock_count_finish(uuid, jsonb, jsonb, text) is
  'Finishes an open stock count: records the listed items as empty (0, left_blank) where this count has no row for them yet, then closes it. Runs as the caller, so bins need roast_stock.edit and bags pack.count.';

-- ── Reopen: add what was missed ─────────────────────────────────────────────
-- Only the facility's newest count, only while it is this roast week's, and
-- only when nothing else is open.
create or replace function public.stock_count_reopen(p_stock_count_id uuid, p_by text)
returns uuid
language plpgsql
set search_path = public, pg_temp
as $fn$
declare
  v_sc   public.stock_count%rowtype;
  v_tz   text;
  v_week date;
begin
  select * into v_sc from public.stock_count where stock_count_id = p_stock_count_id for update;
  if not found then
    raise exception 'That count was not found' using errcode = 'P0002';
  end if;
  if v_sc.finished_at is null then
    raise exception 'This count is not finished' using errcode = 'P0001';
  end if;
  if exists (select 1 from public.stock_count s
              where s.facility_id = v_sc.facility_id and s.started_at > v_sc.started_at) then
    raise exception 'A newer count has been started since this one' using errcode = 'P0001';
  end if;
  select coalesce(nullif(f.time_zone, ''), 'Pacific/Honolulu') into v_tz
    from public.facilities f where f.facility_id = v_sc.facility_id;
  select ws.roast_week_start into v_week from public.facility_week_starts(v_sc.facility_id) ws;
  if (v_sc.started_at at time zone v_tz)::date < v_week then
    raise exception 'That count is from an earlier roast week. Start a new one by saving a count.' using errcode = 'P0001';
  end if;

  update public.stock_count
     set finished_at = null, finished_by = null, reopened_at = now(), reopened_by = p_by
   where stock_count_id = v_sc.stock_count_id;
  return v_sc.stock_count_id;
end
$fn$;

comment on function public.stock_count_reopen(uuid, text) is
  'Reopens the facility''s newest stock count while it is this roast week''s, so what was missed can be added and the finish asked again. Runs as the caller.';

revoke all on function public.stock_count_open(text, text) from public, anon;
revoke all on function public.stock_count_finish(uuid, jsonb, jsonb, text) from public, anon;
revoke all on function public.stock_count_reopen(uuid, text) from public, anon;
revoke all on function public.stock_count_attach() from public, anon;
grant execute on function public.stock_count_open(text, text) to authenticated, service_role;
grant execute on function public.stock_count_finish(uuid, jsonb, jsonb, text) to authenticated, service_role;
grant execute on function public.stock_count_reopen(uuid, text) to authenticated, service_role;

-- ── Verify what this migration did ──────────────────────────────────────────
-- Can only pass or only raise: it asserts what was just written.
do $$
begin
  if not (select relrowsecurity from pg_class where oid = 'public.stock_count'::regclass) then
    raise exception 'stock_count has no row level security';
  end if;
  if (select count(*) from pg_policies where schemaname = 'public' and tablename = 'stock_count') <> 3 then
    raise exception 'stock_count: expected 3 policies';
  end if;
  if not exists (select 1 from pg_indexes where schemaname = 'public' and indexname = 'stock_count_one_open') then
    raise exception 'the one-open-count index is missing';
  end if;
  if has_table_privilege('anon', 'public.stock_count', 'SELECT')
     or has_table_privilege('anon', 'public.stock_count', 'INSERT')
     or has_table_privilege('anon', 'public.stock_count', 'UPDATE') then
    raise exception 'anon can reach stock_count';
  end if;
  if not has_table_privilege('authenticated', 'public.stock_count', 'INSERT')
     or not has_table_privilege('authenticated', 'public.stock_count', 'UPDATE') then
    raise exception 'signed-in users cannot open or finish a count';
  end if;
  if not has_column_privilege('authenticated', 'public.roast_stock_log', 'left_blank', 'INSERT')
     or not has_column_privilege('authenticated', 'public.pack_stock_count', 'left_blank', 'INSERT') then
    raise exception 'left_blank is not insertable by signed-in users';
  end if;
  if (select count(*) from pg_trigger
       where tgname in ('trg_roast_stock_log_attach_count', 'trg_pack_stock_count_attach_count')
         and not tgisinternal and tgenabled = 'O') <> 2 then
    raise exception 'an attach trigger is missing or disabled';
  end if;
  if has_function_privilege('anon', 'public.stock_count_finish(uuid, jsonb, jsonb, text)', 'EXECUTE')
     or has_function_privilege('anon', 'public.stock_count_open(text, text)', 'EXECUTE')
     or has_function_privilege('anon', 'public.stock_count_reopen(uuid, text)', 'EXECUTE') then
    raise exception 'anon can run a stock count function';
  end if;
  if exists (select 1 from pg_proc where proname in ('stock_count_open', 'stock_count_finish', 'stock_count_reopen', 'stock_count_attach')
               and pronamespace = 'public'::regnamespace and prosecdef) then
    raise exception 'a stock count function runs as its owner; they must run as the caller';
  end if;
  raise notice 'verified: stock_count with RLS and one open per facility, rows attached by trigger, functions run as the caller, anon shut out';
end $$;

commit;
