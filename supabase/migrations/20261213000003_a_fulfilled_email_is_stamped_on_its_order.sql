-- a fulfilled email is stamped on its order
--
-- WHAT WAS WRONG
--  Nothing on an order said whether its one shipped, delivered or picked-up email had
--  been attempted, had gone out, or had been refused. A second status move could email
--  the customer again, and an order whose email the provider refused could not be told
--  from one nobody had tried to email.
--
-- WHAT THIS DOES
--  1. orders.fulfilled_email_claimed_at, fulfilled_email_sent_at and
--     fulfilled_email_refused_at, with a CHECK that a sent stamp needs a claim. All three
--     are NULL with no default and no backfill, so every existing order reads as never
--     attempted and is offered nothing.
--     The server claims before it sends, stamps sent when the provider accepts, and on a
--     definite refusal stamps refused and releases the claim. Send the shipped email is
--     offered only when nothing was sent and the claim is stale or a refusal is stamped.
--  2. orders grants UPDATE to authenticated on the whole relation and has no column ACL,
--     so the three columns inherit the table grant. zzz_guard_fulfilled_email (BEFORE
--     INSERT OR UPDATE OF the three) is what keeps them the server's:
--       a member's write of any of them is refused (42501);
--       a member's insert nulls all three, so a duplicated order is emailed afresh;
--       a reissue (supersedes_invoice_number) carries the original's three, so the
--       replacement is not emailed a second time;
--       the server's own connection (no JWT) writes them.
--  This is its own migration so that no transaction holds AccessExclusiveLock on orders
--  together with companies or shop_config (migration 2 says why). Nothing here reads
--  either.
--
-- HOW IT IS PROVED
--  W3 below: the three columns and their type, the CHECK, a trigger that hears exactly
--  the three, a guard that refuses, nulls and carries the refused stamp as it does the
--  other two, no member EXECUTE on the guard, and member SELECT on all three.
--  On the rehearsal copy, as on prod: orders grants authenticated arwdxm on the table and
--  has no column ACL, and fulfilled_email_refused_at carries none, so a member reads and
--  writes it through the table grant (the guard is what refuses) and anon has no SELECT.
--  Rehearsed 2026-12-13 on two fresh copies of the prod-schema template, applied as
--  postgres with ON_ERROR_STOP: exit 0 and one COMMIT on each.
--  Tested on a third copy, each case inside a transaction that rolled back, each with a
--  control that must fail: a member's update of the claim, of the sent stamp, and of the
--  refused stamp alone is refused 42501, while the same member updates order_notes on
--  that row; a member's insert nulls all three (the server's keeps them); a reissue
--  carries the original's claim and refusal (an insert with no supersedes_invoice_number
--  does not); the server writes all three; an order shipped before this migration has
--  all three NULL.
--  W3 raised with fulfilled_email_refused_at missing from the trigger's column list, and
--  with the guard's refusal of it removed. With that column list, the member's update of
--  the refused stamp went through.
--
-- ROLLBACK (no down file; never edit this once applied):
--  After the app stops reading them:
--    drop trigger zzz_guard_fulfilled_email on public.orders;
--    drop function public.guard_fulfilled_email_columns();
--    alter table public.orders drop constraint orders_fulfilled_email_sent_needs_claim,
--      drop column fulfilled_email_refused_at, drop column fulfilled_email_sent_at,
--      drop column fulfilled_email_claimed_at;

begin;
set local lock_timeout = '3s';

-- 0. Preconditions.
do $pre$
begin
  if exists (select 1 from information_schema.columns
              where table_schema = 'public' and table_name = 'orders'
                and column_name in ('fulfilled_email_claimed_at', 'fulfilled_email_sent_at',
                                    'fulfilled_email_refused_at')) then
    raise exception 'a column this migration adds already exists';
  end if;
  if not exists (select 1 from information_schema.columns
                  where table_schema = 'public' and table_name = 'orders'
                    and column_name = 'supersedes_invoice_number') then
    raise exception 'orders.supersedes_invoice_number is missing, so a reissue cannot carry its stamps';
  end if;
  if to_regprocedure('public.guard_fulfilled_email_columns()') is not null then
    raise exception 'guard_fulfilled_email_columns already exists';
  end if;
