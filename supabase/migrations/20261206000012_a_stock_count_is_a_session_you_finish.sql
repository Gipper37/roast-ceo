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
--   stock_count             one per count, at most one open per facility
--   the first save          opens it (no Start button: saving IS starting)
--   every count row         is attached to the open count by trigger
--   Finish                  writes a 0 row, left_blank = true, for each item
--                           the counter confirms was empty, then closes it
--   Reopen                  the newest count, finished this roast week:
--                           saves attach to it again, and Finish asks again
--                           about anything still not counted. A count
--                           belongs to the week it was FINISHED in, so one
--                           that ran past midnight into the new week and was
--                           finished there can still be reopened (review,
--                           2026-12-06: it was refused by its start, while the
--                           page promised a reopen).
--   a save after Finish     starts a new count (a second full count in the
--                           same week has to be able to zero what the first
--                           one counted). Its Finish lists what the first
--                           count already has UNTICKED, marked as counted
--                           earlier this week, so a missed bin typed on
--                           Tuesday cannot zero Friday's figures by default.
--                           (Review, 2026-12-06: it offered them ticked.)
--   a new roast week        an open count whose sitting began before it (its
--                           start, or its last reopen), with no save in the
--                           last 12 hours, is lapsed by the next save, which
--                           starts a new one; nothing it left blank is
--                           recorded. The 12 hours keep a count that runs
--                           past midnight into the new week in one piece.
--                           Such a count cannot be finished either: the page
--                           no longer shows it, and its Finish would date
--                           empty shelves now from a count last week. A
--                           count reopened this week is this week's, even if
--                           it started before the reset (review, 2026-12-06:
--                           reopened and left idle, it was refused a Finish
--                           and lapsed, losing its finished state).
--
-- WHEN A BLANK WAS EMPTY. Nobody records the minute a counter looked at an
-- empty pile, only that it was empty by the Finish. The date is picked so the
-- movements the app does record land on the right side of it:
--   - An empty BIN is dated at that pile's last save in this sitting (recipe
--     bins, coffee bins), or at the sitting's start when nothing was saved
--     there (the sitting starts when the count opened, or when it was last
--     reopened). Roasts are what the records show going INTO a bin, and a
--     blank dated at the Finish made every roast in between disappear from
--     the plan (review: a 60 lb charge at 9:00, Finish at 10:00 -> the plan
--     asked for it again).
--   - An empty SHELF is dated at the Finish. Packed orders are what the
--     records show coming OFF a shelf, and the plan already adds back the
--     bags packed between a recipe's moment and its shelf count. Dated at
--     the sitting's start instead, 10 bags counted last week and packed
--     mid-count stayed in demand and left stock (rehearsed: left 50 -> 60).
--
-- THE COUNT'S STATE MOVES ONE WAY. A trigger holds the rules for every
-- writer, the RPCs and a direct API call alike: times are the database's own
-- clock, a count's facility and start never change, only the newest count
-- finished this roast week reopens, and a lapsed count is history.
--
-- A SAVE THAT RACES A FINISH. The attach trigger takes the facility's count
-- lock, the one Open, Finish and Reopen take, so a save in flight either lands
-- before the Finish (which then sees it and writes no blank for that item) or
-- after it (unattached, the next save starts a new count). It takes it only
-- for a facility of the row's own company, so another tenant's rows cannot
-- hold yours (review, 2026-12-06). A typed row's time
-- is read after the lock, not at its transaction's start: an empty shelf is
-- dated at the Finish, and a bag count that waited behind it would otherwise
-- be dated before the 0 and lose to it (review, 2026-12-06).
--
-- THE PER-COFFEE PLAN (roast_detail -> roast_origin_plan) took the SUM of the
-- week's counts of a coffee. A count you finish, reopen and finish again, or a
-- figure re-typed to confirm it, is a second row for the same bin, so it now
-- takes the newest, as roast_detail_by_blend always has.
--
-- NOT CHANGED: roast_detail's "roasted since" still restarts at the week's
-- start, not at the newest count, so its final_roasted_weight takes a roast
-- made this week before a coffee's count twice (review: 60 where 80). Prod had
-- the same, and no screen reads that figure: the roast page takes only
-- in_stock_roasted from the per-coffee plan, which is right.
--
-- THE 28-DAY WINDOW is left alone (the 1596-bag reset of 2026-11-26 is kept
-- on purpose, see 20261206000011). A finished count writes a row for every
-- item on the page that was typed or confirmed empty, so those items' newest
-- row is the last count and the window never reaches past it while counts are
-- finished at least every four weeks. An item unticked at every Finish keeps
-- its old row and still falls out of the window after 28 days, as today.
--
-- NO NEW PERMISSION KEY. Opening, finishing and reopening a count are part of
-- counting: the RPCs run as the caller, so every row they write passes the
-- same policies a typed count does (roast_stock.edit for bins, pack.count for
-- bags), and the count's own row needs one or the other.
--
-- 🔴 A COUNT IS NEVER REFUSED (owner, 2026-11-23). The attach trigger never
-- raises: a row saved while no count is open is saved unattached, exactly as
-- before this migration.

