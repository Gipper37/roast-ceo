-- THE DOUBLE-CHARGE GUARD ASKED WHICH CHANNEL, NOT WHETHER MONEY MOVED
--
-- public.reserve_order_charge refuses a second card payment like this:
--
--     if v_o.shop_order_ref is not null
--        and v_o.payment_status is not null
--        and v_o.payment_status not in ('failed', 'voided') then
--       raise exception 'This order has a card payment from checkout on it, ...';
--     end if;
--
-- shop_order_ref is the STRATA STOREFRONT's reference. A Shopify order streamed
-- in by this release never has one -- it carries shopify_order_id instead -- so
-- for every streamed order the first clause is false and the whole guard is
-- skipped. A buyer who paid $120 by card at Shopify checkout can be charged a
-- second $120 through ActivityPay from the order page, and the DB is the only
-- layer that holds the row FOR UPDATE, so it is the only check a second browser
-- tab cannot race.
--
-- 🔴 THE FIX IS TO DELETE THE CLAUSE, NOT TO ADD A SECOND ONE. The question the
-- guard means to ask is "has card money already been taken for this order?",
-- and payment_status answers it on its own. Adding `or v_o.shopify_order_id is
-- not null` would answer the same question by listing channels, and the next
-- channel -- a marketplace, a POS, a second storefront -- reopens the hole
-- exactly as Shopify did. A guard that enumerates its callers is a guard with a
-- deadline.
--
-- This is not a new idea in this codebase. lib/ar/readyToInvoice.ts:61 and :87
-- already ask it this way, with the measurement in their own comment, and the
-- send queue has been correct for streamed orders because of it. The two layers
-- have simply disagreed about the question -- the same shape as
-- [[gotcha_the_button_key_and_the_allocator_key_must_agree]].
--
-- MEASURED ON PROD TODAY, 2026-12-08, before writing this:
--
--   orders                                                    16,682
--   payment_status is not null                                      3   (all 'captured')
--   payment_status is not null AND shop_order_ref is null           0
--   shopify_order_id is not null                                    0
--
-- So on every existing row the dropped clause changes NOTHING: the set it was
-- distinguishing is empty. It only ever mattered for rows this release makes
-- possible.
--
-- AND IT CANNOT OVER-REFUSE A MANAGER'S OWN PAYMENT. orders.payment_status is
-- written by exactly three paths, all of them a CARD TAKEN BY A GATEWAY: the
-- storefront checkout, the ActivityPay webhook, and now the Shopify drain.
-- A payment a manager RECORDS at the terminal settles in the A/R ledger and
-- does not touch this column -- terminalActions.ts:1091 says so in as many
-- words: "Only [resolve_stuck_checkout_charge] may write orders.payment_status".
-- So a partial charge followed by a second one is unaffected.
--
-- 🔴 THE BODY IS NEVER RETYPED. CREATE OR REPLACE rewrites the whole function,
-- and this one is 4,047 characters of money logic
-- [[gotcha_never_retype_a_function_body]]. So the migration reads the LIVE
-- definition with pg_get_functiondef, asserts the clause appears exactly once,
-- removes exactly that clause, and EXECUTEs the result. If the function has
-- drifted from what this migration was written against, the assertion raises
-- and nothing is rewritten.

begin;

set local lock_timeout = '5s';

do $outer$
declare
  v_def   text;
  v_new   text;
  v_claus text := 'if v_o.shop_order_ref is not null' || chr(10) ||
                  '     and v_o.payment_status is not null';
  v_want  text := 'if v_o.payment_status is not null';
  n       int;
  -- MEASURED ON PROD 2026-12-08: reserve_order_charge is prosecdef=false with
  -- proconfig=null -- a plain INVOKER function, unlike its two siblings
  -- resolve_stuck_checkout_charge and allocate_invoice_number, which are both
  -- definer with search_path=public,pg_temp. So this migration must NOT assert
  -- "still SECURITY DEFINER": the first draft did, and the rehearsal raised on
  -- it. The invariant that is actually true either way is PRESERVATION -- read
  -- the attributes before the rewrite and require them unchanged after.
  -- [[gotcha_a_verify_block_that_can_only_raise]]
  v_secdef_before  boolean;
  v_config_before  text[];
  v_owner_before   oid;
  v_volat_before   "char";
  v_secdef_after   boolean;
  v_config_after   text[];
  v_owner_after    oid;
  v_volat_after    "char";
