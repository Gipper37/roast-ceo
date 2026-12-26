-- a green coffee count by group stays out of closed books and says who counted (cc-40)
--
-- WHAT WAS WRONG
--  1. A company can close its books through a date. record_per_lot_count (count lot by
--     lot) refuses a count dated on or before that date. The two functions behind the
--     count box on the coffee table, record_group_count_lbs and record_group_count_bags,
--     never looked. So a count of a whole coffee, dated inside a closed month, was saved:
--     it replaced that day's lot counts and replayed the stock from there.
--  2. No coffee count says who took it. coffee_lot_count has no column for it, and
--     coffee_inventory_history.created_by is left empty by everything that writes it:
--     the two functions here, and the app after a count by lot. Prod, read-only,
--     2026-12-25: 148 of 164 history rows name nobody, including all 17 from December,
--     every one of which has a weight.
--
-- WHAT THIS DOES
--  1. Both group count functions ask for books_closed_through, in the company that owns
--     the facility, before they write anything, and refuse a count dated on or before it.
--     The rule is record_per_lot_count's own. The two pieces go in; nothing is retyped.
--  2. coffee_lot_count gets counted_by (the team member, or the sign-in when there is no
--     team row) and counted_by_name (the name as it read at the time). A trigger on
--     coffee_lot_count fills both, and the same trigger on coffee_inventory_history fills
--     created_by. It asks order_activity_actor(), so at a shared terminal it is the
--     person who is PIN'd in, not the machine. A trigger, and not one more line in each
--     function, because the app writes one of these tables directly too.
--     Whoever is signed in is who is recorded: a value sent by the caller is replaced.
--     Left empty: anything with nobody signed in (the weekly timer, the demo refresh),
--     and the "system: ..." checkpoint rows, which nobody counted.
--
-- WHAT THIS DOES NOT CHANGE
--  No existing row is touched, so counts from before this name nobody. No stock figure
--  moves when it is applied. A company with no closing date counts as before.
--  A count by lot also writes a row for each other lot of that coffee, at its book
--  figure. Those rows carry the name too: it is who saved the count.
--
-- ORDER. This goes first. The app that ships with it reads counted_by_name; the app live
--  today reads neither column and works with this applied.
--
-- HOW IT IS PROVED
--  P1 pins both functions by md5(pg_get_functiondef), read from prod and from staging
--  2026-12-25, the same on both, and raises if either new column is already there.
--  record_group_count_bags has two pinned texts. 20261225000009 (cc-41) runs before this
--  and adds one piece to it, after the count is shared out; the two pieces here go in
--  above that, at lines cc-41 does not touch. So P1 takes either the text prod has today
--  or the text cc-41 leaves, and V2 puts back whichever one P1 found. Pinned to prod's
--  text alone, this file stopped at P1 whenever the two shipped together.
--  V1 raises unless each piece is in each function exactly once.
--  V2 raises unless taking the pieces out gives the text P1 found, byte for byte.
--  V3 raises unless security, search_path, owner, volatility and grants are unchanged.
--  V4 raises unless both columns and both triggers are there.
--  Rehearsed 2026-12-25 on a throwaway local Postgres 17 holding prod's exact text of the
--  two functions (md5s matched) and of record_per_lot_count, over stub tables, as the
--  authenticated role, books closed through April 30: a weight dated April 12 or April 30
--  and a bag count dated April 30 were refused with nothing written; counts dated May 1,
--  2 and 3 (weight, bags, by lot) saved with the counter's name on every row; a checkpoint
--  row and a count with nobody signed in named nobody; a made-up created_by was replaced.
--  A second run refuses at P1. Not run on staging: row security, the stock replay and the
--  real order_activity_actor() are for the rehearsal there.
--  Review, 2026-12-25, same kind of throwaway database: run after 20261225000009 and run
--  without it, the file exits 0 both ways and the same counts are refused and saved.
--
-- ROLLBACK (no down file; never edit this once applied): re-derive the two functions with
--  the two pieces taken out, drop the two trg_stamp_who_counted triggers and
--  stamp_who_counted(), then, once no live app reads them, the two columns.

begin;
set local lock_timeout = '5s';

-- P1. The functions are the text this derives from. Records their attributes.
do $pre$
declare
  v_fns  text[] := array[
    'public.record_group_count_lbs(text,text,date,numeric,text,text)',
    'public.record_group_count_bags(text,text,date,numeric,text,text)'];
  v_md5s text[] := array['d7c68345d789dbc800e03ff8376057fd', '396ed1ada1801f7295c546e491d2c066'];
  -- record_group_count_bags as 20261225000009 (cc-41) leaves it. See HOW IT IS PROVED.
  v_alts text[] := array[null, 'c7a1493e9afaf79595e0e2d00c29b33a'];
  v_md5  text;
  i      int;
