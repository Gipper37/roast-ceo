-- a fulfilled email is stamped on its order
--
-- WHAT WAS WRONG
--  Nothing on an order said whether its one shipped, delivered or picked-up email had
--  been attempted, had gone out, or had been refused. A second status move could email
--  the customer again, and an order whose email the provider refused could not be told
--  from one nobody had tried to email, nor from one the server never sent because it
--  could not check whether it may.
--
-- WHAT THIS DOES
--  1. orders.fulfilled_email_claimed_at, fulfilled_email_sent_at and
--     fulfilled_email_refused_at, with a CHECK that a sent stamp needs a claim, and
--     fulfilled_email_refused_reason: 'provider_refused' (the provider refused it outright)
--     or 'could_not_check' (the server could not tell whether it may send, so it sent
--     nothing), with a CHECK that it is set exactly when the refused stamp is, so the two
--     are written and cleared together. All four are NULL with no default and no
--     backfill, so every existing order reads as never attempted and is offered nothing.
--     The server claims before it sends, stamps sent when the provider accepts, and on a
--     definite refusal stamps refused with its reason and releases the claim. Send the
--     shipped email is offered only when nothing was sent and the claim is stale or a
--     refusal is stamped.
--  2. orders grants UPDATE to authenticated on the whole relation and has no column ACL,
--     so the four columns inherit the table grant. zzz_guard_fulfilled_email (BEFORE
--     INSERT OR UPDATE OF the four) is what keeps them the server's:
--       a member's write of any of them is refused (42501);
--       a member's insert nulls all four, so a duplicated order is emailed afresh;
--       a reissue (supersedes_invoice_number) carries the original's four, so the
--       replacement is not emailed a second time;
--       the server's own connection (no JWT) writes them.
--  This is its own migration so that no transaction holds AccessExclusiveLock on orders
--  together with companies or shop_config (migration 2 says why). Nothing here reads
--  either.
--
-- HOW IT IS PROVED
--  W3 below: the four columns and their types, the three CHECKs (the reason's two by their
--  whole text), a trigger that hears exactly the four, a guard that refuses, nulls and
--  carries the refused stamp and its reason as it does the other two (each by its whole
--  lines, found once), no member EXECUTE on the guard, and member SELECT on all four.
--  On the rehearsal copy, as on prod: orders grants authenticated arwdxm on the table and
--  has no column ACL, and the new columns carry none, so a member reads and writes them
--  through the table grant (the guard is what refuses) and anon has no SELECT.
--  Rehearsed 2026-12-13 on two fresh copies of the prod-schema template, applied as
--  postgres with ON_ERROR_STOP: exit 0 and one COMMIT on each. With the reason, 2026-12-14,
--  twice from scratch in version order with 20261213000001, 02 and 04 and 20261214000002
--  and 03: exit 0 and one COMMIT on each file. ADD COLUMN is the only statement that takes
--  ACCESS EXCLUSIVE on orders, and the only one under that lock that reads a row: the one
--  scan that validates the three CHECKs.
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
--  The reason, 2026-12-14, on a copy of the template with 20261213000001 and 02 before it,
--  each case in a transaction that rolled back: the server writes all four; a member's
--  update of the claim, of the refusal with its reason, and of the reason alone is refused
--  42501 and the reason stands, while the same member updates order_notes on that row and
--  reads the reason; a member's insert nulls all four (the server's keeps them); a reissue
--  carries the reason with the refusal; on the server's own connection a refusal with no
--  reason, a reason with no refusal, and a reason outside the two words are refused 23514,
--  and a refusal with could_not_check, then both cleared together, are written. 13 checks
--  and 3 controls, all as expected. Each of these edits fails its case: the reason left
--  out of the trigger's column list, or out of the guard's refusal (the member's update of
--  the reason goes through); left set on a member's insert, or not carried on a reissue
--  (the insert is refused 23514); the pairing CHECK written one way; the word CHECK
--  removed. Each of these edits raises W3: those four guard and trigger edits, a third
--  word allowed, the pairing written one way, the reason typed varchar(40), and orders'
--  SELECT narrowed to column grants without it.
--
-- ROLLBACK (no down file; never edit this once applied):
--  After the app stops reading them:
--    drop trigger zzz_guard_fulfilled_email on public.orders;
--    drop function public.guard_fulfilled_email_columns();
--    alter table public.orders drop constraint orders_fulfilled_email_sent_needs_claim,
--      drop constraint orders_fulfilled_email_refused_reason_known,
--      drop constraint orders_fulfilled_email_refused_with_reason,
--      drop column fulfilled_email_refused_reason,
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
                                    'fulfilled_email_refused_at', 'fulfilled_email_refused_reason')) then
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
--    COMMIT, so only the guard and the catalog checks follow it. The three CHECKs are
--    validated in one scan of orders, about 16.8k rows on prod, whose new columns are all
--    NULL. The refused stamp is what lets the order page offer Send the shipped email
--    only where a send was attempted, and its reason says why it did not go out.
alter table public.orders
  add column fulfilled_email_claimed_at     timestamptz,
  add column fulfilled_email_sent_at        timestamptz,
  add column fulfilled_email_refused_at     timestamptz,
  add column fulfilled_email_refused_reason text,
  add constraint orders_fulfilled_email_sent_needs_claim
    check (fulfilled_email_sent_at is null or fulfilled_email_claimed_at is not null),
  add constraint orders_fulfilled_email_refused_reason_known
    check (fulfilled_email_refused_reason in ('provider_refused', 'could_not_check')),
  add constraint orders_fulfilled_email_refused_with_reason
    check ((fulfilled_email_refused_at is null) = (fulfilled_email_refused_reason is null));
