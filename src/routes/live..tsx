import { createFileRoute, Link } from "@tanstack/react-router";
import { useCallback, useEffect, useRef, useState } from "react";
import { toast } from "sonner";
import { supabase } from "@/integrations/supabase/client";

// eslint-disable-next-line @typescript-eslint/no-explicit-any
const db = supabase as any;

export const Route = createFileRoute("/live/$id" as never)({
  head: () => ({ meta: [{ title: "Live shopping | MaeLove" }] }),
  component: LivePage,
});

type Session = {
  id: string;
  title: string;
  status: "scheduled" | "live" | "ended" | "cancelled";
  owner_id: string;
  batch_id: string | null;
  scheduled_for: string | null;
  featured_product_id: string | null;
  item_started_at: string | null;
  card_opens_at: string | null;
  boutiques?: { name?: string } | null;
};

type Prod = {
  id: string;
  title: string;
  price_cents: number;
  currency: string;
  sizes: string[];
  images: string[];
  condition: string;
  stock: number;
};

type ChatMsg = { id: string; name: string; text: string };
type ClaimRow = { product_id: string; status: string; expires_at: string };

type Rtc = {
  to: string;
  from: string;
  type: "hello" | "offer" | "answer" | "ice" | "full";
  sdp?: string;
  candidate?: RTCIceCandidateInit;
};

const CARD_MS = 60_000;
const MAX_VIDEO_VIEWERS = 6;
const ICE: RTCConfiguration = {
  iceServers: [{ urls: ["stun:stun.l.google.com:19302", "stun:stun1.l.google.com:19302"] }],
};

const fmtClock = (ms: number) => {
  const s = Math.max(0, Math.ceil(ms / 1000));
  return `${Math.floor(s / 60)}:${String(s % 60).padStart(2, "0")}`;
};

const priceOf = (p: Prod) =>
  `${p.currency} ${Math.round(p.price_cents / 100).toLocaleString("en-KE")}`;

