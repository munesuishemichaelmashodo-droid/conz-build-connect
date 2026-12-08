-- 0196 closure_topup_guard
-- Fixes from docs/security/PAYMENT-SECURITY-REVIEW-2026-12-08.md (M1, L1, L2, L3) plus a bug found while fixing them.
--
-- BUG (found 08/12): a credited Paynow top-up keeps payments.status = 'paid' for good, and account_deletion_blockers()
--   counted every 'paid' payment as "payment_in_progress". So a driver who had EVER topped up through Paynow could
--   neither ask for a closure refund (0194) nor delete the account. 'paid' now blocks only job payments (escrow /
--   job_payment, where 'paid' means money is still held); a paid top-up is finished. The 0171/0173 clauses (provider
--   payables, recoveries) are kept, checked only when their tables exist, so this one definition is right both on
--   production (0171/0173 not applied) and on the test stack (all applied).
-- M1: no new top-up (Paynow or manual request) while a closure request is open: the refund would send the new money
--   straight back out to the destination the driver named (a pay-in/pay-out route).
-- M1 + L1: admin_record_closure_refund refuses when the balance is above the amount recorded at request time, or above
--   the credit the driver actually bought (paid Paynow top-ups + approved manual top-ups - earlier closure refunds).
--   Goodwill/admin credit is never refunded as cash by accident: a super admin first removes it with a recorded
--   adjustment, or declines the request.
-- L2: the refund destination (mobile-money / bank number) is readable only by super admins, through
--   admin_account_closure_details() (logged). Other columns keep their current readers.
-- L3: anon loses its unused SELECT grant on wallets and wallet_transactions (RLS already returned no rows).
-- No DROP, no DELETE, no data or settings written. Undo: supabase/rollbacks/20261208100000_0196_rollback.sql.

-- ---------------------------------------------------------------- deletion blockers: a paid top-up is finished
create or replace function public.account_deletion_blockers(_uid uuid)
returns text[]
language plpgsql
stable
security definer
set search_path to 'public'
as $$
declare
  _b text[] := '{}';
begin
  if auth.uid() is not null and auth.uid() is distinct from _uid then
    return null;
  end if;
  if exists (select 1 from public.wallets where user_id = _uid and balance > 0) then _b := array_append(_b, 'wallet_balance_positive'); end if;
  if exists (select 1 from public.wallets where user_id = _uid and balance < 0) then _b := array_append(_b, 'wallet_balance_owed'); end if;
  if exists (select 1 from public.wallets where user_id = _uid and held > 0) then _b := array_append(_b, 'commission_held'); end if;
  if exists (select 1 from public.wallet_withdrawal_requests where user_id = _uid and status = 'pending') then
    _b := array_append(_b, 'withdrawal_pending');
  end if;
  if exists (select 1 from public.wallet_topup_requests where user_id = _uid and status = 'pending') then
    _b := array_append(_b, 'topup_pending');
  end if;
  if exists (select 1 from public.jobs where (customer_id = _uid or driver_id = _uid)
               and status in ('open', 'accepted', 'in_progress')) then
    _b := array_append(_b, 'active_jobs');
  end if;
  if exists (select 1 from public.payments where user_id = _uid
               and (status = 'refund_due'
                    or (status = 'paid' and type <> 'topup')
                    or (status = 'initiated' and created_at > now() - interval '72 hours'))) then
    _b := array_append(_b, 'payment_in_progress');
  end if;
  if exists (select 1 from public.disputes where (raised_by = _uid or against = _uid)
               and status in ('open', 'investigating')) then
    _b := array_append(_b, 'open_disputes');
  end if;
  -- (0171) earnings still owed to a driver on provider-paid jobs
  if to_regclass('public.driver_payables') is not null then
    if exists (select 1 from public.driver_payables where driver_id = _uid
                 and status in ('payable', 'held', 'payout_pending')) then
      _b := array_append(_b, 'earnings_owed');
    end if;
  end if;
  -- (0173) money a driver still owes back after a refund on a job they were already paid for
  if to_regclass('public.driver_recoveries') is not null then
    if exists (select 1 from public.driver_recoveries where driver_id = _uid and status = 'open') then
      _b := array_append(_b, 'recovery_open');
    end if;
  end if;
  return _b;
end $$;
revoke all on function public.account_deletion_blockers(uuid) from public, anon;
grant execute on function public.account_deletion_blockers(uuid) to authenticated, service_role;

-- ---------------------------------------------------------------- M1: no top-ups while a closure is open
create or replace function public.tg_block_topup_during_closure()
returns trigger language plpgsql security definer set search_path to 'public' as $$
begin
  if tg_table_name = 'payments' then
    if new.type <> 'topup' then return new; end if;
  end if;
  if exists (select 1 from public.account_closure_requests where user_id = new.user_id and status = 'requested') then
    raise exception 'You asked to close your account, so top-ups are paused. Cancel the closure request to top up again.'
      using errcode = '55000';
  end if;
  return new;
end $$;
revoke all on function public.tg_block_topup_during_closure() from public, anon, authenticated;

create or replace trigger trg_payments_block_topup_during_closure
  before insert on public.payments
  for each row execute function public.tg_block_topup_during_closure();
create or replace trigger trg_topup_requests_block_during_closure
  before insert on public.wallet_topup_requests
  for each row execute function public.tg_block_topup_during_closure();