comment on column public.orders.fulfilled_email_claimed_at is
  'When the one shipped, delivered or picked-up email for this order was claimed. Written only on the server''s own connection (zzz_guard_fulfilled_email). Released when no send was attempted or the provider refused it outright (a refusal is also stamped in fulfilled_email_refused_at); kept when the send timed out or its outcome is unknown, until a person uses Send the shipped email. A claim alone never means the email went out.';
comment on column public.orders.fulfilled_email_sent_at is
  'When the email provider accepted the shipped, delivered or picked-up email to the primary recipient. NULL with a claim means it was attempted and may not have gone out. A deliberate resend of the invoice is the invoice send, never this.';
comment on column public.orders.fulfilled_email_refused_reason is
  'Why the shipped, delivered or picked-up email did not go out, set with fulfilled_email_refused_at and cleared with it (orders_fulfilled_email_refused_with_reason): provider_refused, the email provider refused it outright; could_not_check, the server could not tell whether it may send (a failed read), so it sent nothing. Written only on the server''s own connection (zzz_guard_fulfilled_email).';
comment on column public.orders.fulfilled_email_refused_at is
  'When the email provider last refused the shipped, delivered or picked-up email outright (any 4xx, or a 429 or 5xx after the retry). Written only on the server''s own connection (zzz_guard_fulfilled_email), as the claim is released. With fulfilled_email_sent_at NULL it records that a send was attempted and did not go out, which is what offers Send the shipped email once the claim is gone. An order nobody tried to email has no claim, no sent stamp and no refusal, and is offered nothing.';

create function public.guard_fulfilled_email_columns()
returns trigger
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $$
begin
  -- Reads: auth.uid(); OLD/NEW.fulfilled_email_claimed_at, fulfilled_email_sent_at,
  --   fulfilled_email_refused_at and fulfilled_email_refused_reason; NEW.company_id and
  --   NEW.supersedes_invoice_number; on insert, the superseded order's four stamps (same
  --   company, invoice_number = NEW.supersedes_invoice_number).
  -- Writes: the four stamps on a member's insert, and nothing else.
  if auth.uid() is null then
    return new;   -- the server's own connection, the only writer of these columns
  end if;
  if tg_op = 'INSERT' then
    -- A copy has not been emailed, unless it is the reissue of an order that was. The
    -- replacement carries the original's stamps, so marking it delivered again does not
    -- email the customer a second time. Read here, never taken from the caller.
    new.fulfilled_email_claimed_at     := null;
    new.fulfilled_email_sent_at        := null;
    new.fulfilled_email_refused_at     := null;
    new.fulfilled_email_refused_reason := null;
    if new.supersedes_invoice_number is not null then
      select o.fulfilled_email_claimed_at, o.fulfilled_email_sent_at, o.fulfilled_email_refused_at,
             o.fulfilled_email_refused_reason
        into new.fulfilled_email_claimed_at, new.fulfilled_email_sent_at, new.fulfilled_email_refused_at,
             new.fulfilled_email_refused_reason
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
     or new.fulfilled_email_refused_at is distinct from old.fulfilled_email_refused_at
     or new.fulfilled_email_refused_reason is distinct from old.fulfilled_email_refused_reason then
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
                             fulfilled_email_refused_at, fulfilled_email_refused_reason on public.orders
  for each row
  execute function public.guard_fulfilled_email_columns();

