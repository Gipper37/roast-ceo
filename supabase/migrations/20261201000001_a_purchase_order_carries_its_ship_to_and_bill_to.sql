-- A purchase order carries its own Ship to and Bill to.
--
-- Owner, 2026-12-01, of the printed PO: "let them edit the ship to and bill to
-- right there in the details ... look at industry standard". The standard
-- (Shopify, QuickBooks, NetSuite purchase orders) is that the order holds the
-- addresses it was sent with: defaulted from the company, changeable on the
-- order, and unaffected when the company's own address changes later.
--
-- Two free-text columns on shipment_received, the table every order, purchase
-- request and received shipment lives in. Kept line for line as typed, the way
-- companies.mailing_address is (lib/shop/invoiceParty.ts says why an address is
-- never parsed): the first line is the name, the rest are the address.
--
-- NULL means "not set on this order": the screen and the print fall back to
-- the company (lib/inventory/purchaseSheet.ts). So every existing order reads
-- exactly as it did before this migration, and nothing is backfilled.
--
-- No new permission key: writing them is an edit of the order, which
-- inventory.purchase already gates (updateShipmentAddresses, actions.ts). No
-- new grant either: authenticated holds UPDATE on shipment_received at TABLE
-- level, so new columns inherit it. Asserted below anyway, because a column
-- that renders and cannot be saved passes every other check there is.

begin;

alter table public.shipment_received
  add column if not exists ship_to text,
  add column if not exists bill_to text;

alter table public.shipment_received
  drop constraint if exists shipment_received_ship_to_len,
  add constraint shipment_received_ship_to_len check (ship_to is null or char_length(ship_to) <= 1000),
  drop constraint if exists shipment_received_bill_to_len,
  add constraint shipment_received_bill_to_len check (bill_to is null or char_length(bill_to) <= 1000);

comment on column public.shipment_received.ship_to is
  'Where this order is to be delivered, as typed: first line the name, then the address. NULL = the company''s address (the default).';
comment on column public.shipment_received.bill_to is
  'Who this order bills and where the invoice goes, as typed: first line the name, then the address. NULL = the company''s address and accounting email (the default).';

do $$
declare
  v_col  text;
  v_priv text;
begin
  -- One privilege per call: has_column_privilege with a comma list is true
  -- when ANY of them is held, which would pass a read-only column.
  foreach v_col in array array['ship_to', 'bill_to'] loop
    foreach v_priv in array array['SELECT', 'UPDATE'] loop
      if not has_column_privilege('authenticated', 'public.shipment_received', v_col, v_priv) then
        raise exception 'signed-in users lack % on shipment_received.%', v_priv, v_col;
      end if;
    end loop;
  end loop;
end $$;

commit;