begin;

-- 🔴 A LOCK TIMEOUT. Adding stock_count_id and left_blank and their triggers
-- take ACCESS EXCLUSIVE on roast_stock_log and pack_stock_count (charging a
-- roast writes roast_stock_log), and replacing roast_detail takes it on the
-- view. Five seconds, then fail and roll back rather than queue everything
-- behind it (gotcha_charging_a_roast_holds_locks_for_17_seconds).
set local lock_timeout = '5s';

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
-- 🔴 UNDER THE COUNT'S LOCK, and a typed row is timed after it (see the
-- header): a save that waited behind a Finish is newer than its blanks.
create or replace function public.stock_count_attach()
returns trigger
language plpgsql
set search_path = public, pg_temp
as $fn$
begin
  -- Only a facility of the row's own company, read as the caller: a row
  -- naming another tenant's facility (which RLS lets through on company_id
  -- alone) must not hold that tenant's count lock (review, 2026-12-06).
  if new.facility_id is not null
     and exists (select 1 from public.facilities f
                  where f.facility_id = new.facility_id and f.company_id = new.company_id) then
    perform pg_advisory_xact_lock(hashtextextended('stock_count:' || new.facility_id, 0));
  end if;
  select sc.stock_count_id into new.stock_count_id
    from public.stock_count sc
   where sc.facility_id = new.facility_id
     and sc.company_id = new.company_id
     and sc.finished_at is null
     and sc.lapsed_at is null;
  -- Only a time the database defaulted (the transaction's start); a writer
  -- that gave its own time keeps it.
  if not coalesce(new.left_blank, false) then
    if tg_table_name = 'roast_stock_log' then
      if new.created_at = now() then
        new.created_at := clock_timestamp();
      end if;
    elsif new.counted_at = now() then
      new.counted_at := clock_timestamp();
    end if;
  end if;
  return new;
end
$fn$;

comment on function public.stock_count_attach() is
  'Trigger: under the facility''s count lock, attaches a new roast_stock_log / pack_stock_count row to its open stock count, or to none, and times a typed row at that moment. Never raises.';

drop trigger if exists trg_roast_stock_log_attach_count on public.roast_stock_log;
create trigger trg_roast_stock_log_attach_count
  before insert on public.roast_stock_log
  for each row execute function public.stock_count_attach();

drop trigger if exists trg_pack_stock_count_attach_count on public.pack_stock_count;
create trigger trg_pack_stock_count_attach_count
  before insert on public.pack_stock_count
  for each row execute function public.stock_count_attach();

-- ── When a count was last worked on ─────────────────────────────────────────
-- Its start, its last reopen, or its newest typed row, whichever is latest.
create or replace function public.stock_count_last_activity(p_stock_count_id uuid)
returns timestamptz
language sql
stable
set search_path = public, pg_temp
as $fn$
  select greatest(
           sc.started_at,
           sc.reopened_at,
           (select max(l.created_at) from public.roast_stock_log l
             where l.stock_count_id = sc.stock_count_id and not l.left_blank),
           (select max(c.counted_at) from public.pack_stock_count c
             where c.stock_count_id = sc.stock_count_id and not c.left_blank))
    from public.stock_count sc
   where sc.stock_count_id = p_stock_count_id
$fn$;

comment on function public.stock_count_last_activity(uuid) is
  'When a stock count was last worked on: its start, last reopen or newest typed row. Decides whether an open count from an earlier roast week has lapsed.';

-- ── The count's state moves one way ─────────────────────────────────────────
-- Every writer goes through this, the RPCs and a direct API call alike, so a
-- member who can count cannot forge a start time, reopen last month's count,
-- or wedge the facility behind a count dated in the future.
create or replace function public.stock_count_rules()
returns trigger
language plpgsql
set search_path = public, pg_temp
as $fn$
declare
  v_tz   text;
  v_week date;
begin
  if tg_op = 'INSERT' then
    -- A new count is open, and started now.
    new.started_at  := now();
    new.finished_at := null;  new.finished_by := null;
    new.reopened_at := null;  new.reopened_by := null;
    new.lapsed_at   := null;
    return new;
  end if;

  if new.stock_count_id <> old.stock_count_id
     or new.company_id <> old.company_id
     or new.facility_id <> old.facility_id
     or new.started_at <> old.started_at
     or new.started_by is distinct from old.started_by then
    raise exception 'A count''s facility and start cannot be changed' using errcode = 'P0001';
  end if;
  if old.lapsed_at is not null then
    raise exception 'That count lapsed and cannot be changed' using errcode = 'P0001';
  end if;

  select coalesce(nullif(f.time_zone, ''), 'Pacific/Honolulu') into v_tz
    from public.facilities f where f.facility_id = old.facility_id;
  select ws.roast_week_start into v_week from public.facility_week_starts(old.facility_id) ws;

  -- Which week an open count is in goes by its SITTING: when it was started,
  -- or reopened. A count finished this week and reopened is this week's, even
  -- if it started before the reset (review, 2026-12-06: reopened and left
  -- idle, it was refused a Finish and lapsed, and lost its finished state).
  -- Lapse: only an open count from an earlier roast week nobody is working on.
  if new.lapsed_at is not null then
    if old.finished_at is not null then
      raise exception 'Only an open count can lapse' using errcode = 'P0001';
    end if;
    if (coalesce(old.reopened_at, old.started_at) at time zone v_tz)::date >= v_week
       or public.stock_count_last_activity(old.stock_count_id) >= now() - interval '12 hours' then
      raise exception 'This count is still in use' using errcode = 'P0001';
    end if;
    new.lapsed_at   := now();
    new.finished_at := null;             new.finished_by := null;
    new.reopened_at := old.reopened_at;  new.reopened_by := old.reopened_by;
    return new;
  end if;

  -- Finish: not a count from an earlier roast week nobody has worked on for
  -- 12 hours. The next save lapses that one; finishing it would date empty
  -- shelves now from a count taken last week.
  if old.finished_at is null and new.finished_at is not null then
    if (coalesce(old.reopened_at, old.started_at) at time zone v_tz)::date < v_week
       and public.stock_count_last_activity(old.stock_count_id) < now() - interval '12 hours' then
      raise exception 'That count is from an earlier roast week. Start a new one by saving a count.' using errcode = 'P0001';
    end if;
    new.finished_at := now();
    new.reopened_at := old.reopened_at;  new.reopened_by := old.reopened_by;
    return new;
  end if;

  -- Reopen: the facility's newest count, finished this roast week. A count
  -- belongs to the week it was finished in, so one that ran past midnight
  -- into the new week and was finished there reopens.
  if old.finished_at is not null and new.finished_at is null then
    if exists (select 1 from public.stock_count s
                where s.facility_id = old.facility_id and s.started_at > old.started_at) then
      raise exception 'A newer count has been started since this one' using errcode = 'P0001';
    end if;
    if (old.finished_at at time zone v_tz)::date < v_week then
      raise exception 'That count was finished in an earlier roast week. Start a new one by saving a count.' using errcode = 'P0001';
    end if;
    new.finished_by := null;
    new.reopened_at := now();
    return new;
  end if;

  -- Anything else keeps the clock columns as they were.
  new.finished_at := old.finished_at;  new.finished_by := old.finished_by;
  new.reopened_at := old.reopened_at;  new.reopened_by := old.reopened_by;
  return new;
end
$fn$;

comment on function public.stock_count_rules() is
  'Trigger: a stock count''s state moves one way. Insert = open, started now. Update: facility and start fixed; finish and reopen stamped with now(); no finish for an open count whose sitting (started, or reopened) is from an earlier roast week and idle 12 hours; reopen only for the facility''s newest count, finished this roast week; lapse only for an open count whose sitting is from an earlier roast week and idle 12 hours; a lapsed count is history.';

drop trigger if exists trg_stock_count_rules on public.stock_count;
create trigger trg_stock_count_rules
  before insert or update on public.stock_count
  for each row execute function public.stock_count_rules();

-- ── Open: the first save of a sitting ───────────────────────────────────────
-- Returns the facility's open count, opening one if there is none. An open
-- count from an earlier roast week that nobody has worked on for 12 hours is
-- lapsed first: a count left open since last week is not this week's count,
-- but one that runs past midnight into the new week is.
create or replace function public.stock_count_open(p_facility_id text, p_by text)
returns uuid
language plpgsql
set search_path = public, pg_temp
as $fn$
declare
  v_company text;
  v_tz      text;
  v_week    date;
  v_open    public.stock_count%rowtype;
  v_id      uuid;
begin
  select f.company_id, coalesce(nullif(f.time_zone, ''), 'Pacific/Honolulu')
    into v_company, v_tz
    from public.facilities f
   where f.facility_id = p_facility_id;
  if v_company is null then
    raise exception 'Unknown facility' using errcode = 'P0002';
  end if;
  -- One at a time per facility, so a save and a Finish never cross.
  perform pg_advisory_xact_lock(hashtextextended('stock_count:' || p_facility_id, 0));
  select ws.roast_week_start into v_week from public.facility_week_starts(p_facility_id) ws;

  select * into v_open
    from public.stock_count sc
   where sc.facility_id = p_facility_id
     and sc.finished_at is null and sc.lapsed_at is null;

  if found then
    if (coalesce(v_open.reopened_at, v_open.started_at) at time zone v_tz)::date >= v_week
       or public.stock_count_last_activity(v_open.stock_count_id) >= now() - interval '12 hours' then
      return v_open.stock_count_id;
    end if;
    update public.stock_count set lapsed_at = now() where stock_count_id = v_open.stock_count_id;
  end if;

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
  'The facility''s open stock count, opened if there is none; first lapses an open count whose sitting (started, or reopened) is from an earlier roast week and that nobody has worked on for 12 hours. Runs as the caller.';

-- ── Finish: what was left blank is recorded as empty ────────────────────────
-- p_bins: [{"stock_type":"blend","id":recipe_id}, {"stock_type":"origin","id":origin_id},
--          {"stock_type":"component","id":recipe_id,"origin_id":origin_id}]
-- p_bags: [{"product_id":..., "prep":grind or null, "system_bags":n}]
-- Each item gets a 0 row only if this count has no row for it yet, so a
-- count typed after the list was drawn, or an item already recorded empty at
-- an earlier finish, is left as it is. A product counted as one shelf covers
-- its grinds, and a grind counted covers the product's unsplit row. Only the
-- company's own recipes, coffees and products are written. Each blank is
-- dated at its pile's last save in this sitting (see the header).
create or replace function public.stock_count_finish(p_stock_count_id uuid, p_bins jsonb, p_bags jsonb, p_by text)
returns jsonb
language plpgsql
set search_path = public, pg_temp
as $fn$
declare
  v_sc      public.stock_count%rowtype;
  v_bins    integer := 0;
  v_n       integer := 0;
  v_bags    integer := 0;
  v_sitting timestamptz;
  v_recipes timestamptz;
  v_coffee  timestamptz;
begin
  select * into v_sc from public.stock_count where stock_count_id = p_stock_count_id;
  if not found then
    raise exception 'That count was not found' using errcode = 'P0002';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('stock_count:' || v_sc.facility_id, 0));
  select * into v_sc from public.stock_count where stock_count_id = p_stock_count_id for update;
  if v_sc.finished_at is not null or v_sc.lapsed_at is not null then
    raise exception 'This count is already finished' using errcode = 'P0001';
  end if;

  v_sitting := coalesce(v_sc.reopened_at, v_sc.started_at);
  select coalesce(max(l.created_at), v_sitting) into v_recipes
    from public.roast_stock_log l
   where l.stock_count_id = v_sc.stock_count_id and not l.left_blank
     and l.stock_type = 'blend' and l.created_at >= v_sitting;
  select coalesce(max(l.created_at), v_sitting) into v_coffee
    from public.roast_stock_log l
   where l.stock_count_id = v_sc.stock_count_id and not l.left_blank
     and l.stock_type in ('origin', 'component') and l.created_at >= v_sitting;

  insert into public.roast_stock_log
         (stock_type, blend_id, origin_id, facility_id, company_id, lbs_in_stock, created_by, updated_by, left_blank, created_at)
  select x.stock_type,
         case when x.stock_type = 'origin' then null else x.id end,
         case when x.stock_type = 'blend' then null when x.stock_type = 'origin' then x.id else x.origin_id end,
         v_sc.facility_id, v_sc.company_id, 0, p_by, p_by, true,
         case when x.stock_type = 'blend' then v_recipes else v_coffee end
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
         (company_id, facility_id, product_id, coffee_prep, counted_bags, system_bags, reason, counted_by, left_blank, counted_at)
  select v_sc.company_id, v_sc.facility_id, x.product_id, x.prep, 0,
         greatest(0, coalesce(x.system_bags, 0)),
         case when greatest(0, coalesce(x.system_bags, 0)) <> 0 then 'Left blank: recorded as empty when the count was finished' end,
         p_by, true, now()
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
          -- One shelf counted whole covers every grind of it; a grind
          -- counted covers the product's unsplit row.
          and (x.prep is null or c.coffee_prep is null or c.coffee_prep = x.prep));
  get diagnostics v_bags = row_count;

  update public.stock_count
     set finished_at = now(), finished_by = p_by
   where stock_count_id = v_sc.stock_count_id;
  get diagnostics v_n = row_count;
  if v_n <> 1 then
    raise exception 'The count could not be finished' using errcode = 'P0001';
  end if;

  return jsonb_build_object('bins', v_bins, 'bags', v_bags);
