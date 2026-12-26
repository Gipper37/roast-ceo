-- a supply no order uses up can tell the bell when it runs low or needs counting
--
-- WHAT WAS WRONG
--  A supply's restock level is worked out from the orders of the last 92 days: what its
--  products used, plus what was sold of it. A supply no order uses (shipping boxes, printer
--  ink, cleaner) gets a restock level of 0, and 0 means "never due". So it never shows
--  Reorder, however little is left, and nothing is sent to anyone.
--  Its stock figure is weaker too. Orders do not move it, so it stands at the last count plus
--  what has been received since, for as long as nobody counts it.
--  Prod, read-only, 2026-12-25: at the largest roastery 52 active supplies are in no product
--  and are not sold, every one has a restock level of 0, and about half were last counted on
--  2026-04-30.
--
-- WHAT COUNTS AS "DOES NOT FOLLOW ORDER DEMAND"
--  consumable_inventory.daily_usage = 0: no order in 92 days used it up or sold it. That is
--  the figure the restock level is built on, so it is the data's own answer. The supply's
--  type is not used: "operational" misses boxes and inks filed as Other, and labels no
--  product carries. Green coffee is left alone: roasting moves it.
--
-- WHAT THIS DOES
--  1. consumable_inventory.notify_at: "tell us when it falls to this many units". Set by hand
--     on the supply's page. Empty, as it is for every supply today, changes nothing.
--  2. trg_zz_restock_level_floor keeps restock_level at or above notify_at, after
--     trg_update_consumable_ordering has worked it out. Every screen that says Reorder reads
--     restock_level, so the badge, the dashboard, the order form and the bell all agree. No
--     existing function is rewritten, so this does not depend on the text 20261225000007
--     leaves behind.
--  3. trg_zz_supply_notices writes to activity_events, which the bell reads:
--      supply_low        on hand plus on the way is at or under the level (the app's own
--                        Reorder rule, lib/inventory/enRoute.ts and stockStatus.ts). Again
--                        about once a week while it stays low.
--      supply_count_due  not low as far as anyone knows, no order uses it, and it was last
--                        counted 30 days ago or more. Again about every 30 days.
--     It runs when the supply is counted, received or edited, so the notice is there at once,
--     and at the roastery's midnight, when nudge_all_inventory touches every supply. That is
--     the job that already runs, so there is no new one.
--     A notice that cannot be written never stops the count, the receipt or the nudge.
--  4. activity_events.facility_id and subject_id: which location a notice belongs to, and
--     which supply it is about. Empty on the failed-action rows already there.
--  No email is sent.
--
-- RELEASE ORDER
--  Before the app. The app on prod names none of the new columns. The new app reads
--  activity_events.kind, facility_id and consumable_inventory.notify_at, so its bell would say
--  "Could not load recent activity" on a database without this. Until the new app is live
--  nobody can set notify_at, so no notice can be written.
--
-- HOW IT IS PROVED
--  V1 the columns, the check and both triggers are there, the floor runs after the restock
--  level is worked out, and no signed-in user can call the notice function. V2 on one real
--  supply, undone again: a level above its stock makes it due and writes one supply_low
--  notice for its own company and location, a second save writes no second one, and clearing
--  the level puts the restock level back as it was.
--  Rehearsed 2026-12-25 on a throwaway local Postgres 17 with prod's text of the functions
--  involved and stand-in tables. NOT rehearsed on staging.
--
-- ROLLBACK (no down file; never edit this once applied):
--  drop trigger trg_zz_supply_notices on public.consumable_inventory;
--  drop trigger trg_zz_restock_level_floor on public.consumable_inventory;
--  drop function public.write_supply_notice(); drop function public.keep_restock_level_at_notify_at();
--  update public.consumable_inventory set updated_at = now() where notify_at is not null;
--  The columns can stay: the app reads them.

begin;

set local lock_timeout = '5s';

alter table public.consumable_inventory
  add column notify_at numeric,
  add constraint consumable_inventory_notify_at_above_zero check (notify_at > 0);

