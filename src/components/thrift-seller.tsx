import { useState, type ReactNode } from "react";
import { useQuery, useQueryClient } from "@tanstack/react-query";
import { toast } from "sonner";
import { supabase } from "@/integrations/supabase/client";

// The thrift tables and products.batch_id are newer than the generated types.
// eslint-disable-next-line @typescript-eslint/no-explicit-any
const db = supabase as any;

type Batch = { id: string; title: string; description: string | null; status: "draft" | "published" | "archived" };
type Item = { id: string; title: string; price_cents: number; condition: string; sizes: string[]; images: string[]; stock: number; published: boolean };
type LiveSession = { id: string; title: string; status: "scheduled" | "live" | "ended" | "cancelled"; scheduled_for: string | null; batch_id: string | null };

const kes = (cents: number) => `KES ${Math.round(cents / 100).toLocaleString("en-KE")}`;
const inputCls = "w-full rounded-2xl bg-card/60 px-4 py-3 text-sm outline-none";
const primaryBtn = "press glass-cherry rounded-full px-5 py-2.5 text-[13px] font-extrabold disabled:opacity-50";
const ghostBtn = "press glass rounded-full px-4 py-2 text-[12px] font-bold disabled:opacity-50";

function Field({ label, children }: { label: string; children: ReactNode }) {
  return (
    <label className="block">
      <span className="mb-1 block text-[11px] font-extrabold uppercase tracking-[0.14em] text-muted-foreground">{label}</span>
      {children}
    </label>
  );
}

function Chip({ children, tone }: { children: ReactNode; tone?: "live" | "muted" }) {
  return (
    <span className={`rounded-full px-2.5 py-0.5 text-[10px] font-black ${tone === "live" ? "bg-primary text-primary-foreground" : "glass-honey"}`}>
      {children}
    </span>
  );
}

/* ---------------------------------- Batches ---------------------------------- */

export function ThriftBatchesTab({ boutiqueId, userId }: { boutiqueId: string; userId: string }) {
  const qc = useQueryClient();
  const [title, setTitle] = useState("");
  const [description, setDescription] = useState("");
  const [saving, setSaving] = useState(false);
  const [openId, setOpenId] = useState<string | null>(null);
  const key = ["thrift-batches", boutiqueId];

  const { data: batches = [], isLoading } = useQuery({
    queryKey: key,
    queryFn: async () => {
      const { data, error } = await db.from("thrift_batches").select("*").eq("boutique_id", boutiqueId).order("created_at", { ascending: false });
      if (error) throw error;
      return (data ?? []) as Batch[];
    },
  });
  const refresh = () => qc.invalidateQueries({ queryKey: key });

  async function createBatch() {
    if (!title.trim()) return toast.error("Give your batch a name");
    setSaving(true);
    const { error } = await db.from("thrift_batches").insert({
      boutique_id: boutiqueId, owner_id: userId, title: title.trim(), description: description.trim() || null,
    });
    setSaving(false);
    if (error) return toast.error(error.message);
    setTitle(""); setDescription("");
    toast.success("Batch created. Add your items next.");
    refresh();
  }

  async function setStatus(b: Batch, status: Batch["status"]) {
    const { error } = await db.from("thrift_batches").update({ status }).eq("id", b.id);
    if (error) return toast.error(error.message);
    // Items go public with the batch; only unsold pieces are shown.
    const q = db.from("products").update({ published: status === "published" }).eq("batch_id", b.id);
    const { error: e2 } = await (status === "published" ? q.gte("stock", 1) : q);
    if (e2) return toast.error(e2.message);
    toast.success(status === "published" ? "Batch is live on MaeLove" : "Batch hidden");
    qc.invalidateQueries({ queryKey: ["thrift-items", b.id] });
    refresh();
  }

  async function removeBatch(b: Batch) {
    if (!window.confirm(`Delete "${b.title}"? Its items will be hidden from the shop.`)) return;
    await db.from("products").update({ published: false }).eq("batch_id", b.id);
    const { error } = await db.from("thrift_batches").delete().eq("id", b.id);
    if (error) return toast.error(error.message);
    toast.success("Batch deleted");
    refresh();
  }

  return (
    <div className="space-y-6">
      <div className="glass space-y-3 rounded-3xl p-5">
        <h2 className="font-display text-xl font-semibold">New batch</h2>
        <p className="text-[12px] text-muted-foreground">A batch is one drop of one-of-one pieces, like "Sunday denim haul". Each item is sold once.</p>
        <Field label="Batch name"><input className={inputCls} value={title} onChange={(e) => setTitle(e.target.value)} maxLength={120} placeholder="Sunday denim haul" /></Field>
        <Field label="Description (optional)"><textarea className={inputCls} rows={2} value={description} onChange={(e) => setDescription(e.target.value)} placeholder="What's in this drop?" /></Field>
        <button className={primaryBtn} disabled={saving} onClick={createBatch}>{saving ? "Creating..." : "Create batch"}</button>
      </div>

      <div className="space-y-3">
        <h2 className="font-display text-2xl font-semibold">Your batches</h2>
        {isLoading && <p className="text-sm text-muted-foreground">Loading...</p>}
        {!isLoading && batches.length === 0 && <p className="text-sm text-muted-foreground">No batches yet. Create your first one above.</p>}
        {batches.map((b) => (
          <div key={b.id} className="glass rounded-3xl p-4">
            <div className="flex flex-wrap items-center gap-2">
              <div className="min-w-0 flex-1">
                <div className="truncate text-[15px] font-black">{b.title}</div>
                {b.description && <div className="truncate text-[12px] text-muted-foreground">{b.description}</div>}
              </div>
              <Chip tone={b.status === "published" ? "live" : "muted"}>{b.status === "published" ? "Published" : b.status === "archived" ? "Archived" : "Draft"}</Chip>
            </div>
            <div className="mt-3 flex flex-wrap gap-2">
              <button className={ghostBtn} onClick={() => setOpenId(openId === b.id ? null : b.id)}>{openId === b.id ? "Close items" : "Items"}</button>
              {b.status === "published"
                ? <button className={ghostBtn} onClick={() => setStatus(b, "draft")}>Hide</button>
                : <button className={ghostBtn} onClick={() => setStatus(b, "published")}>Publish</button>}
              <button className={ghostBtn} onClick={() => removeBatch(b)}>Delete</button>
            </div>
            {openId === b.id && <BatchItems batch={b} boutiqueId={boutiqueId} userId={userId} />}
          </div>
        ))}
      </div>
    </div>
  );
}

