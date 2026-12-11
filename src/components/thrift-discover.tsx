import { Link } from "@tanstack/react-router";
import { useQuery } from "@tanstack/react-query";
import { supabase } from "@/integrations/supabase/client";

// eslint-disable-next-line @typescript-eslint/no-explicit-any
const db = supabase as any;

type LiveRow = { id: string; title: string; status: "live" | "scheduled"; scheduled_for: string | null; boutiques?: { name?: string } | null };
type BatchRow = { id: string; title: string; description: string | null; boutiques?: { name?: string; slug?: string } | null };

export function ThriftDiscover() {
  const { data: lives = [] } = useQuery({
    queryKey: ["thrift-lives-public"],
    refetchInterval: 15000,
    queryFn: async () => {
      const { data, error } = await db.from("live_sessions").select("id,title,status,scheduled_for,boutiques(name)").in("status", ["live", "scheduled"]).limit(20);
      if (error) throw error;
      const rows = (data ?? []) as LiveRow[];
      return rows.sort((a, b) => (a.status === b.status ? (a.scheduled_for ?? "").localeCompare(b.scheduled_for ?? "") : a.status === "live" ? -1 : 1));
    },
  });
  const { data: batches = [] } = useQuery({
    queryKey: ["thrift-batches-public"],
    queryFn: async () => {
      const { data, error } = await db.from("thrift_batches").select("id,title,description,boutiques(name,slug)").eq("status", "published").order("created_at", { ascending: false }).limit(12);
      if (error) throw error;
      return (data ?? []) as BatchRow[];
    },
  });

  if (lives.length === 0 && batches.length === 0) return null;

  return (
    <div className="mt-4 space-y-5">
      {lives.length > 0 && (
        <section>
          <h2 className="px-5 text-[15px] font-black">Live shopping</h2>
          <div className="mt-2 flex gap-3 overflow-x-auto px-5 pb-1">
            {lives.map((l) => (
              <Link key={l.id} to={"/live/$id" as never} params={{ id: l.id } as never} className="press glass w-56 shrink-0 rounded-3xl p-4">
                <div className="flex items-center gap-2">
                  {l.status === "live"
                    ? <span className="rounded-full bg-red-600 px-2.5 py-0.5 text-[10px] font-black text-white">LIVE NOW</span>
                    : <span className="glass-honey rounded-full px-2.5 py-0.5 text-[10px] font-black">Upcoming</span>}
                </div>
                <div className="mt-2 truncate text-[14px] font-black">{l.title}</div>
                <div className="truncate text-[12px] text-muted-foreground">{l.boutiques?.name ?? "MaeLove seller"}</div>
                {l.status === "scheduled" && l.scheduled_for && (
                  <div className="mt-1 text-[11px] font-bold">{new Date(l.scheduled_for).toLocaleString("en-KE", { dateStyle: "medium", timeStyle: "short" })}</div>
                )}
              </Link>
            ))}
          </div>
        </section>
      )}
      {batches.length > 0 && (
        <section>
          <h2 className="px-5 text-[15px] font-black">New batches</h2>
          <div className="mt-2 flex gap-3 overflow-x-auto px-5 pb-1">
            {batches.map((b) => (
              <Link key={b.id} to="/store/$slug" params={{ slug: b.boutiques?.slug ?? "" }} className="press glass w-56 shrink-0 rounded-3xl p-4">
                <div className="truncate text-[14px] font-black">{b.title}</div>
                <div className="truncate text-[12px] text-muted-foreground">{b.boutiques?.name ?? "MaeLove seller"}</div>
                {b.description && <div className="mt-1 line-clamp-2 text-[11px]">{b.description}</div>}
              </Link>
            ))}
          </div>
        </section>
      )}
    </div>
  );
}