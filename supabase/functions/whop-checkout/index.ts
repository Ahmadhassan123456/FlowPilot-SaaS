import { createClient } from "npm:@supabase/supabase-js@2.57.0";

const ACCOUNT_ID = "biz_Nmr1AMq3WDJc9p";
const API_VERSION_DATE = "2026-11-20";
const APP_ORIGIN = "https://flowpilot-saas.pages.dev";
const plans: Record<string,string> = {
  starter: "plan_TTyU8iZuuiI5v",
  pro: "plan_8MnL8V9F5scsU",
};
const allowedOrigins = new Set([APP_ORIGIN, "http://localhost:5173"]);
const json = (body: unknown, status = 200, origin = "") => new Response(JSON.stringify(body), {
  status,
  headers: { "content-type": "application/json", "cache-control": "no-store", ...(origin ? { "access-control-allow-origin": origin, "vary": "Origin" } : {}) },
});
function originAllowed(req: Request) {
  const origin = req.headers.get("origin") || "";
  return allowedOrigins.has(origin) ? origin : "";
}
Deno.serve(async (req) => {
  const origin = originAllowed(req);
  if (req.method === "OPTIONS") {
    if (!origin) return json({ error: "Origin not allowed" }, 403);
    return new Response(null, { status: 204, headers: {
      "access-control-allow-origin": origin,
      "access-control-allow-headers": "authorization, apikey, content-type",
      "access-control-allow-methods": "POST, GET, OPTIONS",
      "access-control-max-age": "600",
      "vary": "Origin",
    }});
  }
  if (req.method !== "POST" && req.method !== "GET") return json({ error: "Method not allowed" }, 405, origin);
  const url = Deno.env.get("SUPABASE_URL");
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  const anonKey = Deno.env.get("SUPABASE_ANON_KEY");
  const apiKey = Deno.env.get("WHOP_API_KEY");
  if (!url || !serviceKey || !anonKey || !apiKey) return json({ error: "Billing service is not configured" }, 503, origin);

  const bearer = req.headers.get("authorization") || "";
  if (!bearer.startsWith("Bearer ")) return json({ error: "Authentication required" }, 401, origin);
  const token = bearer.slice(7);
  const authClient = createClient(url, anonKey, { auth: { persistSession: false, autoRefreshToken: false }, global: { headers: { Authorization: bearer } } });
  const { data: { user }, error: authError } = await authClient.auth.getUser(token);
  if (authError || !user) return json({ error: "Invalid session" }, 401, origin);

  if (req.method === "GET") {
    const apiResponse = await fetch("https://api.whop.com/api/v1/checkout_configurations?account_id=" + encodeURIComponent(ACCOUNT_ID), {
      headers: { authorization: "Bearer " + apiKey, "api-version-date": API_VERSION_DATE },
      signal: AbortSignal.timeout(10000),
    });
    if (!apiResponse.ok) {
      console.error("Whop read verification failed", apiResponse.status);
      return json({ whop_api: "error", status: apiResponse.status, account_id: ACCOUNT_ID }, 502, origin);
    }
    const list = await apiResponse.json().catch(() => null);
    return json({
      whop_api: "verified",
      status: apiResponse.status,
      account_match: Array.isArray(list?.data) ? list.data.every((x: any) => x.account_id === ACCOUNT_ID) : false,
      api_version_date: API_VERSION_DATE,
    }, 200, origin);
  }

  let input: { plan?: unknown };
  try {
    const raw = await req.text();
    if (raw.length > 2048) return json({ error: "Request too large" }, 413, origin);
    input = JSON.parse(raw);
  } catch { return json({ error: "Invalid JSON" }, 400, origin); }
  if (typeof input.plan !== "string" || !Object.hasOwn(plans, input.plan)) return json({ error: "Choose a valid plan" }, 400, origin);
  const plan = input.plan as "starter" | "pro";
  const db = createClient(url, serviceKey, { auth: { persistSession: false, autoRefreshToken: false } });
  const since = new Date(Date.now() - 10 * 60 * 1000).toISOString();
  const { count: recentCheckouts, error: throttleError } = await db.from("flowpilot_checkout_sessions")
    .select("id", { count: "exact", head: true }).eq("user_id", user.id).gte("created_at", since);
  if (throttleError) {
    console.error("Checkout throttle lookup failed", throttleError.code);
    return json({ error: "Could not start checkout" }, 503, origin);
  }
  if ((recentCheckouts || 0) >= 5) return json({ error: "Please wait before starting another checkout" }, 429, origin);
  const { data: currentSubscription, error: subscriptionError } = await db.from("subscriptions")
    .select("plan,status,current_period_end,provider").eq("user_id", user.id).maybeSingle();
  if (subscriptionError) {
    console.error("Subscription lookup failed", subscriptionError.code);
    return json({ error: "Could not verify current subscription" }, 503, origin);
  }
  const end = currentSubscription?.current_period_end ? Date.parse(currentSubscription.current_period_end) : Number.POSITIVE_INFINITY;
  if (currentSubscription && currentSubscription.plan !== "free"
      && ["active","trialing","past_due"].includes(currentSubscription.status)
      && end > Date.now()) {
    return json({
      error: "A paid subscription is already active",
      code: "active_subscription_exists",
      message: "Plan changes are temporarily unavailable for active paid subscriptions.",
    }, 409, origin);
  }
  const { data: session, error: insertError } = await db.from("flowpilot_checkout_sessions")
    .insert({ user_id: user.id, plan, variant_id: plans[plan], status: "pending" })
    .select("id,expires_at").single();
  if (insertError || !session) {
    console.error("Checkout session insert failed", insertError?.code);
    return json({ error: "Could not start checkout" }, 503, origin);
  }
  const whopResponse = await fetch("https://api.whop.com/api/v1/checkout_configurations", {
    method: "POST",
    headers: {
      authorization: "Bearer " + apiKey,
      "content-type": "application/json",
      "api-version-date": API_VERSION_DATE,
      "idempotency-key": "flowpilot:" + session.id,
    },
    body: JSON.stringify({
      account_id: ACCOUNT_ID,
      variant_id: plans[plan],
      metadata: { flowpilot_checkout_session_id: session.id },
      redirect_url: APP_ORIGIN + "/?billing=return",
    }),
    signal: AbortSignal.timeout(15000),
  }).catch((error) => {
    console.error("Whop checkout request failed", error?.name || "network_error");
    return null;
  });
  if (!whopResponse) {
    await db.from("flowpilot_checkout_sessions").update({ status: "failed", failure_code: "upstream_unavailable", updated_at: new Date().toISOString() }).eq("id", session.id);
    return json({ error: "Checkout provider is temporarily unavailable" }, 503, origin);
  }
  const result = await whopResponse.json().catch(() => null);
  if (!whopResponse.ok || typeof result?.id !== "string" || typeof result?.purchase_url !== "string") {
    console.error("Whop checkout rejected", whopResponse.status, result?.error?.code || "invalid_response");
    await db.from("flowpilot_checkout_sessions").update({ status: "failed", failure_code: "provider_rejected", updated_at: new Date().toISOString() }).eq("id", session.id);
    return json({ error: "Checkout could not be created" }, 502, origin);
  }
  let purchaseUrl: URL;
  try { purchaseUrl = new URL(result.purchase_url); } catch { purchaseUrl = new URL("https://invalid.local"); }
  if (purchaseUrl.protocol !== "https:" || !["whop.com", "www.whop.com"].includes(purchaseUrl.hostname)) {
    await db.from("flowpilot_checkout_sessions").update({ status: "failed", failure_code: "invalid_provider_url", updated_at: new Date().toISOString() }).eq("id", session.id);
    return json({ error: "Checkout provider returned an invalid URL" }, 502, origin);
  }
  const { error: updateError } = await db.from("flowpilot_checkout_sessions").update({
    status: "created", checkout_configuration_id: result.id, updated_at: new Date().toISOString(),
  }).eq("id", session.id).eq("user_id", user.id).eq("status", "pending");
  if (updateError) {
    console.error("Checkout session update failed", updateError.code);
    return json({ error: "Checkout could not be saved" }, 503, origin);
  }
  return json({ checkout_url: purchaseUrl.toString(), expires_at: session.expires_at }, 200, origin);
});
