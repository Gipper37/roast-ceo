-- a checkout challenge on a saved card is remembered
--
-- WHAT WAS WRONG. Shop checkout asks reCAPTCHA how likely the buyer is a person
-- before it charges a saved card. A score in the middle band ("challenge")
-- refuses the saved card and asks the buyer to type their card in, because a
-- saved card has no CVV and no 3-D Secure to fall back on. Nothing on the
-- server remembered that answer: the browser was told, and a script holding a
-- buyer's session could pick the saved card again and retry until a score came
-- back in the "allow" band.
--
-- WHAT THIS DOES. One row per buyer (company + customer) saying when checkout
-- last challenged a saved card for them. Checkout writes it on a challenge, and
-- for 24 hours after that it offers no saved cards to that buyer and refuses one
-- if it is sent anyway: they type the card, which runs the full card form. One
-- row per customer (the primary key), overwritten on each challenge, so the
-- table never grows past the number of customers and needs no prune.
--
-- WHO READS IT. The server only, through createAdminClient(). RLS on, no
-- policy, and every privilege revoked from public, anon and authenticated: a
-- new table in public is granted to authenticated by the prod default ACL
-- ([[gotcha_a_new_table_in_public_grants_authenticated_by_default]]), and RLS
-- with no policy plus a surviving grant is still a table a tenant role can be
-- pointed at.
--
-- THE APP CAN SHIP FIRST AND FAILS CLOSED. Until this lands, checkout's read of
-- the table fails (42P01), and a failed read refuses the saved card the same
-- way a recent challenge does: the buyer types their card. Nothing is charged
-- on a guess, and /dev/errors names this file.
--
-- PROOF. The verify block below raises unless: the table has exactly these
-- columns, RLS is on, there is no policy, and neither anon nor authenticated
-- holds any of the six table privileges (a 2 x 6 cross join, with a control on
-- the join's size). Rehearsed on a local copy, applied as postgres, with
-- controls that hand authenticated SELECT and add a policy and watch it raise.

begin;

set local lock_timeout = '5s';

create table if not exists public.saved_card_challenges (
  company_id    text        not null references public.companies(company_id) on delete cascade,
  customer_id   text        not null references public.customers(customer_id) on delete cascade,
  challenged_at timestamptz not null default now(),
  primary key (company_id, customer_id)
);

alter table public.saved_card_challenges enable row level security;
revoke all on table public.saved_card_challenges from public, anon, authenticated;

comment on table public.saved_card_challenges is
  'When shop checkout last gave a buyer a reCAPTCHA challenge on a saved card. For 24 hours after, '
  'checkout offers that buyer no saved cards and refuses one if sent: they type the card. One row per '
  'customer, overwritten on each challenge. Server only (createAdminClient); no tenant role is granted it.';

do $verify$
declare
  v_n   integer;
  v_txt text;
begin
  select string_agg(attname, ',' order by attnum) into v_txt
    from pg_attribute
   where attrelid = 'public.saved_card_challenges'::regclass
     and attnum > 0 and not attisdropped;
  if v_txt is distinct from 'company_id,customer_id,challenged_at' then
    raise exception 'saved_card_challenges does not have the columns this file declares (an earlier copy of the table is in the way): %', coalesce(v_txt, '<none>');
  end if;

  select count(*) into v_n
    from pg_class c join pg_namespace n on n.oid = c.relnamespace
   where n.nspname = 'public' and c.relname = 'saved_card_challenges' and c.relrowsecurity;
  if v_n <> 1 then
    raise exception 'saved_card_challenges should have row level security on';
  end if;

  select count(*) into v_n
    from pg_policies
   where schemaname = 'public' and tablename = 'saved_card_challenges';
  if v_n <> 0 then
    raise exception 'saved_card_challenges should have NO policy (server only), found %', v_n;
  end if;

  -- Every privilege the prod default ACL hands out, for both tenant roles.
  -- CROSS JOIN, not two unnest()s in one select list (those zip in lockstep).
  select count(*), string_agg(r || '.' || p, ', ' order by r, p)
    into v_n, v_txt
    from unnest(array['anon','authenticated']) as r
   cross join unnest(array['select','insert','update','delete','references','maintain']) as p
   where has_table_privilege(r, 'public.saved_card_challenges', p);
  if v_n <> 0 then
    raise exception 'tenant roles still reach saved_card_challenges: %', v_txt;
  end if;

  -- Control on the control: the join really is 2 x 6.
  select count(*) into v_n
    from unnest(array['anon','authenticated']) as r
   cross join unnest(array['select','insert','update','delete','references','maintain']) as p;
  if v_n <> 12 then
    raise exception 'the privilege check graded % pairs, not 12', v_n;
  end if;
end
$verify$;

commit;
