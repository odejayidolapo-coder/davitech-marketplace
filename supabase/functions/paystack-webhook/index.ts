import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "npm:@supabase/supabase-js@2";
const hex=(bytes:Uint8Array)=>Array.from(bytes).map(b=>b.toString(16).padStart(2,"0")).join("");
const constantTimeEqual=(a:string,b:string)=>{if(a.length!==b.length)return false;let diff=0;for(let i=0;i<a.length;i++)diff|=a.charCodeAt(i)^b.charCodeAt(i);return diff===0};
const reply=(message:string,status=200)=>new Response(message,{status});
Deno.serve(async(req:Request)=>{
 if(req.method!=="POST")return reply("Method not allowed",405);
 try{
  const secret=Deno.env.get("PAYSTACK_SECRET_KEY"),url=Deno.env.get("SUPABASE_URL"),service=Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if(!secret||!url||!service)return reply("Not configured",503);
  const raw=await req.text(),signature=req.headers.get("x-paystack-signature")||"";
  const key=await crypto.subtle.importKey("raw",new TextEncoder().encode(secret),{name:"HMAC",hash:"SHA-512"},false,["sign"]);
  const digest=hex(new Uint8Array(await crypto.subtle.sign("HMAC",key,new TextEncoder().encode(raw))));
  if(!/^[0-9a-f]{128}$/i.test(signature)||!constantTimeEqual(digest,signature.toLowerCase()))return reply("Invalid signature",401);
  const event=JSON.parse(raw),admin=createClient(url,service,{auth:{persistSession:false,autoRefreshToken:false}});

  if(typeof event.event==="string"&&event.event.startsWith("refund.")){
    const d=event.data||{};
    const transactionReference=String(d.transaction_reference||d.transaction?.reference||"");
    const status=String(d.status||event.event.slice("refund.".length));
    const amount=Number(d.amount);
    const currency=String(d.currency||d.transaction?.currency||"");
    if(!transactionReference||!Number.isSafeInteger(amount)||amount<=0||currency!=="NGN")
      return reply("Refund event is missing valid transaction details",400);
    if(!["pending","processing","needs-attention","failed","processed"].includes(status))
      return reply("Unsupported refund status",400);
    const {data,error}=await admin.rpc("apply_paystack_refund_event",{
      p_transaction_reference:transactionReference,p_status:status,p_amount_kobo:amount,
      p_currency:currency,p_refund_id:Number.isSafeInteger(Number(d.id))?Number(d.id):null,
      p_payload:{...d,refund_reference:d.refund_reference||null}
    });
    if(error)throw error;
    if(!data?.ok)return reply("Refund event requires reconciliation: "+String(data?.reason||"unknown"),500);
    return reply("Refund event processed",200);
  }

  if(event.event!=="charge.success"||!event.data?.reference)return reply("Ignored",200);
  const reference=String(event.data.reference);
  const {data:order,error}=await admin.from("orders")
    .select("id,total,payment_status,inventory_status")
    .eq("paystack_reference",reference).maybeSingle();
  if(error)throw error;
  if(!order)return reply("Order not found",404);
  const paid=event.data.status==="success"&&Number(event.data.amount)===Math.round(Number(order.total)*100)&&event.data.currency==="NGN";
  if(!paid)return reply("Payment details did not match",400);
  const {data:finalized,error:finalizeError}=await admin.rpc("finalize_paid_order",{
    p_order_id:order.id,p_transaction_id:String(event.data.id)
  });
  if(finalizeError)throw finalizeError;
  const {error:eventError}=await admin.from("payment_events").insert({
    reference,event_type:"charge.success",
    payload:{id:event.data.id,status:event.data.status,currency:event.data.currency,amount:event.data.amount,
      inventory_status:finalized?.refund_required?"refund_required":"deducted"},
    processed_at:new Date().toISOString()
  });
  if(eventError)throw eventError;
  if(finalized?.refund_required)return reply("Payment received; refund required due to unavailable stock",200);
  if(!finalized?.ok)return reply("Order finalization requires review",500);
  return reply("OK",200);
 }catch(error){console.error("paystack-webhook",error);return reply("Webhook processing failed",500);}
});
