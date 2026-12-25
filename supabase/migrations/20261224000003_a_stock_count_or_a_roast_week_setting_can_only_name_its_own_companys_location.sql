-- a stock count or a roast week setting can only name its own companys location
--
-- WHAT WAS WRONG
--  Four tables carry both a company_id and a facility_id. Their policies check that the
--  company on the row is the caller's. Nothing checks that the facility on the row
--  belongs to that company:
--
--    roast_stock_log        the counted bins (Roast > Plan Inputs). Insert and update need
--                           roast_stock.edit in the row's company. facility_id has no
--                           foreign key at all.
--    pack_stock_count       the counted bags. Writing needs pack.count in the row's
--                           company.
--    company_parameters     Configuration > Parameters, one row per facility and setting:
--                           the roast week reset day (RF1iFWjOh7), the orders reset day,
--                           retention, roast capacity hours, the stock count prompt,
--                           units, currency. Writing needs config.parameters in the row's
--                           company.
--    weekly_roast_snapshot  the finished roast weeks behind Reports. Any member of the
--                           row's company may write it.
--
--  So a person at roastery A could save a row carrying A's company and roastery B's
--  facility: with one direct call to the API, or through the app's own save actions,
--  which take the facility id from the browser (logRoastStock, logRoastStockBulk,
--  logBaggedStockCount, upsertParameter). B never sees the row, because the read policies
--  go by company. But everything that works for B by facility alone does:
--    - roast_plan_recompute is SECURITY DEFINER and builds B's roast plan from
--      roast_detail_by_blend and pack_shelf_counts_at_many, which take the newest count
--      of each bin and shelf `where facility_id = ...`. A's row becomes B's newest count.
--    - facility_week_starts (SECURITY DEFINER), snapshot_completed_roast_weeks (the daily
--      job) and the order graph refresh read a setting as
--      `where parameter_id = ... and facility_id = ... limit 1`. With A's row beside B's
--      own, B's roast week can start on A's day.
--    - weekly_roast_snapshot is unique on (facility_id, week_start), and the daily job
--      saves a week with ON CONFLICT (facility_id, week_start) DO UPDATE. A row A plants
--      for one of B's weeks is the row the job then fills with B's figures, still under
--      A's company_id: A reads B's ordered, roasted and sold totals for that week, and
--      B's own report loses it.
--  The stock count itself (stock_count), its "Not now" (stock_count_dismissal) and the
--  weekly targets (recipe_weekly_targets) already check the facility in their policies,
--  and stock_count_attach will not take another company's count lock (20261206000012).
--  The rows themselves were left open.
--  Prod, read-only, 2026-12-24: 0 rows in any of the four name a facility of another
--  company (129 counted bins, 302 counted bags, 78 settings, 678 snapshot weeks).
--  Staging, the same day: 0 as well. 24 of prod's snapshot weeks name a facility that no
--  longer exists; they are history, and this leaves them alone.
--
-- WHAT THIS DOES
--  One trigger function, public.guard_facility_in_company(), on all four tables, before
--  every insert and update. The facility decides the company:
--    - a row that names a facility and a different company, or a facility that is not
--      there, is refused: 42501 "That facility is not part of this company." (the words
--      the equipment and storefront guards already use);
--    - a row that names a facility and no company takes the facility's company, and the
--      table's own policy then judges that;
--    - a row that names no facility (a company-wide setting) is not this guard's
--      business;
--    - an update that moves neither id is left alone, so the 24 old snapshot weeks and
--      any other old row can still be read, corrected or deleted.
--  The facility is looked up as the caller. Under facilities' own read policy another
--  company's facility is not there, so the refusal says nothing about whose it is. The
--  service role, the daily jobs and SECURITY DEFINER functions see every facility, and
--  for them the guard holds the same rule: no path can write a row that points across
--  two companies.
--  The trigger is named zz_guard_facility_in_company, like the other tenant guards
--  (zz_guard_shop_config_tenant, zz_guard_equipment_tenant): it runs after the audit and
--  count-attach triggers, so it judges the row as it will be written, and before
--  zzz_guard_demo_readonly, which stays last.
--  Who loses something: nobody writing their own roastery's rows. Every writer was read
--  (app at 420fa81c and at origin/main; functions on prod, 2026-12-24): the app's save
--  actions send the signed-in person's company and one of its facilities (getTeamMember
--  already answers with the impersonated company when a developer is inside another
--  roastery); stock_count_finish writes the count's own company and facility, which
--  stock_count's policy already ties together; snapshot_completed_roast_weeks passes
--  each facility with its own company; company signup seeds the new facility under the
--  new company.
--  One thing is newly allowed: a row that names a facility and no company. The insert
--  policies refused it (no company is nobody's company); it now takes its facility's
--  company and is judged by the same policy, so it needs the same permission there as
--  any other row. The only code that sends such a row is the app's
--  setBackstockBufferPct, which nothing calls today.
--  No data is touched. No app change is needed.
--
-- ORDER. Either. The app on prod today and the app at 420fa81c both pass the guard.
--
-- NOT DONE HERE. 53 other tables carry both ids and have write policies that never
--  mention the facility (roaster_units, roast_log, orders and so on). Some may be held
--  together another way; none was read for this. This to-do names stock counts and the
--  roast week setting, and the rest need their writers read one table at a time, as
--  these four were. Prod, read-only, 2026-12-24: none of the 53 holds a row naming
--  another company's facility.
--
-- HOW IT IS PROVED
--  P1 raises unless the four tables and facilities have the columns this relies on, and
--  if a function of this name is already there. It records each table's other triggers
--  and warns (does not stop) if a row already names another company's facility, since
--  the guard should go on even then.
--  V1 raises unless each table carries exactly one zz_guard_facility_in_company: this
--  function, before insert or update, for each row, enabled, no column list, no WHEN.
--  V2 raises unless the only BEFORE trigger that runs after it is the demo guard.
--  V3 raises unless every other trigger on the four tables is unchanged.
--  V4 is the behaviour, on one facility, as the migration's own role, every row undone:
--  on each of the four tables a row carrying that facility and another company is
--  refused with 42501 and the words above, and so is a row naming a facility that does
--  not exist. A snapshot week for the facility under its own company is saved; one with
--  no company is saved under the facility's company; changing a figure on it is allowed;
--  moving it to another company or to a facility that is not there is refused. A setting
--  for the facility under its own company is saved, and so is a company-wide one with no
--  facility. Where there is no facility at all, V4 says so and is skipped.
--  Rehearsed 2026-12-24 on a throwaway local Postgres 17, not on staging (testers were
--  on it, and the 20 migrations before this one are not there yet).
--  scripts/verify/20261224000003_a_row_names_its_own_companys_facility_local_tests.sql
--  builds the four tables with prod's columns, constraints, policies and triggers as
--  read that day, plus the demo guard 20261223000019 puts on pack_stock_count.
--  stock_count_attach, handle_new_record, handle_updated_record, guard_demo_readonly and
--  auth_company_ids are prod's text; the permission check and the other trigger
--  functions are stand-ins that leave the two ids alone. Two roasteries, Alpha and
--  Bravo, one facility and one signed-in member each.
--  Before this migration (the control): Alpha's member saves a counted bin, a counted
--  bag, a roast week reset day and a snapshot week under Alpha's company and Bravo's
--  facility, and all four land. Bravo's member cannot see them; a SECURITY DEFINER read
--  by facility returns Alpha's reset day beside Bravo's own; the daily job's save for
--  that week lands on Alpha's row and Alpha's member reads Bravo's figure from it.
--  After it: the same four saves are refused with 42501 and the words above, as a
--  signed-in member and as the service role, and so is moving a row of one's own to the
--  other facility. Each member's own saves and edits go through, a typed count still
--  attaches to the open count, a setting with no company is saved under its facility's
--  company where the policy refused it before (and one naming the other roastery's
--  facility is refused), a company-wide setting is saved, and the daily job's save
--  inserts and then updates in place. The rows planted before are still there, can be
--  edited, put right or deleted, and cannot be moved to another wrong pairing; a week
--  of a deleted facility can be edited and deleted. The file ends ALL CHECKS PASSED,
--  and stops at the first failed check.
--  Controls on the same fixture: with this migration left out, the first "must be
--  refused" check fails ("it was saved"). A second run of this file stops at P1 and
--  leaves the four triggers as they were. V1 raised when one trigger was made with a
--  column list, V2 when a BEFORE trigger sorting after the guard was added, V3 when
--  another trigger was dropped in the same transaction, and V4 when the guard was made
--  to let a different company through; each time nothing was kept. On a copy with no
--  facility at all, V4 says so and is skipped, as it will be in CI's replay from
--  scratch.
--
-- ROLLBACK (no down file; never edit this once applied):
--  drop trigger zz_guard_facility_in_company on public.roast_stock_log;
--  drop trigger zz_guard_facility_in_company on public.pack_stock_count;
--  drop trigger zz_guard_facility_in_company on public.company_parameters;
--  drop trigger zz_guard_facility_in_company on public.weekly_roast_snapshot;
--  drop function public.guard_facility_in_company();

begin;

-- Creating a trigger waits for writers on the table (a count being saved, a setting
-- being changed, the daily snapshot). Five seconds, then fail and roll back rather than
-- queue everything behind it.
set local lock_timeout = '5s';

-- P1. Preconditions, the other triggers as they stand, and a count of what is already
--     there.
do $pre$
declare
  v_tables text[] := array['roast_stock_log', 'pack_stock_count', 'company_parameters', 'weekly_roast_snapshot'];
  v_tbl    text;
  v_col    text;
  v_n      bigint;
begin
  foreach v_tbl in array v_tables || array['facilities'] loop
    if to_regclass('public.' || v_tbl) is null then
      raise exception 'P1: public.% is missing', v_tbl;
    end if;
    foreach v_col in array array['facility_id', 'company_id'] loop
      if not exists (select 1 from pg_attribute a
                      where a.attrelid = to_regclass('public.' || v_tbl)
                        and a.attname = v_col and a.attnum > 0 and not a.attisdropped
                        and a.atttypid = 'text'::regtype) then
        raise exception 'P1: public.%.% is missing or is not text', v_tbl, v_col;
      end if;
    end loop;
  end loop;

  if to_regprocedure('public.guard_facility_in_company()') is not null then
    raise exception 'P1: public.guard_facility_in_company() already exists; this migration would not be the one that wrote it';
  end if;

  foreach v_tbl in array v_tables loop
    if exists (select 1 from pg_trigger t
                where t.tgrelid = to_regclass('public.' || v_tbl)
                  and t.tgname = 'zz_guard_facility_in_company' and not t.tgisinternal) then
      raise exception 'P1: public.% already carries zz_guard_facility_in_company', v_tbl;
    end if;

    perform set_config('strata.cc2_others_' || v_tbl,
                       coalesce((select string_agg(t.tgname || ':' || t.tgfoid::regprocedure::text
                                                   || ':' || t.tgtype || ':' || t.tgenabled::text,
                                                   ',' order by t.tgname)
                                   from pg_trigger t
                                  where t.tgrelid = to_regclass('public.' || v_tbl)
                                    and not t.tgisinternal), ''),
                       true);

    -- What is already there. The guard does not rewrite it, so say so loudly.
    execute format(
      'select count(*) from public.%I t join public.facilities f on f.facility_id = t.facility_id
        where f.company_id is distinct from t.company_id', v_tbl)
      into v_n;
    if v_n > 0 then
      raise warning 'P1: public.% already holds % row(s) naming another company''s facility. The guard stops new ones; these need a person to look at them.', v_tbl, v_n;
    end if;
  end loop;
end
$pre$;

-- 1. The guard.
create function public.guard_facility_in_company()
returns trigger
language plpgsql
set search_path = public, pg_temp
as $fn$
declare
  v_company text;
begin
  -- A company-wide setting names no facility: nothing to tie.
  if new.facility_id is null then
    return new;
  end if;

  -- An update that moves neither id leaves the row where it already was. Old rows
  -- (a snapshot week whose facility has since been deleted) stay editable.
  if tg_op = 'UPDATE'
     and new.facility_id is not distinct from old.facility_id
     and new.company_id is not distinct from old.company_id then
    return new;
  end if;

  -- Read as the caller: under facilities' own policy another company's facility is not
  -- there. A role that sees every facility is held to the same rule by the comparison.
  select f.company_id into v_company
    from public.facilities f
   where f.facility_id = new.facility_id;

  if not found then
    raise exception 'That facility is not part of this company.'
      using errcode = 'insufficient_privilege';
  end if;

  if new.company_id is null then
    -- The facility decides the company, never the caller. The table's own policy
    -- judges the row after this.
    new.company_id := v_company;
  elsif new.company_id is distinct from v_company then
    raise exception 'That facility is not part of this company.'
      using errcode = 'insufficient_privilege';
  end if;

  return new;
end
$fn$;

comment on function public.guard_facility_in_company() is
  'Trigger: a row that names a facility belongs to that facility''s company. A different company, or a facility that is not there, is refused (42501); no company takes the facility''s. Looked up as the caller, so another company''s facility is not there. On roast_stock_log, pack_stock_count, company_parameters and weekly_roast_snapshot.';

revoke all on function public.guard_facility_in_company() from public, anon;

-- 2. On the four tables. zz_ sorts after the audit and count-attach triggers and before
--    zzz_guard_demo_readonly.
create trigger zz_guard_facility_in_company
  before insert or update on public.roast_stock_log
  for each row execute function public.guard_facility_in_company();

create trigger zz_guard_facility_in_company
  before insert or update on public.pack_stock_count
  for each row execute function public.guard_facility_in_company();

create trigger zz_guard_facility_in_company
  before insert or update on public.company_parameters
  for each row execute function public.guard_facility_in_company();

create trigger zz_guard_facility_in_company
  before insert or update on public.weekly_roast_snapshot
  for each row execute function public.guard_facility_in_company();

-- Verify, against the tables as they now stand.
do $verify$
declare
  v_tables  text[] := array['roast_stock_log', 'pack_stock_count', 'company_parameters', 'weekly_roast_snapshot'];
  v_refused text := 'That facility is not part of this company.';
  v_tbl     text;
  v_n       int;
  v_have    record;
  v_after   text;
  v_others  text;
  v_fac     text;
  v_co      text;
  v_other   text;
  v_sql     text;
  v_saved   boolean;
  v_state   text;
  v_msg     text;
  v_id      uuid;
  v_got     text;
  v_move    text;
  v_swap    text;
begin
  foreach v_tbl in array v_tables loop
    -- V1. One guard, shaped as written.
    select count(*) into v_n
      from pg_trigger t
     where t.tgrelid = to_regclass('public.' || v_tbl)
       and t.tgname = 'zz_guard_facility_in_company' and not t.tgisinternal;
    if v_n <> 1 then
      raise exception 'V1: public.% carries % zz_guard_facility_in_company triggers, expected 1', v_tbl, v_n;
    end if;
    select t.tgfoid, t.tgtype, t.tgenabled, t.tgattr::text as attr, (t.tgqual is null) as no_when
      into v_have
      from pg_trigger t
     where t.tgrelid = to_regclass('public.' || v_tbl)
       and t.tgname = 'zz_guard_facility_in_company' and not t.tgisinternal;
    if v_have.tgfoid <> 'public.guard_facility_in_company()'::regprocedure
       or v_have.tgtype <> (1 | 2 | 4 | 16)  -- row, before, insert, update
       or v_have.tgenabled <> 'O'
       or v_have.attr <> ''
       or not v_have.no_when then
      raise exception 'V1: the guard on public.% is not as written (function %, type %, enabled %, columns "%", no WHEN %)',
        v_tbl, v_have.tgfoid::regprocedure, v_have.tgtype, v_have.tgenabled, v_have.attr, v_have.no_when;
    end if;

    -- V2. It judges the row as it will be written: only the demo guard runs after it.
    --     Triggers fire in byte order of their names, hence the C collation.
    select string_agg(t.tgname::text, ',' order by t.tgname) into v_after
      from pg_trigger t
     where t.tgrelid = to_regclass('public.' || v_tbl)
       and not t.tgisinternal
       and (t.tgtype & 2) <> 0         -- before
       and (t.tgtype & 1) <> 0         -- for each row
       and (t.tgtype & (4 | 16)) <> 0  -- insert or update
       and t.tgname::text collate "C" > 'zz_guard_facility_in_company'
       and t.tgname <> 'zzz_guard_demo_readonly';
    if v_after is not null then
      raise exception 'V2: on public.% these BEFORE triggers run after the facility guard and could change the row it judged: %', v_tbl, v_after;
    end if;

    -- V3. Nothing else on the table changed.
    select coalesce(string_agg(t.tgname || ':' || t.tgfoid::regprocedure::text
                               || ':' || t.tgtype || ':' || t.tgenabled::text,
                               ',' order by t.tgname), '')
      into v_others
      from pg_trigger t
     where t.tgrelid = to_regclass('public.' || v_tbl)
       and not t.tgisinternal
       and t.tgname <> 'zz_guard_facility_in_company';
    if v_others is distinct from current_setting('strata.cc2_others_' || v_tbl, true) then
      raise exception 'V3: the other triggers on public.% changed (were %, now %)',
        v_tbl, current_setting('strata.cc2_others_' || v_tbl, true), v_others;
    end if;
  end loop;

  -- V4. The behaviour, on one facility. Every row written here is undone.
  select f.facility_id, f.company_id into v_fac, v_co
    from public.facilities f
   order by f.facility_id
   limit 1;

  if v_fac is null then
    raise notice 'V4 skipped: there is no facility here to probe';
  else
    -- Another real company where there is one, so the row is the very one this refuses.
    select coalesce((select c.company_id from public.companies c
                      where c.company_id <> v_co order by c.company_id limit 1),
                    'cc2-no-such-company')
      into v_other;

    -- Refused: this facility under another company, and a facility that is not there.
    foreach v_sql in array array[
      format('insert into public.roast_stock_log (stock_type, blend_id, facility_id, company_id, lbs_in_stock) values (''blend'', ''cc2-probe'', %L, %L, 0)', v_fac, v_other),
      format('insert into public.roast_stock_log (stock_type, blend_id, facility_id, company_id, lbs_in_stock) values (''blend'', ''cc2-probe'', %L, %L, 0)', 'cc2-no-such-facility', v_co),
      format('insert into public.pack_stock_count (company_id, facility_id, product_id, counted_bags, system_bags) values (%L, %L, ''cc2-probe'', 0, 0)', v_other, v_fac),
      format('insert into public.pack_stock_count (company_id, facility_id, product_id, counted_bags, system_bags) values (%L, %L, ''cc2-probe'', 0, 0)', v_co, 'cc2-no-such-facility'),
      format('insert into public.company_parameters (company_id, facility_id, value) values (%L, %L, ''cc2 probe'')', v_other, v_fac),
      format('insert into public.company_parameters (company_id, facility_id, value) values (%L, %L, ''cc2 probe'')', v_co, 'cc2-no-such-facility'),
      format('insert into public.weekly_roast_snapshot (facility_id, company_id, week_start) values (%L, %L, date ''1900-01-01'')', v_fac, v_other),
      format('insert into public.weekly_roast_snapshot (facility_id, company_id, week_start) values (%L, %L, date ''1900-01-01'')', 'cc2-no-such-facility', v_co)
    ] loop
      v_saved := false;  v_state := null;  v_msg := null;
      begin
        execute v_sql;
        v_saved := true;
        raise exception 'undo' using errcode = 'CC2UN';
      exception when others then
        get stacked diagnostics v_state = returned_sqlstate, v_msg = message_text;
      end;
      if v_saved then
        raise exception 'V4: a row naming another company''s facility, or a facility that is not there, was saved: %', v_sql;
      end if;
      if v_state is distinct from '42501' or v_msg is distinct from v_refused then
        raise exception 'V4: refused, but not by the facility guard (% %): %', v_state, v_msg, v_sql;
      end if;
    end loop;

    -- Saved: the facility under its own company, on the two tables where a probe row
    -- can stand with no other record behind it. Anything but the undo fails the migration.
    begin
      -- A snapshot week, a figure changed on it, then two moves that must be refused.
      insert into public.weekly_roast_snapshot (facility_id, company_id, week_start)
      values (v_fac, v_co, date '1900-01-01')
      returning snapshot_id into v_id;
      update public.weekly_roast_snapshot set roast_count = 1 where snapshot_id = v_id;
      begin
        update public.weekly_roast_snapshot set company_id = v_other where snapshot_id = v_id;
        v_move := 'saved';
      exception when insufficient_privilege then
        get stacked diagnostics v_move = message_text;
      end;
      begin
        update public.weekly_roast_snapshot set facility_id = 'cc2-no-such-facility' where snapshot_id = v_id;
        v_swap := 'saved';
      exception when insufficient_privilege then
        get stacked diagnostics v_swap = message_text;
      end;

      -- A snapshot week with no company takes the facility's.
      insert into public.weekly_roast_snapshot (facility_id, company_id, week_start)
      values (v_fac, null, date '1900-01-08')
      returning company_id into v_got;

      -- A setting for the facility under its own company, and a company-wide one.
      insert into public.company_parameters (company_id, facility_id, value)
      values (v_co, v_fac, 'cc2 probe');
      insert into public.company_parameters (company_id, facility_id, value)
      values (v_co, null, 'cc2 probe');

      raise exception 'undo' using errcode = 'CC2UN';
    exception when sqlstate 'CC2UN' then
      null;
    end;
    if v_move is distinct from v_refused then
      raise exception 'V4: moving a snapshot week to another company was not refused by the facility guard (%)', v_move;
    end if;
    if v_swap is distinct from v_refused then
      raise exception 'V4: moving a snapshot week to a facility that is not there was not refused by the facility guard (%)', v_swap;
    end if;
    if v_got is distinct from v_co then
      raise exception 'V4: a row with no company took % and not its facility''s company %', v_got, v_co;
    end if;

    if exists (select 1 from public.weekly_roast_snapshot
                where facility_id = v_fac and week_start in (date '1900-01-01', date '1900-01-08'))
       or exists (select 1 from public.company_parameters where value = 'cc2 probe') then
      raise exception 'V4: a probe row was left behind';
    end if;
  end if;

  raise notice 'roast_stock_log, pack_stock_count, company_parameters and weekly_roast_snapshot now refuse a row that names another company''s facility';
end
$verify$;

commit;
