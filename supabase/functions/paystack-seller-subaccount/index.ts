import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "npm:@supabase/supabase-js@2";

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (body: unknown, status = 200) => new Response(JSON.stringify(body), {
  status, headers: { ...cors, "Content-Type": "application/json" },
});
const norm = (value: string) => value.toLowerCase().replace(/[^a-z0-9]/g, "");

async function paystack(secret: string, path: string, method = "GET", body?: unknown) {
  const response = await fetch("https://api.paystack.co/" + path, {
    method,
    headers: { Authorization: "Bearer " + secret, "Content-Type": "application/json" },
    ...(body ? { body: JSON.stringify(body) } : {}),
  });
  const result = await response.json();
  if (!response.ok || !result.status) {
    const error = new Error(result.message || "Paystack request failed.");
    (error as any).code = result.code || String(response.status);
    throw error;
  }
  return result.data;
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return json({ error: "Method not allowed." }, 405);

  try {
    const auth = req.headers.get("Authorization") || "";
    if (!auth.startsWith("Bearer ")) return json({ error: "Please sign in again." }, 401);

    const url = Deno.env.get("SUPABASE_URL");
    const anon = Deno.env.get("SUPABASE_ANON_KEY");
    const service = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
    const secret = Deno.env.get("PAYSTACK_SECRET_KEY");
    if (!url || !anon || !service || !secret) {
      return json({ error: "Seller payment service is not configured." }, 503);
    }

    const token = auth.slice(7);
    const userClient = createClient(url, anon, { global: { headers: { Authorization: auth } } });
    const { data: authData, error: authError } = await userClient.auth.getUser(token);
    if (authError || !authData.user) return json({ error: "Your session could not be verified." }, 401);

    const admin = createClient(url, service, { auth: { persistSession: false, autoRefreshToken: false } });
    const { data: profile, error: profileError } = await admin.from("profiles")
      .select("id,role,full_name,email,seller_status").eq("id", authData.user.id).maybeSingle();
    if (profileError) throw profileError;
    if (!profile || profile.role !== "admin") return json({ error: "Only DAVIMART administrators can register seller subaccounts." }, 403);

    const body = await req.json();
    if (body.action === "list_banks") {
      const banks = await paystack(secret, "bank?country=nigeria&perPage=100");
      return json({ banks: (banks || []).map((b: any) => ({ name: b.name, code: b.code, active: b.active !== false })) });
    }

    if (body.action !== "register_subaccount") return json({ error: "Unsupported action." }, 400);
    const sellerId = String(body.seller_id || "");
    if (!/^[0-9a-f-]{36}$/i.test(sellerId)) return json({ error: "A valid seller account is required." }, 400);

    const { data: seller, error: sellerError } = await admin.from("profiles")
      .select("id,role,full_name,email,seller_status").eq("id", sellerId).maybeSingle();
    if (sellerError) throw sellerError;
    if (!seller || seller.role !== "seller" || seller.seller_status !== "approved") {
      return json({ error: "Only fully approved sellers can be registered for direct settlement." }, 409);
    }

    const { data: bank, error: bankError } = await admin.from("seller_payout_accounts")
      .select("bank_name,bank_code,account_name,account_number")
      .eq("seller_id", sellerId).maybeSingle();
    if (bankError) throw bankError;
    if (!bank?.bank_code || !bank?.account_number || !bank?.account_name || !bank?.bank_name) {
      return json({ error: "The seller must save their bank name, bank code, account number and account name first." }, 409);
    }

    const { data: existing, error: existingError } = await admin.from("seller_paystack_accounts")
      .select("subaccount_code,status").eq("seller_id", sellerId).maybeSingle();
    if (existingError) throw existingError;
    if (existing?.subaccount_code && existing.status === "active") {
      return json({ ok: true, already_registered: true, status: "active" });
    }

    const resolved = await paystack(secret,
      "bank/resolve?account_number=" + encodeURIComponent(bank.account_number) +
      "&bank_code=" + encodeURIComponent(bank.bank_code));
    if (norm(String(resolved.account_name || "")) !== norm(String(bank.account_name))) {
      await admin.from("seller_paystack_accounts").upsert({
        seller_id: sellerId, status: "failed", last_error_code: "ACCOUNT_NAME_MISMATCH", updated_at: new Date().toISOString()
      }, { onConflict: "seller_id" });
      return json({ error: "The bank account name does not match the seller's saved account name. Please correct the details before registration." }, 409);
    }

    const created = await paystack(secret, "subaccount", "POST", {
      business_name: String(seller.full_name || bank.account_name).slice(0, 100),
      settlement_bank: String(bank.bank_code),
      account_number: String(bank.account_number),
      percentage_charge: 5,
      primary_contact_email: seller.email || authData.user.email || undefined,
      metadata: { davimart_seller_id: sellerId, commission_rate: 5 },
    });

    const { error: saveError } = await admin.from("seller_paystack_accounts").upsert({
      seller_id: sellerId,
      subaccount_code: created.subaccount_code,
      status: "active",
      verified_account_name: resolved.account_name,
      bank_account_verified_at: new Date().toISOString(),
      subaccount_created_at: new Date().toISOString(),
      last_error_code: null,
      updated_at: new Date().toISOString(),
    }, { onConflict: "seller_id" });
    if (saveError) throw saveError;

    return json({ ok: true, status: "active", message: "Seller subaccount registered. Checkout has not been changed; direct settlement is not active until split checkout is separately tested and enabled." });
  } catch (error) {
    console.error("paystack-seller-subaccount:", error);
    return json({ error: error instanceof Error ? error.message : "Seller subaccount registration failed." }, 400);
  }
});
