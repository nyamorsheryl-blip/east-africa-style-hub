import { createFileRoute, Link, useNavigate } from "@tanstack/react-router";
import { useQuery } from "@tanstack/react-query";
import { useEffect, useMemo, useRef, useState } from "react";
import { Zap, Sparkles, ArrowRight } from "lucide-react";
import { supabase } from "@/integrations/supabase/client";
import { BottomNav } from "@/components/ml/bottom-nav";
import { Section, Rail } from "@/components/ml/section";
import { Chip, ChipRow } from "@/components/ml/chips";
import { ProductCard, type ProductCardData } from "@/components/ml/product-card";
import { StoreCard, type StoreCardData } from "@/components/ml/store-card";
import { ProductSkeletonGrid } from "@/components/ml/states";
import { TopBar } from "@/components/ml/top-bar";
import { SearchBar } from "@/components/ml/search-bar";
import { getRecentlyViewedIds } from "@/lib/recently-viewed";
import {
  DEMO_PRODUCTS,
  DEMO_STORES,
  CATEGORY_CHIPS,
  POPULAR_CATEGORIES,
  FUTURE_LANES,
  AI_FEATURES,
  IMAGES,
} from "@/lib/demo-data";

const MAX_FEED_ITEMS = 48;

export const Route = createFileRoute("/")({
  head: () => ({
    meta: [
      { title: "MaeLove" },
      {
        name: "description",
        content:
          "Shop luxury boutique fashion, jewellery and shoes from independent East African designers. Trusted sellers, worldwide delivery.",
      },
      { property: "og:title", content: "MaeLove" },
      {
        property: "og:description",
        content: "Discover trending pieces, flash deals and featured boutiques on MaeLove.",
      },
      { property: "og:type", content: "website" },
      { name: "twitter:card", content: "summary_large_image" },
    ],
  }),
  component: Home,
});

function toCard(row: Record<string, unknown>, i: number): ProductCardData {
  const images = (row.images as string[] | null) ?? [];
  const reviewCount = (row.review_count as number | null) ?? 0;
  return {
    id: row.id as string,
    title: row.title as string,
    store: (row.boutiques as { name?: string } | null)?.name,
    price_cents: row.price_cents as number,
    sale_price_cents: (row.sale_price_cents as number | null) ?? null,
    currency: (row.currency as string) ?? "USD",
    image: images[0] ?? DEMO_PRODUCTS[i % DEMO_PRODUCTS.length].image,
    badge: row.sale_price_cents ? "SALE" : null,
    rating: reviewCount > 0 ? (row.avg_rating as number) : undefined,
    reviews: reviewCount > 0 ? reviewCount : undefined,
  };
}

