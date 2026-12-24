-- the coffee and consumables supplier categories ship with the schema
--
-- WHAT WAS WRONG
--  The app knows two supplier categories by id and nothing else:
--      GG1a6L  Coffee       (the coffee order form, the inventory page, a shipment's edit
--                            form, a coffee's page and a consumable's page split their
--                            supplier lists on it)
--      PlmoC2  Consumables  (the consumable order form)
--  Both rows are global (company_id NULL) and exist on prod and staging, but no migration
--  creates them. They predate the baseline (prod's created_at is 2026-02-03), and the
--  baseline carries the table's shape, not its rows. In the migrations they appear only in a
--  function body (00000000000000_baseline) and in an UPDATE (20260610000002). The third
--  global category, Ds7mKP Distribution, is created by 20260609000003 and 20260610000003.
--  config.toml's seed points at ./seed.sql, which does not exist. So a database built from
--  these migrations alone has Distribution and nothing else: no Coffee category, coffee
--  suppliers cannot be told apart, and the consumable order form's category ids name rows
--  that are not there.
--
-- WHAT THIS DOES
--  Inserts both rows, global, with the names prod uses, ON CONFLICT DO NOTHING. On prod and
--  staging the rows are already there, so it inserts nothing and changes nothing. It never
--  touches a tenant's row or a supplier. The audit trigger fills created_at/updated_at; the
--  demo guard passes a caller with no JWT, as a migration is.
--
-- HOW IT IS PROVED
--  Prod, read-only, 2026-12-23: supplier_category holds exactly three rows, all global:
--  Ds7mKP Distribution, GG1a6L Coffee, PlmoC2 Consumables. supplier rows: 12 on GG1a6L,
--  28 on PlmoC2, 5 on Ds7mKP (and 5 legacy rows holding a raw label, untouched here).
--  V1 raises unless both ids exist, are global and carry a name.
--  Rehearsed 2026-12-23 on a throwaway local database holding what the migrations leave
--  (the baseline's supplier_category, its insert triggers as read from prod, Distribution
--  only): V1 alone raised "GG1a6L is missing" (control); the file inserted 2 rows and V1
--  passed; a second run inserted 0 and passed; V1 raised when PlmoC2 was given a company.
--  Staging, 2026-12-23, inside begin ... rollback with ON_ERROR_STOP: inserted 0, V1 passed
--  (Coffee and Consumables, both global, as on prod).
--
-- ROLLBACK (no down file; never edit this once applied): nothing to undo on prod or staging,
--  where it inserts nothing. On a fresh database:
--  delete from public.supplier_category where supplier_category_id in ('GG1a6L', 'PlmoC2');

insert into public.supplier_category (supplier_category_id, supplier_category, company_id)
values ('GG1a6L', 'Coffee',      null),
       ('PlmoC2', 'Consumables', null)
on conflict (supplier_category_id) do nothing;

-- V1. Both categories the app names are there, global, and named.
do $verify$
declare
  v_id   text;
  v_name text;
  v_co   text;
begin
  foreach v_id in array array['GG1a6L', 'PlmoC2'] loop
    select c.supplier_category, c.company_id into v_name, v_co
      from public.supplier_category c
     where c.supplier_category_id = v_id;
    if not found then
      raise exception 'V1: supplier category % is missing', v_id;
    end if;
    if v_co is not null then
      raise exception 'V1: supplier category % belongs to company %, so only that company can see it', v_id, v_co;
    end if;
    if nullif(btrim(v_name), '') is null then
      raise exception 'V1: supplier category % has no name', v_id;
    end if;
    raise notice 'supplier category % (%) is there for every company', v_id, v_name;
  end loop;
end
$verify$;
