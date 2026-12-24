-- each hourly job gets its own minute
--
-- WHAT WAS WRONG
--  Prod runs its background jobs on pg_cron's clock (cron.timezone is GMT). Two pairs of
--  hourly jobs start in the same minute, every hour, and compete for the same database while
--  pages are being opened:
--   :10  refresh_monthly_consumable_stock, which rebuilds the monthly consumable stock
--        figures: the longest hourly job, 19.2 s on average and 47.3 s at worst. With it
--        apply_due_price_log, which puts a staged price live once its date has come (0.2 s).
--   :00  hourly-facility-check, the inventory nudge at each roastery's midnight (0.8 s on
--        average, 20.2 s at worst), and signup_rate_limit_prune, which clears sign-up
--        attempts older than a day (under 0.01 s).
--  Once a day the order graph refresh (refresh-order-graphs, 13.3 s), already moved from
--  hourly to once a day at 13:10, starts at :10 too, so the two longest jobs in the
--  database start together.
--  Prod cron.job and cron.job_run_details, read-only, 2026-12-23, last 7 days. Every other
--  hourly job already has a minute of its own: :05 refresh_weekly_coffee_stock (1.4 s),
--  :15 equipment_usage_recompute, :20 expire_terminal_sessions, :30
--  recompute_overdue_invoices (each under 0.1 s), :35 roast_plan_reconcile (2.4 s). Run
--  there as a SELECT, V2's check below names exactly the two shared minutes, :00 and :10.
--
-- WHAT THIS DOES
--  Moves three hourly jobs to minutes no other job uses:
--   apply_due_price_log               :10 -> :02
--   refresh_monthly_consumable_stock  :10 -> :47
--   signup_rate_limit_prune           :00 -> :52
--  The hourly minutes become 0, 2, 5, 15, 20, 30, 35, 47 and 52, one job each.
--  :47 puts the longest job 12 minutes after the last hourly job (:35) and 13 before the
--  next (:00). None of the new minutes is a multiple of five, so the jobs that run every
--  five minutes (drain_inferred_bagging here, and the app's Shopify order import) never
--  start with them either. The three queue drains that run every minute are left as they
--  are: no minute can be free of them.
--  What a person notices: a staged price goes live at :02 past the hour instead of :10, so
--  8 minutes sooner after the roastery's midnight. The job looks back 3 days and putting a
--  price live twice changes nothing, so the move changes nothing else about prices. The
--  monthly consumable figures are still never more than an hour old.
--  Only the schedule changes. cron.alter_job keeps each job's id, command, owner, active
--  flag and run history.
--  refresh-order-graphs is left daily at 13:10: once the two :10 jobs move, no hourly job
--  starts at :10, so it runs alone. Daily jobs that share a minute with an hourly one are
--  left too: each takes under 1.6 s on average.
--  Staging has no pg_cron, so there this does nothing but say so. On a database rebuilt
--  from the migrations, a job that no live migration creates (refresh_monthly_consumable_
--  stock is one) is skipped with a notice. Through EXECUTE, because plpgsql would plan a
--  direct reference to cron.job and fail where it does not exist (20261026000013).
--  No app change.
--
-- HOW IT IS PROVED
--  P1, before each move, raises unless the job (where it exists) is one job, runs the
--  command prod ran on 2026-12-23 (md5 pinned, read from prod's cron.job), and is at its
--  old minute. A job already at its new minute is left alone, so a second run is a no-op.
--  V1 raises unless each of the three (where it exists) is one job at its new schedule,
--  still running that command. V2 raises unless no two active hourly jobs share a minute.
--  Prod, read-only, 2026-12-23: pg_cron 1.6.4; cron.alter_job(job_id, schedule, ...) is
--  there and postgres, who owns all three jobs and applies migrations, may execute it.
--  Run there as SELECTs, 2026-12-23: the three commands' md5s are the pins, and V2's check
--  names :00 (hourly-facility-check and signup_rate_limit_prune) and :10
--  (apply_due_price_log and refresh_monthly_consumable_stock).
--  Run on a scratch Postgres 17.8 with a stand-in cron schema holding prod's 23 jobs (ids
--  and schedules as prod has them) and an alter_job that changes only what it is given,
--  from a copy with its pg_cron test pointed at an extension that exists: the three move,
--  keeping their ids, commands and active flags, the hourly minutes read 0, 2, 5, 15, 20,
--  30, 35, 47, 52, and V1 and V2 pass; a second run leaves all three and passes. The price
--  and prune commands there were copied from 20260828000019 and 20260517000004, which
--  create those jobs, so the pins hold on a rebuild too. Controls: V1 raised on prod's
--  layout before the move, V2 on a second hourly job put at :47; P1 raised on a job at
--  another minute, on a changed command and on two jobs of one name, and the moves the
--  block had already made were undone with it; a missing job was skipped with a notice.
--  The file as written, with no cron schema at all, gives its two notices and passes.
--  Rehearsed on staging 2026-12-23 inside begin ... rollback with ON_ERROR_STOP: no
--  pg_cron there, so the same two notices.
--  After the release: select jobname, schedule from cron.job on prod shows the new minutes.
--
-- ROLLBACK (no down file; never edit this once applied): where pg_cron is installed, put
--  each back with select cron.alter_job(jobid, schedule => '<old>') from cron.job where
--  jobname = '<job>': apply_due_price_log and refresh_monthly_consumable_stock to
--  '10 * * * *', signup_rate_limit_prune to '0 * * * *'.

-- P1, then the moves.
do $move$
declare
  -- job, md5 of the command prod runs, the schedule it had, the schedule it gets
  v_moves constant text[][] := array[
    array['apply_due_price_log',              '73d5e966b23190816622344fb899fb8a', '10 * * * *', '2 * * * *'],
    array['refresh_monthly_consumable_stock', '0850d233125ce10fd2721ddfd04f007f', '10 * * * *', '47 * * * *'],
    array['signup_rate_limit_prune',          '231821d0d5f4c8318841633a35463c5e', '0 * * * *',  '52 * * * *']
  ];
  v_n     int;
  v_jobid bigint;
  v_sched text;
  v_md5   text;
begin
  if not exists (select 1 from pg_extension where extname = 'pg_cron') then
    raise notice 'pg_cron not installed (staging): no job schedules to move here';
    return;
  end if;

  for i in 1 .. array_length(v_moves, 1) loop
    execute $q$ select count(*)::int, min(jobid), min(schedule), min(md5(command))
                  from cron.job
                 where jobname = $1 $q$
       into v_n, v_jobid, v_sched, v_md5
      using v_moves[i][1];

    if v_n = 0 then
      raise notice '% is not scheduled here: nothing to move', v_moves[i][1];
      continue;
    end if;
    if v_n > 1 then
      raise exception 'P1: % jobs are named %, expected one', v_n, v_moves[i][1];
    end if;
    if v_md5 <> v_moves[i][2] then
      raise exception 'P1: % runs a different command from the one this was written against (md5 %, expected %)',
        v_moves[i][1], v_md5, v_moves[i][2];
    end if;
    if v_sched = v_moves[i][4] then
      raise notice '% already runs at %: left as it is', v_moves[i][1], v_sched;
      continue;
    end if;
    if v_sched <> v_moves[i][3] then
      raise exception 'P1: % runs at %, not at % as this was written against',
        v_moves[i][1], v_sched, v_moves[i][3];
    end if;

    execute $q$ select cron.alter_job(job_id => $1, schedule => $2) $q$
      using v_jobid, v_moves[i][4];
    raise notice '% moved from % to %', v_moves[i][1], v_sched, v_moves[i][4];
  end loop;
end
$move$;

-- V1 and V2.
do $verify$
declare
  -- job, md5 of its command, the schedule it should now have
  v_want constant text[][] := array[
    array['apply_due_price_log',              '73d5e966b23190816622344fb899fb8a', '2 * * * *'],
    array['refresh_monthly_consumable_stock', '0850d233125ce10fd2721ddfd04f007f', '47 * * * *'],
    array['signup_rate_limit_prune',          '231821d0d5f4c8318841633a35463c5e', '52 * * * *']
  ];
  v_n     int;
  v_ok    int;
  v_clash text;
begin
  if not exists (select 1 from pg_extension where extname = 'pg_cron') then
    raise notice 'pg_cron not installed (staging): no job schedules to check here';
    return;
  end if;

  -- V1. Each job that exists is one job, at its new minute, running the same command.
  for i in 1 .. array_length(v_want, 1) loop
    execute $q$ select count(*)::int,
                       (count(*) filter (where schedule = $2 and md5(command) = $3))::int
                  from cron.job
                 where jobname = $1 $q$
       into v_n, v_ok
      using v_want[i][1], v_want[i][3], v_want[i][2];
    if v_n > 0 and (v_n <> 1 or v_ok <> 1) then
      raise exception 'V1: expected one % job at % running the same command, found % job(s), % matching',
        v_want[i][1], v_want[i][3], v_n, v_ok;
    end if;
  end loop;

  -- V2. No two active hourly jobs start in the same minute.
  execute $q$
    select string_agg(format(':%s %s', lpad(minute::text, 2, '0'), jobs), '; ' order by minute)
      from (select split_part(schedule, ' ', 1)::int as minute,
                   string_agg(jobname, ' and ' order by jobname) as jobs
              from cron.job
             where active
               and schedule ~ '^[0-9]{1,2} \* \* \* \*$'
             group by 1
            having count(*) > 1) shared
  $q$ into v_clash;
  if v_clash is not null then
    raise exception 'V2: hourly jobs still start in the same minute: %', v_clash;
  end if;

  raise notice 'every hourly job has a minute of its own';
end
$verify$;