begin
  select pg_get_functiondef(p.oid), p.prosecdef, p.proconfig, p.proowner, p.provolatile
    into v_def, v_secdef_before, v_config_before, v_owner_before, v_volat_before
    from pg_proc p
    join pg_namespace ns on ns.oid = p.pronamespace
   where ns.nspname = 'public'
     and p.proname = 'reserve_order_charge'
     and p.oid::regprocedure::text = 'reserve_order_charge(text,bigint,text,text,bigint,bigint)';

  if v_def is null then
    raise exception 'public.reserve_order_charge(text,bigint,text,text,bigint,bigint) does not exist; this migration was written against it';
  end if;

  -- 1. the clause is there, exactly once, in the form this migration edits.
  --    🔴 A regexp_replace that matches nothing returns the input UNCHANGED and
  --    raises nothing, so without this the migration would report success while
  --    leaving the hole open. [[gotcha_a_regex_probe_with_backslash_b_matches_nothing]]
  -- Counted LITERALLY, not with a regex: the clause contains '(' and '.', so a
  -- regex count would need escaping that is its own bug surface.
  n := (length(v_def) - length(replace(v_def, v_claus, ''))) / length(v_claus);
  if n <> 1 then
    raise exception 'expected the shop_order_ref clause exactly once in reserve_order_charge, found % -- the function has drifted and must be edited by hand', n;
  end if;

  v_new := replace(v_def, v_claus, v_want);

  -- 2. the edit did something, and did only what was intended.
  if v_new = v_def then
    raise exception 'the replacement left reserve_order_charge unchanged';
  end if;
  if position('v_o.shop_order_ref is not null' in v_new) <> 0 then
    raise exception 'reserve_order_charge still tests shop_order_ref after the edit';
  end if;
  select count(*) into n from regexp_matches(v_new, 'if v_o\.payment_status is not null', 'g');
  if n <> 1 then
    raise exception 'expected exactly 1 payment_status guard after the edit, found %', n;
  end if;
  -- Nothing but that clause moved: the body is otherwise byte-identical.
  if length(v_def) - length(v_new) <> length(v_claus) - length(v_want) then
    raise exception 'the edit changed % characters, expected %',
      length(v_def) - length(v_new), length(v_claus) - length(v_want);
  end if;
  -- And the rest of the money logic is still in there. A replace() that somehow
  -- truncated the body would otherwise install a shorter, passing function.
  if position('for update' in v_new) = 0
     or position('This order already has an invoice' in v_new) = 0
     or position('This order has no customer to invoice' in v_new) = 0 then
    raise exception 'the rewritten reserve_order_charge is missing body that was there before the edit';
  end if;

  execute v_new;

  -- 3. the rewrite carried every security-relevant attribute across, whatever
  --    those attributes happened to be. CREATE OR REPLACE from
  --    pg_get_functiondef should, but an edit that mangled the header would
  --    silently change who the body runs as, or what schema it resolves names
  --    in, and no textual check above would notice.
  select p.prosecdef, p.proconfig, p.proowner, p.provolatile
    into v_secdef_after, v_config_after, v_owner_after, v_volat_after
    from pg_proc p
    join pg_namespace ns on ns.oid = p.pronamespace
   where ns.nspname = 'public'
     and p.oid::regprocedure::text = 'reserve_order_charge(text,bigint,text,text,bigint,bigint)';

  if v_secdef_after is distinct from v_secdef_before then
    raise exception 'the rewrite changed SECURITY DEFINER on reserve_order_charge: was %, now %',
      v_secdef_before, v_secdef_after;
  end if;
  if v_config_after is distinct from v_config_before then
    raise exception 'the rewrite changed the SET clauses on reserve_order_charge: was %, now %',
      coalesce(v_config_before::text, 'null'), coalesce(v_config_after::text, 'null');
  end if;
  if v_owner_after is distinct from v_owner_before then
    raise exception 'the rewrite changed the owner of reserve_order_charge: was %, now %',
      v_owner_before::regrole, v_owner_after::regrole;
  end if;
  if v_volat_after is distinct from v_volat_before then
    raise exception 'the rewrite changed the volatility of reserve_order_charge: was %, now %',
      v_volat_before, v_volat_after;
  end if;

  -- CONTROL on those four. All four compare a value against itself-as-read, so
  -- if the second read found NO row every variable is null and all four
  -- `is distinct from` tests are false -- four assertions passing because
  -- nothing was read. [[gotcha_a_category_that_returns_early_is_not_a_check]]
  if v_owner_after is null then
    raise exception 'control failed: reserve_order_charge(text,bigint,text,text,bigint,bigint) could not be read back after the rewrite, so the four attribute checks above prove nothing';
  end if;

  raise notice 'reserve_order_charge rewritten: secdef=% config=% owner=% volatility=%, all unchanged',
    v_secdef_after, coalesce(v_config_after::text, 'null'), v_owner_after::regrole, v_volat_after;
