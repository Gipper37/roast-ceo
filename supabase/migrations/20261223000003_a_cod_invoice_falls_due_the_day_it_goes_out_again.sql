-- a cod invoice falls due the day it goes out again, not on a delivery that was undone
--
-- WHAT WAS WRONG
--  zzz_z_due_on_fulfilment dates a numbered COD invoice the first time its order goes out
--  (Delivered or Shipped) with no due date, by
--
--      new.due_date := coalesce(new.delivered_on, <the facility's today>);
--
--  delivered_on outlives an undone delivery on purpose: the Orders screen moves the status
--  first and stamps delivered_on only where it is empty (orders/actions.ts:159-213, the
--  2026-09-26 incident), and a move back to Open clears nothing. So an order delivered on
--  12-03, moved back to Open, numbered, and marked Delivered again on the Orders screen on
--  12-14 fell due 12-03, and the next hourly recompute read it overdue at once, on the
--  roaster's screens, the buyer's Orders page, aging and late fees.
--  20261213000001 found and fixed this exact case for receipt terms in due_on_send ("left
--  over from a going-out that was undone", its item 4) and left COD alone on purpose
--  ("zzz_z_due_on_fulfilment, due_on_fulfilment and finalize_invoice's COD branch are not
--  touched"). This is the COD half.
--  Staging, read-only, 2026-12-23: 1 candidate (INV-000009).
--  Prod, read-only, 2026-12-23: no unpaid COD invoice fell due before it was sent.
--
-- WHAT THIS DOES
--  due_on_fulfilment ignores delivered_on when it is left over: the order is moving out from
--  a status that was not out (a NULL status was not out), and the statement leaves
--  delivered_on as it was. Then the due date is the facility's today, as for an order with
--  no delivered_on. The same test, word for word, as due_on_send's.
--  Unchanged:
--   - a move that writes delivered_on in the same statement (the Delivery screen, Ship, and
--     the order page's back-dated "Delivered on") still dates by the day it writes;
--   - Shipped to Delivered keeps delivered_on (it was already out, nothing was undone);
--   - a delivered_on retyped on an order already out still dates an undated invoice;
--   - a typed due date survives (the trigger only fills a NULL, and its WHEN asks it);
--   - void and written-off invoices are skipped;
--   - SECURITY DEFINER, search_path, owner, grants, and the trigger and its WHEN.
--  One corner, as in due_on_send: a back-dated "Delivered on" that names the very day left
--  over reads as left over, so it falls due the facility's today, later and never earlier.
--  A row trigger cannot tell a column written with its old value from one not written.
--  Existing due dates do not move: the trigger fills only a NULL.
--  Derived from the live text by two exact-once replacements, never retyped.
--
-- NOT DONE HERE (a separate decision): finalize_invoice's COD branch. Numbering an order
--  that is already Delivered still reads its delivered_on, and if the order was delivered,
--  moved back to Open and marked Delivered again on the Orders screen BEFORE it was
--  numbered, that delivered_on is the leftover. Receipt terms floor the day at the
--  numbering day; COD by its nature is due on the delivery, so whether COD takes that floor
--  is the owner's call, not a text edit.
--
-- HOW IT IS PROVED
--  P1 (pre) pins the live text by md5, the trigger by its definition, and records the
--  attributes. The md5 pin was checked against prod on 2026-12-23 and matches. V1-V4
--  (post) raise if the change is not in place or moved anything else.
--  Rehearsed on staging 2026-12-23 inside begin ... rollback with ON_ERROR_STOP, then each
--  case below as the demo company's company_admin, in a transaction that rolled back:
--   delivered, back to Open, numbered COD, Delivered again from the Orders screen: due today
--     (the old text: the leftover day);
--   the same, Shipped instead: due today (old: the leftover);
--   the Delivery screen, delivered_on written with the move: due that day (old: the same);
--   the order page's back-dated "Delivered on": due the typed day (old: the same);
--   Shipped to Delivered with delivered_on kept: due delivered_on (old: the same);
--   no delivered_on at all: due today (old: the same);
--   a typed due date: kept (old: the same).
--  V1 raised against the unchanged function (control).
--
-- ROLLBACK (no down file; never edit this once applied): re-derive due_on_fulfilment with
--  the two replacements swapped, asserting each new text is found exactly once. Due dates
--  it stamped stay as they are; each is the day the order went out again.

begin;
set local lock_timeout = '3s';

-- P1. Preconditions: the function is the text this derives from, and its trigger is the one
--     this reasons about.
do $pre$
declare
  v_trg text;
begin
  if to_regprocedure('public.due_on_fulfilment()') is null then
    raise exception 'P1: public.due_on_fulfilment() is missing';
  end if;
  -- 20261209000002's text, as on staging 2026-12-23.
  if (select md5(p.prosrc) from pg_proc p
       where p.oid = 'public.due_on_fulfilment()'::regprocedure)
     is distinct from '3c79b40c19556e8ecfb975cd1a908943' then
    raise exception 'P1: due_on_fulfilment is not the text this migration derives from';
  end if;
  select pg_get_triggerdef(t.oid) into v_trg
    from pg_trigger t
   where t.tgrelid = 'public.orders'::regclass
     and t.tgname = 'zzz_z_due_on_fulfilment'
     and t.tgenabled = 'O';
  if v_trg is null then
    raise exception 'P1: zzz_z_due_on_fulfilment is missing or disabled';
  end if;
  -- BEFORE UPDATE only, so OLD is always a row. The guard below reads OLD.
  if v_trg not like 'CREATE TRIGGER zzz_z_due_on_fulfilment BEFORE UPDATE OF order_status, delivered_on ON public.orders FOR EACH ROW WHEN %' then
    raise exception 'P1: zzz_z_due_on_fulfilment is not the BEFORE UPDATE trigger this reasons about: %', v_trg;
  end if;
  perform set_config('strata.s40_trigger', v_trg, true);
  perform set_config('strata.s40_attrs',
                     (select concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'),
                                       p.proowner::regrole, p.provolatile, coalesce(p.proacl::text, 'default'))
                        from pg_proc p where p.oid = 'public.due_on_fulfilment()'::regprocedure),
                     true);
end
$pre$;

-- 1. due_on_fulfilment: a leftover delivered_on is not this move's day.
do $derive$
declare
  v_def   text := pg_get_functiondef('public.due_on_fulfilment()'::regprocedure);
  v_pairs text[] := array[
    array['declare' || chr(10)
          || '  v_tz text;' || chr(10)
          || 'begin',
          'declare' || chr(10)
          || '  v_tz text;' || chr(10)
          || '  v_delivered date;' || chr(10)
          || 'begin'],
    array['  new.due_date := coalesce(new.delivered_on, (now() at time zone coalesce(v_tz, ''UTC''))::date);',
          '  -- A move out from a status that was not out, in a statement that leaves delivered_on' || chr(10)
          || '  -- as it was: that delivered_on is left over from a going-out that was undone, which' || chr(10)
          || '  -- the app keeps on purpose (orders/actions.ts, the 2026-09-26 incident), not this' || chr(10)
          || '  -- move''s day. Delivered on 12-03, back to Open, numbered, then Delivered or Shipped on' || chr(10)
          || '  -- the Orders screen on 12-14 (status first, a stamp only where none is set): due' || chr(10)
          || '  -- 12-14, not 12-03. A NULL status was not out. A move that writes delivered_on in the' || chr(10)
          || '  -- same statement (the Delivery screen, Ship, a back-dated Delivered on) dates by it.' || chr(10)
          || '  -- The same test as due_on_send''s (20261213000001).' || chr(10)
          || '  v_delivered := new.delivered_on;' || chr(10)
          || '  if old.order_status is distinct from new.order_status' || chr(10)
          || '     and not coalesce(old.order_status in (''Delivered'', ''Shipped''), false)' || chr(10)
          || '     and new.delivered_on is not distinct from old.delivered_on then' || chr(10)
          || '    v_delivered := null;' || chr(10)
          || '  end if;' || chr(10)
          || chr(10)
          || '  new.due_date := coalesce(v_delivered, (now() at time zone coalesce(v_tz, ''UTC''))::date);']
  ];
  v_hits int;
begin
  for i in 1 .. array_length(v_pairs, 1) loop
    v_hits := (length(v_def) - length(replace(v_def, v_pairs[i][1], ''))) / length(v_pairs[i][1]);
    if v_hits <> 1 then
      raise exception 'due_on_fulfilment: anchor % found % times, expected exactly 1', i, v_hits;
    end if;
    v_def := replace(v_def, v_pairs[i][1], v_pairs[i][2]);
  end loop;
  execute v_def;
end
$derive$;

-- Verify, against the function and trigger as they now stand.
do $verify$
declare
  v_src text;
  v_n   int;
begin
  select p.prosrc into v_src from pg_proc p where p.oid = 'public.due_on_fulfilment()'::regprocedure;
  if v_src is null then
    raise exception 'V0: due_on_fulfilment is gone after the rewrite';
  end if;

  -- V1. The leftover test is in, and the due date is made of it. Raises on the old text,
  --     which dated by new.delivered_on directly.
  if position('new.due_date := coalesce(v_delivered, (now() at time zone coalesce(v_tz, ''UTC''))::date);' in v_src) = 0
     or position('coalesce(new.delivered_on,' in v_src) <> 0 then
    raise exception 'V1: due_on_fulfilment still dates a COD invoice by delivered_on as it stands';
  end if;
  if position('and not coalesce(old.order_status in (''Delivered'', ''Shipped''), false)' in v_src) = 0
     or position('and new.delivered_on is not distinct from old.delivered_on then' in v_src) = 0
     or position('    v_delivered := null;' in v_src) = 0 then
    raise exception 'V1: the leftover-delivered_on test is missing or altered';
  end if;

  -- V2. Nothing else the trigger relied on went missing: the early returns (a typed due
  --     date, void and written-off, terms that are not due on fulfilment, a status not out).
  if position('if new.invoice_number is null or new.due_date is not null then return new; end if;' in v_src) = 0
     or position('if coalesce(new.invoice_state, '''') in (''void'', ''written_off'') then return new; end if;' in v_src) = 0
     or position('public.terms_due_on_fulfilment(coalesce(new.payment_terms, new.invoice_terms_snapshot))' in v_src) = 0
     or position('if new.order_status not in (''Delivered'', ''Shipped'') then return new; end if;' in v_src) = 0 then
    raise exception 'V2: due_on_fulfilment lost one of its early returns in the rewrite';
  end if;

  -- V3. The attributes and grants are as they were, and there is still one of it.
  if (select concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'),
                       p.proowner::regrole, p.provolatile, coalesce(p.proacl::text, 'default'))
        from pg_proc p where p.oid = 'public.due_on_fulfilment()'::regprocedure)
     is distinct from current_setting('strata.s40_attrs', true) then
    raise exception 'V3: the rewrite changed due_on_fulfilment''s security, search_path, owner, volatility or grants (was %)',
      current_setting('strata.s40_attrs', true);
  end if;
  if coalesce(current_setting('strata.s40_attrs', true), '') = '' then
    raise exception 'V3 control: the attributes were never recorded, so V3 proved nothing';
  end if;
  select count(*) into v_n from pg_proc p
   where p.pronamespace = 'public'::regnamespace and p.proname = 'due_on_fulfilment';
  if v_n <> 1 then
    raise exception 'V3: there are % due_on_fulfilment functions', v_n;
  end if;

  -- V4. The trigger is untouched.
  if (select pg_get_triggerdef(t.oid) from pg_trigger t
       where t.tgrelid = 'public.orders'::regclass and t.tgname = 'zzz_z_due_on_fulfilment' and t.tgenabled = 'O')
     is distinct from current_setting('strata.s40_trigger', true) then
    raise exception 'V4: zzz_z_due_on_fulfilment changed or went missing';
  end if;

  raise notice 'due_on_fulfilment: a COD due date ignores a delivered_on left over from an undone delivery';
end
$verify$;

notify pgrst, 'reload schema';

commit;
