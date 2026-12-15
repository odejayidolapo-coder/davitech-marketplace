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
Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return json({ error: "Method not allowed" }, 405);
  try {
    const secret = Deno.env.get("PAYSTACK_SECRET_KEY");
    const url = Deno.env.get("SUPABASE_URL");
    const anon = Deno.env.get("SUPABASE_ANON_KEY");
    const service = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
    if (!secret || !url || !anon || !service) return json({ error: "Payment service is not configured yet." }, 503);
    const auth = req.headers.get("Authorization") || "";
    if (!auth.startsWith("Bearer ")) return json({ error: "Please sign in before checkout." }, 401);
    const userClient = createClient(url, anon, { global: { headers: { Authorization: auth } } });
    const token = auth.slice(7);
    const { data: authData, error: authError } = await userClient.auth.getUser(token);
    if (authError || !authData.user) return json({ error: "Your session has expired. Please sign in again." }, 401);
    const user = authData.user;
    const body = await req.json();
    const items = Array.isArray(body.items) ? body.items : [];
    const customerName = String(body.customer_name || "").trim().slice(0, 100);
    const phone = String(body.customer_phone || "").trim().slice(0, 30);
    const address = String(body.delivery_address || "").trim().slice(0, 500);
    const voucherCode = String(body.voucher_code || "").trim().toUpperCase();
    const callbackUrl = String(body.callback_url || "");
    if (!items.length || items.length > 30) return json({ error: "Your cart is empty or contains too many items." }, 400);
    if (!customerName || phone.length < 7 || address.length < 8) return json({ error: "Enter your name, phone number and full delivery address." }, 400);
    if (callbackUrl !== "https://davitech-marketplace-odejayidolapo-coder.vercel.app/checkout.html") return json({ error: "Payment return URL is not an approved DAVIMART checkout address." }, 400);
    const clean = new Map<string, number>();
    for (const row of items) {
      const id = String(row.id || "");
      const quantity = Number(row.quantity);
      if (!/^[0-9a-f-]{36}$/i.test(id) || !Number.isInteger(quantity) || quantity < 1 || quantity > 99) return json({ error: "A cart item is invalid." }, 400);
      clean.set(id, Math.min(99, (clean.get(id) || 0) + quantity));
    }
    const admin = createClient(url, service, { auth: { persistSession: false, autoRefreshToken: false } });
    const ids = [...clean.keys()];
    const { data: listings, error: listError } = await admin.from("listings")
      .select("id,seller_id,title,price,image_url,listing_type,status,listing_details")
      .in("id", ids).eq("status", "approved").eq("listing_type", "product");
    if (listError) throw listError;
    if (!listings || listings.length !== ids.length) return json({ error: "One or more products are no longer available. Refresh your cart." }, 409);
    let subtotal = 0;
    const orderLines = listings.map((item: any) => {
      const quantity = clean.get(item.id)!;
      const stock = Math.max(0, Math.floor(Number(item.listing_details?.stock_quantity ?? 1) || 0));
      if (quantity > stock) throw new Error(`Only ${stock} unit(s) of ${item.title || "this product"} are currently available. Please update your cart.`);
      const details = item.listing_details || {};
      const storedPrice = Number(item.price);
      const originalPrice = Number(details.original_price || 0);
      const hasSaleWindow = Boolean(details.flash_sale_starts_at || details.flash_sale_ends_at);
      const saleStart = Date.parse(details.flash_sale_starts_at || "");
      const saleEnd = Date.parse(details.flash_sale_ends_at || "");
      const validSaleWindow = Number.isFinite(saleStart) && Number.isFinite(saleEnd) && saleStart > 0 && saleEnd > saleStart;
      const saleActive = validSaleWindow && Date.now() >= saleStart && Date.now() < saleEnd && originalPrice > storedPrice && storedPrice > 0;
      const currentPrice = hasSaleWindow && !saleActive && originalPrice > storedPrice ? originalPrice : storedPrice;
      const price = Math.round(currentPrice * 100) / 100;
      if (!Number.isFinite(price) || price < 0 || !item.seller_id) throw new Error("A product has invalid pricing or seller details.");
      const line = Math.round(price * quantity * 100) / 100;
      subtotal += line;
      return { listing_id: item.id, seller_id: item.seller_id, title: item.title, image_url: item.image_url, unit_price: price, quantity, line_total: line };
    });
    if (!Number.isFinite(subtotal) || subtotal < 100) return json({ error: "The minimum Paystack transaction amount is ₦100." }, 400);
    const expectedTotal = Number(body.expected_total);
    if (Number.isFinite(expectedTotal) && Math.abs(expectedTotal - subtotal) > 0.01) return json({ error: "Product prices changed while you were checking out. Your cart has been updated; please review the new total and try again." }, 409);
    const total = Math.round(subtotal * 100) / 100;
    const reference = "DVM-" + crypto.randomUUID().replaceAll("-", "").toUpperCase();
    const { data: order, error: orderError } = await admin.from("orders").insert({
      buyer_id: user.id, status: "pending_payment", payment_status: "pending",
      currency: "NGN", subtotal, delivery_fee: 0, total,
      paystack_reference: reference, customer_email: user.email,
      customer_name: customerName, customer_phone: phone, delivery_address: address
    }).select("id").single();
    if (orderError) throw orderError;
    const lines = orderLines.map(x => ({ ...x, order_id: order.id }));
    const { error: linesError } = await admin.from("order_items").insert(lines);
    if (linesError) {
      await admin.from("orders").delete().eq("id", order.id);
      throw linesError;
    }
    let payableTotal = total;
    if (voucherCode) {
      const { data: reserved, error: voucherError } = await admin.rpc("reserve_referral_voucher", {
        p_order_id: order.id, p_buyer_id: user.id, p_voucher_code: voucherCode
      });
      if (voucherError || !reserved?.ok) {
        await admin.from("orders").update({ payment_status: "failed", status: "cancelled" }).eq("id", order.id);
        return json({ error: voucherError?.message || "This voucher could not be applied." }, 400);
      }
      payableTotal = Number(reserved.payable_total);
      if (!Number.isFinite(payableTotal) || payableTotal < 100) {
        await admin.rpc("release_referral_voucher", { p_order_id: order.id });
        await admin.from("orders").update({ payment_status: "failed", status: "cancelled" }).eq("id", order.id);
        return json({ error: "The discounted total is not eligible for Paystack." }, 400);
      }
    }
    const { error: attemptError } = await admin.from("payment_events").insert({
      reference, event_type: "attempt.initializing",
      payload: { order_id: order.id, amount: payableTotal, currency: "NGN" }
    });
    if (attemptError) throw attemptError;
    const paystack = await fetch("https://api.paystack.co/transaction/initialize", {
      method: "POST",
      headers: { Authorization: "Bearer " + secret, "Content-Type": "application/json" },
      body: JSON.stringify({ email: user.email, amount: Math.round(payableTotal * 100), reference, callback_url: callbackUrl,
        metadata: { order_id: order.id, buyer_id: user.id, custom_fields: [{ display_name: "DAVIMART order", variable_name: "order_id", value: order.id }] } })
    });
    const result = await paystack.json();
    if (!paystack.ok || !result.status || !result.data?.authorization_url) {
      await admin.from("payment_events").update({ event_type: "attempt.initialization_failed", payload: { order_id: order.id, amount: payableTotal, currency: "NGN", reason: result.message || "initialization_failed" } }).eq("reference", reference).eq("event_type", "attempt.initializing");
      await admin.rpc("release_referral_voucher", { p_order_id: order.id });
      await admin.from("orders").update({ payment_status: "failed", status: "cancelled" }).eq("id", order.id);
      return json({ error: result.message || "Paystack could not start your payment. Please try again." }, 502);
    }
    const { error: attemptUpdateError } = await admin.from("payment_events").update({ event_type: "attempt.initialized" }).eq("reference", reference).eq("event_type", "attempt.initializing");
    if (attemptUpdateError) throw attemptUpdateError;
    return json({ authorization_url: result.data.authorization_url, reference, order_id: order.id, total: payableTotal, voucher_applied: Boolean(voucherCode) });
  } catch (error) {
    console.error("paystack-checkout:", error);
    return json({ error: error instanceof Error ? error.message : "Unable to start checkout." }, 500);
  }
});