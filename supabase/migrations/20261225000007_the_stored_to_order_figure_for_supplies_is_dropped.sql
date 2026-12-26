-- the stored to order figure for supplies is dropped
--
-- WHAT WAS WRONG
--  consumable_inventory.to_order is a stored "how many to buy" number: par less what is on
--  the floor once stock is at the restock level, else 0. It does not know what is already
--  bought and on its way, so it says to buy the same boxes twice.
--  The app stopped showing it, then stopped reading it: the supplies pages work the figure
--  out themselves and count what is coming. It is still written on every order line, count
--  and receipt, and would mislead whoever next picked it up.
--  Prod, read-only, 2026-12-26 UTC: 389 supplies, 31 with a number above zero.
--
-- WHAT THIS DOES
--  1. Re-derives the four functions that name the column from their live text, taking out
--     only those lines. In stock, par, restock level and daily usage are worked out exactly
--     as before. In recalculate_consumables_on_order_status only a comment named it.
--  2. Drops the column. No CASCADE.
--  THIS CANNOT BE UNDONE. The rollback below brings the column and its rule back, not the
--  numbers as they stood. Every one of them was worked out from stock, par and restock
--  level, which all stay.
--  The green coffee columns of the same name went in 20261225000004, which runs first.
--
-- RELEASE ORDER
--  Safe ahead of the app. Prod serves a711ea3b (read off /api/build-id, 2026-12-26 UTC),
--  which is origin/main: it names this column only in comments, tests, old audit notes and
--  the generated types file, and no read of consumable_inventory asks for "*".
--  🔴 Do not put the app back to a build older than that afterwards: those builds ask for
--  this column by name and their supplies pages would fail.
--  ONE READER OUTSIDE THE APP. Prod's query statistics (kept since 2026-04-02) hold one
--  statement in the retired AppSheet's style, run as the postgres login, that names it:
--    SELECT "consumable_inventory_id", ... "to_order", ... FROM "public"."consumable_inventory"
--      WHERE "facility_id" = $1                                         1,532 calls
--  Counted 2026-12-26 00:51 UTC. Count again before this reaches prod: if it has grown, that
--  program still runs and will break on this drop. (Its two green coffee statements stood at
--  1,526 and 1,360, the same as when 20261225000004 was written.)
--
-- HOW IT IS PROVED
--  One DO block, so one transaction: if any check raises, nothing has changed.
--  P1 raises unless the column is there; unless each function is the text this was written
--  from (md5 of prosrc, the same on prod and staging) and holds the text to be removed
--  exactly once; unless no other function's code names the column; and unless nothing hangs
--  off it but its default.
--  V1 the column is gone. V2 no function names it, and putting the old lines back gives the
--  pinned text byte for byte. V3 security, search_path, owner, volatility and grants of each
--  function are unchanged, and their triggers are still on. V4 a supply is saved and
--  refreshed for real, then undone: a function still reaching for the column would refuse
--  every order line, count and receipt.
--  Rehearsed 2026-12-25 on a throwaway local Postgres 17 with prod's exact text of the four
--  functions and stand-in tables. Control, column dropped without the rewrite: adding an
--  order line raised 'column "to_order" of relation "consumable_inventory" does not exist'.
--  The file run whole: exit 0, and order lines (added, edited, deleted), an order canceled
--  and reopened, a count and a receipt left the same figures as before the change. A second
--  run, a view on the column, another function reading it, and a missing function were each
--  refused in P1. NOT rehearsed on staging.
--
-- ROLLBACK (no down file; never edit this once applied):
--  alter table public.consumable_inventory add column to_order numeric default 0;
--  then put the old lines (v_old below) back in place of the cc-253 comments.

