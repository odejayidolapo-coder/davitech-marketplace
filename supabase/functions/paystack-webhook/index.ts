import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "npm:@supabase/supabase-js@2";

const hex=(bytes:Uint8Array)=>Array.from(bytes).map(b=>b.toString(16).padStart(2,"0")).join("");
const constantTimeEqual=(a:string,b:string)=>{if(a.length!==b.length)return false;let diff=0;for(let i=0;i<a.length;i++)diff|=a.charCodeAt(i)^b.charCodeAt(i);return diff===0};

async function verifySigningSecret(raw:string,header:string,secret:string){
 const fields=header.split(",").map(x=>x.trim());
 const timestamp=fields.find(x=>x.startsWith("t="))?.slice(2)||"";
 const seconds=Number(timestamp);
 if(!/^\d+$/.test(timestamp)||!Number.isSafeInteger(seconds)||Math.abs(Math.floor(Date.now()/1000)-seconds)>300)return false;
 const signatures=fields.filter(x=>x.startsWith("v1=")).map(x=>x.slice(3).split(":").at(-1)||"").filter(x=>/^[0-9a-f]{128}$/i.test(x));
 if(!signatures.length)return false;
 const key=await crypto.subtle.importKey("raw",new TextEncoder().encode(secret),{name:"HMAC",hash:"SHA-512"},false,["sign"]);
 const digest=hex(new Uint8Array(await crypto.subtle.sign("HMAC",key,new TextEncoder().encode(timestamp+"."+raw))));
 return signatures.some(signature=>constantTimeEqual(digest,signature.toLowerCase()));
}
async function verifyLegacySecret(raw:string,signature:string,secret:string){
 if(!/^[0-9a-f]{128}$/i.test(signature))return false;
 const key=await crypto.subtle.importKey("raw",new TextEncoder().encode(secret),{name:"HMAC",hash:"SHA-512"},false,["sign"]);
 const digest=hex(new Uint8Array(await crypto.subtle.sign("HMAC",key,new TextEncoder().encode(raw))));
 return constantTimeEqual(digest,signature.toLowerCase());
}

