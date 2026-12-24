-- the bag count is read only in the demo
--
-- WHAT WAS WRONG
--  The live demo is read-only at the database: zzz_guard_demo_readonly runs
--  public.guard_demo_readonly() before every insert, update and delete on 184
--  relations, among them stock_count, roast_stock_log, coffee_inventory,
--  consumable_inventory and pack_run. It refuses any signed-in write by a person
--  who belongs only to demo companies, and any signed-in write to a demo
--  company's row, with 42501 "The demo is read-only. Start a free trial to make
--  it yours."
--  public.pack_stock_count, the bag count (Roast > Plan Inputs, the bags on the
--  shelf per product), was left out. Prod, read-only, 2026-12-23: its triggers
--  are trg_pack_stock_count_attach_count, trg_pack_stock_count_grind_guard and
--  trg_pack_stock_count_roast_plan_dirty, and none is the guard. authenticated
--  holds INSERT, UPDATE and DELETE on it, and its write policy
--  (pack_stock_count_write) admits anyone in the company holding pack.count.
--  So a demo visitor can save, change or delete bag counts with one direct call
--  to /rest/v1/pack_stock_count.
--  The app refuses first (logBaggedStockCount and finishStockCount return
--  "Demo mode"), but isDemoMode() answers false on any read error, and then the
--  save goes on: openStockCount is refused by stock_count's guard, that refusal
--  is only reported, and the bag rows are inserted unattached. Prod has 0
--  pack_stock_count rows for the demo company (demo-aloha-coffee-roasters), so
--  nothing has been written there yet.
--
-- WHAT THIS DOES
--  Puts the same trigger on pack_stock_count, in the same shape as stock_count
--  (20261206000012): BEFORE INSERT OR UPDATE OR DELETE, FOR EACH ROW, named
--  zzz_ so it runs after the two BEFORE triggers already there and judges the
--  row as it will be written. guard_demo_readonly() itself is not changed.
--  Who loses something: nobody outside the demo. A signed-in person in an
--  ordinary company writing their own company's rows passes the guard, as on
--  the other 184 relations. No JWT (service role, cron, migrations, the demo
--  reseed) passes, the guard's first test. stock_count_finish, the only
--  database function that writes bag counts (prod, 2026-12-23), also writes
--  stock_count, which is already guarded, so it was already refused in the
--  demo.
--  No app change.
--
-- HOW IT IS PROVED
--  P1 raises unless the table, its company_id column and the guard function are
--  what this relies on (a SECURITY DEFINER trigger function carrying the demo
--  refusal), and records the table's other triggers.
--  V1 raises unless exactly one zzz_guard_demo_readonly is on pack_stock_count,
--  enabled, with the same function, timing, events and level as stock_count's,
--  and no column list or WHEN. V2 raises unless it is the last BEFORE trigger on
--  the table. V3 raises unless every other trigger on the table is unchanged.
--  V4 is the behaviour: as the demo company's own demo-only person (their id in
--  request.jwt.claims, as PostgREST sets it), a bag count for one of the demo
--  company's products is inserted and must be refused with 42501 and the demo
--  message. If it is saved, or refused by anything else, the migration raises
--  and nothing is kept. Where no demo company or demo-only person exists, V4
--  says so and is skipped. The claims are put back afterwards.
--  Prod, read-only, 2026-12-23: the demo company has one facility, 142
--  products and one demo-only person, so V4 runs there.
--
-- ROLLBACK (no down file; never edit this once applied):
--  drop trigger zzz_guard_demo_readonly on public.pack_stock_count;

-- P1. Preconditions, and the other triggers as they stand.
do $pre$
declare
  v_src text;
begin
  if to_regclass('public.pack_stock_count') is null then
    raise exception 'P1: public.pack_stock_count is missing';
  end if;
  if not exists (select 1 from pg_attribute a
                  where a.attrelid = 'public.pack_stock_count'::regclass
                    and a.attname = 'company_id' and a.attnum > 0 and not a.attisdropped) then
    raise exception 'P1: pack_stock_count has no company_id, so the guard could not tell a demo row';
  end if;
  if to_regprocedure('public.guard_demo_readonly()') is null then
    raise exception 'P1: public.guard_demo_readonly() is missing';
  end if;
  select p.prosrc into v_src
    from pg_proc p
   where p.oid = 'public.guard_demo_readonly()'::regprocedure
     and p.prorettype = 'trigger'::regtype
     and p.prosecdef;
  if v_src is null
     or position('The demo is read-only. Start a free trial to make it yours.' in v_src) = 0
     or position('auth_is_demo_only()' in v_src) = 0 then
    raise exception 'P1: guard_demo_readonly() is not the SECURITY DEFINER trigger function with the demo refusal this relies on';
  end if;
  if not exists (select 1 from pg_trigger t
                  where t.tgrelid = 'public.stock_count'::regclass
                    and t.tgname = 'zzz_guard_demo_readonly' and not t.tgisinternal) then
    raise exception 'P1: stock_count has no zzz_guard_demo_readonly to match';
  end if;

  perform set_config('strata.cc272_others',
                     coalesce((select string_agg(t.tgname || ':' || t.tgfoid::regprocedure::text
                                                 || ':' || t.tgtype || ':' || t.tgenabled::text,
                                                 ',' order by t.tgname)
                                 from pg_trigger t
                                where t.tgrelid = 'public.pack_stock_count'::regclass
                                  and not t.tgisinternal
                                  and t.tgname <> 'zzz_guard_demo_readonly'), ''),
                     true);
end
$pre$;

