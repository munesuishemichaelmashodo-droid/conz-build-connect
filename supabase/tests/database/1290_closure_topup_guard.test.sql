-- 0196: closure refunds after the 08/12 payment review.
-- Bug: a credited Paynow top-up stays 'paid', and that used to block closure and deletion for good.
-- M1: no new top-ups while a closure is open; the refund never exceeds the amount at request time.
-- L1: only credit bought through top-ups is refunded as cash. L2: the refund destination is super-admin only.
-- L3: anon has no SELECT on wallets / wallet_transactions.
begin;
select plan(24);

select tests.as_owner();
update public.system_settings set value = '100000'::jsonb where key = 'max_wallet_balance';
select set_config('t.drv',   tests.create_driver('cg_driver', 0)::text, true);
select set_config('t.gift',  tests.create_driver('cg_gift', 0)::text, true);
select set_config('t.esc',   tests.create_user('cg_escrow_customer')::text, true);
select set_config('t.admin', tests.create_user('cg_admin', array['admin'])::text, true);
select set_config('t.super', tests.create_user('cg_super', array['super_admin','admin'])::text, true);
with p as (
  insert into public.payments (user_id, type, amount, currency, method, status)
  values (current_setting('t.drv')::uuid, 'topup', 40, 'USD', 'paynow', 'initiated'),
         (current_setting('t.gift')::uuid, 'topup', 10, 'USD', 'paynow', 'initiated')
  returning id)
select public.credit_wallet_from_payment(id) from p;

-- ============================================================ A. a finished top-up no longer blocks anything
select is((select status from public.payments where user_id = current_setting('t.drv')::uuid), 'paid', '1: the top-up is credited and stays paid');
select ok(not ('payment_in_progress' = any(public.account_deletion_blockers(current_setting('t.drv')::uuid))),
          '2: a paid top-up is not a payment in progress (it blocked closure and deletion before 0196)');
insert into public.payments (user_id, job_id, type, amount, currency, method, status)
values (current_setting('t.esc')::uuid, tests.create_job(current_setting('t.esc')::uuid), 'escrow', 50, 'USD', 'paynow', 'initiated');
update public.payments set status = 'paid' where user_id = current_setting('t.esc')::uuid;
select ok('payment_in_progress' = any(public.account_deletion_blockers(current_setting('t.esc')::uuid)),
          '3: a paid job payment (money still held) still blocks');
select tests.login_as(current_setting('t.drv')::uuid);
select set_config('t.req', public.request_account_closure('ecocash', '0771234567')::text, true);
select is((select purchased_credit_at_request from public.account_closure_requests where id = current_setting('t.req')::uuid),
          40.00::numeric, '4: a driver who topped up through Paynow can ask for the refund');

-- ============================================================ B. M1: no top-ups while the closure is open
select tests.as_owner();
select throws_ok(format($$ insert into public.payments (user_id, type, amount, currency, method, status)
                           values (%L, 'topup', 25, 'USD', 'paynow', 'initiated') $$, current_setting('t.drv')),
                 '55000', null, '5: a new Paynow top-up is refused while the closure is open');
select throws_ok(format($$ insert into public.wallet_topup_requests (user_id, amount, method, reference)
                           values (%L, 25, 'ecocash', 'MP-CG-0001') $$, current_setting('t.drv')),
                 '55000', null, '6: a manual top-up request is refused too');
select lives_ok(format($$ insert into public.payments (user_id, type, amount, currency, method, status)
                          values (%L, 'topup', 5, 'USD', 'paynow', 'initiated') $$, current_setting('t.esc')),
                '7: other people can still top up');
-- money arriving anyway (e.g. a late admin credit) is not paid out
update public.wallets set balance = 55 where user_id = current_setting('t.drv')::uuid;
select tests.login_as_mfa(current_setting('t.super')::uuid);
select throws_ok(format($$ select public.admin_record_closure_refund(%L, 'MP-CG-REF1', null) $$, current_setting('t.req')),
                 '55000', null, '8: a balance above the amount at request time is not refunded');
