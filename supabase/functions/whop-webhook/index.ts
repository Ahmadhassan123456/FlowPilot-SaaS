import { createClient } from "npm:@supabase/supabase-js@2.57.0";

const ACCOUNT_ID = "biz_Nmr1AMq3WDJc9p";
const API_VERSION_DATE = "2026-11-20";
const json = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status, headers: { "content-type": "application/json", "cache-control": "no-store" } });
function decodeBase64(s: string) { try { return Uint8Array.from(atob(s), c => c.charCodeAt(0)); } catch { return null; } }
function constantEqual(a: Uint8Array, b: Uint8Array) { if (a.length !== b.length) return false; let d = 0; for (let i=0;i<a.length;i++) d |= a[i] ^ b[i]; return d === 0; }
async function verify(req: Request, body: string, secret: string) {
  const id=req.headers.get("webhook-id"), ts=req.headers.get("webhook-timestamp"), sig=req.headers.get("webhook-signature");
  if (!id || !ts || !sig || !/^\d+$/.test(ts) || Math.abs(Date.now()/1000-Number(ts))>300) return false;
  const secretBytes = secret.startsWith("whsec_") ? decodeBase64(secret.slice(6)) : new TextEncoder().encode(secret);
  if (!secretBytes) return false;
  const key=await crypto.subtle.importKey("raw",secretBytes,{name:"HMAC",hash:"SHA-256"},false,["sign"]);
  const expected=new Uint8Array(await crypto.subtle.sign("HMAC",key,new TextEncoder().encode(id+"."+ts+"."+body)));
  for (const part of sig.split(" ")) {
    if (!part.startsWith("v1,")) continue;
    const supplied=decodeBase64(part.slice(3));
    if (supplied && constantEqual(expected,supplied)) return true;
  }
  return false;
}
const str=(v: unknown)=>typeof v==="string"?v:null;
const nestedAmount=(v: any): number|null => {
  const raw = typeof v === "number" ? v : typeof v === "string" ? v : v && typeof v.amount === "string" ? v.amount : null;
  const n = raw === null ? NaN : Number(raw);
  return Number.isFinite(n) && n >= 0 ? Math.round(n*100)/100 : null;
};
const date=(v: unknown): string|null => typeof v==="string" && Number.isFinite(Date.parse(v)) ? new Date(v).toISOString() : null;
Deno.serve(async (req) => {
  if (req.method === "GET") return json({ service: "flowpilot-whop-webhook", status: "ready" });
  if (req.method !== "POST") return json({ error: "Method not allowed" }, 405);
  const secret=Deno.env.get("WHOP_WEBHOOK_SECRET");
  const url=Deno.env.get("SUPABASE_URL");
  const serviceKey=Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!secret || !url || !serviceKey) return json({ error: "Webhook service is not configured" }, 503);
  const body=await req.text();
  if (body.length>262144) return json({ error: "Payload too large" }, 413);
  if (!(await verify(req,body,secret))) return json({ error: "Invalid webhook signature" }, 401);
  let event: any;
  try { event=JSON.parse(body); } catch { return json({ error: "Invalid JSON" }, 400); }
  const headerId=req.headers.get("webhook-id");
  if (typeof event?.type!=="string" || !event?.data || typeof event.data!=="object" || !headerId || (event.id && event.id!==headerId)) return json({ error: "Malformed event" }, 400);
  if ((event.account_id || event.company_id || event.data.account_id || event.data.company_id) !== ACCOUNT_ID) return json({ error: "Unexpected Whop account" }, 400);
  if (event.api_version_date && !String(event.api_version_date).startsWith(API_VERSION_DATE)) {
    // Webhook data remains signed and structurally checked; retain observed version for audit.
    console.warn("Whop webhook version differs from configured checkout API version", String(event.api_version_date));
  }

  const data=event.data;
  const metadata=(data.metadata && typeof data.metadata==="object") ? data.metadata : {};
  let sessionId=str(metadata.flowpilot_checkout_session_id);
  let paymentId=str(data.id)?.startsWith("pay_") ? str(data.id) : str(data.payment_id);
  const membershipId=str(data.membership_id) || str(data.id)?.startsWith("mem_") ? (str(data.id)?.startsWith("mem_") ? str(data.id) : str(data.membership_id)) : null;
  let variantId=str(data.variant_id) || str(data.line_items?.[0]?.variant_id);
  let userFacingStatus=str(data.status);
  const refundId=str(data.id)?.startsWith("ref_") ? str(data.id) : str(data.refund_id);
  let amount=nestedAmount(data.amount_charged) ?? nestedAmount(data.total) ?? nestedAmount(data.amount);
  const refunded=nestedAmount(data.refunded_amount) ?? nestedAmount(data.amount);
  const periodEnd=date(data.current_period_end) || date(data.renewal_period_end) || date(data.expires_at) || date(data.access_expires_at);
  const cancelAtEnd=typeof data.cancel_at_period_end==="boolean" ? data.cancel_at_period_end : null;
  let paidAt=date(data.paid_at) || date(data.created_at);
  let currency=str(data.currency) || str(data.total?.currency) || "usd";
  let billingReason=str(data.billing_reason);
  // A signed success event is necessary but not sufficient: confirm the charge against Whop's server-side payment record.
  if (event.type === "payment.succeeded") {
    const apiKey=Deno.env.get("WHOP_API_KEY");
    if (!apiKey || !paymentId) return json({ error: "Payment verification is not configured" }, 503);
    const paymentResponse=await fetch("https://api.whop.com/api/v1/payments/"+encodeURIComponent(paymentId),{
      headers:{ authorization:"Bearer "+apiKey, "api-version-date":API_VERSION_DATE },
      signal:AbortSignal.timeout(10000),
    }).catch((error)=>{ console.error("Whop payment verification unavailable",error?.name||"network_error"); return null; });
    if (!paymentResponse) return json({ error:"Payment verification temporarily unavailable" },503);
    if (!paymentResponse.ok) {
      console.error("Whop payment verification failed",paymentResponse.status);
      return json({ error:"Payment verification temporarily unavailable" },503);
    }
    const verified=await paymentResponse.json().catch(()=>null);
    const verifiedMetadata=(verified?.metadata && typeof verified.metadata==="object")?verified.metadata:{};
    const verifiedSessionId=str(verifiedMetadata.flowpilot_checkout_session_id);
    if (verified?.id!==paymentId || verified?.account_id!==ACCOUNT_ID || !verifiedSessionId
        || (sessionId && sessionId!==verifiedSessionId)) return json({ error:"Payment record did not match checkout" },400);
    if (verified.status!=="paid") return json({ error:"Payment is not confirmed as paid" },503);
    const verifiedVariantId=str(verified.variant_id);
    if (!verifiedVariantId || !["plan_TTyU8iZuuiI5v","plan_8MnL8V9F5scsU"].includes(verifiedVariantId)) {
      return json({ error:"Payment variant is not recognized" },400);
    }
    sessionId=verifiedSessionId;
    variantId=verifiedVariantId;
    userFacingStatus="paid";
    amount=nestedAmount(verified.amount_charged) ?? nestedAmount(verified.total);
    currency=str(verified.currency) || str(verified.amount_charged?.currency) || currency;
    billingReason=str(verified.billing_reason) || billingReason;
    paidAt=date(verified.paid_at) || paidAt;
  }
  const db=createClient(url,serviceKey,{auth:{persistSession:false,autoRefreshToken:false}});
  let refundTotal: number|null = null;
  if ((event.type === "refund.created" || event.type === "refund.updated") && refundId && paymentId && refunded !== null) {
    const { data: total, error: refundError } = await db.rpc("flowpilot_record_whop_refund", {
      p_refund_id: refundId, p_payment_id: paymentId, p_amount: refunded,
      p_currency: currency.toLowerCase(), p_event_id: headerId,
    });
    if (refundError) { console.error("Whop refund ledger failed", refundError.code); return json({ error: "Temporary processing failure" }, 503); }
    refundTotal = Number(total);
  }
  const { data: result, error } = await db.rpc("flowpilot_process_whop_event",{
    p_event_id: headerId, p_event_type: event.type, p_payload: event,
    p_session_id: sessionId, p_payment_id: paymentId, p_membership_id: membershipId,
    p_variant_id: variantId, p_payment_status: userFacingStatus, p_amount: amount,
    p_currency: currency.toLowerCase(), p_billing_reason: billingReason, p_paid_at: paidAt,
    p_period_end: periodEnd, p_cancel_at_period_end: cancelAtEnd,
    p_refunded_amount: refundTotal ?? refunded, p_refund_id: refundId,
  });
  if (error) {
    console.error("Whop event transaction failed", error.code);
    return json({ error: "Temporary processing failure" }, 503);
  }
  if (result?.processed === false) {
    console.warn("Whop event pending reconciliation", event.type, result?.reason || "unknown");
    return json({ received: true, processed: false }, 503);
  }
  return json({ received: true, duplicate: result?.duplicate === true, processed: true });
});