comment on column public.consumable_inventory.notify_at is
  'Units, set by hand: put a notice in the bell when on hand plus on the way falls to this. For supplies no order uses up. restock_level is never below it.';

alter table public.activity_events
  add column facility_id text,
  add column subject_id text;

comment on column public.activity_events.facility_id is
  'The location a notice belongs to. Null: the whole company sees it.';
comment on column public.activity_events.subject_id is
  'What a notice is about: consumable_inventory_id for supply_low and supply_count_due.';

-- 2. The restock level is never below the level set by hand.
create function public.keep_restock_level_at_notify_at()
returns trigger
language plpgsql
set search_path to 'public', 'pg_temp'
as $function$
begin
  -- A changed or cleared level starts again from what orders say. Otherwise a level lowered
  -- from 100 to 5 would leave the restock level at 100.
  if tg_op = 'UPDATE' and new.notify_at is distinct from old.notify_at then
    new.restock_level := coalesce(
      public.calculate_consumable_restock_level(new.consumable_inventory_id, new.facility_id), 0);
  end if;
  if new.notify_at is not null then
    new.restock_level := greatest(coalesce(new.restock_level, 0), new.notify_at);
  end if;
  return new;
end;
$function$;

-- Named to run after trg_update_consumable_ordering: triggers fire in name order.
create trigger trg_zz_restock_level_floor
  before insert or update on public.consumable_inventory
  for each row execute function public.keep_restock_level_at_notify_at();

-- 3. The notices. Security definer: a count can come from anyone allowed to count, and the
-- midnight nudge has no signed-in user at all.
create function public.write_supply_notice()
returns trigger
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $function$
declare
  v_on_hand numeric := coalesce(new.in_stock, 0);
  v_coming  numeric;
  v_days    int;
  v_name    text := left(coalesce(nullif(btrim(new.consumable_inventory_item), ''), 'a supply'), 200);
  v_kind    text;
  v_title   text;
  v_detail  text;
  v_again   interval;
begin
  -- On the way: ordered, not a draft, not voided, not received. The rule in enRoute.ts.
  select coalesce(sum(p.amount * case when p.units_per_case > 0 then p.units_per_case else 1 end), 0)
    into v_coming
    from public.consumable_inventory_purchased p
    join public.shipment_received s on s.shipment_id = p.shipment_id
   where p.consumable_inventory_item = new.consumable_inventory_id
     and p.facility_id = new.facility_id
     and p.amount > 0
     and s.date_received is null
     and coalesce(s.voided, false) = false
     and s.status is distinct from 'po_draft';

  if v_on_hand + v_coming <= new.restock_level then
    v_kind   := 'supply_low';
    v_title  := format('Reorder %s: %s left', v_name,
                  rtrim(to_char(v_on_hand, 'FM999,999,999,990.99'), '.'));
    v_detail := case when v_coming > 0
                  then format('%s more on the way. ', rtrim(to_char(v_coming, 'FM999,999,999,990.99'), '.'))
                  else '' end
             || format('Reorder at %s.', rtrim(to_char(new.restock_level, 'FM999,999,999,990.99'), '.'));
    -- Half a day short of a week, so a midnight never just misses it.
    v_again  := interval '6 days 12 hours';
  elsif coalesce(new.daily_usage, 0) = 0 then
    v_days := current_date - coalesce(new.last_inventory_date, new.created_at::date);
    if v_days is null or v_days < 30 then
      return null;
    end if;
    v_kind   := 'supply_count_due';
    v_title  := format('Time to count %s', v_name);
    v_detail := case when new.last_inventory_date is null
                  then 'Never counted. No order uses it up.'
                  else format('Last counted %s days ago. No order uses it up.', v_days) end;
    v_again  := interval '29 days 12 hours';
  else
    return null;
  end if;

  insert into public.activity_events (company_id, facility_id, subject_id, kind, title, detail, route)
  select new.company_id, new.facility_id, new.consumable_inventory_id, v_kind, v_title, v_detail,
         '/app/inventory/consumables/' || new.consumable_inventory_id
   where not exists (
     select 1 from public.activity_events e
      where e.company_id = new.company_id
        and e.kind = v_kind
        and e.subject_id = new.consumable_inventory_id
        and e.created_at > now() - v_again);
  return null;
