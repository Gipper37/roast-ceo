-- one source's new bag size no longer changes its whole coffee group
--
-- WHAT WAS WRONG
--  A coffee (a coffee_inventory row) can be bought as several sources, and each source has
--  its own standard bag size. Saving a new standard on ONE source ran
--  propagate_coffee_source_bag_size, which wrote that size onto every coffee the source had
--  ever been bought for. Other sources of the same coffee may come in a different bag, so
--  one source's 132 lb sack became the size of a coffee whose other sources come in 152s.
--  20261117000001 saw this and left it as a separate job; this is that job.
--  Prod, read-only, 2026-12-25: 37 active coffees; 25 have more than one active source, and
--  in 10 of them those sources do not all have the same size.
--
-- WHAT THIS DOES
--  Re-derives that one function from its live text with two edits.
--  1. The coffee takes the new size only when no other source of it says otherwise. The
--     other sources are the active ones that belong to the coffee or are also allowed for
--     it (allowed_origin_ids, the list the order form and the roast screens offer under
--     that coffee), and any with stock of it still on hand. One with a different size, or
--     no size, leaves the coffee as it was. A coffee with one source behaves as it always
--     has.
--  2. Par and restock level are worked out again for any coffee this source is loaded for.
--     Both are stored in bags of the LOADED source's size (get_effective_bag_size). They
--     used to be refreshed only as a side effect of the coffee's size changing, so without
--     this, edit 1 would leave them in bags of the old size while the app read them in bags
--     of the new one.
--  No coffee's size is changed by this file: which of today's sizes were wrong cannot be
--  told from the data. Receiving a shipment still sets the coffee to the size of the source
--  that arrived (sync_bag_size_on_shipment_received); that is a different event, untouched.
--
-- RELEASE ORDER
--  Safe ahead of the app. The app change is only the sentence in the bag size dialog.
--
-- HOW IT IS PROVED
--  One DO block, so one transaction: if any check raises, nothing has changed.
--  P1 raises unless the function is the text this was written from (md5 of prosrc, read
--  2026-12-25, the same on prod and staging) and each edited piece stands in it once.
--  V1 raises unless putting the old pieces back gives the pinned text byte for byte, and
--  security, search_path, owner, volatility and grants are unchanged.
--  V2 changes a real source's size and undoes it: a coffee whose other active source has a
--  different size must keep its own. V3 does the same for a coffee with one source, which
--  must take the new size. Each is skipped, with a notice, where there is no such coffee.
--  Rehearsed 2026-12-25 on a throwaway local Postgres 17 with the live function text and
--  stand-in tables and par functions. Before: one source's new size moved a mixed coffee
--  from 152 to 132 and left its par in bags of the old size. After: the mixed coffee stayed
--  at 152 and its par moved; a coffee with one source, and one whose sources all agreed,
--  took 132. Controls: with edit 1 made harmless V2 raised, with it made too strict V3
--  raised, and a second run was refused in P1. NOT rehearsed on staging.
--  Review, 2026-12-25: the first version left out a source that is only ALLOWED for the
--  coffee (it belongs to another coffee) unless it had stock on hand, so such a coffee
--  still took the new size. Added, and V3 no longer picks a coffee that has one. Run again
--  on a throwaway local Postgres 17 with the live text of this function, of the coffee
--  row's own trigger and of the par functions, on the real trigger (AFTER UPDATE OF
--  bag_size): a coffee with a second source of its own, with an allowed source, and with
--  an archived source that still has stock each kept its size; a coffee with one source,
--  and one whose only other source is archived with no stock, took the new size; V2 and
--  V3 both ran. Prod, read-only, 2026-12-25: 13 of 212 sources are allowed for a second
--  coffee, and 3 active coffees have one.
--
-- ROLLBACK (no down file; never edit this once applied): the function body is in
--  20261117000001.

do $cc45$
declare
  c_fn  constant text := 'public.propagate_coffee_source_bag_size()';
  c_pin constant text := '857d0ae104b828a5fece267a98e93619';
  c_old constant text[] := array[
$o$        WHERE origin_id   = r.origin
          AND facility_id = r.facility_id;
    END LOOP;$o$,
$o$    -- A standard is for the next order. Past purchases keep the size they were$o$];
  c_new constant text[] := array[
$n$        WHERE origin_id   = r.origin
          AND facility_id = r.facility_id
          -- cc-45: one source does not speak for the others. The coffee takes the new
          -- size only when every other source of it already has that size.
          AND NOT EXISTS (
              SELECT 1
              FROM public.coffee_source other
              WHERE other.coffee_source_id <> NEW.coffee_source_id
                AND other.bag_size IS DISTINCT FROM NEW.bag_size
                AND (   (COALESCE(other.is_active, true)
                         AND (other.origin_id = r.origin
                              OR r.origin = ANY (COALESCE(other.allowed_origin_ids, '{}'))))
                     OR EXISTS (
                         SELECT 1
                         FROM public.coffee_inventory_purchased held
                         WHERE held.coffee_source_id = other.coffee_source_id
                           AND held.origin      = r.origin
                           AND held.facility_id = r.facility_id
                           AND COALESCE(held.remaining_lbs, 0) > 0))
          );
    END LOOP;$n$,
$n$    -- cc-45: par and restock level are kept in bags of the loaded source's size, so
    -- they move with it whether or not the coffee's own size did.
    UPDATE public.coffee_inventory loaded
    SET par           = public.calculate_par(loaded.origin_id),
        restock_level = public.calculate_restock_level(loaded.origin_id)
    WHERE loaded.active_coffee_source_id = NEW.coffee_source_id;

    -- A standard is for the next order. Past purchases keep the size they were$n$];
  v_oid    oid;
  v_def    text;
  v_src    text;
  v_attr   text;
  v_attr2  text;
  v_hits   int;
  v_source text;
  v_origin text;
  v_fac    text;
  v_before text;
  v_after  text;
  v_size   text;
