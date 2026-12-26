-- the margin report puts what is inside a mixed case under the case (cc-38)
--
-- WHAT WAS WRONG
--  A mixed case is sold as one order line that carries the price, and the database writes
--  one more line for each item inside it, at a price of zero with that item's own cost
--  (20261112000002). gross_margin_report grouped every line by the product on that line.
--  So By product type put a case's sales under Bundle and the coffee in it under Coffee:
--  the case read as nearly all profit and coffee read as costing more than it did. By
--  channel did the same whenever an item inside is a variant of another channel.
--
-- WHAT THIS DOES
--  A line that came out of a case is grouped by the case's product, not its own. One join
--  is added and the product join reads it; nothing else is touched or retyped.
--  Money and cost move between groups and are never added or lost, so Totals, By customer
--  and By chain do not change, and neither does any order without a mixed case. An order
--  that holds only cases is no longer counted as an order under Coffee.
--
-- ORDER. No app change is needed for this. The app live today reads the same columns.
--
-- HOW IT IS PROVED
--  Prod, read-only, 2026-12-25: every company's sales by month, grouped both ways in one
--  statement. Four rows differ, all in the one company that has sold a mixed case. In
--  November its Bundle cost goes from 0.00 to 4,511.70 and its Coffee cost down by the same
--  4,511.70; in December the same with 4,515.27. No sales figure and no channel row moves.
--  P1 pins the live text by md5(pg_get_functiondef), the same on prod and staging that day.
--  No migration waiting to be applied (20261224000002 to 20261225000019) touches it.
--  V1 raises unless the new join is in the function exactly once and the old one is gone.
--  V2 raises unless putting the old join back gives the text P1 found, byte for byte.
--  V3 raises unless security, search_path, owner, volatility and grants are unchanged.
--  Rehearsed 2026-12-25 on a throwaway local Postgres 17 holding prod's exact text of the
--  function over stub tables: a 48.00 case (own cost 1.00, contents 6.00 and 4.00, one of
--  them a Retail variant) moved from Bundle 1.00 and Coffee 10.00 to Bundle 11.00; the
--  Retail row that held only cost went away; Totals and By customer did not move; a line
--  with no product stayed Untyped; a second run was refused at P1. Not run on staging: row
--  security on order_details and the speed on real data are for the rehearsal there.
--
-- ROLLBACK (no down file; never edit this once applied): re-derive the function with the
--  old product join put back, as V2 does.

begin;
set local lock_timeout = '5s';

-- P1. The function is the text this derives from. Records its attributes.
do $pre$
declare
  v_fn  text := 'public.gross_margin_report(date,date,text,text,boolean)';
  v_md5 text;
begin
  if to_regprocedure(v_fn) is null then
    raise exception 'P1: % is missing', v_fn;
  end if;
  v_md5 := md5(pg_get_functiondef(to_regprocedure(v_fn)));
  if v_md5 is distinct from 'd520785e304ccc45f36a5bd26f0ff177' then
    raise exception 'P1: % is not the text this migration derives from (md5 %)', v_fn, v_md5;
  end if;
  perform set_config('strata.cc38_attrs',
                     (select concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'),
                                       p.proowner::regrole, p.provolatile, coalesce(p.proacl::text, 'default'))
                        from pg_proc p where p.oid = to_regprocedure(v_fn)),
                     true);
end
$pre$;

-- 1. What came out of a case is grouped with the case.
do $derive$
declare
  v_old  text := '  left join public.products p       on p.product_id = od.product_id' || chr(10);
  v_new  text := $piece$  -- cc-38: a line that came out of a mixed case is grouped by the CASE's product.
  -- The case's own line has the price and these lines have the cost, so grouped by
  -- their own product the two landed in different rows.
  left join public.order_details box on box.order_detail_id = od.parent_order_detail_id
  left join public.products p       on p.product_id = coalesce(box.product_id, od.product_id)
$piece$;
  v_def  text := pg_get_functiondef('public.gross_margin_report(date,date,text,text,boolean)'::regprocedure);
  v_hits int;
begin
  v_hits := (length(v_def) - length(replace(v_def, v_old, ''))) / length(v_old);
  if v_hits <> 1 then
    raise exception 'gross_margin_report: the product join was found % times, expected exactly 1', v_hits;
  end if;
  execute replace(v_def, v_old, v_new);
  -- the verify block takes exactly this text back out
  perform set_config('strata.cc38_old', v_old, true);
  perform set_config('strata.cc38_new', v_new, true);
end
$derive$;

do $verify$
declare
  v_fn    regprocedure := 'public.gross_margin_report(date,date,text,text,boolean)'::regprocedure;
  v_def   text := pg_get_functiondef(v_fn);
  v_old   text := current_setting('strata.cc38_old');
  v_new   text := current_setting('strata.cc38_new');
  v_attrs text;
begin
  if (length(v_def) - length(replace(v_def, v_new, ''))) / length(v_new) <> 1 then
    raise exception 'V1: the new join is not in gross_margin_report exactly once';
  end if;
  if position(v_old in v_def) > 0 then
    raise exception 'V1: the old product join is still in gross_margin_report';
  end if;

  if md5(replace(v_def, v_new, v_old)) is distinct from 'd520785e304ccc45f36a5bd26f0ff177' then
    raise exception 'V2: something other than the product join changed in gross_margin_report';
  end if;

  select concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'),
                   p.proowner::regrole, p.provolatile, coalesce(p.proacl::text, 'default'))
    into v_attrs
    from pg_proc p where p.oid = v_fn;
  if v_attrs is distinct from current_setting('strata.cc38_attrs') then
    raise exception 'V3: the security, owner or grants of gross_margin_report changed (%)', v_attrs;
  end if;

  raise notice 'gross_margin_report: what is inside a mixed case is grouped with the case';
end
$verify$;

commit;
