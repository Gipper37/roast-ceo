-- A closed document keeps every figure on it.
--
-- Owner, 2026-12-09: "Is there a guard on strata that doesn't allow any trigger
--   to adjust money or at least sent invoices etc. that would be bad if triggers
--   were able to change money numbers after the fact" -- and, on the answer,
--   "yes, we need to fix holes" and "just make sure you don't break anyones
--   ability to use orders and invoicing".
--
-- The answer was: mostly no. zy_stamp_document_closed stamps a document closed
-- once (emailed, delivered, shipped, paid, voided, written off) and
-- zzz_guard_posted_order / zzz_guard_posted_order_detail refuse the money on it
-- from every writer -- trigger, cron, PostgREST, service role -- with sanctioned
-- exceptions that are each held to one arithmetic (a short, a late fee, a tax
-- re-sum, the price true-up for a delivered order nobody was ever billed for).
-- 118 reader findings and some 140 probes against prod's schema (2026-12-09,
-- rolled back) confirmed that model and found the holes below. Every body here
-- is the exact prosrc read out of prod with blocks inserted, never retyped.
--
-- WHAT THIS CLOSES, and the probe that found each:
--
--  1. A CARD CHARGE IS A FIGURE THE CUSTOMER HAS SEEN. A streamed Shopify order
--     arrives Delivered with payment_status 'captured' and payment_amount_cents,
--     and nothing else -- no number, no invoice_sent_at, no shop_order_ref, no
--     paid_at. Four places decide "was anyone billed" and none of them asked
--     those two columns, so the true-up repriced a paid line (R1: 180 -> 200 on
--     an order the buyer paid 145 for), recompute_order_tax and
--     apply_order_discount still ran (R4, J8). The same two terms now stand in
--     all four: guard_posted_order_immutable (v_billed), the true-up carve-out
--     in guard_posted_order_detail_immutable, order_figures_are_final, and the
--     WHERE of propagate_price_log_to_orders -- which is also brought level with
--     the rest of the guard's terms (paid_at, paid/partial, a live allocation),
--     because a clause wider than the guard does not reprice more, it hits the
--     refusal and takes the whole price change down with it.
--
--  2. A CLOSED DOCUMENT COULD BE DELETED. guard_posted_order_immutable refused
--     DELETE only on `posted`, which numbering sets; a delivered, emailed or paid
--     order that was never numbered carried none, and the ON DELETE CASCADE then
--     took its lines past the line guard, which asks order_document_is_closed()
--     and finds no order by the time the cascade fires (C4, J15, S12: a sent
--     invoice gone in one statement, by a staff login). Closed documents now
--     refuse DELETE too; imported history keeps it for the import key's holder,
--     because the QuickBooks revert deletes children first and then these.
--
--  3. IMPORTED HISTORY WAS EVERYBODY'S TO REWRITE. The legacy carve-out in the
--     line guard was written for the QuickBooks importer and read as "anyone"
--     (J7, S13: a line on QB-1001 to 1.00, the total following). It now admits
--     a service path or a holder of config.import_data, which is what the
--     importer and its revert are.
--
--  4. THE UNIT PRICE ON A CLOSED LINE WAS NOT PINNED. Nothing re-derives from it
--     on a plain edit, so a member could park 999 in unit_price_at_sale on a
--     sent line with the total unmoved -- and the next sanctioned short
--     multiplied by it (11b: 180 -> 8991). And a line stamped before the unit
--     snapshot existed (NULL unit) had its short priced at TODAY'S catalogue
--     (11f: 9 of a line billed at 18.00 became 225.00). The unit is now pinned
--     on closed lines, a short is held to the stored unit, and a NULL unit is
--     derived from the line's own stored money, never from the catalogue.
--
--  5. AN OPENING BALANCE'S TOTAL WAS WRITABLE, AND A LATE FEE WIPED IT.
--     update_order_metrics leaves an opening balance's order_total alone (it has
--     no lines), which made it the one closed document whose total any member
--     could write (11a: 500 -> 1), and let a JWT flip a sent invoice INTO an
--     opening balance to reach its total the same way. update_order_aggregates
--     did not skip them, so the one line that can reach a closed document --
--     a late fee -- replaced the 500.00 balance with the 7.50 fee (C1-F1). The
--     flag is now fixed at insert for JWT callers, the total is pinned on a
--     closed opening balance, the aggregate skips them, and apply_late_fee
--     refuses an opening balance outright with a message that says why (a fee
--     line has nowhere honest to land until the balance is stored apart from
--     the total).
--
--  6. A POSTED INVOICE COULD BE UN-POSTED by any issuer key, which took it out
--     of invoice_ar_balances with its balance still owed (11c). Posted stays
--     posted; void it.
--
--  7. A CREDIT MEMO COULD BE HARD-DELETED by any holder of invoice.void: the
--     memo guard heard INSERT and UPDATE, never DELETE (11d: 50.00 back on a
--     settled balance with no record of the credit). A memo is voided, never
--     deleted.
--
--  8. ON A SENT INVOICE, ANY MEMBER COULD SET payment_amount_cents (S2) or
--     cancel the order (S7). The amount a card was charged is the provider's
--     figure -- every writer of it is a service path -- and cancelling a
--     document the customer has seen needs order.cancel or invoice.void, which
--     is exactly what the orders screen and the void paths already hold.
--
--  9. ONE OVER-REFUSAL: a closed line whose list price was never recorded could
--     not take a benign edit (coffee_prep, a note), because
--     record_list_price_when_missing stamped list_price_total underneath it and
--     the guard refused a figure the operator never touched (P18). The stamp
--     now leaves closed documents alone -- which also unblocked voiding an
--     invoice whose line predates the column (the void writes Canceled, a
--     status trigger touches the line, the stamp fired, the guard refused).
--
-- 10. A CREDIT MEMO COULD BE APPLIED TO ANOTHER TENANT'S INVOICE.
--     guard_credit_memo_valid read the target order by id alone; a member of
--     two companies holding invoice.void in one could credit the other's posted
--     invoice from the first's numbering (AR-14). The target must belong to the
--     memo's company.
--
-- 11. THE SANCTIONED SHORT ASKED NOBODY WHO THEY WERE, AND NOT WHAT THE LINE WAS.
--     Any member -- the read-only accounting_view role included -- could short a
--     paid invoice over PostgREST (T-SHORT-ANYMEMBER), and a late-fee line could
--     be shorted to nothing, taking the fee off a sent invoice with no credit
--     memo to say so (AR-05). A short by a JWT now needs order.out_of_stock or
--     order.short_refund, which every app path that shorts already holds, and
--     the product types the app's NOT_SHORTABLE map refuses are refused here.
--
-- 12. A LATE FEE COULD LAND ON A POSTED INVOICE WITH NO STATE (the gate's
--     `not in` is unknown for NULL; AR-10) and on an order the buyer had paid
--     by card at checkout, once numbered and past due (c2-03: 9.00 on a paid
--     Shopify order). Both refused.
--
-- 13. shop_order_ref AND invoice_sent_at COULD BE CLEARED. Both are read live
--     by every "was anyone billed" test, neither was write-protected, and a
--     delivered order that was later sent still reads 'delivered' as its
--     closing reason -- so clearing the stamp reopened the price true-up on a
--     document the customer holds (MV-COV-05). The reference is write-once; the
--     sent stamp may move forward (a resend) and never back to NULL.
--
-- WHAT STILL WORKS, rehearsed on a copy of prod's schema before and after
-- (identical output): a staff login creating, editing, delivering, cancelling
-- and deleting open orders; numbering (finalize_invoice), sending, recording a
-- cheque and its allocation, voiding, a credit memo and its void, a short on a
-- paid invoice, a late fee, the price true-up on a never-billed delivered
-- order, the QuickBooks import / edit / revert as the import key's holder, the
-- Shopify stream's import shape, reopening on a payment void, editing a
-- numbered-but-unsent invoice, the provider's payment_status writes.
--
-- Left as they are, on purpose: unit_cost_at_sale on a closed line (the COGS
-- freeze is companies.books_closed_through, by design in 20261102000001);
-- roasted_weight (not money); the service role's AR ledger writes (no JWT is
-- the trust every service path carries); a bundle short and a customer merge
-- across a closed order (over-refusals, noted).

-- ── 1. order_figures_are_final: the card is billing ─────────────────────────
CREATE OR REPLACE FUNCTION public.order_figures_are_final(p_order_id text)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select coalesce(
    (select o.document_closed_at is not null
        and (o.invoice_number  is not null
          or o.invoice_sent_at is not null
          or o.shop_order_ref  is not null
          or coalesce(o.is_legacy_import, false)
          -- 🔴 MONEY IS A FIGURE THE CUSTOMER HAS BEEN SHOWN, AND THE REASON
          -- CANNOT SAY SO. The reason records what closed the document
          -- FIRST, and delivery is ranked above payment because delivery
          -- comes first in the real workflow -- so a delivered-then-paid
          -- order reads 'delivered' and would otherwise still be repriced.
          -- Three prod orders are in exactly that state today, one carrying
          -- $91.10. Owner, 2026-11-12: "if a payment has been recorded it
          -- shouldn't be editable."
          or o.paid_at is not null
          or coalesce(o.invoice_state, '') in ('paid', 'partial')
          -- 🔴 AND THE CARD. A streamed Shopify order records its payment in
          -- payment_status / payment_amount_cents and nowhere above, so its
          -- figures read as still open to recompute_order_tax and
          -- apply_order_discount (R4, J8, 2026-12-09).
          or coalesce(o.payment_amount_cents, 0) <> 0
          or coalesce(o.payment_status, '') in ('authorized', 'captured', 'partially_refunded', 'refunded', 'returned')
          or coalesce(o.document_closed_reason, '') not in ('delivered', 'shipped'))
       from public.orders o
      where o.order_id = p_order_id),
    false)
$function$;

-- ── 2. guard_posted_order_immutable: no delete of a closed document; the card is billing; an opening balance keeps its total ──
CREATE OR REPLACE FUNCTION public.guard_posted_order_immutable()
 RETURNS trigger
 LANGUAGE plpgsql