begin
  perform set_config('lock_timeout', '5s', true);

  -- P1. The function is the text this was written from.
  v_oid := to_regprocedure(c_fn);
  if v_oid is null then
    raise exception 'P1: % is missing', c_fn;
  end if;
  select p.prosrc,
         concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'),
                   p.proowner::regrole, p.provolatile, coalesce(p.proacl::text, 'default'))
    into v_src, v_attr
    from pg_proc p where p.oid = v_oid;
  if md5(v_src) is distinct from c_pin then
    raise exception 'P1: % is not the text this was written from (md5 %); read it again first', c_fn, md5(v_src);
  end if;

  v_def := pg_get_functiondef(v_oid);
  for i in 1 .. array_length(c_old, 1) loop
    v_hits := (length(v_def) - length(replace(v_def, c_old[i], ''))) / length(c_old[i]);
    if v_hits <> 1 then
      raise exception 'P1: edit % was found % times, expected once', i, v_hits;
    end if;
    v_def := replace(v_def, c_old[i], c_new[i]);
  end loop;

  execute v_def;

  comment on function public.propagate_coffee_source_bag_size() is
    'Carries a changed coffee_source.bag_size to coffee_inventory for the coffees that source was bought for, but only where every other source of that coffee (active and its own or allowed for it, or with stock on hand) already has the same size, so one source never sets the size for the others (cc-45). Refreshes par and restock level where the source is loaded, because those are kept in bags of its size. It does NOT restate recorded purchases: a standard applies to the next order, not the last one (owner, 2026-11-17).';

  -- V1. Only those two pieces changed, and nothing about who may run it.
  select p.prosrc,
         concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'),
                   p.proowner::regrole, p.provolatile, coalesce(p.proacl::text, 'default'))
    into v_src, v_attr2
    from pg_proc p where p.oid = v_oid;
  for i in 1 .. array_length(c_old, 1) loop
    v_src := replace(v_src, c_new[i], c_old[i]);
  end loop;
  if md5(v_src) is distinct from c_pin then
    raise exception 'V1: more than the two edits changed in %', c_fn;
  end if;
  if v_attr2 is distinct from v_attr then
    raise exception 'V1: the attributes or grants changed (was %, now %)', v_attr, v_attr2;
  end if;

  -- V2. A coffee whose other active source has a different size keeps its own. The inner
  -- block always ends by raising, which undoes what it did; any other error stops the
  -- migration with nothing changed.
  select s.coffee_source_id, ci.origin_id, ci.facility_id, ci.bag_size, b.bag_size_id
    into v_source, v_origin, v_fac, v_before, v_size
    from public.coffee_source s
    join public.coffee_inventory_purchased p on p.coffee_source_id = s.coffee_source_id
    join public.coffee_inventory ci on ci.origin_id = p.origin and ci.facility_id = p.facility_id
    join public.coffee_source o on o.origin_id = ci.origin_id
                               and o.coffee_source_id <> s.coffee_source_id
                               and coalesce(o.is_active, true)
    join public.bag_sizes b on b.bag_size_id is distinct from s.bag_size
                           and b.bag_size_id is distinct from o.bag_size
                           and b.bag_size_id is distinct from ci.bag_size
   order by s.coffee_source_id, ci.origin_id, b.bag_size_id
   limit 1;
  if v_source is null then
    raise notice 'V2 skipped: no coffee here has two sources';
  else
    begin
      update public.coffee_source set bag_size = v_size where coffee_source_id = v_source;
      select bag_size into v_after from public.coffee_inventory
       where origin_id = v_origin and facility_id = v_fac;
      raise exception 'cc-45 probe finished' using errcode = 'CC045';
    exception when sqlstate 'CC045' then
      null;
    end;
    if v_after is distinct from v_before then
      raise exception 'V2: a new size on one source still changed the coffee (was %, became %)', v_before, v_after;
    end if;
  end if;

  -- V3. A coffee with one source still takes that source's new size.
  v_source := null;
  select s.coffee_source_id, ci.origin_id, ci.facility_id, b.bag_size_id
    into v_source, v_origin, v_fac, v_size
    from public.coffee_source s
    join public.coffee_inventory_purchased p on p.coffee_source_id = s.coffee_source_id
    join public.coffee_inventory ci on ci.origin_id = p.origin and ci.facility_id = p.facility_id
    join public.bag_sizes b on b.bag_size_id is distinct from s.bag_size
                           and b.bag_size_id is distinct from ci.bag_size
   where not exists (select 1 from public.coffee_source o
                      where o.coffee_source_id <> s.coffee_source_id
                        and (o.origin_id = ci.origin_id
                             or ci.origin_id = any (coalesce(o.allowed_origin_ids, '{}'))))
     and not exists (select 1 from public.coffee_inventory_purchased h
                      where h.origin = ci.origin_id
                        and h.coffee_source_id is distinct from s.coffee_source_id)
   order by s.coffee_source_id, ci.origin_id, b.bag_size_id
   limit 1;
  if v_source is null then
    raise notice 'V3 skipped: no coffee here has just one source';
  else
    begin
      update public.coffee_source set bag_size = v_size where coffee_source_id = v_source;
      select bag_size into v_after from public.coffee_inventory
       where origin_id = v_origin and facility_id = v_fac;
      raise exception 'cc-45 probe finished' using errcode = 'CC045';
    exception when sqlstate 'CC045' then
      null;
    end;
    if v_after is distinct from v_size then
      raise exception 'V3: a coffee with one source no longer takes its new size (expected %, got %)', v_size, v_after;
    end if;
  end if;
end
$cc45$;