select tests.as_owner();
update public.wallets set balance = 40 where user_id = current_setting('t.drv')::uuid;

-- ============================================================ C. L2: who can read the destination
select tests.login_as(current_setting('t.admin')::uuid);
select is((select count(*) from public.account_closure_requests where id = current_setting('t.req')::uuid)::int, 1,
          '9: a plain admin still sees the request');
select throws_ok($$ select refund_destination from public.account_closure_requests $$, '42501', null,
                 '10: a plain admin cannot read the refund destination');
select throws_ok(format($$ select public.admin_account_closure_details(%L) $$, current_setting('t.req')), '42501', null,
                 '11: a plain admin cannot open the refund details');
select tests.login_as(current_setting('t.drv')::uuid);
select is((select status from public.account_closure_requests where id = current_setting('t.req')::uuid), 'requested',
          '12: the driver still reads their own request (the card uses these columns)');
select tests.login_as(current_setting('t.super')::uuid);
select is(public.admin_account_closure_details(current_setting('t.req')::uuid) ->> 'refund_destination', '0771234567',
          '13: a super admin reads the destination through the details function');
select is((public.admin_account_closure_details(current_setting('t.req')::uuid) ->> 'refundable')::numeric, 40.00::numeric,
          '14: the details show the refundable amount');
select ok(exists (select 1 from public.admin_audit_log where action = 'account_closure_details_viewed'), '15: viewing is logged');

select tests.login_as_mfa(current_setting('t.super')::uuid);
select lives_ok(format($$ select public.admin_record_closure_refund(%L, 'MP-CG-REF2', 'Sent by EcoCash') $$, current_setting('t.req')),
                '16: the purchased balance is refunded');
select is(tests.balance(current_setting('t.drv')::uuid), 0.00::numeric, '17: balance 0 afterwards');
select tests.as_owner();
select is(public.purchased_credit_total(current_setting('t.drv')::uuid), 0.00::numeric, '18: the refund counts against what was bought');

-- ============================================================ D. L1: other credit is not refunded as cash
select tests.login_as_mfa(current_setting('t.super')::uuid);
select public.admin_credit_wallet(current_setting('t.gift')::uuid, 15, 'Goodwill credit for a late payout');
select tests.login_as(current_setting('t.gift')::uuid);
select set_config('t.req2', public.request_account_closure('bank', 'CBZ 0123456789')::text, true);
select tests.login_as_mfa(current_setting('t.super')::uuid);
select throws_ok(format($$ select public.admin_record_closure_refund(%L, 'MP-CG-REF3', null) $$, current_setting('t.req2')),
                 '55000', null, '19: $25 balance with only $10 bought is refused');
select public.admin_credit_wallet(current_setting('t.gift')::uuid, -15, 'Remove goodwill credit before closure refund');
select lives_ok(format($$ select public.admin_record_closure_refund(%L, 'MP-CG-REF3', null) $$, current_setting('t.req2')),
                '20: after the recorded adjustment the bought $10 is refunded');
select tests.as_owner();
select is((select refunded_amount from public.account_closure_requests where id = current_setting('t.req2')::uuid), 10.00::numeric,
          '21: refunded amount is the bought credit');

-- after the closure is no longer open, top-ups work again
select lives_ok(format($$ insert into public.payments (user_id, type, amount, currency, method, status)
                          values (%L, 'topup', 5, 'USD', 'paynow', 'initiated') $$, current_setting('t.drv')),
                '22: top-ups are possible again once the request is closed');

-- ============================================================ E. L3: no anon grant on wallet tables
select ok(not has_table_privilege('anon', 'public.wallets', 'select'), '23: anon has no SELECT on wallets');
select ok(not has_table_privilege('anon', 'public.wallet_transactions', 'select'), '24: anon has no SELECT on wallet_transactions');

select * from finish();
rollback;
