-- DAVIMART Paystack seller subaccount foundation.
-- Additive only: does not alter existing checkout, payment verification, or payout records.
ALTER TABLE public.seller_payout_accounts
  ADD COLUMN IF NOT EXISTS bank_code text;

CREATE TABLE IF NOT EXISTS public.seller_paystack_accounts (
  seller_id uuid PRIMARY KEY REFERENCES public.profiles(id) ON DELETE CASCADE,
  subaccount_code text UNIQUE,
  status text NOT NULL DEFAULT 'not_registered'
    CHECK (status IN ('not_registered', 'pending', 'active', 'failed')),
  verified_account_name text,
  bank_account_verified_at timestamptz,
  subaccount_created_at timestamptz,
  last_error_code text,
  updated_at timestamptz NOT NULL DEFAULT now(),
  created_at timestamptz NOT NULL DEFAULT now()
);

-- This table contains payment-provider identifiers and verification metadata.
-- No authenticated-user policies: only trusted server-side service_role access.
ALTER TABLE public.seller_paystack_accounts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.seller_paystack_accounts FROM anon, authenticated;
GRANT SELECT, INSERT, UPDATE ON TABLE public.seller_paystack_accounts TO service_role;
