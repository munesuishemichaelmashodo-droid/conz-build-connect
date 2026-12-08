-- Undo for 0196 closure_topup_guard (20261208100000). Forward-safe, no DROP: restores the exact pre-0196 production
-- bodies of account_deletion_blockers (0083, as live on 08/12) and admin_record_closure_refund (0194), turns the top-up
-- block trigger function into a no-op, and restores the previous grants. purchased_credit_total() and
-- admin_account_closure_details() are left in place (super admin / internal only).
begin;
create or replace function public.account_deletion_blockers(_uid uuid)
returns text[]
language sql
stable
security definer
set search_path to 'public'
as $$
  select case when auth.uid() is not null and auth.uid() is distinct from _uid then null else
  array_remove(array[
    case when exists (select 1 from public.wallets where user_id = _uid and balance > 0) then 'wallet_balance_positive' end,
    case when exists (select 1 from public.wallets where user_id = _uid and balance < 0) then 'wallet_balance_owed' end,
    case when exists (select 1 from public.wallets where user_id = _uid and held > 0) then 'commission_held' end,
    case when exists (select 1 from public.wallet_withdrawal_requests where user_id = _uid and status = 'pending') then 'withdrawal_pending' end,
    case when exists (select 1 from public.wallet_topup_requests where user_id = _uid and status = 'pending') then 'topup_pending' end,
    case when exists (select 1 from public.jobs where (customer_id = _uid or driver_id = _uid)
                        and status in ('open', 'accepted', 'in_progress')) then 'active_jobs' end,
    case when exists (select 1 from public.payments where user_id = _uid
                        and (status in ('paid', 'refund_due')
                             or (status = 'initiated' and created_at > now() - interval '72 hours'))) then 'payment_in_progress' end,
    case when exists (select 1 from public.disputes where (raised_by = _uid or against = _uid)
                        and status in ('open', 'investigating')) then 'open_disputes' end
  ], null) end
$$;

create or replace function public.admin_record_closure_refund(_id uuid, _reference text, _note text)
returns public.account_closure_requests language plpgsql security definer set search_path to 'public' as $$
declare
  _r public.account_closure_requests;
  _bal numeric;
  _held numeric;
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

create or replace function public.tg_block_topup_during_closure()
returns trigger language plpgsql security definer set search_path to 'public' as $$
begin
  return new;
end $$;

grant select on public.account_closure_requests to authenticated;
grant select on public.wallets to anon;
grant select on public.wallet_transactions to anon;

-- then remove the record by hand: version 20261208100000 in supabase_migrations.schema_migrations
commit;
