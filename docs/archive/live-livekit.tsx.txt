import { createFileRoute, Link } from "@tanstack/react-router";
import { useCallback, useEffect, useRef, useState } from "react";
import { Room, RoomEvent, Track, type RemoteTrack } from "livekit-client";
import { toast } from "sonner";
import { supabase } from "@/integrations/supabase/client";

// The live tables and functions are newer than the generated types.
// eslint-disable-next-line @typescript-eslint/no-explicit-any
const db = supabase as any;

export const Route = createFileRoute("/live/$id")({
  head: () => ({ meta: [{ title: "Live shopping | MaeLove" }] }),
  component: LivePage,
});

type Session = {
  id: string; title: string; status: "scheduled" | "live" | "ended" | "cancelled";
  owner_id: string; batch_id: string | null; scheduled_for: string | null;
  featured_product_id: string | null; item_started_at: string | null; card_opens_at: string | null;
  boutiques?: { name?: string } | null;
};
type Prod = { id: string; title: string; price_cents: number; currency: string; sizes: string[]; images: string[]; condition: string; stock: number };
type ChatMsg = { id: string; name: string; text: string };
type ClaimRow = { product_id: string; status: string; expires_at: string };

const CARD_MS = 60_000;
const fmtClock = (ms: number) => {
  const s = Math.max(0, Math.ceil(ms / 1000));
  return `${Math.floor(s / 60)}:${String(s % 60).padStart(2, "0")}`;
};
const priceOf = (p: Prod) => `${p.currency} ${Math.round(p.price_cents / 100).toLocaleString("en-KE")}`;

async function fetchToken(sessionId: string, role: "host" | "viewer") {
  const { data, error } = await supabase.functions.invoke("livekit-token", { body: { session_id: sessionId, role } });
  if (error) {
    let msg = error.message;
    try {
      const ctx = (error as unknown as { context?: Response }).context;
      if (ctx) {
        const j = await ctx.json();
        if (j?.error) msg = String(j.error);
      }
    } catch { /* keep the default message */ }
    throw new Error(msg);
  }
  return data as { token: string; url: string };
}

