-- Card details already stored in payment replies are cleared, and the database
-- clears them from every reply stored from now on.
--
-- ── What was true, measured on production 2026-12-15 (read-only) ──────────
--
-- The card number and security code are typed into Activity Pay's own field
-- and never reach STRATA. But every charge reply STRATA kept was Activity Pay's
-- WHOLE reply, and so was every payment notice:
--
--   payment_transactions.raw_response     154 of 154 rows (2026-06-11..12-16,
--                                          2 companies, 153 real cards, 1 test)
--   payment_webhook_events.payload         154 of 289 rows (the 135 others are
--                                          settlement notices, no card in them)
--
-- Each of those holds, under data.response_body.card, first_six and
-- masked_card ("411111******1111") and the expiry (153 of 154 charge replies;
-- the 180-day prune already took the June one); under data.billing_address
-- and data.shipping_address the cardholder's name, street, email and phone;
-- and on 79 rows data.risk.billing_address_lat_long, the billing address as
-- map coordinates.
--
-- No full card number and no security code, anywhere: a sweep of every text
-- and json column in public found card shapes only in these two columns. Its
-- 17 full-number-shaped strings are Activity Pay's 15-digit
-- processor_transaction_id (15 of 17 fail the card-number checksum). The 3-D
-- Secure cavv/xid columns are empty on all 160 rows. Every one of the 289
-- notices passed its signature check, so payment_webhook_events.processing_error
-- holds no raw delivery body today.
--
-- ── The rule ──────────────────────────────────────────────────────────────
--
-- public.without_card_data is the app's withoutCardData
-- (strata-app lib/payments/cardDataForStorage.ts), which cuts every reply from
-- the release that carries it. Inside a card or bank block (card, cards,
-- updated_card, ach) only the brand, the last four and the outcome are kept,
-- by name. Inside an address block nothing is kept. The card and expiry
-- fields, and billing_address_lat_long, go by name wherever they are. Under a
-- key whose plain value would go, everything goes, so an expiry sent as
-- {month, year} or a first six sent as ["411111"] goes like a string would. A
-- plain value inside an array stays only where nothing around it is card or
-- cardholder data. A value that goes becomes a marker and its key stays, so the
-- next person reading a reply can still see what Activity Pay sent; a null or
-- '' stays as it was. Deeper than 24 levels nothing is kept. Not card details,
-- and kept: the buyer's email_address and ip_address at the top of a reply.
--
-- public.webhook_error_without_card_data does for processing_error what the
-- app's mayCarryCardData does: a raw delivery body kept there after a failed
-- signature check is withheld when it names a card or cardholder field.
--
-- ── Why a trigger as well as the one clearing ─────────────────────────────
--
-- The app cuts before it stores, but only once the release carrying that code
-- is promoted. The triggers cover the rows the old code writes between this
-- migration and that promote (raw_response, payload, and the raw body the old
-- webhook writes to processing_error), and any path written later that stores
-- a reply without cutting it. The rule lives in two places; if they ever
-- differ, the stored copy is the stricter of the two, because each clears what
-- it lists. The trigger functions are SECURITY DEFINER because some writers of
-- payment_transactions run as the signed-in staff member (terminal, refunds),
-- who has no EXECUTE on the rule: an invoker trigger would make their charge
-- fail to record. Their search_path is pg_catalog, pg_temp, so a caller's
-- temporary type cannot stand in for jsonb or text.
--
-- The rule builds each object with one jsonb_object_agg, so its cost grows
-- with the size of the reply, not its square: the webhook endpoint takes a
-- notice of up to 64 KiB from anyone.
--
-- ── What it does not touch ───────────────────────────────────────────────
--
-- No amount, status, order link, refund or invoice balance: each is its own
-- column. What reads these columns, and what it reads:
--   app  receiptCard (the buyer's receipt) and stuckCharges, through
--        cardLabelFromCharge: card_type, last_four. stuckCharges, the terminal's
--        stuck-charge actions and afterShopOrdersPlaced: the amount authorised.
--   db   unplaced_gateway_approvals: payload data.amount, amount_authorized,
--        amount_captured, response, type. prune_append_only_tables: #- the
--        card expiry after 180 days, which now strips the marker instead, once
--        per row.
-- All of those are kept. payment_transactions.updated_at moves to now() on the
-- rows cleared (trg_payment_txn_updated_at sets it on every update); nothing
-- reads it. Supabase's own backups keep the old copies until they age out.
--
-- ── Proof ─────────────────────────────────────────────────────────────────
--
-- Before any table is locked, the rule is run on a reply that carries every
-- name it lists where removing that name would change the result, and the
-- whole result must equal the one the app's rule gives (computed from
-- cardDataForStorage.ts and pasted here). Then both tables are locked, counted,
-- cleared and checked: no stored row is one the rules would still change; the
-- brand and last four of every row, by value, and the number of rows and
-- replies, are what they were; the triggers fire BEFORE INSERT and on UPDATE of
-- exactly these columns, and the insert path cuts (shown on probe tables that
-- carry the same trigger functions, so an empty database proves it too); no
-- function here is callable by anon or authenticated.

