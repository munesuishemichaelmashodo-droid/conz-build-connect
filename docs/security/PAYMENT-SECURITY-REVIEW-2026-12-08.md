# Payment security review, 08/12/2026

Scope: Paynow top-up and escrow code (`src/lib/paynow.server.ts`, `paynow.functions.ts`, `paynow.reconcile.server.ts`,
`/api/public/paynow-ipn`, `/api/internal/paynow-reconcile`) and the 0194 account-closure refund path. Live grants, RLS
and function bodies were read from production on 08/12 (read-only). Nothing was exploited or changed. Paynow stays as it
is (PR #162 on hold); no live payment test was run.

**Result: no critical or high finding.** One medium and four low findings below; none is exploitable without a
super admin's own action or a Paynow-signed message.

## What holds (checked)

| Check | Evidence |
| --- | --- |
| Callback authenticity | IPN and poll answers are hash-verified (SHA-512 + integration key, constant-time compare); duplicate fields refused so the hashed and used values cannot differ; the initiate response is also verified |
| Binding | `apply_paynow_result` rejects a result whose reference is not the payment id, and any paid amount that is not exactly the stored amount (admins alerted, nothing credited) |
| Idempotency / state machine | Row locked `for update`; credit only from `initiated`; paid/released/refunded → `duplicate_ignored`; closed-then-paid → flagged, never auto-credited; reversals flagged; every result logged in `payment_events` |
| SSRF | Poll URLs restricted to `https://www.paynow.co.zw` / `paynow.co.zw`, redirects refused, 10 s timeout |
| Amount source | Top-up amount validated server-side ($1-$100,000); escrow amount read from the job, never from the client; escrow behind the launch switch (fails closed) |
| Grants | `apply_paynow_result`, `credit_wallet_from_payment`, `mark_escrow_payment_paid`, `expire_stale_paynow_payment`, `paynow_pending_for_reconcile` = service_role only |
| RLS | `payments`, `wallets`, `wallet_transactions`, `account_closure_requests`: SELECT-only policies, no client INSERT/UPDATE/DELETE grants |
| Reconcile endpoint | Shared secret ≥ 32 chars, constant-time compare, inert (503) when unset |
| Closure refund (0194) | Super admin + fresh step-up; refund reference 4-80 chars and unique (unique index, case-insensitive); request locked; refuses while commission is reserved; one ledger line; promo credit forfeited, not paid; second refund refused. Proven again on production 08/12 by a rolled-back test (F1-F6 PASS) |

## Findings

### M1. Top-ups still accepted while an account closure is open
- **Abuse:** a driver asks to close, then tops up again by card or wallet. The refund pays the balance *at refund time*, so the
  new top-up goes back out to the EcoCash/bank destination the driver named. ConZ becomes a pay-in/pay-out route between two
  payment methods (refund to a different person's number is possible), which is the shape regulators and Paynow look for.
- **Fix:** (a) `initiatePaynowTopup` refuses when the user has a `requested` closure; (b) `credit_wallet_from_payment` flags
  (not credits) a top-up that lands while a closure is open or after a refund; (c) `admin_record_closure_refund` pays
  `least(balance, purchased_credit_at_request)` and shows any difference to the super admin.
- **Regression test:** pgTAP: request closure → simulate a paid top-up → refund amount = request snapshot; top-up initiation refused.

### L1. Refundable amount is not limited to purchased credit
- `wallets.balance` also holds admin credits (`admin_credit_wallet`, category `other`) and direct-job dispute refunds (0160).
  A goodwill credit can therefore be refunded as cash. Today only super admins can create those credits, so this is a policy
  question. **Fix:** show the refund screen a breakdown (Paynow top-ups paid minus commission charged vs. other credits); pay only
  the purchased part unless the super admin ticks an override with a reason. **Test:** pgTAP with one top-up + one admin credit.

### L2. Plain admins can read refund destinations
- The `account_closure_requests` read policy lets any admin read `refund_destination` (a mobile-money or bank number), though
  only super admins can act on it. **Fix:** limit the destination column to super admins (column grant or a masked view).
  **Test:** pgTAP as plain admin: destination not readable.

### L3. Table grants for `anon` on `wallets` and `wallet_transactions`
- anon holds SELECT; RLS has no anon policy, so it reads 0 rows. Defence in depth only. **Fix:** `revoke select ... from anon`.
  **Test:** pgTAP `has_table_privilege('anon', ..., 'select')` is false.

### L4. The user's sign-in email is sent to Paynow as `authemail`
- Paynow uses it for its own receipts; it is personal data shared with a processor. Confirm in the Paynow reply whether it is
  required for the web flow, and name Paynow as a processor in the Privacy page (check the current wording).

### Note (not a finding)
- The "10 unfinished top-ups per hour" cap is a count then insert, so parallel calls can pass it slightly. Rate limiting only;
  no money effect.

## Fixes (08/12, PR #169, migration 0196: LIVE 08/12, rolled-back production probe 9/9 PASS)

| Finding | Fix | Test |
| --- | --- | --- |
| Bug found while fixing (worse than M1): `account_deletion_blockers()` counted every `paid` payment as in progress, and a credited Paynow top-up stays `paid`, so any driver who had ever topped up through Paynow could never ask for the closure refund or delete the account | `paid` blocks only job payments; a paid top-up is finished. The 0171/0173 clauses are kept and run only when their tables exist | pgTAP 1290 #1-4; 1280 now funds its drivers through real Paynow top-ups |
| M1 | Trigger refuses new Paynow top-ups and manual top-up requests while a closure is open; refund refused if the balance is above the amount at request time | 1290 #5-8, #22 |
| L1 | Refund refused when the balance is above the credit bought through top-ups (`purchased_credit_total`: paid Paynow + approved manual top-ups - earlier closure refunds); the super admin removes other credit with a recorded adjustment first | 1290 #19-21 |
| L2 | Column grants: only super admins (via the logged `admin_account_closure_details`) read `refund_destination` | 1290 #9-15 |
| L3 | `revoke select` from anon on `wallets`, `wallet_transactions` | 1290 #23-24 |
| L4 | Privacy page now says Paynow receives the amount, a reference and the sign-in email for its receipt; `authemail` kept until Paynow confirms it is optional | wording |

Undo: `supabase/rollbacks/20261208100000_0196_rollback.sql` (no DROP; restores the exact pre-0196 production bodies).
