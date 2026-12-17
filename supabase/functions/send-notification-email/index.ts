import { createClient } from "jsr:@supabase/supabase-js@2";

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { "Content-Type": "application/json" } });

const esc = (s: string) =>
  s.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;");

// Where each kind of notification should take the person, and what the button says.
const TARGETS: Record<string, { path: string; label: string }> = {
  order_confirmed: { path: "/orders", label: "View my order" },
  order_status: { path: "/orders", label: "View my order" },
  order_shipped: { path: "/orders", label: "Track my order" },
  order_delivered: { path: "/orders", label: "View my order" },
  order_cancelled: { path: "/orders", label: "View my orders" },
  return_resolved: { path: "/orders", label: "View my return" },
  new_order: { path: "/seller", label: "Open seller dashboard" },
  return_submitted: { path: "/seller", label: "Review the return" },
  low_stock: { path: "/seller", label: "Update my stock" },
  earnings_available: { path: "/seller", label: "View my earnings" },
  verification_approved: { path: "/seller", label: "Open seller dashboard" },
  delivery_assigned: { path: "/delivery", label: "Open my deliveries" },
  delivery_earning: { path: "/delivery", label: "Open my deliveries" },
  message: { path: "/messages", label: "Open messages" },
};

Deno.serve(async (req: Request) => {
  if (req.method !== "POST") return json({ error: "POST only" }, 405);

  let id: string | undefined;
  try {
    const b = await req.json();
    id = b?.record?.id ?? b?.id;
  } catch {
    return json({ error: "Invalid JSON" }, 400);
  }
  if (!id || !UUID.test(id)) return json({ error: "Notification id required" }, 400);

  const SITE_URL = Deno.env.get("SITE_URL") ?? "https://maelove.vercel.app";
  const FROM = Deno.env.get("EMAIL_FROM") ?? "MaeLove <orders@maeloveafricahq.co.ke>";
  const resendKey = Deno.env.get("RESEND_API_KEY");
  if (!resendKey) return json({ error: "RESEND_API_KEY is not set" }, 500);

  const admin = createClient(
    Deno.env.get("SUPABASE_URL")!,
    Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,
  );

  // Claim the notification atomically so repeated calls can never send twice.
  const { data: n, error: claimErr } = await admin
    .from("notifications")
    .update({ email_status: "sending" })
    .eq("id", id)
    .is("email_status", null)
    .select("id, user_id, type, title, body, related_order_id")
    .maybeSingle();
  if (claimErr) return json({ error: claimErr.message }, 500);
  if (!n) return json({ skipped: "not found or already handled" });

  const setStatus = async (email_status: string, sent = false) => {
    await admin
      .from("notifications")
      .update(sent ? { email_status, emailed_at: new Date().toISOString() } : { email_status })
      .eq("id", n.id);
  };

  try {
    const { data: profile } = await admin
      .from("profiles")
      .select("notification_prefs")
      .eq("id", n.user_id)
      .maybeSingle();
    const prefs = (profile?.notification_prefs ?? {}) as Record<string, boolean>;

    if (n.type === "promotion" && prefs.promotions === false) {
      await setStatus("skipped: promotions off");
      return json({ skipped: "promotions off" });
    }
    if (n.related_order_id && prefs.order_updates === false) {
      await setStatus("skipped: order updates off");
      return json({ skipped: "order updates off" });
    }

    // Messages: at most one email every 10 minutes per person.
    if (n.type === "message") {
      const since = new Date(Date.now() - 10 * 60 * 1000).toISOString();
      const { count } = await admin
        .from("notifications")
        .select("id", { count: "exact", head: true })
        .eq("user_id", n.user_id)
        .eq("type", "message")
        .gte("emailed_at", since);
      if ((count ?? 0) > 0) {
        await setStatus("skipped: message email sent recently");
        return json({ skipped: "message email sent recently" });
      }
    }

    const { data: userRes } = await admin.auth.admin.getUserById(n.user_id);
    const email = userRes?.user?.email;
    if (!email) {
      await setStatus("skipped: no email on account");
      return json({ skipped: "no email on account" });
    }

    const target = TARGETS[n.type] ??
      (n.related_order_id ? { path: "/orders", label: "View my order" } : { path: "", label: "Open MaeLove" });
    const link = `${SITE_URL}${target.path}`;

    const html = `
<div style="background:#faf6f4;padding:24px 12px;font-family:Arial,Helvetica,sans-serif;">
  <div style="max-width:480px;margin:0 auto;background:#ffffff;border-radius:16px;padding:28px;color:#2c221e;">
    <div style="font-size:20px;font-weight:800;color:#8b1538;letter-spacing:-0.3px;">MaeLove</div>
    <h2 style="margin:18px 0 8px;font-size:18px;">${esc(n.title ?? "New notification")}</h2>
    <p style="margin:0 0 20px;font-size:15px;line-height:1.5;color:#5b4f47;">${esc(n.body ?? "")}</p>
    <a href="${esc(link)}" style="display:inline-block;background:#8b1538;color:#ffffff;text-decoration:none;font-weight:700;font-size:14px;padding:12px 22px;border-radius:999px;">${esc(target.label)}</a>
    <p style="margin:24px 0 0;font-size:12px;color:#9a8f86;">You are receiving this because of activity on your MaeLove account.</p>
  </div>
</div>`;

    const res = await fetch("https://api.resend.com/emails", {
      method: "POST",
      headers: { Authorization: `Bearer ${resendKey}`, "Content-Type": "application/json" },
      body: JSON.stringify({ from: FROM, to: email, subject: n.title ?? "MaeLove notification", html }),
    });

    if (!res.ok) {
      const text = (await res.text()).slice(0, 180);
      await setStatus(`failed: ${res.status} ${text}`);
      return json({ error: "Email provider rejected the message", detail: text }, 502);
    }

    await setStatus("sent", true);
    return json({ success: true });
  } catch (err) {
    await setStatus(`failed: ${err instanceof Error ? err.message : "unknown"}`.slice(0, 200));
    return json({ error: err instanceof Error ? err.message : "Unknown error" }, 500);
  }
});