begin
  for i in 1 .. 2 loop
    if to_regprocedure(v_fns[i]) is null then
      raise exception 'P1: % is missing', v_fns[i];
    end if;
    v_md5 := md5(pg_get_functiondef(to_regprocedure(v_fns[i])));
    if v_md5 is distinct from v_md5s[i] and v_md5 is distinct from v_alts[i] then
      raise exception 'P1: % is not the text this migration derives from (md5 %)', v_fns[i], v_md5;
    end if;
    -- V2 puts this text back, whichever of the pinned ones it is.
    perform set_config('strata.cc40_md5' || i, v_md5, true);
    perform set_config('strata.cc40_attrs' || i,
                       (select concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'),
                                         p.proowner::regrole, p.provolatile, coalesce(p.proacl::text, 'default'))
                          from pg_proc p where p.oid = to_regprocedure(v_fns[i])),
                       true);
  end loop;
  if exists (select 1 from pg_attribute
              where attrelid = 'public.coffee_lot_count'::regclass
                and attname in ('counted_by', 'counted_by_name') and not attisdropped) then
    raise exception 'P1: coffee_lot_count already has a counted_by column';
  end if;
  if to_regprocedure('public.order_activity_actor()') is null then
    raise exception 'P1: order_activity_actor() is missing, so nothing can say who is counting';
  end if;
end
$pre$;

-- 1. The two group counts ask whether the books are closed.
do $derive$
declare
  v_fns   text[] := array[
    'public.record_group_count_lbs(text,text,date,numeric,text,text)',
    'public.record_group_count_bags(text,text,date,numeric,text,text)'];
  -- each piece goes in directly BEFORE its marker; both markers are in both functions
  v_marks text[] := array[
    '    v_lots          integer;' || chr(10) || 'BEGIN',
    '    v_company := COALESCE(p_company_id, v_company);'];
  v_adds  text[] := array[
    '    v_closed        date;' || chr(10),
    $piece$    -- cc-40: a count cannot be dated inside closed books, the same rule as
    -- record_per_lot_count. Asked of the company that owns the facility, before
    -- anything is written.
    SELECT c.books_closed_through INTO v_closed
      FROM public.facilities f
      JOIN public.companies c ON c.company_id = f.company_id
     WHERE f.facility_id = p_facility_id;
    IF v_closed IS NOT NULL AND p_count_date <= v_closed THEN
        RAISE EXCEPTION 'The books are closed through %, so a count dated % cannot be saved. Pick a later date.',
            to_char(v_closed, 'FMMonth FMDD, YYYY'), to_char(p_count_date, 'FMMonth FMDD, YYYY');
    END IF;

$piece$];
  v_def   text;
  v_hits  int;
  i       int;
  j       int;
begin
  for i in 1 .. 2 loop
    v_def := pg_get_functiondef(to_regprocedure(v_fns[i]));
    for j in 1 .. 2 loop
      v_hits := (length(v_def) - length(replace(v_def, v_marks[j], ''))) / length(v_marks[j]);
      if v_hits <> 1 then
        raise exception '%: marker % was found % times, expected exactly 1', v_fns[i], j, v_hits;
      end if;
      v_def := replace(v_def, v_marks[j], v_adds[j] || v_marks[j]);
    end loop;
    execute v_def;
  end loop;
  -- the verify block takes exactly this text back out
  for j in 1 .. 2 loop
    perform set_config('strata.cc40_add' || j, v_adds[j] || v_marks[j], true);
    perform set_config('strata.cc40_mark' || j, v_marks[j], true);
  end loop;
end
$derive$;

-- 2. A count says who took it.
alter table public.coffee_lot_count
  add column counted_by      text,
  add column counted_by_name text;

comment on column public.coffee_lot_count.counted_by is
  'Who saved the count: a team_member_id, or the sign-in when there is no team row. Filled by stamp_who_counted. Empty on system checkpoints and on counts from before 2026-12-25.';
comment on column public.coffee_lot_count.counted_by_name is
  'The name of counted_by as it read when the count was saved.';

create function public.stamp_who_counted()
returns trigger
language plpgsql
set search_path to 'public', 'pg_temp'
as $function$
declare
  v_who record;
