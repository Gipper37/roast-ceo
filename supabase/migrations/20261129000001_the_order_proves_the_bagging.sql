-- The order proves the bagging.
--
-- A drum is emptied by `pack_run_source`, and the only thing that writes
-- `pack_run_source` is a bagging session somebody logged. MCR logged its first
-- in October. So on 2026-11-28 the drum picker offered 1,333 drums holding
-- 69,362 lbs, of which 1,299 had never had a single pound drawn -- not because
-- FIFO failed, but because FIFO was never asked. Measured the same day:
--
--     month   roasted   on orders   recorded as bagged
--     Jun      14,087      13,225                   0%
--     Jul      10,809      11,740                   0%
--     Aug      13,118       4,932                   0%
--     Sep       9,906      10,641                   0%
--     Oct      12,352       9,909                   0%
--     Nov      12,065      12,263                  30%
--
-- Orders track roasts within a few points. Bagging sessions never will, because
-- logging one is a chore and shipping an order is the business. So the order is
-- the evidence: coffee that shipped was bagged, whether or not anyone said so.
--
-- 🔴 WHAT THIS DOES NOT CLAIM. An order does not empty a drum -- it empties the
-- shelf. The chain is drum -> bagging -> shelf -> order, and both ends of it
-- already exist and already run oldest-first: `pack_run_source` (88 drums,
-- 3,636 lbs) and `pack_run_allocation` (125 order lines, via
-- `allocate_line_from_stock`). Neither is wrong. Both are starved, because each
-- waits on a logged session. This fills in the session the order implies, and
-- changes neither FIFO.
--
-- The session therefore stops being the bookkeeping and becomes what it is good
-- at: this lot code, from that drum, bagged by that person. A traceability
-- statement. An inferred run makes no such claim and must never be mistaken for
-- one, which is what sections 4 and 5 are about.
--
-- Owner, 2026-11-28, on putting inferred links in the recall data: *"no i want
-- it to go into the recall data. if someone needs to see it there in the food
-- safety panel we have a confirmation flow for an admin to confirm the data."*
-- He is right that the flow exists -- `trace.reconcile` / `trace.waive` already
-- do exactly this one level up the chain, for roasts with no green behind them
-- (`unsourced_green_queue`, `attribute_unsourced_roasts`,
-- `waive_roast_shortfall`). Green -> roast is reconciled that way today;
-- roast -> bag is the gap this closes, and it is deliberately built in that
-- same shape rather than a new one.

begin;

-- ─────────────────────────────────────────────────────────────────────────────
-- 1. Provenance, and the admin's signature on it
-- ─────────────────────────────────────────────────────────────────────────────
--
-- 🔴 A SECOND KIND OF ROW IN `pack_run` RE-MEANS EVERY READER OF IT. Eleven
-- database functions, one view and eighteen app files read this table. The
-- column is worth nothing on its own; sections 4 and 5 are the actual work, and
-- the reason the column is NOT NULL with a default is so that no reader can
-- ever meet an inferred run and see a NULL it was not written to expect.

alter table public.pack_run
  add column if not exists origin text not null default 'observed',
  add column if not exists implied_by_order_detail_id text,
  add column if not exists confirmed_at timestamptz,
  add column if not exists confirmed_by text,
  add column if not exists confirm_note text,
  -- An inferred run whose evidence went away (the line deleted, the order voided
  -- or cancelled, the line filled from a recorded session) is MARKED, never
  -- deleted: a draft recall, a finalised one and the admin's signature all point
  -- at this row, and a lot code that vanished would leave them pointing at
  -- nothing. Its draws are released so the drums are free.
  add column if not exists withdrawn_at timestamptz,
  add column if not exists withdrawn_reason text;

do $$
begin
  if not exists (select 1 from pg_constraint
                  where conrelid = 'public.pack_run'::regclass
                    and conname = 'pack_run_origin_known') then
    alter table public.pack_run
      add constraint pack_run_origin_known
      check (origin in ('observed','inferred'));
  end if;

  -- Evidence is required of an inferred run and forbidden of an observed one.
  -- Without this an inferred run could exist with nothing to point at, which is
  -- an assertion with no source -- the exact thing the confirmation flow is
  -- there to prevent.
  if not exists (select 1 from pg_constraint
                  where conrelid = 'public.pack_run'::regclass
                    and conname = 'pack_run_inferred_names_its_evidence') then
    alter table public.pack_run
      add constraint pack_run_inferred_names_its_evidence
      check ((origin = 'inferred') = (implied_by_order_detail_id is not null));
  end if;

  -- A confirmation without a confirmer is a tick nobody signed.
  if not exists (select 1 from pg_constraint
                  where conrelid = 'public.pack_run'::regclass
                    and conname = 'pack_run_confirmation_is_signed') then
    alter table public.pack_run
      add constraint pack_run_confirmation_is_signed
      check ((confirmed_at is null) = (confirmed_by is null));
  end if;

  -- Only a guess can be withdrawn; a recorded session is voided by a person.
  if not exists (select 1 from pg_constraint
                  where conrelid = 'public.pack_run'::regclass
                    and conname = 'pack_run_only_inferred_is_withdrawn') then
    alter table public.pack_run
      add constraint pack_run_only_inferred_is_withdrawn
      check (withdrawn_at is null or origin = 'inferred');
  end if;

  -- And a withdrawal always says why.
  if not exists (select 1 from pg_constraint
                  where conrelid = 'public.pack_run'::regclass
                    and conname = 'pack_run_withdrawal_says_why') then
    alter table public.pack_run
      add constraint pack_run_withdrawal_says_why
      check ((withdrawn_at is null) = (withdrawn_reason is null));
  end if;
end $$;

-- 🔴 IDEMPOTENCE IS A CONSTRAINT, NOT A CODE PATH. The inference will be run
-- again -- by a cron, by an admin, by me debugging it -- and the one unforgivable
-- outcome is two inferred runs for one order line, because that double-drains
-- the drums and double-counts the recall scope. A partial unique index makes a
-- second attempt fail loudly instead of quietly doubling the shelf.
--
-- It counts VOIDED runs too, deliberately: voiding an inferred run is an admin
-- rejecting that inference, and the drain must not quietly recreate it.
create unique index if not exists pack_run_one_inferred_per_line
  on public.pack_run (implied_by_order_detail_id)
  where origin = 'inferred';

create index if not exists pack_run_inferred_unconfirmed
  on public.pack_run (company_id, packed_on)
  where origin = 'inferred' and confirmed_at is null;

comment on column public.pack_run.origin is
  'observed = somebody bagged this and said so. inferred = an order shipped and '
  'the coffee must have come from somewhere. Never equal for traceability.';
-- 🔴 DELIBERATELY NOT A FOREIGN KEY. A real FK would either block deleting an
-- order line or cascade the bagging record away with it, and both are wrong: the
-- coffee was bagged whatever later happens to the paperwork, and re-meaning order
-- deletion is not this migration's business. Instead the drain in section 3
-- redraws an inferred run in place when its line changes, and marks it
-- withdrawn when its line goes away.
comment on column public.pack_run.implied_by_order_detail_id is
  'The order line that is the evidence for an inferred run. The run exists '
  'because this shipped. Soft reference on purpose: see the migration.';

-- ─────────────────────────────────────────────────────────────────────────────
-- 2. The draw learns to stand at a date
-- ─────────────────────────────────────────────────────────────────────────────
--
-- 🔴 THE OLD SIGNATURE IS DROPPED, NOT LEFT BESIDE THE NEW ONE. Adding a
-- defaulted seventh parameter with CREATE OR REPLACE does not replace the
-- six-parameter function, it creates a second one -- and then every existing
-- six-argument call matches both and fails as ambiguous. Dropping first is what
-- keeps `close_pack_run`'s call working untouched.
--
-- The body below is `pg_get_functiondef` of the live function. Its edits, each
-- commented where it sits: the signature (p_as_of, p_yield_inferred,
-- p_settled_only); the shelf read from _roasts_on_shelf instead of the gated
-- roasts_available_to_pack, with the as-of and settled-only clauses; the
-- per-component take-back in both ratio loops; the final take-back pass; and the
-- "unavailable" list recomputed after it. The gate moved to pack_draw_plan.
-- Nothing else was retyped.
drop function if exists public.pack_draw_plan(text, text, numeric, integer, text, text[]);

