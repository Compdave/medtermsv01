// supabase/functions/revenuecat-webhook/index.ts

import { serve } from "https://deno.land/std/http/server.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

// ---------------------------------------------------------------------------
// RevenueCat webhook handler
//
// NON_RENEWING_PURCHASE / INITIAL_PURCHASE / RENEWAL: unlock the purchased
//   module. Modules are one-time (non-consumable) products, and RevenueCat
//   reports those as NON_RENEWING_PURCHASE — INITIAL_PURCHASE/RENEWAL are
//   subscription events, kept only in case a product is ever set up that way.
// TRANSFER: entitlement moved to a new app_user_id with no new store
//   transaction (e.g. a store account that already owns the product signs in
//   as a different app user). No product_id is present, so we copy whatever
//   paid modules the source user(s) had onto the destination user(s).
// Everything else (CANCELLATION, EXPIRATION, TEST, ...): logged, no action.
//
// Retries: any failure returns a 5xx so RevenueCat retries the event. An
// event is only recorded in webhook_events once it has been fully handled,
// so a failed attempt is never mistaken for a processed one.
//
// Product → module: quiz.store_product_id holds the store product id (e.g.
// "teassci26a"); apptype is accepted as a fallback.
//
// Auth: RC_WEBHOOK_AUTH_TOKEN secret must equal the Authorization header
// configured in RevenueCat → Integrations → Webhooks.
// ---------------------------------------------------------------------------

const RC_WEBHOOK_AUTH_TOKEN = Deno.env.get("RC_WEBHOOK_AUTH_TOKEN") ?? "";

const PURCHASE_EVENTS = new Set(["NON_RENEWING_PURCHASE", "INITIAL_PURCHASE", "RENEWAL"]);

type Supabase = ReturnType<typeof createClient>;

serve(async (req) => {
  const authHeader = req.headers.get("Authorization") ?? "";
  if (RC_WEBHOOK_AUTH_TOKEN && authHeader !== RC_WEBHOOK_AUTH_TOKEN) {
    console.error("RC webhook: invalid auth token");
    return new Response("Unauthorized", { status: 401 });
  }

  let payload: Record<string, unknown>;
  try {
    payload = await req.json();
  } catch {
    return new Response("Invalid JSON", { status: 400 });
  }

  const event = (payload?.event as Record<string, unknown>) ?? {};
  const eventType = (event?.type as string) ?? "";
  const appUserId = (event?.app_user_id as string) ?? "";
  const productId = (event?.product_id as string) ?? "";
  const transactionId = (event?.transaction_id as string) ?? "";
  const eventId = (event?.id as string) ?? crypto.randomUUID();

  console.log(
    `RC webhook received: ${eventType} for user ${appUserId} product ${productId} event ${eventId}`
  );

  const supabase = createClient(
    Deno.env.get("SUPABASE_URL")!,
    Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!
  );

  // Idempotency — skip events that were already fully handled.
  const { data: existing, error: existingError } = await supabase
    .from("webhook_events")
    .select("id")
    .eq("ls_event_id", eventId)
    .maybeSingle();
  if (existingError) {
    console.error(`RC webhook: idempotency check failed: ${existingError.message}`);
    return new Response("Lookup failed", { status: 500 });
  }
  if (existing) {
    console.log(`RC webhook: event ${eventId} already processed`);
    return new Response("Already processed", { status: 200 });
  }

  let result: Response;
  if (PURCHASE_EVENTS.has(eventType)) {
    result = await handlePurchase(supabase, appUserId, productId, transactionId);
  } else if (eventType === "TRANSFER") {
    result = await handleTransfer(supabase, event);
  } else {
    console.log(`RC webhook: no action for event type ${eventType}`);
    result = new Response("OK", { status: 200 });
  }

  // Record only handled events (2xx). 4xx are permanent payload problems —
  // record those too so a bad event isn't reprocessed forever. 5xx are left
  // unrecorded so RevenueCat's retry gets a fresh attempt.
  if (result.status < 500) {
    const { error: logError } = await supabase.from("webhook_events").insert({
      ls_event_id: eventId,
      event_type: `rc_${eventType}`,
      raw_payload: payload,
    });
    if (logError && logError.code !== "23505") {
      console.error(`RC webhook: failed to record event ${eventId}: ${logError.message}`);
    }
  }

  return result;
});