begin;
set local lock_timeout = '5s';

-- ── The rules ─────────────────────────────────────────────────────────────

create function public.without_card_data(p_doc jsonb, p_mode text default 'open', p_depth integer default 0)
returns jsonb
language plpgsql
immutable
set search_path = pg_catalog, pg_temp
as $fn$
declare
  c_marker constant jsonb := to_jsonb('<card data removed before storage>'::text);
begin
  if p_doc is null then
    return null;
  end if;
  -- Deeper than any reply the gateway sends: nothing is kept.
  if p_depth > 24 then
    return case when jsonb_typeof(p_doc) = 'null' or p_doc = '""'::jsonb then p_doc else c_marker end;
  end if;
  if jsonb_typeof(p_doc) = 'array' then
    return coalesce(
      (select jsonb_agg(public.without_card_data(a.e, p_mode, p_depth + 1) order by a.i)
         from jsonb_array_elements(p_doc) with ordinality as a(e, i)),
      '[]'::jsonb);
  end if;
  if jsonb_typeof(p_doc) <> 'object' then
    -- A plain value reached through an array has no key of its own: it stays
    -- only where nothing around it is card or cardholder data.
    return case when p_mode = 'open' or jsonb_typeof(p_doc) = 'null' or p_doc = '""'::jsonb then p_doc else c_marker end;
  end if;

  return coalesce((
    select jsonb_object_agg(j.key,
             case
               when jsonb_typeof(j.value) in ('object', 'array') then
                 public.without_card_data(j.value,
                   case when not b.is_block and c.clears then 'cleared' else m.child end,
                   p_depth + 1)
               when c.clears and not (jsonb_typeof(j.value) = 'null' or j.value = '""'::jsonb) then c_marker
               else j.value
             end)
      from jsonb_each(p_doc) as j
      cross join lateral (select
        case
          when p_mode <> 'open' then p_mode
          when j.key in ('billing_address', 'shipping_address', 'default_billing_address',
                         'default_shipping_address', 'addresses') then 'person'
          when j.key in ('card', 'cards', 'updated_card', 'ach') then 'payment'
          else 'open'
        end as child) as m
      cross join lateral (select j.key in ('card', 'cards', 'updated_card', 'ach',
                                           'billing_address', 'shipping_address', 'default_billing_address',
                                           'default_shipping_address', 'addresses') as is_block) as b
      cross join lateral (select
           j.key in ('first_six', 'masked_card', 'masked_number', 'card_number',
                     'account_number', 'masked_account_number', 'routing_number',
                     'expiration_date', 'exp_date', 'expiry', 'expiry_date',
                     'exp_month', 'exp_year', 'expiration_month', 'expiration_year',
                     'cvc', 'cvv', 'cvv2',
                     'billing_address_lat_long')
        or m.child in ('person', 'cleared')
        or (m.child = 'payment' and j.key not in (
              'card_type', 'last_four',
              'response', 'response_code', 'auth_code',
              'processor_response_code', 'processor_response_text', 'processor_type',
              'avs_response_code', 'cvv_response_code',
              'amount_authorized', 'amount_captured',
              'sec_code', 'account_type',
              'created_at', 'updated_at')) as clears) as c
  ), '{}'::jsonb);
end
$fn$;

