-- Recording a stock count is not logging a roast.
--
-- Owner, 2026-12-03: "fix the count issue if indeed it is an issue. we just
-- fixed a count issue that was blocking save so check that work first."
--
-- Checked that work first: the count fix he remembers is logBaggedStockCount /
-- pack_stock_count, the SHELF count of finished bags, 2026-11-23. This is a
-- different path -- the GREEN coffee group count -- and it is a real issue.
--
-- MEASURED on prod as Maile (accounting_admin: inventory.count yes, roast.log
-- no), 30 MCR origins, a count back-dated 45 days, every write rolled back:
--
--   pounds box  (record_group_count_lbs)   11 ok |  8 x 42501 | 11 x P0001
--   bags box    (record_group_count_bags)  21 ok |  5 x 42501 |  4 x P0001
--
-- The P0001s are a correct business refusal -- "there are no received lots of X
-- to record a count against", because that back-date precedes those origins'
-- first receipt -- and not a defect. The 42501s are:
--
--   new row violates row-level security policy for table
--   "roast_log_lot_consumption"
--
-- The control settles that it is permission-shaped and not data-shaped: the
-- identical pounds loop as Rebecca (facility_admin, holds roast.log) returns
-- 19 ok, ZERO 42501, and the same 11 P0001 -- and 19 = 11 + 8. Every origin
-- Maile is refused on, a roast.log holder saves.
--
-- WHY A COUNT DATED TODAY SAVES, which is why this sat unseen: a count sets the
-- replay watermark to the count date, so a count dated today leaves the
-- post-watermark roast loop empty and nothing writes the ledger at all. Only a
-- BACK-DATED count replays roasts, and the UI permits one -- DateInput max=today
-- on both the per-row and the bulk count box. The operator sees Next's masked
-- generic error, and nothing reaches /dev/errors: recordCoffeeCountLbs does
-- `if (rpcErr) throw rpcErr`, and a PostgrestError is not an Error.
--
-- WHERE IT RAISES -- the stack, not a reading of the code:
--
--   record_group_count_lbs line 58      INSERT INTO coffee_lot_count
--     -> coffee_lot_count_recompute()   AFTER INSERT ... FOR EACH STATEMENT
--       -> recompute_origin_lot_consumption
--         -> _recompute_origin_lot_consumption_core line 276, or 223 on the
--            pre-blend branch -- different line, same INSERT
--           -> _deduct_origin_fifo line 42
--             -> INSERT INTO roast_log_lot_consumption      42501
--
-- That table's write policy gates on auth_roast_log_company_ids(). Same cause
-- and same answer as 20260910000021 and 20261202000002: permission belongs on
-- the ACT -- counting coffee needs inventory.count -- not on the derived
-- bookkeeping that follows from it.
--
-- WHY THE FIX IS HERE AND NOT ON THE TWO ENTRY POINTS. They do not reach the
-- replay the same way:
--   record_group_count_lbs    the INSERT's trigger AND a second direct call (line 109)
--   record_group_count_bags   the INSERT's trigger only -- its own body says so
-- so flipping the trigger function alone just moves the refusal from line 58 to
-- line 109. Both routes converge on the core, and the core holds BOTH the
-- DELETE and the INSERT. (Making only _deduct_origin_fifo definer is the trap:
-- RLS turns the core's refused DELETE into zero rows and raises nothing, so the
-- re-INSERT would double every ledger row it was meant to replace.) The core is
-- what must run with owner rights.
--
-- NOT RETYPED, and not flag-flipped either. The core is 308 lines, so ALTER ...
-- RENAME moves it behind a doorman without touching a character of it, and the
-- doorman takes the name both callers already use -- so neither caller, and no
-- frontend call, changes. The shape is this chain's own: attribute_after_stock_event
-- is already a definer doorman in front of _attribute_unsourced_for_origin,
-- with the same auth.uid() test, the same errcode, and EXECUTE revoked from
-- authenticated on the worker. (That one being definer already is exactly why a
-- count dated today gets as far as it does.)
--
-- WHY THE DOORMAN CHECKS THE FACILITY AND NOT JUST THE ORIGIN. Of the body's
-- three direct writes, all are scoped to (origin, facility) explicitly -- but
-- "all three writes, all scoped" was my claim and it was too narrow twice over.
-- The roast loop selects on rl.facility_id ALONE; and the loop also allocates
-- against v_bc.component_origin, taken from jsonb_each_text(roast_log.planned_lots)
-- and explicitly IS DISTINCT FROM p_origin_id -- an origin this doorman never
-- validates, out of tenant-writable data, behind recipe_components.coffee_item
-- whose FK is single-column (no company tie: the same class 20261202000002
-- closes on the purchase table and does NOT close here). Four further writers
-- fire at the end of the body that the count of three omits. What holds the
-- tenant line is that _deduct_origin_fifo AND-s cip.facility_id = p_facility_id
-- unconditionally, and 20261202000002's facility composite FK then forces every
-- purchase row at that facility onto that facility's company. So THE FACILITY
-- CHECK PLUS THAT FK ARE WHAT MAKE THIS SAFE -- drop either and the owner-rights
-- core becomes a cross-tenant write primitive. Logged for its own migration:
-- a composite FK on recipe_components (coffee_item, company_id).
-- Under RLS a tenant saw only their own roasts there; as owner it would see
-- every roast at that facility. A facility belongs to one company, so checking
-- the facility is what keeps that loop inside the caller's tenant. Checking only
-- the origin would not -- and this function takes no company argument to trust.
--
-- ONE FORWARD-LOOKING RISK, recorded rather than designed around: the doorman
-- FAILS CLOSED, so an origin that resolves to no company at all -- a
-- recipe_components.coffee_item, roast_log.origin_id or coffee_source.origin_id
-- with no coffee_inventory row, or one whose company_id went NULL -- turns what
-- is a no-op today into insufficient_privilege, and the path that would feel it
-- is a retro roast EDIT (roast_log_lot_recompute -> recompute_or_enqueue -> here),
-- which cannot fail today. There are 0 such rows now and the schema does not
-- forbid them. Failing closed is right for an authorisation gate, so it stays;
-- it is on the list rather than papered over.
--
-- Measured before writing it, and then re-measured because the first scope was
-- wrong: 57 pairs is the purchase table alone, but the replay is also fed from
-- recipe components and from roast_log's own origin. The real universe is 70
-- distinct (origin, facility) pairs over 70 origins, of which 0 have an origin
-- resolving to no company, 0 a facility resolving to no company, and 0 the two
-- disagreeing -- so the conclusion survives the undercount, but it was not the
-- set I had measured. Generate the scope; do not hand-pick the obvious table.
--
-- WHAT THIS MAKES REDUNDANT, flagged and deliberately NOT removed here:
-- 20261202000002's ALTER of shipment_lot_recompute to SECURITY DEFINER. That
-- trigger writes nothing itself -- it loops and calls recompute_or_enqueue --
-- and both of its branches are covered once the core runs as owner, since
-- lot_recompute_queue is gated on plain tenancy rather than roast.log. Its two
-- composite foreign keys are still wanted and still do real work. The ALTER is
-- now surface with no purpose. It was harmless either way (a definer function
-- does not change auth.uid(), so this doorman still sees the real caller), and
-- it came out in the same batch as this one, which also renamed that file to
-- 20261202000002_a_purchase_cannot_name_another_tenants_coffee.sql for what it
-- now does: the two composite foreign keys, which stay.