-- 1. The guard. In a block so the wait for the table's lock is bounded however
--    the file is run.
do $guard$
begin
  perform set_config('lock_timeout', '5s', true);
  drop trigger if exists zzz_guard_demo_readonly on public.pack_stock_count;
  create trigger zzz_guard_demo_readonly
    before insert or update or delete on public.pack_stock_count
    for each row execute function public.guard_demo_readonly();
end
$guard$;

-- Verify, against the table as it now stands.
do $verify$
declare
  v_n        int;
  v_want     record;
  v_have     record;
  v_others   text;
  v_last     text;
  v_user     text;
  v_company  text;
  v_facility text;
  v_product  text;
  v_claims   text;
  v_saved    boolean := false;
  v_state    text;
  v_msg      text;
begin
  -- V1. One guard, shaped like stock_count's.
  select count(*) into v_n
    from pg_trigger t
   where t.tgrelid = 'public.pack_stock_count'::regclass
     and t.tgname = 'zzz_guard_demo_readonly' and not t.tgisinternal;
  if v_n <> 1 then
    raise exception 'V1: pack_stock_count carries % zzz_guard_demo_readonly triggers, expected 1', v_n;
  end if;
  select t.tgfoid, t.tgtype, t.tgenabled, t.tgattr::text as attr, (t.tgqual is null) as no_when
    into v_want
    from pg_trigger t
   where t.tgrelid = 'public.stock_count'::regclass and t.tgname = 'zzz_guard_demo_readonly';
  select t.tgfoid, t.tgtype, t.tgenabled, t.tgattr::text as attr, (t.tgqual is null) as no_when
    into v_have
    from pg_trigger t
   where t.tgrelid = 'public.pack_stock_count'::regclass and t.tgname = 'zzz_guard_demo_readonly';
  if v_have.tgfoid <> 'public.guard_demo_readonly()'::regprocedure
     or v_have.tgfoid <> v_want.tgfoid
     or v_have.tgtype <> v_want.tgtype
     or v_have.tgtype <> (1 | 2 | 4 | 8 | 16)  -- row, before, insert, delete, update
     or v_have.tgenabled <> 'O'
     or v_have.attr <> ''
     or not v_have.no_when then
    raise exception 'V1: pack_stock_count''s guard is not the trigger stock_count carries (function %, type %, enabled %, columns "%", no WHEN %)',
      v_have.tgfoid::regprocedure, v_have.tgtype, v_have.tgenabled, v_have.attr, v_have.no_when;
  end if;

  -- V2. Last among the BEFORE triggers, so it judges the row as it will be written.
  select max(t.tgname) into v_last
    from pg_trigger t
   where t.tgrelid = 'public.pack_stock_count'::regclass
     and not t.tgisinternal
     and (t.tgtype & 2) <> 0;
  if v_last is distinct from 'zzz_guard_demo_readonly' then
    raise exception 'V2: % runs after the demo guard on pack_stock_count', v_last;
  end if;

  -- V3. Nothing else on the table changed.
  select coalesce(string_agg(t.tgname || ':' || t.tgfoid::regprocedure::text
                             || ':' || t.tgtype || ':' || t.tgenabled::text,
                             ',' order by t.tgname), '')
    into v_others
    from pg_trigger t
   where t.tgrelid = 'public.pack_stock_count'::regclass
     and not t.tgisinternal
     and t.tgname <> 'zzz_guard_demo_readonly';
  if v_others is distinct from current_setting('strata.cc272_others', true) then
    raise exception 'V3: the other triggers on pack_stock_count changed (were %, now %)',
      current_setting('strata.cc272_others', true), v_others;
  end if;

  -- V4. A demo-only person's bag count is refused by the demo guard.
  select t.auth_user_id::text, t.company_id
    into v_user, v_company
    from public.team t
    join public.companies c on c.company_id = t.company_id and c.is_demo
   where t.auth_user_id is not null
     and coalesce(t.is_active, true)
     and not exists (select 1
                       from public.team t2
                       join public.companies c2 on c2.company_id = t2.company_id
                      where t2.auth_user_id = t.auth_user_id
                        and coalesce(t2.is_active, true)
                        and not coalesce(c2.is_demo, false))
   order by t.company_id, t.auth_user_id::text
   limit 1;

  if v_user is null then
    raise notice 'V4 skipped: no demo company with a demo-only person here';
  else
    select f.facility_id into v_facility
      from public.facilities f where f.company_id = v_company order by f.facility_id limit 1;
    select p.product_id into v_product
      from public.products p where p.company_id = v_company order by p.product_id limit 1;

    v_claims := current_setting('request.jwt.claims', true);
    perform set_config('request.jwt.claims',
                       json_build_object('sub', v_user, 'role', 'authenticated')::text, true);
    begin
      insert into public.pack_stock_count
             (company_id, facility_id, product_id, counted_bags, system_bags, reason, counted_by)
      values (v_company, v_facility, v_product, 1, 0, 'migration 20261223000019 demo check', 'migration');
      v_saved := true;
    exception when others then
      v_state := sqlstate;
      v_msg   := sqlerrm;
    end;
    perform set_config('request.jwt.claims', coalesce(v_claims, ''), true);

    -- Raising here fails the migration and undoes this block, the saved row with it.
    if v_saved then
      raise exception 'V4: a demo-only person''s bag count for % was saved', v_company;
    end if;
    if v_state is distinct from '42501'
       or v_msg is distinct from 'The demo is read-only. Start a free trial to make it yours.' then
      raise exception 'V4: a demo-only person''s bag count was refused, but not by the demo guard (% %)',
        v_state, v_msg;
    end if;
  end if;

  raise notice 'pack_stock_count now carries the demo guard: the bag count is read-only in the demo';
end
$verify$;