-- 🔴 SPLIT INTO A WORKER AND A GATE. The scheduled drain in section 3 runs with
-- no signed-in user, and this function's first act was to refuse anyone whose
-- companies did not include the one asked about -- so under pg_cron every tick
-- would have raised 'Not your company.' and inferred nothing, with the cron log
-- as the only witness. Caught in rehearsal. The worker has no gate and no client
-- can execute it; the gate keeps the old name and signature, so close_pack_run,
-- previewDraw and every other caller are untouched.
CREATE OR REPLACE FUNCTION public._pack_draw_plan_core(p_company_id text, p_recipe_id text, p_lbs numeric, p_days integer DEFAULT 180, p_facility_id text DEFAULT NULL::text, p_only_roast_log_ids text[] DEFAULT NULL::text[], p_as_of date DEFAULT NULL::date, p_yield_inferred boolean DEFAULT false, p_settled_only boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_type        text;
  v_draw        jsonb := '[]'::jsonb;
  v_taken       numeric := 0;
  v_need        numeric;
  v_basis       text := 'fifo';
  v_restricted  boolean := p_only_roast_log_ids is not null
                           and cardinality(p_only_roast_log_ids) > 0;
  v_unavailable jsonb := '[]'::jsonb;
  c             record;
  b             record;
begin
  -- No company check here: this is the worker. The gate is pack_draw_plan,
  -- below, and execute on this is revoked from every client role.
  if coalesce(p_lbs, 0) <= 0 or p_recipe_id is null then
    return jsonb_build_object('draw', '[]'::jsonb, 'taken', 0,
                              'shortfall', greatest(coalesce(p_lbs, 0), 0), 'basis', 'none',
                              'restricted', v_restricted, 'unavailable', '[]'::jsonb);
  end if;

  select roast_type into v_type from public.roast_recipes
   where recipe_id = p_recipe_id and company_id = p_company_id;

  -- Resolved here, once, rather than handed out as an id for a caller to look
  -- up: coffee_inventory.origin is the name, rl.origin_id is a foreign key.
  --
  -- The restriction lands HERE, on the shelf itself, rather than on the two
  -- selection loops below. Filtering the shelf is what makes "these drums and
  -- no others" true for every path through this function at once -- the ratio
  -- loop, the top-up loop, and the shortfall that falls out of both.
  create temp table _avail on commit drop as
    select r.roast_log_id, r.roast_date, r.remaining_lbs, rl.origin_id,
           r.recipe_id,
           coalesce(ci.origin, nullif(rl.coffee_name_snapshot, '')) as origin_name
      from public._roasts_on_shelf(p_company_id, p_days, p_facility_id) r
      join public.roast_log rl on rl.roast_log_id = r.roast_log_id
      left join public.coffee_inventory ci on ci.origin_id = rl.origin_id
     where (r.recipe_id = p_recipe_id
            -- A post-blend parent is never roasted; its coffee sits on roasts
            -- logged against its component recipes. The subquery is empty for
            -- an ordinary recipe, so the shelf is unchanged for everyone else.
            or r.recipe_id in (select rc.component_recipe_id
                                 from public.recipe_components rc
                                where rc.recipe_id = p_recipe_id
                                  and rc.component_recipe_id is not null))
       and r.remaining_lbs > 0.01
       and (not v_restricted or r.roast_log_id = any(p_only_roast_log_ids))
       -- 🔴 YOU CANNOT BAG AN ORDER FROM COFFEE ROASTED AFTER IT SHIPPED.
       -- p_days is a window measured back from TODAY: the right question for a
       -- packer at the shelf, the wrong one for inferring a draw for a June
       -- order, which without this would be filled from August's drums. NULL
       -- for every interactive caller, so their shelf is unchanged.
       and (p_as_of is null or r.roast_date::date <= p_as_of)
       -- 🔴 A GUESS NEVER LANDS ON A ROAST STILL IN THE ROASTER. A charge creates
       -- its roast_log row at once with an estimated weight, so it is on the
       -- shelf before it is dropped -- and a drain tick in that window pinned
       -- it, after which the roaster's Discard was refused. A roast is settled
       -- once it is saved to a session, imported, or weighed.
       -- (the same rule _settle_drums and _settle_overdrawn use for what a
       -- drum holds; written differently, a saved roast with charged? off was
       -- offered here and swept off there, and the drain spun -- review 2)
       and (not p_settled_only
            or (coalesce(rl."charged?", false) and rl.roast_date is not null
                and (rl.session_id is not null
                     or rl.external_roast_id is not null
                     or rl.measured_roasted_weight is not null)))
     order by r.roast_date asc;

  -- Named and not on the shelf: already bagged, emptied, out of the p_days
  -- window, at another facility, on another recipe, or not this company's at
  -- all. The screen needs to say WHICH, so return the ids rather than a flag.
  if v_restricted then
    select coalesce(jsonb_agg(x), '[]'::jsonb) into v_unavailable
      from unnest(p_only_roast_log_ids) x
     where x not in (select roast_log_id from _avail);
  end if;

  -- ── A parent drawn from its children, in their shares ───────────────────
  --
  -- 🔴 BY RECIPE, NOT BY ORIGIN, and that distinction is the whole reason this
  -- branch exists. MB DK and MB LT are PRE-BLENDS: their drums are mixed green
  -- charged as one, so a drum carries no single origin to match a ratio
  -- against. Matching the parent's 50/50 on `origin_id` finds nothing and the
  -- draw falls through to FIFO, which would happily put five pounds of dark
  -- roast in a bag that is supposed to be half light.
  --
  -- So a recipe built from recipes takes its shares from the CHILDREN'S
  -- roasts: half the pounds off MB DK's drums, half off MB LT's.
  if exists (select 1 from public.recipe_components
              where recipe_id = p_recipe_id
                and component_recipe_id is not null
                and coalesce(percentage, 0) > 0) then
    v_basis := 'recipe-ratio';
    for c in
      select component_recipe_id as child_recipe_id, percentage
        from public.recipe_components
       where recipe_id = p_recipe_id
         and component_recipe_id is not null
         and coalesce(percentage, 0) > 0
       order by percentage desc
    loop
      v_need := round(p_lbs * c.percentage, 2);
      for b in select * from _avail
                where recipe_id = c.child_recipe_id and remaining_lbs > 0.01
                order by roast_date asc
      loop
        exit when v_need <= 0.001;
        declare v_take numeric := least(b.remaining_lbs, v_need);
        begin
          v_draw := v_draw || jsonb_build_object(
            'roast_log_id', b.roast_log_id, 'lbs_used', v_take,
            'roast_date', b.roast_date, 'origin_id', b.origin_id,
            'origin_name', b.origin_name,
            'share', round(c.percentage * 100)::int,
            'reason', 'recipe ratio');
          update _avail set remaining_lbs = remaining_lbs - v_take where roast_log_id = b.roast_log_id;
          v_need  := v_need - v_take;
          v_taken := v_taken + v_take;
        end;
      end loop;
      -- 🔴 THIS COMPONENT TAKES BACK ITS OWN SHARE FROM GUESSES BEFORE ANY
      -- OTHER COMPONENT TOPS IT UP. Otherwise a recorded Maui Blend session whose
      -- Dark drums guesses held got its whole weight from Light, and a recall on
      -- the Dark green missed those bags. (Found in review, 2026-11-29.)
      if p_yield_inferred and v_need > 0.001 then
        for b in select * from public._yieldable_drums(p_company_id, array[c.child_recipe_id], null,
                                                       p_days, p_facility_id, p_only_roast_log_ids,
                                                       p_as_of, v_draw)
        loop
          exit when v_need <= 0.001;
          declare v_take numeric := least(b.yieldable, v_need);
          begin
            v_draw := v_draw || jsonb_build_object(
              'roast_log_id', b.roast_log_id, 'lbs_used', v_take,
              'roast_date', b.roast_date, 'origin_id', b.origin_id,
              'origin_name', b.origin_name,
              'share', round(c.percentage * 100)::int,
              'reason', 'yields an inferred draw');
            v_need  := v_need - v_take;
            v_taken := v_taken + v_take;
          end;
        end loop;
      end if;
    end loop;
  elsif v_type = 'Post-Blend' and exists (
      select 1 from public.recipe_components
       where recipe_id = p_recipe_id and coalesce(percentage, 0) > 0) then
    v_basis := 'ratio';
    for c in
      select coffee_item, percentage from public.recipe_components
       where recipe_id = p_recipe_id and coalesce(percentage, 0) > 0
       order by percentage desc
    loop
      v_need := round(p_lbs * c.percentage, 2);
      for b in select * from _avail where origin_id = c.coffee_item and remaining_lbs > 0.01
                order by roast_date asc
      loop
        exit when v_need <= 0.001;
        declare v_take numeric := least(b.remaining_lbs, v_need);
        begin
          v_draw := v_draw || jsonb_build_object(
            'roast_log_id', b.roast_log_id, 'lbs_used', v_take,
            'roast_date', b.roast_date, 'origin_id', b.origin_id,
            'origin_name', b.origin_name,
            'share', round(c.percentage * 100)::int,
            'reason', 'ratio');
          update _avail set remaining_lbs = remaining_lbs - v_take where roast_log_id = b.roast_log_id;
          v_need  := v_need - v_take;
          v_taken := v_taken + v_take;
        end;
      end loop;
      -- 🔴 THIS COMPONENT TAKES BACK ITS OWN SHARE FROM GUESSES BEFORE ANY
      -- OTHER COMPONENT TOPS IT UP. Otherwise a recorded Maui Blend session whose
      -- Dark drums guesses held got its whole weight from Light, and a recall on
      -- the Dark green missed those bags. (Found in review, 2026-11-29.)
      if p_yield_inferred and v_need > 0.001 then
        for b in select * from public._yieldable_drums(p_company_id, array[p_recipe_id] || array(select rc.component_recipe_id from public.recipe_components rc where rc.recipe_id = p_recipe_id and rc.component_recipe_id is not null), c.coffee_item,
                                                       p_days, p_facility_id, p_only_roast_log_ids,
                                                       p_as_of, v_draw)
        loop
          exit when v_need <= 0.001;
          declare v_take numeric := least(b.yieldable, v_need);
          begin
            v_draw := v_draw || jsonb_build_object(
              'roast_log_id', b.roast_log_id, 'lbs_used', v_take,
              'roast_date', b.roast_date, 'origin_id', b.origin_id,
              'origin_name', b.origin_name,
              'share', round(c.percentage * 100)::int,
              'reason', 'yields an inferred draw');
            v_need  := v_need - v_take;
            v_taken := v_taken + v_take;
          end;
        end loop;
      end if;
    end loop;
  end if;

  v_need := round(p_lbs - v_taken, 2);
  if v_need > 0.001 then
    for b in select * from _avail where remaining_lbs > 0.01
                order by roast_date asc
    loop
      exit when v_need <= 0.001;
      declare v_take numeric := least(b.remaining_lbs, v_need);
      begin
        v_draw := v_draw || jsonb_build_object(
          'roast_log_id', b.roast_log_id, 'lbs_used', v_take,
          'roast_date', b.roast_date, 'origin_id', b.origin_id,
          'origin_name', b.origin_name,
          'reason', case when v_restricted then 'named'
                         when v_basis = 'ratio' then 'topped up' else 'fifo' end);
        update _avail set remaining_lbs = remaining_lbs - v_take where roast_log_id = b.roast_log_id;
        v_need  := v_need - v_take;
        v_taken := v_taken + v_take;
      end;
    end loop;
  end if;

  -- ── What a recorded session may take back from a guess ──────────────────
  --
  -- 🔴 WHAT A PERSON RECORDED OUTRANKS WHAT WAS INFERRED. An inferred run is a
  -- guess at which drum an order's coffee came from, and FIFO with a 7-day lead
  -- can spend the very drum a bagger then stands at. Rehearsed, that left 6 of
  -- the 84 real sessions with no drum trail at all -- a lot with bags on the
  -- shelf that no recall could reach. So a recorded session that is still short
  -- after the shelf may take from drums inferred runs have claimed, nearest its
  -- own date first. The caller then withdraws enough of those runs
  -- (`_settle_drums`) and the drain infers them again from what is left.
  --
  -- Read-only here, like the rest of the plan, so a preview shows exactly what
  -- closing will do. Never for an inferred event: a guess cannot displace a guess.
  --
  -- The room on a drum is the smaller of what guesses hold on it and what is
  -- physically left once recorded sessions and this plan are counted, so the
  -- drum can never end up drawn past what was roasted.
  if p_yield_inferred and round(p_lbs - v_taken, 2) > 0.001 then
    v_need := round(p_lbs - v_taken, 2);
    for b in select * from public._yieldable_drums(
               p_company_id,
               array[p_recipe_id] || array(select rc.component_recipe_id from public.recipe_components rc
                                            where rc.recipe_id = p_recipe_id
                                              and rc.component_recipe_id is not null),
               null, p_days, p_facility_id, p_only_roast_log_ids, p_as_of, v_draw)
    loop
      exit when v_need <= 0.001;
      declare v_take numeric := least(b.yieldable, v_need);
      begin
        v_draw := v_draw || jsonb_build_object(
          'roast_log_id', b.roast_log_id, 'lbs_used', v_take,
          'roast_date', b.roast_date, 'origin_id', b.origin_id,
          'origin_name', b.origin_name,
          'reason', 'yields an inferred draw');
        v_need  := v_need - v_take;
        v_taken := v_taken + v_take;
      end;
    end loop;
  end if;

  -- 🔴 A NAMED DRUM THIS PLAN DRAWS IS NOT "UNAVAILABLE". The list above was
  -- taken from the shelf before the plan could take back an inferred claim, so
  -- a drum the bagger named, that a drain tick then claimed for a shipped order,
  -- would be drawn AND reported as gone -- the screen would tell the packer the
  -- drum they are standing at is not there. Recomputed now that the plan is made.
  if v_restricted then
    select coalesce(jsonb_agg(x), '[]'::jsonb) into v_unavailable
      from unnest(p_only_roast_log_ids) x
     where x not in (select roast_log_id from _avail)
       and x not in (select e->>'roast_log_id' from jsonb_array_elements(v_draw) e)
       -- nor one only guesses hold: it is on the floor, and a session may have it
       and not (p_yield_inferred and exists (
             select 1 from public.pack_run_source s
               join public.pack_run pr on pr.pack_run_id = s.pack_run_id
              where s.roast_log_id = x and pr.origin = 'inferred'
                and pr.voided_at is null and s.lbs_used > 0.01));
  end if;

  drop table if exists _avail;

  select coalesce(jsonb_agg(d order by d->>'roast_date'), '[]'::jsonb) into v_draw
    from (
      select jsonb_build_object(
               'roast_log_id', e->>'roast_log_id',
               'lbs_used',     round(sum((e->>'lbs_used')::numeric), 2),
               'roast_date',   min(e->>'roast_date'),
               'origin_id',    min(e->>'origin_id'),
               'origin_name',  min(e->>'origin_name'),
               'share',        max((e->>'share')::int),
               -- max(): 'topped up' beats 'ratio' beats 'named' beats 'fifo',
               -- so a folded row names the weaker basis rather than flattering
               -- itself.
               'reason',       max(e->>'reason')) as d
        from jsonb_array_elements(v_draw) e
       group by e->>'roast_log_id'
    ) folded;

  return jsonb_build_object(
    'draw', v_draw, 'taken', round(v_taken, 2),
    'shortfall', round(greatest(p_lbs - v_taken, 0), 2), 'basis', v_basis,
    -- True when the bagger named drums, so the screen can explain a shortfall
    -- as "you named 20.5 lbs" rather than "the shelf is empty".
    'restricted', v_restricted,
    'unavailable', v_unavailable);
end;
$function$;

revoke all on function public._pack_draw_plan_core(text, text, numeric, integer, text, text[], date, boolean, boolean) from public, anon, authenticated;

CREATE OR REPLACE FUNCTION public.pack_draw_plan(p_company_id text, p_recipe_id text, p_lbs numeric, p_days integer DEFAULT 180, p_facility_id text DEFAULT NULL::text, p_only_roast_log_ids text[] DEFAULT NULL::text[], p_as_of date DEFAULT NULL::date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  -- The gate, unchanged in substance from the function it replaces: the only
  -- line that moved is the one that was always the gate.
  if p_company_id is null or p_company_id not in (select auth_company_ids()) then
    raise exception 'Not your company.' using errcode = 'insufficient_privilege';
  end if;
  -- Every caller of the gate is a recorded session (close_pack_run and the
  -- packer's preview), so every one of them outranks an inferred draw.
  return public._pack_draw_plan_core(p_company_id, p_recipe_id, p_lbs, p_days,
                                     p_facility_id, p_only_roast_log_ids, p_as_of,
                                     true, false);
end;
$function$;

-- 🔴 AND ITS GRANTS, STATED, NOT INHERITED. The DROP took prod's ACL with it
-- (authenticated and service_role, never anon); left to default privileges,
-- a database whose defaults differ hands the gate to anon. The verify block
-- below caught exactly that on the rehearsal database.
revoke all on function public.pack_draw_plan(text, text, numeric, integer, text, text[], date) from public, anon;
grant execute on function public.pack_draw_plan(text, text, numeric, integer, text, text[], date) to authenticated, service_role;

-- The DROP above took the live function's comment with it; this restores it,
-- with the one thing that changed.
comment on function public.pack_draw_plan(text, text, numeric, integer, text, text[], date) is
  'Work out which roast batches a bagging run draws from. FIFO, or ratio-by-recipe for a '
  'post-blend. p_only_roast_log_ids restricts the shelf to the drums the bagger named: the '
  'draw is FIFO within them and stops when they run dry, returning a real shortfall rather '
  'than spilling onto coffee nobody named. A recorded session may take back what an '
  'inferred run claimed on those drums; p_as_of stands the shelf at a past date.';




-- ─────────────────────────────────────────────────────────────────────────────
-- 3. One date-ordered history of every draw
-- ─────────────────────────────────────────────────────────────────────────────
--
-- 🔴 WHY THIS IS A REPLAY AND NOT "INFER FROM HERE ON". The first draft started
-- at the roastery's first recorded session (27 Oct for MCR) and drew each order
-- from the shelf as it stood. Rehearsed on the restored prod data, it put 95% of
-- inferred pounds on coffee roasted more than 90 days before the order shipped.
-- The 84 REAL sessions turned out to do the same thing already, live on prod: 73%
-- of their pounds on drums roasted 90+ days earlier, oldest cited 20 May.
--
-- FIFO was never wrong. The SHELF was: no drum had ever been emptied before the
-- first session, so every drum since May read full, and oldest-first spends that
-- phantom stock first. The only cure is to account for every pound that left, in
-- the order it left. Replayed that way from May, 62% of inferred pounds land on
-- coffee roasted within 7 days of shipping, 73% within 14, and none on coffee
-- more than 90 days old -- against 73% on 90+-day drums for the real sessions
-- today. (An earlier draft of this comment said 95% and 99%. Those came from a
-- partial run in which most events were short: a survivor's ratio.)
--
-- Owner, 2026-11-28, both answered on that evidence: account for all history
-- ("will all history work. if so go with that"), and re-draw the 84 sessions.
--
-- So this section replays two kinds of event, interleaved by date:
--   * a fulfilled order line nobody logged bagging for -> an inferred run
--   * a recorded session whose FIFO picks were made on phantom stock -> redrawn
-- A session keeps everything a human observed (bags, lot code, product, who
-- bagged it, when). Only the drum attribution changes, because FIFO guessed it.
-- The app never stored whether a bagger hand-picked a drum, so a genuine hand
-- pick is re-guessed too; the owner accepted that knowing it.

-- ── what a redraw replaces is archived, never destroyed ─────────────────────
create table if not exists public.pack_run_source_superseded (
  pack_run_source_id text,
  pack_run_id        text not null,
  roast_log_id       text,
  lbs_used           numeric,
  created_at         timestamptz,
  superseded_at      timestamptz not null default now(),
  reason             text not null,
  -- A withdrawn inferred run is deleted, so the archive is the only place its
  -- identity survives: which lot code, and which order line implied it.
  lot_code                   text,
  implied_by_order_detail_id text,
  -- 🔴 THE WHOLE RUN AS IT STOOD, plus who it went to. A row per drum says
  -- which coffee; only this says how many bags of what, packed when, for which
  -- customer and order, and who had signed it -- the questions a recall asks.
  run_snapshot               jsonb
);
create index if not exists pack_run_source_superseded_run
  on public.pack_run_source_superseded (pack_run_id);

-- The queue of sessions to redraw, and the record of each one done. It is also
-- where the old green snapshot is kept: a recall asks what was in the bag, and
-- the answer this migration replaces is evidence of what the record used to say.
create table if not exists public.pack_run_redraw (
  pack_run_id               text primary key references public.pack_run (pack_run_id),
  queued_at                 timestamptz not null default now(),
  redrawn_at                timestamptz,
  green_snapshot_superseded jsonb,
  -- The drums a bagger NAMED for a session closed while the backfill was still
  -- running, so its redraw keeps them. (The 84 sessions queued here at
  -- migration time never stored theirs; the owner accepted that.)
  named_roast_log_ids       text[]
);

-- 🔴 Neither table is a client surface. RLS on with no policy, and the default
-- table grants Supabase hands every new public table taken back: only the
-- definer functions in this file read or write them.
alter table public.pack_run_source_superseded enable row level security;
alter table public.pack_run_redraw            enable row level security;
revoke all on public.pack_run_source_superseded from anon, authenticated;
revoke all on public.pack_run_redraw            from anon, authenticated;

-- Every closed, live, recorded session with a drum trail is queued once. A
-- session closed after this migration draws on a shelf that the replay is
-- making true, so it is not queued; an open one has nothing to redraw yet.
insert into public.pack_run_redraw (pack_run_id, green_snapshot_superseded)
select p.pack_run_id, p.green_snapshot
  from public.pack_run p
 where p.origin = 'observed' and p.closed_at is not null and p.voided_at is null
   and exists (select 1 from public.pack_run_source s where s.pack_run_id = p.pack_run_id)
on conflict (pack_run_id) do nothing;

-- (Defined here, after pack_run_redraw exists: a plain SQL function's body is
-- checked when it is created. The draw plan in section 2 calls it at run time.)
-- What a recorded session may take back from guesses, drum by drum, nearest
-- the draw's date first. The room on a drum is the smaller of what guesses hold
-- on it and what is physically left once recorded sessions and this plan
-- (p_taken) are counted, so the drum can never end up drawn past what was
-- roasted. Read-only; the caller's writer settles it.
create or replace function public._yieldable_drums(
  p_company_id text, p_recipe_ids text[], p_origin_id text, p_days int,
  p_facility_id text, p_only text[], p_as_of date, p_taken jsonb)
returns table (roast_log_id text, roast_date timestamp without time zone,
               origin_id text, origin_name text, yieldable numeric)
language sql
stable
as $function$
  select d.roast_log_id, d.roast_date, d.origin_id, d.origin_name,
         least(d.inferred_lbs, d.roasted_lbs - d.observed_lbs - coalesce(a.taken, 0))
    from (
      select rl.roast_log_id, rl.roast_date, rl.origin_id,
             coalesce(ci.origin, nullif(rl.coffee_name_snapshot, '')) as origin_name,
             coalesce(rl.measured_roasted_weight, rl.roasted_weight, 0)::numeric as roasted_lbs,
             coalesce(sum(s.lbs_used) filter (where pr.origin = 'observed'), 0) as observed_lbs,
             coalesce(sum(s.lbs_used) filter (where pr.origin = 'inferred'), 0) as inferred_lbs
        from public.roast_log rl
        left join public.coffee_inventory ci on ci.origin_id = rl.origin_id
        join public.pack_run_source s on s.roast_log_id = rl.roast_log_id
        join public.pack_run pr on pr.pack_run_id = s.pack_run_id and pr.voided_at is null
       where rl.company_id = p_company_id
         and rl.recipe_id = any (p_recipe_ids)
         and (p_origin_id is null or rl.origin_id = p_origin_id)
         and (p_facility_id is null or rl.facility_id = p_facility_id)
         and rl.roast_date >= (current_date - p_days)
         and (p_as_of is null or rl.roast_date::date <= p_as_of)
         and (p_only is null or cardinality(p_only) = 0 or rl.roast_log_id = any (p_only))
         -- the same exclusion the shelf applies, so the two agree
         and not exists (select 1 from public.pack_run_redraw q
                           where q.pack_run_id = s.pack_run_id and q.redrawn_at is null)
       group by rl.roast_log_id, rl.roast_date, rl.origin_id, ci.origin,
                rl.coffee_name_snapshot, rl.measured_roasted_weight, rl.roasted_weight
      having coalesce(sum(s.lbs_used) filter (where pr.origin = 'inferred'), 0) > 0.01
    ) d
    left join (select e->>'roast_log_id' as rid, sum((e->>'lbs_used')::numeric) as taken
                 from jsonb_array_elements(coalesce(p_taken, '[]'::jsonb)) e group by 1) a
           on a.rid = d.roast_log_id
   where least(d.inferred_lbs, d.roasted_lbs - d.observed_lbs - coalesce(a.taken, 0)) > 0.01
   order by d.roast_date desc, d.roast_log_id
$function$;

revoke all on function public._yieldable_drums(text, text[], text, int, text, text[], date, jsonb) from public, anon, authenticated;

-- ── an order line, as evidence of a bagging ────────────────────────────────
--
-- 🔴 ONE DEFINITION, read by inference AND by the follow-up of every run it made.
-- The rehearsal's line-edit tests found inferred runs that outlived their
-- evidence -- a cancelled order, a quantity cut, a deleted line -- and, worst,
-- a revise-and-reissue or a mixed-case recount whose replacement lines were
-- inferred too, so one shipment was drawn from the drums twice (273 lb against
-- one order in one test). The test for "this line still implies a bagging" has
-- to be the very test that made the run, or the two drift and the drain either
-- loops or lets a stale run stand.
--
-- What it says about each line:
--   bags / lbs   what is left for a guess to account for: the line's quantity
--                less what recorded sessions' bags are allocated to it, the
--                pounds in proportion. A line half filled from the shelf keeps
--                a guess for the other half -- the review found 90 shipped bags
--                on prod that a whole-line rule would have left with no trail.
--   fulfilled    Packed, Delivered or Shipped -- the app's own set
--                (lib/orders/baggedStock.ts ALLOCATE_STATUSES). Leaving Shipped
--                out dropped every order shipped from the Shipping tab out of
--                every recall.
--   reversed     voided or cancelled: it did not go out as recorded.
--   usable       has a quantity, a weight and a recipe to draw.
--
-- No date bound on purpose: the replay's start moves forward with time, and a
-- line falling out of the window must not read as a line that went away. Plain
-- SQL, every name qualified, no SET, so the planner can inline it.
create or replace function public._line_evidence(p_company_id text)
returns table (order_detail_id text, order_id text, at date, product_id text,
               facility_id text, recipe_id text, coffee_prep text, customer_id text,
               bags numeric, lbs numeric,
               fulfilled boolean, reversed boolean, usable boolean)
language sql
stable
as $function$
  select od.order_detail_id, o.order_id, o.order_date, od.product_id,
         coalesce(od.facility_id, o.facility_id),
         -- 🔴 THE LINE'S RECIPE, ELSE THE PRODUCT'S. Before September most of
         -- MCR's lines carry no recipe_id -- July has none -- but their product
         -- does, for 98% of May, June and July. Without this the early history
         -- cannot be attributed, its drums are never drained, and the phantom
         -- stock this whole section exists to remove survives.
         coalesce(od.recipe_id, pd.recipe_id), od.coffee_prep, od.customer_id,
         greatest(od.quantity - coalesce(al.bags, 0), 0),
         case when od.quantity > 0
              then round(od.roasted_weight::numeric
                         * greatest(od.quantity - coalesce(al.bags, 0), 0) / od.quantity, 4)
              else 0 end,
         o.order_status in ('Packed', 'Delivered', 'Shipped'),
         o.voided_at is not null or o.order_status = 'Canceled',
         od.roasted_weight > 0 and od.quantity > 0
           and coalesce(od.recipe_id, pd.recipe_id) is not null
           -- 🔴 and it has a date: a NULL order date made every drain call
           -- raise, which stopped the drain for every roastery (review 2).
           and o.order_date is not null
    from public.order_details od
    join public.orders o on o.order_id = od.order_id
    left join public.products pd on pd.product_id = od.product_id
    left join lateral (
      select sum(a.bags) as bags from public.pack_run_allocation a
       where a.order_detail_id = od.order_detail_id and a.released_at is null) al on true
   where od.company_id = p_company_id
$function$;

revoke all on function public._line_evidence(text) from public, anon, authenticated;

-- The lines a NEW inferred run may be made from. A NULL status is not evidence
-- the coffee left, so it is not inferred from (an earlier draft excluded
-- Canceled and nothing else, and put 10 inferred runs on Open orders).
create or replace function public._inferable_lines(p_company_id text)
returns table (order_detail_id text, at date, product_id text, facility_id text,
               lbs numeric, recipe_id text, qty numeric, customer_id text,
               coffee_prep text)
language sql
stable
as $function$
  select e.order_detail_id, e.at, e.product_id, e.facility_id, e.lbs, e.recipe_id,
         e.bags, e.customer_id, e.coffee_prep
    from public._line_evidence(p_company_id) e
   where e.fulfilled and not e.reversed and e.usable and e.bags > 0
$function$;

revoke all on function public._inferable_lines(text) from public, anon, authenticated;

-- ── taking a guess's coffee back ────────────────────────────────────────────
--
-- 🔴 AN INFERRED RUN IS NEVER DELETED. The first cut of this deleted a stale
-- run and inferred a new one; the review showed what that cost: a draft recall
-- triggered on its lot could no longer finalise, a finalised recall's run
-- vanished and its lot code came back meaning different coffee, an admin's
-- signature was thrown away, and the archive could not say who had received
-- it. So the row stays, keeping its id and lot code, and only its draws move:
--
--   _requeue_inferred   archive its draws (they stay, uncounted, until the
--                       redraw replaces them), optionally take the line's
--                       current size, clear a signature (which applied to the
--                       old draw -- kept in the archive and in the notes), and
--                       queue it for the drain to draw again
--   _withdraw_inferred  archive and release its draws and mark it withdrawn
--
-- Both SKIP LOCKED, so a packer's session and the drain never wait on each
-- other for a guess; a run another transaction holds is left for the next
-- tick, and the sweep below finishes the job.
create or replace function public._archive_inferred(p_run_id text, p_reason text,
                                                    p_release boolean default true)
returns void
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $function$
begin
  insert into public.pack_run_source_superseded
    (pack_run_source_id, pack_run_id, roast_log_id, lbs_used, created_at, reason,
     lot_code, implied_by_order_detail_id, run_snapshot)
  select s.pack_run_source_id, pr.pack_run_id, s.roast_log_id, s.lbs_used, s.created_at,
         p_reason, pr.lot_code, pr.implied_by_order_detail_id,
         to_jsonb(pr) || jsonb_build_object(
           'customer_id', coalesce(od.customer_id, o.customer_id),
           'order_id', od.order_id, 'order_number', o.order_number)
    from public.pack_run pr
    left join public.pack_run_source s on s.pack_run_id = pr.pack_run_id
    left join public.order_details od on od.order_detail_id = pr.implied_by_order_detail_id
    left join public.orders o on o.order_id = od.order_id
   where pr.pack_run_id = p_run_id;
  -- (a run that drew nothing still leaves one archive row, with no drum)
  if p_release then
    delete from public.pack_run_source where pack_run_id = p_run_id;
  end if;
end;
$function$;

revoke all on function public._archive_inferred(text, text, boolean) from public, anon, authenticated;

create or replace function public._requeue_inferred(p_run_ids text[], p_reason text,
                                                    p_refresh boolean default false)
returns int
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $function$
declare
  r   record;
  e   record;
  v_n int := 0;
begin
  for r in
    select pr.pack_run_id, pr.company_id, pr.implied_by_order_detail_id,
           pr.confirmed_at, pr.confirmed_by, pr.green_snapshot
      from public.pack_run pr
     where pr.pack_run_id = any (coalesce(p_run_ids, '{}'::text[]))
       and pr.origin = 'inferred' and pr.voided_at is null
     order by pr.pack_run_id
       for update skip locked
  loop
    -- 🔴 THE DRUMS STAY UNTIL THE REDRAW REPLACES THEM. Releasing them here
    -- left the run with no trail until the next tick, and a recall finalised in
    -- those minutes missed its customer for good (review 2). Queued, the run's
    -- draws already stop counting on the shelf and in every settle, so nothing
    -- is lost by keeping them; the redraw archives and replaces them in one
    -- transaction, as it does for a recorded session. Archived once per queueing.
    if not exists (select 1 from public.pack_run_redraw q
                    where q.pack_run_id = r.pack_run_id and q.redrawn_at is null) then
      perform public._archive_inferred(r.pack_run_id, p_reason, false);
    end if;

    update public.pack_run
       set confirmed_at = null, confirmed_by = null, confirm_note = null,
           notes = 'Inferred from an order that shipped. Nobody recorded bagging this.'
                   || case when r.confirmed_at is not null
                           then ' It had been confirmed by ' || r.confirmed_by || ' on '
                                || to_char(r.confirmed_at, 'YYYY-MM-DD')
                                || '; what it was drawn from changed, so it needs confirming again.'
                           else '' end,
           updated_at = now()
     where pack_run_id = r.pack_run_id;

    if p_refresh then
      select * into e from public._line_evidence(r.company_id) le
       where le.order_detail_id = r.implied_by_order_detail_id;
      if found then
        update public.pack_run
           set bags = e.bags, total_lbs = e.lbs, product_id = e.product_id,
               facility_id = e.facility_id, packed_on = e.at,
               packed_at = e.at::timestamptz, coffee_prep = e.coffee_prep,
               unit_weight_lbs = public.product_bag_weight_lbs(e.product_id, null),
               withdrawn_at = null, withdrawn_reason = null
         where pack_run_id = r.pack_run_id;
      end if;
    end if;

    insert into public.pack_run_redraw (pack_run_id, green_snapshot_superseded)
    values (r.pack_run_id, r.green_snapshot)
    on conflict (pack_run_id) do update
      set queued_at = now(), redrawn_at = null,
          green_snapshot_superseded = excluded.green_snapshot_superseded;
    v_n := v_n + 1;
  end loop;
  return v_n;
end;
$function$;

revoke all on function public._requeue_inferred(text[], text, boolean) from public, anon, authenticated;

create or replace function public._withdraw_inferred(p_run_ids text[], p_reason text)
returns int
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $function$
declare
  r   record;
  v_n int := 0;
begin
  for r in
    select pr.pack_run_id from public.pack_run pr
     where pr.pack_run_id = any (coalesce(p_run_ids, '{}'::text[]))
       and pr.origin = 'inferred' and pr.voided_at is null and pr.withdrawn_at is null
     order by pr.pack_run_id
       for update skip locked
  loop
    perform public._archive_inferred(r.pack_run_id, p_reason, true);
    update public.pack_run
       set withdrawn_at = now(), withdrawn_reason = p_reason, updated_at = now()
     where pack_run_id = r.pack_run_id;
    delete from public.pack_run_redraw where pack_run_id = r.pack_run_id and redrawn_at is null;
    v_n := v_n + 1;
  end loop;
  return v_n;
end;
$function$;

revoke all on function public._withdraw_inferred(text[], text) from public, anon, authenticated;

-- ── a drum drawn past what it holds gives back guesses ──────────────────────
--
-- Called by every writer of a RECORDED session's draws, after it writes them:
-- close_pack_run, record_pack_run (whose drums and pounds the packer names
-- outright) and the replay's redraw; and by the drain's sweep. Requeues
-- inferred runs on each drum until it is no longer drawn past what it holds --
-- UNSIGNED ones first, newest first: an admin's confirmation is the last guess
-- to give way. Recorded draws are never touched: if they alone overdraw a drum,
-- that is what was recorded, and it stands.
--
-- What a drum holds, for this purpose: its weight once it is charged, dated and
-- settled (saved to a session, imported or weighed); nothing before that, so a
-- guess on a roast still in the roaster, or on one uncharged afterwards, is
-- moved off it.
create or replace function public._settle_drums(p_roast_log_ids text[], p_reason text)
returns int
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $function$
declare
  d      record;
  r      record;
  v_over numeric;
  v_n    int := 0;
begin
  for d in
    select rl.roast_log_id,
           case when coalesce(rl."charged?", false) and rl.roast_date is not null
                     and (rl.session_id is not null or rl.external_roast_id is not null
                          or rl.measured_roasted_weight is not null)
                then coalesce(rl.measured_roasted_weight, rl.roasted_weight, 0)::numeric
                else 0 end as holds
      from public.roast_log rl
     where rl.roast_log_id = any (coalesce(p_roast_log_ids, '{}'::text[]))
     order by rl.roast_log_id
  loop
    select coalesce(sum(s.lbs_used), 0) - d.holds into v_over
      from public.pack_run_source s
      join public.pack_run pr on pr.pack_run_id = s.pack_run_id
     where s.roast_log_id = d.roast_log_id and pr.voided_at is null
       and not exists (select 1 from public.pack_run_redraw q
                        where q.pack_run_id = s.pack_run_id and q.redrawn_at is null);
    continue when v_over <= 0.01;

    for r in
      select pr.pack_run_id, sum(s.lbs_used) as lbs
        from public.pack_run_source s
        join public.pack_run pr on pr.pack_run_id = s.pack_run_id
       where s.roast_log_id = d.roast_log_id
         and pr.origin = 'inferred' and pr.voided_at is null and pr.withdrawn_at is null
       group by pr.pack_run_id, pr.packed_on, pr.confirmed_at
       order by (pr.confirmed_at is not null), pr.packed_on desc, pr.pack_run_id desc
    loop
      exit when v_over <= 0.01;
      if public._requeue_inferred(array[r.pack_run_id], p_reason, false) > 0 then
        v_n    := v_n + 1;
        v_over := v_over - coalesce(r.lbs, 0);
      end if;
    end loop;
  end loop;
  return v_n;
end;
$function$;

revoke all on function public._settle_drums(text[], text) from public, anon, authenticated;

-- 🔴 THE SWEEP. Settling at write time cannot be the only guard: a guess an
-- admin is confirming at that instant is row-locked and skipped, a roast's
-- weight can be corrected down afterwards, a roast can be uncharged. Each of
-- those left a drum drawn past what it holds for good in the review. So every
-- drain step looks for any drum where guesses sit past what it holds and
-- settles it. Returns how many guesses it moved.
create or replace function public._settle_overdrawn(p_company_id text, p_limit int)
returns int
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $function$
declare
  v_drums text[];
begin
  if coalesce(p_limit, 0) <= 0 then
    return 0;
  end if;
  select array_agg(x.roast_log_id) into v_drums
    from (select rl.roast_log_id
            from public.roast_log rl
            join public.pack_run_source s on s.roast_log_id = rl.roast_log_id
            join public.pack_run pr on pr.pack_run_id = s.pack_run_id and pr.voided_at is null
           where rl.company_id = p_company_id
             and not exists (select 1 from public.pack_run_redraw q
                              where q.pack_run_id = s.pack_run_id and q.redrawn_at is null)
           group by rl.roast_log_id, rl."charged?", rl.roast_date, rl.session_id,
                    rl.external_roast_id, rl.measured_roasted_weight, rl.roasted_weight
          having sum(s.lbs_used) filter (where pr.origin = 'inferred' and pr.withdrawn_at is null) > 0.01
             and sum(s.lbs_used) > 0.01 + case
                   when coalesce(rl."charged?", false) and rl.roast_date is not null
                        and (rl.session_id is not null or rl.external_roast_id is not null
                             or rl.measured_roasted_weight is not null)
                   then coalesce(rl.measured_roasted_weight, rl.roasted_weight, 0)::numeric
                   else 0 end
           order by rl.roast_log_id
           limit p_limit) x;
  if v_drums is null then
    return 0;
  end if;
  return public._settle_drums(v_drums,
    'Redrawn: the drum it was drawn from is drawn past what it holds (a recorded '
    || 'session took it, its weight was corrected, or it was uncharged).');
end;
$function$;

revoke all on function public._settle_overdrawn(text, int) from public, anon, authenticated;

-- ── which inferred runs their order no longer matches ───────────────────────
--
-- Compared field by field against `_line_evidence`, with exactly the values a
-- run is made from, so a run the drain has just drawn is never stale.
--   withdraw  the line is gone, the order voided or cancelled, the line no
--             longer names coffee, or recorded sessions now fill all of it
--   redraw    the line still stands and has shipped, and the run no longer
--             matches it -- or was withdrawn and the line came back
--   nothing   🔴 for an order merely back to Open. Reopened is an edit, not a
--             reversal: the customer has the coffee. recall_report keeps a
--             released allocation for exactly this reason, and the first cut
--             of this broke that rule for guesses. The run stays as it was
--             until the order ships again or is cancelled.
-- A voided run is the admin's "no" and is left alone either way.
create or replace function public._stale_inferred_runs(p_company_id text, p_limit int)
returns table (pack_run_id text, action text, why text)
language sql
stable
as $function$
  select pr.pack_run_id,
         case when e.order_detail_id is null or e.reversed or not e.usable or e.bags <= 0
              then 'withdraw' else 'redraw' end,
         case when e.order_detail_id is null then 'its order line was deleted'
              when e.reversed then 'its order was voided or cancelled'
              when not e.usable then 'its order line no longer names coffee to bag'
              when e.bags <= 0 then 'recorded bagging sessions now fill its order line'
              when pr.withdrawn_at is not null then 'its order line shipped again'
              else 'its order line changed after it was inferred' end
    from public.pack_run pr
    left join public._line_evidence(p_company_id) e
           on e.order_detail_id = pr.implied_by_order_detail_id
   where pr.company_id = p_company_id
     and pr.origin = 'inferred' and pr.voided_at is null
     and (
       (pr.withdrawn_at is null
        and (e.order_detail_id is null or e.reversed or not e.usable or e.bags <= 0))
       or
       (e.order_detail_id is not null and e.fulfilled and not e.reversed and e.usable
        and e.bags > 0
        and (pr.withdrawn_at is not null
             or pr.packed_on   is distinct from e.at
             or pr.product_id  is distinct from e.product_id
             or pr.facility_id is distinct from e.facility_id
             or pr.bags        is distinct from e.bags
             or pr.total_lbs   is distinct from e.lbs
             or pr.coffee_prep is distinct from e.coffee_prep)))
   order by pr.packed_on, pr.pack_run_id
   limit greatest(p_limit, 0)
$function$;

revoke all on function public._stale_inferred_runs(text, int) from public, anon, authenticated;

-- ── the worker ───────────────────────────────────────────────────────────────
--
-- 🔴 BORN WITH NO ALLOCATION ROW, deliberately. The first draft wrote one so the
-- run would net to zero bags -- and pack_run_allocation's foreign key to
-- order_details is ON DELETE RESTRICT, which the order code leans on: a mixed
-- case that "has already drawn its bags out of stock" cannot have its count
-- changed, and that path is a REFUND on an invoiced order. Every Packed or
-- Delivered line would have become un-refundable the moment the drain reached
-- it. Instead `pack_run_remaining` (section 7) reports an inferred run's bags as
-- shipped, and the recall report (section 5) reaches the customer through the
-- order line the run already names. Nothing about order editing changes.
create or replace function public._bagging_trail_step(
  p_company_id text,
  p_limit      int default 10
) returns jsonb
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $function$
declare
  -- 🔴 THE TWO WINDOWS, both measured on MCR's restored data, 2026-11-28.
  --
  -- LEAD: an order may draw coffee roasted up to this many days AFTER it was
  -- placed. Roast-to-order means Monday's order is often Tuesday's roast, and
  -- with no lead at all 460 of 729 replayed runs came up short -- the drum that
  -- filled them was excluded for being roasted after the order date. Of those,
  -- the nearest same-recipe drum was 0-1 days later for 196, 2-3 for 99, 4-7
  -- for 114. No order column records when it was packed (production_date is set
  -- on 3 of 1,542 fulfilled orders, shipped_at on none), so this is the bound.
  -- FIFO still takes the OLDEST eligible drum, so the lead is reached for only
  -- when nothing older is left.
  c_lead_days     constant int := 7;
  -- LOOKBACK: nor may it draw coffee roasted more than this many days BEFORE.
  -- With history replayed, the oldest drum left is normally days old -- but where
  -- a recipe's coffee was never accounted for (a line with no recipe, a status
  -- that never reached Packed), unclaimed stock survives, and oldest-first would
  -- spend it on an order months later. This keeps the phantom out of reach.
  c_lookback_days constant int := 60;

  v_from      date;
  v_ev        record;
  v_stale     record;
  v_run       text;
  v_recipe    text;
  v_asof      date;
  v_days      int;
  v_plan      jsonb;
  v_draw      jsonb;
  v_snapshot  jsonb;
  v_guess     boolean;
  v_withdrawn int     := 0;
  v_refreshed int     := 0;
  v_swept     int     := 0;
  v_inferred  int     := 0;
  v_redrawn   int     := 0;
  v_reguessed int     := 0;
  v_yielded   int     := 0;
  v_taken     numeric := 0;
  v_unmet     numeric := 0;
  v_short     int     := 0;
begin
  -- 🔴 ONLY A ROASTERY THAT HAS RECORDED A BAGGING SESSION. Derived from its own
  -- adoption, not from any tenant's dates: one that has never bagged in STRATA
  -- did not ask for a queue of inferred records to sign. Today that is MCR alone.
  if not exists (select 1 from public.pack_run
                  where company_id = p_company_id and origin = 'observed' and voided_at is null) then
    return jsonb_build_object('events', 0,
                              'reason', 'this roastery has not recorded a bagging session yet');
  end if;

  -- ALL of its history that can still touch the shelf: from its first roast in
  -- STRATA, or 240 days back for a roastery whose roasts go back years -- the
  -- 180-day shelf plus the 60-day lookback, beyond which no order can reach a
  -- drum still on it. For MCR that is 5 May 2026: everything.
  v_from := greatest(
    (select min(roast_date)::date from public.roast_log where company_id = p_company_id),
    current_date - 240);

  -- 🔴 FIRST, FOLLOW THE ORDERS. A run whose line went away is withdrawn; one
  -- whose line changed (or came back) takes the line's current size and is
  -- queued to draw again. Both keep the row, its id and its lot code.
  for v_stale in select * from public._stale_inferred_runs(p_company_id, p_limit) loop
    if v_stale.action = 'withdraw' then
      v_withdrawn := v_withdrawn + public._withdraw_inferred(
        array[v_stale.pack_run_id], 'Withdrawn: ' || v_stale.why || '.');
    else
      v_refreshed := v_refreshed + public._requeue_inferred(
        array[v_stale.pack_run_id], 'Redrawn: ' || v_stale.why || '.', true);
    end if;
  end loop;

  -- THEN, any drum guesses have overdrawn.
  v_swept := public._settle_overdrawn(p_company_id, greatest(p_limit - v_withdrawn - v_refreshed, 0));

  -- A run voided while it waited in the queue will never be redrawn.
  delete from public.pack_run_redraw q
   using public.pack_run p
   where p.pack_run_id = q.pack_run_id and p.company_id = p_company_id
     and q.redrawn_at is null and (p.voided_at is not null or p.withdrawn_at is not null);

  for v_ev in
    select * from (
      -- a run queued to draw again: a recorded session whose FIFO picks were
      -- made on phantom stock, or a guess that gave way or followed its line
      select 0 as kind_rank, 'redraw'::text as kind, p.pack_run_id as ref, p.packed_on as at,
             p.product_id, p.facility_id, coalesce(p.total_lbs, 0)::numeric as lbs,
             case when p.origin = 'inferred' then coalesce(od.recipe_id, pd.recipe_id)
                  else pd.recipe_id end as recipe_id,
             null::numeric as qty, null::text as customer_id, null::text as coffee_prep,
             p.origin as run_origin, q.named_roast_log_ids
        from public.pack_run_redraw q
        join public.pack_run p on p.pack_run_id = q.pack_run_id
        left join public.products pd on pd.product_id = p.product_id
        left join public.order_details od on od.order_detail_id = p.implied_by_order_detail_id
       where p.company_id = p_company_id and q.redrawn_at is null and p.voided_at is null
         and p.withdrawn_at is null
      union all
      -- a fulfilled order line that nobody logged bagging for, by the one
      -- definition the follow-up also reads
      select 1, 'infer', l.order_detail_id, l.at,
             l.product_id, l.facility_id, l.lbs,
             l.recipe_id, l.qty, l.customer_id, l.coffee_prep,
             'inferred', null::text[]
        from public._inferable_lines(p_company_id) l
       where l.at >= v_from
         and not exists (select 1 from public.pack_run pr
                          where pr.implied_by_order_detail_id = l.order_detail_id)
    ) ev
    -- A session on day D bags coffee that ships on D or later, so on a tie the
    -- session goes first.
    order by at asc, kind_rank asc, ref asc
    limit greatest(p_limit - v_withdrawn - v_refreshed - v_swept, 0)
  loop
    v_recipe := v_ev.recipe_id;
    -- A guess draws with the lead and never displaces anything; a recorded
    -- session draws as of its own day and outranks every guess.
    v_guess  := v_ev.run_origin = 'inferred';

    if v_ev.kind = 'redraw' then
      v_run := v_ev.ref;
      -- 🔴 ONE STEP PER QUEUED RUN. Two steps at once (the manual door beside
      -- the drain) both picked the same queued guess and drew it twice; the
      -- row lock makes the second one pass it by.
      perform 1 from public.pack_run_redraw q
        where q.pack_run_id = v_run and q.redrawn_at is null
          for update skip locked;
      if not found then
        continue;
      end if;
    else
      insert into public.pack_run (
        company_id, facility_id, lot_code, product_id, coffee_prep,
        packed_on, packed_at, bags, unit_weight_lbs, total_lbs,
        opened_at, closed_at, origin, implied_by_order_detail_id, notes)
      values (
        p_company_id, v_ev.facility_id,
        -- Unmistakably not a bagging lot (the real ones are YYMMDD-NNN), and the
        -- WHOLE line id: the first draft took 8 characters, unique for a UUID
        -- and identical for every imported MCR line ('mcrimp-o...'), so two
        -- lines shipped on one day collided on uq_pack_run_lot.
        'ORD-' || to_char(v_ev.at, 'YYMMDD') || '-' || v_ev.ref,
        v_ev.product_id, v_ev.coffee_prep,
        v_ev.at, v_ev.at::timestamptz,
        v_ev.qty,
        public.product_bag_weight_lbs(v_ev.product_id, null),
        v_ev.lbs,
        -- Closed on arrival: `closed_at is null` is how the app finds a session
        -- somebody can walk up to and finish, and this is not one.
        v_ev.at::timestamptz, v_ev.at::timestamptz,
        'inferred', v_ev.ref,
        'Inferred from an order that shipped. Nobody recorded bagging this.')
      returning pack_run_id into v_run;
    end if;

    -- A session cannot have used coffee roasted after it; an order may have
    -- used coffee roasted up to the lead after it was placed.
    v_asof := case when v_guess then v_ev.at + c_lead_days else v_ev.at end;
    -- The shelf's lower bound is measured back from today, so the lookback is
    -- expressed as however many days ago "60 days before this event" was.
    v_days := current_date - (v_ev.at - c_lookback_days);

    -- Serialise on the coffee, with the same key close_pack_run takes, so a
    -- packer closing a session and this step cannot interleave on one recipe.
    perform pg_advisory_xact_lock(hashtext(p_company_id || ':' || coalesce(v_recipe, '-')));

    v_plan := public._pack_draw_plan_core(p_company_id, v_recipe, v_ev.lbs, v_days,
                                          v_ev.facility_id,
                                          case when v_guess then null else v_ev.named_roast_log_ids end,
                                          v_asof, not v_guess, true);
    v_draw := v_plan->'draw';

    if v_ev.kind = 'redraw' and v_guess then
      -- A queued guess kept its drums (archived when it was queued); they are
      -- replaced here, in the same transaction as the new ones land.
      delete from public.pack_run_source where pack_run_id = v_run;
    elsif v_ev.kind = 'redraw' then
      -- The picks being replaced go to the archive first, in this transaction,
      -- so there is no instant at which this session has no drum trail.
      insert into public.pack_run_source_superseded
        (pack_run_source_id, pack_run_id, roast_log_id, lbs_used, created_at, reason)
      select s.pack_run_source_id, s.pack_run_id, s.roast_log_id, s.lbs_used, s.created_at,
             'Drawn by FIFO from drums no session had ever emptied. Redrawn in date order '
             || 'once every shipped order was accounted for.'
        from public.pack_run_source s where s.pack_run_id = v_run;
      delete from public.pack_run_source where pack_run_id = v_run;
    end if;

    insert into public.pack_run_source (pack_run_id, roast_log_id, lbs_used)
    select v_run, s->>'roast_log_id', nullif(s->>'lbs_used','')::numeric
      from jsonb_array_elements(coalesce(v_draw, '[]'::jsonb)) s
    on conflict (pack_run_id, roast_log_id) do update
      set lbs_used = coalesce(public.pack_run_source.lbs_used, 0) + coalesce(excluded.lbs_used, 0);

    if v_ev.kind = 'redraw' then
      -- 🔴 MARKED DONE BEFORE THE SETTLE, NOT AFTER. The shelf, and so the
      -- settle, leaves out every run still queued for a redraw -- so until this
      -- row is stamped, the draw just written is invisible to the very step
      -- meant to make room for it, the drum reads as not overdrawn, and nothing
      -- gives way. The first rehearsal of this left 8 drums drawn past what was
      -- roasted, by up to 25 lbs.
      update public.pack_run_redraw set redrawn_at = now() where pack_run_id = v_run;
    end if;
    if v_ev.kind = 'redraw' and not v_guess then
      v_yielded := v_yielded + public._settle_drums(
        array(select s->>'roast_log_id' from jsonb_array_elements(coalesce(v_draw, '[]'::jsonb)) s),
        'Redrawn: a recorded bagging session drew this coffee, and what a person '
        || 'recorded outranks what was inferred.');
    end if;

    -- The green behind the drums, frozen now, exactly as close_pack_run freezes
    -- it. For a redrawn session the snapshot it replaces is already kept in
    -- pack_run_redraw.green_snapshot_superseded.
    select coalesce(jsonb_agg(jsonb_build_object(
             'roast_log_id', c.roast_log_id,
             'origin_purchase_id', c.origin_purchase_id,
             'lbs_consumed', c.lbs_consumed,
             'origin', coalesce(ci.origin, cip.origin),
             'supplier_lot', cip.lot_id)), '[]'::jsonb)
      into v_snapshot
      from jsonb_array_elements(coalesce(v_draw, '[]'::jsonb)) s
      join public.roast_log_lot_consumption c on c.roast_log_id = s->>'roast_log_id'
      left join public.coffee_inventory_purchased cip on cip.origin_purchase_id = c.origin_purchase_id
      left join public.coffee_inventory ci on ci.origin_id = cip.origin;

    if not v_guess then
      -- A session's notes are the bagger's words, so they are left alone.
      update public.pack_run set green_snapshot = v_snapshot where pack_run_id = v_run;
      v_redrawn := v_redrawn + 1;
    else
      update public.pack_run
         set green_snapshot = v_snapshot,
             -- 🔴 A SHORTFALL IS RECORDED, NEVER FILLED. Inventing a drum to
             -- balance it would be the one failure that makes a recall report
             -- worse than having none.
             notes = case when coalesce((v_plan->>'shortfall')::numeric, 0) > 0.01
                          then notes || ' No drum standing then accounts for '
                               || round((v_plan->>'shortfall')::numeric, 1) || ' lbs of it.'
                          else notes end
       where pack_run_id = v_run;
      if v_ev.kind = 'redraw' then
        v_reguessed := v_reguessed + 1;
      else
        v_inferred := v_inferred + 1;
      end if;
    end if;

    v_taken := v_taken + coalesce((v_plan->>'taken')::numeric, 0);
    if coalesce((v_plan->>'shortfall')::numeric, 0) > 0.01 then
      v_short := v_short + 1;
      v_unmet := v_unmet + (v_plan->>'shortfall')::numeric;
    end if;
  end loop;

  return jsonb_build_object(
    'from', v_from,
    'events', v_withdrawn + v_refreshed + v_swept + v_inferred + v_redrawn + v_reguessed,
    'runs_inferred', v_inferred, 'sessions_redrawn', v_redrawn,
    'runs_withdrawn', v_withdrawn, 'runs_followed_their_line', v_refreshed,
    'runs_swept_off_overdrawn_drums', v_swept, 'runs_redrawn', v_reguessed,
    'runs_yielded_to_sessions', v_yielded,
    'lbs_drawn', round(v_taken, 1),
    'events_short', v_short, 'lbs_unaccounted', round(v_unmet, 1));
end;
$function$;

revoke all on function public._bagging_trail_step(text, int) from public, anon, authenticated;

-- The gated door: an admin running a step now rather than waiting for the drain.
create or replace function public.infer_pack_runs(
  p_company_id text,
  p_limit      int default 25
) returns jsonb
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $function$
begin
  if p_company_id is null or p_company_id not in (select auth_company_ids()) then
    raise exception 'Not your company.' using errcode = 'insufficient_privilege';
  end if;
  if not public.auth_has_permission('trace.reconcile', p_company_id) then
    raise exception 'You do not have permission to reconcile traceability records.'
      using errcode = 'insufficient_privilege';
  end if;
  -- 🔴 NEVER BESIDE THE SCHEDULED DRAIN. Run alongside it, both steps could
  -- pick up the same queued run and draw it twice (a 10 lb guess ended up with
  -- 20 lb drawn in review 2). The same key the drain takes, for this
  -- transaction only.
  if not pg_try_advisory_xact_lock(hashtext('drain_inferred_bagging')) then
    return jsonb_build_object('events', 0, 'reason', 'the scheduled drain is running; try again in a minute');
  end if;
  -- 🔴 CAPPED. Every event takes the recipe lock a bagging session needs and
  -- holds it until this transaction commits; uncapped, the rehearsal held
  -- MCR's recipe locks for 78 seconds over 611 events.
  return public._bagging_trail_step(p_company_id, least(greatest(p_limit, 0), 25));
end;
$function$;

revoke all on function public.infer_pack_runs(text, int) from public, anon;
grant execute on function public.infer_pack_runs(text, int) to authenticated;

-- 🔴 THE BACKFILL IS NOT DONE IN THIS MIGRATION. Inside db push's single
-- transaction it would hold every affected recipe's lock until the migration
-- committed, and run thousands of draws in one transaction -- which the
-- rehearsal found exhausts the lock table outright (each draw creates and drops
-- a temp table, and each holds a lock until commit). The drain below does the
-- same work in small committed batches.
create or replace procedure public.drain_inferred_bagging(
  p_batch     int default 10,
  p_budget_ms int default 40000
)
language plpgsql
-- 🔴 NO `SET search_path` HERE, unlike every function in this file, and on
-- purpose: Postgres refuses COMMIT inside a procedure that carries any SET
-- clause ("invalid transaction termination" -- found in rehearsal), and the
-- COMMIT is this procedure's reason to exist. Safe without one: it is not
-- SECURITY DEFINER, no client role can execute it, and every name in it is
-- schema-qualified.
as $procedure$
declare
  v_company text;
  v_res     jsonb;
  v_start   timestamptz := clock_timestamp();
begin
  -- One drain at a time. pg_cron can start a tick while a slow one still runs,
  -- and two drains on one roastery would race to the same order line.
  if not pg_try_advisory_lock(hashtext('drain_inferred_bagging')) then
    return;
  end if;

  for v_company in
    select distinct pr.company_id from public.pack_run pr
     where pr.origin = 'observed' and pr.voided_at is null
  loop
    loop
      -- 🔴 ONE ROASTERY'S BAD ROW CANNOT STOP THE OTHERS. A step that raises
      -- is logged and that roastery is skipped until the next tick; the COMMIT
      -- stays outside the handler, because a procedure cannot commit inside a
      -- block that has one.
      begin
        v_res := public._bagging_trail_step(v_company, p_batch);
      exception when others then
        raise warning 'drain_inferred_bagging: % skipped this tick: % (%)', v_company, sqlerrm, sqlstate;
        v_res := jsonb_build_object('events', 0);
      end;
      commit;
      exit when coalesce((v_res->>'events')::int, 0) < p_batch;
      exit when clock_timestamp() - v_start > make_interval(secs => p_budget_ms / 1000.0);
    end loop;
    exit when clock_timestamp() - v_start > make_interval(secs => p_budget_ms / 1000.0);
  end loop;

  perform pg_advisory_unlock(hashtext('drain_inferred_bagging'));
end;
$procedure$;

revoke all on procedure public.drain_inferred_bagging(int, int) from public, anon, authenticated;

-- Every five minutes. The first hour or so after this ships is MCR's history
-- (about 4,000 events at ~0.12 s each, 40 s per tick); after that a tick finds a
-- handful of newly fulfilled lines. Idempotent, so a missed tick costs only delay.
do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.unschedule(jobid) from cron.job where jobname = 'drain_inferred_bagging';
    perform cron.schedule('drain_inferred_bagging', '*/5 * * * *',
                          'CALL public.drain_inferred_bagging()');
  end if;
end $$;

-- ─────────────────────────────────────────────────────────────────────────────
-- 4. Every reader that must now refuse
-- ─────────────────────────────────────────────────────────────────────────────
--
-- 🔴 THIS IS THE ACTUAL WORK OF THIS MIGRATION, not the inference above.
-- Lifting a table's meaning re-means every reader of it, and the last time I
-- met this shape -- per-device sessions, where six functions stayed
-- account-wide -- the ones that were not revisited overwrote production data in
-- silence. So: `pack_run` is read by eleven functions and one view, and each was
-- opened and decided on, not assumed.
--
--   close_pack_run             REFUSE  no session to finish
--   correct_pack_run           REFUSE  nothing observed to correct
--   set_pack_run_best_before   REFUSE  nobody dated this coffee
--   label_data                 REFUSE  never print a label for bags nobody filled
--   allocate_line_from_stock   EXCLUDE never hand invented bags to a real order
--   void_pack_run              ALLOW   this is how an admin rejects a wrong
--                                      inference. It already demands a supervisor
--                                      and a reason for a closed run.
--                                      🔴 AND IT IS STICKY: a voided inferred run
--                                      still names its line, so the drain never
--                                      recreates it. The rehearsal caught my first
--                                      draft claiming the opposite, and the
--                                      opposite would have been a loop -- the
--                                      drain re-inferring the identical draw five
--                                      minutes after an admin threw it out.
--   open_pack_run              none    cannot produce an inferred run
--   record_pack_run            SETTLE  its named drums take back what inferred
--                                      runs held, under the recipe lock
--                                      (restated below)
--   close_pack_run (also)      SETTLE  the lines it fills stop being guesses
--                                      first; its draw may take back a guess
--   roasts_available_to_pack   CHANGED section 7: now a gate over _roasts_on_shelf,
--                                      which applies the smallest-bag rule, the
--                                      redraw-queue exclusion, and lets a recent
--                                      drum's guesses give way in the picker
--   recall_report              none    finds them deliberately: section 5 labels
--                                      them so an admin can see which is which
--   _label_data_core           none    reached only through label_data, gated above
--   pack_run_remaining (view)  CHANGED section 7b: an inferred run reads as
--                                      fully shipped, zero remaining
--
-- The bodies below are `pg_get_functiondef` of the live functions with the
-- guard inserted after the existing permission check, and for close_pack_run
-- the two settle steps marked 🔴. Nothing else was retyped.

CREATE OR REPLACE FUNCTION public.close_pack_run(p_pack_run_id text, p_bags numeric, p_location text DEFAULT NULL::text, p_bag_purchase_id text DEFAULT NULL::text, p_label_purchase_id text DEFAULT NULL::text, p_notes text DEFAULT NULL::text, p_best_before date DEFAULT NULL::date, p_allocations jsonb DEFAULT '[]'::jsonb, p_only_roast_log_ids text[] DEFAULT NULL::text[])
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_run         record;
  v_recipe      text;
  v_total       numeric;
  v_plan        jsonb;
  v_draw        jsonb;
  v_alloc_total numeric;
  v_snapshot    jsonb;
  v_actor       record;
  v_bad         int;
  -- 🔴 EDIT (declarations): the label date this close may have to pull in
  v_yield_oldest date;
  v_shelf        int;
  v_best         date;
  v_best_moved   boolean := false;
begin
  -- FOR UPDATE: two clicks on Record it cannot both pass the closed_at check.
  select * into v_run from public.pack_run where pack_run_id = p_pack_run_id for update;
  if v_run.pack_run_id is null or v_run.company_id not in (select auth_company_ids()) then
    raise exception 'That bagging session is not one of yours.' using errcode = 'insufficient_privilege';
  end if;
  if not public.auth_has_permission('pack.run', v_run.company_id) then
    raise exception 'You do not have permission to record bagging.' using errcode = 'insufficient_privilege';
  end if;
  if v_run.voided_at is not null then
    raise exception 'That session was voided.' using errcode = 'invalid_parameter_value';
  end if;
  -- 🔴 AN INFERRED RUN IS NOT A BAGGING SESSION. It exists because an order
  -- shipped, not because anybody stood at a bagger, so there is nothing here to
  -- close. Written as its own lookup rather than threaded through the select
  -- above so the refusal cannot be lost in a later edit to that query.
  if exists (select 1 from public.pack_run
              where pack_run_id = p_pack_run_id and origin = 'inferred') then
    raise exception 'That record was inferred from an order, not bagged. There is no session to close.'
      using errcode = 'invalid_parameter_value';
  end if;

  if v_run.closed_at is not null then
    raise exception 'That session is already closed. Correct it instead.' using errcode = 'invalid_parameter_value';
  end if;
  if coalesce(p_bags, 0) <= 0 then
    raise exception 'How many bags did you fill?' using errcode = 'invalid_parameter_value';
  end if;

  select coalesce(sum((a->>'bags')::numeric), 0) into v_alloc_total
    from jsonb_array_elements(coalesce(p_allocations, '[]'::jsonb)) a;
  if v_alloc_total > p_bags then
    raise exception 'You have set aside % bags but only filled %.', v_alloc_total, p_bags
      using errcode = 'invalid_parameter_value';
  end if;

  -- 🔴 BAGS x ONE BAG, not bags x the box. p_bags is a count of BAGS -- the
  -- column is named bags, the refusal above says "How many bags did you fill?",
  -- and a label is printed per bag -- while unit_weight_lbs is the weight of
  -- one thing SOLD, which for a case IS the box. Multiplying the two pulled
  -- twelve times the green coffee off the shelf for a case of 12, and v_total
  -- is what the draw below is planned from, so the over-draw was not a display
  -- figure: it consumed real batches.
  v_total := p_bags * public.product_bag_weight_lbs(v_run.product_id, v_run.unit_weight_lbs);
  select recipe_id into v_recipe from public.products where product_id = v_run.product_id;

  -- 🔴 SERIALISE THE DRAW ON THE COFFEE, not on this run. The contention is two
  -- different runs reaching for one batch, so locking pack_run would not help.
  -- Transaction-scoped: released at commit or rollback, no matter what follows.
  -- A named batch that belongs to somebody else is a different thing from one
  -- that is merely empty, and the planner cannot tell them apart: its shelf is
  -- company-scoped, so a foreign id simply fails to appear and would surface
  -- as an ordinary shortfall. Refused outright here instead. Before the lock,
  -- because it is an argument error and not a draw.
  if p_only_roast_log_ids is not null and cardinality(p_only_roast_log_ids) > 0 then
    select count(*) into v_bad
      from unnest(p_only_roast_log_ids) x
      left join public.roast_log rl
             on rl.roast_log_id = x and rl.company_id = v_run.company_id
     where rl.roast_log_id is null;
    if v_bad > 0 then
      raise exception 'A batch named here is not one of yours.' using errcode = 'insufficient_privilege';
    end if;
  end if;

  perform pg_advisory_xact_lock(hashtext(v_run.company_id || ':' || coalesce(v_recipe, '-')));

  -- 🔴 THE LINES THIS SESSION IS ABOUT TO FILL GIVE UP THEIR GUESSES FIRST. An
  -- order packed before its bagging was recorded was inferred on the next tick;
  -- this session is the real record of that coffee, so the guess's draws are
  -- released before the draw, not five minutes after it -- otherwise its claim
  -- on the drum would short the very session that replaces it. The run itself
  -- stays: the drain withdraws it if this session fills the whole line, or
  -- redraws it for whatever part of the line is left.
  perform public._requeue_inferred(
    array(select pr.pack_run_id from public.pack_run pr
           where pr.origin = 'inferred' and pr.voided_at is null
             and pr.company_id = v_run.company_id
             and pr.implied_by_order_detail_id in (
               select nullif(a->>'order_detail_id', '')
                 from jsonb_array_elements(coalesce(p_allocations, '[]'::jsonb)) a
                where coalesce((a->>'bags')::numeric, 0) > 0)),
    'Redrawn: a recorded bagging session is filling this order line.');

  -- One path now, named or not. The planner owns the arithmetic either way,
  -- so least(remaining, need) applies to every batch and no caller can draw a
  -- drum past zero. The override this replaces took a client-computed weight
  -- per batch on trust, which is exactly how a drum goes negative and then
  -- vanishes from every later draw (they all filter remaining_lbs > 0.01).
  v_plan := public.pack_draw_plan(v_run.company_id, v_recipe, v_total, 180,
                                  v_run.facility_id, p_only_roast_log_ids);
  v_draw := v_plan->'draw';

  insert into public.pack_run_source (pack_run_id, roast_log_id, lbs_used)
  select p_pack_run_id, s->>'roast_log_id', nullif(s->>'lbs_used','')::numeric
    from jsonb_array_elements(coalesce(v_draw, '[]'::jsonb)) s
  on conflict (pack_run_id, roast_log_id) do update
    set lbs_used = coalesce(public.pack_run_source.lbs_used, 0) + coalesce(excluded.lbs_used, 0);

  -- 🔴 EDIT: where the draw took back what inferred runs held, requeue enough
  -- of them.
  perform public._settle_drums(
    array(select s->>'roast_log_id' from jsonb_array_elements(coalesce(v_draw, '[]'::jsonb)) s),
    'Redrawn: a recorded bagging session drew this coffee, and what a person '
    || 'recorded outranks what was inferred.');

  -- 🔴 WHILE THE BACKFILL IS STILL RUNNING, THIS SESSION JOINS ITS QUEUE. The
  -- shelf it just drew from is the half-replayed one, so FIFO can still reach
  -- phantom stock (a 132-day-old drum in review 2). Queued, it is redrawn in
  -- date order with the 84 -- keeping any drums the bagger named.
  if exists (select 1 from public.pack_run_redraw q
               join public.pack_run p on p.pack_run_id = q.pack_run_id
              where p.company_id = v_run.company_id and p.origin = 'observed'
                and q.redrawn_at is null and q.pack_run_id <> p_pack_run_id) then
    insert into public.pack_run_redraw (pack_run_id, green_snapshot_superseded, named_roast_log_ids)
    values (p_pack_run_id, null, nullif(p_only_roast_log_ids, '{}'::text[]))
    on conflict (pack_run_id) do update
      set queued_at = now(), redrawn_at = null, named_roast_log_ids = excluded.named_roast_log_ids;
  end if;

  -- 🔴 THE LABEL NEVER CLAIMS MORE SHELF LIFE THAN THE OLDEST COFFEE IN THE
  -- BAG. open_pack_run dates the label from the oldest drum on the shelf, but
  -- coffee this draw took back from a guess can be older than that, so the
  -- date would be generous -- the one kind of wrong a printed shelf-life claim
  -- must never be (review 2). Pulled in only for coffee taken back from a
  -- guess; every other drum was on the shelf the label was anchored to.
  select min((e->>'roast_date')::timestamp)::date into v_yield_oldest
    from jsonb_array_elements(coalesce(v_draw, '[]'::jsonb)) e
   where e->>'reason' = 'yields an inferred draw';
  v_best := coalesce(p_best_before, v_run.best_before);
  if v_yield_oldest is not null and v_best is not null then
    select coalesce(shelf_life_days, 183) into v_shelf
      from public.fs_settings where company_id = v_run.company_id;
    v_shelf := coalesce(v_shelf, 183);
    if v_best > v_yield_oldest + v_shelf then
      v_best := v_yield_oldest + v_shelf;
      v_best_moved := true;
    end if;
  end if;

  select coalesce(jsonb_agg(jsonb_build_object(
           'roast_log_id', c.roast_log_id,
           'origin_purchase_id', c.origin_purchase_id,
           'lbs_consumed', c.lbs_consumed,
           'origin', coalesce(ci.origin, cip.origin),
           'supplier_lot', cip.lot_id)), '[]'::jsonb)
    into v_snapshot
    from jsonb_array_elements(coalesce(v_draw, '[]'::jsonb)) s
    join public.roast_log_lot_consumption c on c.roast_log_id = s->>'roast_log_id'
    left join public.coffee_inventory_purchased cip on cip.origin_purchase_id = c.origin_purchase_id
    left join public.coffee_inventory ci on ci.origin_id = cip.origin;

  select * into v_actor from public.actor_at();

  update public.pack_run
     set bags              = p_bags,
         total_lbs         = v_total,
         location          = coalesce(nullif(trim(p_location), ''), location),
         bag_purchase_id   = coalesce(p_bag_purchase_id, bag_purchase_id),
         label_purchase_id = coalesce(p_label_purchase_id, label_purchase_id),
         notes             = coalesce(nullif(trim(p_notes), ''), notes),
         best_before       = coalesce(v_best, p_best_before, best_before),
         green_snapshot    = v_snapshot,
         closed_at         = now(),
         packed_by_team_member = v_actor.team_member_id,
         packed_by_name        = v_actor.actor_name,
         updated_by            = v_actor.actor_name,
         updated_at            = now()
   where pack_run_id = p_pack_run_id;

  insert into public.pack_run_allocation (pack_run_id, order_detail_id, customer_id, bags)
  select p_pack_run_id,
         nullif(a->>'order_detail_id',''),
         nullif(a->>'customer_id',''),
         (a->>'bags')::numeric
    from jsonb_array_elements(coalesce(p_allocations, '[]'::jsonb)) a
   where coalesce((a->>'bags')::numeric, 0) > 0;

  return jsonb_build_object(
    'pack_run_id', p_pack_run_id,
    'lot_code',    v_run.lot_code,
    'bags',        p_bags,
    'total_lbs',   v_total,
    'basis',       v_plan->>'basis',
    'shortfall',   coalesce((v_plan->>'shortfall')::numeric, 0),
    'allocated',   v_alloc_total,
    'unallocated', p_bags - v_alloc_total,
    -- So a shortfall can read "you named 20.5 lbs" rather than "the shelf is
    -- empty", and can say which drum was gone.
    'restricted',  coalesce((v_plan->>'restricted')::boolean, false),
    'unavailable', coalesce(v_plan->'unavailable', '[]'::jsonb),
    -- so the screen can say the label date moved, and to reprint
    'best_before', coalesce(v_best, p_best_before, v_run.best_before),
    'best_before_moved', v_best_moved);
end;
$function$;

CREATE OR REPLACE FUNCTION public.correct_pack_run(p_pack_run_id text, p_reason text, p_bags numeric DEFAULT NULL::numeric, p_best_before date DEFAULT NULL::date, p_location text DEFAULT NULL::text, p_notes text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_run     record;
  v_actor   record;
  v_changed int := 0;
begin
  select * into v_run from public.pack_run where pack_run_id = p_pack_run_id;
  if v_run.pack_run_id is null or v_run.company_id not in (select auth_company_ids()) then
    raise exception 'That bagging run is not one of yours.' using errcode = 'insufficient_privilege';
  end if;
  if not public.auth_has_permission('pack.run', v_run.company_id) then
    raise exception 'You do not have permission to record bagging.' using errcode = 'insufficient_privilege';
  end if;
  if v_run.voided_at is not null then
    raise exception 'That run was voided. Record a new one instead.' using errcode = 'invalid_parameter_value';
  end if;
  -- 🔴 AN INFERRED RUN IS NOT A BAGGING SESSION. It exists because an order
  -- shipped, not because anybody stood at a bagger, so there is nothing here to
  -- correct. Written as its own lookup rather than threaded through the select
  -- above so the refusal cannot be lost in a later edit to that query.
  if exists (select 1 from public.pack_run
              where pack_run_id = p_pack_run_id and origin = 'inferred') then
    raise exception 'That record was inferred from an order, not bagged. There is no session to correct.'
      using errcode = 'invalid_parameter_value';
  end if;

  if coalesce(trim(p_reason), '') = '' then
    raise exception 'Say what you are correcting and why. The original stays on the record either way.'
      using errcode = 'invalid_parameter_value';
  end if;
  if p_bags is not null and p_bags <= 0 then
    raise exception 'A run has to have filled at least one bag.' using errcode = 'invalid_parameter_value';
  end if;

  select * into v_actor from public.actor_at();

  -- Every change is written down BEFORE it is applied. The log is the reason
  -- this is an amendment and not a rewrite.
  if p_bags is not null and p_bags is distinct from v_run.bags then
    insert into public.pack_run_correction (pack_run_id, company_id, field, old_value, new_value, reason, corrected_by, corrected_by_name)
    values (p_pack_run_id, v_run.company_id, 'bags', v_run.bags::text, p_bags::text, trim(p_reason), v_actor.team_member_id, v_actor.actor_name);
    v_changed := v_changed + 1;
  end if;
  if p_best_before is not null and p_best_before is distinct from v_run.best_before then
    insert into public.pack_run_correction (pack_run_id, company_id, field, old_value, new_value, reason, corrected_by, corrected_by_name)
    values (p_pack_run_id, v_run.company_id, 'best_before', v_run.best_before::text, p_best_before::text, trim(p_reason), v_actor.team_member_id, v_actor.actor_name);
    v_changed := v_changed + 1;
  end if;
  if p_location is not null and nullif(trim(p_location),'') is distinct from v_run.location then
    insert into public.pack_run_correction (pack_run_id, company_id, field, old_value, new_value, reason, corrected_by, corrected_by_name)
    values (p_pack_run_id, v_run.company_id, 'location', v_run.location, nullif(trim(p_location),''), trim(p_reason), v_actor.team_member_id, v_actor.actor_name);
    v_changed := v_changed + 1;
  end if;
  if p_notes is not null and nullif(trim(p_notes),'') is distinct from v_run.notes then
    insert into public.pack_run_correction (pack_run_id, company_id, field, old_value, new_value, reason, corrected_by, corrected_by_name)
    values (p_pack_run_id, v_run.company_id, 'notes', v_run.notes, nullif(trim(p_notes),''), trim(p_reason), v_actor.team_member_id, v_actor.actor_name);
    v_changed := v_changed + 1;
  end if;

  update public.pack_run
     set bags        = coalesce(p_bags, bags),
         -- Bags x ONE BAG, same correction as close_pack_run: a correction
         -- that re-derived the total from the box weight would put the 12x
         -- error back on a run that had been recorded correctly.
         total_lbs   = coalesce(p_bags, bags)
                       * public.product_bag_weight_lbs(product_id, unit_weight_lbs),
         best_before = coalesce(p_best_before, best_before),
         location    = coalesce(nullif(trim(p_location),''), location),
         notes       = coalesce(nullif(trim(p_notes),''), notes),
         updated_by  = v_actor.actor_name,
         updated_at  = now()
   where pack_run_id = p_pack_run_id;

  return jsonb_build_object('pack_run_id', p_pack_run_id, 'changes', v_changed);
end;
$function$;

CREATE OR REPLACE FUNCTION public.set_pack_run_best_before(p_pack_run_id text, p_best_before date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare v_company text; v_packed date; v_roasted date; v_days int;
        v_old date; v_voided timestamptz; v_actor text; v_actor_name text;
begin
  select pr.company_id, pr.packed_on,
         (select max(rl.roast_date)::date
            from public.pack_run_source s
            join public.roast_log rl on rl.roast_log_id = s.roast_log_id
           where s.pack_run_id = pr.pack_run_id),
         pr.best_before, pr.voided_at
    into v_company, v_packed, v_roasted, v_old, v_voided
    from public.pack_run pr
   where pr.pack_run_id = p_pack_run_id and pr.company_id in (select auth_company_ids());
  if v_company is null then raise exception 'No such pack run.' using errcode = 'no_data_found'; end if;
  if not public.auth_has_permission('pack.run', v_company) then
    raise exception 'You do not have permission to change this.' using errcode = 'insufficient_privilege';
  end if;
  -- 🔴 AN INFERRED RUN IS NOT A BAGGING SESSION. It exists because an order
  -- shipped, not because anybody stood at a bagger, so there is nothing here to
  -- date. Written as its own lookup rather than threaded through the select
  -- above so the refusal cannot be lost in a later edit to that query.
  if exists (select 1 from public.pack_run
              where pack_run_id = p_pack_run_id and origin = 'inferred') then
    raise exception 'That record was inferred from an order, not bagged. There is no session to date.'
      using errcode = 'invalid_parameter_value';
  end if;

  -- A voided run is a closed record. correct_pack_run refuses one; this did not,
  -- so the label screen could still move a voided lot's date.
  if v_voided is not null then
    raise exception 'That pack run was voided. Its record cannot be changed.'
      using errcode = 'invalid_parameter_value';
  end if;
  if p_best_before is not null and p_best_before < v_packed then
    raise exception 'A best-before date cannot fall before the day the coffee was bagged.'
      using errcode = 'invalid_parameter_value';
  end if;

  update public.pack_run
     set best_before = p_best_before, updated_at = now()
   where pack_run_id = p_pack_run_id;

  -- 🔴 THE AMENDMENT. This function is reached from the LABEL screen, and the
  -- print button itself calls it — so a best-before printed on bags already in
  -- a customer's cafe could be rewritten with nothing recording that it had
  -- ever said anything else. pack_run_correction exists precisely to stop that
  -- (Costco 5.1.11, falsification, an automatic-failure critical) and this was
  -- the one shipped path that wrote to a closed record without using it.
  if p_best_before is distinct from v_old then
    select ses.team_member_id, pinned.name
      into v_actor, v_actor_name
      from public.terminal_actor_session ses
      join public.team pinned on pinned.team_member_id = ses.team_member_id
     where ses.ended_at is null and ses.expires_at > now()
       and ses.terminal_member_id = (select t.team_member_id from public.team t
                                      where t.auth_user_id = auth.uid() limit 1)
       -- 🔴 THIS DEVICE. `limit 1` with no device predicate and no order wrote
       -- an arbitrary signed-in person into pack_run_correction.corrected_by --
       -- a falsification record (Costco 5.1.11) naming somebody who did not
       -- make the change. Falls through to the login below when this device has
       -- nobody signed in, exactly as actor_at does.
       and (
         public.current_terminal_device() is null
         or ses.device_id is null
         or ses.device_id = public.current_terminal_device()
       )
     order by ses.started_at desc
     limit 1;
    if v_actor is null then
      select t.team_member_id, t.name into v_actor, v_actor_name
        from public.team t where t.auth_user_id = auth.uid() limit 1;
    end if;

    insert into public.pack_run_correction
      (pack_run_id, company_id, field, old_value, new_value, reason,
       corrected_by, corrected_by_name)
    values (p_pack_run_id, v_company, 'best_before',
            v_old::text, p_best_before::text,
            'Changed on the label screen',
            v_actor, v_actor_name);
  end if;

  -- Remember it, when it is a sane shelf life measured from the roast.
  if p_best_before is not null and coalesce(v_roasted, v_packed) is not null then
    v_days := p_best_before - coalesce(v_roasted, v_packed);
    if v_days between 1 and 3650 then
      insert into public.fs_settings (company_id, shelf_life_days)
      values (v_company, v_days)
      on conflict (company_id) do update
        set shelf_life_days = excluded.shelf_life_days, updated_at = now();
    else
      v_days := null;
    end if;
  end if;

  return jsonb_build_object('best_before', p_best_before, 'shelf_life_days', v_days);
end;
$function$;

CREATE OR REPLACE FUNCTION public.label_data(p_pack_run_id text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_company text;
  v_out     jsonb;
begin
  select company_id into v_company from public.pack_run where pack_run_id = p_pack_run_id;
  if v_company is null or v_company not in (select auth_company_ids()) then
    return null;
  end if;
  if not public.auth_has_permission('pack.run', v_company) then
    raise exception 'You do not have permission to print labels.' using errcode = 'insufficient_privilege';
  end if;
  -- 🔴 AN INFERRED RUN IS NOT A BAGGING SESSION. It exists because an order
  -- shipped, not because anybody stood at a bagger, so there is nothing here to
  -- label. Written as its own lookup rather than threaded through the select
  -- above so the refusal cannot be lost in a later edit to that query.
  if exists (select 1 from public.pack_run
              where pack_run_id = p_pack_run_id and origin = 'inferred') then
    raise exception 'That record was inferred from an order, not bagged. There is no session to label.'
      using errcode = 'invalid_parameter_value';
  end if;

  select public._label_data_core(p_pack_run_id) into v_out;
  return v_out;
end;
$function$;

CREATE OR REPLACE FUNCTION public.allocate_line_from_stock(p_order_detail_id text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_line   record;
  v_need   numeric;
  v_taken  numeric := 0;
  v_used   jsonb := '[]'::jsonb;
  r        record;
begin
  select od.order_detail_id, od.product_id, od.company_id, od.facility_id,
         od.customer_id, od.quantity
    into v_line
    from public.order_details od
   where od.order_detail_id = p_order_detail_id
     and od.company_id in (select auth_company_ids());
  if v_line.order_detail_id is null then
    return jsonb_build_object('allocated', 0, 'short', 0, 'reason', 'not found');
  end if;

  -- Already drawn (a re-pack, a double click): leave it alone rather than
  -- double-counting the same bags out of stock. RELEASED rows do not count —
  -- their bags went back on the shelf and the line may legitimately draw again.
  if exists (select 1 from public.pack_run_allocation
              where order_detail_id = p_order_detail_id
                and released_at is null) then
    return jsonb_build_object('allocated', 0, 'short', 0, 'reason', 'already allocated');
  end if;

  v_need := coalesce(v_line.quantity, 0);
  if v_need <= 0 then
    return jsonb_build_object('allocated', 0, 'short', 0, 'reason', 'nothing to draw');
  end if;

  -- Oldest lot first, and locked, so two packers working the same product
  -- cannot both draw the last bags of a lot.
  for r in
    select pr.pack_run_id, pr.bags_remaining
      from public.pack_run_remaining pr
      join public.pack_run p on p.pack_run_id = pr.pack_run_id
     where pr.product_id = v_line.product_id
       and pr.company_id = v_line.company_id
       and pr.bags_remaining > 0
       -- 🔴 NEVER DRAW A LINE FROM AN INFERRED RUN. pack_run_remaining already
       -- reports its bags_remaining as zero (section 7b), so this is
       -- arithmetically redundant today. It is here because a safety property
       -- that holds only while a view's CASE stays put is not a safety
       -- property: a later edit to that view would hand invented bags to a
       -- real order.
       and p.origin = 'observed'
     order by pr.packed_on asc, pr.pack_run_id asc
     for update of p
  loop
    exit when v_need <= 0;
    declare v_take numeric := least(r.bags_remaining, v_need);
    begin
      insert into public.pack_run_allocation (pack_run_id, order_detail_id, customer_id, bags)
      values (r.pack_run_id, p_order_detail_id, v_line.customer_id, v_take);
      v_used  := v_used || jsonb_build_object('pack_run_id', r.pack_run_id, 'bags', v_take);
      v_need  := v_need - v_take;
      v_taken := v_taken + v_take;
    end;
  end loop;

  -- Never fails the pack: a shortfall is reported, not raised.
  return jsonb_build_object('allocated', v_taken, 'short', greatest(v_need, 0), 'lots', v_used);
end;
$function$;

-- record_pack_run: a session recorded after the fact, with its drums named. The
-- body is `pg_get_functiondef` of the live function read 2026-11-29 with the two
-- edits marked EDIT; nothing else was retyped.
CREATE OR REPLACE FUNCTION public.record_pack_run(p_company_id text, p_product_id text, p_bags numeric, p_sources jsonb, p_coffee_prep text DEFAULT 'whole_bean'::text, p_packed_on date DEFAULT NULL::date, p_unit_weight_lbs numeric DEFAULT NULL::numeric, p_best_before date DEFAULT NULL::date, p_location text DEFAULT NULL::text, p_bag_purchase_id text DEFAULT NULL::text, p_label_purchase_id text DEFAULT NULL::text, p_notes text DEFAULT NULL::text, p_allocations jsonb DEFAULT '[]'::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_actor       record;
  v_lot         text;
  v_run         text;
  v_day         date := coalesce(p_packed_on, current_date);
  v_product     record;
  v_alloc_total numeric;
  v_src_count   int;
  v_snapshot    jsonb;
  v_facility    text;
begin
  if p_company_id is null or not exists (
    select 1 from unnest(array(select auth_company_ids())) c(id) where c.id = p_company_id
  ) then
    raise exception 'Not your company.' using errcode = 'insufficient_privilege';
  end if;
  if not public.auth_has_permission('pack.run', p_company_id) then
    raise exception 'You do not have permission to record bagging.' using errcode = 'insufficient_privilege';
  end if;

  if coalesce(p_bags, 0) <= 0 then
    raise exception 'How many bags did you fill?' using errcode = 'invalid_parameter_value';
  end if;
  if v_day > current_date then
    raise exception 'Bagging cannot be recorded for a day that has not happened yet.'
      using errcode = 'invalid_parameter_value';
  end if;
  -- 🔴 THE GRIND IS THE ROASTERY'S OWN LABEL NOW, not one of two words.
  -- 'whole_bean' and 'ground' stay valid so a client that has not been
  -- redeployed yet, or a session opened before this landed, still works.
  -- is_active is deliberately NOT required: hiding a grind must not strand a
  -- bagging run already under way. The screen offers only active grinds --
  -- filter the offer, never the label.
  if p_coffee_prep is not null
     and btrim(p_coffee_prep) <> ''
     and p_coffee_prep not in ('whole_bean','ground')
     and not exists (
       select 1 from public.prep_type pt
        where btrim(pt.prep_type) = btrim(p_coffee_prep)
          and (pt.company_id is null or pt.company_id = p_company_id)
     ) then
    raise exception 'That is not one of this roastery''s grinds: %', p_coffee_prep
      using errcode = 'invalid_parameter_value';
  end if;

  select p.product_id, p.product_name, p.weight_lbs into v_product
    from public.products p
   where p.product_id = p_product_id and p.company_id = p_company_id;
  if v_product.product_id is null then
    raise exception 'That product is not one of yours.' using errcode = 'insufficient_privilege';
  end if;

  select count(*) into v_src_count
    from jsonb_array_elements(coalesce(p_sources, '[]'::jsonb)) s
    join public.roast_log rl on rl.roast_log_id = s->>'roast_log_id'
   where rl.company_id = p_company_id;
  if v_src_count = 0 or v_src_count <> jsonb_array_length(coalesce(p_sources, '[]'::jsonb)) then
    raise exception 'Say which roast batches went into these bags. A lot code with nothing behind it cannot be traced.'
      using errcode = 'invalid_parameter_value';
  end if;

  if p_bag_purchase_id is not null and not exists (
    select 1 from public.consumable_inventory_purchased
     where consumable_purchase_id = p_bag_purchase_id and company_id = p_company_id) then
    raise exception 'That bag purchase is not one of yours.' using errcode = 'insufficient_privilege';
  end if;
  if p_label_purchase_id is not null and not exists (
    select 1 from public.consumable_inventory_purchased
     where consumable_purchase_id = p_label_purchase_id and company_id = p_company_id) then
    raise exception 'That label purchase is not one of yours.' using errcode = 'insufficient_privilege';
  end if;

  select coalesce(sum((a->>'bags')::numeric), 0) into v_alloc_total
    from jsonb_array_elements(coalesce(p_allocations, '[]'::jsonb)) a;
  if v_alloc_total > p_bags then
    raise exception 'You have set aside % bags but only filled %.', v_alloc_total, p_bags
      using errcode = 'invalid_parameter_value';
  end if;

  select coalesce(jsonb_agg(jsonb_build_object(
           'roast_log_id', c.roast_log_id,
           'origin_purchase_id', c.origin_purchase_id,
           'lbs_consumed', c.lbs_consumed,
           'origin', coalesce(ci.origin, cip.origin),
           'supplier_lot', cip.lot_id)), '[]'::jsonb)
    into v_snapshot
    from jsonb_array_elements(p_sources) s
    join public.roast_log_lot_consumption c on c.roast_log_id = s->>'roast_log_id'
    left join public.coffee_inventory_purchased cip on cip.origin_purchase_id = c.origin_purchase_id
    left join public.coffee_inventory ci on ci.origin_id = cip.origin;

  select facility_id into v_facility from public.team
   where auth_user_id = auth.uid() and company_id = p_company_id limit 1;

  -- 🔴 THE FIX: name whoever was on the floor on the day being recorded.
  select * into v_actor from public.actor_at(v_day::timestamptz);

  v_lot := public.next_lot_code(p_company_id, v_day);

  insert into public.pack_run (
    company_id, facility_id, lot_code, product_id, product_name_snapshot, coffee_prep,
    packed_on, bags, unit_weight_lbs, total_lbs, best_before, location,
    bag_purchase_id, label_purchase_id, green_snapshot,
    packed_by_team_member, packed_by_name, notes, created_by)
  values (
    p_company_id, v_facility, v_lot, p_product_id, v_product.product_name,
    public.resolve_grind_label(p_coffee_prep, p_company_id),
    v_day, p_bags,
    -- unit_weight_lbs stays the weight of one SOLD unit, which for a case is
    -- the box. That is the established contract: _label_data_core divides this
    -- by units_per_case to print one bag's net weight (20261015000010), and
    -- changing it here would break the labels that fix just corrected.
    coalesce(p_unit_weight_lbs, v_product.weight_lbs),
    -- 🔴 But total_lbs is BAGS x ONE BAG, and p_bags is a count of BAGS: the
    -- column is named bags, the refusal above says "How many bags did you
    -- fill?", and a label is printed per bag. Multiplying a bag count by a
    -- CASE weight made the whole run read 12x heavy on a case of 12 -- the
    -- green coffee it claims to consume, the yield the shelf is reconciled
    -- against, and the draw the packer is shown before they commit.
    p_bags * public.product_bag_weight_lbs(p_product_id, p_unit_weight_lbs),
    p_best_before, nullif(trim(p_location), ''),
    p_bag_purchase_id, p_label_purchase_id, v_snapshot,
    v_actor.team_member_id, v_actor.actor_name, nullif(trim(p_notes), ''), v_actor.actor_name)
  returning pack_run_id into v_run;

  -- 🔴 EDIT 1 of 2: the lines this run fills give up their guesses' draws
  -- before its own land, exactly as in close_pack_run.
  -- 🔴 EDIT 0 of 2 (part of 1): the recipe lock close_pack_run and the drain
  -- both take, so a drain step cannot draw the same drum while this settles it.
  perform pg_advisory_xact_lock(hashtext(p_company_id || ':' || coalesce(
    (select pd.recipe_id from public.products pd where pd.product_id = p_product_id), '-')));

  perform public._requeue_inferred(
    array(select pr.pack_run_id from public.pack_run pr
           where pr.origin = 'inferred' and pr.voided_at is null
             and pr.company_id = p_company_id
             and pr.implied_by_order_detail_id in (
               select nullif(a->>'order_detail_id', '')
                 from jsonb_array_elements(coalesce(p_allocations, '[]'::jsonb)) a
                where coalesce((a->>'bags')::numeric, 0) > 0)),
    'Redrawn: a recorded bagging session is filling this order line.');

  insert into public.pack_run_source (pack_run_id, roast_log_id, lbs_used)
  select v_run, s->>'roast_log_id', nullif(s->>'lbs_used','')::numeric
    from jsonb_array_elements(p_sources) s;

  -- 🔴 EDIT 2 of 2: the packer names drums and pounds outright here, with no
  -- planner in between, so a named drum an inferred run had claimed would be
  -- drawn past what was roasted. What a person recorded stands; the newest
  -- guesses on that drum give way. And while the backfill is still running the
  -- run joins its queue, keeping the drums it named, as close_pack_run does.
  perform public._settle_drums(
    array(select s->>'roast_log_id' from jsonb_array_elements(p_sources) s),
    'Redrawn: a recorded bagging session drew this coffee, and what a person '
    || 'recorded outranks what was inferred.');
  if exists (select 1 from public.pack_run_redraw q
               join public.pack_run p on p.pack_run_id = q.pack_run_id
              where p.company_id = p_company_id and p.origin = 'observed'
                and q.redrawn_at is null) then
    insert into public.pack_run_redraw (pack_run_id, green_snapshot_superseded, named_roast_log_ids)
    values (v_run, null, array(select s->>'roast_log_id' from jsonb_array_elements(p_sources) s))
    on conflict (pack_run_id) do nothing;
  end if;

  insert into public.pack_run_allocation (pack_run_id, order_detail_id, customer_id, bags)
  select v_run,
         nullif(a->>'order_detail_id',''),
         nullif(a->>'customer_id',''),
         (a->>'bags')::numeric
    from jsonb_array_elements(coalesce(p_allocations, '[]'::jsonb)) a
   where coalesce((a->>'bags')::numeric, 0) > 0;

  return jsonb_build_object(
    'pack_run_id', v_run,
    'lot_code', v_lot,
    'bags', p_bags,
    'allocated', v_alloc_total,
    'unallocated', p_bags - v_alloc_total);
end;
$function$;

-- ─────────────────────────────────────────────────────────────────────────────
-- 5. The recall report carries it, labelled
-- ─────────────────────────────────────────────────────────────────────────────
--
-- Owner's call, and the right one: an inferred run belongs in the recall data,
-- because the coffee shipped whether or not anybody logged bagging it, and a
-- recall that quietly omits it is a recall that misses customers. The duty is
-- not to leave it out, it is to never let it read as observed.
--
-- Body below is `pg_get_functiondef` with three edits: the runs CTE carries the
-- provenance, each packed-lot row states it, and the totals count how much of
-- the report is inference and how much of that nobody has signed for.
CREATE OR REPLACE FUNCTION public.recall_report(p_lot_code text DEFAULT NULL::text, p_origin_purchase_id text DEFAULT NULL::text, p_packaging_lot_code text DEFAULT NULL::text, p_scope text DEFAULT 'green'::text, p_from date DEFAULT NULL::date, p_to date DEFAULT NULL::date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_company text;
  v_green   text[];
  v_roasts  text[];
  v_runs    text[];
  v_trigger jsonb;
  v_report  jsonb;
  v_doors   int;
  v_scope   text := coalesce(p_scope, 'green');
  v_trace_from date;
  v_untraceable jsonb := '[]'::jsonb;
  v_from date;
  v_to   date;
  v_day     date;
  v_scope_label text;
begin
  v_doors := (p_lot_code is not null)::int
           + (p_origin_purchase_id is not null)::int
           + (p_packaging_lot_code is not null)::int;
  if v_doors <> 1 then
    raise exception 'Give exactly one starting point: a bag lot code, a green purchase, or a packaging lot.'
      using errcode = 'invalid_parameter_value';
  end if;
  if v_scope not in ('lot','roast','day','green') then
    raise exception 'Unknown scope.' using errcode = 'invalid_parameter_value';
  end if;

  -- ── Door 1: a bag came back ───────────────────────────────────────────────
  if p_lot_code is not null then
    select pr.company_id, pr.packed_on,
           jsonb_build_object('kind','packed bag','lot_code',pr.lot_code,
             'product', coalesce(pr.product_name_snapshot, p.product_name),
             'packed_on', pr.packed_on, 'packed_by', pr.packed_by_name,
             'location', pr.location, 'best_before', pr.best_before)
      into v_company, v_day, v_trigger
      from public.pack_run pr
      left join public.products p on p.product_id = pr.product_id
     where pr.lot_code = p_lot_code
       and pr.company_id in (select auth_company_ids());
    if v_company is null then
      return jsonb_build_object('found', false, 'looked_for', p_lot_code);
    end if;

    -- The roasts that fed the returned bag. Every scope but 'green' is measured
    -- from here rather than from the green lot.
    select coalesce(array_agg(distinct s.roast_log_id), '{}')
      into v_roasts
      from public.pack_run pr
      join public.pack_run_source s on s.pack_run_id = pr.pack_run_id
     where pr.lot_code = p_lot_code and pr.company_id = v_company;

    if v_scope = 'lot' then
      v_scope_label := 'This bagging run only';
      select coalesce(array_agg(pr.pack_run_id), '{}') into v_runs
        from public.pack_run pr
       where pr.lot_code = p_lot_code and pr.company_id = v_company and pr.voided_at is null;

    elsif v_scope = 'roast' then
      v_scope_label := 'Everything off the same roast batches';
      select coalesce(array_agg(distinct x.pack_run_id), '{}') into v_runs
        from (select pr.pack_run_id
                from public.pack_run_source s
                join public.pack_run pr on pr.pack_run_id = s.pack_run_id
               where s.roast_log_id = any (v_roasts)
                 and pr.company_id = v_company and pr.voided_at is null
              union
              -- the lot the recall started from is always in its own report,
              -- even when it has no drums (a withdrawn guess)
              select pr.pack_run_id from public.pack_run pr
               where pr.lot_code = p_lot_code and pr.company_id = v_company
                 and pr.voided_at is null) x;

    elsif v_scope = 'day' then
      -- The bagger or the line shed something: everything through it that day,
      -- whatever coffee it was.
      v_scope_label := 'Everything bagged that day';
      -- 🔴 A GUESS HAS NO BAGGING DAY OF ITS OWN. It is dated by its order,
      -- yet may hold coffee roasted up to 7 days later (the replay's lead), so
      -- matching its date put customers in a bagging-line recall whose coffee
      -- was not roasted yet and left out others (review 2). It is in scope on
      -- every day it could have been bagged: from its newest drum's roast day
      -- (or its order day, if later) to its order day plus the lead.
      select coalesce(array_agg(pr.pack_run_id), '{}') into v_runs
        from public.pack_run pr
       where pr.company_id = v_company and pr.voided_at is null
         and ((pr.origin = 'observed' and pr.packed_on = v_day)
              or (pr.origin = 'inferred' and pr.withdrawn_at is null
                  and v_day between greatest(pr.packed_on,
                                             coalesce((select max(rl.roast_date)::date
                                                         from public.pack_run_source s
                                                         join public.roast_log rl on rl.roast_log_id = s.roast_log_id
                                                        where s.pack_run_id = pr.pack_run_id),
                                                      pr.packed_on))
                                and pr.packed_on + 7))
         -- and the lot the recall started from is always in its own report
         or (pr.lot_code = p_lot_code and pr.company_id = v_company and pr.voided_at is null);
      select coalesce(array_agg(distinct s.roast_log_id), '{}') into v_roasts
        from public.pack_run_source s where s.pack_run_id = any (v_runs);

    else
      v_scope_label := 'Everything sharing the green';
      select coalesce(array_agg(distinct c.origin_purchase_id), '{}')
        into v_green
        from public.roast_log_lot_consumption c
       where c.roast_log_id = any (v_roasts);
    end if;

  -- ── Door 2: a supplier says a green lot is bad ────────────────────────────
  elsif p_origin_purchase_id is not null then
    v_scope := 'green';
    v_scope_label := 'Everything made from this green lot';
    select cip.company_id,
           jsonb_build_object('kind','green lot',
             'origin', coalesce(ci.origin, cip.origin),
             'supplier_lot', cip.lot_id, 'harvest_year', cip.harvest_year,
             'received_lbs', cip.amount, 'supplier', sup.supplier)
      into v_company, v_trigger
      from public.coffee_inventory_purchased cip
      left join public.coffee_inventory ci on ci.origin_id = cip.origin
      left join public.supplier sup on sup.supplier_id = cip.supplier_id
     where cip.origin_purchase_id = p_origin_purchase_id
       and cip.company_id in (select auth_company_ids());
    if v_company is null then
      return jsonb_build_object('found', false, 'looked_for', p_origin_purchase_id);
    end if;
    v_green := array[p_origin_purchase_id];
    v_roasts := null;

  -- ── Door 3: a run of bags or labels is bad ────────────────────────────────
  else
    v_scope := 'lot';
    v_scope_label := 'Every run that used this packaging';
    select cp.company_id,
           jsonb_build_object('kind','packaging lot','lot_code', cp.lot_code,
             'item', ci.consumable_inventory_item, 'supplier', sup.supplier,
             'received_on', sr.date_received, 'quantity', cp.amount)
      into v_company, v_trigger
      from public.consumable_inventory_purchased cp
      left join public.consumable_inventory ci on ci.consumable_inventory_id = cp.consumable_inventory_item
      left join public.shipment_received sr on sr.shipment_id = cp.shipment_id
      left join public.supplier sup on sup.supplier_id = sr.supplier_id
     where cp.lot_code = p_packaging_lot_code
       and cp.company_id in (select auth_company_ids())
     limit 1;
    if v_company is null then
      return jsonb_build_object('found', false, 'looked_for', p_packaging_lot_code);
    end if;

    select coalesce(array_agg(distinct pr.pack_run_id), '{}')
      into v_runs
      from public.pack_run pr
      join public.consumable_inventory_purchased cp
        on cp.consumable_purchase_id in (pr.bag_purchase_id, pr.label_purchase_id)
     where cp.lot_code = p_packaging_lot_code
       and cp.company_id = v_company
       and pr.company_id = v_company
       and pr.voided_at is null;
  end if;

  -- ── Fill in whichever arrays the chosen scope did not set ─────────────────
  if v_runs is null then
    -- Green-scoped: green → roasts → runs. Roasts come from the green rather
    -- than from the runs on purpose — coffee roasted from a bad lot and not yet
    -- bagged is still affected, and it is the easiest batch to actually stop.
    select coalesce(array_agg(distinct c.roast_log_id), '{}')
      into v_roasts
      from public.roast_log_lot_consumption c
      join public.roast_log rl on rl.roast_log_id = c.roast_log_id
     where c.origin_purchase_id = any (v_green) and rl.company_id = v_company;

    select coalesce(array_agg(distinct pr.pack_run_id), '{}')
      into v_runs
      from public.pack_run_source s
      join public.pack_run pr on pr.pack_run_id = s.pack_run_id
     where s.roast_log_id = any (v_roasts)
       and pr.company_id = v_company and pr.voided_at is null;

    -- The bag that came back is affected whatever the ledger says.
    if p_lot_code is not null then
      select coalesce(array_agg(distinct r), '{}') into v_runs
        from unnest(v_runs || array(
          select pr.pack_run_id from public.pack_run pr
           where pr.lot_code = p_lot_code and pr.company_id = v_company
             and pr.voided_at is null)) r;
    end if;
  end if;

  if v_roasts is null then
    select coalesce(array_agg(distinct s.roast_log_id), '{}')
      into v_roasts
      from public.pack_run_source s where s.pack_run_id = any (v_runs);
  end if;

  if v_green is null then
    -- Context, not accusation: on a narrow scope this says what coffee is in the
    -- affected bags, not that the coffee is suspect.
    select coalesce(array_agg(distinct c.origin_purchase_id), '{}')
      into v_green
      from public.roast_log_lot_consumption c where c.roast_log_id = any (v_roasts);
  end if;

  -- Clip the trace to its dates. The trigger that fired this recall is
  -- exempt: you are holding that bag, whatever its date.
  select st.trace_start_date into v_trace_from
    from public.fs_settings st where st.company_id = v_company;

  -- p_from may narrow the window but never widen it past the day lot
  -- tracking began — that would print history nobody tracked and imply
  -- somebody checked it.
  v_from := greatest(p_from, v_trace_from);
  if v_from is null then v_from := coalesce(p_from, v_trace_from); end if;
  v_to := coalesce(p_to, current_date);

  if v_from is not null or p_to is not null then
    select coalesce(array_agg(rl.roast_log_id), '{}')
      into v_roasts
      from public.roast_log rl
     where rl.roast_log_id = any (coalesce(v_roasts, '{}'))
       and (v_from is null or rl.roast_date::date >= v_from)
       and (v_to   is null or rl.roast_date::date <= v_to);

    select coalesce(array_agg(pr.pack_run_id), '{}')
      into v_runs
      from public.pack_run pr
     where pr.pack_run_id = any (coalesce(v_runs, '{}'))
       and (
         -- the bag that came back is never clipped out of its own recall
         (p_lot_code is not null and pr.lot_code = p_lot_code)
         or ((v_from is null or pr.packed_on >= v_from)
             and (v_to is null or pr.packed_on <= v_to)));
  end if;

  if v_scope = 'green' then
    select coalesce(jsonb_agg(jsonb_build_object(
             'roast_log_id', sf.roast_log_id,
             'roast_date', rl.roast_date,
             'recipe', coalesce(rl.recipe_name_snapshot, rr.recipe_name),
             'coffee', ci2.origin,
             'lbs_unaccounted', sf.lbs_unmet) order by rl.roast_date desc), '[]'::jsonb)
      into v_untraceable
      from public.roast_lot_shortfall sf
      join public.roast_log rl on rl.roast_log_id = sf.roast_log_id
      left join public.roast_recipes rr on rr.recipe_id = rl.recipe_id
      left join public.coffee_inventory ci2
             on ci2.origin_id = sf.origin_id and ci2.facility_id = sf.facility_id
     where sf.company_id = v_company
       and sf.waived_at is null
       -- Pre-implementation history is out of scope, not an open question.
       and (v_from is null or rl.roast_date::date >= v_from)
       and (v_to   is null or rl.roast_date::date <= v_to)
       -- Only green this recall actually implicates.
       and exists (select 1 from public.coffee_inventory_purchased cip2
                    where cip2.origin_purchase_id = any (v_green)
                      and cip2.origin = sf.origin_id
                      and cip2.facility_id = sf.facility_id)
       -- Already traced by the normal path: not a gap.
       and not (sf.roast_log_id = any (coalesce(v_roasts, '{}')));
  end if;

  with roasts as (
    select rl.roast_log_id, rl.roast_date, rl.charge_weight_lbs, rl.session_id
      from public.roast_log rl where rl.roast_log_id = any (v_roasts)
  ), runs as (
    select pr.pack_run_id, pr.lot_code, pr.packed_on, pr.bags, pr.location,
           pr.best_before, pr.coffee_prep, pr.bag_purchase_id, pr.label_purchase_id,
           coalesce(pr.product_name_snapshot, p.product_name) as product,
           (p_lot_code is not null and pr.lot_code = p_lot_code) as is_the_trigger,
           -- 🔴 OBSERVED AND INFERRED TRAVEL TOGETHER AND ARRIVE LABELLED.
           -- Leaving them out of the report would have been the safe-looking
           -- choice and the wrong one: coffee that shipped is in the recall
           -- whether or not anyone logged bagging it. What must never happen is
           -- the two reading alike, so every row says which it is and, if
           -- inferred, whether a human has since put their name to it.
           pr.origin,
           pr.confirmed_at is not null as confirmed,
           pr.confirmed_by, pr.confirm_note,
           -- A withdrawn guess is still FOUND (a draft triggered on its lot must
           -- be able to finalise) and says so; it has no drums and no customer,
           -- because what it guessed did not happen as recorded.
           pr.withdrawn_at is not null as withdrawn,
           -- mid-redraw: its drums are the last ones it had, until the drain
           -- replaces them, and it cannot be signed until then
           exists (select 1 from public.pack_run_redraw q
                    where q.pack_run_id = pr.pack_run_id and q.redrawn_at is null) as redrawing
      from public.pack_run pr
      left join public.products p on p.product_id = pr.product_id
     where pr.pack_run_id = any (v_runs)
  ), allocs as (
    select a.pack_run_allocation_id, a.pack_run_id, a.order_detail_id, a.customer_id,
           a.bags, a.created_at, a.released_at, a.released_by, a.release_reason,
           o.order_id, o.order_number, o.order_date, o.delivery_date,
           o.shipped_at, o.carrier, o.tracking_number,
           coalesce(a.customer_id, o.customer_id) as cust
      from public.pack_run_allocation a
      left join public.order_details od on od.order_detail_id = a.order_detail_id
      left join public.orders o on o.order_id = od.order_id
     where a.pack_run_id = any (v_runs)
    union all
    -- 🔴 AN INFERRED RUN'S CUSTOMER IS THE ORDER THAT IMPLIED IT. It has no
    -- allocation row (that row would have blocked refunds; section 3), so
    -- without this branch a recall would find the lot and lose who got it --
    -- the one thing a recall exists to find.
    -- A WITHDRAWN guess whose line still exists (its order cancelled or voided
    -- after it went out, say) is kept and flagged exactly like a released
    -- allocation: the customer may have the coffee, and missing a consignee is
    -- the failure a recall exists to prevent (review 2).
    select null::text, pr.pack_run_id, od.order_detail_id,
           coalesce(od.customer_id, o.customer_id),
           pr.bags, pr.created_at, pr.withdrawn_at, null::text, pr.withdrawn_reason,
           o.order_id, o.order_number, o.order_date, o.delivery_date,
           o.shipped_at, o.carrier, o.tracking_number,
           coalesce(od.customer_id, o.customer_id)
      from public.pack_run pr
      join public.order_details od on od.order_detail_id = pr.implied_by_order_detail_id
      left join public.orders o on o.order_id = od.order_id
     where pr.pack_run_id = any (v_runs) and pr.origin = 'inferred'
  )
  select jsonb_build_object(
    'found', true,
    'run_at', now(),
    'triggered_by', v_trigger,
    'scope', v_scope,
    'scope_label', v_scope_label,
    'green_is_suspect', v_scope = 'green',

    'green_coffee', (
      select coalesce(jsonb_agg(jsonb_build_object(
               'origin', coalesce(ci.origin, cip.origin),
               'supplier_lot', cip.lot_id,
               'harvest_year', cip.harvest_year, 'received_lbs', cip.amount,
               'supplier', sup.supplier, 'contact', sup.contact_name,
               'email', sup.contact_email, 'phone', sup.contact_phone,
               'received_on', sr.date_received, 'invoice_number', sr.invoice_number
             ) order by coalesce(ci.origin, cip.origin)), '[]'::jsonb)
        from public.coffee_inventory_purchased cip
        left join public.coffee_inventory ci on ci.origin_id = cip.origin
        left join public.supplier sup on sup.supplier_id = cip.supplier_id
        left join public.shipment_received sr on sr.shipment_id = cip.shipment_id
       where cip.origin_purchase_id = any (v_green)),

    'roast_batches', (
      select coalesce(jsonb_agg(jsonb_build_object(
               'roast_log_id', r.roast_log_id, 'roast_date', r.roast_date,
               'charged_lbs', r.charge_weight_lbs,
               'roasted_by', rs.roasted_by_name,
               'green_attributed_lbs', (select coalesce(sum(c2.lbs_consumed),0)
                                          from public.roast_log_lot_consumption c2
                                         where c2.roast_log_id = r.roast_log_id),
               'unattributed_lbs', greatest(coalesce(r.charge_weight_lbs,0)
                 - (select coalesce(sum(c2.lbs_consumed),0) from public.roast_log_lot_consumption c2
                     where c2.roast_log_id = r.roast_log_id), 0)
             ) order by r.roast_date desc nulls last), '[]'::jsonb)
        from roasts r left join public.roast_sessions rs on rs.session_id = r.session_id),

    'packed_lots', (
      select coalesce(jsonb_agg(jsonb_build_object(
               'lot_code', lot_code, 'product', product, 'coffee_prep', coffee_prep,
               'packed_on', packed_on, 'bags', bags, 'location', location,
               'best_before', best_before, 'is_the_trigger', is_the_trigger,
               'origin', origin, 'confirmed', confirmed,
               'confirmed_by', confirmed_by, 'confirm_note', confirm_note,
               'withdrawn', withdrawn, 'redrawing', redrawing,
               -- The id the review step confirms against. A lot code is not
               -- enough: it is unique per company, but confirming by it would
               -- make the screen's selection a lookup instead of a fact.
               'pack_run_id', pack_run_id
             ) order by packed_on desc), '[]'::jsonb) from runs),

    'packaging', (
      select coalesce(jsonb_agg(distinct jsonb_build_object(
               'lot_code', cp.lot_code, 'item', ci.consumable_inventory_item,
               'supplier', sup.supplier, 'received_on', sr.date_received,
               'is_the_trigger', p_packaging_lot_code is not null
                                 and cp.lot_code = p_packaging_lot_code)), '[]'::jsonb)
        from runs rn
        join public.consumable_inventory_purchased cp
          on cp.consumable_purchase_id in (rn.bag_purchase_id, rn.label_purchase_id)
        left join public.consumable_inventory ci on ci.consumable_inventory_id = cp.consumable_inventory_item
        left join public.shipment_received sr on sr.shipment_id = cp.shipment_id
        left join public.supplier sup on sup.supplier_id = sr.supplier_id),

    'customers', (
      select coalesce(jsonb_agg(x order by x->>'customer'), '[]'::jsonb) from (
        select distinct jsonb_build_object(
                 'customer_id', cu.customer_id,
                 'customer', cu.name_company,
                 -- A customer reachable only at a notification address IS
                 -- reachable. Before this, a blank `email` froze a notice with
                 -- no address, the screen said "fill one in" with ap@ sitting
                 -- in the column next door, and confirm_recall_send left them
                 -- out of the send entirely.
                 'email', coalesce(
                            nullif(trim(cu.email), ''),
                            (select e from unnest(cu.notification_emails) e
                              where public.is_sendable_email(e) limit 1)),
                 -- Which column it came from, so the notice can say so and a
                 -- bounce on ap@ does not stamp email_bounced_at on a customer
                 -- whose own address is fine.
                 'email_source', case
                   when nullif(trim(cu.email), '') is not null then 'customer'
                   when exists (select 1 from unnest(cu.notification_emails) e
                                 where public.is_sendable_email(e)) then 'notification'
                   else null end,
                 'phone', cu.phone,
                 'address', concat_ws(', ', nullif(cu.street,''), nullif(cu.city,''),
                                            nullif(cu.state,''), nullif(cu.zip,'')),
                 -- 🔴 THE LOTS THIS CUSTOMER RECEIVED, NOT EVERY LOT IN THE
                 -- RECALL. The notice says "you received product from the lots
                 -- listed below", and with guesses in the report every notice
                 -- listed some 260 lot codes from other customers' orders.
                 'lot_codes', (select coalesce(jsonb_agg(distinct r2.lot_code), '[]'::jsonb)
                                 from allocs a2 join runs r2 on r2.pack_run_id = a2.pack_run_id
                                where a2.cust = cu.customer_id)) as x
          from allocs a join public.customers cu on cu.customer_id = a.cust) c),

    'deliveries', (
      select coalesce(jsonb_agg(jsonb_build_object(
               'order_number', a.order_number, 'order_date', a.order_date,
               'delivery_date', a.delivery_date, 'shipped_at', a.shipped_at,
               'carrier', a.carrier, 'tracking', a.tracking_number,
               'customer', cu.name_company, 'bags', a.bags,
               -- Kept and FLAGGED, never filtered out. A released allocation
               -- can be an order that was delivered and then reopened for an
               -- edit: the customer HAS the coffee. Missing a consignee is
               -- the failure a recall exists to prevent.
               'released', (a.released_at is not null),
               'released_reason', a.release_reason
             ) order by a.order_date desc nulls last), '[]'::jsonb)
        from allocs a left join public.customers cu on cu.customer_id = a.cust),

    'trace_start_date', v_trace_from,
    'covers_from', v_from,
    'covers_to', v_to,
    -- Roasts this recall KNOWS it could not follow. An empty green trace
    -- with a non-empty list here means "we could not trace N roasts", not
    -- "nothing else is affected".
    'untraceable_roasts', v_untraceable,

    'totals', jsonb_build_object(
      'green_lots',    coalesce(array_length(v_green,1), 0),
      'roast_batches', (select count(*) from roasts),
      -- A withdrawn guess is listed but was never filled, so it is in none of
      -- the counts: left in, it read as bags packed and never accounted for.
      'packed_lots',   (select count(*) from runs where not withdrawn),
      -- The two numbers that decide whether this report can be signed: how much
      -- of it is inference, and how much of that inference nobody has confirmed.
      'packed_lots_inferred',    (select count(*) from runs where origin = 'inferred' and not withdrawn),
      'packed_lots_unconfirmed', (select count(*) from runs where origin = 'inferred' and not confirmed and not withdrawn),
      'bags_inferred', (select coalesce(sum(bags),0) from runs where origin = 'inferred' and not withdrawn),
      'bags_packed',   (select coalesce(sum(bags),0) from runs where not withdrawn),
      'bags_shipped',  (select coalesce(sum(bags),0) from allocs where released_at is null),
      'bags_released', (select coalesce(sum(bags),0) from allocs where released_at is not null),
      'bags_unaccounted', (select coalesce(sum(bags),0) from runs where not withdrawn)
                          - (select coalesce(sum(bags),0) from allocs where released_at is null),
      'customers',     (select count(distinct cust) from allocs where cust is not null),
      'untraceable_roasts', jsonb_array_length(v_untraceable),
      'lbs_unaccounted', (select coalesce(sum((e->>'lbs_unaccounted')::numeric), 0)
                              from jsonb_array_elements(v_untraceable) e))
  ) into v_report;

  return v_report;
end;
$function$;

-- finalise_recall: `pg_get_functiondef` of the live function read 2026-11-29,
-- with the one edit marked EDIT. Nothing else was retyped.
CREATE OR REPLACE FUNCTION public.finalise_recall(p_recall_id text, p_variance_note text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
declare
  v_rec public.recall;
  v_report jsonb;
  v_packed numeric; v_shipped numeric; v_unacc numeric; v_pct numeric;
  v_actor record; v_elapsed int; v_needed text;
begin
  select * into v_rec from public.recall
   where recall_id = p_recall_id and company_id in (select auth_company_ids());
  if v_rec.recall_id is null then raise exception 'No such recall.' using errcode = 'no_data_found'; end if;
  if v_rec.status <> 'draft' then
    raise exception 'That recall is already finalised.' using errcode = 'invalid_parameter_value';
  end if;
  if v_rec.trigger_ref is null then
    raise exception 'Choose what set this off before finalising it.' using errcode = 'invalid_parameter_value';
  end if;

  v_needed := case when v_rec.kind = 'exercise' then 'recall.exercise' else 'recall.manage' end;
  if not public.auth_has_permission(v_needed, v_rec.company_id) then
    raise exception 'You do not have permission to finalise this.' using errcode = 'insufficient_privilege';
  end if;

  v_report := public.recall_report(
    case when v_rec.trigger_kind = 'packed_lot'    then v_rec.trigger_ref end,
    case when v_rec.trigger_kind = 'green_lot'     then v_rec.trigger_ref end,
    case when v_rec.trigger_kind = 'packaging_lot' then v_rec.trigger_ref end,
    v_rec.trigger_scope);
  if not coalesce((v_report->>'found')::boolean, false) then
    raise exception 'Nothing found for that starting point.' using errcode = 'no_data_found';
  end if;

  v_packed  := coalesce((v_report#>>'{totals,bags_packed}')::numeric, 0);
  v_shipped := coalesce((v_report#>>'{totals,bags_shipped}')::numeric, 0);
  v_unacc   := coalesce((v_report#>>'{totals,bags_unaccounted}')::numeric, 0);
  v_pct := case when v_packed > 0 then round(((v_packed - v_unacc) / v_packed) * 100, 1) else null end;

  if v_pct is not null and v_pct < 100 and coalesce(trim(p_variance_note), '') = '' then
    raise exception 'Only % percent of the coffee is accounted for. Write one line saying why before finalising — it prints beside the number.', v_pct
      using errcode = 'invalid_parameter_value';
  end if;

  v_elapsed := greatest(round(extract(epoch from (now() - v_rec.initiated_at)) / 60)::int, 0);
  select * into v_actor from public.actor_at();

  update public.recall
     set report = v_report, status = 'finalised', finalised_at = now(),
         finalised_by_team_member = v_actor.team_member_id,
         finalised_by_name = v_actor.actor_name,
         completed_at = now(), elapsed_minutes = v_elapsed,
         bags_accounted = v_packed - v_unacc, accounted_pct = v_pct,
         variance_note = nullif(trim(p_variance_note), ''), updated_at = now()
   where recall_id = p_recall_id;

  insert into public.recall_notice (recall_id, customer_id, customer_name, email, phone, lot_codes, reply_token)
  select p_recall_id, cu.customer_id, c->>'customer',
         nullif(c->>'email',''), nullif(c->>'phone',''),
         -- 🔴 EDIT 1 of 1: that customer's own lots (recall_report now lists them
         -- per customer), not every lot in the recall. Falls back to the old
         -- list, less withdrawn guesses, for a report without them.
         coalesce(
           (select array_agg(distinct x) from jsonb_array_elements_text(c->'lot_codes') x),
           (select array_agg(distinct l->>'lot_code') from jsonb_array_elements(v_report->'packed_lots') l
             where not coalesce((l->>'withdrawn')::boolean, false))),
         encode(extensions.gen_random_bytes(18), 'hex')
    from jsonb_array_elements(v_report->'customers') c
    -- 🔴 THE ID, NOT THE NAME. (company_id, name_company) is not unique --
    -- prod has 10 duplicate groups covering 20 customers -- so the name join
    -- could seat one customer's frozen address beside the other's
    -- customer_id, and a recall notice is the worst place to mis-address.
    -- recall_report now emits customer_id, so the join has a key.
    left join public.customers cu
           on cu.company_id = v_rec.company_id
          and cu.customer_id = c->>'customer_id';

  return jsonb_build_object(
    'recall_id', p_recall_id, 'reference_no', v_rec.reference_no,
    'elapsed_minutes', v_elapsed, 'within_two_hours', v_elapsed <= 120,
    'accounted_pct', v_pct, 'bags_packed', v_packed, 'bags_shipped', v_shipped,
    'bags_unaccounted', v_unacc,
    'customers', (select count(*) from public.recall_notice where recall_id = p_recall_id),
    'without_email', (select count(*) from public.recall_notice where recall_id = p_recall_id and nullif(email,'') is null));
end;
$function$;

-- ─────────────────────────────────────────────────────────────────────────────
-- 6. The queue, and the signature on it
-- ─────────────────────────────────────────────────────────────────────────────
--
-- Deliberately the same two keys, and the same split between them, as the
-- reconciliation one link up the chain: `trace.reconcile` to work the queue,
-- `trace.waive` to put your name to it, because accepting a traceability claim
-- is a signature and not data entry. Neither key is new and neither needed a
-- role or plan change -- all four live roasteries are enterprise_plus, and
-- trace.reconcile already reaches roastmaster, which is where the owner put the
-- line when he first asked about this.

create or replace function public.inferred_runs_queue(
  p_company_id text,
  p_from       date default null,
  p_to         date default null
) returns table (
  pack_run_id      text,
  lot_code         text,
  packed_on        date,
  product          text,
  coffee_prep      text,
  bags             numeric,
  lbs              numeric,
  drums            bigint,
  lbs_drawn        numeric,
  lbs_unaccounted  numeric,
  order_detail_id  text,
  order_id         text,
  customer_name    text,
  line_still_there boolean,
  confirmed_at     timestamptz,
  confirmed_by     text,
  confirm_note     text
)
language sql
stable
security definer
set search_path to 'public', 'pg_temp'
as $function$
  select pr.pack_run_id, pr.lot_code, pr.packed_on,
         coalesce(pr.product_name_snapshot, p.product_name), pr.coffee_prep,
         pr.bags, pr.total_lbs,
         coalesce(d.drums, 0), coalesce(d.lbs, 0),
         -- What the drums standing that day could not account for. This is the
         -- number an admin is actually signing off, so it is computed here
         -- rather than parsed back out of the note.
         round(greatest(coalesce(pr.total_lbs, 0) - coalesce(d.lbs, 0), 0), 1),
         pr.implied_by_order_detail_id, o.order_id,
         coalesce(cu.name_company, '(no customer)'),
         od.order_detail_id is not null,
         pr.confirmed_at, pr.confirmed_by, pr.confirm_note
    from public.pack_run pr
    left join public.products p on p.product_id = pr.product_id
    left join lateral (
      select count(*) as drums, sum(s.lbs_used) as lbs
        from public.pack_run_source s where s.pack_run_id = pr.pack_run_id) d on true
    left join public.order_details od on od.order_detail_id = pr.implied_by_order_detail_id
    left join public.orders o on o.order_id = od.order_id
    left join public.customers cu on cu.customer_id = coalesce(od.customer_id, o.customer_id)
   where pr.company_id = p_company_id
     and pr.company_id in (select auth_company_ids())
     and pr.origin = 'inferred'
     and pr.voided_at is null
     and pr.withdrawn_at is null
     and not exists (select 1 from public.pack_run_redraw q
                      where q.pack_run_id = pr.pack_run_id and q.redrawn_at is null)
     and (p_from is null or pr.packed_on >= p_from)
     and (p_to   is null or pr.packed_on <= p_to)
     and public.auth_has_permission('trace.reconcile', p_company_id)
   order by pr.packed_on desc, pr.lot_code;
$function$;

revoke all on function public.inferred_runs_queue(text, date, date) from public, anon;
grant execute on function public.inferred_runs_queue(text, date, date) to authenticated;

-- 🔴 THE SIGNATURE IS ON A NAMED SET, NOT ON "EVERYTHING OUTSTANDING". A
-- company-wide "confirm all" would turn the one act this exists for -- a person
-- looking at a claim and agreeing with it -- into a click that means nothing.
-- The caller passes the ids it put on the screen.
create or replace function public.confirm_inferred_runs(
  p_pack_run_ids text[],
  p_note         text default null
) returns int
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $function$
declare
  v_companies text[];
  v_company   text;
  v_actor     text;
  v_n         int;
begin
  if p_pack_run_ids is null or cardinality(p_pack_run_ids) = 0 then
    return 0;
  end if;

  select array_agg(distinct pr.company_id) into v_companies
    from public.pack_run pr where pr.pack_run_id = any (p_pack_run_ids);

  if v_companies is null then
    raise exception 'No such bagging records.' using errcode = 'no_data_found';
  end if;
  if cardinality(v_companies) > 1 then
    raise exception 'Confirm one roastery''s records at a time.'
      using errcode = 'invalid_parameter_value';
  end if;
  v_company := v_companies[1];

  if v_company not in (select auth_company_ids()) then
    raise exception 'Those records are not yours.' using errcode = 'insufficient_privilege';
  end if;
  -- Accepting a traceability claim is a signature, which is why this is
  -- trace.waive and reading the queue is only trace.reconcile.
  if not public.auth_has_permission('trace.waive', v_company) then
    raise exception 'Confirming a traceability record needs an administrator.'
      using errcode = 'insufficient_privilege';
  end if;

  -- 🔴 REFUSE AN OBSERVED RUN OUTRIGHT rather than quietly skipping it. If a
  -- caller hands this a real bagging session, the caller is confused about what
  -- it is looking at, and stamping "confirmed" on a record nobody questioned
  -- would invent a distinction that does not exist for observed runs.
  if exists (select 1 from public.pack_run
              where pack_run_id = any (p_pack_run_ids) and origin <> 'inferred') then
    raise exception 'Only an inferred record needs confirming. A recorded bagging session already speaks for itself.'
      using errcode = 'invalid_parameter_value';
  end if;

  select t.team_member_id into v_actor from public.team t
   where t.auth_user_id = auth.uid() and t.company_id = v_company limit 1;

  update public.pack_run
     set confirmed_at = now(),
         confirmed_by = v_actor,
         confirm_note = nullif(btrim(coalesce(p_note, '')), ''),
         updated_at   = now()
   where pack_run_id = any (p_pack_run_ids)
     and origin = 'inferred'
     and voided_at is null
     and withdrawn_at is null
     and confirmed_at is null
     -- 🔴 not while it waits to be redrawn: a signature given then carried
     -- over to drums nobody had looked at (review 2)
     and not exists (select 1 from public.pack_run_redraw q
                      where q.pack_run_id = pack_run.pack_run_id and q.redrawn_at is null);
  get diagnostics v_n = row_count;
  return v_n;
end;
$function$;

create or replace function public.unconfirm_inferred_runs(p_pack_run_ids text[])
returns int
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $function$
declare
  v_companies text[];
  v_company   text;
  v_n         int;
begin
  if p_pack_run_ids is null or cardinality(p_pack_run_ids) = 0 then
    return 0;
  end if;
  select array_agg(distinct pr.company_id) into v_companies
    from public.pack_run pr where pr.pack_run_id = any (p_pack_run_ids);
  if v_companies is null then
    raise exception 'No such bagging records.' using errcode = 'no_data_found';
  end if;
  if cardinality(v_companies) > 1 then
    raise exception 'Work on one roastery''s records at a time.'
      using errcode = 'invalid_parameter_value';
  end if;
  v_company := v_companies[1];
  if v_company not in (select auth_company_ids()) then
    raise exception 'Those records are not yours.' using errcode = 'insufficient_privilege';
  end if;
  if not public.auth_has_permission('trace.waive', v_company) then
    raise exception 'Taking back a confirmation needs an administrator.'
      using errcode = 'insufficient_privilege';
  end if;

  update public.pack_run
     set confirmed_at = null, confirmed_by = null, confirm_note = null,
         updated_at = now()
   where pack_run_id = any (p_pack_run_ids)
     and origin = 'inferred'
     and confirmed_at is not null;
  get diagnostics v_n = row_count;
  return v_n;
end;
$function$;

revoke all on function public.confirm_inferred_runs(text[], text) from public, anon;
revoke all on function public.unconfirm_inferred_runs(text[]) from public, anon;
grant execute on function public.confirm_inferred_runs(text[], text) to authenticated;
grant execute on function public.unconfirm_inferred_runs(text[]) to authenticated;

-- ─────────────────────────────────────────────────────────────────────────────
-- 7. When a drum counts as empty
-- ─────────────────────────────────────────────────────────────────────────────
--
-- This lands in `roasts_available_to_pack`, which means it lands in the draw as
-- well: `pack_draw_plan` builds its shelf by calling this function, so the
-- picker and FIFO cannot disagree about what is still there. That shared
-- definition is the whole reason the rule goes here and not in the two callers.
--
-- Split the same way as the draw, for the same reason: the drain reaches the
-- shelf with no signed-in user, and this function filtered every row by the
-- caller's companies -- so under cron the shelf would have come back EMPTY, not
-- refused, and every inferred run would have been recorded as a full shortfall.
-- That is the quieter of the two failures, which is why it gets this comment.
CREATE OR REPLACE FUNCTION public._roasts_on_shelf(p_company_id text, p_days integer DEFAULT 45, p_facility_id text DEFAULT NULL::text, p_guesses_yield_from date DEFAULT NULL::date)
 RETURNS TABLE(roast_log_id text, roast_date timestamp without time zone, coffee text, roasted_lbs numeric, packed_lbs numeric, remaining_lbs numeric, roasted_by text, recipe_id text, origin_name text, recipe_name text, roast_type text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select rl.roast_log_id,
         rl.roast_date,
         coalesce(
           nullif(rl.recipe_name_snapshot, ''),
           rr.recipe_name,
           nullif(rl.coffee_name_snapshot, ''),
           ci.origin,
           'Roast batch'),
         coalesce(rl.measured_roasted_weight, rl.roasted_weight, 0)::numeric,
         coalesce(p.packed, 0)::numeric,
         (coalesce(rl.measured_roasted_weight, rl.roasted_weight, 0) - coalesce(p.packed, 0))::numeric,
         rs.roasted_by_name,
         rl.recipe_id,
         coalesce(ci.origin, nullif(rl.coffee_name_snapshot, '')),
         coalesce(nullif(rl.recipe_name_snapshot, ''), rr.recipe_name),
         rr.roast_type
    from public.roast_log rl
    left join public.roast_recipes rr on rr.recipe_id = rl.recipe_id
    left join public.coffee_inventory ci on ci.origin_id = rl.origin_id
    left join lateral (
      select sum(s.lbs_used) as packed
        from public.pack_run_source s
        join public.pack_run pr on pr.pack_run_id = s.pack_run_id
       where s.roast_log_id = rl.roast_log_id and pr.voided_at is null
         -- For the PICKER only: on a drum roasted since p_guesses_yield_from,
         -- guesses do not count, because a recorded session takes their coffee
         -- back (section 2) -- so the drum the bagger is standing at is listed
         -- even when shipped orders were guessed onto it (20 such drums in a
         -- fortnight, review 2). The draw and the drain pass NULL.
         and not (p_guesses_yield_from is not null and pr.origin = 'inferred'
                  and rl.roast_date::date >= p_guesses_yield_from)
         -- 🔴 A SESSION QUEUED FOR A REDRAW DOES NOT COUNT YET. Its picks were
         -- made on phantom stock -- 73% on drums 90+ days old -- and the replay
         -- in section 3 walks forward from May. Left counted, those picks would
         -- make June's drums look already spent while June's orders are being
         -- replayed. The rows themselves stay where they are, so the recall
         -- report still has a trail for the session until its own turn comes,
         -- when it is archived and replaced in one transaction.
         and not exists (select 1 from public.pack_run_redraw q
                          where q.pack_run_id = s.pack_run_id and q.redrawn_at is null)
    ) p on true
    left join public.roast_sessions rs on rs.session_id = rl.session_id
    -- 🔴 ONCE PER RECIPE, NOT ONCE PER DRUM. The first draft was a lateral per
    -- drum and made this function thirteen times slower -- 10 ms to 130 ms on
    -- MCR's 1,300 drums -- re-resolving every product's bag weight for every
    -- drum. That would have landed on every packer opening the picker and every
    -- session's draw. (It came back once, when this function was split from its
    -- gate and rebuilt from a stale copy; the rehearsal's timing caught it.)
    left join (
      select w.recipe_id, min(w.lbs) as smallest
        from (select pd.recipe_id, public.product_bag_weight_lbs(pd.product_id, null) as lbs
                from public.products pd
               where pd.company_id = p_company_id
                 and pd.recipe_id is not null
                 and coalesce(pd.is_active, true)) w
       where w.lbs > 0
       group by w.recipe_id
    ) bag on bag.recipe_id = rl.recipe_id
   where rl.company_id = p_company_id
     -- 🔴 A multi-facility tenant's packer could cite another site's batch.
     -- This function is SECURITY DEFINER so roast_log's RLS does not apply
     -- inside it, and it only ever re-checked company. record_pack_run stamps
     -- the run with the CALLER's facility, so the two disagreed.
     and (p_facility_id is null or rl.facility_id = p_facility_id)
     and rl.roast_date >= (current_date - p_days)
     -- 🔴 A DRUM IS EMPTY WHEN WHAT IS LEFT CANNOT FILL A BAG.
     --
     -- There is no tidy zero to wait for: roast loss, grounds in the hopper and
     -- a scale that reads to the tenth mean a drawn-down drum settles at some
     -- small number and stays on the shelf for ever. A percentage or a fixed
     -- pound figure would both be a number somebody has to tune, and both are
     -- wrong for a roastery that sells 2 oz samples beside 5 lb bags.
     --
     -- So the test is the one the floor already applies: you cannot bag what
     -- will not fill a bag. The threshold is the smallest bag this recipe is
     -- actually sold in, which needs no tuning and moves on its own when the
     -- catalogue does.
     --
     -- NULL when the recipe has no active products -- a post-blend component is
     -- roasted but never sold on its own -- and then nothing is excluded beyond
     -- the 0.01 the callers already applied.
     and (coalesce(rl.measured_roasted_weight, rl.roasted_weight, 0) - coalesce(p.packed, 0))
         >= coalesce(bag.smallest, 0.01)
   order by rl.roast_date desc;
$function$;

revoke all on function public._roasts_on_shelf(text, integer, text, date) from public, anon, authenticated;

-- 🔴 _label_data_core was executable by any signed-in user, which walked round
-- label_data's refusal to print a label for an inferred run. Only label_data
-- (a definer) calls it; no app code does.
revoke all on function public._label_data_core(text) from public, anon, authenticated;

CREATE OR REPLACE FUNCTION public.roasts_available_to_pack(p_company_id text, p_days integer DEFAULT 45, p_facility_id text DEFAULT NULL::text)
 RETURNS TABLE(roast_log_id text, roast_date timestamp without time zone, coffee text, roasted_lbs numeric, packed_lbs numeric, remaining_lbs numeric, roasted_by text, recipe_id text, origin_name text, recipe_name text, roast_type text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  -- The gate. It used to be a per-row `rl.company_id in (auth_company_ids())`;
  -- since every row is already `rl.company_id = p_company_id`, checking the
  -- parameter once is the same test.
  -- A fortnight back, guesses on a drum give way to the packer -- and so the
  -- label date open_pack_run anchors here covers those drums too.
  select * from public._roasts_on_shelf(p_company_id, p_days, p_facility_id, current_date - 14)
   where p_company_id in (select auth_company_ids());
$function$;


-- ─────────────────────────────────────────────────────────────────────────────
-- 7b. What the stock view says about an inferred run
-- ─────────────────────────────────────────────────────────────────────────────
--
-- Its bags went out on the order that implied it, so all of them read as
-- allocated and none as remaining -- without the allocation ROW that would have
-- made that order line un-refundable (section 3). `origin` is appended so the
-- screens can keep inferred runs out of the bagging list and the recall picker.
--
-- 🔴 `security_invoker` IS RESTATED, NOT INHERITED. CREATE OR REPLACE VIEW
-- without a WITH clause DROPS it -- tested locally before writing this -- and
-- this view reads pack_run, so without it every roastery's bagging runs would
-- be readable by every signed-in user. The verify block asserts it survived.
create or replace view public.pack_run_remaining with (security_invoker = true) as
 SELECT pr.pack_run_id,
    pr.company_id,
    pr.lot_code,
    pr.product_id,
    pr.product_name_snapshot,
    pr.coffee_prep,
    pr.packed_on,
    pr.best_before,
    pr.location,
    pr.bags AS bags_packed,
    CASE WHEN pr.origin = 'inferred' THEN pr.bags
         ELSE COALESCE(a.allocated, 0::numeric) END AS bags_allocated,
    CASE WHEN pr.origin = 'inferred' THEN 0::numeric
         ELSE pr.bags - COALESCE(a.allocated, 0::numeric) END AS bags_remaining,
    pr.origin
   FROM public.pack_run pr
     LEFT JOIN LATERAL ( SELECT sum(al.bags) AS allocated
           FROM public.pack_run_allocation al
          WHERE al.pack_run_id = pr.pack_run_id AND al.released_at IS NULL) a ON true
  WHERE pr.voided_at IS NULL;

-- ─────────────────────────────────────────────────────────────────────────────
-- 8. Verify
-- ─────────────────────────────────────────────────────────────────────────────
--
-- 🔴 WHAT THIS BLOCK CANNOT DO, so that nobody reads its silence as proof.
-- It runs as the migration role with no JWT, so `auth_company_ids()` is empty
-- and every permission-gated path refuses before it reaches the logic worth
-- testing. Calling `infer_pack_runs` here would return zero and prove nothing.
-- Behaviour is tested in the rehearsal against the restored production schema,
-- signed in, with a control per claim. This block checks the things that CAN be
-- false after a bad merge: shape, uniqueness, the guards' presence, and that
-- exactly one `pack_draw_plan` exists.
do $$
declare
  v_n int;
  v_t text;
begin
  -- ── the columns and the three constraints ──────────────────────────────────
  select count(*) into v_n from information_schema.columns
   where table_schema = 'public' and table_name = 'pack_run'
     and column_name in ('origin','implied_by_order_detail_id','confirmed_at','confirmed_by','confirm_note',
                         'withdrawn_at','withdrawn_reason');
  if v_n <> 7 then
    raise exception 'pack_run is missing provenance columns: % of 7', v_n;
  end if;

  select count(*) into v_n from pg_constraint
   where conrelid = 'public.pack_run'::regclass
     and conname in ('pack_run_origin_known','pack_run_inferred_names_its_evidence','pack_run_confirmation_is_signed');
  if v_n <> 3 then
    raise exception 'pack_run is missing % of its 3 provenance constraints', 3 - v_n;
  end if;

  -- 🔴 THE CONSTRAINT IS TESTED, NOT JUST COUNTED. A constraint that exists and
  -- does not bite is the failure this is for, and a savepoint makes the test
  -- free: the insert is rolled back whether it raises or not.
  -- (Review 2: with a made-up company the FOREIGN KEY fired first and the
  -- handler swallowed it, so a check that did not bite still passed. The
  -- constraint is now tested on its own, by name.)
  if not exists (select 1 from pg_constraint
                  where conrelid = 'public.pack_run'::regclass
                    and conname = 'pack_run_inferred_names_its_evidence'
                    and pg_get_constraintdef(oid) like '%implied_by_order_detail_id IS NOT NULL%'
                    and pg_get_constraintdef(oid) like '%origin = ''inferred''%') then
    raise exception 'pack_run_inferred_names_its_evidence does not say what it must';
  end if;

  -- ── one inferred run per line, enforced by the index and not by code ───────
  -- UNIQUE and PARTIAL, not merely present by name (review 2).
  if not exists (select 1 from pg_index i join pg_class c on c.oid = i.indexrelid
                  where c.relname = 'pack_run_one_inferred_per_line' and i.indisunique
                    and pg_get_expr(i.indpred, i.indrelid) like '%origin = ''inferred''%') then
    raise exception 'the one-inferred-run-per-order-line index is missing or not unique';
  end if;

  -- ── exactly ONE pack_draw_plan ────────────────────────────────────────────
  -- Two of them is the specific way this migration could half-apply: the old
  -- six-parameter function left beside the new seven-parameter one makes every
  -- existing six-argument call ambiguous, and close_pack_run would start
  -- failing at the moment somebody bags.
  select count(*) into v_n from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'pack_draw_plan';
  if v_n <> 1 then
    raise exception 'there are % pack_draw_plan functions; there must be exactly 1', v_n;
  end if;
  if pg_get_function_identity_arguments(
       (select p.oid from pg_proc p join pg_namespace n on n.oid = p.pronamespace
         where n.nspname = 'public' and p.proname = 'pack_draw_plan'))
     not like '%p_as_of date%' then
    raise exception 'pack_draw_plan did not gain p_as_of';
  end if;

  -- ── every guard is present, matched on CODE and not on a comment ──────────
  -- prosrc includes the comments, so matching the prose would pass on the
  -- explanation alone. Each pattern below is a line of SQL.
  for v_t in select unnest(array['close_pack_run','correct_pack_run',
                                 'set_pack_run_best_before','label_data'])
  loop
    if not exists (
      select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
       where n.nspname = 'public' and p.proname = v_t
         and p.prosrc like '%and origin = ''inferred'') then%'
    ) then
      raise exception '% does not refuse an inferred run', v_t;
    end if;
  end loop;

  if not exists (
    select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public' and p.proname = 'allocate_line_from_stock'
       and p.prosrc like '%and p.origin = ''observed''%'
  ) then
    raise exception 'allocate_line_from_stock can still draw from an inferred run';
  end if;

  -- ── the recall report carries the provenance out ──────────────────────────
  if not exists (
    select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public' and p.proname = 'recall_report'
       and p.prosrc like '%packed_lots_unconfirmed%'
       and p.prosrc like '%''origin'', origin%'
  ) then
    raise exception 'recall_report does not label inferred runs';
  end if;

  -- ── the tolerance is on the shelf both callers share ──────────────────────
  if not exists (
    select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public' and p.proname = '_roasts_on_shelf'
       and p.prosrc like '%coalesce(bag.smallest, 0.01)%'
  ) then
    raise exception 'roasts_available_to_pack does not apply the smallest-bag rule';
  end if;
  -- ...and the picker actually reads that shelf (review 2: with prod's old
  -- body restored the picker listed 1,354 drums and this block still passed).
  if not exists (select 1 from pg_proc where proname = 'roasts_available_to_pack'
                    and prosrc like '%public._roasts_on_shelf(%') then
    raise exception 'roasts_available_to_pack does not read the shared shelf';
  end if;
  -- The gate passes the yield switch ON; the core taking it is not enough.
  if not exists (select 1 from pg_proc where proname = 'pack_draw_plan'
                    and prosrc ~ 'p_as_of,\s*true,\s*false\)') then
    raise exception 'pack_draw_plan does not let a recorded session take back a guess';
  end if;
  -- The draw preview calls the gate over RPC: authenticated keeps it, anon never.
  if not has_function_privilege('authenticated', 'public.pack_draw_plan(text, text, numeric, integer, text, text[], date)', 'EXECUTE')
     or has_function_privilege('anon', 'public.pack_draw_plan(text, text, numeric, integer, text, text[], date)', 'EXECUTE') then
    raise exception 'pack_draw_plan grants are wrong after its re-creation';
  end if;
  -- The drain procedure is no client's to call.
  if has_function_privilege('authenticated', 'public.drain_inferred_bagging(int, int)', 'EXECUTE')
     or has_function_privilege('anon', 'public.drain_inferred_bagging(int, int)', 'EXECUTE') then
    raise exception 'drain_inferred_bagging is executable by a client role';
  end if;
  -- Nor the label worker any more.
  if has_function_privilege('authenticated', 'public._label_data_core(text)', 'EXECUTE') then
    raise exception '_label_data_core is still executable by signed-in users';
  end if;
  -- Each notice lists its own customer's lots.
  if not exists (select 1 from pg_proc where proname = 'finalise_recall'
                    and prosrc like '%c->''lot_codes''%') then
    raise exception 'finalise_recall still gives every notice every lot';
  end if;

  -- ── the keys this leans on, and who holds them ────────────────────────────
  -- Not new keys: the point is that this reuses the reconciliation pair one
  -- link up the chain. If either stopped existing, or stopped reaching the
  -- roles below, the queue would be denied in silence, which is the way a
  -- permission failure always presents.
  select count(*) into v_n from public.permissions
   where permission_id in ('trace.reconcile','trace.waive');
  if v_n <> 2 then
    raise exception 'the trace reconciliation keys are missing: % of 2', v_n;
  end if;
  if not exists (select 1 from public.role_permissions
                  where permission_id = 'trace.reconcile' and role_id = 'roastmaster') then
    raise exception 'trace.reconcile no longer reaches roastmaster, so the queue is denied to them in silence';
  end if;
  if not exists (select 1 from public.role_permissions
                  where permission_id = 'trace.waive' and role_id = 'company_admin') then
    raise exception 'trace.waive no longer reaches company_admin, so nobody can confirm anything';
  end if;

  -- ── the new functions are callable by a signed-in user ────────────────────
  for v_t in select unnest(array['infer_pack_runs','inferred_runs_queue',
                                 'confirm_inferred_runs','unconfirm_inferred_runs'])
  loop
    if not exists (
      select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
       where n.nspname = 'public' and p.proname = v_t
         and has_function_privilege('authenticated', p.oid, 'EXECUTE')
    ) then
      raise exception '% is not executable by authenticated', v_t;
    end if;
  end loop;

  -- ── the worker is not a client door ───────────────────────────────────────
  -- The core has no permission check by design, so the one thing it must never
  -- be is callable from a browser. This is the assertion that would have to
  -- fail for a signed-in user to infer runs for a company that is not theirs.
  if exists (
    select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public' and p.proname in ('_bagging_trail_step','_pack_draw_plan_core','_roasts_on_shelf',
                                                   '_line_evidence','_inferable_lines','_archive_inferred',
                                                   '_requeue_inferred','_withdraw_inferred','_settle_drums',
                                                   '_settle_overdrawn','_stale_inferred_runs','_yieldable_drums')
       and (has_function_privilege('authenticated', p.oid, 'EXECUTE')
            or has_function_privilege('anon', p.oid, 'EXECUTE'))
  ) then
    raise exception 'a worker function (%) is executable by a client role; none of them checks permission', 'infer/draw/shelf/withdraw';
  end if;

  -- The eight follow-up workers exist, once each.
  select count(*) into v_n from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public'
     and p.proname in ('_line_evidence','_inferable_lines','_archive_inferred','_requeue_inferred',
                       '_withdraw_inferred','_settle_drums','_settle_overdrawn','_stale_inferred_runs');
  if v_n <> 8 then
    raise exception 'expected the 8 follow-up workers once each, found %', v_n;
  end if;

  -- 🔴 Nothing in this file deletes a pack_run row: a guess is withdrawn or
  -- redrawn, never removed, because recalls and signatures point at it.
  if exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
              where n.nspname = 'public'
                and p.proname in ('_bagging_trail_step','_archive_inferred','_requeue_inferred',
                                  '_withdraw_inferred','_settle_drums','_settle_overdrawn',
                                  'close_pack_run','record_pack_run')
                and p.prosrc ~* 'delete\s+from\s+(public\.)?pack_run\s') then
    raise exception 'a follow-up worker deletes pack_run rows';
  end if;

  -- The withdrawal columns are guarded.
  select count(*) into v_n from pg_constraint
   where conrelid = 'public.pack_run'::regclass
     and conname in ('pack_run_only_inferred_is_withdrawn','pack_run_withdrawal_says_why');
  if v_n <> 2 then
    raise exception 'pack_run is missing % of its 2 withdrawal constraints', 2 - v_n;
  end if;

  -- The step sweeps overdrawn drums every time.
  if not exists (select 1 from pg_proc where proname = '_bagging_trail_step'
                    and prosrc like '%public._settle_overdrawn(p_company_id%') then
    raise exception 'the step does not sweep overdrawn drums';
  end if;

  -- Shipped is fulfilled, in the one definition.
  if not exists (select 1 from pg_proc where proname = '_line_evidence'
                    and prosrc like '%''Shipped''%') then
    raise exception 'the line evidence does not count Shipped as fulfilled';
  end if;

  -- 🔴 Every writer of a RECORDED session's draws settles the drums it touched.
  -- One that does not lets a named drum be drawn past what was roasted.
  select count(*) into v_n from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname in ('close_pack_run','record_pack_run','_bagging_trail_step')
     and p.prosrc like '%public._settle_drums(%';
  if v_n <> 3 then
    raise exception 'only % of the 3 draw writers settle their drums', v_n;
  end if;

  -- The core takes the yield switch, and the gate turns it on.
  if not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
                  where n.nspname = 'public' and p.proname = '_pack_draw_plan_core'
                    and pg_get_function_identity_arguments(p.oid) like '%p_yield_inferred boolean, p_settled_only boolean%') then
    raise exception '_pack_draw_plan_core did not gain p_yield_inferred and p_settled_only';
  end if;

  -- Inference and the follow-up read one definition of a line that implies bagging.
  if not exists (select 1 from pg_proc where proname = '_bagging_trail_step'
                    and prosrc like '%public._inferable_lines(p_company_id)%'
                    and prosrc like '%public._stale_inferred_runs(p_company_id%') then
    raise exception 'the step does not infer and follow up from the one definition';
  end if;
  if not exists (select 1 from pg_proc where proname = '_inferable_lines'
                    and prosrc like '%public._line_evidence(p_company_id)%')
     or not exists (select 1 from pg_proc where proname = '_stale_inferred_runs'
                    and prosrc like '%public._line_evidence(p_company_id)%') then
    raise exception 'inference and the follow-up do not read the same line evidence';
  end if;

  if not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
                  where n.nspname = 'public' and p.proname = 'drain_inferred_bagging' and p.prokind = 'p') then
    raise exception 'the drain procedure is missing';
  end if;

  -- Only where pg_cron exists: a local rehearsal database has no cron schema,
  -- and asserting a job there would be asserting the environment, not the code.
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    execute 'select count(*) from cron.job where jobname = ''drain_inferred_bagging''' into v_n;
    if v_n <> 1 then
      raise exception 'drain_inferred_bagging is scheduled % times; it must be exactly once', v_n;
    end if;
  end if;

  -- ── the stock view kept its invoker rights, and carries origin ────────────
  if not exists (select 1 from pg_class
                  where relname = 'pack_run_remaining'
                    and reloptions @> array['security_invoker=true']) then
    raise exception 'pack_run_remaining lost security_invoker: every roastery''s bagging runs would be readable by every user';
  end if;
  if not exists (select 1 from information_schema.columns
                  where table_schema = 'public' and table_name = 'pack_run_remaining'
                    and column_name = 'origin') then
    raise exception 'pack_run_remaining does not carry origin, so the screens cannot hide inferred runs';
  end if;

  -- ── the archive and the queue are not client surfaces ─────────────────────
  if exists (select 1 from pg_class
              where relname in ('pack_run_source_superseded','pack_run_redraw')
                and not relrowsecurity) then
    raise exception 'the redraw archive or queue has RLS off';
  end if;
  if has_table_privilege('authenticated', 'public.pack_run_redraw', 'SELECT')
     or has_table_privilege('authenticated', 'public.pack_run_source_superseded', 'SELECT') then
    raise exception 'a signed-in user can read the redraw archive or queue directly';
  end if;

  raise notice 'the order proves the bagging: provenance on pack_run, 4 readers refuse it, 1 excludes it, the recall report labels it, a drum is empty when it cannot fill a bag, an inferred run follows its order line, a recorded session outranks an inferred one, and the backfill drains in committed batches';
end $$;

commit;