AS $function$
DECLARE v_why text; v_billed boolean;
BEGIN
  IF TG_OP = 'DELETE' THEN
    IF OLD.posted THEN
      RAISE EXCEPTION 'order % carries an invoice number and cannot be deleted — void it instead', OLD.order_id;
    END IF;
    -- 🔴 A CLOSED DOCUMENT CANNOT BE DELETED EITHER. `posted` is set by
    -- numbering; a delivered, emailed or paid order that was never numbered
    -- carries none, and deleting its header took its lines with it through the
    -- ON DELETE CASCADE -- past zzz_guard_posted_order_detail, which asks
    -- order_document_is_closed(order_id) and finds no order by the time the
    -- cascade fires. One DELETE over PostgREST removed a sent invoice and every
    -- figure on it (probes C4, J15, S12 against prod's schema, 2026-12-09).
    -- Imported history is the one exception: the QuickBooks revert deletes
    -- children first and then these headers, as the import key's holder.
    IF OLD.document_closed_at IS NOT NULL
       AND NOT (COALESCE(OLD.is_legacy_import, false)
                AND (auth.uid() IS NULL
                     OR public.auth_has_permission('config.import_data', OLD.company_id))) THEN
      RAISE EXCEPTION 'order % is closed (%) and cannot be deleted — void it instead', OLD.order_id, COALESCE(OLD.document_closed_reason, 'closed');
    END IF;
    RETURN OLD;
  END IF;

  -- A NUMBER IS WRITE-ONCE, NOT CLOSED-LOCKED. Blank becomes a number at any
  -- time -- that is how a delivered order still gets an invoice for the driver
  -- to get signed, a cheque recorded, or a card charged. A number never becomes
  -- a different number, open or closed, which is the thing that actually
  -- matters: an invoice number the customer has quoted cannot be restated.
  IF (OLD.invoice_number IS NOT NULL AND NEW.invoice_number IS DISTINCT FROM OLD.invoice_number)
  OR (OLD.invoice_sequence IS NOT NULL AND NEW.invoice_sequence IS DISTINCT FROM OLD.invoice_sequence) THEN
    RAISE EXCEPTION 'invoice % already carries number % — a number cannot be changed or cleared (void and reissue instead)', OLD.order_id, OLD.invoice_number;
  END IF;

  -- 🔴 THE TWO OTHER COLUMNS "WAS ANYONE BILLED" READS ARE WRITE-ONCE TOO. Both
  -- guards and order_figures_are_final read shop_order_ref and invoice_sent_at
  -- live, and nothing protected either: any member could NULL the reference,
  -- and a send-key holder could un-send -- on a delivered-then-sent order the
  -- closing reason still says 'delivered', so that reopened the true-up on a
  -- document the customer holds (MV-COV-05, 2026-12-09). A resend may move the
  -- stamp forward; nothing moves it back.
  IF OLD.shop_order_ref IS NOT NULL AND NEW.shop_order_ref IS DISTINCT FROM OLD.shop_order_ref THEN
    RAISE EXCEPTION 'order % carries shop reference % — a reference cannot be changed or cleared', OLD.order_id, OLD.shop_order_ref;
  END IF;
  IF OLD.invoice_sent_at IS NOT NULL AND NEW.invoice_sent_at IS NULL THEN
    RAISE EXCEPTION 'invoice % has been sent — the sent stamp cannot be cleared (void and reissue instead)', OLD.order_id;
  END IF;

  IF COALESCE(OLD.document_closed_at, NEW.document_closed_at) IS NOT NULL THEN
    v_why := COALESCE(OLD.document_closed_reason, NEW.document_closed_reason, 'emailed');
    -- 🔴 TAX IS DERIVED, AND finalize_invoice RESOLVES IT AT THE MOMENT OF
    -- NUMBERING. Its last act before minting is recompute_order_tax, whose
    -- final statement writes these columns -- so locking them on a closed
    -- document breaks the exact flow this migration exists to enable:
    -- accounting invoices a delivered order, the guard raises, and finalize's
    -- own `exception when others` swallows it to a NOTICE nobody sees over
    -- PostgREST. The invoice is issued with no tax at all. Measured on prod:
    -- 30 delivered, never-billed orders would have lost $69.03 of tax the
    -- roaster owes, silently, growing with every delivered-and-unbilled order.
    --
    -- So the rule here is the one 20261112000007 states for lines: A FIGURE
    -- THE CUSTOMER HAS SEEN NEVER MOVES. Never numbered and never sent means
    -- nobody has seen it, and a derived figure may still be resolved. The
    -- discount INPUTS stay locked either way -- those are a decision, not an
    -- arithmetic, and the owner's rule is that a delivered order is not
    -- editable.
    --
    -- Written to be the SAME test 20261112000007 uses on the lines, so the
    -- header and the lines cannot disagree about which orders a correction
    -- may still reach: if the lines moved, the arithmetic over them has to be
    -- allowed to follow, or the invoice contradicts itself.
    v_billed := (OLD.invoice_number IS NOT NULL
              OR OLD.invoice_sent_at IS NOT NULL
              OR OLD.shop_order_ref  IS NOT NULL
              OR COALESCE(OLD.is_legacy_import, false)
              -- The money terms, for the reason order_figures_are_final
              -- carries them: the reason says what closed the document
              -- first, and delivery outranks payment.
              OR OLD.paid_at IS NOT NULL
              OR COALESCE(OLD.invoice_state, '') IN ('paid', 'partial')
              -- 🔴 A CARD CHARGE IS A FIGURE THE CUSTOMER HAS SEEN. A streamed
              -- Shopify order arrives Delivered with payment_status 'captured'
              -- and the amount in payment_amount_cents, and nothing else: no
              -- number, no invoice_sent_at, no shop_order_ref, no paid_at. So
              -- every term above read it as never billed (R1, 2026-12-09).
              OR COALESCE(OLD.payment_amount_cents, 0) <> 0
              OR COALESCE(OLD.payment_status, '') IN ('authorized', 'captured', 'partially_refunded', 'refunded', 'returned')
              OR COALESCE(OLD.document_closed_reason, '') NOT IN ('delivered', 'shipped'));
    IF (NEW.customer_id      IS DISTINCT FROM OLD.customer_id)
    OR (NEW.order_date       IS DISTINCT FROM OLD.order_date)
    -- 🔴 AN OPENING BALANCE IS ITS TOTAL. Every other order's order_total is
    -- re-summed from its lines by update_order_metrics before this guard runs,
    -- so a direct write to it is overwritten and locking it would be theatre.
    -- An opening balance has no lines and update_order_metrics leaves its
    -- total alone -- which left it the one closed document whose total any
    -- member could write over PostgREST (11a: 500 -> 1 on a sent balance).
    OR (COALESCE(OLD.is_opening_balance, false) AND NEW.order_total IS DISTINCT FROM OLD.order_total)
    OR (v_billed AND (
           -- 🔴 TAX IS PER LINE, SO A SHORT HAS TO BE ABLE TO FOLLOW IT
           -- DOWN. order_details.tax_amount is the money; orders.tax_amount
           -- is their sum, written by recompute_order_tax -- which raises
           -- outright once the invoice has been sent, exactly so a figure the
           -- customer has seen cannot move. That is still the rule. What a
           -- short needs is narrower: the same arithmetic over FEWER units.
           --
           -- So this term admits one shape and nothing else -- a header that
           -- has just become the re-sum of its own lines, is strictly LOWER
           -- than it was, and leaves every other tax column where it stood.
           -- It cannot be used to restate tax, because the only value it
           -- accepts is the one the lines themselves already add up to.
           -- resettle_order_tax_after_short is what produces it.
           --
           -- Measured on prod before writing this: of 16,277 closed
           -- documents, every one whose lines carry a tax stamp agrees with
           -- its header to the cent (514 non-legacy, 0 disagreements). The
           -- 3,773 that disagree are header-only tax -- 3,701 QuickBooks
           -- imports and 72 non-legacy orders stamped before the per-line
           -- model, none of them paid. resettle_order_tax_after_short refuses
           -- those outright rather than restating them from lines that were
           -- never stamped.
           ((NEW.tax_amount IS DISTINCT FROM OLD.tax_amount)
            AND NOT (
                    NEW.tax_amount < OLD.tax_amount
                AND NEW.tax_amount IS NOT DISTINCT FROM (
                      SELECT round(COALESCE(SUM(od.tax_amount), 0), 2)
                        FROM public.order_details od
                       WHERE od.order_id = NEW.order_id)
                AND NEW.tax_rate           IS NOT DISTINCT FROM OLD.tax_rate
                AND NEW.tax_rate_id        IS NOT DISTINCT FROM OLD.tax_rate_id
                AND NEW.tax_basis          IS NOT DISTINCT FROM OLD.tax_basis
                AND NEW.prices_include_tax IS NOT DISTINCT FROM OLD.prices_include_tax
                AND NEW.tax_passed_through IS NOT DISTINCT FROM OLD.tax_passed_through))
        OR (NEW.tax_rate           IS DISTINCT FROM OLD.tax_rate)
        OR (NEW.tax_rate_id        IS DISTINCT FROM OLD.tax_rate_id)
        OR (NEW.tax_basis          IS DISTINCT FROM OLD.tax_basis)
        OR (NEW.prices_include_tax IS DISTINCT FROM OLD.prices_include_tax)
        OR (NEW.tax_passed_through IS DISTINCT FROM OLD.tax_passed_through)
        OR (NEW.discount_total     IS DISTINCT FROM OLD.discount_total)))
    OR (NEW.discount_kind    IS DISTINCT FROM OLD.discount_kind)
    OR (NEW.discount_value   IS DISTINCT FROM OLD.discount_value)
    OR (
      (   (NEW.bill_to_name     IS DISTINCT FROM OLD.bill_to_name)
       OR (NEW.bill_to_address  IS DISTINCT FROM OLD.bill_to_address)
       OR (NEW.bill_to_address_2 IS DISTINCT FROM OLD.bill_to_address_2)
       OR (NEW.bill_to_city     IS DISTINCT FROM OLD.bill_to_city)
       OR (NEW.bill_to_state    IS DISTINCT FROM OLD.bill_to_state)
       OR (NEW.bill_to_zip      IS DISTINCT FROM OLD.bill_to_zip)
       OR (NEW.bill_to_country  IS DISTINCT FROM OLD.bill_to_country)
       OR (NEW.bill_to_email    IS DISTINCT FROM OLD.bill_to_email)
       OR (NEW.bill_to_phone    IS DISTINCT FROM OLD.bill_to_phone)
      )
      -- The one way in: no JWT, an order holding no address, a whole address
      -- arriving, and any contact the order already holds left as it is. Once
      -- this has fired the order holds an address, so it can only fire once.
      AND NOT (
            auth.uid() IS NULL
        AND nullif(btrim(OLD.bill_to_address), '')   IS NULL
        AND nullif(btrim(OLD.bill_to_address_2), '') IS NULL
        AND nullif(btrim(OLD.bill_to_city), '')      IS NULL
        AND nullif(btrim(OLD.bill_to_state), '')     IS NULL
        AND nullif(btrim(OLD.bill_to_zip), '')       IS NULL
        AND nullif(btrim(NEW.bill_to_address), '')   IS NOT NULL
        AND nullif(btrim(NEW.bill_to_city), '')      IS NOT NULL
        AND nullif(btrim(NEW.bill_to_state), '')     IS NOT NULL
        AND nullif(btrim(NEW.bill_to_zip), '')       IS NOT NULL
        AND (nullif(btrim(OLD.bill_to_name), '')  IS NULL OR NEW.bill_to_name  IS NOT DISTINCT FROM OLD.bill_to_name)
        AND (nullif(btrim(OLD.bill_to_email), '') IS NULL OR NEW.bill_to_email IS NOT DISTINCT FROM OLD.bill_to_email)
        AND (nullif(btrim(OLD.bill_to_phone), '') IS NULL OR NEW.bill_to_phone IS NOT DISTINCT FROM OLD.bill_to_phone)
      )
    )
    THEN
      RAISE EXCEPTION 'this invoice is closed (%) — its document fields are locked. Void and reissue it, or issue a credit memo.', v_why;
    END IF;
  END IF;
  RETURN NEW;
END;
$function$;

-- ── 3. guard_posted_order_detail_immutable: legacy is the importer's; the card is billing; the unit is pinned ──
CREATE OR REPLACE FUNCTION public.guard_posted_order_detail_immutable()
 RETURNS trigger
 LANGUAGE plpgsql
AS $function$
DECLARE v_posted boolean; v_type text;
BEGIN
  v_posted := public.order_document_is_closed(COALESCE(NEW.order_id, OLD.order_id));

  IF NOT COALESCE(v_posted, false) THEN
    RETURN COALESCE(NEW, OLD);
  END IF;

  -- 🔴 THE QUICKBOOKS IMPORTER BUILDS ITS HEADERS 'Delivered' AND INSERTS THE
  -- LINES AS A SECOND STATEMENT, so once a header stamps closed on INSERT
  -- every line of every imported invoice is refused -- nothing imports. And
  -- revertQbImport deletes children first by design, so a half-landed batch
  -- cannot be undone through the product either. Imported history is already
  -- unreachable from every screen and refused by finalize_invoice, and
  -- guard_order_invoice_columns and handle_order_detail_logic both carve it
  -- out exactly here; this guard was the one that did not.
  IF EXISTS (SELECT 1 FROM public.orders o
              WHERE o.order_id = COALESCE(NEW.order_id, OLD.order_id)
                AND COALESCE(o.is_legacy_import, false)) THEN
    -- 🔴 ...AND ONLY FOR THE IMPORTER. The carve-out above was written for the
    -- QuickBooks importer, which runs as a holder of config.import_data, and
    -- for its revert. Read as "legacy means anyone", it let any member restate
    -- an imported invoice's lines over PostgREST (J7, S13: a line on QB-1001
    -- to 1.00, order_total following; 2026-12-09). The importer and its revert
    -- keep the door; a service path (no JWT) keeps it; nobody else has it.
    IF auth.uid() IS NULL
       OR public.auth_has_permission('config.import_data', COALESCE(NEW.company_id, OLD.company_id)) THEN
      RETURN COALESCE(NEW, OLD);
    END IF;
    RAISE EXCEPTION 'invoice % is imported history — only the import key may change it', COALESCE(NEW.order_id, OLD.order_id);
  END IF;

  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION 'invoice % has gone to the customer — void it or issue a credit memo', OLD.order_id;
  END IF;
  IF TG_OP = 'INSERT' THEN
    -- The one sanctioned append: a late-fee line, inserted by apply_late_fee
    -- in THIS transaction (the sentinel names the order). Product type alone
    -- was spoofable over PostgREST — RLS is tenancy-only (review P1).
    SELECT p.product_type INTO v_type FROM public.products p WHERE p.product_id = NEW.product_id;
    IF v_type = 'ptype_late_fee'
       AND current_setting('app.late_fee_append', true) = NEW.order_id THEN
      RETURN NEW;
    END IF;
    RAISE EXCEPTION 'invoice % has gone to the customer — void it or issue a credit memo', NEW.order_id;
  END IF;

  -- Correcting the price of something nobody was ever billed for. What was
  -- delivered is untouched: quantity, product and the override all stand. See
  -- the header — this is the width of the "apply to past orders" true-up and
  -- nothing else, and it is decided from the row, not from a caller's claim.
  -- 🔴 PIN THE DISCOUNT INPUTS, NOT ONLY THE OUTPUTS. trg_handle_order_details
  -- sorts BEFORE this guard and derives list_price_total, discount_amount,
  -- total_price, unit_cost_at_sale and roasted_weight from discount_kind and
  -- discount_value. So an exception that let those two through was not a
  -- price correction at all: one PATCH of {"discount_kind":"percent",
  -- "discount_value":100} took a closed line's net to zero, restated
  -- orders.order_total through update_order_aggregates, and re-stamped the
  -- line's COGS at TODAY's product cost -- which is what customer_profitability
  -- reads. 12,001 closed orders / 26,419 lines / $5.2m of line money.
  --
  -- The true-up itself never writes them (it SETs only unit_price_at_sale,
  -- list_price_total, discount_amount, total_price), so pinning them costs
  -- the feature nothing and makes the exception exactly its own width.
  --
  -- 🔴 AND ASK THE REASON, NOT THE INVOICE NUMBER. 20261112000005 added two
  -- terms the old expression could not reach -- money recorded, and
  -- voided/written off -- because the owner's rule is "if a payment has been
  -- recorded it shouldn't be editable" and "not editable if voided". Inferring
  -- "never billed" from invoice_number re-admitted every one of those rows
  -- that happens to carry no STRATA number: three prod orders are Delivered
  -- with paid_at stamped and no number today, one of them carrying $91.10.
  -- document_closed_reason is the column that was added for this question.
  IF  NEW.quantity         IS NOT DISTINCT FROM OLD.quantity
  AND NEW.product_id       IS NOT DISTINCT FROM OLD.product_id
  AND NEW.amount_override  IS NOT DISTINCT FROM OLD.amount_override
  AND NEW.discount_kind    IS NOT DISTINCT FROM OLD.discount_kind
  AND NEW.discount_value   IS NOT DISTINCT FROM OLD.discount_value
  AND NEW.discount_source  IS NOT DISTINCT FROM OLD.discount_source
  AND NEW.discount_rule_id IS NOT DISTINCT FROM OLD.discount_rule_id
  AND NEW.quantity_ordered IS NOT DISTINCT FROM OLD.quantity_ordered
  AND NEW.short_reason     IS NOT DISTINCT FROM OLD.short_reason
  AND EXISTS (SELECT 1 FROM public.orders o
               WHERE o.order_id = NEW.order_id
                 AND o.document_closed_reason IN ('delivered', 'shipped')
                 AND o.invoice_number  IS NULL
                 AND o.invoice_sent_at IS NULL
                 AND o.shop_order_ref  IS NULL
                 AND NOT COALESCE(o.is_legacy_import, false)
                 -- 🔴 THE REASON CANNOT ANSWER "HAS ANYONE BEEN BILLED". It
                 -- records what closed the document FIRST, and the CASE that
                 -- writes it ranks 'delivered' above 'paid' because delivery
                 -- comes first in the real workflow. So a delivered order
                 -- whose payment was recorded still reads 'delivered' -- the
                 -- three prod orders this carve-out's own comment names are
                 -- exactly those, one of them carrying $91.10. Ask the money.
                 AND o.paid_at IS NULL
                 AND COALESCE(o.invoice_state, '') NOT IN ('paid', 'partial')
                 -- 🔴 AND ASK THE CARD. A streamed Shopify order carries its
                 -- payment in payment_status / payment_amount_cents and in no
                 -- column above, so it read as never billed and the true-up
                 -- repriced a line the buyer had already paid for (R1).
                 AND COALESCE(o.payment_amount_cents, 0) = 0
                 AND COALESCE(o.payment_status, '') NOT IN ('authorized', 'captured', 'partially_refunded', 'refunded', 'returned')
                 AND NOT EXISTS (SELECT 1 FROM public.invoice_payment_allocations a
                                   JOIN public.invoice_payments ip ON ip.payment_id = a.payment_id
                                  WHERE a.order_id = o.order_id
                                    AND ip.voided_at IS NULL)) THEN
    RETURN NEW;
  END IF;

  -- ── A SHORT IS NOT A REPRICE. IT IS WHAT WE ACTUALLY SHIPPED. ──────────
  -- Owner, 2026-11-23, looking at a paid invoice with a line that went out
  -- short: *"why can't we just refund that portion of the order"*. Until now
  -- there was no way to say it. Marking a line out of stock is drawn only
  -- while `canShort && !invoiceLocked`, a credit memo needs a balance owing,
  -- revise-and-reissue is excluded on 'paid', and a plain void is refused by
  -- zx_guard_void_needs_refund -- so on a paid, emailed invoice the only
  -- button left sent the WHOLE charge back. The lock message says "void it or
  -- issue a credit memo" and the menu beside it offers neither.
  --
  -- The quantity is the one honest lever: it is what 26 SQL functions and 9
  -- views read as "what this customer got", and lowering it restates the line
  -- forward through the arithmetic that is already there -- total_price, then
  -- orders.order_total via update_order_aggregates, then the refund for
  -- exactly the difference. quantity_ordered keeps what they ASKED for, so
  -- the document can still say "9 of 10" rather than quietly becoming an
  -- order for nine.
  --
  -- ONE DIRECTION ONLY. A short may come down and never go back up: the money
  -- has already gone back to the card and there is no path in this app that
  -- re-charges it. The undo stays refused for the same reason it always was.
  --
  -- 🔴 A TYPED AMOUNT MOVES WITH THE COUNT, AND ONLY TO ONE FIGURE.
  -- handle_order_detail_logic reads amount_override as a LINE total with the
  -- quantity nowhere in the expression, so a line overridden to $160.20 for
  -- ten and shorted to nine would bill the whole $160.20 for nine. The app
  -- already solves that: overrideForCount holds the UNIT the operator meant
  -- and restates the line -- nine at $16.02 is $144.18 -- and both short
  -- writers go through it. 1,323 override lines sit on 436 closed documents,
  -- 69 of them on paid invoices, so refusing them would have left a real
  -- population with no way to short and no refund.
  --
  -- So the override may move, but ONLY to that one figure, and only DOWN.
  -- Like the tax terms below, the arithmetic is the test: the single value
  -- admitted is the one the sanctioned restatement produces from this line's
  -- own OLD amount over its own OLD count. Anything else -- a raise, a retype,
  -- a clear -- is refused, and a clear is what the UNDO writes, which is one
  -- more reason the undo stays shut.
  --
  -- A 'ptype_discount' line can never be shorted (NOT_SHORTABLE), so the
  -- override here is never the negative, reduces_total kind and numeric
  -- round() agrees with the app's Math.round for every value that can reach
  -- it. If they ever did disagree by a cent this REFUSES rather than paying
  -- out, which is the right way round.
  IF  NEW.quantity         IS NOT NULL
  AND OLD.quantity         IS NOT NULL
  AND NEW.quantity         <  OLD.quantity
  AND NEW.quantity         >= 0
  -- 🔴 A SHORT IS A REFUND, SO IT ASKS WHO IS WRITING. The arithmetic alone
  -- admitted any member over PostgREST -- the read-only accounting_view role
  -- shorted a paid invoice (T-SHORT-ANYMEMBER, 2026-12-09). Every app path
  -- that shorts holds order.out_of_stock (the pack bench) or order.short_refund
  -- (the refund); a service path (no JWT) keeps it.
  AND (   auth.uid() IS NULL
       OR public.auth_has_permission('order.out_of_stock', NEW.company_id)
       OR public.auth_has_permission('order.short_refund', NEW.company_id))
  -- 🔴 AND WHAT THE LINE IS. A late-fee line shorted to nothing took the fee
  -- off a sent invoice with no credit memo to say so (AR-05); a fee comes off
  -- through waiveLateFee -> create_credit_memo. The same types the app's
  -- NOT_SHORTABLE map refuses (lib/orders/shortLine.ts) are refused here.
  AND COALESCE((SELECT p.product_type FROM public.products p WHERE p.product_id = NEW.product_id), '')
        NOT IN ('ptype_late_fee', 'ptype_shipping', 'ptype_service', 'ptype_discount')
  AND nullif(btrim(COALESCE(NEW.short_reason, '')), '') IS NOT NULL
  -- Written ONCE, to what was asked for: either it already held that, or this
  -- is the first short and it takes the quantity this line is coming down from.
  AND NEW.quantity_ordered IS NOT DISTINCT FROM COALESCE(OLD.quantity_ordered, OLD.quantity)
  AND (  (NEW.amount_override IS NULL AND OLD.amount_override IS NULL)
      -- OLD.quantity > 0 is guaranteed above (NEW.quantity < OLD.quantity and
      -- NEW.quantity >= 0), so the division is safe.
      OR (OLD.amount_override IS NOT NULL
          AND NEW.amount_override IS NOT DISTINCT FROM
                round(OLD.amount_override / OLD.quantity * NEW.quantity, 2)))
  AND NEW.product_id       IS NOT DISTINCT FROM OLD.product_id
  AND NEW.discount_kind    IS NOT DISTINCT FROM OLD.discount_kind
  AND NEW.discount_value   IS NOT DISTINCT FROM OLD.discount_value
  AND NEW.discount_source  IS NOT DISTINCT FROM OLD.discount_source
  AND NEW.discount_rule_id IS NOT DISTINCT FROM OLD.discount_rule_id
  AND NEW.parent_order_detail_id IS NOT DISTINCT FROM OLD.parent_order_detail_id
  -- 🔴 THE UNIT A SHORT IS PRICED AT IS THE UNIT THE CUSTOMER WAS BILLED AT.
  -- handle_order_detail_logic keeps NEW.unit_price_at_sale as given and
  -- multiplies the new count by it, so a short that also carried a unit of
  -- 999 restated nine units at 999 (11b: 180 -> 8991). An override line is
  -- exempt because the trigger derives its unit from the override, which the
  -- term above already pins to one figure. A line with no stored unit (stamped
  -- before the snapshot existed) takes the unit its own stored money implies
  -- -- the figure handle_order_detail_logic now derives for it -- and never
  -- today's catalogue price (11f).
  AND (   OLD.amount_override IS NOT NULL
       OR NEW.unit_price_at_sale IS NOT DISTINCT FROM
            CASE WHEN OLD.unit_price_at_sale IS NULL
                 THEN COALESCE(OLD.list_price_total, OLD.total_price, 0) / NULLIF(OLD.quantity, 0)
                 ELSE OLD.unit_price_at_sale END)
  -- A voided or written-off document is settled history: nothing to refund and
  -- nothing to restate. Legacy is already carved out above.
  AND EXISTS (SELECT 1 FROM public.orders o
               WHERE o.order_id = NEW.order_id
                 AND COALESCE(o.document_closed_reason, '') NOT IN ('voided', 'written_off')
                 AND COALESCE(o.invoice_state, '')          NOT IN ('void', 'written_off')) THEN
    RETURN NEW;
  END IF;

  -- Every number the invoice shows, not just the net. A discount that can move
  -- while total_price stands still is a silently restated invoice.
  IF (NEW.quantity         IS DISTINCT FROM OLD.quantity)
  OR (NEW.product_id       IS DISTINCT FROM OLD.product_id)
  OR (NEW.total_price      IS DISTINCT FROM OLD.total_price)
  OR (NEW.list_price_total IS DISTINCT FROM OLD.list_price_total)
  OR (NEW.discount_kind    IS DISTINCT FROM OLD.discount_kind)
  OR (NEW.discount_value   IS DISTINCT FROM OLD.discount_value)
  OR (NEW.discount_amount  IS DISTINCT FROM OLD.discount_amount)
  OR (NEW.amount_override  IS DISTINCT FROM OLD.amount_override)
  -- 🔴 THE UNIT IS A FIGURE ON THE INVOICE TOO. It was left off this list
  -- because nothing re-derives from it on a plain edit -- and so a member
  -- could park 999 in it on a sent line, the total unmoved, until the next
  -- short multiplied by it (11b). The true-up above still writes it.
  OR (NEW.unit_price_at_sale IS DISTINCT FROM OLD.unit_price_at_sale)
  OR (NEW.quantity_ordered IS DISTINCT FROM OLD.quantity_ordered)
  OR (NEW.short_reason     IS DISTINCT FROM OLD.short_reason)
  -- 🔴 THE RATE IS A FIGURE THE CUSTOMER WAS CHARGED AT. Nothing writes it on
  -- a closed document, and re-pointing a line at a cheaper rate is the first
  -- half of a tax write-down.
  OR (NEW.tax_rate_id      IS DISTINCT FROM OLD.tax_rate_id)
  -- The line's tax may fall, and ONLY to the figure its own stored rate makes
  -- of its own new total_price -- which is the one thing a short produces, and
  -- the one thing resettle_order_tax_after_short writes. Any other value, a
  -- rise, or a stamp appearing where there was none, is refused. COALESCE
  -- because a NULL comparison would leave the whole OR unknown, and an
  -- unknown does not raise.
  OR (NEW.tax_amount IS DISTINCT FROM OLD.tax_amount
      AND NOT COALESCE(
              NEW.tax_amount < OLD.tax_amount
          AND NEW.tax_amount IS NOT DISTINCT FROM (
                CASE WHEN COALESCE((SELECT o.tax_passed_through FROM public.orders o
                                     WHERE o.order_id = NEW.order_id), true)
                     THEN round(COALESCE(NEW.total_price, 0)
                                * COALESCE((SELECT t.charge_rate FROM public.tax_rate t
                                             WHERE t.tax_rate_id = NEW.tax_rate_id), 0), 2)
                     ELSE 0 END),
          false)) THEN
    RAISE EXCEPTION 'invoice % has gone to the customer, so its lines are locked — void it or issue a credit memo', OLD.order_id;
  END IF;
  RETURN NEW;