-- 2. Table postconditions. Catalog reads only, while the lock is held.
do $verify_tables$
begin
  -- W3. The fulfilled stamps: the three time stamps and the refusal's reason, the CHECKs,
  --     the guard that keeps members off all four, and the read the screens need. Raises
  --     if the table grant were ever narrowed to column grants without these columns, if
  --     the trigger's UPDATE OF list misses one of them (a member could then write it in a
  --     statement that names only that column), if the guard's refusal, insert or reissue
  --     does not handle the refused stamp or its reason as it does the other two, or if a
  --     refusal could be stamped with no reason, or a reason with no refusal.
  if (select count(*) from information_schema.columns
       where table_schema = 'public' and table_name = 'orders'
         and column_name in ('fulfilled_email_claimed_at', 'fulfilled_email_sent_at',
                             'fulfilled_email_refused_at')
         and data_type = 'timestamp with time zone' and is_nullable = 'YES') <> 3 then
    raise exception 'W3: the fulfilled email columns are missing or mistyped';
  end if;
  if not exists (select 1 from information_schema.columns
                  where table_schema = 'public' and table_name = 'orders'
                    and column_name = 'fulfilled_email_refused_reason'
                    and data_type = 'text' and is_nullable = 'YES' and column_default is null) then
    raise exception 'W3: fulfilled_email_refused_reason is missing or mistyped';
  end if;
  if not exists (select 1 from pg_constraint
                  where conrelid = 'public.orders'::regclass
                    and conname = 'orders_fulfilled_email_sent_needs_claim' and contype = 'c') then
    raise exception 'W3: the sent-needs-claim CHECK is missing';
  end if;
  -- The reason's two CHECKs, by their whole text: a reason outside the two, and a refusal
  -- and a reason that are not set and cleared together, are refused.
  if (select count(*) from pg_constraint c
       where c.conrelid = 'public.orders'::regclass and c.contype = 'c' and c.convalidated
         and ((c.conname = 'orders_fulfilled_email_refused_reason_known'
               and pg_get_constraintdef(c.oid) = 'CHECK ((fulfilled_email_refused_reason = ANY (ARRAY[''provider_refused''::text, ''could_not_check''::text])))')
           or (c.conname = 'orders_fulfilled_email_refused_with_reason'
               and pg_get_constraintdef(c.oid) = 'CHECK (((fulfilled_email_refused_at IS NULL) = (fulfilled_email_refused_reason IS NULL)))'))) <> 2 then
    raise exception 'W3: the refused reason is not limited to provider_refused and could_not_check, or not set and cleared with the refused stamp';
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
                    -- the UPDATE OF list is exactly the four stamps (tgattr is a
                    -- 0-based int2vector; unnest reads it whatever its base)
                    and (select array_agg(x order by x) from unnest(t.tgattr::int2[]) x)
                        = (select array_agg(a.attnum order by a.attnum) from pg_attribute a
                            where a.attrelid = 'public.orders'::regclass
                              and a.attname in ('fulfilled_email_claimed_at', 'fulfilled_email_sent_at',
                                                'fulfilled_email_refused_at', 'fulfilled_email_refused_reason'))) then
    raise exception 'W3: zzz_guard_fulfilled_email is missing, not before insert and update, or does not hear all four stamps';
  end if;
  -- Each anchor is the guard's whole line, or lines, for that stamp, found exactly once.
  if (select bool_or((length(p.prosrc) - length(replace(p.prosrc, v.anchor, ''))) / length(v.anchor) <> 1)
        from pg_proc p,
             (values ('     or new.fulfilled_email_refused_at is distinct from old.fulfilled_email_refused_at' || chr(10)
                      || '     or new.fulfilled_email_refused_reason is distinct from old.fulfilled_email_refused_reason then' || chr(10)),
                     ('    new.fulfilled_email_refused_at     := null;' || chr(10)
                      || '    new.fulfilled_email_refused_reason := null;' || chr(10)),
                     ('      select o.fulfilled_email_claimed_at, o.fulfilled_email_sent_at, o.fulfilled_email_refused_at,' || chr(10)
                      || '             o.fulfilled_email_refused_reason' || chr(10)
                      || '        into new.fulfilled_email_claimed_at, new.fulfilled_email_sent_at, new.fulfilled_email_refused_at,' || chr(10)
                      || '             new.fulfilled_email_refused_reason' || chr(10))) v(anchor)
       where p.oid = 'public.guard_fulfilled_email_columns()'::regprocedure) then
    raise exception 'W3: guard_fulfilled_email_columns does not refuse, null and carry the refused stamp and its reason as it does the other two';
  end if;
  if has_function_privilege('authenticated', 'public.guard_fulfilled_email_columns()', 'execute')
     or has_function_privilege('anon', 'public.guard_fulfilled_email_columns()', 'execute') then
    raise exception 'W3: guard_fulfilled_email_columns is executable by a member';
  end if;
  if not has_column_privilege('authenticated', 'public.orders', 'fulfilled_email_claimed_at', 'SELECT')
     or not has_column_privilege('authenticated', 'public.orders', 'fulfilled_email_sent_at', 'SELECT')
     or not has_column_privilege('authenticated', 'public.orders', 'fulfilled_email_refused_at', 'SELECT')
     or not has_column_privilege('authenticated', 'public.orders', 'fulfilled_email_refused_reason', 'SELECT') then
    raise exception 'W3: a member cannot read the fulfilled email columns, so the screens cannot say it went, or why not';
  end if;
end
$verify_tables$;

notify pgrst, 'reload schema';

commit;