exception when others then
  -- The count or the receipt matters more than the notice about it.
  raise warning 'supply notice for % not written: % (%)', new.consumable_inventory_id, sqlerrm, sqlstate;
  return null;
end;
$function$;

revoke all on function public.write_supply_notice() from public, anon, authenticated;

create trigger trg_zz_supply_notices
  after insert or update on public.consumable_inventory
  for each row when (new.notify_at is not null and new.is_active)
  execute function public.write_supply_notice();

do $verify$
declare
  v_item    public.consumable_inventory%rowtype;
  v_after   numeric;
  v_n       int;
  v_mine    int;
  v_back    numeric;
begin
  -- V1. In place, in the right order, and not callable by a signed-in user.
  if (select count(*) from pg_trigger t
       where t.tgrelid = 'public.consumable_inventory'::regclass and t.tgenabled = 'O'
         and t.tgname in ('trg_zz_restock_level_floor', 'trg_zz_supply_notices')) <> 2 then
    raise exception 'V1: the two triggers are not both on';
  end if;
  if not exists (select 1 from pg_trigger t
                  where t.tgrelid = 'public.consumable_inventory'::regclass
                    and t.tgfoid = 'public.update_consumable_metrics()'::regprocedure
                    and t.tgname < 'trg_zz_restock_level_floor' collate "C") then
    raise exception 'V1: the restock level is not worked out before the floor is applied';
  end if;
  if has_function_privilege('authenticated', 'public.write_supply_notice()', 'execute') then
    raise exception 'V1: a signed-in user can call the notice function';
  end if;
  if exists (select 1 from public.consumable_inventory where notify_at is not null) then
    raise exception 'V1: a supply already has a level';
  end if;

  -- V2. One real supply no order uses up. The inner block always ends by raising, which
  -- undoes what it did; any other error in it stops the migration.
  select ci.* into v_item from public.consumable_inventory ci
   where ci.is_active and ci.facility_id is not null and ci.company_id is not null
     and coalesce(ci.daily_usage, 0) = 0
   order by ci.consumable_inventory_id limit 1;
  if v_item.consumable_inventory_id is null then
    raise notice 'V2 skipped: no active supply without orders here';
    return;
  end if;
  begin
    -- Far above anything on hand or on the way.
    update public.consumable_inventory set notify_at = 1000000000, updated_at = now()
     where consumable_inventory_id = v_item.consumable_inventory_id
    returning restock_level into v_after;
    if v_after is distinct from 1000000000 then
      raise exception 'V2: the restock level is %, not the level set', v_after;
    end if;
    update public.consumable_inventory set updated_at = now()
     where consumable_inventory_id = v_item.consumable_inventory_id;

    select count(*), count(*) filter (where e.kind = 'supply_low'
                                        and e.company_id = v_item.company_id
                                        and e.facility_id = v_item.facility_id)
      into v_n, v_mine
      from public.activity_events e where e.subject_id = v_item.consumable_inventory_id;
    if v_n <> 1 or v_mine <> 1 then
      raise exception 'V2: expected one low notice, found % (% right)', v_n, v_mine;
    end if;

    update public.consumable_inventory set notify_at = null
     where consumable_inventory_id = v_item.consumable_inventory_id
    returning restock_level into v_back;
    if v_back is distinct from coalesce(public.calculate_consumable_restock_level(
                                 v_item.consumable_inventory_id, v_item.facility_id), 0) then
      raise exception 'V2: clearing the level left the restock level at %', v_back;
    end if;
    raise exception 'n1 probe finished' using errcode = 'N1PRB';
  exception when sqlstate 'N1PRB' then
    null;
  end;

  raise notice 'supplies can now tell the bell; none has a level yet';
end
$verify$;

commit;

notify pgrst, 'reload schema';