END;
$function$;

-- ── 4. propagate_price_log_to_orders: the true-up asks what the guard asks ──
CREATE OR REPLACE FUNCTION public.propagate_price_log_to_orders()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
DECLARE
    v_date_end date;
    v_reduces  boolean;
    v_today    date;
BEGIN
    -- An order is LOCKED AT CREATION. Entering a price must not reach back and
    -- rewrite orders that already exist -- that is the owner's instruction and
    -- it is the safe default: "we don't want to touch existing orders in the
    -- normal case."
    --
    -- This function still exists, because the case it was written for is real:
    -- "the only case that was meant for was for truing up inaccurate history."
    -- That is now something you ASK for on the price entry, once, deliberately,
    -- rather than something every price change does silently.
    IF NOT COALESCE(NEW.backfill_orders, false) THEN
        RETURN NEW;
    END IF;

    -- Skip zero/null prices — can't fix orders with no price information
    IF NEW.price IS NULL OR NEW.price = 0 THEN
        RETURN NEW;
    END IF;

    -- A future-dated entry is STAGED, not live: there is nothing to rewrite
    -- yet. The hourly cron touches the row when its date arrives and this
    -- trigger runs again, then against real orders in its window. "Future" is
    -- judged in the FACILITY's timezone, same as the sync trigger.
    SELECT (now() AT TIME ZONE COALESCE(f.time_zone, 'UTC'))::date
    INTO   v_today
    FROM   public.products p
    LEFT   JOIN public.facilities f ON f.facility_id = p.facility_id
    WHERE  p.product_id = NEW.product_id;
    IF NEW.date_updated > COALESCE(v_today, current_date) THEN
        RETURN NEW;
    END IF;

    -- End of this entry's validity window: the date_updated of the next price
    -- log entry for this product. Scoped by PRODUCT only — see the header note
    -- on why facility cannot narrow what a product_id match already narrowed.
    -- A staged future entry correctly ends the window: orders dated on/after
    -- it belong to the staged price, applied when it comes due.
    SELECT MIN(ppl.date_updated) INTO v_date_end
    FROM public.products_price_log ppl
    WHERE ppl.product_id    = NEW.product_id
      AND ppl.price_log_id <> NEW.price_log_id
      AND ppl.date_updated  > NEW.date_updated;

    SELECT COALESCE(pt.reduces_total, false) INTO v_reduces
    FROM   public.products p
    LEFT   JOIN public.product_type pt ON pt.product_type_id = p.product_type
    WHERE  p.product_id = NEW.product_id;

    -- One direction, same as handle_order_detail_logic: the new price is the
    -- LIST unit; list, discount and net derive from it.
    -- The deliberate repair guard_script_reprice's own message names.
    PERFORM set_config('app.allow_price_backfill', 'on', true);
    UPDATE public.order_details od
    SET    unit_price_at_sale = CASE WHEN v_reduces THEN -abs(NEW.price) ELSE NEW.price END,
           list_price_total   = CASE WHEN v_reduces
                                     THEN -abs(od.quantity * NEW.price)
                                     ELSE  od.quantity * NEW.price END,
           discount_amount    = CASE
               WHEN od.discount_kind = 'percent' AND COALESCE(od.discount_value, 0) > 0
                   THEN round(abs(od.quantity * NEW.price) * od.discount_value / 100.0, 2)
               -- 'price' is what they PAY per unit; the discount is the rest.
               -- A price of 0.00 is a free item, so this arm deliberately does
               -- not require value > 0.
               WHEN od.discount_kind = 'price'
                   THEN greatest(0, round(abs(od.quantity * NEW.price)
                                          - (od.discount_value * od.quantity), 2))
               -- An allocated share is a LINE figure; see handle_order_detail_logic.
               WHEN od.discount_source = 'order_allocated'
                   THEN least(od.discount_value, abs(od.quantity * NEW.price))
               -- 'amount' is PER UNIT, matching handle_order_detail_logic.
               WHEN od.discount_kind IS NOT NULL AND COALESCE(od.discount_value, 0) > 0
                   THEN least(od.discount_value * od.quantity, abs(od.quantity * NEW.price))
               ELSE 0
           END,
           total_price        = (CASE WHEN v_reduces
                                      THEN -abs(od.quantity * NEW.price)
                                      ELSE  od.quantity * NEW.price END)
                                - (CASE WHEN v_reduces THEN -1 ELSE 1 END) * (CASE
               WHEN od.discount_kind = 'percent' AND COALESCE(od.discount_value, 0) > 0
                   THEN round(abs(od.quantity * NEW.price) * od.discount_value / 100.0, 2)
               -- 'price' is what they PAY per unit; the discount is the rest.
               -- A price of 0.00 is a free item, so this arm deliberately does
               -- not require value > 0.
               WHEN od.discount_kind = 'price'
                   THEN greatest(0, round(abs(od.quantity * NEW.price)
                                          - (od.discount_value * od.quantity), 2))
               -- An allocated share is a LINE figure; see handle_order_detail_logic.
               WHEN od.discount_source = 'order_allocated'
                   THEN least(od.discount_value, abs(od.quantity * NEW.price))
               -- 'amount' is PER UNIT, matching handle_order_detail_logic.
               WHEN od.discount_kind IS NOT NULL AND COALESCE(od.discount_value, 0) > 0
                   THEN least(od.discount_value * od.quantity, abs(od.quantity * NEW.price))
               ELSE 0
           END)
    FROM   public.orders o
    WHERE  od.order_id    = o.order_id
      AND  od.product_id  = NEW.product_id
      AND  o.order_status <> 'Canceled'
      AND  o.order_date   >= NEW.date_updated
      AND  (v_date_end IS NULL OR o.order_date < v_date_end)
      AND  COALESCE(od.quantity, 0) > 0
      -- The four guards from 000004, unchanged.
      AND  NOT COALESCE(o.is_legacy_import, false)
      AND  NOT COALESCE(o.posted, false)
      AND  od.amount_override IS NULL
      -- And a fifth. `posted` is the immutability LOCK, not "invoiced": at MCR
      -- 3,761 orders carry an invoice number and only 203 are posted -- 201 of
      -- those by the QuickBooks importer, with exactly ONE invoice ever sent
      -- from STRATA. So `NOT posted` was protecting almost nothing. Anything
      -- you have invoiced is now off limits regardless, because a figure a
      -- customer has already been sent must never move underneath them.
      AND  o.invoice_number IS NULL
      -- And a sixth. A true-up is for HISTORY. An order still Open or Packed
      -- has not happened yet, and repricing a live order underneath the person
      -- working it is not correcting history, it is changing a commitment.
      --
      -- The split on MCR's own data is exact: the 40 uninvoiced orders dated
      -- before their invoicing cutover are all Delivered, spanning Jun 2025 to
      -- Jun 2026 -- genuinely historical, never invoiced, and precisely what
      -- this function exists for. The 100 uninvoiced orders after it are all
      -- Open, dated Aug-Sep 2026. Forty in, one hundred out.
      --
      -- Allow-list rather than `<> 'Open'`: a status added later should have to
      -- be let in deliberately, not inherit permission to rewrite money.
      AND  o.order_status IN ('Delivered', 'Shipped')
      -- And a seventh. The owner assumed emailing an invoice locked the order.
      -- It does not: finalize_invoice is what locks, and the send path has a
      -- fallback --
      --   invoiceNumber: order.invoice_number ?? order.shop_order_ref ?? order.order_id
      -- so a document with a total on it can be emailed to a customer for an
      -- order that was never finalized, and nothing about it was locked.
      --
      -- invoice_sent_at IS stamped on every send path, so it is the honest
      -- record of "this figure has been in front of a customer". A number
      -- somebody has been sent must never move, finalized or not.
      AND  o.invoice_sent_at IS NULL
      -- And the last one. A shop order is FINAL at checkout: the buyer was
      -- shown a total, agreed to it, and in the card flow has already paid.
      -- sendOrderConfirmationEmail goes out from the checkout itself, and it
      -- does NOT stamp invoice_sent_at -- that column belongs to the invoice
      -- paths -- so a delivered shop order would otherwise have satisfied
      -- every other guard here.
      --
      -- The owner: "order confirmation from the shop is a final."
      AND  o.shop_order_ref IS NULL
      -- 🔴 AND THE SAME MONEY TERMS zzz_guard_posted_order_detail ASKS. The
      -- guard is what decides; a wider clause here does not reprice more, it
      -- hits the guard's refusal and takes the whole price change down with
      -- it. Recorded money (paid_at, a paid/partial state, a live allocation)
      -- was already refused there and never excluded here; the card columns a
      -- streamed Shopify order carries were refused by nobody (R1: 180 -> 200
      -- on an order the buyer had paid 145 for; 2026-12-09).
      AND  o.paid_at IS NULL
      AND  COALESCE(o.invoice_state, '') NOT IN ('paid', 'partial')
      AND  COALESCE(o.payment_amount_cents, 0) = 0
      AND  COALESCE(o.payment_status, '') NOT IN ('authorized', 'captured', 'partially_refunded', 'refunded', 'returned')
      AND  NOT EXISTS (SELECT 1 FROM public.invoice_payment_allocations a
                         JOIN public.invoice_payments ip ON ip.payment_id = a.payment_id
                        WHERE a.order_id = o.order_id
                          AND ip.voided_at IS NULL);

    RETURN NEW;