function BatchItems({ batch, boutiqueId, userId }: { batch: Batch; boutiqueId: string; userId: string }) {
  const qc = useQueryClient();
  const itemsKey = ["thrift-items", batch.id];
  const [title, setTitle] = useState("");
  const [price, setPrice] = useState("");
  const [size, setSize] = useState("");
  const [condition, setCondition] = useState("pre-loved");
  const [category, setCategory] = useState("");
  const [typeId, setTypeId] = useState("");
  const [files, setFiles] = useState<File[]>([]);
  const [busy, setBusy] = useState(false);

  const { data: items = [] } = useQuery({
    queryKey: itemsKey,
    queryFn: async () => {
      const { data, error } = await db.from("products").select("id,title,price_cents,condition,sizes,images,stock,published").eq("batch_id", batch.id).order("created_at", { ascending: false });
      if (error) throw error;
      return (data ?? []) as Item[];
    },
  });

  const { data: lists } = useQuery({
    queryKey: ["thrift-form-lists"],
    staleTime: 5 * 60 * 1000,
    queryFn: async () => {
      const [c, t] = await Promise.all([
        db.from("categories").select("name").order("name"),
        db.from("commission_categories").select("id,name").order("name"),
      ]);
      return {
        names: ((c.data ?? []) as { name: string }[]).map((x) => x.name),
        types: (t.data ?? []) as { id: string; name: string }[],
      };
    },
  });

  async function addItem() {
    const priceNum = Number(price);
    if (!title.trim()) return toast.error("Give the item a name");
    if (!(priceNum > 0)) return toast.error("Enter a price in KES");
    if (files.length === 0) return toast.error("Add at least one photo");
    setBusy(true);
    try {
      const urls: string[] = [];
      for (const f of files.slice(0, 4)) {
        const ext = (f.name.split(".").pop() || "jpg").toLowerCase();
        const path = `${userId}/${crypto.randomUUID()}.${ext}`;
        const { error } = await supabase.storage.from("product-images").upload(path, f, { cacheControl: "3600", upsert: false });
        if (error) throw error;
        urls.push(supabase.storage.from("product-images").getPublicUrl(path).data.publicUrl);
      }
      const { error } = await db.from("products").insert({
        boutique_id: boutiqueId,
        owner_id: userId,
        batch_id: batch.id,
        title: title.trim(),
        category: category || lists?.names[0] || "Women",
        commission_category_id: typeId || null,
        price_cents: Math.round(priceNum * 100),
        currency: "KES",
        images: urls,
        image_front: urls[0],
        sizes: size.trim() ? [size.trim()] : [],
        condition,
        stock: 1,
        published: batch.status === "published",
      });
      if (error) throw error;
      setTitle(""); setPrice(""); setSize(""); setFiles([]);
      toast.success("Item added");
      qc.invalidateQueries({ queryKey: itemsKey });
    } catch (e) {
      toast.error(e instanceof Error ? e.message : "Couldn't add the item");
    } finally {
      setBusy(false);
    }
  }

  async function removeItem(it: Item) {
    const { error } = await db.from("products").delete().eq("id", it.id);
    if (error) {
      await db.from("products").update({ published: false }).eq("id", it.id);
      toast.message("This item has order history, so it was hidden instead of deleted.");
    }
    qc.invalidateQueries({ queryKey: itemsKey });
  }

  return (
    <div className="mt-4 space-y-4 border-t border-border/40 pt-4">
      <div className="grid gap-3 sm:grid-cols-2">
        <Field label="Item name"><input className={inputCls} value={title} onChange={(e) => setTitle(e.target.value)} placeholder="Levi's 501 high-waist jeans" /></Field>
        <Field label="Price (KES)"><input className={inputCls} type="number" inputMode="decimal" min="1" value={price} onChange={(e) => setPrice(e.target.value)} placeholder="1500" /></Field>
        <Field label="Size"><input className={inputCls} value={size} onChange={(e) => setSize(e.target.value)} placeholder="M or 32" /></Field>
        <Field label="Condition">
          <select className={inputCls} value={condition} onChange={(e) => setCondition(e.target.value)}>
            <option value="pre-loved">Pre-loved</option>
            <option value="vintage">Vintage</option>
          </select>
        </Field>
        <Field label="Shop category">
          <select className={inputCls} value={category} onChange={(e) => setCategory(e.target.value)}>
            <option value="">{lists?.names[0] ?? "Women"} (default)</option>
            {(lists?.names ?? []).map((n) => <option key={n} value={n}>{n}</option>)}
          </select>
        </Field>
        <Field label="Item type">
          <select className={inputCls} value={typeId} onChange={(e) => setTypeId(e.target.value)}>
            <option value="">Choose a type</option>
            {(lists?.types ?? []).map((t) => <option key={t.id} value={t.id}>{t.name}</option>)}
          </select>
        </Field>
      </div>
      <Field label="Photos (up to 4)">
        <input className="block w-full text-sm" type="file" accept="image/*" multiple onChange={(e) => setFiles(Array.from(e.target.files ?? []).slice(0, 4))} />
      </Field>
      <button className={primaryBtn} disabled={busy} onClick={addItem}>{busy ? "Uploading..." : "Add item (quantity 1)"}</button>

      <div className="space-y-2">
        {items.length === 0 && <p className="text-[12px] text-muted-foreground">No items in this batch yet.</p>}
        {items.map((it) => (
          <div key={it.id} className="flex items-center gap-3 rounded-2xl bg-card/50 p-2">
            {it.images?.[0] ? <img src={it.images[0]} alt="" className="h-14 w-14 rounded-xl object-cover" /> : <div className="h-14 w-14 rounded-xl bg-muted" />}
            <div className="min-w-0 flex-1">
              <div className="truncate text-[13px] font-black">{it.title}</div>
              <div className="text-[12px] text-muted-foreground">{kes(it.price_cents)}{it.sizes?.[0] ? ` · ${it.sizes[0]}` : ""} · {it.condition}</div>
            </div>
            <Chip tone={it.stock < 1 ? "muted" : it.published ? "live" : "muted"}>{it.stock < 1 ? "Sold" : it.published ? "Live" : "Hidden"}</Chip>
            <button className={ghostBtn} onClick={() => removeItem(it)}>Remove</button>
          </div>
        ))}
      </div>
    </div>
  );
}