function Home() {
  const navigate = useNavigate();
  const [category, setCategory] = useState("All");
  const [visible, setVisible] = useState(6);
  const [recentIds, setRecentIds] = useState<string[]>([]);
  const sentinel = useRef<HTMLDivElement | null>(null);

  useEffect(() => {
    setRecentIds(getRecentlyViewedIds());
  }, []);

  const { data: products, isLoading } = useQuery({
    queryKey: ["home-products"],
    queryFn: async () => {
      const { data, error } = await supabase
        .from("products")
        .select("*, boutiques(name)")
        .eq("published", true)
        .order("created_at", { ascending: false })
        .limit(24);
      if (error) throw error;
      return data ?? [];
    },
  });

  const { data: boutiquesData } = useQuery({
    queryKey: ["home-boutiques"],
    queryFn: async () => {
      const { data, error } = await supabase
        .from("boutiques")
        .select("id, slug, name, city, logo_url, cover_url, verified")
        .eq("verified", true)
        .limit(10);
      if (error) throw error;
      return data ?? [];
    },
  });

  const { data: recentProducts } = useQuery({
    queryKey: ["recently-viewed-products", recentIds.join(",")],
    enabled: recentIds.length > 0,
    queryFn: async () => {
      const { data, error } = await supabase
        .from("products")
        .select("*, boutiques(name)")
        .in("id", recentIds)
        .eq("published", true);
      if (error) throw error;
      return data ?? [];
    },
  });

  const allCards: ProductCardData[] = useMemo(() => {
    if (products && products.length > 0) {
      return products.map((r, i) => toCard(r as Record<string, unknown>, i));
    }
    return DEMO_PRODUCTS.map((p) => ({ ...p }));
  }, [products]);

  const catalog: ProductCardData[] = useMemo(() => {
    if (category === "All") return allCards;
    const target = category.toLowerCase();
    const rawRows = (products ?? []) as Record<string, unknown>[];
    if (rawRows.length > 0) {
      const matched = rawRows
        .filter((r) => {
          const cat = String(r.category ?? r.category_name ?? "").toLowerCase();
          const title = String(r.title ?? "").toLowerCase();
          return cat.includes(target) || title.includes(target);
        })
        .map((r, i) => toCard(r, i));
      if (matched.length > 0) return matched;
    }
    const demoMatched = allCards.filter(
      (p) =>
        p.title.toLowerCase().includes(target) ||
        String(p.badge ?? "").toLowerCase().includes(target),
    );
    return demoMatched.length > 0 ? demoMatched : allCards;
  }, [allCards, category, products]);

  const ratingsByBoutique = useMemo(() => {
    const map = new Map<string, { totalWeighted: number; totalCount: number }>();
    for (const r of products ?? []) {
      const row = r as Record<string, unknown>;
      const boutiqueId = row.boutique_id as string | null;
      const reviewCount = (row.review_count as number | null) ?? 0;
      const avgRating = row.avg_rating as number | null;
      if (!boutiqueId || !reviewCount || avgRating == null) continue;
      const entry = map.get(boutiqueId) ?? { totalWeighted: 0, totalCount: 0 };
      entry.totalWeighted += avgRating * reviewCount;
      entry.totalCount += reviewCount;
      map.set(boutiqueId, entry);
    }
    return map;
  }, [products]);

  const featuredStores: StoreCardData[] = useMemo(() => {
    if (boutiquesData && boutiquesData.length > 0) {
      return boutiquesData.map((b) => {
        const r = ratingsByBoutique.get(b.id);
        return {
          slug: b.slug,
          name: b.name,
          city: b.city ?? "",
          image: b.cover_url ?? b.logo_url ?? IMAGES.hero,
          verified: b.verified ?? false,
          trust: b.verified ? 95 : 70,
          rating: r ? r.totalWeighted / r.totalCount : undefined,
          reviewCount: r?.totalCount,
        };
      });
    }
    return DEMO_STORES;
  }, [boutiquesData, ratingsByBoutique]);

  const recentlyViewedCards: ProductCardData[] = useMemo(() => {
    if (!recentProducts || recentProducts.length === 0) return allCards.slice(2, 8);
    const byId = new Map(recentProducts.map((r) => [r.id as string, r]));
    const ordered = recentIds
      .map((id) => byId.get(id))
      .filter(Boolean) as Record<string, unknown>[];
    return ordered.length > 0 ? ordered.map((r, i) => toCard(r, i)) : allCards.slice(2, 8);
  }, [recentProducts, recentIds, allCards]);

  const flashDeals: ProductCardData[] = useMemo(() => {
    const discounted = catalog.filter((p) => p.sale_price_cents != null);
    const source = discounted.length > 0 ? discounted : catalog;
    return source.slice(0, 6).map((p) => ({ ...p, badge: "FLASH" }));
  }, [catalog]);

  useEffect(() => {
    const el = sentinel.current;
    if (!el || catalog.length === 0) return;
    const io = new IntersectionObserver((entries) => {
      if (entries[0]?.isIntersecting) {
        setVisible((v) => Math.min(v + 4, MAX_FEED_ITEMS));
      }
    });
    io.observe(el);
    return () => io.disconnect();
  }, [catalog.length]);

  const feed = useMemo(
    () =>
      Array.from({ length: visible }, (_, i) => {
        const base = catalog[i % catalog.length];
        return {
          ...base,
          id: i < catalog.length ? base.id : `${base.id}-feed-${i}`,
        };
      }),
    [catalog, visible],
  );

  return (
    <div className="page-enter min-h-screen pb-32">
      <TopBar title="Home" />

      <div className="px-5 pt-1">
        <SearchBar
          onSubmit={() => {
            void navigate({ to: "/explore" });
          }}
        />
      </div>

      <ChipRow>
        {CATEGORY_CHIPS.map((c) => (
          <Chip
            key={c}
            active={c === category}
            onClick={() => {
              setCategory(c);
              setVisible(6);
            }}
          >
            {c}
          </Chip>
        ))}
      </ChipRow>

      {/* Hero */}
      <section className="rise mt-6 px-5">
        <div className="relative overflow-hidden rounded-[2rem] shadow-[var(--shadow-soft)]">
          <img
            src={IMAGES.hero}
            alt="Editorial look from the MaeLove women's edit"
            className="h-[420px] w-full object-cover"
          />
          <div
            className="absolute inset-0"
            style={{
              background:
                "linear-gradient(180deg, transparent 30%, color-mix(in oklab, black 62%, transparent))",
            }}
          />
          <div className="absolute inset-x-0 bottom-0 p-6">
            <span className="glass-blush inline-flex rounded-full px-3 py-1 text-[10px] font-extrabold uppercase tracking-[0.18em]">
              New season
            </span>
            <h1 className="mt-3 text-4xl font-black leading-[0.95] tracking-tight text-white">
              The Women&apos;s
              <br />
              Edit
            </h1>
            <p className="mt-2 max-w-[16rem] text-sm text-white/80">
              Handmade luxury from 240+ independent boutiques.
            </p>
            <Link to="/explore" className="btn-base btn-primary mt-5">
              Shop now <ArrowRight className="h-4 w-4" />
            </Link>
          </div>
        </div>
      </section>

      {/* Trending */}
      <Section
        title="Trending now"
        subtitle="What everyone is saving this week"
        action="See all"
        actionTo="/explore"
      >
        {isLoading ? (
          <ProductSkeletonGrid count={2} />
        ) : (
          <Rail>
            {catalog.slice(0, 6).map((p, i) => (
              <ProductCard key={`t-${p.id}-${i}`} p={p} variant="rail" />
            ))}
          </Rail>
        )}
      </Section>

      {/* Flash deals */}
      <Section
        title="Flash deals"
        subtitle="Limited-time offers from our sellers"
        action="All deals"
        actionTo="/explore"
      >
        <div className="px-5">
          <div className="glass-cherry mb-3 flex items-center gap-2 rounded-2xl px-4 py-3 text-sm font-bold">
            <Zap className="h-4 w-4" /> Up to 40% off selected boutiques
          </div>
        </div>
        <Rail>
          {flashDeals.map((p, i) => (
            <ProductCard key={`f-${p.id}-${i}`} p={p} variant="rail" />
          ))}
        </Rail>
      </Section>

      {/* Popular categories */}
      <Section title="Popular categories">
        <div className="grid grid-cols-2 gap-3 px-5">
          {POPULAR_CATEGORIES.map((c) => (
            <Link
              key={c.slug}
              to="/explore"
              search={{ q: c.label }}
              className="press relative block aspect-[5/4] overflow-hidden rounded-3xl"
            >
              <img
                src={c.image}
                alt={c.label}
                loading="lazy"
                className="h-full w-full object-cover"
              />
              <div
                className="absolute inset-0"
                style={{
                  background:
                    "linear-gradient(180deg, transparent 40%, color-mix(in oklab, black 55%, transparent))",
                }}
              />
              <span className="absolute bottom-4 left-4 text-lg font-black text-white">
                {c.label}
              </span>
            </Link>
          ))}
        </div>
      </Section>

      {/* Featured stores */}
      <Section
        title="Featured stores"
        subtitle="Verified boutiques with top trust scores"
        action="Explore"
        actionTo="/explore"
      >
        <Rail>
          {featuredStores.map((s) => (
            <StoreCard key={s.slug} s={s} />
          ))}
        </Rail>
      </Section>

      {/* New arrivals */}
      <Section title="New arrivals" action="See all" actionTo="/explore">
        <Rail>
          {catalog.slice(0, 6).map((p, i) => (
            <ProductCard
              key={`n-${p.id}-${i}`}
              p={{ ...p, badge: "NEW" }}
              variant="rail"
            />
          ))}
        </Rail>
      </Section>

      {/* Nearby sellers */}
      <Section title="Nearby sellers" subtitle="Boutiques near you">
        <div className="space-y-3 px-5">
          {featuredStores.slice(0, 3).map((s) => (
            <Link
              key={`near-${s.slug}`}
              to="/store/$slug"
              params={{ slug: s.slug }}
              className="press glass flex items-center gap-4 rounded-3xl p-3"
            >
              <img
                src={s.image}
                alt={s.name}
                className="h-14 w-14 rounded-2xl object-cover"
                loading="lazy"
              />
              <div className="min-w-0 flex-1">
                <div className="truncate text-sm font-black">{s.name}</div>
                <div className="text-[11px] text-muted-foreground">
                  {s.city || "East Africa"}
                </div>
              </div>
              <span className="glass-blush rounded-full px-3 py-1.5 text-[11px] font-extrabold">
                Visit
              </span>
            </Link>
          ))}
        </div>
      </Section>

      {/* Recently viewed */}
      <Section title="Recently viewed">
        <Rail>
          {recentlyViewedCards.map((p, i) => (
            <ProductCard
              key={`r-${p.id}-${i}`}
              p={{ ...p, badge: null }}
              variant="rail"
            />
          ))}
        </Rail>
      </Section>

      {/* Future lanes */}
      <Section
        title="More ways to shop"
        subtitle="Live, rentals, auctions, digital & services"
      >
        <Rail>
          {FUTURE_LANES.map((l) => (
            <div key={l.key} className="card-ml w-[200px] shrink-0 snap-start">
              <div className="text-2xl">{l.emoji}</div>
              <div className="mt-3 text-sm font-black">{l.title}</div>
              <p className="mt-1 text-[12px] leading-snug text-muted-foreground">
                {l.copy}
              </p>
              <span className="mt-4 inline-flex rounded-full bg-muted px-2.5 py-1 text-[10px] font-extrabold uppercase tracking-wide text-muted-foreground">
                Coming soon
              </span>
            </div>
          ))}
        </Rail>
      </Section>

      {/* AI */}
      <Section title="AI at MaeLove" subtitle="Personal styling, powered by you">
        <div className="grid grid-cols-2 gap-3 px-5">
          {AI_FEATURES.map((f) => (
            <div key={f.title} className="card-ml">
              <div className="text-xl">{f.emoji}</div>
              <div className="mt-2 text-[13px] font-black leading-tight">
                {f.title}
              </div>
              <p className="mt-1 text-[11px] leading-snug text-muted-foreground">
                {f.copy}
              </p>
            </div>
          ))}
        </div>
      </Section>

      {/* Suggested / infinite feed */}
      <Section title="Suggested for you" subtitle="Refined as you browse">
        <div className="mb-3 flex items-center gap-2 px-5 text-[12px] font-bold text-primary">
          <Sparkles className="h-3.5 w-3.5" /> AI recommendations
        </div>
        <div className="grid grid-cols-2 gap-3 px-5">
          {feed.map((p) => (
            <ProductCard key={`s-${p.id}`} p={p} />
          ))}
        </div>
        <div ref={sentinel} className="h-16" />
        {(isLoading || visible < MAX_FEED_ITEMS) && (
          <div className="px-5">
            <ProductSkeletonGrid count={2} />
          </div>
        )}
      </Section>

      <BottomNav />
    </div>
  );
}