END;
$function$;

-- ── 5. guard_order_invoice_columns: four more things a JWT needs the key for ──
CREATE OR REPLACE FUNCTION public.guard_order_invoice_columns()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_co       text := new.company_id;
  v_ins      boolean := (tg_op = 'INSERT');
  -- 🔴 The STORED flag on an update, never the incoming one. Reading NEW meant a
  -- caller could set is_legacy_import true and grant themselves the carve-out in
  -- the same statement.
  v_legacy   boolean := coalesce(case when v_ins then new.is_legacy_import else old.is_legacy_import end, false);
  v_send     boolean;
  v_void     boolean;
  v_writeoff boolean;
  v_billing  boolean;
  v_terms    boolean;
  v_import   boolean;
  v_print    boolean;
  v_minting  boolean;
  v_money    boolean;
  v_issue    boolean;
  v_state    text := new.invoice_state;
begin
  if auth.uid() is null then return new; end if;

  v_send     := public.auth_has_permission('invoice.send', v_co);
  v_void     := public.auth_has_permission('invoice.void', v_co);
  v_writeoff := public.auth_has_permission('invoice.write_off', v_co);
  v_billing  := public.auth_has_permission('billing.configure', v_co);
  v_terms    := public.auth_has_permission('payments.terms_edit', v_co);
  v_import   := public.auth_has_permission('config.import_data', v_co);
  -- 🔴 invoice.print ISSUES. The order screen offers "Issue number and print"
  -- on this key, because handing a customer a numbered document is a bench
  -- job; emailing one in the roastery's name is not. 20261028000009 taught the
  -- number allocator that and this trigger still refused the write, so the
  -- same click moved from "may not allocate a number" to "may not issue or
  -- post an invoice". A key and every policy behind it must admit the same
  -- roles -- ALL of them, not the first one found.
  v_print    := public.auth_has_permission('invoice.print', v_co);

  -- Is this statement minting the number? Used below so that the due date
  -- finalize_invoice derives AT THE MOMENT OF ISSUE is part of issuing, while
  -- changing a due date later still needs the terms key.
  v_minting  := (v_ins and new.invoice_number is not null)
             or (not v_ins and new.invoice_number is distinct from old.invoice_number
                 and new.invoice_number is not null);

  -- Marking a row as imported history is an import decision, and only ever as
  -- the row is written for the first time.
  if not v_ins and (new.is_legacy_import is distinct from old.is_legacy_import) then
    raise exception 'Whether an order is imported history is fixed when it is created.'
      using errcode = 'insufficient_privilege';
  end if;
  if v_ins and coalesce(new.is_legacy_import, false) and not v_import then
    raise exception 'You may not import invoice history.' using errcode = 'insufficient_privilege';
  end if;

  -- 🔴 AND SO IS WHETHER IT IS AN OPENING BALANCE. update_order_metrics leaves
  -- an opening balance's total alone, so flipping a sent invoice into one made
  -- its order_total writable in the same statement (11a: 180 -> 1; 2026-12-09).
  if not v_ins and (new.is_opening_balance is distinct from old.is_opening_balance) then
    raise exception 'Whether an order is an opening balance is fixed when it is created.'
      using errcode = 'insufficient_privilege';
  end if;

  -- 🔴 A POSTED INVOICE STAYS POSTED. Un-posting took it out of
  -- invoice_ar_balances with its balance still owed (11c). Void it instead.
  if not v_ins and coalesce(old.posted, false) and not coalesce(new.posted, false) then
    raise exception 'A posted invoice cannot be un-posted. Void it instead.'
      using errcode = 'insufficient_privilege';
  end if;

  v_issue := v_send or v_billing or v_print or (v_import and v_legacy);
  v_money := public.auth_has_permission('payment.record', v_co)
          or public.auth_has_permission('payment.charge_card', v_co)
          or public.auth_has_permission('ar.late_fee_apply', v_co)
          or v_void or v_writeoff or v_billing;

  if ((v_ins and new.invoice_number is not null)     or (not v_ins and new.invoice_number     is distinct from old.invoice_number))
  or ((v_ins and new.invoice_sequence is not null)   or (not v_ins and new.invoice_sequence   is distinct from old.invoice_sequence))
  or ((v_ins and coalesce(new.posted, false))        or (not v_ins and new.posted             is distinct from old.posted)) then
    if not v_issue then
      raise exception 'You may not issue or post an invoice.' using errcode = 'insufficient_privilege';
    end if;
  end if;

  if (v_ins and new.invoice_sent_at is not null) or (not v_ins and new.invoice_sent_at is distinct from old.invoice_sent_at) then
    if not v_send then
      raise exception 'You may not send an invoice.' using errcode = 'insufficient_privilege';
    end if;
  end if;

  if ((v_ins and new.voided_at is not null)                 or (not v_ins and new.voided_at                 is distinct from old.voided_at))
  or ((v_ins and new.supersedes_invoice_number is not null) or (not v_ins and new.supersedes_invoice_number is distinct from old.supersedes_invoice_number))
  or ((v_ins and new.superseded_by_order_id is not null)    or (not v_ins and new.superseded_by_order_id    is distinct from old.superseded_by_order_id)) then
    if not v_void then
      raise exception 'You may not void an invoice.' using errcode = 'insufficient_privilege';
    end if;
  end if;

  if (v_ins and new.written_off_at is not null) or (not v_ins and new.written_off_at is distinct from old.written_off_at) then
    if not v_writeoff then
      raise exception 'You may not write off an invoice.' using errcode = 'insufficient_privilege';
    end if;
  end if;

  if (v_ins and new.paid_at is not null) or (not v_ins and new.paid_at is distinct from old.paid_at) then
    if not v_money then
      raise exception 'You may not record payment against an invoice.' using errcode = 'insufficient_privilege';
    end if;
  end if;

  if ((v_ins and new.due_date is not null)      or (not v_ins and new.due_date      is distinct from old.due_date))
  or ((v_ins and new.payment_terms is not null) or (not v_ins and new.payment_terms is distinct from old.payment_terms)) then
    -- 🔴 ...or the due date is being derived as the invoice is minted.
    -- finalize_invoice sets invoice_number, posted AND due_date in one
    -- statement, so without this an issuer who is not also a terms-editor gets
    -- past the number and dies on the due date. Deliberately narrow: only
    -- while v_minting. Changing a due date on an invoice that already has a
    -- number is a money decision and still needs its own key.
    if not (v_terms or v_send or v_billing or (v_minting and v_issue)) then
      raise exception 'You may not change an invoice''s terms or due date.' using errcode = 'insufficient_privilege';
    end if;
  end if;

  if (v_ins and coalesce(new.aging_excluded, false)) or (not v_ins and new.aging_excluded is distinct from old.aging_excluded) then
    if not (v_billing or (v_import and v_legacy)) then
      raise exception 'You may not exclude an invoice from ageing.' using errcode = 'insufficient_privilege';
    end if;
  end if;

  if (v_ins and v_state is not null) or (not v_ins and new.invoice_state is distinct from old.invoice_state) then
    if v_state = 'void' then
      if not v_void then
        raise exception 'You may not void an invoice.' using errcode = 'insufficient_privilege';
      end if;
    elsif v_state = 'written_off' then
      if not v_writeoff then
        raise exception 'You may not write off an invoice.' using errcode = 'insufficient_privilege';
      end if;
    elsif v_state in ('draft', 'open') then
      if not v_issue then
        raise exception 'You may not issue an invoice.' using errcode = 'insufficient_privilege';
      end if;
    elsif v_state in ('paid', 'partial', 'overdue') then
      if not v_money then
        raise exception 'You may not re-state an invoice''s balance.' using errcode = 'insufficient_privilege';
      end if;
    elsif v_state is null then
      if not v_void then
        raise exception 'You may not clear an invoice''s state.' using errcode = 'insufficient_privilege';
      end if;
    end if;
  end if;

  if (v_ins and new.payment_status is not null) or (not v_ins and new.payment_status is distinct from old.payment_status) then
    -- The one way past it: resolve_stuck_checkout_charge, having passed every check of its
    -- own, for this order, in this transaction, moving a pending card to one of two answers.
    if v_ins
       or old.payment_status is distinct from 'pending'
       or coalesce(new.payment_status, '') not in ('captured', 'failed')
       or coalesce(current_setting('app.resolve_checkout_charge', true), '') <> new.order_id then
      raise exception 'Payment status is set by the payment provider, not from the app.'
        using errcode = 'insufficient_privilege';
    end if;
  end if;

  -- 🔴 THE AMOUNT A CARD WAS CHARGED IS THE PROVIDER'S FIGURE TOO. Every writer
  -- of payment_amount_cents is a service path -- the shop checkout, the Shopify
  -- stream, the refund webhook -- and none of them carries a JWT. A member
  -- could set it to anything on a sent invoice (S2, 2026-12-09), and the
  -- invoice print, the Send-invoices queue and the AR views read it.
  if (v_ins and new.payment_amount_cents is not null)
     or (not v_ins and new.payment_amount_cents is distinct from old.payment_amount_cents) then
    raise exception 'The amount charged is set by the payment provider, not from the app.'
      using errcode = 'insufficient_privilege';
  end if;

  -- 🔴 CANCELLING A DOCUMENT THE CUSTOMER HAS SEEN IS A MONEY DECISION. A
  -- Canceled order leaves revenue, COGS and the AR views at once. The orders
  -- screen offers the cancel on order.cancel and the void paths carry
  -- invoice.void; over PostgREST neither was asked (S7: a staff login cancelled
  -- a sent invoice). An open order is not a document yet and is not touched.
  if not v_ins
     and new.order_status = 'Canceled'
     and old.order_status is distinct from 'Canceled'
     and old.document_closed_at is not null
     and not (public.auth_has_permission('order.cancel', v_co) or v_void) then
    raise exception 'You may not cancel an order whose invoice has gone out.'
      using errcode = 'insufficient_privilege';
  end if;

  return new;
