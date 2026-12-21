import { haversineMeters, round5 } from '../geo.js';
import { readMvtLayer } from '../mvt.js';
import type { Coord } from '../types.js';

const UA = 'garmin-uk-nav/0.4.1 (https://github.com/haroutB5/garmin-uk-nav)';
const CACHE_TTL_MS = 15 * 60 * 1000;
const TILE_CACHE_MAX = 90;

export interface LocalPoiMatch {
  name: string;
  road: string;
  cls: string;
  sub: string;
  lat: number;
  lon: number;
  distM: number;
  /** Higher = better match (exact/brand match > category match). */
  score: number;
}

interface CachedTilePoi {
  name: string;
  norm: string;
  tokens: string[];
  compact: string;
  cls: string;
  sub: string;
  road: string;
  lat: number;
  lon: number;
}

const tileCache = new Map<string, { at: number; pois: CachedTilePoi[] }>();
let tileTemplatePromise: Promise<string | null> | null = null;

/**
 * The tile URL comes from OpenFreeMap's TileJSON; only follow it if it stays on
 * https://*.openfreemap.org, so a bad TileJSON can't send map lookups elsewhere.
 */
export function isTrustedTileTemplate(tpl: unknown): tpl is string {
  if (typeof tpl !== 'string' || !tpl.includes('{z}')) return false;
  try {
    const u = new URL(tpl.replace(/\{[zxy]\}/g, '0'));
    return u.protocol === 'https:' && (u.hostname === 'openfreemap.org' || u.hostname.endsWith('.openfreemap.org'));
  } catch {
    return false;
  }
}

async function getOpenFreeMapTemplate(fetchImpl: typeof fetch): Promise<string | null> {
  if (!tileTemplatePromise) {
    tileTemplatePromise = (async () => {
      try {
        const res = await fetchImpl('https://tiles.openfreemap.org/planet', {
          headers: { 'User-Agent': UA },
          signal: AbortSignal.timeout(3000),
        });
        if (!res.ok) return null;
        const json = (await res.json()) as { tiles?: string[] };
        const tpl = json.tiles?.[0];
        return isTrustedTileTemplate(tpl) ? tpl : null;
      } catch {
        return null;
      }
    })();
  }
  const tpl = await tileTemplatePromise;
  if (!tpl) tileTemplatePromise = null;
  return tpl;
}

