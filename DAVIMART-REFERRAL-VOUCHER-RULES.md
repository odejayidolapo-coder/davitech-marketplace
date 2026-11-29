# DAVIMART Referral and Voucher Rules

Status: design only — not activated.

## Cost and deployment safeguards
- Keep development on the `davimart-free-referrals-vouchers` preview branch.
- Do not create paid Supabase projects or branches.
- Do not run migrations or deploy Edge Function changes to the shared live Supabase project.
- Do not merge to `main` or production without the owner's explicit approval.
- No client-side or localStorage-only voucher balance is real money. The UI must never present simulated credits as redeemable.

## Rewards
- Eligible delivered product purchase: ₦500 voucher.
- Five distinct, newly referred customers with eligible purchases successfully delivered and buyer-confirmed: ₦2,500 referral voucher.
- Unpaid, cancelled, refunded, reversed, service, and property transactions do not qualify.
- Each qualifying purchase and each referral milestone can be rewarded only once.
- A seller's "delivered" status alone is insufficient. The buyer must confirm receipt.

## Redemption threshold
- A voucher may be redeemed only against an eligible product cart subtotal from ₦50,000 through ₦100,000 inclusive.
- Below ₦50,000 or above ₦100,000: reject voucher redemption.
- Recalculate the eligible product subtotal and discount server-side at checkout; never trust browser-submitted totals.

## Funding and accounting
- Rewards must be funded only from commission actually earned and retained by DAVIMART.
- Never deduct a reward from seller proceeds, seller payout, product payment principal, or funds still owed to a seller.
- Maintain an auditable commission/reward ledger and atomically reserve/debit the reward amount.
- If available retained commission is insufficient, keep the reward pending and do not issue a redeemable voucher.
- Do not infer available commission from gross order value or an unverified commission percentage.
- The current marketplace commission configuration was observed as 0% / not configured; therefore no voucher may be activated until a real commission balance exists.

## Required secure implementation before activation
1. Add buyer receipt confirmation with ownership checks and one-time confirmation.
2. Add referral-code ownership, attribution, anti-self-referral and first-time-customer validation.
3. Persist attribution through checkout and order records server-side.
4. Add an auditable commission ledger with safe atomic reward issuance.
5. Add voucher wallet and server-validated checkout redemption, including reservation/release on payment failure and reversal handling.
6. Add buyer and seller share links and referral progress.
7. Test duplicate events, concurrent redemption, unpaid/cancelled/refunded orders, multi-item/multi-seller orders, self-referrals, and insufficient commission.
8. Only then activate the feature after a safe test environment exists and the owner approves any required live database changes.

## Honest UI requirements
- Display real server-backed status only.
- Clearly label pending rewards as pending, not available.
- Never invent balances, referral counts, voucher codes, or successful delivery confirmations.
- If backend functionality is not connected, say the feature is not active yet.