comment on function public.without_card_data(jsonb, text, integer) is
  'A gateway reply as it may be stored: every card and cardholder field but the brand and last four replaced by a marker, the key kept. Same rule as the app''s withoutCardData (lib/payments/cardDataForStorage.ts); change one, change the other. Applied by the triggers on payment_transactions.raw_response and payment_webhook_events.payload.';

create function public.webhook_error_without_card_data(p_error text)
returns text
language plpgsql
immutable
set search_path = pg_catalog, pg_temp
as $fn$
declare
  v_err jsonb;
begin
  -- Only a JSON object carrying a raw body, and only a body that names a card or
  -- cardholder field (the app's mayCarryCardData), is changed.
  if p_error is null or left(ltrim(p_error), 1) <> '{' or position('raw' in p_error) = 0 then
    return p_error;
  end if;
  begin
    v_err := p_error::jsonb;
  exception when others then
    return p_error;
  end;
  -- "is distinct from" and coalesce, never a bare <>: an error that has no raw
  -- key (one already withheld, say) must come back unchanged, not as NULL.
  if jsonb_typeof(v_err) is distinct from 'object' or jsonb_typeof(v_err -> 'raw') is distinct from 'string'
     or not coalesce((v_err ->> 'raw') ~ ('"(first_six|masked_card|masked_number|card_number|account_number|masked_account_number|routing_number|'
                              || 'expiration_date|exp_date|expiry|expiry_date|exp_month|exp_year|expiration_month|expiration_year|cvc|cvv|cvv2|'
                              || 'billing_address_lat_long|card|cards|updated_card|ach|billing_address|shipping_address|'
                              || 'default_billing_address|default_shipping_address|addresses)"\s*:'), false) then
    return p_error;
  end if;
  return ((v_err - 'raw') || jsonb_build_object(
    'raw_bytes', octet_length(v_err ->> 'raw'),
    'raw_withheld', 'the body names card or cardholder fields'))::text;
end
$fn$;

comment on function public.webhook_error_without_card_data(text) is
  'payment_webhook_events.processing_error as it may be stored: a raw delivery body that names a card or cardholder field is withheld, as the app''s mayCarryCardData decides. raw_bytes is the length of the part the old code kept (its first 8192 characters), not of the whole delivery. Applied by trg_payload_without_card_data.';

revoke all on function public.without_card_data(jsonb, text, integer) from public, anon, authenticated;
revoke all on function public.webhook_error_without_card_data(text) from public, anon, authenticated;

-- ── The rules, checked before any table is locked ─────────────────────────

do $rule$
declare
  v_in       jsonb := $json${"__correlation_id": "corr-1", "ach": {"account_number": "000123", "account_type": "checking", "bank_name": "First", "sec_code": "WEB"}, "addresses": [{"first_name": "Sam"}, "2 Side St"], "billing_address": {"fax": null, "first_name": "Pat", "phone": "", "street": ["1 Main St"]}, "card": {"account_type": "k-account_type", "already": "<card data removed before storage>", "amount_authorized": "k-amount_authorized", "amount_captured": "k-amount_captured", "auth_code": "k-auth_code", "avs_response_code": "k-avs_response_code", "bin_digits": ["411111"], "bin_type": "credit", "blank": "", "card_type": "k-card_type", "created_at": "k-created_at", "cvv_response_code": "k-cvv_response_code", "extra": {"card_type": "visa", "n": 1}, "last_four": "k-last_four", "no": false, "nothing": null, "processor_response_code": "k-processor_response_code", "processor_response_text": "k-processor_response_text", "processor_type": "k-processor_type", "response": "k-response", "response_code": "k-response_code", "sec_code": "k-sec_code", "updated_at": "k-updated_at", "zero": 0}, "cards": [{"card_type": "visa", "first_six": "411111", "last_four": "1111"}, "411111******1111"], "data": {"amount": 1250, "email_address": "buyer@example.com", "expiration_date": {"month": "12", "year": "28"}, "features": ["a", "b"], "first_six": ["411111"], "risk": {"billing_address_lat_long": {"lat": 21.3, "lng": -157.8}, "reasons": [{"code": "AVS_PARTIAL", "points": 5}], "risk_score": 12}}, "deep": {"d": {"d": {"d": {"d": {"d": {"d": {"d": {"d": {"d": {"d": {"d": {"d": {"d": {"d": {"d": {"d": {"d": {"d": {"d": {"d": {"d": {"d": {"d": {"d": {"d": {"d": {"bottom": "kept until too deep"}}}}}}}}}}}}}}}}}}}}}}}}}}}, "default_billing_address": {"first_name": "Kim"}, "default_shipping_address": {"first_name": "Ash"}, "flat": {"account_number": "v-account_number", "billing_address_lat_long": "21.3,-157.8", "card_number": "v-card_number", "cvc": "v-cvc", "cvv": "v-cvv", "cvv2": "v-cvv2", "exp_date": "v-exp_date", "exp_month": "v-exp_month", "exp_year": "v-exp_year", "expiration_date": "v-expiration_date", "expiration_month": "v-expiration_month", "expiration_year": "v-expiration_year", "expiry": "v-expiry", "expiry_date": "v-expiry_date", "first_six": "v-first_six", "kept_here": "yes", "masked_account_number": "v-masked_account_number", "masked_card": "v-masked_card", "masked_number": "v-masked_number", "routing_number": "v-routing_number"}, "shipping_address": {"first_name": "Lee"}, "status": "success", "updated_card": {"last_four": "4242", "new_field": "x"}}$json$::jsonb;
  v_expected jsonb := $json${"__correlation_id": "corr-1", "ach": {"account_number": "<card data removed before storage>", "account_type": "checking", "bank_name": "<card data removed before storage>", "sec_code": "WEB"}, "addresses": [{"first_name": "<card data removed before storage>"}, "<card data removed before storage>"], "billing_address": {"fax": null, "first_name": "<card data removed before storage>", "phone": "", "street": ["<card data removed before storage>"]}, "card": {"account_type": "k-account_type", "already": "<card data removed before storage>", "amount_authorized": "k-amount_authorized", "amount_captured": "k-amount_captured", "auth_code": "k-auth_code", "avs_response_code": "k-avs_response_code", "bin_digits": ["<card data removed before storage>"], "bin_type": "<card data removed before storage>", "blank": "", "card_type": "k-card_type", "created_at": "k-created_at", "cvv_response_code": "k-cvv_response_code", "extra": {"card_type": "<card data removed before storage>", "n": "<card data removed before storage>"}, "last_four": "k-last_four", "no": "<card data removed before storage>", "nothing": null, "processor_response_code": "k-processor_response_code", "processor_response_text": "k-processor_response_text", "processor_type": "k-processor_type", "response": "k-response", "response_code": "k-response_code", "sec_code": "k-sec_code", "updated_at": "k-updated_at", "zero": "<card data removed before storage>"}, "cards": [{"card_type": "visa", "first_six": "<card data removed before storage>", "last_four": "1111"}, "<card data removed before storage>"], "data": {"amount": 1250, "email_address": "buyer@example.com", "expiration_date": {"month": "<card data removed before storage>", "year": "<card data removed before storage>"}, "features": ["a", "b"], "first_six": ["<card data removed before storage>"], "risk": {"billing_address_lat_long": {"lat": "<card data removed before storage>", "lng": "<card data removed before storage>"}, "reasons": [{"code": "AVS_PARTIAL", "points": 5}], "risk_score": 12}}, "deep": {"d": {"d": {"d": {"d": {"d": {"d": {"d": {"d": {"d": {"d": {"d": {"d": {"d": {"d": {"d": {"d": {"d": {"d": {"d": {"d": {"d": {"d": {"d": {"d": "<card data removed before storage>"}}}}}}}}}}}}}}}}}}}}}}}}, "default_billing_address": {"first_name": "<card data removed before storage>"}, "default_shipping_address": {"first_name": "<card data removed before storage>"}, "flat": {"account_number": "<card data removed before storage>", "billing_address_lat_long": "<card data removed before storage>", "card_number": "<card data removed before storage>", "cvc": "<card data removed before storage>", "cvv": "<card data removed before storage>", "cvv2": "<card data removed before storage>", "exp_date": "<card data removed before storage>", "exp_month": "<card data removed before storage>", "exp_year": "<card data removed before storage>", "expiration_date": "<card data removed before storage>", "expiration_month": "<card data removed before storage>", "expiration_year": "<card data removed before storage>", "expiry": "<card data removed before storage>", "expiry_date": "<card data removed before storage>", "first_six": "<card data removed before storage>", "kept_here": "yes", "masked_account_number": "<card data removed before storage>", "masked_card": "<card data removed before storage>", "masked_number": "<card data removed before storage>", "routing_number": "<card data removed before storage>"}, "shipping_address": {"first_name": "<card data removed before storage>"}, "status": "success", "updated_card": {"last_four": "4242", "new_field": "<card data removed before storage>"}}$json$::jsonb;
  v_out      jsonb;
  v_diff     text;
  v_err      text;
begin
  v_out := public.without_card_data(v_in);
  if v_out is distinct from v_expected then
    with recursive leaves(side, path, v) as (
      select 'got', '$', v_out union all select 'want', '$', v_expected
      union all
      select l.side, l.path || e.k, e.val
        from leaves l cross join lateral (
          select '.' || key as k, value as val from jsonb_each(case when jsonb_typeof(l.v) = 'object' then l.v else '{}'::jsonb end)
          union all
          select '[' || (i - 1) || ']', value from jsonb_array_elements(case when jsonb_typeof(l.v) = 'array' then l.v else '[]'::jsonb end) with ordinality as a(value, i)
        ) e
    ), scalars as (
      select side, path, v from leaves where jsonb_typeof(v) not in ('object', 'array')
    )
    select string_agg(path, ', ' order by path) into v_diff from (
      select path from (select path, v from scalars where side = 'got' except select path, v from scalars where side = 'want') x
      union
      select path from (select path, v from scalars where side = 'want' except select path, v from scalars where side = 'got') y
      limit 12) d;
    raise exception 'without_card_data does not give what the app''s rule gives, at: %', coalesce(v_diff, '(the shape differs)');
  end if;
  if public.without_card_data(v_out) is distinct from v_out then
    raise exception 'without_card_data is not idempotent';
  end if;
  if public.without_card_data(null) is not null or public.without_card_data('"x"'::jsonb) <> '"x"'::jsonb
     or public.without_card_data('[1,"a"]'::jsonb) <> '[1,"a"]'::jsonb then
    raise exception 'without_card_data changed a reply with no card in it';
  end if;

  -- processing_error: a body naming a card field is withheld; one that does not, and plain text, stay.
  v_err := public.webhook_error_without_card_data('{"reason":"bad-signature","sig":"s","raw":"{\"data\":{\"card\":{\"first_six\":\"411111\"}}}"}');
  if v_err::jsonb ? 'raw' or v_err::jsonb ->> 'raw_withheld' is null or v_err::jsonb ->> 'reason' <> 'bad-signature' then
    raise exception 'webhook_error_without_card_data kept a raw body that names a card field: %', v_err;
  end if;
  if public.webhook_error_without_card_data(v_err) is distinct from v_err then
    raise exception 'webhook_error_without_card_data is not idempotent: % became %', v_err, public.webhook_error_without_card_data(v_err);
  end if;
  if public.webhook_error_without_card_data('{"reason":"bad-signature","raw":"{\"type\":\"transaction_settlement\"}"}')
       <> '{"reason":"bad-signature","raw":"{\"type\":\"transaction_settlement\"}"}'
     or public.webhook_error_without_card_data('order not found') <> 'order not found'
     or public.webhook_error_without_card_data('{raw: not json') <> '{raw: not json'
     or public.webhook_error_without_card_data(null) is not null then
    raise exception 'webhook_error_without_card_data changed an error that names no card field';
  end if;
end
$rule$;

-- ── The triggers ──────────────────────────────────────────────────────────

create function public.payment_transaction_reply_without_card_data()
returns trigger
language plpgsql
security definer
set search_path = pg_catalog, pg_temp
as $fn$
begin
  new.raw_response := public.without_card_data(new.raw_response);
  return new;
end
$fn$;

create function public.payment_webhook_payload_without_card_data()
returns trigger
language plpgsql
security definer
set search_path = pg_catalog, pg_temp
as $fn$
begin
  new.payload := public.without_card_data(new.payload);
  new.processing_error := public.webhook_error_without_card_data(new.processing_error);
  return new;
end
$fn$;

revoke all on function public.payment_transaction_reply_without_card_data() from public, anon, authenticated;
revoke all on function public.payment_webhook_payload_without_card_data() from public, anon, authenticated;

-- Both tables are locked before anything is counted, so a charge or notice
-- written in between cannot make the comparison below fail. The same lock
-- CREATE TRIGGER takes; reads go on, writes wait until commit.
lock table public.payment_transactions, public.payment_webhook_events in share row exclusive mode;

create temp table _card_clear_before on commit drop as
select 'tx' as tbl, payment_transaction_id::text as id, (raw_response is null) as no_doc,
       raw_response #> '{data,response_body,card,card_type}' as brand,
       raw_response #> '{data,response_body,card,last_four}' as last4
  from public.payment_transactions
union all
select 'wh', webhook_event_id::text, (payload is null),
       payload #> '{data,response_body,card,card_type}',
       payload #> '{data,response_body,card,last_four}'
  from public.payment_webhook_events;

create trigger trg_reply_without_card_data
  before insert or update of raw_response on public.payment_transactions
  for each row execute function public.payment_transaction_reply_without_card_data();

create trigger trg_payload_without_card_data
  before insert or update of payload, processing_error on public.payment_webhook_events
  for each row execute function public.payment_webhook_payload_without_card_data();

comment on column public.payment_transactions.raw_response is
  'The gateway''s reply, as cut by public.without_card_data (trigger trg_reply_without_card_data): no card number, expiry or cardholder address; the brand, last four and outcome are kept.';
comment on column public.payment_webhook_events.payload is
  'The verified delivery, as cut by public.without_card_data (trigger trg_payload_without_card_data): no card number, expiry or cardholder address; the brand, last four and outcome are kept.';

-- ── The clearing ──────────────────────────────────────────────────────────
-- Each UPDATE only re-sets the columns; the triggers above do the cutting.

do $clear$
declare
  v_tx integer;
  v_wh integer;
begin
  update public.payment_transactions
     set raw_response = raw_response
   where raw_response is distinct from public.without_card_data(raw_response);
  get diagnostics v_tx = row_count;

  update public.payment_webhook_events
     set payload = payload, processing_error = processing_error
   where payload is distinct from public.without_card_data(payload)
      or processing_error is distinct from public.webhook_error_without_card_data(processing_error);
  get diagnostics v_wh = row_count;

  raise notice 'cleared card details from % charge replies and % payment notices', v_tx, v_wh;
end
$clear$;

-- ── Proof ─────────────────────────────────────────────────────────────────

do $verify$
declare
  v_left_tx integer;
  v_left_wh integer;
  v_changed integer;
  v_cut     jsonb;
  v_pe      text;
begin
  -- 1. Nothing stored is a row the rules would still change.
  select count(*) into v_left_tx from public.payment_transactions
   where raw_response is distinct from public.without_card_data(raw_response);
  select count(*) into v_left_wh from public.payment_webhook_events
   where payload is distinct from public.without_card_data(payload)
      or processing_error is distinct from public.webhook_error_without_card_data(processing_error);
  if v_left_tx > 0 or v_left_wh > 0 then
    raise exception 'card details still stored: % charge replies, % payment notices', v_left_tx, v_left_wh;
  end if;

  -- 2. Every row is still there, with its brand and last four, by value.
  select count(*) into v_changed from (
    (select tbl, id, no_doc, brand, last4 from _card_clear_before
     except
     select 'tx', payment_transaction_id::text, (raw_response is null),
            raw_response #> '{data,response_body,card,card_type}', raw_response #> '{data,response_body,card,last_four}'
       from public.payment_transactions
     except
     select 'wh', webhook_event_id::text, (payload is null),
            payload #> '{data,response_body,card,card_type}', payload #> '{data,response_body,card,last_four}'
       from public.payment_webhook_events)
    union all
    (select 'tx', payment_transaction_id::text, (raw_response is null),
            raw_response #> '{data,response_body,card,card_type}', raw_response #> '{data,response_body,card,last_four}'
       from public.payment_transactions
     union all
     select 'wh', webhook_event_id::text, (payload is null),
            payload #> '{data,response_body,card,card_type}', payload #> '{data,response_body,card,last_four}'
       from public.payment_webhook_events
     except
     select tbl, id, no_doc, brand, last4 from _card_clear_before)
  ) d;
  if v_changed > 0 then
    raise exception '% rows lost, gained, or changed their reply, brand or last four', v_changed;
  end if;

  -- 3. The triggers: enabled, BEFORE, FOR EACH ROW, on INSERT and UPDATE (16+4+2+1 = 23),
  --    and the UPDATE fires on exactly these columns.
  if (select count(*) from pg_trigger t
       where not t.tgisinternal and t.tgenabled = 'O' and t.tgtype = 23
         and t.tgrelid = 'public.payment_transactions'::regclass and t.tgname = 'trg_reply_without_card_data'
         and t.tgfoid = 'public.payment_transaction_reply_without_card_data()'::regprocedure
         and (select array_agg(a order by a) from unnest(t.tgattr::int2[]) a)
             = (select array_agg(attnum order by attnum) from pg_attribute
                 where attrelid = 'public.payment_transactions'::regclass and attname = 'raw_response')) <> 1
     or (select count(*) from pg_trigger t
       where not t.tgisinternal and t.tgenabled = 'O' and t.tgtype = 23
         and t.tgrelid = 'public.payment_webhook_events'::regclass and t.tgname = 'trg_payload_without_card_data'
         and t.tgfoid = 'public.payment_webhook_payload_without_card_data()'::regprocedure
         and (select array_agg(a order by a) from unnest(t.tgattr::int2[]) a)
             = (select array_agg(attnum order by attnum) from pg_attribute
                 where attrelid = 'public.payment_webhook_events'::regclass and attname in ('payload', 'processing_error'))) <> 1 then
    raise exception 'the card-clearing triggers are not BEFORE INSERT OR UPDATE OF the reply columns, row level and enabled';
  end if;

  -- 4. The insert path cuts: the same trigger functions on probe tables, so an
  --    empty database proves it as well as a full one.
  create temp table _probe_tx (raw_response jsonb) on commit drop;
  create trigger probe before insert on pg_temp._probe_tx
    for each row execute function public.payment_transaction_reply_without_card_data();
  insert into pg_temp._probe_tx values ('{"data":{"response_body":{"card":{"card_type":"visa","last_four":"1111","first_six":"411111"}}}}');
  select raw_response into v_cut from pg_temp._probe_tx;
  if v_cut #>> '{data,response_body,card,first_six}' is distinct from '<card data removed before storage>'
     or v_cut #>> '{data,response_body,card,last_four}' is distinct from '1111' then
    raise exception 'an inserted charge reply is not cut: %', v_cut;
  end if;

  create temp table _probe_wh (payload jsonb, processing_error text) on commit drop;
  create trigger probe before insert on pg_temp._probe_wh
    for each row execute function public.payment_webhook_payload_without_card_data();
  insert into pg_temp._probe_wh values ('{"data":{"billing_address":{"first_name":"Pat"}}}',
    '{"reason":"bad-signature","raw":"{\"card\":{\"masked_card\":\"411111******1111\"}}"}');
  select payload, processing_error into v_cut, v_pe from pg_temp._probe_wh;
  if v_cut #>> '{data,billing_address,first_name}' is distinct from '<card data removed before storage>'
     or v_pe::jsonb ? 'raw' then
    raise exception 'an inserted payment notice is not cut: % / %', v_cut, v_pe;
  end if;

  -- 5. Not callable by anon or authenticated.
  if has_function_privilege('anon', 'public.without_card_data(jsonb, text, integer)', 'execute')
     or has_function_privilege('authenticated', 'public.without_card_data(jsonb, text, integer)', 'execute')
     or has_function_privilege('anon', 'public.webhook_error_without_card_data(text)', 'execute')
     or has_function_privilege('authenticated', 'public.webhook_error_without_card_data(text)', 'execute')
     or has_function_privilege('anon', 'public.payment_transaction_reply_without_card_data()', 'execute')
     or has_function_privilege('authenticated', 'public.payment_transaction_reply_without_card_data()', 'execute')
     or has_function_privilege('anon', 'public.payment_webhook_payload_without_card_data()', 'execute')
     or has_function_privilege('authenticated', 'public.payment_webhook_payload_without_card_data()', 'execute') then
    raise exception 'a card-clearing function is still callable by anon or authenticated';
  end if;
end
$verify$;

commit;