export function normalizeSearchText(raw: string): string {
  return raw
    .toLowerCase()
    .normalize('NFD')
    .replace(/[\u0300-\u036f]/g, '')
    .replace(/['’`]/g, '')
    .replace(/&/g, ' and ')
    .replace(/[^a-z0-9]+/g, ' ')
    .trim();
}

const SKIP_CLASSES = new Set([
  'parking',
  'bicycle_parking',
  'lift_gate',
  'gate',
  'post',
  'post_box',
  'charging_station',
  'bench',
  'waste_basket',
  'recycling',
  'toilets',
  'atm',
  'vending_machine',
  'telephone',
  'bollard',
  'barrier',
]);

/** Common UK store/chain abbreviations -> expanded normalized forms. */
const UK_BRAND_ALIASES: Record<string, string[]> = {
  'm and s': ['marks and spencer'],
  ms: ['marks and spencer'],
  'marks and spencers': ['marks and spencer'],
  'marks spencer': ['marks and spencer'],
  sainsburys: ['sainsburys', 'sainsbury'],
  sainsbury: ['sainsburys', 'sainsbury'],
  mcdonalds: ['mcdonalds'],
  maccies: ['mcdonalds'],
  nandos: ['nandos'],
  pret: ['pret a manger', 'pret'],
  tkmaxx: ['tk maxx'],
  'tk maxx': ['tk maxx'],
  coop: ['co op', 'coop'],
  'co op': ['co op', 'coop'],
  whsmith: ['whsmith', 'wh smith'],
  'wh smith': ['whsmith', 'wh smith'],
  'h and m': ['h and m', 'hm'],
  'b and q': ['b and q'],
  'b and m': ['b and m'],
  asda: ['asda'],
  tesco: ['tesco'],
  lidl: ['lidl'],
  aldi: ['aldi'],
  waitrose: ['waitrose'],
  morrisons: ['morrisons'],
  iceland: ['iceland'],
  costa: ['costa'],
  starbucks: ['starbucks'],
  nero: ['caffe nero', 'nero'],
  'caffe nero': ['caffe nero'],
  greggs: ['greggs'],
  boots: ['boots'],
  superdrug: ['superdrug'],
  primark: ['primark'],
  argos: ['argos'],
  ikea: ['ikea'],
  wetherspoons: ['wetherspoon', 'jd wetherspoon'],
  spoons: ['wetherspoon'],
};

interface CategoryRule {
  matches: (cls: string, sub: string) => boolean;
  prefer?: (cls: string, sub: string) => boolean;
}

const CATEGORY_MAP: Record<string, CategoryRule> = {
  coffee: {
    matches: (c, s) => s === 'cafe' || s === 'coffee' || c === 'cafe',
  },
  'coffee shop': {
    matches: (c, s) => s === 'cafe' || s === 'coffee' || c === 'cafe',
  },
  'coffee shops': {
    matches: (c, s) => s === 'cafe' || s === 'coffee' || c === 'cafe',
  },
  cafe: {
    matches: (c, s) => s === 'cafe' || s === 'coffee' || c === 'cafe',
  },
  cafes: {
    matches: (c, s) => s === 'cafe' || s === 'coffee' || c === 'cafe',
  },
  supermarket: {
    matches: (c, s) => s === 'supermarket' || s === 'convenience' || c === 'grocery',
    prefer: (_c, s) => s === 'supermarket',
  },
  supermarkets: {
    matches: (c, s) => s === 'supermarket' || s === 'convenience' || c === 'grocery',
    prefer: (_c, s) => s === 'supermarket',
  },
  grocery: {
    matches: (c, s) => s === 'supermarket' || s === 'convenience' || c === 'grocery',
    prefer: (_c, s) => s === 'supermarket',
  },
  groceries: {
    matches: (c, s) => s === 'supermarket' || s === 'convenience' || c === 'grocery',
    prefer: (_c, s) => s === 'supermarket',
  },
  store: {
    matches: (c, s) =>
      s === 'supermarket' || s === 'convenience' || s === 'department_store' || c === 'shop' || c === 'grocery',
    prefer: (_c, s) => s === 'supermarket' || s === 'department_store',
  },
  stores: {
    matches: (c, s) =>
      s === 'supermarket' || s === 'convenience' || s === 'department_store' || c === 'shop' || c === 'grocery',
    prefer: (_c, s) => s === 'supermarket' || s === 'department_store',
  },
  shop: {
    matches: (c, s) =>
      s === 'supermarket' || s === 'convenience' || s === 'department_store' || c === 'shop' || c === 'grocery',
    prefer: (_c, s) => s === 'supermarket' || s === 'department_store',
  },
  shops: {
    matches: (c, s) =>
      s === 'supermarket' || s === 'convenience' || s === 'department_store' || c === 'shop' || c === 'grocery',
    prefer: (_c, s) => s === 'supermarket' || s === 'department_store',
  },
  convenience: {
    matches: (c, s) => s === 'convenience' || s === 'supermarket' || c === 'grocery',
  },
  pharmacy: {
    matches: (_c, s) => s === 'pharmacy' || s === 'chemist',
  },
  pharmacies: {
    matches: (_c, s) => s === 'pharmacy' || s === 'chemist',
  },
  chemist: {
    matches: (_c, s) => s === 'pharmacy' || s === 'chemist',
  },
  bakery: {
    matches: (_c, s) => s === 'bakery',
  },
  bakeries: {
    matches: (_c, s) => s === 'bakery',
  },
  pub: {
    matches: (_c, s) => s === 'pub' || s === 'bar',
    prefer: (_c, s) => s === 'pub',
  },
  pubs: {
    matches: (_c, s) => s === 'pub' || s === 'bar',
    prefer: (_c, s) => s === 'pub',
  },
  bar: {
    matches: (_c, s) => s === 'bar' || s === 'pub',
    prefer: (_c, s) => s === 'bar',
  },
  bars: {
    matches: (_c, s) => s === 'bar' || s === 'pub',
    prefer: (_c, s) => s === 'bar',
  },
  restaurant: {
    matches: (_c, s) => s === 'restaurant' || s === 'fast_food',
    prefer: (_c, s) => s === 'restaurant',
  },
  restaurants: {
    matches: (_c, s) => s === 'restaurant' || s === 'fast_food',
    prefer: (_c, s) => s === 'restaurant',
  },
  gym: {
    matches: (_c, s) => s === 'fitness_centre' || s === 'sports_centre',
  },
  gyms: {
    matches: (_c, s) => s === 'fitness_centre' || s === 'sports_centre',
  },
  bank: {
    matches: (_c, s) => s === 'bank',
  },
  banks: {
    matches: (_c, s) => s === 'bank',
  },
  'post office': {
    matches: (_c, s) => s === 'post_office',
  },
  hospital: {
    matches: (_c, s) => s === 'hospital' || s === 'clinic',
    prefer: (_c, s) => s === 'hospital',
  },
  hospitals: {
    matches: (_c, s) => s === 'hospital' || s === 'clinic',
    prefer: (_c, s) => s === 'hospital',
  },
  hotel: {
    matches: (c, s) => s === 'hotel' || c === 'lodging',
  },
  hotels: {
    matches: (c, s) => s === 'hotel' || c === 'lodging',
  },
  park: {
    matches: (c, s) => c === 'park' || s === 'park',
  },
  parks: {
    matches: (c, s) => c === 'park' || s === 'park',
  },
  cinema: {
    matches: (_c, s) => s === 'cinema',
  },
  cinemas: {
    matches: (_c, s) => s === 'cinema',
  },
  petrol: {
    matches: (_c, s) => s === 'fuel',
  },
  'petrol station': {
    matches: (_c, s) => s === 'fuel',
  },
};

/** A chain we know by name, so its shops always win over a town of the same name. */
export function isBrandQuery(rawQuery: string): boolean {
  const q = normalizeSearchText(rawQuery);
  return Boolean(UK_BRAND_ALIASES[q] ?? UK_BRAND_ALIASES[q.replace(/\s+/g, '')]);
}

export function isCategoryQuery(rawQuery: string): boolean {
  return Boolean(CATEGORY_MAP[normalizeSearchText(rawQuery)]);
}

function tileToLatLon(z: number, tx: number, ty: number, x: number, y: number, extent: number): [number, number] {
  const n = 2 ** z;
  const fx = tx + x / extent;
  const fy = ty + y / extent;
  const lon = (fx / n) * 360 - 180;
  const latRad = Math.atan(Math.sinh(Math.PI * (1 - (2 * fy) / n)));
  const lat = (latRad * 180) / Math.PI;
  return [round5(lat), round5(lon)];
}

function pointToSegDistSq(px: number, py: number, ax: number, ay: number, bx: number, by: number): number {
  const dx = bx - ax;
  const dy = by - ay;
  const len2 = dx * dx + dy * dy;
  if (len2 <= 1e-6) return (px - ax) ** 2 + (py - ay) ** 2;
  const t = Math.max(0, Math.min(1, ((px - ax) * dx + (py - ay) * dy) / len2));
  const cx = ax + t * dx;
  const cy = ay + t * dy;
  return (px - cx) ** 2 + (py - cy) ** 2;
}

async function loadTilePois(
  z: number,
  tx: number,
  ty: number,
  tpl: string,
  fetchImpl: typeof fetch,
): Promise<CachedTilePoi[]> {
  const key = `${z}/${tx}/${ty}`;
  const hit = tileCache.get(key);
  if (hit && Date.now() - hit.at < CACHE_TTL_MS) return hit.pois;

  try {
    const url = tpl.replace('{z}', String(z)).replace('{x}', String(tx)).replace('{y}', String(ty));
    const res = await fetchImpl(url, {
      headers: { 'User-Agent': UA },
      signal: AbortSignal.timeout(3000),
    });
    if (!res.ok) return [];
    const buf = new Uint8Array(await res.arrayBuffer());
    const poiLayer = readMvtLayer(buf, 'poi');
    if (!poiLayer) return [];
    const roadLayer = readMvtLayer(buf, 'transportation_name');
    const extent = poiLayer.extent || 4096;

    // Pre-extract road bounding boxes for fast nearest-street lookup
    const roads: Array<{
      name: string;
      minX: number;
      maxX: number;
      minY: number;
      maxY: number;
      lines: Array<Array<[number, number]>>;
    }> = [];
    if (roadLayer) {
      for (const f of roadLayer.features) {
        const name = String(f.props.name_en ?? f.props.name ?? '').trim();
        if (!name || f.lines.length === 0) continue;
        let minX = Infinity;
        let maxX = -Infinity;
        let minY = Infinity;
        let maxY = -Infinity;
        for (const line of f.lines) {
          for (const pt of line) {
            if (pt[0] < minX) minX = pt[0];
            if (pt[0] > maxX) maxX = pt[0];
            if (pt[1] < minY) minY = pt[1];
            if (pt[1] > maxY) maxY = pt[1];
          }
        }
        roads.push({ name, minX, maxX, minY, maxY, lines: f.lines });
      }
    }

    const snapRadius = 220; // ~80 m at z14
    const snapRadiusSq = snapRadius * snapRadius;
    function nearestRoad(x: number, y: number): string {
      let best = '';
      let bestD2 = snapRadiusSq;
      for (const r of roads) {
        if (x < r.minX - snapRadius || x > r.maxX + snapRadius || y < r.minY - snapRadius || y > r.maxY + snapRadius) {
          continue;
        }
        for (const line of r.lines) {
          for (let i = 1; i < line.length; i++) {
            const a = line[i - 1]!;
            const b = line[i]!;
            const d2 = pointToSegDistSq(x, y, a[0], a[1], b[0], b[1]);
            if (d2 < bestD2) {
              bestD2 = d2;
              best = r.name;
            }
          }
        }
      }
      return best;
    }

    const pois: CachedTilePoi[] = [];
    for (const f of poiLayer.features) {
      const cls = String(f.props.class ?? '');
      const sub = String(f.props.subclass ?? '');
      if (SKIP_CLASSES.has(cls) || SKIP_CLASSES.has(sub)) continue;
      const name = String(f.props.name_en ?? f.props.name ?? '').trim();
      const pt = f.lines[0]?.[0];
      if (!name || !pt) continue;
      const norm = normalizeSearchText(name);
      if (!norm) continue;
      const [lat, lon] = tileToLatLon(z, tx, ty, pt[0], pt[1], extent);
      pois.push({
        name,
        norm,
        tokens: norm.split(' ').filter(Boolean),
        compact: norm.replace(/\s+/g, ''),
        cls,
        sub,
        road: nearestRoad(pt[0], pt[1]),
        lat,
        lon,
      });
    }

    if (tileCache.size >= TILE_CACHE_MAX) {
      const oldest = tileCache.keys().next().value;
      if (oldest !== undefined) tileCache.delete(oldest);
    }
    tileCache.set(key, { at: Date.now(), pois });
    return pois;
  } catch {
    return [];
  }
}

/**
 * Word-boundary-safe text match against a normalized POI name.
 * Prevents "tesco" from matching "Magistrates' Court", while matching
 * "Tesco Express", "TK Maxx" for "tkmaxx", and "Sainsbury's Local" for "sainsburys".
 */
function scoreNameMatch(poi: CachedTilePoi, variants: string[]): number {
  let best = 0;
  for (const v of variants) {
    if (!v) continue;
    const vCompact = v.replace(/\s+/g, '');
    const vTokens = v.split(' ').filter(Boolean);

    if (poi.norm === v || poi.compact === vCompact) {
      best = Math.max(best, 100);
      continue;
    }
    if (poi.norm.startsWith(v + ' ') || (vCompact.length >= 3 && poi.compact.startsWith(vCompact))) {
      best = Math.max(best, 90);
      continue;
    }
    if (vTokens.length === 1) {
      const tok = vTokens[0]!;
      // Prefix of any word token (e.g. "costa" -> "Costa Coffee", "starb" -> "Starbucks")
      if (poi.tokens.some((t) => t === tok)) {
        best = Math.max(best, 85);
      } else if (tok.length >= 3 && poi.tokens.some((t) => t.startsWith(tok))) {
        best = Math.max(best, 75);
      }
    } else if (vTokens.length > 1) {
      // Multi-word query: every query token must match a word in the POI name
      // (short 1-2 char tokens require exact word match so "m & s" never matches "Meadow Stile").
      const allMatch = vTokens.every((qt) => {
        const matchTok = (t: string) => (qt.length <= 2 ? t === qt : t.startsWith(qt));
        return (
          poi.tokens.some(matchTok) ||
          (qt.length >= 3 && poi.road && normalizeSearchText(poi.road).split(' ').some(matchTok))
        );
      });
      if (allMatch) {
        best = Math.max(best, 82);
      }
    }
  }
  return best;
}

/**
 * Searches all named shops, cafes, supermarkets, restaurants & POIs inside the
 * surrounding 3x3 OpenFreeMap z14 tiles (~4.5 km x 4.5 km), sorted closest-first.
 * Zero API keys, zero rate limits, ~100 ms cold / <2 ms cached.
 */
export async function searchLocalTilePois(
  rawQuery: string,
  near: Coord,
  fetchImpl: typeof fetch = fetch,
  limit = 10,
): Promise<LocalPoiMatch[]> {
  const normQ = normalizeSearchText(rawQuery);
  if (normQ.length < 2) return [];

  const tpl = await getOpenFreeMapTemplate(fetchImpl);
  if (!tpl) return [];

  const z = 14;
  const n = 2 ** z;
  const fx = ((near[1] + 180) / 360) * n;
  const latRad = (near[0] * Math.PI) / 180;
  const fy = ((1 - Math.log(Math.tan(latRad) + 1 / Math.cos(latRad)) / Math.PI) / 2) * n;
  const tx0 = Math.floor(fx);
  const ty0 = Math.floor(fy);

  const jobs: Array<Promise<CachedTilePoi[]>> = [];
  for (let dx = -1; dx <= 1; dx++) {
    for (let dy = -1; dy <= 1; dy++) {
      jobs.push(loadTilePois(z, tx0 + dx, ty0 + dy, tpl, fetchImpl));
    }
  }
  const tileLists = await Promise.all(jobs);

  const catRule = CATEGORY_MAP[normQ] ?? null;
  const variants = new Set<string>();
  const compactQ = normQ.replace(/\s+/g, '');
  const exactAliases = UK_BRAND_ALIASES[normQ] ?? UK_BRAND_ALIASES[compactQ];
  if (exactAliases) {
    for (const alias of exactAliases) variants.add(alias);
  } else {
    variants.add(normQ);
    // Also strip trailing 's' for possessive typos ("sainsburys" -> "sainsbury", "tescos" -> "tesco")
    if (normQ.length >= 5 && normQ.endsWith('s') && !normQ.includes(' ')) {
      variants.add(normQ.slice(0, -1));
    }
  }
  const variantArr = [...variants];

  const rawHits: LocalPoiMatch[] = [];
  for (const list of tileLists) {
    for (const poi of list) {
      let score = scoreNameMatch(poi, variantArr);
      if (catRule && catRule.matches(poi.cls, poi.sub)) {
        const catScore = catRule.prefer && catRule.prefer(poi.cls, poi.sub) ? 70 : 55;
        score = Math.max(score, catScore);
      }
      if (score <= 0) continue;
      const distM = haversineMeters(near, [poi.lat, poi.lon]);
      rawHits.push({
        name: poi.name,
        road: poi.road,
        cls: poi.cls,
        sub: poi.sub,
        lat: poi.lat,
        lon: poi.lon,
        distM,
        score,
      });
    }
  }

  // Sort: for category queries ("supermarket", "coffee shop") sort strictly closest-first
  // (preferring major supermarkets over tiny convenience shops within similar distance);
  // for brand/name queries ("tesco", "costa") sort strictly closest-first!
  rawHits.sort((a, b) => {
    if (catRule) {
      // Strong preference (+1.2 km bonus) for preferred category (e.g. full supermarket vs corner shop)
      const effA = a.distM - (a.score >= 70 ? 1200 : 0);
      const effB = b.distM - (b.score >= 70 ? 1200 : 0);
      return effA - effB;
    }
    // Name/brand search: exact/word-start matches strictly closest-first
    return a.distM - b.distM;
  });

  // Deduplicate OSM node+building duplicates of the same POI within 100 m
  const out: LocalPoiMatch[] = [];
  for (const h of rawHits) {
    const normH = normalizeSearchText(h.name);
    const dup = out.some(
      (ex) =>
        normalizeSearchText(ex.name) === normH &&
        haversineMeters([ex.lat, ex.lon], [h.lat, h.lon]) < 100,
    );
    if (dup) continue;
    out.push(h);
    if (out.length >= limit) break;
  }
  return out;
}