end;
$function$;

-- ── 6. update_order_aggregates: both re-summers now agree about opening balances ──
CREATE OR REPLACE FUNCTION public.update_order_aggregates()
 RETURNS trigger
 LANGUAGE plpgsql
AS $function$
DECLARE
    target_order_id text;
    v_facility_id text; -- [CHANGED] company_id -> facility_id
BEGIN
    -- 1. Identify Context (Handle Insert/Update vs Delete)
    target_order_id := COALESCE(NEW.order_id, OLD.order_id);
    v_facility_id := COALESCE(NEW.facility_id, OLD.facility_id);

    -- 2. Update Parent Order
    -- We re-sum the details to get the new accurate totals for THIS facility
    UPDATE public.orders
    SET 
        order_total = ( 
             SELECT COALESCE(SUM(total_price), 0) 
             FROM public.order_details 
             WHERE order_id = target_order_id
         ),
        total_weight = ( 
             SELECT COALESCE(SUM(roasted_weight), 0) 
             FROM public.order_details 
             WHERE order_id = target_order_id
         )
    WHERE order_id = target_order_id
      AND facility_id = v_facility_id -- [FIX] Facility Isolation
      -- 🔴 AN OPENING BALANCE HAS NO LINES TO SUM. Its order_total is the
      -- balance itself, and update_order_metrics already leaves it alone; this
      -- trigger did not, so the one line that can reach a closed document --
      -- a late fee -- replaced a 500.00 balance with the 7.50 fee (C1-F1,
      -- 2026-12-09). apply_late_fee now refuses the fee outright as well.
      AND NOT COALESCE(is_opening_balance, false);

    RETURN NULL;