end $outer$;

-- ─────────────────────────────────────────────────────────────────────────────
-- Verify, against the function as it now stands.
-- ─────────────────────────────────────────────────────────────────────────────
do $$
declare
  v_def text;
  n int;
begin
  select pg_get_functiondef(p.oid) into v_def
    from pg_proc p join pg_namespace ns on ns.oid = p.pronamespace
   where ns.nspname = 'public' and p.proname = 'reserve_order_charge';

  if v_def is null then
    raise exception 'reserve_order_charge is gone after the rewrite';
  end if;

  -- 1. the guard no longer asks which channel took the money.
  if position('shop_order_ref is not null' in v_def) <> 0 then
    raise exception 'reserve_order_charge still refuses only storefront orders';
  end if;
  select count(*) into n from regexp_matches(v_def, 'if v_o\.payment_status is not null', 'g');
  if n <> 1 then
    raise exception 'expected 1 payment_status guard, found %', n;
  end if;

  -- CONTROL on those two. If pg_get_functiondef returned something this probe
  -- cannot read, both assertions above pass for the wrong reason -- a probe that
  -- matches nothing answers "no" to every question. So assert a string that MUST
  -- be present.
  if position('reserve_order_charge' in v_def) = 0 then
    raise exception 'control failed: the definition read back does not even name the function, so the assertions above prove nothing';
  end if;
  if position('payment_status' in v_def) = 0 then
    raise exception 'control failed: payment_status is absent from the definition entirely';
  end if;

  -- 2. the security attributes are checked by the rewriting block above, which
  --    is the only place the BEFORE value exists. Do not re-assert them here as
  --    absolute values: this function is prosecdef=false with proconfig=null on
  --    prod, so an assertion of "is SECURITY DEFINER" or "has a pinned
  --    search_path" can only raise, and rolls the whole release back.

  -- 3. there is still exactly ONE of it. A rewrite that changed an argument
  --    type would ADD an overload rather than replace, and the app would keep
  --    calling the old, unguarded one.
  select count(*) into n
    from pg_proc p join pg_namespace ns on ns.oid = p.pronamespace
   where ns.nspname = 'public' and p.proname = 'reserve_order_charge';
  if n <> 1 then
    raise exception 'there are now % reserve_order_charge overloads; the app would still reach the old one', n;
  end if;

  raise notice 'reserve_order_charge now refuses a second card payment on the strength of payment_status alone, whatever channel took the first: the shop_order_ref clause is gone (measured on prod first -- 0 of 16,682 orders have a payment_status without a shop_order_ref, so no existing row changes behaviour), body otherwise byte-identical, security attributes carried across unchanged, still exactly 1 overload';
end $$;

commit;