function LivePage() {
  const { id } = Route.useParams();
  const [session, setSession] = useState<Session | null>(null);
  const [loading, setLoading] = useState(true);
  const [userId, setUserId] = useState<string | null>(null);
  const [userName, setUserName] = useState("Guest");
  const [offset, setOffset] = useState(0);
  const [now, setNow] = useState(Date.now());
  const [featured, setFeatured] = useState<Prod | null>(null);
  const [claims, setClaims] = useState<ClaimRow[]>([]);
  const [myClaims, setMyClaims] = useState<ClaimRow[]>([]);
  const [inventory, setInventory] = useState<Prod[]>([]);
  const [connected, setConnected] = useState(false);
  const [connecting, setConnecting] = useState(false);
  const [audioBlocked, setAudioBlocked] = useState(false);
  const [people, setPeople] = useState(0);
  const [chat, setChat] = useState<ChatMsg[]>([]);
  const [chatText, setChatText] = useState("");
  const [micOn, setMicOn] = useState(true);
  const [frontCam, setFrontCam] = useState(false);
  const [claiming, setClaiming] = useState(false);
  const roomRef = useRef<Room | null>(null);
  const videoRef = useRef<HTMLVideoElement>(null);
  const audioBox = useRef<HTMLDivElement>(null);

  const isHost = !!session && userId === session.owner_id;
  const serverNow = now + offset;

  // Who am I, what is this live, and how far off is my clock from the server's?
  useEffect(() => {
    let alive = true;
    (async () => {
      const { data: u } = await supabase.auth.getUser();
      if (!alive) return;
      setUserId(u.user?.id ?? null);
      const meta = (u.user?.user_metadata ?? {}) as Record<string, unknown>;
      setUserName(String(meta.full_name ?? meta.name ?? (u.user ? "Shopper" : "Guest")).slice(0, 40));
      const t0 = Date.now();
      const { data: ts } = await db.rpc("live_now");
      if (ts) setOffset(new Date(ts as string).getTime() - (t0 + Date.now()) / 2);
      const { data } = await db.from("live_sessions").select("*, boutiques(name)").eq("id", id).maybeSingle();
      if (!alive) return;
      setSession((data as Session) ?? null);
      setLoading(false);
    })();
    return () => { alive = false; };
  }, [id]);

  // Live updates to the session (item pinned, card opened, live ended).
  useEffect(() => {
    const ch = supabase
      .channel(`live-${id}`)
      .on("postgres_changes", { event: "UPDATE", schema: "public", table: "live_sessions", filter: `id=eq.${id}` },
        (payload) => setSession((prev) => (prev ? { ...prev, ...(payload.new as Partial<Session>) } : prev)))
      .subscribe();
    return () => { void supabase.removeChannel(ch); };
  }, [id]);

  useEffect(() => {
    const t = setInterval(() => setNow(Date.now()), 500);
    return () => clearInterval(t);
  }, []);

  // The item being shown right now.
  const featuredId = session?.featured_product_id ?? null;
  useEffect(() => {
    if (!featuredId) { setFeatured(null); return; }
    let alive = true;
    db.from("products").select("id,title,price_cents,currency,sizes,images,condition,stock").eq("id", featuredId).maybeSingle()
      .then(({ data }: { data: Prod | null }) => { if (alive) setFeatured(data); });
    return () => { alive = false; };
  }, [featuredId]);

  // Which items are taken (public), and which are mine.
  const refreshClaims = useCallback(async () => {
    const { data } = await db.rpc("live_claim_status", { p_session_id: id });
    setClaims((data ?? []) as ClaimRow[]);
    if (userId) {
      const { data: mine } = await db.from("live_claims").select("product_id,status,expires_at").eq("buyer_id", userId).in("status", ["held", "paid"]);
      setMyClaims((mine ?? []) as ClaimRow[]);
    }
  }, [id, userId]);
  useEffect(() => {
    if (session?.status !== "live") return;
    void refreshClaims();
    const t = setInterval(() => void refreshClaims(), 3000);
    return () => clearInterval(t);
  }, [session?.status, refreshClaims]);

  // Seller's inventory for this live.
  useEffect(() => {
    if (!isHost || !session) return;
    let q = db.from("products").select("id,title,price_cents,currency,sizes,images,condition,stock")
      .eq("owner_id", session.owner_id).eq("published", true).gte("stock", 1).order("created_at", { ascending: false });
    if (session.batch_id) q = q.eq("batch_id", session.batch_id);
    q.then(({ data }: { data: Prod[] | null }) => setInventory(data ?? []));
  }, [isHost, session?.id, session?.batch_id, claims.length]);

  const connect = useCallback(async (role: "host" | "viewer") => {
    if (roomRef.current || connecting) return;
    setConnecting(true);
    try {
      const { token, url } = await fetchToken(id, role);
      const room = new Room({ adaptiveStream: true, dynacast: true });
      roomRef.current = room;

      const attach = (track: RemoteTrack) => {
        if (track.kind === Track.Kind.Video && videoRef.current) track.attach(videoRef.current);
        else if (track.kind === Track.Kind.Audio && audioBox.current) audioBox.current.appendChild(track.attach());
      };
      room.on(RoomEvent.TrackSubscribed, (track) => attach(track));
      room.on(RoomEvent.TrackUnsubscribed, (track) => { track.detach(); });
      room.on(RoomEvent.ParticipantConnected, () => setPeople(room.remoteParticipants.size + 1));
      room.on(RoomEvent.ParticipantDisconnected, () => setPeople(room.remoteParticipants.size + 1));
      room.on(RoomEvent.AudioPlaybackStatusChanged, () => setAudioBlocked(!room.canPlaybackAudio));
      room.on(RoomEvent.Disconnected, () => { setConnected(false); roomRef.current = null; });
      room.on(RoomEvent.LocalTrackPublished, (pub) => {
        if (pub.source === Track.Source.Camera && pub.track && videoRef.current) pub.track.attach(videoRef.current);
      });
      room.on(RoomEvent.DataReceived, (payload) => {
        try {
          const m = JSON.parse(new TextDecoder().decode(payload));
          if (m?.t === "chat") {
            setChat((c) => [...c.slice(-30), { id: crypto.randomUUID(), name: String(m.name ?? "Guest").slice(0, 40), text: String(m.text ?? "").slice(0, 200) }]);
          }
        } catch { /* ignore malformed messages */ }
      });

      await room.connect(url, token);
      setConnected(true);
      setPeople(room.remoteParticipants.size + 1);
      setAudioBlocked(!room.canPlaybackAudio);
      room.remoteParticipants.forEach((p) => p.trackPublications.forEach((pub) => {
        if (pub.track && pub.isSubscribed) attach(pub.track as RemoteTrack);
      }));
      if (role === "host") {
        await room.localParticipant.setCameraEnabled(true, { facingMode: "environment" });
        await room.localParticipant.setMicrophoneEnabled(true);
      }
    } catch (e) {
      roomRef.current?.disconnect();
      roomRef.current = null;
      const name = e instanceof Error ? e.name : "";
      toast.error(
        name === "NotAllowedError"
          ? "Camera or microphone access is blocked. Tap the lock icon by the web address, allow Camera and Microphone, then try again."
          : e instanceof Error ? e.message : "Couldn't join the live",
      );
    } finally {
      setConnecting(false);
    }
  }, [id, connecting]);

  // Viewers join automatically once the live is running.
  useEffect(() => {
    if (loading || !session) return;
    if (!isHost && session.status === "live" && !roomRef.current) void connect("viewer");
    if ((session.status === "ended" || session.status === "cancelled") && roomRef.current) roomRef.current.disconnect();
  }, [loading, session?.status, isHost]);

  useEffect(() => () => { roomRef.current?.disconnect(); roomRef.current = null; }, []);

  // ----- seller actions -----
  async function startLive() {
    await connect("host");
    if (!roomRef.current) return;
    const { error } = await db.from("live_sessions").update({ status: "live", started_at: new Date().toISOString() }).eq("id", id);
    if (error) toast.error(error.message);
  }
  async function pinItem(productId: string) {
    const { error } = await db.rpc("live_pin_item", { p_session_id: id, p_product_id: productId });
    if (error) toast.error(error.message);
  }
  async function openCard() {
    const { error } = await db.rpc("live_open_card", { p_session_id: id });
    if (error) toast.error(error.message);
  }
  async function clearItem() {
    const { error } = await db.rpc("live_clear_item", { p_session_id: id });
    if (error) toast.error(error.message);
  }
  async function endLive() {
    if (!window.confirm("End this live for everyone?")) return;
    await db.rpc("live_clear_item", { p_session_id: id });
    await db.from("live_sessions").update({ status: "ended", ended_at: new Date().toISOString() }).eq("id", id);
    roomRef.current?.disconnect();
  }
  async function flipCamera() {
    const lp = roomRef.current?.localParticipant;
    if (!lp) return;
    const next = !frontCam;
    try {
      await lp.setCameraEnabled(false);
      await lp.setCameraEnabled(true, { facingMode: next ? "user" : "environment" });
      setFrontCam(next);
    } catch { toast.error("Couldn't switch camera"); }
  }
  async function toggleMic() {
    const lp = roomRef.current?.localParticipant;
    if (!lp) return;
    await lp.setMicrophoneEnabled(!micOn);
    setMicOn(!micOn);
  }

  // ----- buyer actions -----
  async function claim() {
    if (!userId) return toast.error("Sign in to claim items");
    if (!featured) return;
    setClaiming(true);
    const { error } = await db.rpc("claim_live_item", { p_session_id: id, p_product_id: featured.id });
    setClaiming(false);
    if (error) return toast.error(error.message);
    toast.success("It's yours for 10 minutes. Pay now!");
    void refreshClaims();
  }
  async function sendChat() {
    const text = chatText.trim();
    if (!text || !roomRef.current || !userId) return;
    try {
      await roomRef.current.localParticipant.publishData(new TextEncoder().encode(JSON.stringify({ t: "chat", name: userName, text })), { reliable: true });
    } catch { return toast.error("Couldn't send your message"); }
    setChat((c) => [...c.slice(-30), { id: crypto.randomUUID(), name: userName, text }]);
    setChatText("");
  }

  if (loading) return <div className="grid min-h-screen place-items-center bg-black text-white">Loading...</div>;
  if (!session) {
    return (
      <div className="grid min-h-screen place-items-center bg-black p-6 text-center text-white">
        <div><p className="font-black">This live could not be found.</p><Link to="/thrift" className="mt-3 inline-block underline">Back to Thrifting</Link></div>
      </div>
    );
  }

  // Where is the current item in its 5-minute showing / 1-minute card cycle?
  const cardAt = session.card_opens_at ? new Date(session.card_opens_at).getTime() : null;
  const hasItem = !!session.featured_product_id && cardAt !== null;
  const phase: "idle" | "showing" | "card" | "closed" =
    !hasItem || cardAt === null ? "idle"
    : serverNow < cardAt ? "showing"
    : serverNow < cardAt + CARD_MS ? "card" : "closed";
  const showingLeft = hasItem && cardAt !== null ? cardAt - serverNow : 0;
  const cardLeft = hasItem && cardAt !== null ? cardAt + CARD_MS - serverNow : 0;
  const isTaken = (pid: string) => claims.some((c) => c.product_id === pid);
  const myClaim = featured ? myClaims.find((c) => c.product_id === featured.id) : undefined;
  const sellerName = session.boutiques?.name ?? "MaeLove seller";
  const ended = session.status === "ended" || session.status === "cancelled";

  return (
    <div className="fixed inset-0 z-50 flex flex-col bg-black text-white">
      <div className="relative min-h-0 flex-1">
        <video ref={videoRef} autoPlay playsInline muted={isHost} className="h-full w-full bg-neutral-900 object-cover" />
        <div ref={audioBox} className="hidden" />

        {/* top bar */}
        <div className="absolute inset-x-0 top-0 flex items-center gap-2 bg-gradient-to-b from-black/70 to-transparent p-3">
          <Link to="/thrift" className="rounded-full bg-white/15 px-3 py-1.5 text-[12px] font-bold">Back</Link>
          {session.status === "live" && <span className="rounded-full bg-red-600 px-2.5 py-1 text-[11px] font-black">LIVE</span>}
          <div className="min-w-0 flex-1">
            <div className="truncate text-[13px] font-black">{session.title}</div>
            <div className="truncate text-[11px] opacity-80">{sellerName}</div>
          </div>
          {connected && <span className="rounded-full bg-white/15 px-2.5 py-1 text-[11px] font-bold">{people} watching</span>}
        </div>

        {/* waiting / ended states */}
        {!connected && !isHost && (
          <div className="absolute inset-0 flex flex-col items-center justify-center gap-2 bg-black/70 p-6 text-center">
            {session.status === "scheduled" && (<>
              <div className="text-xl font-black">Starting soon</div>
              <p className="text-sm opacity-80">{session.scheduled_for ? new Date(session.scheduled_for).toLocaleString("en-KE", { dateStyle: "medium", timeStyle: "short" }) : "The seller will go live shortly."}</p>
              <p className="text-xs opacity-60">Keep this page open. It starts by itself.</p>
            </>)}
            {session.status === "live" && <div className="text-lg font-black">{connecting ? "Joining the live..." : "Connecting..."}</div>}
            {ended && (<>
              <div className="text-xl font-black">This live has ended</div>
              <Link to="/thrift" className="mt-2 rounded-full bg-white px-6 py-2.5 text-sm font-black text-black">Browse thrifted pieces</Link>
            </>)}
          </div>
        )}
        {isHost && !connected && !ended && (
          <div className="absolute inset-0 flex flex-col items-center justify-center gap-3 bg-black/75 p-6 text-center">
            <div className="text-xl font-black">{session.title}</div>
            <p className="max-w-xs text-sm opacity-80">Allow camera and microphone when your phone asks. Hold your phone upright with good light on your face and your items.</p>
            <button onClick={session.status === "live" ? () => void connect("host") : () => void startLive()} disabled={connecting}
              className="rounded-full bg-white px-8 py-3 text-sm font-black text-black disabled:opacity-50">
              {connecting ? "Connecting..." : session.status === "live" ? "Resume broadcast" : "Go live now"}
            </button>
          </div>
        )}
        {connected && !isHost && audioBlocked && (
          <button onClick={() => void roomRef.current?.startAudio()} className="absolute left-1/2 top-16 -translate-x-1/2 rounded-full bg-white px-5 py-2 text-[12px] font-black text-black">Tap to hear the seller</button>
        )}

        {/* the item being shown */}
        {featured && phase === "showing" && (
          <div className="absolute left-3 top-16 max-w-[70%] rounded-2xl bg-black/65 px-3 py-2 backdrop-blur">
            <div className="text-[10px] font-extrabold uppercase tracking-wide opacity-70">Now showing</div>
            <div className="truncate text-[13px] font-black">{featured.title}</div>
            <div className="text-[11px] opacity-80">{isHost ? `Claim card opens in ${fmtClock(showingLeft)}` : "Claim opens when the seller is done showing it"}</div>
          </div>
        )}
        {featured && phase === "card" && (
          <div className="absolute bottom-3 right-3 w-44 rounded-2xl bg-black/75 p-2 backdrop-blur">
            {featured.images?.[0] && <img src={featured.images[0]} alt="" className="h-28 w-full rounded-xl object-cover" />}
            <div className="mt-1.5 truncate text-[12px] font-black">{featured.title}</div>
            <div className="text-[11px] opacity-80">{priceOf(featured)}{featured.sizes?.[0] ? ` | ${featured.sizes[0]}` : ""}</div>
            {isHost ? (
              <div className="mt-1.5 rounded-full bg-white/15 py-1.5 text-center text-[11px] font-bold">{isTaken(featured.id) ? "Claimed" : "Waiting for a claim"}</div>
            ) : myClaim ? (
              <a href={`/product/${featured.id}`} className="mt-1.5 block rounded-full bg-primary py-1.5 text-center text-[11px] font-black text-primary-foreground">Yours! Pay now</a>
            ) : isTaken(featured.id) ? (
              <div className="mt-1.5 rounded-full bg-white/15 py-1.5 text-center text-[11px] font-bold">Claimed</div>
            ) : (
              <button onClick={() => void claim()} disabled={claiming} className="mt-1.5 w-full rounded-full bg-primary py-1.5 text-[12px] font-black text-primary-foreground disabled:opacity-50">{claiming ? "..." : "Claim"}</button>
            )}
            <div className="mt-1 text-center text-[10px] opacity-70">Closes in {fmtClock(cardLeft)}</div>
          </div>
        )}
        {featured && phase === "closed" && !isHost && (
          <div className="absolute left-3 top-16 rounded-2xl bg-black/65 px-3 py-2 text-[12px] font-bold backdrop-blur">{featured.title}: claim window closed</div>
        )}

        {/* chat */}
        {connected && (
          <div className="pointer-events-none absolute bottom-3 left-3 w-[55%] space-y-1">
            {chat.slice(-5).map((m) => (
              <div key={m.id} className="w-fit max-w-full rounded-2xl bg-black/55 px-3 py-1 text-[12px]"><b>{m.name}</b> {m.text}</div>
            ))}
          </div>
        )}
      </div>

      {/* seller controls */}
      {isHost && connected && (
        <div className="max-h-[42vh] space-y-3 overflow-y-auto bg-neutral-950 p-3">
          <div className="flex flex-wrap gap-2">
            <button onClick={() => void flipCamera()} className="rounded-full bg-white/10 px-4 py-2 text-[12px] font-bold">Flip camera</button>
            <button onClick={() => void toggleMic()} className="rounded-full bg-white/10 px-4 py-2 text-[12px] font-bold">{micOn ? "Mute mic" : "Unmute mic"}</button>
            <button onClick={() => void endLive()} className="ml-auto rounded-full bg-red-600 px-4 py-2 text-[12px] font-black">End live</button>
          </div>

          {phase === "showing" && featured && (
            <div className="rounded-2xl bg-white/10 p-3">
              <div className="text-[13px] font-black">Showing: {featured.title}</div>
              <div className="text-[12px] opacity-80">Card opens by itself in {fmtClock(showingLeft)}</div>
              <div className="mt-2 flex gap-2">
                <button onClick={() => void openCard()} className="rounded-full bg-primary px-4 py-2 text-[12px] font-black text-primary-foreground">Done showing</button>
                <button onClick={() => void clearItem()} className="rounded-full bg-white/10 px-4 py-2 text-[12px] font-bold">Cancel</button>
              </div>
            </div>
          )}
          {(phase === "card" || phase === "closed") && featured && (
            <div className="rounded-2xl bg-white/10 p-3">
              <div className="text-[13px] font-black">{featured.title}</div>
              <div className="text-[12px] opacity-80">
                {isTaken(featured.id) ? "Claimed. The buyer is paying now." : phase === "card" ? `Card open for ${fmtClock(cardLeft)}` : "Card closed. Nobody claimed it."}
              </div>
              <div className="mt-2 flex gap-2">
                {!isTaken(featured.id) && <button onClick={() => void openCard()} className="rounded-full bg-white/10 px-4 py-2 text-[12px] font-bold">Re-open card (1 min)</button>}
                <button onClick={() => void clearItem()} className="rounded-full bg-primary px-4 py-2 text-[12px] font-black text-primary-foreground">Next item</button>
              </div>
            </div>
          )}
          {phase === "idle" && (
            <div>
              <div className="mb-2 text-[11px] font-extrabold uppercase tracking-wide opacity-70">Pick an item to show</div>
              {inventory.length === 0 && <p className="text-[12px] opacity-70">No published items left. Publish your batch in the Batches tab, then come back.</p>}
              <div className="space-y-2">
                {inventory.map((p) => (
                  <div key={p.id} className="flex items-center gap-3 rounded-2xl bg-white/10 p-2">
                    {p.images?.[0] ? <img src={p.images[0]} alt="" className="h-12 w-12 rounded-xl object-cover" /> : <div className="h-12 w-12 rounded-xl bg-white/10" />}
                    <div className="min-w-0 flex-1">
                      <div className="truncate text-[13px] font-black">{p.title}</div>
                      <div className="text-[11px] opacity-70">{priceOf(p)}{p.sizes?.[0] ? ` | ${p.sizes[0]}` : ""}{isTaken(p.id) ? " | claimed" : ""}</div>
                    </div>
                    <button onClick={() => void pinItem(p.id)} className="rounded-full bg-white px-4 py-2 text-[12px] font-black text-black">Show</button>
                  </div>
                ))}
              </div>
            </div>
          )}
        </div>
      )}

      {/* buyer chat bar */}
      {!isHost && connected && (
        <div className="flex gap-2 bg-neutral-950 p-3">
          {userId ? (
            <>
              <input value={chatText} onChange={(e) => setChatText(e.target.value)} onKeyDown={(e) => { if (e.key === "Enter") void sendChat(); }}
                maxLength={200} placeholder="Say something..." className="min-w-0 flex-1 rounded-full bg-white/10 px-4 py-2.5 text-sm outline-none" />
              <button onClick={() => void sendChat()} className="rounded-full bg-white px-5 py-2.5 text-sm font-black text-black">Send</button>
            </>
          ) : (
            <Link to="/auth/login" className="w-full rounded-full bg-white py-2.5 text-center text-sm font-black text-black">Sign in to chat and claim items</Link>
          )}
        </div>
      )}
    </div>
  );
}