import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "npm:@supabase/supabase-js@2";
const cors={"Access-Control-Allow-Origin":"*","Access-Control-Allow-Headers":"authorization, x-client-info, apikey, content-type","Access-Control-Allow-Methods":"POST, OPTIONS"};
const json=(v:unknown,s=200)=>new Response(JSON.stringify(v),{status:s,headers:{...cors,"Content-Type":"application/json"}});
Deno.serve(async(req:Request)=>{
 if(req.method==="OPTIONS")return new Response("ok",{headers:cors});
 if(req.method!=="POST")return json({error:"Method not allowed"},405);
 try{
  const url=Deno.env.get("SUPABASE_URL"),anon=Deno.env.get("SUPABASE_ANON_KEY"),service=Deno.env.get("SUPABASE_SERVICE_ROLE_KEY"),secret=Deno.env.get("PAYSTACK_SECRET_KEY");
  if(!url||!anon||!service||!secret)return json({error:"Payment service is not configured."},503);
  const auth=req.headers.get("Authorization")||"";if(!auth.startsWith("Bearer "))return json({error:"Sign in before continuing payment."},401);
  const userClient=createClient(url,anon,{global:{headers:{Authorization:auth}}});
  const {data:{user},error:authError}=await userClient.auth.getUser(auth.slice(7));if(authError||!user)return json({error:"Your session expired. Sign in again."},401);
  const body=await req.json(),orderId=String(body.order_id||""),callbackUrl=String(body.callback_url||"");
  if(!/^[0-9a-f-]{36}$/i.test(orderId))return json({error:"Invalid order."},400);
  const allowedCallbacks=new Set(["https://davitech-marketplace-odejayidolapo-coder.vercel.app/account.html?payment=return","https://davitech-marketplace-dud5umpx8-odejayidolapo-coder.vercel.app/account.html?payment=return"]);if(!allowedCallbacks.has(callbackUrl))return json({error:"Payment return URL is not an approved DAVIMART account address."},400);
  const admin=createClient(url,service,{auth:{persistSession:false,autoRefreshToken:false}});
  const {data:order,error}=await admin.from("orders").select("id,buyer_id,status,payment_status,inventory_status,total,paystack_reference,paystack_transaction_id,customer_name,customer_phone,delivery_address").eq("id",orderId).maybeSingle();
  if(error)throw error;if(!order||order.buyer_id!==user.id)return json({error:"Order not found."},404);
  if(!["pending_payment","cancelled"].includes(order.status)||!["pending","failed","abandoned"].includes(order.payment_status)||order.inventory_status!=="pending"||order.paystack_transaction_id)return json({error:"This order can no longer continue payment. Refresh your orders."},409);
  const {data:lines,error:lineError}=await admin.from("order_items").select("listing_id,quantity,title").eq("order_id",order.id);
  if(lineError)throw lineError;if(!lines?.length)return json({error:"Order items are missing. Contact DAVIMART support."},409);
  const ids=[...new Set(lines.map((x:any)=>x.listing_id).filter(Boolean))];
  const {data:listings,error:listError}=await admin.from("listings").select("id,status,listing_type,listing_details,title").in("id",ids);
  if(listError)throw listError;
  const byId=new Map((listings||[]).map((x:any)=>[x.id,x]));
  for(const line of lines){const listing=byId.get(line.listing_id);if(!listing||listing.status!=="approved"||listing.listing_type!=="product")return json({error:"A product in this order is no longer available. Cancel the unpaid order and return to shopping."},409);
   const stock=Math.max(0,Math.floor(Number(listing.listing_details?.stock_quantity??1)||0));if(Number(line.quantity)>stock)return json({error:"Not enough stock remains for "+(listing.title||line.title)+". Cancel this unpaid order and update your cart."},409);
  }
  const reference="DVM-"+crypto.randomUUID().replaceAll("-","").toUpperCase();
  if(order.paystack_reference){
   const {error:priorAttemptError}=await admin.from("payment_events").insert({reference:order.paystack_reference,event_type:"attempt.initialized",payload:{order_id:order.id,amount:Number(order.total),currency:"NGN",legacy_attempt:true}});
   if(priorAttemptError)throw priorAttemptError;
  }
  const {error:attemptError}=await admin.from("payment_events").insert({reference,event_type:"attempt.initializing",payload:{order_id:order.id,amount:Number(order.total),currency:"NGN"}});
  if(attemptError)throw attemptError;
  const {error:updateError}=await admin.from("orders").update({status:"pending_payment",paystack_reference:reference,payment_status:"pending",updated_at:new Date().toISOString()}).eq("id",order.id).eq("buyer_id",user.id);
  if(updateError)throw updateError;
  const resp=await fetch("https://api.paystack.co/transaction/initialize",{method:"POST",headers:{Authorization:"Bearer "+secret,"Content-Type":"application/json"},body:JSON.stringify({email:user.email,amount:Math.round(Number(order.total)*100),reference,callback_url:callbackUrl,metadata:{order_id:order.id,buyer_id:user.id,custom_fields:[{display_name:"DAVIMART order",variable_name:"order_id",value:order.id}]}})});
  const result=await resp.json();
  if(!resp.ok||!result.status||!result.data?.authorization_url){await admin.from("payment_events").update({event_type:"attempt.initialization_failed",payload:{order_id:order.id,reason:result.message||"initialization_failed"}}).eq("reference",reference).eq("event_type","attempt.initializing");await admin.from("orders").update({payment_status:"failed",updated_at:new Date().toISOString()}).eq("id",order.id).eq("paystack_reference",reference);return json({error:result.message||"Paystack could not restart payment. Please try again."},502);}
  const {error:markError}=await admin.from("payment_events").update({event_type:"attempt.initialized"}).eq("reference",reference).eq("event_type","attempt.initializing");if(markError)throw markError;
  return json({authorization_url:result.data.authorization_url,reference,order_id:order.id});
 }catch(e){console.error("paystack-resume-order",e);return json({error:e instanceof Error?e.message:"Could not continue payment."},500);}
});