end
$fn$;

comment on function public.stock_count_finish(uuid, jsonb, jsonb, text) is
  'Finishes an open stock count: records the listed items as empty (0, left_blank) where this count has no row for them yet, then closes it. Runs as the caller, so bins need roast_stock.edit and bags pack.count.';

-- ── Reopen: add what was missed ─────────────────────────────────────────────
-- Only the facility's newest count, only when it was finished this roast
-- week, and only when nothing else is open (stock_count_rules and the
-- one-open index).
create or replace function public.stock_count_reopen(p_stock_count_id uuid, p_by text)
returns uuid
language plpgsql
set search_path = public, pg_temp
as $fn$
declare
  v_sc public.stock_count%rowtype;
  v_n  integer;
begin
  select * into v_sc from public.stock_count where stock_count_id = p_stock_count_id;
  if not found then
    raise exception 'That count was not found' using errcode = 'P0002';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('stock_count:' || v_sc.facility_id, 0));
  select * into v_sc from public.stock_count where stock_count_id = p_stock_count_id for update;
  if v_sc.finished_at is null then
    raise exception 'This count is not finished' using errcode = 'P0001';
  end if;

  update public.stock_count
     set finished_at = null, reopened_by = p_by
   where stock_count_id = v_sc.stock_count_id;
  get diagnostics v_n = row_count;
  if v_n <> 1 then
    raise exception 'The count could not be reopened' using errcode = 'P0001';
  end if;
  return v_sc.stock_count_id;
