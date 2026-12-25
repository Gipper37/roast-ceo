-- a bin card is numbered for the day of its roast (cc-528)
--
-- WHAT WAS WRONG
--  A bin card's number is the day plus a counter: 261216-B01. create_bin_card asked
--  next_bin_card_code for a number with
--
--      current_date
--
--  which is the day on the database session's clock, and that is UTC for every caller.
--  In Honolulu the UTC day turns over at 2 pm, so a roast charged after 2 pm got a card
--  numbered for the next day. Seen on staging: roasted Dec 15 at 11:40 pm, card 261216-B01.
--  Prod, read-only, 2026-12-25: 813 bin cards, all tied to a roast. All 813 carry the UTC
--  day they were made on. 786 of those match the roast's own day; 27 are one day late; none
--  is off by anything else.
--
-- WHAT THIS DOES
--  The number takes the day of the roast itself. roast_log.roast_date already holds the
--  facility's wall clock (trg_stamp_roasted_weight writes it that way; on prod it agrees
--  with roast_date_utc read in the facility's zone on every one of 20,073 roasts), so the
--  day is roast_date::date with no conversion. A batch with no roast date yet (not charged)
--  falls back to today on the facility's clock, with the zone read as
--  trg_stamp_roasted_weight reads it: COALESCE(NULLIF(time_zone, ''), 'UTC').
--  So a card first printed days after the roast is numbered for the roast, not for the day
--  it was printed.
--  One exact-once replacement on the live text, never retyped. SECURITY DEFINER, the
--  search_path, the owner, volatility and grants stay as they are.
--  NEW cards only. No existing card is renumbered: the numbers are on printed cards, and a
--  packer scans them.
--  No clash with cards already out: numbers come from one counter per company and day, and
--  it is not touched. A day whose first numbers went to the evening before carries on from
--  where it stands, and uq_bin_card_code still refuses a repeat.
--  next_bin_card_code is unchanged. create_bin_card is its only caller and always passes a
--  day, so its own current_date default is never used.
--
-- ORDER. Database only; no app change. It can go out in any release.
--
-- HOW IT IS PROVED
--  P1 pins the live text by md5 and records the attributes. Prod and staging, read-only,
--  2026-12-25: md5(prosrc) 3d7cdd3e6f18e7b55405310e4b89e65b, length 2243, the same on both.
--  V1 raises unless current_date is gone from the function and the roast's day is there.
--  V2 raises unless putting the old call back gives the pinned text byte for byte.
--  V3 raises unless security, search_path, owner, volatility and grants are unchanged and
--  there is still one function of this name.
--  Rehearsed 2026-12-25 on a throwaway local Postgres 17 (session clock UTC) holding prod's
--  exact text of this function and next_bin_card_code (md5s matched), over stub tables.
--  Before, every card was numbered 261225, the day of the rehearsal, whatever the roast's
--  day. After:
--   Honolulu, Dec 15 at 8:15 am, 3 pm and 11:40 pm: all 261215.
--   Honolulu, Dec 16 at 8 am, with 261216-B01 already out: 261216-B02, no clash.
--   Chicago, Dec 15 at 7:30 pm: 261215.
--   no roast date, in Honolulu, in a facility with no zone and in one with a blank zone: a
--   card, dated today (UTC and Honolulu were on the same day at the time).
--   asking twice for one batch still returns the first card; cards made before are unchanged.
--  Controls: the verify block raised V1 on the unchanged function, V2 on a second edit in
--  the body and V3 on a revoked grant. A second run refuses at P1. Not run on staging.
--
-- ROLLBACK (no down file; never edit this once applied): re-derive the function with the
--  new day expression replaced by current_date, asserting it is found exactly once.

begin;
set local lock_timeout = '5s';

-- P1. Preconditions: the function is the text this derives from. Records its attributes.
do $pre$
declare
  v_fn  regprocedure := to_regprocedure('public.create_bin_card(text,text)');
  v_md5 text;
begin
  if v_fn is null then
    raise exception 'P1: public.create_bin_card(text,text) is missing';
  end if;
  select md5(p.prosrc) into v_md5 from pg_proc p where p.oid = v_fn;
  if v_md5 is distinct from '3d7cdd3e6f18e7b55405310e4b89e65b' then
    raise exception 'P1: create_bin_card is not the text this migration derives from (md5 %)', v_md5;
  end if;
  perform set_config('strata.cc528_attrs',
                     (select concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'),
                                       p.proowner::regrole, p.provolatile, coalesce(p.proacl::text, 'default'))
                        from pg_proc p where p.oid = v_fn),
                     true);
