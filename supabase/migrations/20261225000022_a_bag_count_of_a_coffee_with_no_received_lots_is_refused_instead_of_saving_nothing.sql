-- a bag count of a coffee with no received lots is refused instead of saving nothing (cc-43)
--
-- WHAT WAS WRONG
--  A coffee's stock is held by its lots. A coffee with no received lot has nowhere to put
--  a count. record_group_count_lbs (the count by weight) refuses one and says so.
--  record_group_count_bags (the count in bags) never looked: it wrote the count row, said
--  it had saved, and put nothing on any lot. The screen could show the bags for a while;
--  the next time the coffee's stock was worked out from its lots it went back to zero.
--  Prod, read-only, 2026-12-25: 24 of 81 coffees have no received lot, the same 24 the
--  November note counted. 12 of them have a bag size, which is what makes the screen ask
--  for bags. 6 hold a count of up to 43 bags beside a stock of zero.
--
-- WHAT THIS DOES
--  record_group_count_bags refuses such a count, in the sentence record_group_count_lbs
--  already uses. The refusal undoes everything the function wrote, so nothing is left.
--
-- WHAT THIS DOES NOT CHANGE
--  A count of zero bags on such a coffee still saves: there is none, and that is true.
--  A coffee whose lots are used up can still be counted; those lots take the count.
--  No existing row is touched, so the 6 old counts stay as they are.
--
-- ORDER. Database only for this part. The app live today already shows a refusal from this
--  function in its own words, so this can go out before the app that ships with it.
--
-- HOW IT IS PROVED
--  P1 pins the function by md5(pg_get_functiondef). Four texts are accepted: the one prod
--  and staging had on 2026-12-25, and what 20261225000009 (cc-41), 20261225000012 (cc-40)
--  or both leave. Both run before this file. The piece goes in at a line neither changes.
--  V1 raises unless the piece is there exactly once, before the count row is written.
--  V2 raises unless taking it out gives the text P1 found, byte for byte.
--  V3 raises unless security, search_path, owner, volatility and grants are unchanged.
--  Rehearsed 2026-12-25 on a throwaway local Postgres 17 holding prod's exact text of the
--  function (md5 matched), over stub tables and a stand-in for the stock replay, from each
--  of the four texts. Before: 5 bags on a coffee with no lot saved and reported 0 lots.
--  After: refused with nothing written, also for a coffee whose only lot is still on its
--  way; 0 bags saved; a coffee with a lot, and one whose lots are used up, saved as before.
--  A second run refuses at P1. Not run on staging: row security and the real replay are
--  for the rehearsal there.
--
-- ROLLBACK (no down file; never edit this once applied): re-derive the function with the
--  piece taken out.

begin;
set local lock_timeout = '5s';

-- P1. The function is a text this derives from. Records it and its attributes.
do $pre$
declare
  v_fn  regprocedure := to_regprocedure('public.record_group_count_bags(text,text,date,numeric,text,text)');
  v_md5 text;
begin
  if v_fn is null then
    raise exception 'P1: record_group_count_bags is missing';
  end if;
  v_md5 := md5(pg_get_functiondef(v_fn));
  if v_md5 not in ('396ed1ada1801f7295c546e491d2c066',   -- prod and staging, 2026-12-25
                   'c7a1493e9afaf79595e0e2d00c29b33a',   -- after 20261225000009
                   '3d0b6c34a344d227ee38d6bf81a5c795',   -- after 20261225000012
                   '56197fedc09114ca78ab39f71fd4f609') then -- after both
    raise exception 'P1: record_group_count_bags is not a text this migration derives from (md5 %)', v_md5;
  end if;
  perform set_config('strata.cc43_md5', v_md5, true);
  perform set_config('strata.cc43_attrs',
    (select concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'),
                      p.proowner::regrole, p.provolatile, coalesce(p.proacl::text, 'default'))
       from pg_proc p where p.oid = v_fn), true);
end
$pre$;

-- One piece, directly after the line that says how many lots took the count.
do $derive$
declare
  v_fn   regprocedure := 'public.record_group_count_bags(text,text,date,numeric,text,text)'::regprocedure;
  v_mark text := '    GET DIAGNOSTICS v_lots = ROW_COUNT;' || chr(10);
  v_add  text := $piece$
    -- cc-43: no received lot took the count, so it would change nothing while
    -- saying it had saved. The same refusal as record_group_count_lbs. Zero
    -- bags is let through: there is none, and that is true.
    IF v_lots = 0 AND p_bag_count > 0 THEN
        RAISE EXCEPTION 'There are no received lots of "%" to record a count against. Receive a shipment, or add a baseline lot, then count it.',
            COALESCE(NULLIF(v_name, ''), p_origin_id);
    END IF;
$piece$;
  v_def  text := pg_get_functiondef(v_fn);
  v_n    int;
begin
  v_n := (length(v_def) - length(replace(v_def, v_mark, ''))) / length(v_mark);
  if v_n <> 1 then
    raise exception 'the marker was found % times in record_group_count_bags, expected exactly 1', v_n;
  end if;
  execute replace(v_def, v_mark, v_mark || v_add);
  -- the verify block takes exactly this text back out
  perform set_config('strata.cc43_add', v_add, true);
end
$derive$;

-- Verify, against the function as it now stands.
do $verify$
declare
  v_fn     regprocedure := 'public.record_group_count_bags(text,text,date,numeric,text,text)'::regprocedure;
  v_def    text := pg_get_functiondef(v_fn);
  v_add    text := current_setting('strata.cc43_add', true);
  v_was    text := current_setting('strata.cc43_md5', true);
  v_before text := current_setting('strata.cc43_attrs', true);
  v_after  text;
begin
  if coalesce(v_add, '') = '' or coalesce(v_was, '') = '' or coalesce(v_before, '') = '' then
    raise exception 'control: the starting state was never recorded, so this proves nothing';
  end if;

  -- V1. There once, and before the count row is written.
  if (length(v_def) - length(replace(v_def, v_add, ''))) / length(v_add) <> 1 then
    raise exception 'V1: the refusal is not in record_group_count_bags exactly once';
  end if;
  if position(v_add in v_def) > position('INSERT INTO public.coffee_inventory_history' in v_def) then
    raise exception 'V1: the refusal comes after the count row is written';
  end if;

  -- V2. Nothing else moved.
  if md5(replace(v_def, v_add, '')) is distinct from v_was then
    raise exception 'V2: more than the one piece changed in record_group_count_bags';
  end if;

  -- V3. Attributes and grants unchanged.
  select concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'),
                   p.proowner::regrole, p.provolatile, coalesce(p.proacl::text, 'default'))
    into v_after from pg_proc p where p.oid = v_fn;
  if v_after is distinct from v_before then
    raise exception 'V3: security, search_path, owner, volatility or grants changed (was %, now %)', v_before, v_after;
  end if;

  raise notice 'a bag count of a coffee with no received lots is refused';
end
$verify$;

commit;
