-- a roast says who cleaned the chaff and when
--
-- WHAT WAS WRONG
--  Cleaning the chaff collector is equipment sanitation, and the record of it names nobody.
--  The two places that mark it, the "Chaff cleaned" button on the roast page and the bulk
--  action in the roast table, write roast_log."chaff_cleaned?" = true and nothing else.
--  roast_log has no column for the person or the time: updated_by is never filled
--  (handle_updated_record sets only updated_at), and updated_at moves with any later edit to
--  the roast, so it cannot say when the cleaning happened either.
--  Prod, read-only, 2026-12-23: 1,612 of 20,073 roasts are marked cleaned, none with a name.
--  The 2026-10-27 attribution audit lists marking the chaff cleaned under "no record at all".
--
-- WHAT THIS DOES
--  Adds three nullable columns to public.roast_log, beside "chaff_cleaned?":
--    chaff_cleaned_by_team_member  text, references team(team_member_id) on delete restrict
--    chaff_cleaned_by_name         text, the name as it read at the time
--    chaff_cleaned_at              timestamptz, the moment it was marked
--  The same shape as roasted_by_team_member / roasted_by_name on this table
--  (20260907000013): an id to join on, and a name copied at the time that still reads
--  after a rename or a departure. Restrict, like roast_log_roasted_by_fkey, so nobody can
--  be deleted out from under the work they did; archiving (is_active = false) is
--  unaffected.
--  The app fills them from actor_at(now): the person PIN'd in on a terminal, else the
--  signed-in member, and only on a roast that was not already marked, so a later bulk
--  action does not overwrite the person who really cleaned it.
--  No backfill. Who cleaned the chaff on the 1,612 older roasts was never written down,
--  and a guessed name on a sanitation record is worse than none.
--  No new grant: authenticated already holds table-level SELECT and UPDATE on roast_log,
--  which covers new columns (V3 asserts it). No trigger, policy or view changes: none of
--  roast_log's triggers name these columns, and the views over roast_log list their columns.
--  Locks: ADD COLUMN takes roast_log's AccessExclusiveLock for a moment (nullable, no
--  default, so no rewrite), and the foreign key takes a ShareRowExclusiveLock on team and
--  one scan of roast_log, where every value is null.
--
-- RELEASE ORDER
--  This adds and drops nothing the prod app reads today, so it can reach prod first, as
--  every migration does. The new app reads these columns on the roast detail page, so the
--  app must not reach any database before this does.
--
-- HOW IT IS PROVED
--  P1 checks roast_log and team are as this expects and the columns are new. V1 asserts the
--  three columns' types, nullability and lack of a default; V2 the foreign key, its
--  columns and that it restricts; V3 that authenticated may SELECT and UPDATE each column;
--  V4 that no row carries a stamp (nothing was backfilled).
--  Rehearsed on staging 2026-12-23 inside begin ... rollback with ON_ERROR_STOP.
--
-- ROLLBACK (no down file; never edit this once applied):
--  alter table public.roast_log
--    drop constraint roast_log_chaff_cleaned_by_fkey,
--    drop column chaff_cleaned_at,
--    drop column chaff_cleaned_by_name,
--    drop column chaff_cleaned_by_team_member;
--  only after the app that reads them is gone from prod.

begin;
set local lock_timeout = '3s';

-- P1. Preconditions.
do $pre$
begin
  if not exists (select 1 from pg_attribute
                  where attrelid = 'public.roast_log'::regclass and attname = 'chaff_cleaned?'
                    and atttypid = 'boolean'::regtype and not attisdropped) then
    raise exception 'P1: roast_log."chaff_cleaned?" is missing or is not boolean';
  end if;
  if exists (select 1 from pg_attribute
              where attrelid = 'public.roast_log'::regclass and not attisdropped
                and attname in ('chaff_cleaned_by_team_member', 'chaff_cleaned_by_name', 'chaff_cleaned_at')) then
    raise exception 'P1: roast_log already has a chaff_cleaned_by / chaff_cleaned_at column';
  end if;
  if not exists (select 1 from pg_constraint c
                  where c.conrelid = 'public.team'::regclass and c.contype in ('p', 'u')
                    and c.conkey = array[(select attnum from pg_attribute
                                           where attrelid = 'public.team'::regclass
                                             and attname = 'team_member_id')]) then
    raise exception 'P1: team.team_member_id is not a key, so nothing can reference it';
  end if;