end
$pre$;

-- 1. The card's number takes the roast's own day.
do $derive$
declare
  v_fn   regprocedure := to_regprocedure('public.create_bin_card(text,text)');
  v_def  text := pg_get_functiondef(v_fn);
  v_old  text := 'v_code := public.next_bin_card_code(v_rl.company_id, current_date);';
  v_new  text :=
       '-- cc-528: the day of the roast. roast_date is already the facility''s wall' || chr(10)
    || '  -- clock; the session''s own date is UTC, which in Honolulu is tomorrow from 2 pm.' || chr(10)
    || '  -- With no roast date yet, today on the facility''s clock.' || chr(10)
    || '  v_code := public.next_bin_card_code(v_rl.company_id, coalesce(' || chr(10)
    || '    v_rl.roast_date,' || chr(10)
    || '    now() at time zone coalesce(' || chr(10)
    || '      (select nullif(f.time_zone, '''') from public.facilities f' || chr(10)
    || '        where f.facility_id = v_rl.facility_id), ''UTC''))::date);';
  v_hits int;
begin
  v_hits := (length(v_def) - length(replace(v_def, v_old, ''))) / length(v_old);
  if v_hits <> 1 then
    raise exception 'create_bin_card: the numbering call was found % times, expected exactly 1', v_hits;
  end if;
  -- V2 puts the old call back in place of exactly this text.
  perform set_config('strata.cc528_new', v_new, true);
  execute replace(v_def, v_old, v_new);
end
$derive$;

-- Verify, against the function as it now stands.
do $verify$
declare
  v_fn     regprocedure := to_regprocedure('public.create_bin_card(text,text)');
  v_src    text;
  v_old    text := 'v_code := public.next_bin_card_code(v_rl.company_id, current_date);';
  v_new    text := current_setting('strata.cc528_new', true);
  v_before text := current_setting('strata.cc528_attrs', true);
  v_after  text;
  v_n      int;
begin
  select p.prosrc into v_src from pg_proc p where p.oid = v_fn;
  if v_src is null then
    raise exception 'V0: create_bin_card is gone after the rewrite';
  end if;

  -- V1. The session's date is gone and the roast's day is there. Raises on the old text.
  if position('current_date' in lower(v_src)) <> 0 then
    raise exception 'V1: create_bin_card still numbers a card by the session''s date';
  end if;
  if coalesce(v_new, '') = '' then
    raise exception 'V1 control: the new text was never recorded, so V1 and V2 prove nothing';
  end if;
  v_n := (length(v_src) - length(replace(v_src, v_new, ''))) / length(v_new);
  if v_n <> 1 then
    raise exception 'V1: the roast-day numbering is in create_bin_card % times, expected 1', v_n;
  end if;

  -- V2. Nothing else moved: with the old call put back, the body is the pinned text again.
  if md5(replace(v_src, v_new, v_old)) is distinct from '3d7cdd3e6f18e7b55405310e4b89e65b' then
    raise exception 'V2: more than the card''s day changed in create_bin_card';
  end if;

  -- V3. Attributes and grants unchanged, one function of this name.
  if coalesce(v_before, '') = '' then
    raise exception 'V3 control: the attributes were never recorded, so V3 proves nothing';
  end if;
  select concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'),
                   p.proowner::regrole, p.provolatile, coalesce(p.proacl::text, 'default'))
    into v_after from pg_proc p where p.oid = v_fn;
  if v_after is distinct from v_before then
    raise exception 'V3: the rewrite changed security, search_path, owner, volatility or grants (was %, now %)',
      v_before, v_after;
  end if;
  select count(*) into v_n from pg_proc p
   where p.pronamespace = 'public'::regnamespace and p.proname = 'create_bin_card';
  if v_n <> 1 then
    raise exception 'V3: there are % functions named create_bin_card; the app could reach the old one', v_n;
  end if;

  raise notice 'create_bin_card: a card is numbered for the day of its roast, on the facility''s clock';
end
$verify$;

notify pgrst, 'reload schema';

commit;