end
$fn$;

comment on function public.stock_count_reopen(uuid, text) is
  'Reopens the facility''s newest stock count when it was finished this roast week, so what was missed can be added and the finish asked again. Runs as the caller.';

-- ── The per-coffee plan takes the newest count, never a sum ─────────────────
-- roast_detail (read by roast_origin_plan_recompute) added up every origin
-- count and every blend count of the week. A count reopened to correct a bin,
-- or a figure re-typed to confirm it, is a second row for the same bin, so the
-- bin read double. Now the newest row per coffee, and per recipe bin times its
-- share, as roast_detail_by_blend reads them. Everything else is prod's live
-- definition read back with pg_get_viewdef on 2026-12-06, the two sums
-- replaced textually and asserted to match once each.
-- 🔴 pg_get_viewdef DROPS security_invoker, so it is restated.
create or replace view public.roast_detail
  with (security_invoker = true) as
 WITH facility_params AS (
         SELECT f.facility_id,
            f.company_id,
            COALESCE(NULLIF(f.time_zone, ''::text), 'Pacific/Honolulu'::text) AS timezone,
            COALESCE(( SELECT cp.value_number::integer AS value_number
                   FROM company_parameters cp
                  WHERE cp.parameter_id = 'RF1iFWjOh7'::text AND cp.facility_id = f.facility_id
                 LIMIT 1), 4) AS roast_reset_day,
            COALESCE(( SELECT cp.value_number
                   FROM company_parameters cp
                  WHERE cp.parameter_id = '761fd894'::text AND cp.facility_id = f.facility_id
                 LIMIT 1), 25::numeric) AS charge_weight,
            COALESCE(( SELECT cp.value_number
                   FROM company_parameters cp
                  WHERE cp.parameter_id = '1de271df'::text AND cp.facility_id = f.facility_id
                 LIMIT 1), 0.82) AS retention_rate
           FROM facilities f
        ), calc AS (
         SELECT fp.facility_id,
            fp.company_id,
            fp.timezone,
            fp.charge_weight,
            fp.retention_rate,
            (CURRENT_TIMESTAMP AT TIME ZONE fp.timezone)::date - (EXTRACT(dow FROM (CURRENT_TIMESTAMP AT TIME ZONE fp.timezone)::date)::integer - fp.roast_reset_day + 7) % 7 AS roast_week_start
           FROM facility_params fp
        ), origin_facility AS (
         SELECT DISTINCT rc.coffee_item AS origin,
            f.facility_id,
            f.company_id
           FROM recipe_components rc
             JOIN roast_recipes rr ON rc.recipe_id = rr.recipe_id
             JOIN facilities f ON f.company_id = rr.company_id AND (rr.facility_id IS NULL OR rr.facility_id = f.facility_id)
        ), per_origin AS (
         SELECT of2.origin,
            of2.facility_id,
            of2.company_id,
            COALESCE(( SELECT rsl.lbs_in_stock
                   FROM roast_stock_log rsl
                  WHERE rsl.stock_type = 'origin'::text AND rsl.origin_id = of2.origin AND rsl.facility_id = of2.facility_id AND (rsl.created_at AT TIME ZONE c.timezone)::date >= c.roast_week_start
                  ORDER BY rsl.created_at DESC
                 LIMIT 1), 0::numeric) + COALESCE(( SELECT sum(nb.lbs_in_stock * rc.percentage) AS sum
                   FROM recipe_components rc
                     CROSS JOIN LATERAL ( SELECT rsl.lbs_in_stock
                           FROM roast_stock_log rsl
                          WHERE rsl.stock_type = 'blend'::text AND rsl.blend_id = rc.recipe_id AND rsl.facility_id = of2.facility_id AND (rsl.created_at AT TIME ZONE c.timezone)::date >= c.roast_week_start
                          ORDER BY rsl.created_at DESC
                         LIMIT 1) nb
                  WHERE rc.coffee_item = of2.origin), 0::numeric) AS in_stock_roasted,
            COALESCE(( SELECT sum(od.quantity * p.weight_lbs * rc.percentage) AS sum
                   FROM order_details od
                     JOIN orders o ON od.order_id = o.order_id
                     JOIN products p ON od.product_id = p.product_id
                     JOIN recipe_components rc ON p.recipe_id = rc.recipe_id
                  WHERE rc.coffee_item = of2.origin AND o.order_status = 'Open'::text AND o.facility_id = of2.facility_id), 0::numeric) AS total_ordered,
            COALESCE(( SELECT sum(rl.roasted_weight) AS sum
                   FROM roast_log rl
                  WHERE rl.origin_id = of2.origin AND rl."charged?" = true AND rl.roast_date >= c.roast_week_start AND rl.facility_id = of2.facility_id), 0::numeric) + COALESCE(( SELECT sum(rl.roasted_weight * rc.percentage) AS sum
                   FROM roast_log rl
                     JOIN roast_recipes rr ON rl.recipe_id = rr.recipe_id
                     JOIN recipe_components rc ON rl.recipe_id = rc.recipe_id
                  WHERE rr.roast_type = 'Pre-Blend'::text AND rc.coffee_item = of2.origin AND rl."charged?" = true AND rl.roast_date >= c.roast_week_start AND rl.facility_id = of2.facility_id), 0::numeric) AS total_roasted,
            c.retention_rate,
            COALESCE(( SELECT avg(rl.charge_weight_lbs) AS avg
                   FROM ( SELECT roast_log.charge_weight_lbs
                           FROM roast_log
                          WHERE roast_log.origin_id = of2.origin AND roast_log.facility_id = of2.facility_id AND roast_log.charge_weight_lbs > 0::numeric
                          ORDER BY roast_log.roast_date DESC
                         LIMIT 5) rl), c.charge_weight, 25::numeric) AS effective_charge_weight
           FROM origin_facility of2
             JOIN calc c ON c.facility_id = of2.facility_id
        )
 SELECT (origin || '-'::text) || facility_id AS roast_detail_id,
    origin,
    facility_id,
    company_id,
    in_stock_roasted,
    total_roasted,
    total_ordered,
    GREATEST(0::numeric, total_ordered - in_stock_roasted - total_roasted) AS final_roasted_weight,
    GREATEST(0::numeric, total_ordered - in_stock_roasted - total_roasted) / NULLIF(retention_rate, 0::numeric) AS green_to_roast,
    GREATEST(0::numeric, total_ordered - in_stock_roasted - total_roasted) / NULLIF(retention_rate, 0::numeric) / NULLIF(effective_charge_weight, 0::numeric) AS roasts_remaining
   FROM per_origin;