end
$pre$;

-- 1. One fulfilled email per order. ADD COLUMN holds AccessExclusiveLock on orders until
--    COMMIT, so only the guard and the catalog checks follow it. The CHECK scans about 16k
--    rows whose new columns are all NULL. The refused stamp is what lets the order page
--    offer Send the shipped email only where a send was attempted.
alter table public.orders
  add column fulfilled_email_claimed_at timestamptz,
  add column fulfilled_email_sent_at    timestamptz,
  add column fulfilled_email_refused_at timestamptz,
  add constraint orders_fulfilled_email_sent_needs_claim
    check (fulfilled_email_sent_at is null or fulfilled_email_claimed_at is not null);
comment on column public.orders.fulfilled_email_claimed_at is
  'When the one shipped, delivered or picked-up email for this order was claimed. Written only on the server''s own connection (zzz_guard_fulfilled_email). Released when no send was attempted or the provider refused it outright (a refusal is also stamped in fulfilled_email_refused_at); kept when the send timed out or its outcome is unknown, until a person uses Send the shipped email. A claim alone never means the email went out.';
comment on column public.orders.fulfilled_email_sent_at is
  'When the email provider accepted the shipped, delivered or picked-up email to the primary recipient. NULL with a claim means it was attempted and may not have gone out. A deliberate resend of the invoice is the invoice send, never this.';
comment on column public.orders.fulfilled_email_refused_at is
  'When the email provider last refused the shipped, delivered or picked-up email outright (any 4xx, or a 429 or 5xx after the retry). Written only on the server''s own connection (zzz_guard_fulfilled_email), as the claim is released. With fulfilled_email_sent_at NULL it records that a send was attempted and did not go out, which is what offers Send the shipped email once the claim is gone. An order nobody tried to email has no claim, no sent stamp and no refusal, and is offered nothing.';

create function public.guard_fulfilled_email_columns()
returns trigger
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $$
begin
  -- Reads: auth.uid(); OLD/NEW.fulfilled_email_claimed_at, fulfilled_email_sent_at and
  --   fulfilled_email_refused_at; NEW.company_id and NEW.supersedes_invoice_number; on
  --   insert, the superseded order's three stamps (same company,
  --   invoice_number = NEW.supersedes_invoice_number).
  -- Writes: the three stamps on a member's insert, and nothing else.
  if auth.uid() is null then
    return new;   -- the server's own connection, the only writer of these columns
  end if;
  if tg_op = 'INSERT' then
    -- A copy has not been emailed, unless it is the reissue of an order that was. The
    -- replacement carries the original's stamps, so marking it delivered again does not
    -- email the customer a second time. Read here, never taken from the caller.
    new.fulfilled_email_claimed_at := null;
    new.fulfilled_email_sent_at    := null;
    new.fulfilled_email_refused_at := null;
    if new.supersedes_invoice_number is not null then
      select o.fulfilled_email_claimed_at, o.fulfilled_email_sent_at, o.fulfilled_email_refused_at
        into new.fulfilled_email_claimed_at, new.fulfilled_email_sent_at, new.fulfilled_email_refused_at
        from public.orders o
       where o.company_id = new.company_id
         and o.invoice_number = new.supersedes_invoice_number
       order by o.fulfilled_email_claimed_at desc nulls last
       limit 1;
    end if;
    return new;
  end if;
  if new.fulfilled_email_claimed_at is distinct from old.fulfilled_email_claimed_at
     or new.fulfilled_email_sent_at is distinct from old.fulfilled_email_sent_at
     or new.fulfilled_email_refused_at is distinct from old.fulfilled_email_refused_at then
    raise exception 'Only the server records the shipped or delivered email.'
      using errcode = '42501';
  end if;
  return new;
end
$$;
revoke all on function public.guard_fulfilled_email_columns() from public;
revoke all on function public.guard_fulfilled_email_columns() from anon;
revoke all on function public.guard_fulfilled_email_columns() from authenticated;