function LivePage() {
  const { id } = Route.useParams() as { id: string };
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
  const [broadcasting, setBroadcasting] = useState(false);
  const [starting, setStarting] = useState(false);
  const [videoReady, setVideoReady] = useState(false);
  const [videoFull, setVideoFull] = useState(false);
  const [slow, setSlow] = useState(false);
  const [hostAway, setHostAway] = useState(false);
  const [soundOn, setSoundOn] = useState(false);
  const [people, setPeople] = useState(0);
  const [videoViewers, setVideoViewers] = useState(0);
  const [chat, setChat] = useState<ChatMsg[]>([]);
  const [chatText, setChatText] = useState("");
  const [micOn, setMicOn] = useState(true);
  const [frontCam, setFrontCam] = useState(false);
  const [claiming, setClaiming] = useState(false);

  const videoRef = useRef<HTMLVideoElement>(null);
  const chanRef = useRef<ReturnType<typeof supabase.channel> | null>(null);
  const peersRef = useRef(new Map<string, RTCPeerConnection>());
  const peerBorn = useRef(new Map<string, number>());
  const pendingIce = useRef(new Map<string, RTCIceCandidateInit[]>());
  const localRef = useRef<MediaStream | null>(null);
  const myPeer = useRef(crypto.randomUUID());
  const helloTimer = useRef<number | null>(null);
  const readyRef = useRef(false);

  const isHost = !!session && userId === session.owner_id;
  const serverNow = now + offset;

  useEffect(() => {
    let alive = true;
    (async () => {
      const { data: u } = await supabase.auth.getUser();
      if (!alive) return;
      setUserId(u.user?.id ?? null);
      const meta = (u.user?.user_metadata ?? {}) as Record<string, unknown>;
      setUserName(
        String(meta.full_name ?? meta.name ?? (u.user ? "Shopper" : "Guest")).slice(0, 40),
      );
      const t0 = Date.now();
      const { data: ts } = await db.rpc("live_now");
      if (ts) setOffset(new Date(ts as string).getTime() - (t0 + Date.now()) / 2);
      const { data } = await db
        .from("live_sessions")
        .select("*, boutiques(name)")
        .eq("id", id)
        .maybeSingle();
      if (!alive) return;
      setSession((data as Session) ?? null);
      setLoading(false);
    })();
    return () => {
      alive = false;
    };
  }, [id]);

  useEffect(() => {
    const ch = supabase
      .channel(`live-row-${id}`)
      .on(
        "postgres_changes",
        { event: "UPDATE", schema: "public", table: "live_sessions", filter: `id=eq.${id}` },
        (payload) => setSession((prev) => (prev ? { ...prev, ...(payload.new as Partial<Session>) } : prev)),
      )
      .subscribe();
    return () => {
      void supabase.removeChannel(ch);
    };
  }, [id]);

  useEffect(() => {
    const t = setInterval(() => setNow(Date.now()), 500);
    return () => clearInterval(t);
  }, []);

  const featuredId = session?.featured_product_id ?? null;
  useEffect(() => {
    if (!featuredId) {
      setFeatured(null);
      return;
    }
    let alive = true;
    db.from("products")
      .select("id,title,price_cents,currency,sizes,images,condition,stock")
      .eq("id", featuredId)
      .maybeSingle()
      .then(({ data }: { data: Prod | null }) => {
        if (alive) setFeatured(data);
      });
    return () => {
      alive = false;
    };
  }, [featuredId]);

  const refreshClaims = useCallback(async () => {
    const { data } = await db.rpc("live_claim_status", { p_session_id: id });
    setClaims((data ?? []) as ClaimRow[]);
    if (userId) {
      const { data: mine } = await db
        .from("live_claims")
        .select("product_id,status,expires_at")
        .eq("buyer_id", userId)
        .in("status", ["held", "paid"]);
      setMyClaims((mine ?? []) as ClaimRow[]);
    }
  }, [id, userId]);

  useEffect(() => {
    if (session?.status !== "live") return;
    void refreshClaims();
    const t = setInterval(() => void refreshClaims(), 3000);
    return () => clearInterval(t);
  }, [session?.status, refreshClaims]);

  useEffect(() => {
    if (!isHost || !session) return;
    let q = db
      .from("products")
      .select("id,title,price_cents,currency,sizes,images,condition,stock")
      .eq("owner_id", session.owner_id)
      .eq("published", true)
      .gte("stock", 1)
      .order("created_at", { ascending: false });
    if (session.batch_id) q = q.eq("batch_id", session.batch_id);
    q.then(({ data }: { data: Prod[] | null }) => setInventory(data ?? []));
  }, [isHost, session?.id, session?.batch_id, claims.length]);

  const send = useCallback((msg: Omit<Rtc, "from">) => {
    void chanRef.current?.send({
      type: "broadcast",
      event: "rtc",
      payload: { ...msg, from: myPeer.current },
    });
  }, []);

  const markReady = (v: boolean) => {
    readyRef.current = v;
    setVideoReady(v);
  };

  const stopHello = () => {
    if (helloTimer.current) {
      clearInterval(helloTimer.current);
      helloTimer.current = null;
    }
  };

  const startHello = useCallback(() => {
    stopHello();
    const tick = () => send({ to: "host", type: "hello" });
    tick();
    helloTimer.current = window.setInterval(tick, 4000);
  }, [send]);

  const queueIce = (key: string, c: RTCIceCandidateInit) => {
    const q = pendingIce.current.get(key) ?? [];
    q.push(c);
    pendingIce.current.set(key, q);
  };

  const flushIce = async (key: string, pc: RTCPeerConnection) => {
    const q = pendingIce.current.get(key) ?? [];
    pendingIce.current.delete(key);
    for (const c of q) {
      try {
        await pc.addIceCandidate(c);
      } catch {
        // ignore stale candidates
      }
    }
  };

  async function offerTo(viewerId: string) {
    const stream = localRef.current;
    if (!stream) return;
    const old = peersRef.current.get(viewerId);
    if (
      old &&
      (old.connectionState === "connected" ||
        Date.now() - (peerBorn.current.get(viewerId) ?? 0) < 12000)
    ) {
      return;
    }
    if (!old && peersRef.current.size >= MAX_VIDEO_VIEWERS) {
      send({ to: viewerId, type: "full" });
      return;
    }
    old?.close();
    const pc = new RTCPeerConnection(ICE);
    peersRef.current.set(viewerId, pc);
    peerBorn.current.set(viewerId, Date.now());
    stream.getTracks().forEach((t) => pc.addTrack(t, stream));
    pc.onicecandidate = (e) => {
      if (e.candidate) send({ to: viewerId, type: "ice", candidate: e.candidate.toJSON() });
    };
    pc.onconnectionstatechange = () => {
      if (pc.connectionState === "failed" || pc.connectionState === "closed") {
        if (peersRef.current.get(viewerId) === pc) peersRef.current.delete(viewerId);
      }
      setVideoViewers(
        [...peersRef.current.values()].filter((p) => p.connectionState === "connected").length,
      );
    };
    const offer = await pc.createOffer();
    await pc.setLocalDescription(offer);
    send({ to: viewerId, type: "offer", sdp: offer.sdp });
    try {
      const sender = pc.getSenders().find((s) => s.track?.kind === "video");
      if (sender) {
        const p = sender.getParameters();
        if (!p.encodings || p.encodings.length === 0) p.encodings = [{}];
        p.encodings[0].maxBitrate = 450_000;
        await sender.setParameters(p);
      }
    } catch {
      // bitrate cap is best-effort
    }
  }

  async function onRtc(role: "host" | "viewer", m: Rtc) {
    if (m.from === myPeer.current) return;
    if (role === "host") {
      if (m.type === "hello" && m.to === "host") {
        await offerTo(m.from);
        return;
      }
      if (m.to !== myPeer.current) return;
      const pc = peersRef.current.get(m.from);
      if (!pc) return;
      if (m.type === "answer" && m.sdp) {
        await pc.setRemoteDescription({ type: "answer", sdp: m.sdp });
        await flushIce(m.from, pc);
      } else if (m.type === "ice" && m.candidate) {
        if (pc.remoteDescription) await pc.addIceCandidate(m.candidate).catch(() => {});
        else queueIce(m.from, m.candidate);
      }
      return;
    }

    if (m.to !== myPeer.current) return;
    if (m.type === "full") {
      setVideoFull(true);
      stopHello();
      return;
    }
    if (m.type === "offer" && m.sdp) {
      peersRef.current.get("host")?.close();
      const pc = new RTCPeerConnection(ICE);
      peersRef.current.set("host", pc);
      pc.ontrack = (e) => {
        if (videoRef.current) {
          videoRef.current.srcObject = e.streams[0];
          void videoRef.current.play().catch(() => {});
        }
        markReady(true);
        stopHello();
      };
      pc.onicecandidate = (e) => {
        if (e.candidate) send({ to: m.from, type: "ice", candidate: e.candidate.toJSON() });
      };
      pc.onconnectionstatechange = () => {
        if (pc.connectionState === "failed" || pc.connectionState === "closed") {
          markReady(false);
          startHello();
        }
      };
      await pc.setRemoteDescription({ type: "offer", sdp: m.sdp });
      await flushIce("host", pc);
      const answer = await pc.createAnswer();
      await pc.setLocalDescription(answer);
      send({ to: m.from, type: "answer", sdp: answer.sdp });
    } else if (m.type === "ice" && m.candidate) {
      const pc = peersRef.current.get("host");
      if (pc && pc.remoteDescription) await pc.addIceCandidate(m.candidate).catch(() => {});
      else queueIce("host", m.candidate);
    }
  }

  const joinChannel = useCallback(
    (role: "host" | "viewer") => {
      if (chanRef.current) return;
      const chan = supabase.channel(`live-rtc-${id}`, {
        config: { broadcast: { self: false }, presence: { key: myPeer.current } },
      });
      chanRef.current = chan;
      chan
        .on("broadcast", { event: "rtc" }, ({ payload }) => {
          void onRtc(role, payload as Rtc);
        })
        .on("broadcast", { event: "chat" }, ({ payload }) => {
          const p = payload as { name?: string; text?: string };
          setChat((c) => [
            ...c.slice(-30),
            {
              id: crypto.randomUUID(),
              name: String(p.name ?? "Guest").slice(0, 40),
              text: String(p.text ?? "").slice(0, 200),
            },
          ]);
        })
        .on("presence", { event: "sync" }, () => {
          const st = chan.presenceState() as Record<string, { role?: string }[]>;
          setPeople(Object.keys(st).length);
          setHostAway(!Object.values(st).some((arr) => arr.some((m) => m.role === "host")));
        })
        .subscribe(async (status) => {
          if (status !== "SUBSCRIBED") return;
          await chan.track({ role });
          if (role === "viewer") {
            startHello();
            window.setTimeout(() => {
              if (!readyRef.current) setSlow(true);
            }, 15000);
          }
        });
    },
    [id, startHello],
  );

  const teardown = useCallback(() => {
    stopHello();
    peersRef.current.forEach((pc) => pc.close());
    peersRef.current.clear();
    localRef.current?.getTracks().forEach((t) => t.stop());
    localRef.current = null;
    if (chanRef.current) {
      void supabase.removeChannel(chanRef.current);
      chanRef.current = null;
    }
    markReady(false);
    setBroadcasting(false);
  }, []);

  useEffect(() => () => teardown(), [teardown]);

  useEffect(() => {
    if (loading || !session || isHost) return;
    if (session.status === "live") joinChannel("viewer");
    if (session.status === "ended" || session.status === "cancelled") teardown();
  }, [loading, session?.status, isHost, joinChannel, teardown]);

  async function startLive() {
    if (!navigator.mediaDevices?.getUserMedia) {
      toast.error(
        "Your browser can't use the camera here. Open MaeLove in Chrome or Safari on the live website.",
      );
      return;
    }
    setStarting(true);
    try {
      const stream = await navigator.mediaDevices.getUserMedia({
        video: { facingMode: "environment", width: { ideal: 480 }, height: { ideal: 640 }, frameRate: { ideal: 24, max: 30 } },
        audio: { echoCancellation: true, noiseSuppression: true },
      });
      localRef.current = stream;
      if (videoRef.current) {
        videoRef.current.srcObject = stream;
        await videoRef.current.play().catch(() => {});
      }
      joinChannel("host");
      if (session && session.status !== "live") {
        const { error } = await db
          .from("live_sessions")
          .update({ status: "live", started_at: new Date().toISOString() })
          .eq("id", id);
        if (error) throw error;
      }
      setBroadcasting(true);
    } catch (e) {
      teardown();
      const name = e instanceof Error ? e.name : "";
      toast.error(
        name === "NotAllowedError"
          ? "Camera or microphone access is blocked. Tap the lock icon by the web address, allow Camera and Microphone, then try again."
          : name === "NotFoundError"
            ? "No camera was found on this device."
            : name === "NotReadableError"
              ? "Another app is using your camera. Close it and try again."
              : e instanceof Error
                ? e.message
                : "Couldn't start the live",
      );
    } finally {
      setStarting(false);
    }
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
    await db
      .from("live_sessions")
      .update({ status: "ended", ended_at: new Date().toISOString() })
      .eq("id", id);
    teardown();
  }

  async function flipCamera() {
    const stream = localRef.current;
    if (!stream) return;
    const next = !frontCam;
    try {
      stream.getVideoTracks().forEach((t) => {
        stream.removeTrack(t);
        t.stop();
      });
      const ns = await navigator.mediaDevices.getUserMedia({
        video: { facingMode: next ? "user" : "environment", width: { ideal: 480 }, height: { ideal: 640 } },
        audio: false,
      });
      const nt = ns.getVideoTracks()[0];
      stream.addTrack(nt);
      peersRef.current.forEach((pc) => {
        void pc
          .getSenders()
          .find((s) => s.track?.kind === "video" || s.track === null)
          ?.replaceTrack(nt);
      });
      if (videoRef.current) videoRef.current.srcObject = stream;
      setFrontCam(next);
    } catch {
      toast.error("Couldn't switch camera");
    }
  }

  function toggleMic() {
    localRef.current?.getAudioTracks().forEach((t) => {
      t.enabled = !micOn;
    });
    setMicOn(!micOn);
  }

  async function claim() {
    if (!userId) return toast.error("Sign in to claim items");
    if (!featured) return;
    setClaiming(true);
    const { error } = await db.rpc("claim_live_item", {
      p_session_id: id,
      p_product_id: featured.id,
    });
    setClaiming(false);
    if (error) return toast.error(error.message);
    toast.success("It's yours for 10 minutes. Pay now!");
    void refreshClaims();
  }

  function sendChat() {
    const text = chatText.trim();
    if (!text || !userId || !chanRef.current) return;
    void chanRef.current.send({
      type: "broadcast",
      event: "chat",
      payload: { name: userName, text },
    });
    setChat((c) => [...c.slice(-30), { id: crypto.randomUUID(), name: userName, text }]);
    setChatText("");
  }

  if (loading)
    return <div className="grid min-h-screen place-items-center bg-black text-white">Loading...</div>;

  if (!session) {
    return (
      <div className="grid min-h-screen place-items-center bg-black p-6 text-center text-white">
        <div>
          <p className="font-black">This live could not be found.</p>
          <Link to="/thrift" className="mt-3 inline-block underline">
            Back to Thrifting
          </Link>
        </div>
      </div>
    );
  }

  const cardAt = session.card_opens_at ? new Date(session.card_opens_at).getTime() : null;
  const hasItem = !!session.featured_product_id && cardAt !== null;
  const phase: "idle" | "showing" | "card" | "closed" =
    !hasItem || cardAt === null
      ? "idle"
      : serverNow < cardAt
        ? "showing"
        : serverNow < cardAt + CARD_MS
          ? "card"
          : "closed";
  const showingLeft = hasItem && cardAt !== null ? cardAt - serverNow : 0;
  const cardLeft = hasItem && cardAt !== null ? cardAt + CARD_MS - serverNow : 0;
  const isTaken = (pid: string) => claims.some((c) => c.product_id === pid);
  const myClaim = featured ? myClaims.find((c) => c.product_id === featured.id) : undefined;
  const sellerName = session.boutiques?.name ?? "MaeLove seller";
  const ended = session.status === "ended" || session.status === "cancelled";
  const liveOn = isHost ? broadcasting : session.status === "live";

  return (
    <div className="fixed inset-0 z-50 flex flex-col bg-black text-white">
      <div className="relative min-h-0 flex-1">
        <video
          ref={videoRef}
          autoPlay
          playsInline
          muted={isHost || !soundOn}
          className="h-full w-full bg-neutral-900 object-cover"
        />
        <div className="absolute inset-x-0 top-0 flex items-center gap-2 bg-gradient-to-b from-black/70 to-transparent p-3">
          <Link to="/thrift" className="rounded-full bg-white/15 px-3 py-1.5 text-[12px] font-bold">
            Back
          </Link>
          {session.status === "live" && (
            <span className="rounded-full bg-red-600 px-2.5 py-1 text-[11px] font-black">LIVE</span>
          )}
          <div className="min-w-0 flex-1">
            <div className="truncate text-[13px] font-black">{session.title}</div>
            <div className="truncate text-[11px] opacity-80">{sellerName}</div>
          </div>
          {liveOn && (
            <span className="rounded-full bg-white/15 px-2.5 py-1 text-[11px] font-bold">
              {Math.max(people - 1, 0)} watching
            </span>
          )}
        </div>

        {!isHost && session.status === "scheduled" && (
          <div className="absolute inset-0 flex flex-col items-center justify-center gap-2 bg-black/70 p-6 text-center">
            <div className="text-xl font-black">Starting soon</div>
            <p className="text-sm opacity-80">
              {session.scheduled_for
                ? new Date(session.scheduled_for).toLocaleString("en-KE", {
                    dateStyle: "medium",
                    timeStyle: "short",
                  })
                : "The seller will go live shortly."}
            </p>
            <p className="text-xs opacity-60">Keep this page open. It starts by itself.</p>
          </div>
        )}

        {ended && (
          <div className="absolute inset-0 flex flex-col items-center justify-center gap-2 bg-black/80 p-6 text-center">
            <div className="text-xl font-black">This live has ended</div>
            <Link
              to="/thrift"
              className="mt-2 rounded-full bg-white px-6 py-2.5 text-sm font-black text-black"
            >
              Browse thrifted pieces
            </Link>
          </div>
        )}

        {!isHost && session.status === "live" && !videoReady && !videoFull && (
          <div className="absolute inset-0 flex flex-col items-center justify-center gap-2 bg-black/60 p-6 text-center">
            <div className="text-lg font-black">Connecting to the live video...</div>
            {slow && (
              <p className="max-w-xs text-xs opacity-80">
                Taking a while. Your network may block direct video. You can still chat and claim items below.
              </p>
            )}
          </div>
        )}

        {!isHost && videoFull && (
          <div className="absolute inset-x-3 top-16 rounded-2xl bg-black/70 px-3 py-2 text-center text-[12px] font-bold backdrop-blur">
            Video is full right now (limit {MAX_VIDEO_VIEWERS}). You can still chat and claim items.
          </div>
        )}

        {!isHost && videoReady && hostAway && (
          <div className="absolute inset-x-3 top-16 rounded-2xl bg-black/70 px-3 py-2 text-center text-[12px] font-bold backdrop-blur">
            The seller is reconnecting...
          </div>
        )}

        {!isHost && videoReady && !soundOn && (
          <button
            onClick={() => setSoundOn(true)}
            className="absolute left-1/2 top-28 -translate-x-1/2 rounded-full bg-white px-5 py-2 text-[12px] font-black text-black"
          >
            Tap to hear the seller
          </button>
        )}

        {isHost && !broadcasting && !ended && (
          <div className="absolute inset-0 flex flex-col items-center justify-center gap-3 bg-black/75 p-6 text-center">
            <div className="text-xl font-black">{session.title}</div>
            <p className="max-w-xs text-sm opacity-80">
              Allow camera and microphone when your phone asks. Up to {MAX_VIDEO_VIEWERS} people can watch the video at once.
            </p>
            <button
              onClick={() => void startLive()}
              disabled={starting}
              className="rounded-full bg-white px-8 py-3 text-sm font-black text-black disabled:opacity-50"
            >
              {starting
                ? "Starting..."
                : session.status === "live"
                  ? "Resume broadcast"
                  : "Go live now"}
            </button>
          </div>
        )}

        {featured && phase === "showing" && (
          <div className="absolute left-3 top-16 max-w-[70%] rounded-2xl bg-black/65 px-3 py-2 backdrop-blur">
            <div className="text-[10px] font-extrabold uppercase tracking-wide opacity-70">
              Now showing
            </div>
            <div className="truncate text-[13px] font-black">{featured.title}</div>
            <div className="text-[11px] opacity-80">
              {isHost
                ? `Claim card opens in ${fmtClock(showingLeft)}`
                : "Claim opens when the seller is done showing it"}
            </div>
          </div>
        )}

        {featured && phase === "card" && (
          <div className="absolute bottom-3 right-3 w-44 rounded-2xl bg-black/75 p-2 backdrop-blur">
            {featured.images?.[0] && (
              <img
                src={featured.images[0]}
                alt=""
                className="h-28 w-full rounded-xl object-cover"
              />
            )}
            <div className="mt-1.5 truncate text-[12px] font-black">{featured.title}</div>
            <div className="text-[11px] opacity-80">
              {priceOf(featured)}
              {featured.sizes?.[0] ? ` | ${featured.sizes[0]}` : ""}
            </div>
            {isHost ? (
              <div className="mt-1.5 rounded-full bg-white/15 py-1.5 text-center text-[11px] font-bold">
                {isTaken(featured.id) ? "Claimed" : "Waiting for a claim"}
              </div>
            ) : myClaim ? (
              <a
                href={`/product/${featured.id}`}
                className="mt-1.5 block rounded-full bg-primary py-1.5 text-center text-[11px] font-black text-primary-foreground"
              >
                Yours! Pay now
              </a>
            ) : isTaken(featured.id) ? (
              <div className="mt-1.5 rounded-full bg-white/15 py-1.5 text-center text-[11px] font-bold">
                Claimed
              </div>
            ) : (
              <button
                onClick={() => void claim()}
                disabled={claiming}
                className="mt-1.5 w-full rounded-full bg-primary py-1.5 text-[12px] font-black text-primary-foreground disabled:opacity-50"
              >
                {claiming ? "..." : "Claim"}
              </button>
            )}
            <div className="mt-1 text-center text-[10px] opacity-70">
              Closes in {fmtClock(cardLeft)}
            </div>
          </div>
        )}

        {featured && phase === "closed" && !isHost && (
          <div className="absolute left-3 top-16 rounded-2xl bg-black/65 px-3 py-2 text-[12px] font-bold backdrop-blur">
            {featured.title}: claim window closed
          </div>
        )}

        {liveOn && (
          <div className="pointer-events-none absolute bottom-3 left-3 w-[55%] space-y-1">
            {chat.slice(-5).map((m) => (
              <div key={m.id} className="w-fit max-w-full rounded-2xl bg-black/55 px-3 py-1 text-[12px]">
                <b>{m.name}</b> {m.text}
              </div>
            ))}
          </div>
        )}
      </div>

      {isHost && broadcasting && (
        <div className="max-h-[42vh] space-y-3 overflow-y-auto bg-neutral-950 p-3">
          <div className="flex flex-wrap items-center gap-2">
            <button
              onClick={() => void flipCamera()}
              className="rounded-full bg-white/10 px-4 py-2 text-[12px] font-bold"
            >
              Flip camera
            </button>
            <button
              onClick={toggleMic}
              className="rounded-full bg-white/10 px-4 py-2 text-[12px] font-bold"
            >
              {micOn ? "Mute mic" : "Unmute mic"}
            </button>
            <span className="text-[11px] opacity-70">
              {videoViewers}/{MAX_VIDEO_VIEWERS} on video
            </span>
            <button
              onClick={() => void endLive()}
              className="ml-auto rounded-full bg-red-600 px-4 py-2 text-[12px] font-black"
            >
              End live
            </button>
          </div>

          {phase === "showing" && featured && (
            <div className="rounded-2xl bg-white/10 p-3">
              <div className="text-[13px] font-black">Showing: {featured.title}</div>
              <div className="text-[12px] opacity-80">
                Card opens by itself in {fmtClock(showingLeft)}
              </div>
              <div className="mt-2 flex gap-2">
                <button
                  onClick={() => void openCard()}
                  className="rounded-full bg-primary px-4 py-2 text-[12px] font-black text-primary-foreground"
                >
                  Done showing
                </button>
                <button
                  onClick={() => void clearItem()}
                  className="rounded-full bg-white/10 px-4 py-2 text-[12px] font-bold"
                >
                  Cancel
                </button>
              </div>
            </div>
          )}

          {(phase === "card" || phase === "closed") && featured && (
            <div className="rounded-2xl bg-white/10 p-3">
              <div className="text-[13px] font-black">{featured.title}</div>
              <div className="text-[12px] opacity-80">
                {isTaken(featured.id)
                  ? "Claimed. The buyer is paying now."
                  : phase === "card"
                    ? `Card open for ${fmtClock(cardLeft)}`
                    : "Card closed. Nobody claimed it."}
              </div>
              <div className="mt-2 flex gap-2">
                {!isTaken(featured.id) && (
                  <button
                    onClick={() => void openCard()}
                    className="rounded-full bg-white/10 px-4 py-2 text-[12px] font-bold"
                  >
                    Re-open card (1 min)
                  </button>
                )}
                <button
                  onClick={() => void clearItem()}
                  className="rounded-full bg-primary px-4 py-2 text-[12px] font-black text-primary-foreground"
                >
                  Next item
                </button>
              </div>
            </div>
          )}

          {phase === "idle" && (
            <div>
              <div className="mb-2 text-[11px] font-extrabold uppercase tracking-wide opacity-70">
                Pick an item to show
              </div>
              {inventory.length === 0 && (
                <p className="text-[12px] opacity-70">
                  No published items left. Publish your batch in the Batches tab, then come back.
                </p>
              )}
              <div className="space-y-2">
                {inventory.map((p) => (
                  <div key={p.id} className="flex items-center gap-3 rounded-2xl bg-white/10 p-2">
                    {p.images?.[0] ? (
                      <img
                        src={p.images[0]}
                        alt=""
                        className="h-12 w-12 rounded-xl object-cover"
                      />
                    ) : (
                      <div className="h-12 w-12 rounded-xl bg-white/10" />
                    )}
                    <div className="min-w-0 flex-1">
                      <div className="truncate text-[13px] font-black">{p.title}</div>
                      <div className="text-[11px] opacity-70">
                        {priceOf(p)}
                        {p.sizes?.[0] ? ` | ${p.sizes[0]}` : ""}
                        {isTaken(p.id) ? " | claimed" : ""}
                      </div>
                    </div>
                    <button
                      onClick={() => void pinItem(p.id)}
                      className="rounded-full bg-white px-4 py-2 text-[12px] font-black text-black"
                    >
                      Show
                    </button>
                  </div>
                ))}
              </div>
            </div>
          )}
        </div>
      )}

      {!isHost && session.status === "live" && (
        <div className="flex gap-2 bg-neutral-950 p-3">
          {userId ? (
            <>
              <input
                value={chatText}
                onChange={(e) => setChatText(e.target.value)}
                onKeyDown={(e) => {
                  if (e.key === "Enter") sendChat();
                }}
                maxLength={200}
                placeholder="Say something..."
                className="min-w-0 flex-1 rounded-full bg-white/10 px-4 py-2.5 text-sm outline-none"
              />
              <button
                onClick={sendChat}
                className="rounded-full bg-white px-5 py-2.5 text-sm font-black text-black"
              >
                Send
              </button>
            </>
          ) : (
            <Link
              to="/auth/login"
              className="w-full rounded-full bg-white py-2.5 text-center text-sm font-black text-black"
            >
              Sign in to chat and claim items
            </Link>
          )}
        </div>
      )}
    </div>
  );
}