END;
$function$;

-- ── 7. apply_late_fee: not on an opening balance ──
CREATE OR REPLACE FUNCTION public.apply_late_fee(p_order_id text)
 RETURNS numeric
 LANGUAGE plpgsql
AS $function$
declare
  v_order       record;
  v_role        text;
  v_pct         numeric;
  v_paid_cents  bigint;
  v_balance     numeric;
  v_fee         numeric;
  v_product_id  text;
  v_group_id    uuid;
  v_window_days integer;
begin
  select o.order_id, o.company_id, o.facility_id, o.posted, o.invoice_state,
         o.due_date, o.order_date, o.is_opening_balance, o.payment_status,
         (coalesce(o.order_total,0) + coalesce(o.tax_amount,0)) as doc_total
    into v_order
    from public.orders o
   where o.order_id = p_order_id
   for update;
  if not found then raise exception 'order % not found', p_order_id; end if;

  -- 🔴 AN OPENING BALANCE CANNOT TAKE A FEE LINE. Its total is the balance
  -- itself, not a sum of lines, so a fee line has nowhere honest to land: the
  -- aggregate replaced the balance with the fee (C1-F1: 500.00 -> 7.50;
  -- 2026-12-09) and, now that it skips opening balances, would leave a line the
  -- total does not include. Refused, with the reason, until the balance is
  -- stored apart from the total.
  if coalesce(v_order.is_opening_balance, false) then
    raise exception 'late fees cannot be applied to an opening balance (order %) — its total is the balance itself', p_order_id;
  end if;

  -- 🔴 AND NOT ON AN ORDER THE BUYER PAID BY CARD AT CHECKOUT. The AR ledger
  -- never sees a checkout capture, so a numbered card-paid order reads open,
  -- goes overdue on the hourly sweep, and took a fee on money already taken
  -- (c2-03: 9.00 on a paid Shopify order; 2026-12-09).
  if coalesce(v_order.payment_status, '') in ('authorized', 'captured', 'partially_refunded') then
    raise exception 'late fees do not apply to an order paid by card at checkout (order %)', p_order_id;
  end if;

  -- REST-callable, so the permission gate lives here too, not only in the
  -- server action. No auth context (psql, service role) passes — the same
  -- trust every service path already carries.
  if auth.uid() is not null then
    select t.role into v_role
      from public.team t
     where t.auth_user_id = auth.uid()
       and t.company_id = v_order.company_id
       and t.is_active
     limit 1;
    if v_role is null or not exists (
      select 1 from public.role_permissions rp
       where rp.role_id = v_role
         and rp.permission_id = 'ar.late_fee_apply'
         and rp.granted
    ) then
      raise exception 'your role cannot apply late fees';
    end if;
  end if;

  -- Posted + a collectable state are the gates. The legacy-import flag is
  -- deliberately NOT one: an ADOPTED imported invoice (posted by the
  -- adoption script) ages and fees like any other. Un-adopted history is
  -- never posted, so it can never arrive here.
  -- 🔴 NULL-SAFE: `null not in (...)` is unknown, not true, so a posted invoice
  -- with no state slipped past this gate and took a fee (AR-10, 2026-12-09).
  -- The message below already said 'not issued' for exactly that row.
  if not coalesce(v_order.posted, false)
     or coalesce(v_order.invoice_state, '') not in ('open','overdue','partial') then
    raise exception 'late fees apply to open, partial or overdue STRATA invoices only (this one is %)',
      coalesce(v_order.invoice_state, 'not issued');
  end if;
  if v_order.due_date is null or v_order.due_date >= current_date then
    raise exception 'invoice % is not past due', p_order_id;
  end if;

  select late_fee_percent into v_pct
    from public.billing_settings where company_id = v_order.company_id;
  if v_pct is null or v_pct <= 0 then
    raise exception 'no standard late fee is set — add one in Settings first';
  end if;

  -- Once per terms period, enforced where the click can't break it. The
  -- period is the invoice's own net terms (due − issue date), floored at
  -- 7 days so due-on-receipt invoices can never fee daily.
  v_window_days := greatest(coalesce(v_order.due_date - v_order.order_date, 28), 7);
  if exists (
    select 1 from public.order_details od
    join public.products p on p.product_id = od.product_id
    where od.order_id = p_order_id
      and p.product_type = 'ptype_late_fee'
      and od.created_at > now() - (v_window_days || ' days')::interval
  ) then
    raise exception 'a late fee was already added to % within its % day terms period', p_order_id, v_window_days;
  end if;

  -- The balance the fee compounds on: document total (any prior fees
  -- included) minus live payments and credit memos — the recompute's math.
  select coalesce(sum(a.amount_cents),0) into v_paid_cents
    from public.invoice_payment_allocations a
    join public.invoice_payments p on p.payment_id = a.payment_id
   where a.order_id = p_order_id and p.voided_at is null;
  v_paid_cents := v_paid_cents + coalesce((select sum(amount_cents)
    from public.credit_memos where applied_to_order_id = p_order_id and voided_at is null), 0);

  v_balance := v_order.doc_total - (v_paid_cents / 100.0);
  v_fee := round(v_balance * v_pct / 100.0, 2);
  if v_fee <= 0 then
    raise exception 'nothing outstanding on % — no fee to charge', p_order_id;
  end if;

  -- The company's Late fee product, created on first use. Non-sellable by
  -- type, so it exists for these lines and appears in no picker or shop.
  select p.product_id into v_product_id
    from public.products p
   where p.company_id = v_order.company_id
     and p.product_type = 'ptype_late_fee'
     and p.is_active
   limit 1;
  if v_product_id is null then
    v_group_id := gen_random_uuid();
    insert into public.product_groups (group_id, group_name, product_type, company_id, facility_id)
    values (v_group_id, 'Late fee', 'ptype_late_fee', v_order.company_id, v_order.facility_id);
    v_product_id := gen_random_uuid()::text;
    insert into public.products (product_id, product_name, group_id, product_type,
                                 company_id, facility_id, is_active)
    values (v_product_id, 'Late fee', v_group_id, 'ptype_late_fee',
            v_order.company_id, v_order.facility_id, true);
  end if;

  -- The sentinel the guard demands: only THIS function, having passed every
  -- check above, may append to a posted invoice — and only for this order,
  -- only within this transaction. A raw PostgREST insert has no sentinel and
  -- dies in the guard like any other tampering (review P1).
  perform set_config('app.late_fee_append', p_order_id, true);

  -- Money columns are explicit because handle_order_detail_logic deliberately
  -- skips repricing legacy rows — an ADOPTED imported invoice would otherwise
  -- get a fee line with no dollars on it. On native rows the trigger derives
  -- the same values from amount_override; writing both keeps one truth.
  insert into public.order_details (order_detail_id, order_id, product_id,
                                    quantity, amount_override,
                                    unit_price_at_sale, list_price_total,
                                    discount_amount, total_price, item_status)
  values (gen_random_uuid()::text, p_order_id, v_product_id, 1, v_fee,
          v_fee, v_fee, 0, v_fee, 'Delivered');

  perform set_config('app.late_fee_append', '', true);

  return v_fee;