begin;

-- The replay body, untouched, moves behind the doorman. Its comment moves with
-- it, so restate what it now is.
alter function public._recompute_origin_lot_consumption_core(text, text)
  rename to _recompute_origin_lot_consumption_owner;

-- Only the doorman may call it. service_role keeps EXECUTE: it carries no JWT
-- and is already trusted. Nothing else calls it -- the two call sites in the
-- database name _recompute_origin_lot_consumption_core, which is the doorman
-- below, and 20260910000022 is the reminder that a revoke here would otherwise
-- land on an invoker caller the same day.
--
-- REVOKED FROM public AND NOT JUST authenticated, which the rehearsal on the
-- prod schema dump is what caught: a function whose ACL has never been touched
-- carries Postgres's default EXECUTE for PUBLIC, and authenticated is in
-- PUBLIC. Revoking only the named role left the worker reading
-- acl={=X/postgres,postgres=X/postgres} -- still open to everyone. Prod's ACL
-- on this function happens to be explicit today, so the narrow revoke would
-- have been enough THERE, but the three environments do not agree on grants and
-- staging has not been read. Same family as the revoke-from-public gotcha, in
-- the other direction. Then the trusted role is granted back by name rather
-- than left to a default.
revoke all on function public._recompute_origin_lot_consumption_owner(text, text)
  from public, anon, authenticated;