/* ----------------------------------- Lives ----------------------------------- */

export function ThriftLivesTab({ boutiqueId, userId }: { boutiqueId: string; userId: string }) {
  const qc = useQueryClient();
  const key = ["thrift-lives", boutiqueId];
  const [title, setTitle] = useState("");
  const [when, setWhen] = useState("");
  const [batchId, setBatchId] = useState("");
  const [saving, setSaving] = useState(false);

  const { data: sessions = [] } = useQuery({
    queryKey: key,
    queryFn: async () => {
      const { data, error } = await db.from("live_sessions").select("*").eq("boutique_id", boutiqueId).order("created_at", { ascending: false });
      if (error) throw error;
      return (data ?? []) as LiveSession[];
    },
  });
  const { data: batches = [] } = useQuery({
    queryKey: ["thrift-batches", boutiqueId],
    queryFn: async () => {
      const { data, error } = await db.from("thrift_batches").select("*").eq("boutique_id", boutiqueId).order("created_at", { ascending: false });
      if (error) throw error;
      return (data ?? []) as Batch[];
    },
  });
  const refresh = () => qc.invalidateQueries({ queryKey: key });
  const batchName = (id: string | null) => batches.find((b) => b.id === id)?.title;

  async function schedule() {
    if (!title.trim()) return toast.error("Give your live a title");
    setSaving(true);
    const { error } = await db.from("live_sessions").insert({
      boutique_id: boutiqueId, owner_id: userId, title: title.trim(),
      batch_id: batchId || null,
      scheduled_for: when ? new Date(when).toISOString() : null,
    });
    setSaving(false);
    if (error) return toast.error(error.message);
    setTitle(""); setWhen(""); setBatchId("");
    toast.success("Live scheduled");
    refresh();
  }

  async function setStatus(s: LiveSession, status: LiveSession["status"]) {
    const { error } = await db.from("live_sessions").update({ status }).eq("id", s.id);
    if (error) return toast.error(error.message);
    refresh();
  }

  async function remove(s: LiveSession) {
    if (!window.confirm(`Delete "${s.title}"?`)) return;
    const { error } = await db.from("live_sessions").delete().eq("id", s.id);
    if (error) return toast.error(error.message);
    refresh();
  }

  return (
    <div className="space-y-6">
      <div className="glass space-y-3 rounded-3xl p-5">
        <h2 className="font-display text-xl font-semibold">Schedule a live</h2>
        <Field label="Title"><input className={inputCls} value={title} onChange={(e) => setTitle(e.target.value)} maxLength={120} placeholder="Friday night denim live" /></Field>
        <div className="grid gap-3 sm:grid-cols-2">
          <Field label="Date and time"><input className={inputCls} type="datetime-local" value={when} onChange={(e) => setWhen(e.target.value)} /></Field>
          <Field label="Batch to sell">
            <select className={inputCls} value={batchId} onChange={(e) => setBatchId(e.target.value)}>
              <option value="">No batch yet</option>
              {batches.map((b) => <option key={b.id} value={b.id}>{b.title}</option>)}
            </select>
          </Field>
        </div>
        <button className={primaryBtn} disabled={saving} onClick={schedule}>{saving ? "Scheduling..." : "Schedule live"}</button>
      </div>

      <div className="space-y-3">
        <h2 className="font-display text-2xl font-semibold">Your lives</h2>
        {sessions.length === 0 && <p className="text-sm text-muted-foreground">No lives yet.</p>}
        {sessions.map((s) => (
          <div key={s.id} className="glass rounded-3xl p-4">
            <div className="flex flex-wrap items-center gap-2">
              <div className="min-w-0 flex-1">
                <div className="truncate text-[15px] font-black">{s.title}</div>
                <div className="text-[12px] text-muted-foreground">
                  {s.scheduled_for ? new Date(s.scheduled_for).toLocaleString("en-KE", { dateStyle: "medium", timeStyle: "short" }) : "No time set"}
                  {batchName(s.batch_id) ? ` · ${batchName(s.batch_id)}` : ""}
                </div>
              </div>
              <Chip tone={s.status === "live" ? "live" : "muted"}>{s.status === "live" ? "Live now" : s.status[0].toUpperCase() + s.status.slice(1)}</Chip>
            </div>
            <div className="mt-3 flex flex-wrap gap-2">
              {(s.status === "scheduled" || s.status === "live") && <a className={ghostBtn} href={`/live/${s.id}`}>{s.status === "live" ? "Return to live" : "Go live"}</a>}
              {s.status === "scheduled" && <button className={ghostBtn} onClick={() => setStatus(s, "cancelled")}>Cancel</button>}
              <button className={ghostBtn} onClick={() => remove(s)}>Delete</button>
            </div>
          </div>
        ))}
      </div>
    </div>
  );
}