-- ---------------------------------------------------------------- L1: credit the driver actually bought
create or replace function public.purchased_credit_total(_uid uuid)
returns numeric language sql stable security definer set search_path to 'public' as $$
  select greatest(0,
           coalesce((select sum(amount) from public.payments
                      where user_id = _uid and type = 'topup' and status = 'paid'), 0)
         + coalesce((select sum(amount) from public.wallet_topup_requests
                      where user_id = _uid and status = 'approved'), 0)
         - coalesce((select sum(refunded_amount) from public.account_closure_requests
                      where user_id = _uid and status = 'refunded'), 0))
$$;
revoke all on function public.purchased_credit_total(uuid) from public, anon, authenticated;

-- ---------------------------------------------------------------- M1 + L1: refund only what was requested and bought
create or replace function public.admin_record_closure_refund(_id uuid, _reference text, _note text)
returns public.account_closure_requests language plpgsql security definer set search_path to 'public' as $$
declare
  _r public.account_closure_requests;
  _bal numeric;
  _held numeric;
  _bought numeric;
  _tx public.wallet_transactions;
  _ref text := nullif(btrim(coalesce(_reference, '')), '');
begin
  if not public.has_role(auth.uid(), 'super_admin') then
    raise exception 'Only a super admin can record a closure refund.' using errcode = '42501';
  end if;
  perform public.require_aal2();
  if _ref is null or length(_ref) not between 4 and 80 then
    raise exception 'Give the transaction reference of the refund you sent.' using errcode = '22023';
  end if;
  select * into _r from public.account_closure_requests where id = _id for update;
  if not found or _r.status <> 'requested' then
    raise exception 'This closure request is not open.' using errcode = '55000';
  end if;
  if exists (select 1 from public.account_closure_requests where lower(btrim(refund_reference)) = lower(_ref)) then
    raise exception 'That reference was already used for another refund.' using errcode = '23505';
  end if;
  select balance, coalesce(held, 0) + coalesce(withdrawal_reserved, 0) into _bal, _held
    from public.wallets where user_id = _r.user_id for update;
  if coalesce(_bal, 0) <= 0 then raise exception 'There is no purchased credit left to refund.' using errcode = '55000'; end if;
  if _held > 0 then raise exception 'Commission is still reserved on this account.' using errcode = '55000'; end if;
  if _bal > _r.purchased_credit_at_request then
    raise exception 'The balance ($%) went up after the request ($%). Decline this request and ask the driver to request again.',
      to_char(_bal, 'FM999999990.00'), to_char(_r.purchased_credit_at_request, 'FM999999990.00') using errcode = '55000';
  end if;
  _bought := public.purchased_credit_total(_r.user_id);
  if _bal > _bought then
    raise exception 'Only $% of this balance was bought through top-ups; the rest ($%) is other credit. Remove it with a recorded adjustment first, or decline the request.',
      to_char(_bought, 'FM999999990.00'), to_char(_bal - _bought, 'FM999999990.00') using errcode = '55000';
  end if;

  _tx := public.admin_apply_wallet_change(_r.user_id, -_bal, 'refund'::public.wallet_adjustment_category,
           format('Account closure refund of unused purchased Commission Credit, reference %s', _ref));

  update public.account_closure_requests
     set status = 'refunded', refunded_amount = _bal, refund_reference = _ref, wallet_transaction_id = _tx.id,
         decision_note = nullif(btrim(coalesce(_note, '')), ''), processed_by = auth.uid(), processed_at = now()
   where id = _id
   returning * into _r;
  perform public.log_admin_action('account_closure_refunded',
    jsonb_build_object('amount', _bal, 'method', _r.refund_method, 'promo_forfeited', _r.promo_forfeited),
    coalesce(_r.decision_note, 'Account closure refund'), _r.id, _r.user_id);
  return _r;
end $$;
revoke all on function public.admin_record_closure_refund(uuid, text, text) from public, anon;
grant execute on function public.admin_record_closure_refund(uuid, text, text) to authenticated;

-- ---------------------------------------------------------------- L2: destination for super admins only
revoke select on public.account_closure_requests from authenticated;
grant select (id, user_id, status, purchased_credit_at_request, promo_forfeited, refund_method, refunded_amount,
              refund_reference, wallet_transaction_id, decision_note, processed_by, processed_at, created_at, cancelled_at)
  on public.account_closure_requests to authenticated;

create or replace function public.admin_account_closure_details(_id uuid)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare
  _r public.account_closure_requests;
  _bal numeric;
  _bought numeric;
begin
  if not public.has_role(auth.uid(), 'super_admin') then
    raise exception 'Only a super admin can see refund details.' using errcode = '42501';
  end if;
  select * into _r from public.account_closure_requests where id = _id;
  if not found then raise exception 'Closure request not found.' using errcode = 'P0002'; end if;
  select balance into _bal from public.wallets where user_id = _r.user_id;
  _bought := public.purchased_credit_total(_r.user_id);
  perform public.log_admin_action('account_closure_details_viewed', jsonb_build_object('status', _r.status),
    'Viewed closure refund details', _r.id, _r.user_id);
  return jsonb_build_object(
    'id', _r.id, 'status', _r.status, 'refund_method', _r.refund_method, 'refund_destination', _r.refund_destination,
    'balance_now', coalesce(_bal, 0), 'credit_at_request', _r.purchased_credit_at_request,
    'bought_through_topups', _bought,
    'refundable', greatest(0, least(coalesce(_bal, 0), _r.purchased_credit_at_request, _bought)),
    'promo_forfeited', _r.promo_forfeited);
end $$;
revoke all on function public.admin_account_closure_details(uuid) from public, anon;
grant execute on function public.admin_account_closure_details(uuid) to authenticated;

-- ---------------------------------------------------------------- L3: no anon grant on wallet tables
revoke select on public.wallets from anon;
revoke select on public.wallet_transactions from anon;
