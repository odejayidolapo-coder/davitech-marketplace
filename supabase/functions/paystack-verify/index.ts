import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "npm:@supabase/supabase-js@2";
const cors={"Access-Control-Allow-Origin":"*","Access-Control-Allow-Headers":"authorization, apikey, content-type","Access-Control-Allow-Methods":"POST, OPTIONS"};
const json=(v:unknown,s=200)=>new Response(JSON.stringify(v),{status:s,headers:{...cors,"Content-Type":"application/json"}});
Deno.serve(async(req:Request)=>{
 if(req.method==="OPTIONS")return new Response("ok",{headers:cors});
 if(req.method!=="POST")return json({error:"Method not allowed"},405);
 try{
  const url=Deno.env.get("SUPABASE_URL"),anon=Deno.env.get("SUPABASE_ANON_KEY"),service=Deno.env.get("SUPABASE_SERVICE_ROLE_KEY"),secret=Deno.env.get("PAYSTACK_SECRET_KEY");
  if(!url||!anon||!service||!secret)return json({error:"Payment service is not configured."},503);
  const auth=req.headers.get("Authorization")||"";if(!auth.startsWith("Bearer "))return json({error:"Sign in required."},401);
  const client=createClient(url,anon,{global:{headers:{Authorization:auth}}});
  const {data:{user},error:authError}=await client.auth.getUser(auth.slice(7));if(authError||!user)return json({error:"Please sign in again."},401);
  const {reference}=await req.json();if(typeof reference!=="string"||!reference.startsWith("DVM-"))return json({error:"Invalid payment reference."},400);
  const admin=createClient(url,service,{auth:{persistSession:false,autoRefreshToken:false}});
  let order:any=null;
  const {data:current,error:currentError}=await admin.from("orders").select("id,buyer_id,total,payment_status,status,inventory_status,paystack_reference").eq("paystack_reference",reference).maybeSingle();
  if(currentError)throw currentError;
  order=current;
  if(!order){
   const {data:attempt,error:attemptError}=await admin.from("payment_events").select("payload").eq("reference",reference).in("event_type",["attempt.initializing","attempt.initialized","attempt.initialization_failed"]).order("created_at",{ascending:false}).limit(1).maybeSingle();
   if(attemptError)throw attemptError;
   const orderId=attempt?.payload?.order_id;
   if(orderId){const {data:prior,error:priorError}=await admin.from("orders").select("id,buyer_id,total,payment_status,status,inventory_status,paystack_reference").eq("id",orderId).maybeSingle();if(priorError)throw priorError;order=prior;}
  }
  if(!order||order.buyer_id!==user.id)return json({error:"Order not found."},404);
  if(order.payment_status==="success"&&["deducted","refund_required","not_applicable"].includes(order.inventory_status))return json({paid:true,order_id:order.id,inventory_status:order.inventory_status});
  const response=await fetch("https://api.paystack.co/transaction/verify/"+encodeURIComponent(reference),{headers:{Authorization:"Bearer "+secret}});
  const result=await response.json();
  if(!response.ok||!result.status)return json({error:result.message||"Could not verify payment."},502);
  const d=result.data;
  const {data:attemptRecord,error:attemptRecordError}=await admin.from("payment_events").select("payload").eq("reference",reference).in("event_type",["attempt.initializing","attempt.initialized","attempt.initialization_failed"]).order("created_at",{ascending:false}).limit(1).maybeSingle();
  if(attemptRecordError)throw attemptRecordError;
  const expectedAmount=Number(attemptRecord?.payload?.amount??order.total);
  const amountMatches=Number(d.amount)===Math.round(expectedAmount*100)&&d.currency==="NGN";
  if(d.status==="success"&&amountMatches){
   if(order.payment_status!=="success"){
    const {error:restoreError}=await admin.from("orders").update({status:"pending_payment",payment_status:"pending",updated_at:new Date().toISOString()}).eq("id",order.id).neq("payment_status","success");
    if(restoreError)throw restoreError;
   }
   const {data:finalized,error:finalizeError}=await admin.rpc("finalize_paid_order",{p_order_id:order.id,p_transaction_id:String(d.id)});
   if(finalizeError)throw finalizeError;
   await admin.from("payment_events").insert({reference,event_type:"charge.success.verified",payload:{order_id:order.id,id:d.id,status:d.status,currency:d.currency,amount:d.amount},processed_at:new Date().toISOString()});
   if(finalized?.refund_required)return json({paid:true,order_id:order.id,inventory_status:"refund_required",message:"Payment received but stock was unavailable. Refund action is required."},409);
   if(!finalized?.ok)return json({error:"Payment was received but order finalization needs review.",order_id:order.id},409);
   return json({paid:true,order_id:order.id,inventory_status:"deducted"});
  }
  const providerStatus=String(d.status||"pending").toLowerCase();
  if(["abandoned","failed"].includes(providerStatus)){
   const isLatest=order.paystack_reference===reference;
   if(isLatest&&order.payment_status!=="success"&&order.inventory_status==="pending"){
    const nextStatus=providerStatus==="abandoned"?"cancelled":"pending_payment";
    const {error:updateError}=await admin.from("orders").update({status:nextStatus,payment_status:providerStatus,updated_at:new Date().toISOString()}).eq("id",order.id).eq("paystack_reference",reference).neq("payment_status","success");
    if(updateError)throw updateError;
   }
   await admin.from("payment_events").insert({reference,event_type:"charge."+providerStatus+".verified",payload:{order_id:order.id,status:providerStatus,latest_attempt:isLatest},processed_at:new Date().toISOString()});
   return json({paid:false,status:providerStatus,order_id:order.id,order_status:isLatest&&providerStatus==="abandoned"?"cancelled":order.status});
  }
  return json({paid:false,status:providerStatus,order_id:order.id});
 }catch(e){console.error("paystack-verify",e);return json({error:e instanceof Error?e.message:"Verification failed."},500)}
});