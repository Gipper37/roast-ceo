-- two dead size and count leftovers are dropped
--
-- WHAT WAS WRONG
--  Two things were left behind by the bag size and green coffee count work. Neither
--  changes what anybody sees today; both are surface nobody needs.
--
--  1. Policy catalog_read_global on public.size (SELECT, to authenticated, USING
--     company_id IS NULL). It let every signed-in member read "global" bag sizes.
--     20261202000003 made a size belong to one roastery and added
--     size_company_id_not_null, CHECK (company_id IS NOT NULL); 20261206000013
--     validated it. So no row can match this policy: it admits nothing on prod
--     (0 of 45 size rows have a NULL company_id, constraint validated) or on staging
--     (0 of 21, validated), both read 2026-12-23. 20261202000003 left it on purpose,
--     "a policy drop is not something to guess at" until staging had been read. It
--     has been now. The same policy name on bag_sizes, channel and the other shared
--     lookup tables is NOT touched: those tables do have global rows.
--
--  2. Function public.apply_group_count_to_lots(text,text,date,numeric). It was the
--     second half of the old two-step bag count (insert the audit row, then call
--     this). 20261119000001 replaced that with record_group_count_bags, one
--     transaction, because the two-step committed the audit row before this
--     function's refusal could fire. It kept this function only as "the backstop
--     for direct callers" while an app that still called it might be live. No app
--     calls it now: origin/main and the next release have only a comment naming it
--     (inventory/actions.ts), which that same release corrects. No function, view,
--     trigger or cron job calls it either: on prod and on staging, 2026-12-23, the
--     only other bodies that mention it are two comment lines, in
--     record_group_count_bags and _recompute_origin_lot_consumption_owner.
--     It still ran for anybody signed in: SECURITY INVOKER, EXECUTE granted to
--     authenticated, and no permission check of its own. 20261223000005 gave the
--     three live count functions a stock count permission check; this one never got
--     one, so it was the one way left to write a green coffee lot count that does not
--     ask inventory.count. Not measured; there is no reason to keep it to find out.
--
-- WHAT THIS DOES
--  Drops the policy on public.size only, and drops the function. Nothing else
--  changes: no table, column, grant, other policy or other function. The two comment
--  lines that still name the function are left alone; rewriting a live count
--  function to change a comment is not worth the risk.
--  Who loses something: nobody. The policy admits no row, and the function has no
--  caller.
--  App change: the comment in inventory/actions.ts that said this function refuses a
--  bag count on a mixed group now names record_group_count_bags, which is what does.
--
-- WHY THERE IS NO begin; / commit; IN THIS FILE
--  Everything is one DO block, which is one statement and so one transaction on its
--  own: if any check raises, nothing is dropped. It also lets the file be rehearsed
--  inside an outer begin ... rollback. lock_timeout is set for that transaction only.
--
-- HOW IT IS PROVED
--  P1 raises unless the function is the text this was written against (md5 below,
--  read from prod and from staging 2026-12-23, the same on both; 20261118000006 is
--  the last migration that defined it), unless
--  no other function calls it outside a -- comment, unless no pg_cron job names it
--  (staging has no pg_cron, so that test is skipped there), and unless public.size
--  has no NULL company_id row and its NOT NULL check is validated. A view, trigger
--  or policy that used the function would make the DROP itself fail, since it is not
--  CASCADE.
--  V1 raises unless the function and the policy are gone; V2 unless public.size lost
--  exactly that one policy and still has the policy that lets a roastery read its own
--  sizes; V3 unless every other table's catalog_read_global is still there; V4 unless
--  record_group_count_bags and record_group_count_lbs (the live count paths) are
--  still callable by authenticated.
--
-- ROLLBACK (no down file; never edit this once applied): re-create the policy with
--  create policy catalog_read_global on public.size for select to authenticated
--  using (company_id is null); and the function from 20261118000006, then
--  revoke execute from public and anon and grant it to authenticated and service_role.

do $o30$
declare
  c_fn constant text := 'public.apply_group_count_to_lots(text,text,date,numeric)';
  v_md5          text;
  v_caller       record;
  v_line         text;
  v_mentions     int := 0;
  v_size_before  int;
  v_size_after   int;
  v_other_before int;
  v_other_after  int;
  v_n            int;
