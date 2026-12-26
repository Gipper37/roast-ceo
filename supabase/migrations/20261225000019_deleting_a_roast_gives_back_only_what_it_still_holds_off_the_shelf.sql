-- deleting a roast gives back only what it still holds off the shelf (o44)
--
-- WHAT WAS WRONG
--  Deleting a roast puts its green coffee back on the shelf. delete_roasts has two ways of
--  doing that. If a later roast of the same coffee is still there it replays the coffee from
--  its last count, and that is right. If there is none it takes a short cut: it adds back
--  every pound recorded against the roast, without asking whether those pounds are missing
--  from today's figure. For a roast from before a count they are not:
--
--   a. The roast came off the shelf, then somebody counted. The count replaced the figure,
--      so there is nothing left to give back. This half is old: prod does it today.
--   b. The roast was entered after the count but happened before it. 20261225000005 records
--      its lots without taking anything off (attribution_only), so there never was anything
--      to give back. The short cut never read that mark. Before 20261225000005 such a roast
--      was wrongly taken off, and deleting it happened to undo that.
--
--  Either way the shelf read higher than the count, until the next replay of that coffee.
--  Seen on staging 2026-12-25: a coffee counted at 264 lb read 304 after two such deletes.
--  Prod, read-only, 2026-12-25: 17 deleted roasts with green recorded are on file (since
--  2026-09-29) and none was from before a person's count, so there is nothing to repair.
--
-- WHAT THIS DOES
--  The short cut skips a record-only row, and skips a roast that _roast_is_before_count says
--  a person has counted that coffee since. It asks about the group the lot lives in, so a
--  blend is judged one coffee at a time and a borrowed lot by its own group's count. It is
--  the same question 20261225000005 asks when a roast is entered.
--  Two pieces go into delete_roasts. Everything else in it is as it was: who may delete, when
--  it replays, and a roast from after the last count, which still gives its weight back.
--
-- WHAT THIS DOES NOT CHANGE
--  The Sunday "system: replay checkpoint" is not a count. It copies the book number, which
--  already had the roast taken off, so deleting a roast from before one still gives the
--  weight back, as today. The next replay starts from that checkpoint and drops it again.
--  That is older than this and is not touched here.
--  No existing row is rewritten, and no stock figure moves when this is applied.
--
-- ORDER. Database only; no app change. Must run after 20261225000005, whose
--  _roast_is_before_count it calls, and should reach prod in the same release.
--
-- HOW IT IS PROVED
--  P1 pins the live text by md5. Prod and staging, read-only, 2026-12-25: md5(pg_get_functiondef)
--  8ec6d1c01b69c07fbdb148e41adcb58d on both. It also refuses if _roast_is_before_count is missing.
--  V1 raises unless each piece is in delete_roasts exactly once.
--  V2 raises unless taking the pieces out gives the pinned text byte for byte.
--  V3 raises unless its security, search_path, owner, volatility and grants are unchanged.
--  V4 raises if a signed-in roaster cannot run _roast_is_before_count (delete_roasts runs with
--  the roaster's own rights).
--  Rehearsed 2026-12-25 on a throwaway local Postgres 17 holding prod's exact text of
--  delete_roasts, deduct_one_roast, _deduct_origin_fifo, the replay and the triggers between
--  them, over stub tables. Counted lots stood at 264 lb; each roast used 20. The shelf after:
--                                                  with 20261225000005 only    after this
--   delete a roast from after the count                       264                 264
--   then one from before it, entered after it                 284                 264
--   then one from before it, entered before it                304                 264
--   all three deleted at once                                 304                 264
--   from before the count, a later roast still there          244                 244
--   a blend: its counted coffee / its uncounted one        284 / 660           264 / 660
--   borrowed lot, its own group counted                       284                 264
--   borrowed lot, only the borrowing group counted            660                 660
--   imported, from before the count                           284                 264
--   never counted, or only a system checkpoint since          660                 660
--   signed-in roaster under row security, before the count    284                 264
--  A replay of every coffee afterwards moved none of the new figures but the checkpoint one
--  described above. A second run refuses at P1.
--  Not run on staging: that is for the rehearsal there.
--
-- ROLLBACK (no down file; never edit this once applied): re-derive delete_roasts with the two
--  pieces taken out.

begin;
set local lock_timeout = '5s';

-- P1. The function is the text this derives from, and the count test it will ask exists.
do $pre$
declare
  v_fn  regprocedure := to_regprocedure('public.delete_roasts(text[])');
  v_md5 text;
begin
  if v_fn is null then
    raise exception 'P1: public.delete_roasts(text[]) is missing';
  end if;
  if to_regprocedure('public._roast_is_before_count(text,text,timestamptz,timestamp)') is null then
    raise exception 'P1: public._roast_is_before_count is missing; 20261225000005 creates it and must run first';
  end if;
  v_md5 := md5(pg_get_functiondef(v_fn));
  if v_md5 is distinct from '8ec6d1c01b69c07fbdb148e41adcb58d' then
    raise exception 'P1: delete_roasts is not the text this migration derives from (md5 %)', v_md5;
  end if;
  perform set_config('strata.o44d_attrs',
                     (select concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'),
                                       p.proowner::regrole, p.provolatile, coalesce(p.proacl::text, 'default'))
                        from pg_proc p where p.oid = v_fn),
                     true);