do $cc253$
declare
  c_fns constant text[] := array[
    'public.recalculate_consumables_on_order_status()',
    'public.refresh_consumable_stock(text,text)',
    'public.update_consumable_metrics()',
    'public.update_consumable_stock()'];
  c_pins constant text[] := array[
    'c6d20b0b080779c34541b616237656e4',
    '39872c9da781c33f1313610bb1891b79',
    '066d4391904d59f9fb7474898a3bb804',
    '464b1211cc95e6a8d4759adaddf27447'];

  -- One edit per function, in the same order. No replacement holds the column's name.
  v_old constant text[] := array[
    '-- which recalculates in_stock and to_order from scratch',
$o$      to_order      = case
                          when v_current_stock <= v_restock_level
                          then greatest(0, v_par - v_current_stock)
                          else 0
                      end,$o$,
    'NEW.to_order := CASE WHEN v_in_stock <= v_restock THEN GREATEST(0, v_par - v_in_stock) ELSE 0 END;',
$o$            to_order      = CASE
                                WHEN v_current_stock <= v_restock_level
                                THEN GREATEST(0, v_par - v_current_stock)
                                ELSE 0
                            END,$o$];
  v_new constant text[] := array[
    '-- which recalculates in_stock, par and restock_level from scratch',
    '      -- cc-253: the stored figure to buy is gone. The app works it out, counting what is on its way.',
    '-- cc-253: the stored figure to buy is gone. The app works it out, counting what is on its way.',
    '            -- cc-253: the stored figure to buy is gone. The app works it out, counting what is on its way.'];

  c_strip constant text := '--[^\n]*';
  c_name  constant text := '\mto_order\M';
  v_oids   oid[]  := '{}';
  v_attrs  text[] := '{}';
  v_trgs   text;
  v_trgs2  text;
  v_fn     regprocedure;
  v_def    text;
  v_src    text;
  v_md5    text;
  v_attr   text;
  v_hits   int;
  v_n      int;
  v_names  text;
  v_rows   int;
  v_pos    int;
  v_probe_id       text;
  v_probe_facility text;
