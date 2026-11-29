-- One bad order line cannot stop the bagging trail.
--
-- Found on STAGING the day 20261129000001 shipped, by running its drain by hand
-- (staging has no pg_cron, so nothing runs it there on its own). A demo order
-- line names a product that no longer exists. Inferring a run from it trips
-- pack_run_product_id_fkey; the step raises and rolls back; and because the
-- replay runs oldest first, the same line comes up first on every tick. The
-- drain's own handler (20261129000001) keeps OTHER roasteries draining, but
-- this one's trail stops for good with only a WARNING in the log. Staging
-- stalled after 120 inferred runs with 5 sessions still queued.
--
-- Prod has none of these lines today (0 fulfilled MCR lines with a missing
-- product or facility, read 2026-11-29), but nothing stops a product being
-- deleted tomorrow. So both halves:
--   1. _line_evidence: a line whose product or facility is gone is not
--      evidence (it is "usable" no more), so it is never inferred, and a guess
--      already made from it is withdrawn like any other unusable line.
--   2. _bagging_trail_step: each event runs in its own sub-transaction. One
--      that fails is undone, reported as a WARNING and counted
--      ('events_failed'), and the rest of the step goes on.
--
-- Both bodies are the 20261129000001 text with exactly those edits. That file
-- is applied on staging and is never edited.

begin;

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
           -- 🔴 and the product and facility it names still exist. A line on
           -- staging named a deleted product, so the run it implied could not
           -- be written (pack_run_product_id_fkey) and the trail stopped there.
           -- 20261129000003.
           and pd.product_id is not null
           and (coalesce(od.facility_id, o.facility_id) is null
                or exists (select 1 from public.facilities f
                            where f.facility_id = coalesce(od.facility_id, o.facility_id)))
    from public.order_details od
    join public.orders o on o.order_id = od.order_id
    left join public.products pd on pd.product_id = od.product_id
    left join lateral (
      select sum(a.bags) as bags from public.pack_run_allocation a
       where a.order_detail_id = od.order_detail_id and a.released_at is null) al on true
   where od.company_id = p_company_id
$function$;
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
  v_failed    int     := 0;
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
    -- 🔴 ONE EVENT THAT FAILS IS LOGGED AND PASSED, NOT ALLOWED TO STOP THE
    -- TRAIL. Events run oldest first, so an event that always fails (on staging,
    -- an order line naming a product that no longer exists tripped the products
    -- foreign key) came first on every tick and rolled the whole step back: the
    -- roastery's trail stopped for good with only a warning to show for it. Each
    -- event now runs in its own sub-transaction; a failure undoes that event
    -- only, is reported, and the rest go on. 20261129000003.
    begin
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
    exception when others then
      v_failed := v_failed + 1;
      raise warning '_bagging_trail_step: % % % skipped: % (%)',
        p_company_id, v_ev.kind, v_ev.ref, sqlerrm, sqlstate;
    end;
  end loop;

  return jsonb_build_object(
    'from', v_from,
    'events', v_withdrawn + v_refreshed + v_swept + v_inferred + v_redrawn + v_reguessed,
    'runs_inferred', v_inferred, 'sessions_redrawn', v_redrawn,
    'runs_withdrawn', v_withdrawn, 'runs_followed_their_line', v_refreshed,
    'runs_swept_off_overdrawn_drums', v_swept, 'runs_redrawn', v_reguessed,
    'runs_yielded_to_sessions', v_yielded,
    'lbs_drawn', round(v_taken, 1),
    'events_short', v_short, 'lbs_unaccounted', round(v_unmet, 1),
    'events_failed', v_failed);
end;
$function$;

revoke all on function public._line_evidence(text) from public, anon, authenticated;
revoke all on function public._bagging_trail_step(text, int) from public, anon, authenticated;

do $$
begin
  if not exists (select 1 from pg_proc where proname = '_line_evidence'
                    and prosrc like '%pd.product_id is not null%'
                    and prosrc like '%public.facilities f%') then
    raise exception 'the line evidence still accepts a line whose product or facility is gone';
  end if;
  if not exists (select 1 from pg_proc where proname = '_bagging_trail_step'
                    and prosrc like '%exception when others then%'
                    and prosrc like '%events_failed%') then
    raise exception 'one failing event can still stop the bagging trail';
  end if;
  if (select count(*) from pg_proc where proname in ('_line_evidence','_bagging_trail_step')) <> 2 then
    raise exception 'expected _line_evidence and _bagging_trail_step once each';
  end if;
  if has_function_privilege('authenticated', 'public._bagging_trail_step(text, int)', 'EXECUTE')
     or has_function_privilege('anon', 'public._bagging_trail_step(text, int)', 'EXECUTE')
     or has_function_privilege('authenticated', 'public._line_evidence(text)', 'EXECUTE') then
    raise exception 'a bagging worker is executable by a client role';
  end if;
  raise notice 'one bad order line cannot stop the bagging trail: a gone product or facility is not evidence, and a failing event is skipped, not fatal';
end $$;

commit;
