// Live video through Cloudflare Realtime SFU.
// The browser never sees the Cloudflare App Secret: it asks this function, which checks who is asking.
// Secrets needed: CF_REALTIME_APP_ID, CF_REALTIME_APP_SECRET
import { createClient } from "npm:@supabase/supabase-js@2";

const CF_BASE = "https://rtc.live.cloudflare.com/v1";
const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (status: number, body: unknown) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors, "Content-Type": "application/json" } });

const TRACK_NAMES = new Set(["video", "audio"]);
const MAX_SDP = 120_000;
const isUuid = (s: string) => /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(s);
const isCfId = (s: string) => /^[A-Za-z0-9_-]{8,128}$/.test(s);

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return json(405, { error: "Method not allowed" });

  try {
    const appId = Deno.env.get("CF_REALTIME_APP_ID");
    const appSecret = Deno.env.get("CF_REALTIME_APP_SECRET");
    if (!appId || !appSecret) return json(503, { error: "Live video is not set up yet" });

    const url = Deno.env.get("SUPABASE_URL")!;
    const service = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
    const admin = createClient(url, service);

    // Only signed-in people may use live video
    const token = (req.headers.get("Authorization") ?? "").replace(/^Bearer\s+/i, "");
    const { data: authData } = await admin.auth.getUser(token);
    const user = authData?.user;
    if (!user) return json(401, { error: "Please sign in" });

    let body: any;
    try { body = await req.json(); } catch { return json(400, { error: "Invalid request" }); }
    const action = String(body?.action ?? "");
    const sessionId = String(body?.session_id ?? "");

    const cf = async (path: string, method: string, payload?: unknown) => {
      const res = await fetch(`${CF_BASE}/apps/${appId}${path}`, {
        method,
        headers: {
          Authorization: `Bearer ${appSecret}`,
          ...(payload !== undefined ? { "Content-Type": "application/json" } : {}),
        },
        body: payload !== undefined ? JSON.stringify(payload) : undefined,
      });
      const text = await res.text();
      let data: any = {};
      try { data = JSON.parse(text); } catch { data = { errorDescription: text.slice(0, 200) }; }
      return { ok: res.ok, status: res.status, data };
    };
    const firstTrackError = (data: any) => (Array.isArray(data?.tracks) ? data.tracks.find((t: any) => t?.errorCode) : undefined);

    // 1) Seller: send the camera to Cloudflare
    if (action === "publish") {
      if (!isUuid(sessionId)) return json(400, { error: "Invalid request" });
      const sdp = String(body?.offer_sdp ?? "");
      const tracks = Array.isArray(body?.tracks) ? body.tracks : [];
      const clean = tracks.map((t: any) => ({ mid: String(t?.mid ?? ""), trackName: String(t?.trackName ?? "") }));
      if (!sdp || sdp.length > MAX_SDP || clean.length < 1 || clean.length > 2 || clean.some((t: any) => !t.mid || !TRACK_NAMES.has(t.trackName))) {
        return json(400, { error: "Invalid request" });
      }
      const { data: live } = await admin.from("live_sessions").select("id, owner_id, status").eq("id", sessionId).maybeSingle();
      if (!live || live.owner_id !== user.id) return json(403, { error: "Only the seller can start the video" });
      if (live.status !== "live" && live.status !== "scheduled") return json(409, { error: "This live is not running" });

      const created = await cf("/sessions/new", "POST");
      const cfSession = created.data?.sessionId as string | undefined;
      if (!created.ok || !cfSession) return json(502, { error: "Could not start the video" });

      const pub = await cf(`/sessions/${cfSession}/tracks/new`, "POST", {
        sessionDescription: { type: "offer", sdp },
        tracks: clean.map((t: any) => ({ location: "local", mid: t.mid, trackName: t.trackName })),
      });
      if (!pub.ok || firstTrackError(pub.data) || !pub.data?.sessionDescription) {
        return json(502, { error: "Could not send the video" });
      }
      await admin.from("live_sfu_sessions").insert({ cf_session_id: cfSession, live_session_id: sessionId, user_id: user.id, role: "host" });
      return json(200, { cf_session_id: cfSession, answer: pub.data.sessionDescription });
    }

    // 2) Seller: the camera is connected, so tell viewers where to find it
    if (action === "announce") {
      const cfSession = String(body?.cf_session_id ?? "");
      const names = Array.isArray(body?.tracks) ? body.tracks.map((n: any) => String(n)) : [];
      if (!isUuid(sessionId) || !isCfId(cfSession) || names.length < 1 || names.length > 2 || names.some((n: string) => !TRACK_NAMES.has(n))) {
        return json(400, { error: "Invalid request" });
      }
      const { data: owned } = await admin.from("live_sfu_sessions").select("cf_session_id")
        .eq("cf_session_id", cfSession).eq("user_id", user.id).eq("live_session_id", sessionId).eq("role", "host").maybeSingle();
      if (!owned) return json(403, { error: "Not allowed" });
      await admin.from("live_sessions").update({ sfu_session_id: cfSession, sfu_tracks: names, sfu_published_at: new Date().toISOString() }).eq("id", sessionId);
      return json(200, { ok: true });
    }

    // 3) Viewer: ask Cloudflare to send the seller's video to this viewer
    if (action === "subscribe") {
      if (!isUuid(sessionId)) return json(400, { error: "Invalid request" });
      const { data: live } = await admin.from("live_sessions").select("id, status, sfu_session_id, sfu_tracks").eq("id", sessionId).maybeSingle();
      if (!live || live.status === "cancelled") return json(404, { error: "Live not found" });
      const names: string[] = Array.isArray(live.sfu_tracks) ? live.sfu_tracks : [];
      if (live.status !== "live" || !live.sfu_session_id || names.length === 0) {
        return json(409, { error: "The seller's video is not on yet" });
      }
      // Basic abuse guard: a few connection attempts per person per live every 10 minutes
      const since = new Date(Date.now() - 10 * 60 * 1000).toISOString();
      const { count } = await admin.from("live_sfu_sessions").select("cf_session_id", { count: "exact", head: true })
        .eq("live_session_id", sessionId).eq("user_id", user.id).eq("role", "viewer").gte("created_at", since);
      if ((count ?? 0) >= 6) return json(429, { error: "Too many attempts, please wait a moment" });

      const created = await cf("/sessions/new", "POST");
      const cfSession = created.data?.sessionId as string | undefined;
      if (!created.ok || !cfSession) return json(502, { error: "Could not connect to the video" });

      const pull = await cf(`/sessions/${cfSession}/tracks/new`, "POST", {
        tracks: names.map((n) => ({ location: "remote", sessionId: live.sfu_session_id, trackName: n })),
      });
      if (!pull.ok || firstTrackError(pull.data) || !pull.data?.sessionDescription) {
        return json(502, { error: "The video is not available right now" });
      }
      await admin.from("live_sfu_sessions").insert({ cf_session_id: cfSession, live_session_id: sessionId, user_id: user.id, role: "viewer" });
      return json(200, {
        cf_session_id: cfSession,
        offer: pull.data.sessionDescription,
        tracks: (pull.data.tracks ?? []).map((t: any) => ({ mid: t.mid, trackName: t.trackName })),
      });
    }

    // 4) Viewer: finish the handshake with the answer from the browser
    if (action === "answer") {
      const cfSession = String(body?.cf_session_id ?? "");
      const sdp = String(body?.answer_sdp ?? "");
      if (!isCfId(cfSession) || !sdp || sdp.length > MAX_SDP) return json(400, { error: "Invalid request" });
      const { data: owned } = await admin.from("live_sfu_sessions").select("cf_session_id")
        .eq("cf_session_id", cfSession).eq("user_id", user.id).maybeSingle();
      if (!owned) return json(403, { error: "Not allowed" });
      const r = await cf(`/sessions/${cfSession}/renegotiate`, "PUT", { sessionDescription: { type: "answer", sdp } });
      if (!r.ok) return json(502, { error: "Could not finish connecting" });
      return json(200, { ok: true });
    }

    // 5) Seller: the video stopped, so viewers should stop trying
    if (action === "unpublish") {
      if (!isUuid(sessionId)) return json(400, { error: "Invalid request" });
      const { data: live } = await admin.from("live_sessions").select("owner_id").eq("id", sessionId).maybeSingle();
      if (!live || live.owner_id !== user.id) return json(403, { error: "Not allowed" });
      await admin.from("live_sessions").update({ sfu_session_id: null, sfu_tracks: null, sfu_published_at: null }).eq("id", sessionId);
      return json(200, { ok: true });
    }

    return json(400, { error: "Unknown action" });
  } catch (_e) {
    return json(500, { error: "Something went wrong" });
  }
});