end;
$function$;

-- ── 8. record_list_price_when_missing: a closed line's history is not filled in ──
CREATE OR REPLACE FUNCTION public.record_list_price_when_missing()
 RETURNS trigger
 LANGUAGE plpgsql
AS $function$
begin
  -- 🔴 NOT ON A CLOSED DOCUMENT. This stamp sorts before
  -- zzz_guard_posted_order_detail, so on a closed line whose list price was
  -- never recorded it changed list_price_total underneath a benign edit --
  -- coffee_prep, a note -- and the guard refused the edit for a figure the
  -- operator never touched (P18, 2026-12-09). What was never recorded stays
  -- unrecorded; a new line (a late fee) is still stamped.
  if TG_OP = 'UPDATE' and public.order_document_is_closed(NEW.order_id) then
    return NEW;
  end if;
  if coalesce(NEW.list_price_total, 0) = 0 and coalesce(NEW.total_price, 0) <> 0 then
    NEW.list_price_total := coalesce(
      NEW.amount_override,
      nullif(coalesce(NEW.quantity, 0) * coalesce(NEW.unit_price_at_sale, 0), 0),
      -- Last resort: the line's own total. True by definition when nothing has
      -- discounted it, and always better than the NULL that nulls the line the
      -- first time somebody applies an order discount.
      NEW.total_price);
  end if;
  return NEW;
end; $function$;

-- ── 9. handle_order_detail_logic: a closed line's unit comes from its own money ──
CREATE OR REPLACE FUNCTION public.handle_order_detail_logic()
 RETURNS trigger
 LANGUAGE plpgsql
AS $function$
DECLARE
    v_company_id      text;
    v_facility_id     text;
    v_product_weight  numeric;
    v_product_price   numeric;
    v_recipe_id       text;
    v_cogs            numeric;
    v_is_legacy       boolean;
    v_reduces         boolean;
    v_reprice         boolean;
    v_disc_rule       text;
    v_disc_kind       text;
    v_disc_value      numeric;
BEGIN
    SELECT order_date, customer_id, company_id, facility_id, COALESCE(is_legacy_import, false)
    INTO   NEW.order_date, NEW.customer_id, v_company_id, v_facility_id, v_is_legacy
    FROM   orders
    WHERE  order_id = NEW.order_id;

    NEW.company_id  := v_company_id;
    NEW.facility_id := v_facility_id;

    IF NOT v_is_legacy
       AND (TG_OP = 'INSERT'
            OR NEW.quantity        IS DISTINCT FROM OLD.quantity
            OR NEW.product_id      IS DISTINCT FROM OLD.product_id
            OR NEW.amount_override IS DISTINCT FROM OLD.amount_override
            OR NEW.discount_kind   IS DISTINCT FROM OLD.discount_kind
            OR NEW.discount_value  IS DISTINCT FROM OLD.discount_value)
    THEN
        SELECT p.weight_lbs,
               p.price,
               p.recipe_id,
               COALESCE(p.total_unit_cogs, 0),
               COALESCE(pt.reduces_total, false)
        INTO   v_product_weight, v_product_price, v_recipe_id, v_cogs, v_reduces
        FROM   products p
        LEFT   JOIN public.product_type pt ON pt.product_type_id = p.product_type
        WHERE  p.product_id = NEW.product_id
          AND  p.company_id = v_company_id;

        -- 🔴 A CLOSED DOCUMENT HAS NO "MISSING SNAPSHOT" TO FILL FROM TODAY'S
        -- CATALOGUE. A line stamped before unit_price_at_sale existed carries
        -- NULL there, and the reprice below priced its short at today's price
        -- (11f: 9 of a line billed at 18.00 became 225.00, not 162.00;
        -- 2026-12-09). On a closed document the unit is what the customer was
        -- billed: the stored list total over the stored count, or the net
        -- total where no list total was ever recorded.
        -- zzz_guard_posted_order_detail holds the short to exactly this figure.
        IF TG_OP = 'UPDATE'
           AND NEW.unit_price_at_sale IS NULL
           AND NEW.product_id IS NOT DISTINCT FROM OLD.product_id
           AND COALESCE(OLD.quantity, 0) > 0
           AND public.order_document_is_closed(NEW.order_id) THEN
            NEW.unit_price_at_sale := COALESCE(OLD.list_price_total, OLD.total_price, 0) / NULLIF(OLD.quantity, 0);
        END IF;

        -- Repricing happens on a first pricing only: a new line, a changed
        -- product, or a missing snapshot. Otherwise the line keeps the unit
        -- price the customer was quoted.
        v_reprice := TG_OP = 'INSERT'
                     OR NEW.product_id IS DISTINCT FROM OLD.product_id
                     OR NEW.unit_price_at_sale IS NULL;

        -- ── THE LIST UNIT, the one number everything derives from ────────
        -- Written ONLY here, from the catalogue, an override, or kept —
        -- never from anything the discount arithmetic produced.
        IF NEW.amount_override IS NOT NULL THEN
            -- An override is a LINE total; per-unit it is override/qty. On a
            -- discount-type product it is forced negative: typing "50" on a
            -- Sales Discount line means fifty dollars off.
            NEW.unit_price_at_sale := CASE
                WHEN COALESCE(NEW.quantity, 0) = 0 THEN NULL
                WHEN COALESCE(v_reduces, false) THEN -abs(NEW.amount_override) / NEW.quantity
                ELSE NEW.amount_override / NEW.quantity
            END;
        ELSIF v_reprice THEN
            NEW.unit_price_at_sale := CASE
                WHEN COALESCE(v_reduces, false) THEN -abs(COALESCE(v_product_price, 0))
                ELSE v_product_price
            END;
        END IF;
        -- else: keep NEW.unit_price_at_sale exactly as it was.

        -- ── THE STANDING DISCOUNT: on INSERT, and on the clear ───────────
        -- Not when the operator typed an exact amount: an override means that
        -- amount, and stamping a rule on top double-subtracts. On UPDATE the
        -- rule re-resolves ONLY at the moment a discount is cleared (OLD had
        -- one, NEW has none) — the UI's "Clear — back to their rate" — never
        -- on a plain quantity edit of a never-discounted line.
        IF NEW.discount_kind IS NULL AND NEW.amount_override IS NULL
           AND (TG_OP = 'INSERT' OR OLD.discount_kind IS NOT NULL) THEN
            SELECT d.customer_discount_id, d.kind, d.value
              INTO v_disc_rule, v_disc_kind, v_disc_value
              FROM public.resolve_customer_discount(NEW.customer_id, NEW.product_id, NEW.order_date) d;
            IF v_disc_kind IS NOT NULL THEN
                NEW.discount_kind    := v_disc_kind;
                NEW.discount_value   := v_disc_value;
                NEW.discount_rule_id := v_disc_rule;
                NEW.discount_source  := 'customer_rule';
            ELSE
                NEW.discount_rule_id := NULL;
                NEW.discount_source  := NULL;
            END IF;
        END IF;

        -- ── LIST, DISCOUNT, NET — derived forward, never backward ────────
        NEW.list_price_total := CASE
            WHEN NEW.amount_override IS NOT NULL THEN
                CASE WHEN COALESCE(v_reduces, false)
                     THEN -abs(NEW.amount_override)
                     ELSE NEW.amount_override END
            ELSE COALESCE(NEW.quantity, 0) * COALESCE(NEW.unit_price_at_sale, 0)
        END;

        -- The gate is KIND-AWARE. `value > 0` means "no discount" for a
        -- percent or an amount, but a 'price' of 0.00 means the customer gets
        -- it FREE -- and the old shared gate would have skipped the block and
        -- charged them full list.
        IF NEW.discount_kind IS NOT NULL
           AND (NEW.discount_kind = 'price' OR COALESCE(NEW.discount_value, 0) > 0) THEN
            NEW.discount_amount := CASE
                WHEN NEW.discount_kind = 'percent'
                    THEN round(abs(NEW.list_price_total) * NEW.discount_value / 100.0, 2)
                -- 'price' is what the customer PAYS, per unit. The discount is
                -- whatever is left over, which is why the rule survives a list
                -- price change: list 11.75 -> 2.75 off; list rises to 12.50 ->
                -- 3.50 off; they pay 9.00 either way.
                WHEN NEW.discount_kind = 'price'
                    THEN greatest(0, round(abs(NEW.list_price_total)
                                           - (NEW.discount_value * COALESCE(NEW.quantity, 0)), 2))
                -- An ALLOCATED share is a LINE figure, not a unit price.
                -- apply_order_discount divides an order-level discount across
                -- the lines and writes each line's share here; multiplying it
                -- by the quantity again is the bug this arm exists to stop.
                WHEN NEW.discount_source = 'order_allocated'
                    THEN least(NEW.discount_value, abs(NEW.list_price_total))
                -- 'amount' is PER UNIT, on the owner's instruction: "it should
                -- be a unit discount, not line". It used to be compared
                -- straight against the line total, so "$2 off" gave $2 off
                -- whether you bought one bag or fifty. Safe to change: there
                -- is not one discounted line anywhere in the database.
                ELSE least(NEW.discount_value * COALESCE(NEW.quantity, 0), abs(NEW.list_price_total))
            END;
        ELSE
            NEW.discount_amount := 0;
        END IF;

        NEW.total_price := NEW.list_price_total
                           - (sign(COALESCE(NEW.list_price_total, 0)) * COALESCE(NEW.discount_amount, 0));

        NEW.roasted_weight    := COALESCE(NEW.quantity, 0) * COALESCE(v_product_weight, 0);
        -- 🔴 A SHORT MUST NOT RESTATE WHAT THE COFFEE COST US. v_cogs is
        -- products.total_unit_cogs read a moment ago -- TODAY's cost. On a
        -- new line or a changed product that is right: that IS the snapshot.
        -- But re-stamping it because the quantity moved silently restates the
        -- margin on a closed sale at today's green price, which is what
        -- customer_profitability reads. The guard above already refuses a
        -- quantity edit on a closed document for every reason except a short,
        -- so until now this line could not be reached that way.
        --
        -- On a short, scale the snapshot the line already carries: the cost
        -- of nine of the same thing, at the cost it was booked at. The
        -- closed-document test sits LAST so it is only asked on the rare
        -- lower-quantity update, not on every insert.
        NEW.unit_cost_at_sale := CASE
            WHEN TG_OP = 'UPDATE'
             AND NEW.product_id IS NOT DISTINCT FROM OLD.product_id
             AND COALESCE(OLD.quantity, 0) > 0
             AND COALESCE(NEW.quantity, 0) < COALESCE(OLD.quantity, 0)
             AND OLD.unit_cost_at_sale IS NOT NULL
             AND public.order_document_is_closed(NEW.order_id)
            THEN round(OLD.unit_cost_at_sale
                       * (COALESCE(NEW.quantity, 0)::numeric / OLD.quantity::numeric), 2)
            ELSE COALESCE(NEW.quantity, 0) * v_cogs
        END;

        IF NEW.recipe_id IS NULL THEN
            NEW.recipe_id := v_recipe_id;
        END IF;
    END IF;

    IF NEW.product_id IS NOT NULL AND COALESCE(NEW.roasted_weight, 0) = 0 THEN
        SELECT p.weight_lbs INTO v_product_weight
        FROM   products p
        WHERE  p.product_id = NEW.product_id
          AND  p.company_id = v_company_id;

        IF COALESCE(v_product_weight, 0) > 0 THEN
            NEW.roasted_weight := COALESCE(NEW.quantity, 0) * v_product_weight;
        END IF;
    END IF;

    RETURN NEW;
