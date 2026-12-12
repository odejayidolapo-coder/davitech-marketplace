import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "npm:@supabase/supabase-js@2";

const cors={"Access-Control-Allow-Origin":"*","Access-Control-Allow-Headers":"authorization, apikey, content-type, x-client-info","Access-Control-Allow-Methods":"POST, OPTIONS"};
const json=(body:unknown,status=200)=>new Response(JSON.stringify(body),{status,headers:{...cors,"Content-Type":"application/json"}});
const ADMIN_ID="4aa054c0-97c2-45c3-8c3a-9bf87f2c365c";

Deno.serve(async(req:Request)=>{
 if(req.method==="OPTIONS")return new Response("ok",{headers:cors});
 if(req.method!=="POST")return json({error:"Method not allowed"},405);
 try{
  const url=Deno.env.get("SUPABASE_URL"),anon=Deno.env.get("SUPABASE_ANON_KEY"),service=Deno.env.get("SUPABASE_SERVICE_ROLE_KEY"),secret=Deno.env.get("PAYSTACK_SECRET_KEY");
  if(!url||!anon||!service||!secret)return json({error:"Refund service is not configured."},503);
  const auth=req.headers.get("Authorization")||"";
  if(!auth.startsWith("Bearer "))return json({error:"Sign in is required."},401);
  const token=auth.slice(7),userClient=createClient(url,anon,{global:{headers:{Authorization:auth}}});
  const {data:{user},error:authError}=await userClient.auth.getUser(token);
  if(authError||!user)return json({error:"A valid sign-in is required."},401);

  const body=await req.json(),requestId=String(body.request_id||"");
  if(!/^[0-9a-f-]{36}$/i.test(requestId))return json({error:"Invalid cancellation request."},400);
  const {data:prepared,error:prepareError}=await userClient.rpc("prepare_order_refund",{p_request_id:requestId});
  if(prepareError)throw prepareError;
  if(!prepared?.ok||!prepared.refund_reference||!prepared.order_reference||!Number.isSafeInteger(Number(prepared.amount_kobo)))
    return json({error:"Refund could not be prepared safely."},409);

  const admin=createClient(url,service,{auth:{persistSession:false,autoRefreshToken:false}});
  const ref=String(prepared.refund_reference),amount=Number(prepared.amount_kobo),transaction=String(prepared.order_reference);
  const {data:existing,error:existingError}=await admin.from("order_refunds")
    .select("status,refund_reference,amount_kobo,provider_payload,submission_attempted_at")
    .eq("refund_reference",ref).single();
  if(existingError)throw existingError;

  const applyProvider=async(provider:any,source:string)=>{
    const status=String(provider?.status||"");
    if(!["pending","processing","needs-attention","failed","processed"].includes(status))
      throw new Error("Paystack returned an unrecognized refund status. Manual reconciliation is required.");
    const rawAmount=provider?.amount;
    const providerAmount=rawAmount===undefined||rawAmount===null?null:Number(rawAmount);
    const currency=String(provider?.currency||"");
    const providerReference=String(provider?.reference||provider?.refund_reference||"");
    const providerTransaction=String(provider?.transaction_reference||provider?.transaction?.reference||"");
    if(providerAmount!==amount||currency!=="NGN")
      throw new Error("Paystack did not return a matching refund amount and NGN currency. Manual reconciliation is required.");
    if(providerReference&&providerReference!==ref)
      throw new Error("Paystack returned a different refund reference. Manual reconciliation is required.");
    if(providerTransaction&&providerTransaction!==transaction)
      throw new Error("Paystack refund is linked to a different transaction. Manual reconciliation is required.");
    const {data,error}=await admin.rpc("apply_paystack_refund_event",{
      p_transaction_reference:transaction,p_status:status,p_amount_kobo:amount,p_currency:currency,
      p_refund_id:provider?.id!==undefined&&provider?.id!==null&&Number.isSafeInteger(Number(provider.id))?Number(provider.id):null,
      p_payload:{...provider,refund_reference:provider?.reference||ref,source}
    });
    if(error)throw error;
    if(!data?.ok)throw new Error("Paystack refund could not be matched to the order: "+String(data?.reason||"unknown"));
    return status;
  };
  const lookup=async()=>{
    const response=await fetch("https://api.paystack.co/refund?reference="+encodeURIComponent(ref),{
      headers:{Authorization:"Bearer "+secret,"Cache-Control":"no-cache"},signal:AbortSignal.timeout(15000)
    });
    const result=await response.json();
    if(!response.ok||!result?.status)return null;
    const rows=Array.isArray(result.data)?result.data:(result.data?[result.data]:[]);
    return rows.find((x:any)=>x.reference===ref||x.refund_reference===ref)||null;
  };
  const reconcile=async()=>{
    const found=await lookup();
    if(!found)return null;
    const foundTransaction=found.transaction_reference||found.transaction?.reference;
    if(foundTransaction&&foundTransaction!==transaction)throw new Error("Paystack refund reference belongs to a different transaction.");
    return await applyProvider(found,"paystack_lookup");
  };

  if(existing.status==="processed"||existing.status==="failed"){
    return json({ok:true,refund_reference:ref,status:existing.status,amount_kobo:amount,already_submitted:true});
  }
  if(existing.status!=="queued"||existing.submission_attempted_at){
    try{
      const status=await reconcile();
      if(status)return json({ok:true,refund_reference:ref,status,amount_kobo:amount,reconciled:true});
    }catch(error){console.error("Paystack refund reconciliation",error);}
    return json({ok:true,refund_reference:ref,status:existing.status,amount_kobo:amount,
      needs_manual_check:existing.status==="needs-attention"||existing.status==="processing"||existing.status==="pending",
      message:"No verified status change was found. No second refund request was submitted."});
  }

  // Atomically claim a never-attempted queued refund. A timeout must never cause a blind retry.
  const now=new Date().toISOString();
  const {data:claimed,error:claimError}=await admin.from("order_refunds")
    .update({submission_attempted_at:now,updated_at:now})
    .eq("refund_reference",ref).eq("status","queued").is("submission_attempted_at",null)
    .select("refund_reference").maybeSingle();
  if(claimError)throw claimError;
  if(!claimed){
    const {data:latest,error:latestError}=await admin.from("order_refunds")
      .select("status,refund_reference,amount_kobo").eq("refund_reference",ref).single();
    if(latestError)throw latestError;
    return json({ok:true,refund_reference:ref,status:latest.status,amount_kobo:latest.amount_kobo,
      already_submitted:true,message:"A previous request already claimed this refund. No duplicate request was sent."});
  }

  let response:Response,result:any;
  try{
    response=await fetch("https://api.paystack.co/refund",{
      method:"POST",headers:{Authorization:"Bearer "+secret,"Content-Type":"application/json"},
      body:JSON.stringify({transaction,amount,currency:"NGN",reference:ref,
        customer_note:"Your DAVIMART order cancellation refund",
        merchant_note:"DAVIMART cancellation request "+requestId}),
      signal:AbortSignal.timeout(20000)
    });
    result=await response.json();
  }catch(networkError){
    try{
      const status=await reconcile();
      if(status)return json({ok:true,refund_reference:ref,status,amount_kobo:amount,recovered:true});
    }catch(lookupError){console.error("Paystack lookup after uncertain POST",lookupError);}
    const {error:stateError}=await admin.from("order_refunds").update({
      status:"needs-attention",provider_message:"Paystack response was uncertain. Check the unique refund reference in Paystack before any retry.",
      updated_at:new Date().toISOString()
    }).eq("refund_reference",ref);
    if(stateError)throw stateError;
    return json({error:"Paystack's response was uncertain. No second refund was attempted; admin reconciliation is required.",refund_reference:ref},502);
  }

  if(response.status===409||!response.ok||!result?.status){
    try{
      const status=await reconcile();
      if(status)return json({ok:true,refund_reference:ref,status,amount_kobo:amount,recovered:true});
    }catch(lookupError){console.error("Paystack lookup after rejected POST",lookupError);}
    const {error:stateError}=await admin.from("order_refunds").update({
      status:"needs-attention",provider_message:String(result?.message||"Paystack did not confirm the refund request. Manual reconciliation required."),
      provider_payload:result||{},updated_at:new Date().toISOString()
    }).eq("refund_reference",ref);
    if(stateError)throw stateError;
    return json({error:String(result?.message||"Paystack did not confirm the refund. Admin reconciliation is required."),
      refund_reference:ref},502);
  }

  const provider=result.data||{};
  const providerStatus=await applyProvider(provider,"paystack_create_response");
  return json({ok:true,refund_reference:ref,status:providerStatus,amount_kobo:amount});
 }catch(error){
  console.error("davimart-process-refund",error);
  return json({error:error instanceof Error?error.message:"Refund processing failed. Admin follow-up is required."},500);
 }
});
