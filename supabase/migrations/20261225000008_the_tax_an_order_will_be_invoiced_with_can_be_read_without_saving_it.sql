-- the tax an order will be invoiced with can be read without saving it
--
-- WHAT WAS WRONG
--  Opening Record payment (or Charge a card) on an order with no invoice yet has to
--  show what the order will come to as an invoice. finalize_invoice works the tax out
--  again when it numbers an order, so the figure already on the order can be out of
--  date. The only way to ask for the new one was recompute_order_tax, which SAVES its
--  answer. So opening the window and pressing Cancel changed the order: on a shop order
--  at a company with tax switched off, $0.50 of tax the storefront had put on it became
--  $0 (seen on staging, 2026-12-23).
--
-- WHAT THIS DOES
--  Adds order_tax_when_invoiced(order_id): the tax_amount recompute_order_tax would
--  leave on the order, worked out and returned, with nothing written. It is STABLE, so
--  Postgres itself refuses a write from inside it. recompute_order_tax is not touched
--  and is still what numbering, charging and every order edit use.
--
--  Branch for branch, against recompute_order_tax:
--    figures final, or imported history : it refuses, so the stored tax stands
--    tax switched off                   : it clears the tax, so 0
--    no line has a rate, new or stamped : it leaves the order alone, so the stored tax
--    otherwise                          : the sum over the lines that resolve a rate of
--                                         round(total_price * charge_rate, 2), or 0 when
--                                         the customer's tax is absorbed
--  Which rate applies is still asked of resolve_tax_rate, never worked out here.
--
--  SECURITY INVOKER, like recompute_order_tax: a caller only gets an answer for an order
--  they can already read, and null for any other.
--
-- 🔴 IF YOU CHANGE recompute_order_tax, CHANGE THIS WITH IT, or the window quotes one
--  figure and the invoice carries another.
--
-- HOW IT IS PROVED
--  P1 raises unless recompute_order_tax is the text this was written against (md5 read
--  from prod and from staging 2026-12-25, the same on both).
--  V1 raises unless the function is STABLE and SECURITY INVOKER. V2 unless signed-in
--  users and the service role can call it and anon cannot. V3 unless an order that does
--  not exist answers null.
--
-- RELEASE ORDER: this first, then the app that calls it. The app live today does not.
--
-- ROLLBACK (no down file; never edit this once applied):
--  drop function public.order_tax_when_invoiced(text);

begin;

set local lock_timeout = '5s';

do $p$
declare
  v_md5 text;
begin
  select md5(p.prosrc) into v_md5
    from pg_proc p where p.oid = to_regprocedure('public.recompute_order_tax(text)');
  if v_md5 is distinct from 'fe5f2a4f6b431277d03da300426cada5' then
    raise exception 'P1: recompute_order_tax is not the text order_tax_when_invoiced was written to match (md5 %); compare the two before going on', v_md5;
  end if;
end $p$;

create or replace function public.order_tax_when_invoiced(p_order_id text)
returns numeric
language plpgsql
stable
security invoker
set search_path to 'public', 'pg_temp'
as $function$
declare
  v_o     record;
  v_pass  boolean;
  v_rated boolean;
  v_tax   numeric;
begin
  select o.order_id, o.company_id, o.facility_id, o.customer_id, o.order_date,
         coalesce(o.tax_amount, 0)            as stored_tax,
         coalesce(o.is_legacy_import, false)  as legacy
    into v_o from public.orders o where o.order_id = p_order_id;
  if not found then return null; end if;

  -- recompute_order_tax refuses these, so the figure on the order is the answer.
  if v_o.legacy or public.order_figures_are_final(p_order_id) then
    return v_o.stored_tax;
  end if;

  -- Tax off means it is cleared.
  if not exists (
    select 1 from public.billing_settings b
     where b.company_id = v_o.company_id and b.tax_enabled
  ) then
    return 0;
  end if;

  select coalesce(c.tax_passed_through, true) into v_pass
    from public.customers c where c.customer_id = v_o.customer_id;
  v_pass := coalesce(v_pass, true);

  select coalesce(bool_or(l.stamped_rate_id is not null or l.rate_id is not null), false),
         coalesce(sum(case when v_pass and l.rate_id is not null
                           then round(coalesce(l.total_price, 0) * coalesce(t.charge_rate, 0), 2)
                           else 0 end), 0)
    into v_rated, v_tax
    from (
      select od.total_price,
             od.tax_rate_id as stamped_rate_id,
             public.resolve_tax_rate(
               v_o.company_id, v_o.facility_id, p.channel, p.product_type,
               v_o.customer_id, v_o.order_date) as rate_id
        from public.order_details od
        left join public.products p on p.product_id = od.product_id
       where od.order_id = p_order_id
    ) l
    left join public.tax_rate t on t.tax_rate_id = l.rate_id;

  -- No line has ever had a rate: the order's own figure is left as history.
  if not v_rated then
    return v_o.stored_tax;
  end if;

  return v_tax;
end;
$function$;

revoke all on function public.order_tax_when_invoiced(text) from public, anon;
grant execute on function public.order_tax_when_invoiced(text) to authenticated, service_role;

comment on function public.order_tax_when_invoiced(text) is
  'The tax_amount recompute_order_tax would leave on this order, returned without writing anything. For a window that quotes an order before it is invoiced. Keep it in step with recompute_order_tax.';

do $v$
declare
  v_fn regprocedure := to_regprocedure('public.order_tax_when_invoiced(text)');
begin
  if not exists (select 1 from pg_proc p where p.oid = v_fn and p.provolatile = 's' and not p.prosecdef) then
    raise exception 'V1: order_tax_when_invoiced is missing, can write, or does not run as its caller';
  end if;
  if has_function_privilege('anon', v_fn, 'execute')
     or not has_function_privilege('authenticated', v_fn, 'execute')
     or not has_function_privilege('service_role', v_fn, 'execute') then
    raise exception 'V2: order_tax_when_invoiced can be called by the wrong roles';
  end if;
  if public.order_tax_when_invoiced('no-such-order-20261225000008') is not null then
    raise exception 'V3: an order that does not exist came back with a tax figure';
  end if;
end $v$;

notify pgrst, 'reload schema';

commit;
