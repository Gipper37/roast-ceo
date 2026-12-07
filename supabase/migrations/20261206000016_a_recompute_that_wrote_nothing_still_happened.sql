-- a recompute that wrote nothing still happened
--
-- roast_plan_stale and roast_origin_plan_stale asked "is there a dirty row
-- newer than the newest plan row?". For a facility whose recompute writes zero
-- rows there IS no newest plan row, so the comparison fell back to -infinity
-- and the answer was YES, always. The read path then recomputed inline on every
-- load for as long as writes kept the queue fed -- the convoy 20261206000014
-- just bounded, re-armed from the other end.
--
-- Measured on prod before this migration: roast_plan_dirty seeded for
-- shopify-test-facility-001, then an uncontended roast_plan_fresh (216 ms),
-- then roast_plan_stale STILL true. The cron drain (job 32, every minute)
-- deletes the dirty rows by id, so the window is bounded by a minute rather
-- than unbounded -- but inside it every reader pays, and for a BUSY facility
-- that transiently has no plan rows the writes refill the queue faster than
-- the drain empties it.
--
-- Two of six prod facilities have zero plan rows today, both legitimately
-- (Social Hour's Nashville facility, 0 orders; a demo tenant, 3). The reason to
-- fix it is the shape, not the instance: a watermark that only exists when
-- there was output cannot record that a no-op ran.
--
-- 🔴 THE FIRST DRAFT OF THIS MIGRATION USED ONE ROW PER FACILITY WITH A
-- COLUMN PER GRAIN, AND THAT INTRODUCED A DEADLOCK. Three review lenses found
-- it independently and it reproduced on a restore of this schema: the row was
-- shared by two grains held apart by two different advisory locks, so the
-- one-minute drain and an origin-grain page read could close a cycle, and the
-- 40P01 escapes roast_origin_plan_fresh's lock_not_available handler. It is a
-- row per (facility_id, grain) for that reason. The long comment in
-- roast_plan_recompute is the record of it.
--
-- Nothing is backfilled. greatest() keeps the old max(computed_at) answer
-- alongside the new one, so day one behaviour is identical.
--
-- Bodies for all four functions were taken verbatim from pg_get_functiondef on
-- prod and edited by anchored replacement; nothing was retyped.

begin;

set local lock_timeout = '5s';
set local statement_timeout = '120s';
set local search_path = public, pg_temp;

-- 1. the watermark: one row per facility PER GRAIN.
create table public.roast_plan_watermark (
  facility_id text not null
              references public.facilities (facility_id) on delete cascade,
  grain       text not null check (grain in ('recipe','origin')),
  computed_at timestamptz not null,
  primary key (facility_id, grain)
);

alter table public.roast_plan_watermark enable row level security;

-- 🔴 NOT DECORATION. `public` carries a default ACL owned by postgres granting
-- `authenticated` SELECT, INSERT, UPDATE, DELETE, REFERENCES and MAINTAIN on
-- every new table in the schema, so a bare CREATE TABLE here would let any
-- logged-in user of any tenant forge another tenant's watermark -- making their
-- roast plan look permanently fresh, or forcing it to recompute on every read.
-- roast_plan_dirty and roast_plan_drift are closed the same way; this copies
-- their posture. RLS is on with no policies, so even a future stray GRANT reads
-- nothing.
revoke all on table public.roast_plan_watermark from public, anon, authenticated;

comment on table public.roast_plan_watermark is
  'When each GRAIN of a facility''s roast plan was last recomputed, including '
  'recomputes that wrote no rows. roast_plan/roast_origin_plan.computed_at '
  'cannot answer that: an empty plan has no row to carry a timestamp, so the '
  'staleness tests read -infinity and every page load recomputed. One row per '
  '(facility_id, grain) and never one row with a column per grain -- the grains '
  'are mutually excluded by different advisory locks, so a shared row closes a '
  'deadlock cycle between the drain and a page read. Written by '
  'roast_plan_recompute and roast_origin_plan_recompute, read by '
  'roast_plan_stale and roast_origin_plan_stale, all four SECURITY DEFINER; no '
  'tenant has any privilege here.';

-- 2. the two recomputes record that they ran
CREATE OR REPLACE FUNCTION public.roast_plan_recompute(p_facility_id text)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_rows   int;
  v_roast  date;
  v_orders date;
begin
  select w.roast_week_start, w.orders_week_start
    into v_roast, v_orders
    from public.facility_week_starts(p_facility_id) w;

  if v_roast is null then
    return 0;
  end if;

  -- 🔴 THE LOCK BELONGS HERE, NOT IN THE CALLER. This is the delete-then-
  -- insert, so this is where mutual exclusion has to be. Same key as
  -- roast_plan_fresh, so a page read and the drain serialise against each
  -- other instead of each holding a private lock. Taken AFTER the null
  -- guard: hashtext of null is null, and locking on null errors.
  perform pg_advisory_xact_lock(hashtext('roast_plan_fresh:' || p_facility_id));

  delete from public.roast_plan where facility_id = p_facility_id;

  insert into public.roast_plan (
    facility_id, recipe_id, roast_blend_id, company_id,
    in_stock_roasted, total_ordered, total_roasted, roasted_left,
    roasts_remaining, avg_weekly_lbs, backstock_buffer_pct, buffer_target,
    effective_target, buffer_left, weekly_target_override,
    roast_week_start, orders_week_start, computed_at
  )
  select
    r.facility_id, r.recipe_id, r.roast_blend_id, r.company_id,
    r.in_stock_roasted, r.total_ordered, r.total_roasted, r.roasted_left,
    r.roasts_remaining, r.avg_weekly_lbs, r.backstock_buffer_pct, r.buffer_target,
    r.effective_target, r.buffer_left, r.weekly_target_override,
    v_roast, v_orders, now()
  from public.roast_detail_by_blend(p_facility_id) r
  where r.company_id is not null;

  get diagnostics v_rows = row_count;

  -- 🔴 ONE ROW PER (facility, grain), AND THE SPLIT IS THE WHOLE POINT.
  -- A single row per facility carrying a column per grain turned that row into
  -- a lock SHARED by two grains that are held apart by two DIFFERENT advisory
  -- locks -- so it closed a cycle. roast_plan_drain and roast_plan_reconcile
  -- recompute both grains for a facility in ONE transaction: they write the row
  -- under the recipe lock, hold it to COMMIT, then ask for the origin lock. A
  -- page read holding the origin lock then waits on that row, and Postgres
  -- killed one of them with 40P01 -- which escapes roast_origin_plan_fresh's
  -- `when lock_not_available` handler and rolls back the drain's whole pass,
  -- its `delete from roast_plan_dirty` included.
  -- Measured on a restore of this schema: with one shared row an origin-grain
  -- read behind a recipe-grain recompute took 1,022 ms and then DISCARDED its
  -- own recompute (a stale row it had just deleted was still served); per
  -- grain the same interleaving takes 21 ms and lands. Without the table at
  -- all: 14 ms. Per grain, each row is only ever written while holding THAT
  -- grain's advisory lock, so there is one lock order and no cycle.
  --
  -- now() is the transaction's start. 🔴 THAT IS NOT A SAFETY PROOF, and an
  -- earlier draft of this comment claimed it was: a writer whose transaction
  -- began BEFORE this one but commits AFTER the SELECT above has an enqueued_at
  -- earlier than this watermark and data this recompute never saw, so its dirty
  -- row can be marked satisfied. That hole is PRE-EXISTING -- roast_plan
  -- .computed_at is now() and has always been compared this way -- and closing
  -- it needs the watermark to record the queue id consumed rather than a time.
  -- Recorded, not fixed here.
  --
  -- The `exists` guard stops the common case: the drain works off
  -- roast_plan_dirty, which has no FK, so it can legitimately name a facility
  -- deleted after being enqueued, and an unguarded insert would 23503 and roll
  -- back the pass. 🔴 The guard is a check, NOT a fence -- a facilities DELETE
  -- still uncommitted when the guard reads raises 23503 when it commits,
  -- because the FK re-reads under FOR KEY SHARE. Demonstrated. So the violation
  -- is caught too: a bookkeeping row for a facility that is going away is worth
  -- nothing, and must never cost a drain pass.
  begin
    insert into public.roast_plan_watermark as w (facility_id, grain, computed_at)
    select p_facility_id, 'recipe', now()
     where exists (select 1 from public.facilities f where f.facility_id = p_facility_id)
        on conflict (facility_id, grain) do update set computed_at = now();
  exception when foreign_key_violation then
    null;
  end;

  return v_rows;
end;
$function$;

CREATE OR REPLACE FUNCTION public.roast_origin_plan_recompute(p_facility_id text)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare v_rows int;
begin
  if p_facility_id is null then
    return 0;
  end if;

  -- 🔴 THE LOCK BELONGS HERE, NOT IN THE CALLER. This is the delete-then-
  -- insert, so this is where mutual exclusion has to be. Same key as
  -- roast_origin_plan_fresh, so a page read and the drain serialise against each
  -- other instead of each holding a private lock. Taken AFTER the null
  -- guard: hashtext of null is null, and locking on null errors.
  perform pg_advisory_xact_lock(hashtext('roast_origin_plan_fresh:' || p_facility_id));

  with live as (
    select d.facility_id, d.origin, d.roast_detail_id, d.company_id,
           d.in_stock_roasted, d.total_roasted, d.total_ordered,
           d.final_roasted_weight, d.green_to_roast, d.roasts_remaining
      from public.roast_detail d
     where d.facility_id = p_facility_id
  ),
  gone as (
    -- Reads `live`, NOT roast_detail again. An origin that stopped existing
    -- must leave, and only within this facility.
    delete from public.roast_origin_plan p
     where p.facility_id = p_facility_id
       and not exists (
         select 1 from live l where l.origin is not distinct from p.origin
       )
    returning 1
  ),
  upserted as (
    insert into public.roast_origin_plan as p
      (facility_id, origin, roast_detail_id, company_id, in_stock_roasted,
       total_roasted, total_ordered, final_roasted_weight, green_to_roast,
       roasts_remaining, computed_at)
    select l.facility_id, l.origin, l.roast_detail_id, l.company_id,
           l.in_stock_roasted, l.total_roasted, l.total_ordered,
           l.final_roasted_weight, l.green_to_roast, l.roasts_remaining, now()
      from live l
    on conflict (facility_id, origin) do update
      set roast_detail_id      = excluded.roast_detail_id,
          company_id           = excluded.company_id,
          in_stock_roasted     = excluded.in_stock_roasted,
          total_roasted        = excluded.total_roasted,
          total_ordered        = excluded.total_ordered,
          final_roasted_weight = excluded.final_roasted_weight,
          green_to_roast       = excluded.green_to_roast,
          roasts_remaining     = excluded.roasts_remaining,
          computed_at          = now()
    returning p.facility_id
  )
  select (select count(*) from upserted) into v_rows;

  -- The other grain's own row, keyed by its own grain so the two never share a
  -- tuple. See roast_plan_recompute for why that matters, why the insert is
  -- guarded on facilities, and why the 23503 is caught anyway.
  begin
    insert into public.roast_plan_watermark as w (facility_id, grain, computed_at)
    select p_facility_id, 'origin', now()
     where exists (select 1 from public.facilities f where f.facility_id = p_facility_id)
        on conflict (facility_id, grain) do update set computed_at = now();
  exception when foreign_key_violation then
    null;
  end;

  return v_rows;
end;
$function$;

-- 3. the two staleness tests stop depending on there being output
CREATE OR REPLACE FUNCTION public.roast_plan_stale(p_facility_id text)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select exists (
    select 1
      from public.roast_plan_dirty d
     where d.facility_id = p_facility_id
       -- 🔴 TWO SOURCES, BECAUSE ONE OF THEM ONLY EXISTS WHEN THERE WAS
       -- OUTPUT. max(computed_at) is NULL for a facility whose recompute
       -- legitimately wrote no rows, so this comparison fell back to -infinity
       -- and every read of such a facility recomputed again. greatest()
       -- ignores NULLs, so the watermark answers when the plan is empty and
       -- either answers once both exist -- and the old arm is KEPT rather than
       -- replaced, so a facility not yet recomputed since this migration still
       -- grades correctly with nothing backfilled.
       -- The grain filter is not optional: see roast_plan_recompute.
       and d.enqueued_at > coalesce(
             greatest(
               (select w.computed_at from public.roast_plan_watermark w
                 where w.facility_id = p_facility_id
                   and w.grain = 'recipe'),
               (select max(p.computed_at) from public.roast_plan p
                 where p.facility_id = p_facility_id)
             ),
             '-infinity'::timestamptz)
  );
$function$;

CREATE OR REPLACE FUNCTION public.roast_origin_plan_stale(p_facility_id text)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select exists (
    select 1
      from public.roast_plan_dirty d
     where d.facility_id = p_facility_id
       -- 🔴 TWO SOURCES, BECAUSE ONE OF THEM ONLY EXISTS WHEN THERE WAS
       -- OUTPUT. max(computed_at) is NULL for a facility whose recompute
       -- legitimately wrote no rows, so this comparison fell back to -infinity
       -- and every read of such a facility recomputed again. greatest()
       -- ignores NULLs, so the watermark answers when the plan is empty and
       -- either answers once both exist -- and the old arm is KEPT rather than
       -- replaced, so a facility not yet recomputed since this migration still
       -- grades correctly with nothing backfilled.
       -- The grain filter is not optional: see roast_plan_recompute.
       and d.enqueued_at > coalesce(
             greatest(
               (select w.computed_at from public.roast_plan_watermark w
                 where w.facility_id = p_facility_id
                   and w.grain = 'origin'),
               (select max(p.computed_at) from public.roast_origin_plan p
                 where p.facility_id = p_facility_id)
             ),
             '-infinity'::timestamptz)
  );
$function$;

-- 4. verify. Catalog and prosrc only. 🔴 NOT because CREATE OR REPLACE FUNCTION
--    locks callers out -- it does not, and an earlier draft of this comment
--    claimed it did -- but because a recompute here would stretch this
--    transaction by seconds while holding both grains' advisory locks for every
--    facility it touched, and a migration has no business being the thing a
--    page read queues behind. Behaviour is proven in the rehearsal instead, on
--    a restore of this schema where facilities can be seeded freely.
do $verify$
declare
  v_n    int;
  v_rls  boolean;
  v_priv text;
  v_fk   int;
  v_ck   int;
  v_pk   text;
begin
  if to_regclass('public.roast_plan_watermark') is null then
    raise exception 'roast_plan_watermark was not created';
  end if;

  select c.relrowsecurity into v_rls
    from pg_class c where c.oid = 'public.roast_plan_watermark'::regclass;
  if not v_rls then raise exception 'roast_plan_watermark has RLS disabled'; end if;

  -- 🔴 ALL SIX privileges the schema default ACL grants, not the four obvious
  -- ones: it also grants REFERENCES and MAINTAIN, and an unrevoked REFERENCES
  -- lets a tenant pin rows via a foreign key of their own.
  foreach v_priv in array array['SELECT','INSERT','UPDATE','DELETE','REFERENCES','MAINTAIN']
  loop
    if has_table_privilege('authenticated', 'public.roast_plan_watermark', v_priv) then
      raise exception 'authenticated holds % on roast_plan_watermark; the schema default ACL was not revoked', v_priv;
    end if;
    if has_table_privilege('anon', 'public.roast_plan_watermark', v_priv) then
      raise exception 'anon holds % on roast_plan_watermark', v_priv;
    end if;
  end loop;

  -- 🔴 THE CONTROL THAT MUST PASS. Without it the loop proves only that
  -- has_table_privilege can return false -- which it also does for a misspelled
  -- table or a role that does not exist.
  if not has_table_privilege('authenticated', 'public.roast_plan', 'SELECT') then
    raise exception 'control failed: authenticated cannot SELECT roast_plan, so the privilege probe above proves nothing';
  end if;

  -- the shape that prevents the deadlock: the grain is IN the key
  select string_agg(a.attname, ',' order by k.ord) into v_pk
    from pg_constraint c
    cross join lateral unnest(c.conkey) with ordinality as k(att, ord)
    join pg_attribute a on a.attrelid = c.conrelid and a.attnum = k.att
   where c.conrelid = 'public.roast_plan_watermark'::regclass and c.contype = 'p';
  if v_pk is distinct from 'facility_id,grain' then
    raise exception 'roast_plan_watermark primary key is (%), expected (facility_id,grain) -- one row per facility shares a lock between two grains and deadlocks the drain', coalesce(v_pk,'none');
  end if;

  select count(*) into v_ck from pg_constraint
   where conrelid = 'public.roast_plan_watermark'::regclass and contype = 'c';
  if v_ck < 1 then raise exception 'roast_plan_watermark has no check constraint on grain'; end if;

  select count(*) into v_fk from pg_constraint
   where conrelid = 'public.roast_plan_watermark'::regclass and contype = 'f'
     and confrelid = 'public.facilities'::regclass;
  if v_fk <> 1 then raise exception 'expected exactly 1 FK to facilities, found %', v_fk; end if;

  -- 🔴 EVERY prosrc TEST BELOW STRIPS -- COMMENTS FIRST. The previous draft
  -- asserted position('greatest(' in p.prosrc) > 0, and this file's own comment
  -- contains the word greatest() -- so the one assertion that graded the actual
  -- fix was satisfied by prose. A grep over source reads comments as code.
  create temp table v_src on commit drop as
    select p.proname,
           regexp_replace(p.prosrc, '--[^' || chr(10) || ']*', '', 'g') as code
      from pg_proc p join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public'
       and p.proname in ('roast_plan_recompute','roast_origin_plan_recompute',
                         'roast_plan_stale','roast_origin_plan_stale');

  select count(*) into v_n from v_src where position('roast_plan_watermark' in code) > 0;
  if v_n <> 4 then raise exception 'expected 4 functions whose CODE references roast_plan_watermark, found %', v_n; end if;

  -- both readers greatest() the watermark against the kept fallback
  select count(*) into v_n from v_src
   where proname in ('roast_plan_stale','roast_origin_plan_stale')
     and position('greatest(' in code) > 0
     and position('max(p.computed_at)' in code) > 0;
  if v_n <> 2 then raise exception 'expected both staleness tests to greatest() the watermark against max(computed_at) IN CODE, found %', v_n; end if;

  -- both writers guard, and both catch the 23503 the guard cannot prevent
  select count(*) into v_n from v_src
   where proname in ('roast_plan_recompute','roast_origin_plan_recompute')
     and position('exists (select 1 from public.facilities' in code) > 0
     and position('foreign_key_violation' in code) > 0;
  if v_n <> 2 then raise exception 'expected both recomputes to guard the watermark write AND catch foreign_key_violation, found %', v_n; end if;

  -- 🔴 GRAIN SEPARATION ON ALL FOUR, writers included. The previous draft
  -- checked only the two readers, so a writer-side grain swap shipped green.
  select count(*) into v_n from v_src
   where (proname in ('roast_plan_recompute','roast_plan_stale')
          and position('''recipe''' in code) > 0 and position('''origin''' in code) = 0)
      or (proname in ('roast_origin_plan_recompute','roast_origin_plan_stale')
          and position('''origin''' in code) > 0 and position('''recipe''' in code) = 0);
  if v_n <> 4 then
    raise exception 'expected all 4 functions to name their OWN grain and only their own, found % -- a crossed grain makes one grain answer for the other', v_n;
  end if;

  -- security properties unchanged on all four
  select count(*) into v_n
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public'
     and p.proname in ('roast_plan_recompute','roast_origin_plan_recompute',
                       'roast_plan_stale','roast_origin_plan_stale')
     and p.prosecdef
     and p.proconfig @> array['search_path=public, pg_temp']
     and has_function_privilege('authenticated', p.oid, 'EXECUTE');
  if v_n <> 4 then raise exception 'expected 4 definer functions with search_path pinned and authenticated EXECUTE, found %', v_n; end if;

  select count(*) into v_n
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public'
     and p.proname in ('roast_plan_stale','roast_origin_plan_stale')
     and p.provolatile = 's';
  if v_n <> 2 then raise exception 'expected both staleness tests to stay STABLE, found %', v_n; end if;

  raise notice 'roast_plan_watermark: pk (facility_id,grain) so the grains share no row, closed to authenticated and anon on all six default-ACL privileges (control: authenticated CAN select roast_plan), 1 FK + grain check; all four bodies graded on COMMENT-STRIPPED code, each naming only its own grain, both writers guarding and catching 23503';
end
$verify$;

commit;
