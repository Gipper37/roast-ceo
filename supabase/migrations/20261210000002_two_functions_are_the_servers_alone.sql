-- Two functions are the server's alone.
--
-- Found by the money-guard audit of 2026-12-09, beside the question it was
-- asked (can a trigger change money after the fact). Neither is called by the
-- app over PostgREST -- one is a cron job's body, the other a trigger's -- and
-- both were executable by any signed-in member of any tenant:
--
--  * prune_append_only_tables() is SECURITY DEFINER with no auth or company
--    check. Any member could run the nightly global prune early, against every
--    tenant: telemetry, server errors, unconfirmed shipments, webhook events,
--    and the card-expiry scrub on payment_transactions.raw_response (a staff
--    JWT of one company stripped another company's row on the fixture; AR-11).
--    pg_cron runs it as postgres at 03:40 and keeps doing so.
--
--  * explode_bundle_order_line(text) is SECURITY DEFINER with no tenant or
--    closure check, and every call APPENDS a full set of component lines to the
--    parent it names -- on any open order, another tenant's included if the id
--    is known (C1-F5: children 1 -> 2, quantity and COGS doubled). Only its
--    trigger, trg_explode_bundle_order_line, is meant to call it, and a trigger
--    runs as the table owner, not as the authenticated role.
--
-- Nothing in the app calls either by name (grep of app/, lib/, scripts/ on the
-- day). Revoked from PUBLIC too: EXECUTE on a function is granted to PUBLIC by
-- default, and `revoke from authenticated` alone would leave that in place.

revoke execute on function public.prune_append_only_tables()         from public, anon, authenticated;
revoke execute on function public.explode_bundle_order_line(text)    from public, anon, authenticated;

do $$
begin
  if has_function_privilege('authenticated', 'public.prune_append_only_tables()', 'EXECUTE')
     or has_function_privilege('anon', 'public.prune_append_only_tables()', 'EXECUTE')
     or has_function_privilege('authenticated', 'public.explode_bundle_order_line(text)', 'EXECUTE')
     or has_function_privilege('anon', 'public.explode_bundle_order_line(text)', 'EXECUTE') then
    raise exception 'a tenant role can still execute prune_append_only_tables or explode_bundle_order_line';
  end if;
end $$;
