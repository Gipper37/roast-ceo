-- recording a green coffee count needs the stock count permission, at the database too
--
-- WHAT WAS WRONG
--  The three functions that record a green coffee count carry no permission check of their
--  own: record_group_count_lbs (the pounds box), record_group_count_bags (the bags box) and
--  record_per_lot_count (Count by lot, Mark depleted, a quick-received lot). All three are
--  SECURITY INVOKER with EXECUTE granted to authenticated, and coffee_lot_count's only
--  policy is bare tenancy. The screens' actions require inventory.count (or inventory.edit
--  for Mark depleted and a quick-received lot), but a direct call to
--  /rest/v1/rpc/record_group_count_lbs skips them.
--  What stopped most of it is the shared step: every count inserts into coffee_lot_count,
--  whose statement trigger replays the FIFO through _recompute_origin_lot_consumption_core,
--  and that doorman (20261203000001) admits roast.log OR inventory.count OR
--  inventory.purchase. Its own comment says the entry points "carry no permission check of
--  their own" and that its 42501 "has in practice been the ONLY authorisation on the whole
--  green-count path".
--  That is not the count permission. inventory.count and inventory.purchase are plan-gated
--  and the Starter plan grants neither, but roast.log is not plan-gated. So on a Starter
--  company every role with roast.log (company_admin, facility_admin, manager,
--  roastery_manager, roastmaster, assistant_roaster) could record a count, which rewrites
--  lot remaining weights and replays every roast since the count date, with one direct
--  call, while every count screen refuses them. Measured on staging 2026-12-23 by moving
--  the demo company to Starter in a transaction that rolled back: its company_admin's
--  pounds-box count was accepted.
--
-- WHAT THIS DOES
--  Each function's first statement asks the question its screens ask, in the company that
--  owns the facility it is given (and only if that facility is one of the caller's own):
--    record_group_count_lbs, record_group_count_bags:  inventory.count
--    record_per_lot_count:  inventory.count or inventory.edit, because Mark depleted and a
--                           quick-received lot call it under inventory.edit
--  Refused: 42501, "You do not have permission to record a stock count." Service role, cron
--  and migrations carry no JWT and pass, the doorman's own first test.
--  Nothing else changes: each body is derived from its live text by one exact-once
--  insertion, never retyped, and keeps SECURITY INVOKER, its search_path (none), owner,
--  volatility and grants. coffee_lot_count's policy is left as it is: receipts, Combine
--  and snapshot jobs insert into it under other keys. The doorman stays as it is.
--  No app change: every action already requires these keys before it calls.
--  Who loses something: on Pro and above every role with roast.log or inventory.purchase
--  also holds inventory.count (staging's role_permissions, 2026-12-23), so only a Starter
--  company's direct calls change, and every count action already refuses those
--  (requirePermission reads the plan too).
--  Prod role_permissions, read-only, 2026-12-23: every role holding roast.log,
--  inventory.purchase or inventory.edit also holds inventory.count (accounting_admin,
--  assistant_roaster, company_admin, facility_admin, manager, roastery_manager, roastmaster).
--
-- HOW IT IS PROVED
--  P1 pins each live text by md5 and records each function's attributes. The md5 pins were
--  checked against prod on 2026-12-23 and match. V1 raises unless each body carries
--  exactly one guard naming its keys; V2 unless the rest of each body is byte-identical
--  (only the guard's length was added); V3 unless the attributes and grants are unchanged
--  and each is still one function. V1 raised against the unchanged functions (control).
--  Rehearsed on staging 2026-12-23 inside begin ... rollback with ON_ERROR_STOP, then, as
--  the demo company's company_admin, each in a transaction that rolled back:
--   Enterprise+: pounds box, bags box and Count by lot all save (before and after);
--   moved to Starter: the pounds box, bags box and Count by lot are refused 42501 by the
--     new guard (before: all three were accepted, through roast.log at the doorman);
--   the same person as staff: refused 42501 (before: refused by the doorman);
--   inventory.count taken off company_admin, inventory.edit kept: Count by lot saves
--     (Mark depleted's path), the pounds box is refused (before: accepted via roast.log).
--
-- ROLLBACK (no down file; never edit this once applied): re-derive each function with its
--  guard removed, asserting the guard text is found exactly once.

begin;
set local lock_timeout = '5s';

-- P1. Preconditions: each function is the text this derives from. Records the attributes.
do $pre$
declare
  v_want text[][] := array[
    array['public.record_group_count_lbs(text,text,date,numeric,text,text)',  '45a3d2188a0397181907d4380befdad2'],
    array['public.record_group_count_bags(text,text,date,numeric,text,text)', 'e44dd828e624783c1ad645477e8816b1'],
    array['public.record_per_lot_count(text,text,date,jsonb,text)',           'b8fa640bad7ec2b02338255ed5ba1a84']
  ];
  v_md5 text;
begin
  for i in 1 .. array_length(v_want, 1) loop
    if to_regprocedure(v_want[i][1]) is null then
      raise exception 'P1: % is missing', v_want[i][1];
    end if;
    select md5(p.prosrc) into v_md5 from pg_proc p where p.oid = to_regprocedure(v_want[i][1]);
    -- The texts as on staging 2026-12-23: record_group_count_lbs from 20261118000005,
    -- record_group_count_bags from 20261119000001, record_per_lot_count from 20260906000001.
    if v_md5 is distinct from v_want[i][2] then
      raise exception 'P1: % is not the text this migration derives from (md5 %)', v_want[i][1], v_md5;
    end if;
    perform set_config('strata.o28_attrs_' || i,
                       (select concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'),
                                         p.proowner::regrole, p.provolatile, coalesce(p.proacl::text, 'default'),
                                         length(p.prosrc))
                          from pg_proc p where p.oid = to_regprocedure(v_want[i][1])),
                       true);
  end loop;
  if not exists (select 1 from public.permissions where permission_id = 'inventory.count')
     or not exists (select 1 from public.permissions where permission_id = 'inventory.edit') then
    raise exception 'P1: inventory.count or inventory.edit is not in the permission catalogue, so the guard would refuse everyone';
  end if;
end
$pre$;

-- 1. The guard, inserted as each body's first statement.
do $derive$
declare
  v_guard_count text :=
       '    -- WHO MAY COUNT (20261223 o28). The screens'' actions require inventory.count; this is' || chr(10)
    || '    -- the same question for a direct call, in the company that owns the facility, and' || chr(10)
    || '    -- only if that facility is one of the caller''s own. The FIFO doorman downstream admits' || chr(10)
    || '    -- roast.log too, which is not plan-gated, so it is not this question. No JWT (service' || chr(10)
    || '    -- role, cron) passes.' || chr(10)
    || '    IF auth.uid() IS NOT NULL AND NOT COALESCE((' || chr(10)
    || '         SELECT public.auth_has_permission(''inventory.count'', f.company_id)' || chr(10)
    || '           FROM public.facilities f' || chr(10)
    || '          WHERE f.facility_id = p_facility_id' || chr(10)
    || '            AND f.company_id IN (SELECT public.auth_company_ids())), false) THEN' || chr(10)
    || '        RAISE EXCEPTION ''You do not have permission to record a stock count.''' || chr(10)
    || '          USING ERRCODE = ''insufficient_privilege'';' || chr(10)
    || '    END IF;' || chr(10)
    || chr(10);
  v_guard_lot text :=
       '  -- WHO MAY COUNT (20261223 o28). Count by lot asks inventory.count; Mark depleted and a' || chr(10)
    || '  -- quick-received lot call this under inventory.edit. The same question for a direct' || chr(10)
    || '  -- call, in the company that owns the facility, and only if that facility is one of' || chr(10)
    || '  -- the caller''s own. The FIFO doorman downstream admits roast.log too, which is not' || chr(10)
    || '  -- plan-gated, so it is not this question. No JWT (service role, cron) passes.' || chr(10)
    || '  if auth.uid() is not null and not coalesce((' || chr(10)
    || '       select public.auth_has_permission(''inventory.count'', f.company_id)' || chr(10)
    || '           or public.auth_has_permission(''inventory.edit'', f.company_id)' || chr(10)
    || '         from public.facilities f' || chr(10)
    || '        where f.facility_id = p_facility_id' || chr(10)
    || '          and f.company_id in (select public.auth_company_ids())), false) then' || chr(10)
    || '    raise exception ''You do not have permission to record a stock count.''' || chr(10)
    || '      using errcode = ''insufficient_privilege'';' || chr(10)
    || '  end if;' || chr(10)
    || chr(10);
  v_jobs text[][] := array[
    array['public.record_group_count_lbs(text,text,date,numeric,text,text)',
          'BEGIN' || chr(10) || '    SELECT company_id, true, origin' || chr(10) || '      INTO v_company, v_found, v_name' || chr(10),
          'count'],
    array['public.record_group_count_bags(text,text,date,numeric,text,text)',
          'BEGIN' || chr(10) || '    SELECT company_id, true, origin, NULLIF(bag_size, '''')::numeric' || chr(10),
          'count'],
    array['public.record_per_lot_count(text,text,date,jsonb,text)',
          'begin' || chr(10) || '  if p_facility_id is null or p_company_id is null or p_count_date is null then' || chr(10),
          'lot']
  ];
  v_def    text;
  v_anchor text;
  v_guard  text;
  v_hits   int;
  v_head   text;
begin
  for i in 1 .. array_length(v_jobs, 1) loop
    v_def    := pg_get_functiondef(to_regprocedure(v_jobs[i][1]));
    v_anchor := v_jobs[i][2];
    v_guard  := case v_jobs[i][3] when 'count' then v_guard_count else v_guard_lot end;
    v_hits := (length(v_def) - length(replace(v_def, v_anchor, ''))) / length(v_anchor);
    if v_hits <> 1 then
      raise exception '%: anchor found % times, expected exactly 1', v_jobs[i][1], v_hits;
    end if;
    -- The anchor's first line is the BEGIN; the guard goes right after it.
    v_head := split_part(v_anchor, chr(10), 1) || chr(10);
    v_def := replace(v_def, v_anchor, v_head || v_guard || substr(v_anchor, length(v_head) + 1));
    -- What V2 expects the body to have grown by: the guard, and nothing else.
    perform set_config('strata.o28_guard_len_' || i, length(v_guard)::text, true);
    execute v_def;
  end loop;
end
$derive$;

-- Verify, against the functions as they now stand.
do $verify$
declare
  v_fns text[] := array[
    'public.record_group_count_lbs(text,text,date,numeric,text,text)',
    'public.record_group_count_bags(text,text,date,numeric,text,text)',
    'public.record_per_lot_count(text,text,date,jsonb,text)'
  ];
  v_src    text;
  v_before text;
  v_after  text;
  v_n      int;
  v_added  int;
begin
  for i in 1 .. array_length(v_fns, 1) loop
    select p.prosrc into v_src from pg_proc p where p.oid = to_regprocedure(v_fns[i]);
    if v_src is null then
      raise exception 'V0: % is gone after the rewrite', v_fns[i];
    end if;

    -- V1. Exactly one guard, with the refusal, asking inventory.count (and, for per-lot,
    --     inventory.edit) in a facility of the caller's own. Raises on the old text, which
    --     asked no permission at all.
    select count(*) into v_n from regexp_matches(v_src, 'You do not have permission to record a stock count\.', 'g');
    if v_n <> 1 then
      raise exception 'V1: % carries % stock-count guards, expected 1', v_fns[i], v_n;
    end if;
    if position('auth_has_permission(''inventory.count'', f.company_id)' in v_src) = 0
       or position('auth_company_ids()' in v_src) = 0
       or position('insufficient_privilege' in lower(v_src)) = 0 then
      raise exception 'V1: % has a guard that does not ask inventory.count in the caller''s own facility', v_fns[i];
    end if;
    if i = 3 and position('auth_has_permission(''inventory.edit'', f.company_id)' in v_src) = 0 then
      raise exception 'V1: record_per_lot_count''s guard does not admit inventory.edit, so Mark depleted would be refused';
    end if;
    if i < 3 and position('inventory.edit' in v_src) <> 0 then
      raise exception 'V1: % admits inventory.edit, which its screens do not', v_fns[i];
    end if;
    -- The guard comes before anything the body writes.
    if position('You do not have permission to record a stock count.' in v_src)
       > least(nullif(position('INSERT INTO' in upper(v_src)), 0),
               nullif(position('UPDATE PUBLIC.' in upper(v_src)), 0),
               nullif(position('DELETE FROM' in upper(v_src)), 0)) then
      raise exception 'V1: %''s guard comes after a write', v_fns[i];
    end if;

    -- V2/V3. Attributes, grants, and length: only the guard was added.
    v_before := current_setting('strata.o28_attrs_' || i, true);
    if coalesce(v_before, '') = '' then
      raise exception 'V3 control: %''s attributes were never recorded, so V3 proves nothing', v_fns[i];
    end if;
    select concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'),
                     p.proowner::regrole, p.provolatile, coalesce(p.proacl::text, 'default'))
      into v_after from pg_proc p where p.oid = to_regprocedure(v_fns[i]);
    if v_after is distinct from regexp_replace(v_before, '\|[0-9]+$', '') then
      raise exception 'V3: the rewrite changed %''s security, search_path, owner, volatility or grants (was %, now %)',
        v_fns[i], v_before, v_after;
    end if;
    v_added := length(v_src) - split_part(v_before, '|', 6)::int;
    if v_added is distinct from nullif(current_setting('strata.o28_guard_len_' || i, true), '')::int then
      raise exception 'V2: % grew by % characters; only the guard should have been added', v_fns[i], v_added;
    end if;

    select count(*) into v_n from pg_proc p
     where p.pronamespace = 'public'::regnamespace
       and p.proname = split_part(split_part(v_fns[i], '.', 2), '(', 1);
    if v_n <> 1 then
      raise exception 'V3: there are % functions named %', v_n, v_fns[i];
    end if;
  end loop;

  raise notice 'record_group_count_lbs, record_group_count_bags and record_per_lot_count now ask the stock count permission themselves';
end
$verify$;

notify pgrst, 'reload schema';

commit;