// ---------------------------------------------------------------------------
// Purchase — unlock the module and write an order record.
// ---------------------------------------------------------------------------
async function handlePurchase(
  supabase: Supabase,
  appUserId: string,
  productId: string,
  transactionId: string
): Promise<Response> {
  if (!appUserId || !productId) {
    console.error("RC webhook: missing app_user_id or product_id");
    return new Response("Missing required fields", { status: 400 });
  }

  const { data: quiz, error: quizError } = await supabase
    .from("quiz")
    .select("quiz_id, apptype")
    .or(`store_product_id.eq.${productId},apptype.eq.${productId}`)
    .eq("sample", false)
    .maybeSingle();

  if (quizError) {
    console.error(`RC webhook: quiz lookup failed for product ${productId}: ${quizError.message}`);
    return new Response("Lookup failed", { status: 500 });
  }
  if (!quiz) {
    console.error(`RC webhook: no quiz found for product ${productId}`);
    return new Response("Quiz not found", { status: 404 });
  }

  const unlocked = await unlockModuleForUser(supabase, appUserId, quiz.quiz_id, quiz.apptype);
  if (!unlocked) return new Response("Unlock failed", { status: 500 });

  // Order record — audit only, so a failure here is logged, not retried.
  const { error: orderError } = await supabase.from("orders").insert({
    user_id: appUserId,
    app_slug: productId,
    product_id: quiz.quiz_id,
    store_transaction_id: transactionId || null,
  });
  if (orderError && orderError.code !== "23505") {
    console.error(`RC webhook: order insert failed for user ${appUserId}: ${orderError.message}`);
  }

  console.log(`RC webhook: module unlocked quiz_id=${quiz.quiz_id} for user ${appUserId}`);
  return new Response("OK", { status: 200 });
}

// ---------------------------------------------------------------------------
// Transfer — copy paid modules from the source user(s) to the destination(s).
// ---------------------------------------------------------------------------
async function handleTransfer(
  supabase: Supabase,
  event: Record<string, unknown>
): Promise<Response> {
  const transferredFrom = (event?.transferred_from as string[]) ?? [];
  const transferredTo = (event?.transferred_to as string[]) ?? [];

  if (transferredFrom.length === 0 || transferredTo.length === 0) {
    console.error("RC webhook: TRANSFER event missing transferred_from/transferred_to");
    return new Response("Missing required fields", { status: 400 });
  }

  const { data: sourceModules, error: sourceError } = await supabase
    .from("modules")
    .select("quiz_id")
    .in("user_id", transferredFrom);

  if (sourceError) {
    console.error(`RC webhook: failed to read source modules: ${sourceError.message}`);
    return new Response("Lookup failed", { status: 500 });
  }

  const quizIds = [...new Set((sourceModules ?? []).map((m) => m.quiz_id as number))];
  if (quizIds.length === 0) {
    console.log(
      `RC webhook: TRANSFER — source user(s) [${transferredFrom.join(",")}] had no modules to copy`
    );
    return new Response("OK", { status: 200 });
  }

  // Paid modules only — free samples are seeded by the client on first launch.
  const { data: quizzes, error: quizzesError } = await supabase
    .from("quiz")
    .select("quiz_id, apptype")
    .in("quiz_id", quizIds)
    .eq("sample", false);

  if (quizzesError) {
    console.error(`RC webhook: failed to read quiz rows: ${quizzesError.message}`);
    return new Response("Lookup failed", { status: 500 });
  }

  let allOk = true;
  for (const toUserId of transferredTo) {
    for (const quiz of quizzes ?? []) {
      if (!(await unlockModuleForUser(supabase, toUserId, quiz.quiz_id, quiz.apptype))) {
        allOk = false;
      }
    }
  }

  console.log(
    `RC webhook: transferred ${(quizzes ?? []).length} module(s) from [${transferredFrom.join(",")}] to [${transferredTo.join(",")}]`
  );
  return allOk ? new Response("OK", { status: 200 }) : new Response("Unlock failed", { status: 500 });
}

// ---------------------------------------------------------------------------
// Shared unlock helper. Returns true if the user has the module afterwards.
// ---------------------------------------------------------------------------
async function unlockModuleForUser(
  supabase: Supabase,
  userId: string,
  quizId: number,
  apptype: string
): Promise<boolean> {
  // insertnewmodule does DELETE-then-INSERT on user_answers/user_summary/
  // modules for this (user_id, quiz_id) — calling it on a user who already
  // owns the module would wipe their quiz progress. Skip if already unlocked.
  const { data: existingModule, error: existingError } = await supabase
    .from("modules")
    .select("quiz_id")
    .eq("user_id", userId)
    .eq("quiz_id", quizId)
    .maybeSingle();

  if (existingError) {
    console.error(
      `RC webhook: failed to check existing module for user ${userId} quiz ${quizId}: ${existingError.message}`
    );
    return false;
  }
  if (existingModule) {
    console.log(`RC webhook: user ${userId} already has quiz ${quizId} unlocked — skipping`);
    return true;
  }

  const { error } = await supabase.rpc("insertnewmodule", {
    iapptype: apptype,
    iuser_id: userId,
    iquiz_id: quizId,
  });
  if (error) {
    console.error(
      `RC webhook: insertnewmodule failed for user ${userId} quiz ${quizId}: ${error.message}`
    );
    return false;
  }
  return true;
}