begin
  -- Nobody is signed in: the weekly timer, the demo refresh, a migration.
  if auth.uid() is null then
    return new;
  end if;

  if tg_table_name = 'coffee_lot_count' then
    -- A checkpoint copies the book figure. Nobody counted it.
    if new.reason like 'system:%' then
      return new;
    end if;
    select a.team_member_id, a.label into v_who from public.order_activity_actor() a limit 1;
    new.counted_by      := coalesce(v_who.team_member_id, v_who.label);
    new.counted_by_name := v_who.label;
  else
    select a.team_member_id, a.label into v_who from public.order_activity_actor() a limit 1;
    new.created_by := coalesce(v_who.team_member_id, v_who.label);
  end if;
  return new;
end;
$function$;

comment on function public.stamp_who_counted() is
  'Records who saved a green coffee count: counted_by and counted_by_name on coffee_lot_count, created_by on coffee_inventory_history.';

revoke all on function public.stamp_who_counted() from public, anon;

create trigger trg_stamp_who_counted
  before insert on public.coffee_lot_count
  for each row execute function public.stamp_who_counted();

create trigger trg_stamp_who_counted
  before insert on public.coffee_inventory_history
  for each row execute function public.stamp_who_counted();

-- Verify, against the functions and tables as they now stand.
do $verify$
declare
  v_fns    text[] := array[
    'public.record_group_count_lbs(text,text,date,numeric,text,text)',
    'public.record_group_count_bags(text,text,date,numeric,text,text)'];
  v_def    text;
  v_add    text;
  v_was    text;
  v_before text;
  v_after  text;
  v_n      int;
  i        int;
  j        int;
begin
  for i in 1 .. 2 loop
    -- V1. Each piece is there once.
    v_def := pg_get_functiondef(to_regprocedure(v_fns[i]));
    for j in 1 .. 2 loop
      v_add := current_setting('strata.cc40_add' || j, true);
      if coalesce(v_add, '') = '' then
        raise exception 'V1 control: piece % was never recorded, so V1 and V2 prove nothing', j;
      end if;
      v_n := (length(v_def) - length(replace(v_def, v_add, ''))) / length(v_add);
      if v_n <> 1 then
        raise exception 'V1: piece % is in % % times, expected 1', j, v_fns[i], v_n;
      end if;
      v_def := replace(v_def, v_add, current_setting('strata.cc40_mark' || j, true));
    end loop;

    -- V2. Nothing else moved: taking the pieces out gives the text P1 found.
    v_was := current_setting('strata.cc40_md5' || i, true);
    if coalesce(v_was, '') = '' then
      raise exception 'V2 control: the starting text of % was never recorded, so V2 proves nothing', v_fns[i];
    end if;
    if md5(v_def) is distinct from v_was then
      raise exception 'V2: more than the two pieces changed in %', v_fns[i];
    end if;

    -- V3. Attributes and grants unchanged.
    v_before := current_setting('strata.cc40_attrs' || i, true);
    if coalesce(v_before, '') = '' then
      raise exception 'V3 control: the attributes of % were never recorded, so V3 proves nothing', v_fns[i];
    end if;
    select concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'),
                     p.proowner::regrole, p.provolatile, coalesce(p.proacl::text, 'default'))
      into v_after from pg_proc p where p.oid = to_regprocedure(v_fns[i]);
    if v_after is distinct from v_before then
      raise exception 'V3: the rewrite changed security, search_path, owner, volatility or grants of % (was %, now %)',
        v_fns[i], v_before, v_after;
    end if;
  end loop;

  -- V4. The columns, and the trigger on both tables.
  select count(*) into v_n from pg_attribute
   where attrelid = 'public.coffee_lot_count'::regclass
     and attname in ('counted_by', 'counted_by_name')
     and atttypid = 'text'::regtype and not attnotnull and not attisdropped;
  if v_n <> 2 then
    raise exception 'V4: coffee_lot_count has % of the two counted_by columns', v_n;
  end if;
  select count(*) into v_n from pg_trigger
   where tgrelid in ('public.coffee_lot_count'::regclass, 'public.coffee_inventory_history'::regclass)
     and tgname = 'trg_stamp_who_counted' and tgenabled = 'O'
     and tgfoid = 'public.stamp_who_counted()'::regprocedure;
  if v_n <> 2 then
    raise exception 'V4: trg_stamp_who_counted is on % of the two count tables', v_n;
  end if;

  raise notice 'group counts stay out of closed books, and every coffee count says who saved it';
end
$verify$;

notify pgrst, 'reload schema';

commit;
