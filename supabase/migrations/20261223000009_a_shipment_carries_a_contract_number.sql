-- a shipment carries a contract number
--
-- WHY
--  Green coffee is bought against an importer's contract, and the contract number is what
--  the importer's release, invoice and payment all quote. STRATA had nowhere to keep it:
--  prod's shipment_received (read-only, 2026-12-23) has invoice_number and po_number and no
--  contract column, and neither does coffee_inventory_purchased, coffee_inventory or
--  coffee_source. To-do n12 asks for a Contract # box when a shipment is edited.
--
-- WHAT THIS DOES
--  Adds shipment_received.contract_number, text, nullable, no default: one contract number
--  per shipment, written by the coffee order form when a shipment is recorded or edited
--  (the app commit beside this one). Every existing shipment reads NULL, which the app
--  shows as nothing. NULL with no default is a catalog change only: no table rewrite, no
--  row trigger fires, no figure anywhere moves.
--  Nothing else needs to change for a member to read and write it:
--   * prod grants authenticated arwdxm on the whole table and carries no column ACL
--     (read-only, 2026-12-23), so the new column is covered by the table grant (V1 checks
--     it on whichever database this runs on);
--   * the only policy, tenant_company_access, is on company_id and covers every column;
--   * the audit (trg_audit_insert / trg_audit_update) and the demo guard
--     (zzz_guard_demo_readonly) read whole rows, so they cover it unchanged;
--   * the cost triggers that run on any update (trg_propagate_shipping_cost,
--     trigger_update_shipping_unit_cost) already run on every header save, because the
--     edit saves the whole header; a contract number adds no new firing.
--  Like 20261210000001 and 02, this file carries no BEGIN/COMMIT of its own: it is one
--  ADD COLUMN, a comment and two checks.
--
-- ORDER. This goes out BEFORE the app commit, which reads contract_number on the
--  inventory page and the shipment page. The app alone would fail those reads. This alone
--  changes nothing a person can see.
--
-- HOW IT IS PROVED
--  P1 refuses to start if the table is missing or the column already exists. V1 raises
--  unless the column is text, nullable, has no default, and authenticated can select,
--  insert and update it. V1 raised against the unchanged staging schema (control).
--  Rehearsed on staging 2026-12-23 inside begin ... rollback with ON_ERROR_STOP: exit 0,
--  V1's notice printed, and the column was absent again after the rollback.
--
-- ROLLBACK (no down file; never edit this once applied): only with the app commit rolled
--  back first, alter table public.shipment_received drop column contract_number;

-- P1. Preconditions.
do $pre$
begin
  if to_regclass('public.shipment_received') is null then
    raise exception 'P1: public.shipment_received is missing';
  end if;
  if exists (select 1 from information_schema.columns
              where table_schema = 'public' and table_name = 'shipment_received'
                and column_name = 'contract_number') then
    raise exception 'P1: shipment_received.contract_number already exists';
  end if;
end
$pre$;

alter table public.shipment_received
  add column contract_number text;

comment on column public.shipment_received.contract_number is
  'The supplier''s contract number this shipment was bought under (an importer''s green '
  'coffee contract), as the operator typed it, trimmed. NULL = none recorded; the app never '
  'stores an empty string. One per shipment. Display only: nothing costs, counts or '
  'matches on it.';

-- V1. The column is what the app expects, and a member can use it.
do $verify$
declare
  v_type     text;
  v_nullable text;
  v_default  text;
begin
  select c.data_type, c.is_nullable, c.column_default
    into v_type, v_nullable, v_default
    from information_schema.columns c
   where c.table_schema = 'public' and c.table_name = 'shipment_received'
     and c.column_name = 'contract_number';
  if v_type is null then
    raise exception 'V1: shipment_received.contract_number is missing';
  end if;
  if v_type <> 'text' or v_nullable <> 'YES' or v_default is not null then
    raise exception 'V1: shipment_received.contract_number is % nullable=% default=%, expected text, nullable, no default',
      v_type, v_nullable, coalesce(v_default, 'none');
  end if;
  if not (has_column_privilege('authenticated', 'public.shipment_received', 'contract_number', 'SELECT')
      and has_column_privilege('authenticated', 'public.shipment_received', 'contract_number', 'INSERT')
      and has_column_privilege('authenticated', 'public.shipment_received', 'contract_number', 'UPDATE')) then
    raise exception 'V1: a signed-in member cannot read and write shipment_received.contract_number';
  end if;

  raise notice 'shipment_received.contract_number: a shipment carries a contract number';
end
$verify$;

notify pgrst, 'reload schema';