end
$pre$;

-- 1. The columns and the key, in one statement.
alter table public.roast_log
  add column chaff_cleaned_by_team_member text,
  add column chaff_cleaned_by_name        text,
  add column chaff_cleaned_at             timestamptz,
  add constraint roast_log_chaff_cleaned_by_fkey
    foreign key (chaff_cleaned_by_team_member) references public.team(team_member_id) on delete restrict;

comment on column public.roast_log.chaff_cleaned_by_team_member is
  'Who cleaned the chaff after this roast: actor_at(now) when it was marked, the person PIN''d in on a terminal, else the signed-in member. Null on roasts marked before 20261223000008, which named nobody.';
comment on column public.roast_log.chaff_cleaned_by_name is
  'Their name as it read when the chaff was marked cleaned. What an auditor reads years later.';
comment on column public.roast_log.chaff_cleaned_at is
  'When the chaff was marked cleaned. Not updated_at, which any later edit to the roast moves.';

-- V. Verify.
do $verify$
declare
  v_bad text;
  v_n   bigint;
begin
  -- V1. Types, nullable, no default.
  select string_agg(w.col, ', ') into v_bad
    from (values ('chaff_cleaned_by_team_member', 'text'),
                 ('chaff_cleaned_by_name',        'text'),
                 ('chaff_cleaned_at',             'timestamp with time zone')) as w(col, typ)
    left join pg_attribute a
      on a.attrelid = 'public.roast_log'::regclass and a.attname = w.col and not a.attisdropped
   where a.attnum is null
      or format_type(a.atttypid, a.atttypmod) <> w.typ
      or a.attnotnull
      or a.atthasdef;
  if v_bad is not null then
    raise exception 'V1: wrong or missing column(s): %', v_bad;
  end if;

  -- V2. The key: this column, team(team_member_id), on delete restrict.
  if not exists (
    select 1 from pg_constraint c
     where c.conrelid = 'public.roast_log'::regclass
       and c.conname  = 'roast_log_chaff_cleaned_by_fkey'
       and c.contype  = 'f'
       and c.convalidated
       and c.confrelid = 'public.team'::regclass
       and c.confdeltype = 'r'
       and c.conkey  = array[(select attnum from pg_attribute where attrelid = 'public.roast_log'::regclass and attname = 'chaff_cleaned_by_team_member')]
       and c.confkey = array[(select attnum from pg_attribute where attrelid = 'public.team'::regclass and attname = 'team_member_id')]) then
    raise exception 'V2: roast_log_chaff_cleaned_by_fkey is missing or is not team(team_member_id) on delete restrict';
  end if;

  -- V3. The app writes these as the signed-in user.
  select string_agg(c || ' ' || p, ', ') into v_bad
    from unnest(array['chaff_cleaned_by_team_member', 'chaff_cleaned_by_name', 'chaff_cleaned_at']) c
   cross join unnest(array['SELECT', 'UPDATE']) p
   where not has_column_privilege('authenticated', 'public.roast_log', c, p);
  if v_bad is not null then
    raise exception 'V3: authenticated lacks %', v_bad;
  end if;

  -- V4. Nothing was backfilled.
  select count(*) into v_n from public.roast_log
   where chaff_cleaned_by_team_member is not null or chaff_cleaned_by_name is not null or chaff_cleaned_at is not null;
  if v_n <> 0 then
    raise exception 'V4: % roast(s) already carry a chaff stamp', v_n;
  end if;
end
$verify$;

commit;