create trigger zzz_guard_fulfilled_email
  before insert or update of fulfilled_email_claimed_at, fulfilled_email_sent_at,
                             fulfilled_email_refused_at on public.orders
  for each row
  execute function public.guard_fulfilled_email_columns();

-- 2. Table postconditions. Catalog reads only, while the lock is held.
do $verify_tables$
begin
  -- W3. The fulfilled stamps: the three columns, the CHECK, the guard that keeps members
  --     off all three, and the read the screens need. Raises if the table grant were
  --     ever narrowed to column grants without these columns, if the trigger's UPDATE OF
  --     list misses one of them (a member could then write it in a statement that names
  --     only that column), or if the guard's refusal does not compare the refused stamp.
  if (select count(*) from information_schema.columns
       where table_schema = 'public' and table_name = 'orders'
         and column_name in ('fulfilled_email_claimed_at', 'fulfilled_email_sent_at',
                             'fulfilled_email_refused_at')
         and data_type = 'timestamp with time zone' and is_nullable = 'YES') <> 3 then
    raise exception 'W3: the fulfilled email columns are missing or mistyped';
  end if;
  if not exists (select 1 from pg_constraint
                  where conrelid = 'public.orders'::regclass
                    and conname = 'orders_fulfilled_email_sent_needs_claim' and contype = 'c') then
    raise exception 'W3: the sent-needs-claim CHECK is missing';
  end if;
  if not exists (select 1 from pg_trigger t
                  where t.tgrelid = 'public.orders'::regclass
                    and t.tgname = 'zzz_guard_fulfilled_email'
                    and t.tgenabled = 'O'
                    and (t.tgtype & 1) = 1      -- row
                    and (t.tgtype & 2) = 2      -- before
                    and (t.tgtype & 4) = 4      -- insert
                    and (t.tgtype & 16) = 16    -- update
                    and t.tgfoid = 'public.guard_fulfilled_email_columns()'::regprocedure
                    -- the UPDATE OF list is exactly the three stamps (tgattr is a
                    -- 0-based int2vector; unnest reads it whatever its base)
                    and (select array_agg(x order by x) from unnest(t.tgattr::int2[]) x)
                        = (select array_agg(a.attnum order by a.attnum) from pg_attribute a
                            where a.attrelid = 'public.orders'::regclass
                              and a.attname in ('fulfilled_email_claimed_at', 'fulfilled_email_sent_at',
                                                'fulfilled_email_refused_at'))) then
    raise exception 'W3: zzz_guard_fulfilled_email is missing, not before insert and update, or does not hear all three stamps';
  end if;
  if (select position('or new.fulfilled_email_refused_at is distinct from old.fulfilled_email_refused_at then' in p.prosrc) = 0
             or position('new.fulfilled_email_refused_at := null;' in p.prosrc) = 0
             or position('into new.fulfilled_email_claimed_at, new.fulfilled_email_sent_at, new.fulfilled_email_refused_at' in p.prosrc) = 0
        from pg_proc p where p.oid = 'public.guard_fulfilled_email_columns()'::regprocedure) then
    raise exception 'W3: guard_fulfilled_email_columns does not refuse, null and carry the refused stamp as it does the other two';
  end if;
  if has_function_privilege('authenticated', 'public.guard_fulfilled_email_columns()', 'execute')
     or has_function_privilege('anon', 'public.guard_fulfilled_email_columns()', 'execute') then
    raise exception 'W3: guard_fulfilled_email_columns is executable by a member';
  end if;
  if not has_column_privilege('authenticated', 'public.orders', 'fulfilled_email_claimed_at', 'SELECT')
     or not has_column_privilege('authenticated', 'public.orders', 'fulfilled_email_sent_at', 'SELECT')
     or not has_column_privilege('authenticated', 'public.orders', 'fulfilled_email_refused_at', 'SELECT') then
    raise exception 'W3: a member cannot read the fulfilled email columns, so the screens cannot say it went';
  end if;
end
$verify_tables$;

notify pgrst, 'reload schema';

commit;
