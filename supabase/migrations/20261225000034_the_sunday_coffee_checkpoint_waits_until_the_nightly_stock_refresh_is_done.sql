-- the sunday coffee checkpoint waits until the nightly stock refresh is done
--
-- WHAT WAS WRONG
--  On some Sundays the nightly refresh of coffee and supply figures failed for the
--  roasteries in Hawaii. Two background jobs started in the same second and each held a
--  coffee the other needed, so Postgres stopped one of them:
--   hourly-facility-check, 0 * * * *, nudge_all_inventory(): at each roastery's midnight,
--        touches every coffee and supply it has so their figures are worked out again.
--   lot_anchor_snapshots, 0 10 * * 0, snapshot_stale_origin_anchors(): once a week, writes
--        a checkpoint count for up to five coffees nobody has counted lately; each one
--        recomputes that coffee, which updates the same coffee_inventory row.
--  10:00 UTC is midnight in Hawaii, the one hour of the day both have work on the same rows.
--  The job that was stopped was the refresh, both times. It is one transaction, so nothing
--  in it was kept and those figures waited for the next midnight.
--
--  Proved from prod's cron.job_run_details, read-only, 2026-12-25 (30 days kept). The only
--  two failures of any job are hourly-facility-check on Sun Dec 6 and Sun Dec 20, 10:00:00
--  UTC, "deadlock detected ... while locking tuple in relation coffee_inventory". Each
--  message names the process that blocked it (894259 and 2971200), and in both runs that is
--  the job_pid of lot_anchor_snapshots. On the Sundays without a failure (Nov 29, Dec 13)
--  the two still started together.
--
-- WHAT THIS DOES
--  Moves lot_anchor_snapshots from 10:00 to 10:08 UTC on Sundays. The refresh takes 20.2 s
--  at worst, so it is long finished. No other job starts at :08: the hourly ones use :00,
--  :02, :05, :15, :20, :30, :35, :47 and :52, and drain_inferred_bagging every fifth minute.
--  The three queue drains that run every minute cannot be avoided by any choice of minute;
--  neither failure involved them.
--  The checkpoint is the one that moves because the refresh has to run on the hour (it asks
--  which roasteries are in their midnight hour, and it serves every time zone). Later, not
--  earlier: at 10:08 it is still Sunday in Hawaii, so a checkpoint keeps the date it has
--  today, where a time before 10:00 would date it Saturday.
--  Only the schedule changes. cron.alter_job keeps the job's id, command, owner, active flag
--  and run history. Nobody sees a difference on screen, except that the Sunday figures are
--  no longer a day behind after a failure. No app change.
--  Where pg_cron is not installed (a local database) this does nothing but say so. Through
--  EXECUTE, because plpgsql would plan a direct reference to cron.job and fail where it does
--  not exist (20261026000013).
--
-- HOW IT IS PROVED
--  P1 raises unless there is at most one such job, it runs the command prod and staging ran
--  on 2026-12-25 (md5 pinned, the same on both), and it is at 10:00 on Sundays. A job already
--  at 10:08 is left alone, so a second run is a no-op. A missing job is skipped with a notice.
--  V1 raises unless the job is one job at the new schedule running that command. V2 raises
--  if another active job starts at minute 8.
--  Run on a scratch Postgres 17.8 with a stand-in cron schema, 2026-12-25: the job moves and
--  keeps its id, command and active flag; a second run leaves it; no pg_cron and no such job
--  each give their notice. Controls: another job at minute 8, another time and another
--  command each raised, and the move already made was undone with it. Not yet rehearsed on
--  staging, whose pg_cron has this same job.
--  After the release: select schedule from cron.job where jobname = 'lot_anchor_snapshots'
--  on prod reads 8 10 * * 0, and on the next Sunday both jobs succeed, eight minutes apart.
--
-- ROLLBACK (no down file; never edit this once applied): where pg_cron is installed,
--  select cron.alter_job(jobid, schedule => '0 10 * * 0') from cron.job
--   where jobname = 'lot_anchor_snapshots';

do $move$
declare
  c_job constant text := 'lot_anchor_snapshots';
  c_md5 constant text := '4fb45ca0fd08819c0d318c7a0ce512b1';
  c_old constant text := '0 10 * * 0';
  c_new constant text := '8 10 * * 0';
  v_n     int;
  v_ok    int;
  v_jobid bigint;
  v_sched text;
  v_md5   text;
  v_clash text;
begin
  if not exists (select 1 from pg_extension where extname = 'pg_cron') then
    raise notice 'pg_cron not installed: no job schedule to move here';
    return;
  end if;

  -- P1. The job is the one this was written against.
  execute $q$ select count(*)::int, min(jobid), min(schedule), min(md5(command))
                from cron.job where jobname = $1 $q$
     into v_n, v_jobid, v_sched, v_md5
    using c_job;
  if v_n = 0 then
    raise notice '% is not scheduled here: nothing to move', c_job;
    return;
  end if;
  if v_n > 1 then
    raise exception 'P1: % jobs are named %, expected one', v_n, c_job;
  end if;
  if v_md5 is distinct from c_md5 then
    raise exception 'P1: % runs a different command from the one this was written against (md5 %, expected %)',
      c_job, v_md5, c_md5;
  end if;

  if v_sched = c_new then
    raise notice '% already runs at %: left as it is', c_job, v_sched;
  elsif v_sched = c_old then
    execute $q$ select cron.alter_job(job_id => $1, schedule => $2) $q$ using v_jobid, c_new;
    raise notice '% moved from % to %', c_job, v_sched, c_new;
  else
    raise exception 'P1: % runs at %, not at % as this was written against', c_job, v_sched, c_old;
  end if;

  -- V1. One job, at the new time, running the same command.
  execute $q$ select count(*)::int,
                     (count(*) filter (where jobid = $2 and schedule = $3 and md5(command) = $4))::int
                from cron.job where jobname = $1 $q$
     into v_n, v_ok
    using c_job, v_jobid, c_new, c_md5;
  if v_n <> 1 or v_ok <> 1 then
    raise exception 'V1: expected one % job at % running the same command, found % job(s), % matching',
      c_job, c_new, v_n, v_ok;
  end if;

  -- V2. No other active job starts at that minute.
  execute $q$ select string_agg(jobname, ' and ' order by jobname)
                from cron.job
               where active and jobname is distinct from $1
                 and '8' = any (string_to_array(split_part(schedule, ' ', 1), ',')) $q$
     into v_clash
    using c_job;
  if v_clash is not null then
    raise exception 'V2: % also starts at minute 8, so % would not have it to itself', v_clash, c_job;
  end if;
end
$move$;