begin
  perform set_config('lock_timeout', '5s', true);
  lock table public.consumable_inventory in access exclusive mode;

  -- P1a. The column is there.
  if not exists (select 1 from pg_attribute a
                  where a.attrelid = 'public.consumable_inventory'::regclass
                    and a.attname = 'to_order' and not a.attisdropped) then
    raise exception 'P1: consumable_inventory has no to_order column to drop';
  end if;

  -- P1b. Each function is the text this was written from, and holds the edit once.
  for i in 1 .. array_length(c_fns, 1) loop
    v_fn := to_regprocedure(c_fns[i]);
    if v_fn is null then
      raise exception 'P1: % is missing', c_fns[i];
    end if;
    select p.prosrc, md5(p.prosrc),
           concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'),
                     p.proowner::regrole, p.provolatile, coalesce(p.proacl::text, 'default'))
      into v_src, v_md5, v_attr
      from pg_proc p where p.oid = v_fn;
    if v_md5 is distinct from c_pins[i] then
      raise exception 'P1: % is not the text this was written from (md5 %); read it again first', c_fns[i], v_md5;
    end if;
    v_hits := (length(v_src) - length(replace(v_src, v_old[i], ''))) / length(v_old[i]);
    if v_hits <> 1 then
      raise exception 'P1: the text to remove was found % times in %, expected 1', v_hits, c_fns[i];
    end if;
    v_oids  := v_oids || v_fn::oid;
    v_attrs := v_attrs || v_attr;
  end loop;

  -- P1c. No other function's code names it (comments stripped).
  select string_agg(p.oid::regprocedure::text, ', ') into v_names
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
   where n.nspname not in ('pg_catalog', 'information_schema')
     and p.oid <> all (v_oids)
     and regexp_replace(p.prosrc, c_strip, '', 'g') ~* c_name;
  if v_names is not null then
    raise exception 'P1: these functions still name the figure: %', v_names;
  end if;

  -- P1d. Nothing hangs off the column but its default: no view, trigger, index or policy.
  select string_agg(pg_describe_object(d.classid, d.objid, d.objsubid), ', ') into v_names
    from pg_depend d
    join pg_attribute a on a.attrelid = d.refobjid and a.attnum = d.refobjsubid
   where d.refclassid = 'pg_class'::regclass
     and d.refobjid = 'public.consumable_inventory'::regclass
     and a.attname = 'to_order'
     and d.classid <> 'pg_attrdef'::regclass;
  if v_names is not null then
    raise exception 'P1: these depend on the column: %', v_names;
  end if;

  -- P1e. No scheduled job names it. Not every database has pg_cron.
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    execute 'select count(*) from cron.job where command ~* $1' into v_n using c_name;
    if v_n > 0 then
      raise exception 'P1: % scheduled job(s) still name the figure', v_n;
    end if;
  end if;

  select string_agg(concat_ws('/', t.tgrelid::regclass, t.tgname, t.tgenabled), ', ' order by t.oid)
    into v_trgs from pg_trigger t where t.tgfoid = any (v_oids);
  select count(*), count(*) filter (where ci.to_order > 0)
    into v_rows, v_pos from public.consumable_inventory ci;

  -- 1. The functions stop writing it.
  for i in 1 .. array_length(c_fns, 1) loop
    execute replace(pg_get_functiondef(v_oids[i]::regprocedure), v_old[i], v_new[i]);
  end loop;

  -- 2. The drop. No CASCADE: anything P1 missed stops it.
  alter table public.consumable_inventory drop column to_order;

  -- V1. The column is gone.
  if exists (select 1 from pg_attribute a
              where a.attrelid = 'public.consumable_inventory'::regclass
                and a.attname = 'to_order' and not a.attisdropped) then
    raise exception 'V1: the column is still there';
  end if;

  for i in 1 .. array_length(c_fns, 1) loop
    select p.prosrc,
           concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'),
                     p.proowner::regrole, p.provolatile, coalesce(p.proacl::text, 'default'))
      into v_src, v_attr
      from pg_proc p where p.oid = v_oids[i];

    -- V2. No name left, and nothing else moved.
    if v_src ~* c_name then
      raise exception 'V2: % still names the dropped column', c_fns[i];
    end if;
    if md5(replace(v_src, v_new[i], v_old[i])) is distinct from c_pins[i] then
      raise exception 'V2: more than the one line changed in %', c_fns[i];
    end if;

    -- V3. Attributes and grants unchanged.
    if v_attr is distinct from v_attrs[i] then
      raise exception 'V3: the attributes or grants of % changed (was %, now %)', c_fns[i], v_attrs[i], v_attr;
    end if;
  end loop;

  select string_agg(concat_ws('/', t.tgrelid::regclass, t.tgname, t.tgenabled), ', ' order by t.oid)
    into v_trgs2 from pg_trigger t where t.tgfoid = any (v_oids);
  if v_trgs2 is distinct from v_trgs then
    raise exception 'V3: the triggers changed (was %, now %)', v_trgs, v_trgs2;
  end if;

  -- V4. A supply can still be saved and refreshed. The inner block always ends by raising,
  -- which undoes what it did; any other error in it stops the migration, nothing changed.
  select ci.consumable_inventory_id, ci.facility_id into v_probe_id, v_probe_facility
    from public.consumable_inventory ci
   where ci.facility_id is not null
   order by ci.consumable_inventory_id limit 1;
  if v_probe_id is not null then
    begin
      update public.consumable_inventory
         set updated_at = updated_at
       where consumable_inventory_id = v_probe_id and facility_id = v_probe_facility;
      get diagnostics v_n = row_count;
      perform public.refresh_consumable_stock(v_probe_id, v_probe_facility);
      raise exception 'cc-253 probe finished' using errcode = 'CC253';
    exception when sqlstate 'CC253' then
      null;
    end;
    if v_n < 1 then
      raise exception 'V4: the trial save of a supply touched no row';
    end if;
  end if;

  raise notice 'supplies to order dropped: % supplies, % had a number above zero; four functions no longer name it',
    v_rows, v_pos;
end
$cc253$;

notify pgrst, 'reload schema';