begin
  perform set_config('lock_timeout', '5s', true);

  -- P1a. The function is the one this was written against.
  if to_regprocedure(c_fn) is null then
    raise exception 'P1: % is not here, so this migration has nothing to drop and was written for a different database', c_fn;
  end if;
  select md5(p.prosrc) into v_md5 from pg_proc p where p.oid = to_regprocedure(c_fn);
  if v_md5 is distinct from 'b160a60e84e3f30b9eaaf2d64168fa20' then
    raise exception 'P1: % is not the text this migration was written against (md5 %); somebody changed it, so it may be in use again', c_fn, v_md5;
  end if;

  -- P1b. No other function calls it. prosrc includes comments, so a line counts as a
  -- call only if the name appears before any -- on that line. A block comment would
  -- count as a call and stop the migration, which is the safe way to be wrong.
  for v_caller in
    select p.oid::regprocedure as fn, p.prosrc
      from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace
     where n.nspname not in ('pg_catalog', 'information_schema')
       and p.oid <> to_regprocedure(c_fn)
       and position('apply_group_count_to_lots' in lower(p.prosrc)) > 0
  loop
    for v_line in select x from regexp_split_to_table(v_caller.prosrc, E'\n') as x loop
      if position('apply_group_count_to_lots' in lower(v_line)) > 0 then
        v_mentions := v_mentions + 1;
        if position('apply_group_count_to_lots' in lower(split_part(v_line, '--', 1))) > 0 then
          raise exception 'P1: % still calls apply_group_count_to_lots (line: %), so it cannot be dropped', v_caller.fn, btrim(v_line);
        end if;
      end if;
    end loop;
  end loop;

  -- P1c. No scheduled job names it. Staging has no pg_cron.
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    execute $q$select count(*) from cron.job where position('apply_group_count_to_lots' in lower(command)) > 0$q$
      into v_n;
    if v_n > 0 then
      raise exception 'P1: % scheduled job(s) still call apply_group_count_to_lots', v_n;
    end if;
  end if;

  -- P1d. The size policy admits nothing, now or later.
  if exists (select 1 from public.size where company_id is null) then
    raise exception 'P1: public.size has a bag size with no roastery, which catalog_read_global is still showing to everyone; not dropping it';
  end if;
  if not exists (select 1 from pg_constraint
                  where conrelid = 'public.size'::regclass
                    and conname = 'size_company_id_not_null'
                    and contype = 'c'
                    and convalidated) then
    raise exception 'P1: size_company_id_not_null is missing or not validated, so a bag size with no roastery could still arrive; not dropping catalog_read_global';
  end if;

  select count(*) into v_size_before from pg_policy where polrelid = 'public.size'::regclass;
  select count(*) into v_other_before from pg_policy
   where polname = 'catalog_read_global' and polrelid <> 'public.size'::regclass;

  -- 1. The drops. Not CASCADE: anything that still depends on either makes this fail.
  drop policy if exists catalog_read_global on public.size;
  drop function if exists public.apply_group_count_to_lots(text, text, date, numeric);

  -- V1. Both gone.
  if to_regprocedure(c_fn) is not null
     or exists (select 1 from pg_proc p
                 where p.pronamespace = 'public'::regnamespace
                   and p.proname = 'apply_group_count_to_lots') then
    raise exception 'V1: apply_group_count_to_lots is still here';
  end if;
  if exists (select 1 from pg_policy
              where polrelid = 'public.size'::regclass and polname = 'catalog_read_global') then
    raise exception 'V1: catalog_read_global is still on public.size';
  end if;

  -- V2. public.size lost that one policy, and a roastery can still read its own sizes.
  select count(*) into v_size_after from pg_policy where polrelid = 'public.size'::regclass;
  if v_size_after <> v_size_before - 1 then
    raise exception 'V2: public.size had % policies and now has %; only one should have gone', v_size_before, v_size_after;
  end if;
  if not exists (select 1 from pg_policy
                  where polrelid = 'public.size'::regclass
                    and polcmd in ('r', '*')
                    and polpermissive
                    and position('auth_company_ids' in pg_get_expr(polqual, polrelid)) > 0) then
    raise exception 'V2: public.size has no policy left that lets a roastery read its own bag sizes';
  end if;

  -- V3. Every other table keeps its catalog_read_global.
  select count(*) into v_other_after from pg_policy
   where polname = 'catalog_read_global' and polrelid <> 'public.size'::regclass;
  if v_other_after <> v_other_before then
    raise exception 'V3: catalog_read_global on other tables went from % to %', v_other_before, v_other_after;
  end if;

  -- V4. The live count paths are untouched.
  if to_regprocedure('public.record_group_count_bags(text,text,date,numeric,text,text)') is null
     or not has_function_privilege('authenticated',
          'public.record_group_count_bags(text,text,date,numeric,text,text)', 'EXECUTE') then
    raise exception 'V4: record_group_count_bags is missing or authenticated cannot call it, so counting by bags would fail';
  end if;
  if to_regprocedure('public.record_group_count_lbs(text,text,date,numeric,text,text)') is null
     or not has_function_privilege('authenticated',
          'public.record_group_count_lbs(text,text,date,numeric,text,text)', 'EXECUTE') then
    raise exception 'V4: record_group_count_lbs is missing or authenticated cannot call it, so counting by weight would fail';
  end if;

  raise notice 'dropped catalog_read_global on public.size and apply_group_count_to_lots (% comment-only mention(s) elsewhere left as they are)', v_mentions;
end
$o30$;

notify pgrst, 'reload schema';