END;
$function$;

-- ── 10. guard_credit_memo_valid: the target is this company's invoice ──
CREATE OR REPLACE FUNCTION public.guard_credit_memo_valid()
 RETURNS trigger
 LANGUAGE plpgsql
AS $function$
DECLARE
  v_ord_cust text; v_posted boolean; v_state text; v_mode text;
  v_ord_total_cents bigint; v_other_credits bigint; v_payments bigint;
  v_closed date;
BEGIN
  -- ── UPDATE: the ONLY legal update is a void ──────────────────────────────
  -- A posted negative document is corrected by void-and-reissue, never edited: the
  -- number is gap-free and already on a customer's statement. Returning early also
  -- fixes a real deadlock in the old guard, which re-ran the full validity check on
  -- UPDATE — so voiding a credit memo whose invoice had since been voided would
  -- RAISE, making the bad memo permanently unremovable.
  IF TG_OP = 'UPDATE' THEN
    IF OLD.voided_at IS NULL AND NEW.voided_at IS NOT NULL
       AND NEW.credit_memo_id     IS NOT DISTINCT FROM OLD.credit_memo_id
       AND NEW.company_id         IS NOT DISTINCT FROM OLD.company_id
       AND NEW.customer_id        IS NOT DISTINCT FROM OLD.customer_id
       AND NEW.credit_memo_number IS NOT DISTINCT FROM OLD.credit_memo_number
       AND NEW.amount_cents       IS NOT DISTINCT FROM OLD.amount_cents
       AND NEW.applied_to_order_id IS NOT DISTINCT FROM OLD.applied_to_order_id
       AND NEW.credit_date        IS NOT DISTINCT FROM OLD.credit_date
    THEN
      RETURN NEW;   -- a void, and nothing else
    END IF;
    RAISE EXCEPTION 'a credit memo cannot be edited once issued — void it and issue a new one';
  END IF;

  SELECT invoice_of_record INTO v_mode FROM public.billing_settings WHERE company_id = NEW.company_id;
  IF COALESCE(v_mode,'quickbooks') <> 'strata' THEN
    RAISE EXCEPTION 'company % is not in STRATA billing mode', NEW.company_id;
  END IF;

  -- ── Must be applied to an invoice ────────────────────────────────────────
  -- An unapplied credit memo is storable but invisible: invoice_ar_balances only
  -- joins credits WHERE applied_to_order_id IS NOT NULL, nothing else reads the
  -- table, and there is no customer credit balance anywhere. It would burn a
  -- gap-free number and vanish. Lift this when credit_memo_applications + a customer
  -- credit balance land (plan 1.4b) — not before.
  IF NEW.applied_to_order_id IS NULL THEN
    RAISE EXCEPTION 'a credit memo must be applied to an invoice';
  END IF;

  -- 🔴 THE TARGET IS THIS COMPANY'S INVOICE. Read by id alone, a member of two
  -- companies holding invoice.void in one credited the OTHER's posted invoice
  -- from the first's gap-free numbering (AR-14, 2026-12-09); the missing row
  -- now falls to the 'not a posted STRATA invoice' refusal below, the same way
  -- guard_allocation_not_overapplied already scopes a payment.
  SELECT o.customer_id, o.posted, o.invoice_state,
         round((COALESCE(o.order_total,0) + COALESCE(o.tax_amount,0)) * 100)::bigint
    INTO v_ord_cust, v_posted, v_state, v_ord_total_cents
    FROM public.orders o WHERE o.order_id = NEW.applied_to_order_id
                           AND o.company_id = NEW.company_id
    FOR UPDATE;   -- serialize concurrent credits against the same invoice

  -- 'written_off' added: crediting an invoice already written off to bad debt
  -- double-counts the loss. guard_allocation_not_overapplied already refuses it for
  -- payments; the credit guard did not.
  IF NOT COALESCE(v_posted,false) OR v_state IS NULL OR v_state IN ('void','draft','written_off') THEN
    RAISE EXCEPTION 'credit memo target order % is not a posted STRATA invoice', NEW.applied_to_order_id;
  END IF;
  IF NEW.customer_id IS NOT NULL AND v_ord_cust IS DISTINCT FROM NEW.customer_id THEN
    RAISE EXCEPTION 'credit memo customer mismatch on order %', NEW.applied_to_order_id;
  END IF;

  -- ── Period close ─────────────────────────────────────────────────────────
  SELECT books_closed_through INTO v_closed FROM public.companies WHERE company_id = NEW.company_id;
  IF v_closed IS NOT NULL AND NEW.credit_date <= v_closed THEN
    RAISE EXCEPTION 'the books are closed through % — a credit dated % cannot be posted', v_closed, NEW.credit_date;
  END IF;

  -- ── THE CEILING ──────────────────────────────────────────────────────────
  -- Payments + other live credits + this one may not exceed the invoice total. Uses
  -- the TAX-AWARE total, matching invoice_ar_balances and recompute_invoice_ar_state
  -- (both made tax-aware in 20260706000004); a ceiling on order_total alone would
  -- under-cap by exactly the tax and reject legitimate full credits.
  SELECT COALESCE(SUM(a.amount_cents),0) INTO v_payments
    FROM public.invoice_payment_allocations a
    JOIN public.invoice_payments p ON p.payment_id = a.payment_id AND p.voided_at IS NULL
   WHERE a.order_id = NEW.applied_to_order_id;

  SELECT COALESCE(SUM(cm.amount_cents),0) INTO v_other_credits
    FROM public.credit_memos cm
   WHERE cm.applied_to_order_id = NEW.applied_to_order_id
     AND cm.voided_at IS NULL
     AND cm.credit_memo_id <> NEW.credit_memo_id;

  IF v_payments + v_other_credits + NEW.amount_cents > v_ord_total_cents THEN
    RAISE EXCEPTION 'credit of % would exceed what is still owed on this invoice (total %, already settled %)',
      (NEW.amount_cents/100.0)::numeric(12,2),
      (v_ord_total_cents/100.0)::numeric(12,2),
      ((v_payments + v_other_credits)/100.0)::numeric(12,2);
  END IF;

  RETURN NEW;
END;
$function$;

-- ── 11. a credit memo is voided, never deleted ──────────────────────────────
CREATE OR REPLACE FUNCTION public.guard_credit_memo_not_deleted()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  -- A credit memo is a numbered document on a customer's statement. It is
  -- voided, never deleted: trg_guard_credit_memo makes the void the only legal
  -- UPDATE, but it never heard a DELETE, and the RLS delete policy admits every
  -- holder of invoice.void -- so one DELETE put 50.00 back on a settled balance
  -- with no record that it had ever been credited (11d, 2026-12-09). A service
  -- path (no JWT) keeps the delete, for the same repair-and-seed reasons the
  -- other guards give it.
  if auth.uid() is not null then
    raise exception 'credit memo % cannot be deleted — void it instead', OLD.credit_memo_id;
  end if;
  return OLD;
end;
$function$;

DROP TRIGGER IF EXISTS trg_guard_credit_memo_delete ON public.credit_memos;
CREATE TRIGGER trg_guard_credit_memo_delete
  BEFORE DELETE ON public.credit_memos
  FOR EACH ROW EXECUTE FUNCTION public.guard_credit_memo_not_deleted();

-- ── verify: every body above landed (a CREATE OR REPLACE that did not would leave the old text) ──
do $$
declare
  v_missing text := '';
  v_marker  text;
  v_fn      text;
begin
  for v_fn, v_marker in values
      ('public.guard_posted_order_immutable',        'A CLOSED DOCUMENT CANNOT BE DELETED EITHER'),
      ('public.guard_posted_order_detail_immutable', 'AND ONLY FOR THE IMPORTER'),
      ('public.order_figures_are_final',             'payment_amount_cents'),
      ('public.propagate_price_log_to_orders',       'THE SAME MONEY TERMS'),
      ('public.guard_order_invoice_columns',         'THE AMOUNT A CARD WAS CHARGED'),
      ('public.update_order_aggregates',             'is_opening_balance'),
      ('public.apply_late_fee',                      'AN OPENING BALANCE CANNOT TAKE A FEE LINE'),
      ('public.record_list_price_when_missing',      'NOT ON A CLOSED DOCUMENT'),
      ('public.handle_order_detail_logic',           'HAS NO "MISSING SNAPSHOT"'),
      ('public.guard_credit_memo_valid',             'THE TARGET IS THIS COMPANY''S INVOICE')
  loop
    if position(v_marker in pg_get_functiondef(v_fn::regproc)) = 0 then
      v_missing := v_missing || v_fn || '; ';
    end if;
  end loop;
  if not exists (select 1 from pg_trigger
                  where tgrelid = 'public.credit_memos'::regclass
                    and tgname = 'trg_guard_credit_memo_delete'
                    and not tgisinternal) then
    v_missing := v_missing || 'trg_guard_credit_memo_delete; ';
  end if;
  if v_missing <> '' then
    raise exception 'money guards did not land: %', v_missing;
  end if;
end $$;