-- roast_origin_plan is maintained: make it recompute.
insert into public.roast_plan_dirty (facility_id, reason)
select f.facility_id, 'stock counts are sessions; the per-coffee plan takes the newest count'
  from public.facilities f;

revoke all on function public.stock_count_open(text, text) from public, anon;
revoke all on function public.stock_count_finish(uuid, jsonb, jsonb, text) from public, anon;
revoke all on function public.stock_count_reopen(uuid, text) from public, anon;
revoke all on function public.stock_count_attach() from public, anon;
revoke all on function public.stock_count_rules() from public, anon;
revoke all on function public.stock_count_last_activity(uuid) from public, anon;
grant execute on function public.stock_count_last_activity(uuid) to authenticated, service_role;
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
  if not exists (select 1 from pg_trigger
                  where tgrelid = 'public.stock_count'::regclass and tgname = 'trg_stock_count_rules'
                    and not tgisinternal and tgenabled = 'O') then
    raise exception 'the stock count rules trigger is missing or disabled';
  end if;
  if position('sum(rsl.lbs_in_stock)' in pg_get_viewdef('public.roast_detail'::regclass, true)) > 0 then
    raise exception 'roast_detail still adds up the week''s counts of a coffee';
  end if;
  if (select c.reloptions from pg_class c join pg_namespace ns on ns.oid = c.relnamespace
       where ns.nspname = 'public' and c.relname = 'roast_detail') is distinct from ARRAY['security_invoker=true'] then
    raise exception 'roast_detail lost security_invoker';
  end if;
  if exists (select 1 from pg_proc where proname in ('stock_count_open', 'stock_count_finish', 'stock_count_reopen', 'stock_count_attach', 'stock_count_rules', 'stock_count_last_activity')
               and pronamespace = 'public'::regnamespace and prosecdef) then
    raise exception 'a stock count function runs as its owner; they must run as the caller';
  end if;
  if position('pg_advisory_xact_lock' in pg_get_functiondef('public.stock_count_attach()'::regprocedure)) = 0
     or position('clock_timestamp()' in pg_get_functiondef('public.stock_count_attach()'::regprocedure)) = 0 then
    raise exception 'a save can still race a Finish: the attach trigger takes no lock or keeps its transaction''s time';
  end if;
  if position('(old.finished_at at time zone v_tz)::date < v_week' in pg_get_functiondef('public.stock_count_rules()'::regprocedure)) = 0 then
    raise exception 'reopen is not decided by the week the count was finished in';
  end if;
  if (length(pg_get_functiondef('public.stock_count_rules()'::regprocedure))
      - length(replace(pg_get_functiondef('public.stock_count_rules()'::regprocedure), '(coalesce(old.reopened_at, old.started_at) at time zone v_tz)::date', '')))
     / length('(coalesce(old.reopened_at, old.started_at) at time zone v_tz)::date') <> 2
     or position('(coalesce(v_open.reopened_at, v_open.started_at) at time zone v_tz)::date' in pg_get_functiondef('public.stock_count_open(text, text)'::regprocedure)) = 0 then
    raise exception 'lapse and finish are not decided by the count''s sitting (its start, or its last reopen)';
  end if;
  if position('f.company_id = new.company_id' in pg_get_functiondef('public.stock_count_attach()'::regprocedure)) = 0 then
    raise exception 'a row naming another tenant''s facility can still take that facility''s count lock';
  end if;
  raise notice 'verified: stock_count with RLS, one open per facility and its rules trigger, rows attached by trigger under the count lock, reopen by the finish''s week, lapse and finish by the sitting, the lock only for the row''s own facility, functions run as the caller, anon shut out, roast_detail takes the newest count';
end $$;

commit;