Deno.serve(async(req:Request)=>{
 if(req.method!=="POST")return new Response("Method not allowed",{status:405});
 try{
  const secret=Deno.env.get("PAYSTACK_SECRET_KEY"),signingSecret=Deno.env.get("PAYSTACK_WEBHOOK_SIGNING_SECRET");
  const url=Deno.env.get("SUPABASE_URL"),service=Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if(!secret||!url||!service)return new Response("Not configured",{status:503});
  const raw=await req.text();
  const modernHeader=req.headers.get("Paystack-Signature")||"";
  const legacyHeader=req.headers.get("x-paystack-signature")||"";
  let valid=false;
  if(modernHeader&&signingSecret){
   valid=await verifySigningSecret(raw,modernHeader,signingSecret);
  }else{
   valid=await verifyLegacySecret(raw,legacyHeader,secret);
  }
  if(!valid)return new Response("Invalid signature",{status:401});
  const event=JSON.parse(raw);
  const eventType=String(event.event||"");
  const admin=createClient(url,service,{auth:{persistSession:false,autoRefreshToken:false}});
  if(eventType.startsWith("refund.")){
    const d=event.data||{};
    const transactionReference=String(d.transaction_reference||d.transaction?.reference||"");
    const status=String(d.status||eventType.slice("refund.".length));
    const amount=Number(d.amount);
    const currency=String(d.currency||d.transaction?.currency||"");
    if(!transactionReference||!Number.isSafeInteger(amount)||amount<=0||currency!=="NGN")
      return new Response("Refund event is missing valid transaction details",{status:400});
    if(!["pending","processing","needs-attention","failed","processed"].includes(status))
      return new Response("Unsupported refund status",{status:400});
    const {data,error}=await admin.rpc("apply_paystack_refund_event",{
      p_transaction_reference:transactionReference,p_status:status,p_amount_kobo:amount,
      p_currency:currency,p_refund_id:d.id!==undefined&&d.id!==null&&Number.isSafeInteger(Number(d.id))?Number(d.id):null,
      p_payload:{...d,refund_reference:d.refund_reference||null}
    });
    if(error)throw error;
    if(!data?.ok)return new Response("Refund event requires reconciliation: "+String(data?.reason||"unknown"),{status:500});
    return new Response("Refund event processed",{status:200});
  }
  if(!event.data?.reference)return new Response("Ignored", {status:200});
  if(!["charge.success","charge.failed","charge.abandoned"].includes(eventType))return new Response("Ignored",{status:200});
  const reference=String(event.data.reference);
  let order:any=null;
  const {data:current,error:currentError}=await admin.from("orders").select("id,total,payment_status,status,inventory_status,paystack_reference").eq("paystack_reference",reference).maybeSingle();
  if(currentError)throw currentError;order=current;
  if(!order){
   const {data:attempt,error:attemptError}=await admin.from("payment_events").select("payload").eq("reference",reference).in("event_type",["attempt.initializing","attempt.initialized","attempt.initialization_failed"]).order("created_at",{ascending:false}).limit(1).maybeSingle();
   if(attemptError)throw attemptError;
   if(attempt?.payload?.order_id){const {data:prior,error:priorError}=await admin.from("orders").select("id,total,payment_status,status,inventory_status,paystack_reference").eq("id",attempt.payload.order_id).maybeSingle();if(priorError)throw priorError;order=prior;}
  }
  if(!order)return new Response("Order not found",{status:404});
  const {data:attemptRecord,error:attemptRecordError}=await admin.from("payment_events").select("payload").eq("reference",reference).in("event_type",["attempt.initializing","attempt.initialized","attempt.initialization_failed"]).order("created_at",{ascending:false}).limit(1).maybeSingle();
  if(attemptRecordError)throw attemptRecordError;
  const isLatest=!attemptRecord||!attemptRecord.payload?.reference||attemptRecord.payload.reference===reference;
  const status=String(event.data.status||"").toLowerCase();
  const expectedAmount=Number(attemptRecord?.payload?.amount??order.total);
  const amountMatches=Number.isFinite(expectedAmount)&&Number(event.data.amount)===Math.round(expectedAmount*100)&&event.data.currency==="NGN";
  if(eventType==="charge.success"&&status==="success"&&amountMatches){
   if(order.payment_status!=="success"){
    const {error:restoreError}=await admin.from("orders").update({status:"pending_payment",payment_status:"pending",updated_at:new Date().toISOString()}).eq("id",order.id).neq("payment_status","success");
    if(restoreError)throw restoreError;
   }
   const {data:finalized,error:finalizeError}=await admin.rpc("finalize_paid_order",{p_order_id:order.id,p_transaction_id:String(event.data.id)});
   if(finalizeError)throw finalizeError;
   await admin.from("payment_events").insert({reference,event_type:"charge.success",payload:{order_id:order.id,id:event.data.id,status,currency:event.data.currency,amount:event.data.amount,inventory_status:finalized?.refund_required?"refund_required":"deducted"},processed_at:new Date().toISOString()});
   if(finalized?.refund_required)return new Response("Payment received; refund required due to unavailable stock",{status:200});
   if(!finalized?.ok)return new Response("Order finalization requires review",{status:500});
   return new Response("OK",{status:200});
  }
  if(isLatest&&order.payment_status!=="success"&&order.inventory_status==="pending"&&["abandoned","failed"].includes(status)){
   const nextStatus=status==="abandoned"?"cancelled":"pending_payment";
   const {error:updateError}=await admin.from("orders").update({status:nextStatus,payment_status:status,updated_at:new Date().toISOString()}).eq("id",order.id).eq("paystack_reference",reference).neq("payment_status","success");
   if(updateError)throw updateError;
  }
  await admin.from("payment_events").insert({reference,event_type:eventType+".processed",payload:{order_id:order.id,status,latest_attempt:isLatest,amount:event.data.amount,currency:event.data.currency},processed_at:new Date().toISOString()});
  return new Response("OK",{status:200});
 }catch(error){console.error("paystack-webhook",error);return new Response("Webhook processing failed",{status:500});}
});