grant execute on function public._recompute_origin_lot_consumption_owner(text, text)
  to service_role;

comment on function public._recompute_origin_lot_consumption_owner(p_origin_id text, p_facility_id text) is
  'The FIFO replay itself, body unchanged since it was cloned from recompute_origin_lot_consumption. Runs with the rights of whoever calls it, and since 20261203000001 the only caller is _recompute_origin_lot_consumption_core, which is SECURITY DEFINER -- so this rebuilds the ledger with owner rights and does not need the caller to hold roast.log. Every statement in here is scoped to (p_origin_id, p_facility_id) EXCEPT the roast loop, which selects on p_facility_id alone; the doorman is what keeps that inside one tenant. Do not grant EXECUTE on this to authenticated.';

-- The doorman, at the name both callers already use.
create function public._recompute_origin_lot_consumption_core(p_origin_id text, p_facility_id text)
  returns void
  language plpgsql
  security definer
  set search_path to 'public', 'pg_temp'
as $fn$
declare
  v_company text;
begin
  -- Service role, cron and the queue drainer carry no JWT and are trusted.
  if auth.uid() is not null then

    -- WHOSE COFFEE. Both halves are load-bearing: the origin scopes the lot
    -- writes, the facility scopes the roast loop, which selects on facility
    -- alone. v_company comes back constrained to one of the caller's own
    -- companies, so it is safe to authorise against below.
    select ci.company_id into v_company
      from public.coffee_inventory ci
     where ci.origin_id = p_origin_id
       and ci.company_id in (select public.auth_company_ids())
     limit 1;

    if v_company is null or not exists (
         select 1 from public.facilities f
          where f.facility_id = p_facility_id
            and f.company_id in (select public.auth_company_ids()))
    then
      raise exception 'That coffee is not yours.' using errcode = 'insufficient_privilege';
    end if;

    -- AND WHETHER THEY MAY TOUCH IT. Tenancy is not authorisation, and this is
    -- the half I first left out. The RLS these owner rights bypass gates on
    -- auth_roast_log_company_ids() -- tenancy AND roast.log -- so it was doing
    -- double duty, and a doorman testing only auth_company_ids() (bare `team`
    -- membership, no permission key anywhere in it) would hand a destructive
    -- replay to every active team member: staff, sales_person, accounting_view
    -- and equipment_tech hold neither roast.log nor inventory.count, and on
    -- prod today 5 staff and 1 sales_person would have gained it. The entry
    -- points cannot be relied on to stop them either -- record_group_count_lbs
    -- and record_group_count_bags carry no permission check of their own, and
    -- coffee_lot_count's only policy is bare tenancy, so this 42501 has in
    -- practice been the ONLY authorisation on the whole green-count path.
    --
    -- So admit exactly the acts that legitimately cause a replay. Relative to
    -- today this refuses everyone who is refused now and admits only the
    -- inventory.count / inventory.purchase holders the fix exists for.
    if not (public.auth_has_permission('roast.log', v_company)
         or public.auth_has_permission('inventory.count', v_company)
         or public.auth_has_permission('inventory.purchase', v_company)) then
      raise exception 'You cannot change how stock is attributed.'
        using errcode = 'insufficient_privilege';
    end if;
  end if;

  perform public._recompute_origin_lot_consumption_owner(p_origin_id, p_facility_id);
end;
$fn$;

-- `anon` by name, not just `public`: a revoke from PUBLIC does not strip an
-- explicit role grant, and supabase_admin's default ACL for functions in this
-- schema includes anon=X where postgres's does not. anon's auth.uid() is NULL,
-- which is the trusted-bypass branch above -- so an anon grant here would be an
-- unauthenticated owner-rights replay. This is the same argument the worker's
-- revoke already makes; I had not applied it to the doorman.
revoke all on function public._recompute_origin_lot_consumption_core(text, text)
  from public, anon;
grant execute on function public._recompute_origin_lot_consumption_core(text, text)
  to authenticated, service_role;

comment on function public._recompute_origin_lot_consumption_core(p_origin_id text, p_facility_id text) is
  'Tenancy doorman in front of the FIFO replay, added 20261203000001 so that recording a green stock count no longer requires roast.log: the replay rewrites roast_log_lot_consumption, whose write policy gates on auth_roast_log_company_ids(), and an accounting_admin holds inventory.count without it. Keeps the name its two callers (recompute_origin_lot_consumption and record_group_count_lbs) already use. Same shape as attribute_after_stock_event.';

commit;