end
$pre$;

-- Two pieces go in, each directly BEFORE its marker; nothing is retyped.
do $derive$
declare
  v_fn    regprocedure := to_regprocedure('public.delete_roasts(text[])');
  v_def   text := pg_get_functiondef(v_fn);
  v_marks text[] := array[
    '           rlc.lbs_consumed   AS lbs_consumed,',
    '         GROUP BY c.origin_purchase_id' || chr(10) || '      ) agg'];
  v_adds  text[] := array[
    '           rlc.attribution_only AS attribution_only,' || chr(10),
    $piece$           -- o44: hand back only what is still off the shelf because of this roast.
           -- A record-only row never took anything off, and a count made since the
           -- roast already replaced the figure it was taken from.
           AND NOT c.attribution_only
           AND NOT public._roast_is_before_count(c.origin, c.facility_id, c.roast_utc, NULL)
$piece$];
  v_hits  int;
  i       int;
begin
  for i in 1 .. array_length(v_marks, 1) loop
    v_hits := (length(v_def) - length(replace(v_def, v_marks[i], ''))) / length(v_marks[i]);
    if v_hits <> 1 then
      raise exception 'delete_roasts: marker % was found % times, expected exactly 1', i, v_hits;
    end if;
    v_def := replace(v_def, v_marks[i], v_adds[i] || v_marks[i]);
    -- the verify block takes exactly this text back out
    perform set_config('strata.o44d_add' || i, v_adds[i] || v_marks[i], true);
    perform set_config('strata.o44d_mark' || i, v_marks[i], true);
  end loop;
  execute v_def;
end
$derive$;

-- Verify, against the function as it now stands.
do $verify$
declare
  v_fn     regprocedure := to_regprocedure('public.delete_roasts(text[])');
  v_def    text := pg_get_functiondef(v_fn);
  v_before text := current_setting('strata.o44d_attrs', true);
  v_after  text;
  v_add    text;
  v_n      int;
  i        int;
begin
  -- V1. Each piece is there once.
  for i in 1 .. 2 loop
    v_add := current_setting('strata.o44d_add' || i, true);
    if coalesce(v_add, '') = '' then
      raise exception 'V1 control: piece % was never recorded, so V1 and V2 prove nothing', i;
    end if;
    v_n := (length(v_def) - length(replace(v_def, v_add, ''))) / length(v_add);
    if v_n <> 1 then
      raise exception 'V1: piece % is in delete_roasts % times, expected 1', i, v_n;
    end if;
    v_def := replace(v_def, v_add, current_setting('strata.o44d_mark' || i, true));
  end loop;

  -- V2. Nothing else moved.
  if md5(v_def) is distinct from '8ec6d1c01b69c07fbdb148e41adcb58d' then
    raise exception 'V2: more than the two pieces changed in delete_roasts';
  end if;

  -- V3. Attributes and grants unchanged.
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

  -- V4. delete_roasts runs with the roaster's own rights, so they must be able to ask.
  if not has_function_privilege('authenticated', 'public._roast_is_before_count(text,text,timestamptz,timestamp)', 'execute') then
    raise exception 'V4: a signed-in roaster cannot run _roast_is_before_count, so deleting a roast would fail';
  end if;

  raise notice 'delete_roasts: a roast gives back only what it still holds off the shelf';
end
$verify$;

notify pgrst, 'reload schema';

commit;
