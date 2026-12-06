import { readMvtLayer } from '../mvt.js';
import { haversineMeters, round5 } from '../geo.js';
import type { Coord } from '../types.js';
import { normalizePlaceName } from './geocode.js';
import { isCategoryQuery, isTrustedTileTemplate, searchLocalTilePois } from './localPoi.js';
import {
  looksLikePostcodePrefix,
  suggestPostcodes,
  suggestStations,
  type SuggestKind,
  type Suggestion,
} from './suggest.js';

export interface WebSuggestion extends Suggestion {
  /** Secondary address line (street, area, postcode) so multiple branches are clearly distinguished. */
  sub?: string;
  /** Human distance from user's location or From point, e.g. "1.5 km" or "650 m". */
  dist?: string;
  /** Full unambiguous display text when selected (e.g. "TK Maxx, Croydon"). */
  full?: string;
}

const UA = 'garmin-uk-nav/0.4.1 (https://github.com/haroutB5/garmin-uk-nav)';
const FULL_POSTCODE_RE = /^([A-Z]{1,2}\d[A-Z\d]?)\s*(\d[A-Z]{2})$/i;
const CACHE_TTL_MS = 10 * 60 * 1000;
const CACHE_MAX = 200;

export function normalizeUkPostcode(raw: string): string | null {
  const m = raw.trim().match(FULL_POSTCODE_RE);
  if (!m || !m[1] || !m[2]) return null;
  return `${m[1].toUpperCase()} ${m[2].toUpperCase()}`;
}

export function isFullUkPostcode(raw: string): boolean {
  return normalizeUkPostcode(raw) !== null;
}

export interface ReverseAddress {
  label: string;
  road: string;
  houseNumber: string;
  postcode: string;
  area: string;
  lat: number;
  lon: number;
}

const reverseCache = new Map<string, { at: number; val: ReverseAddress }>();
const postcodeAddrCache = new Map<string, { at: number; val: Suggestion[] }>();

function putCache<T>(map: Map<string, { at: number; val: T }>, key: string, val: T): void {
  if (map.size >= CACHE_MAX) {
    const oldest = map.keys().next().value;
    if (oldest !== undefined) map.delete(oldest);
  }
  map.set(key, { at: Date.now(), val });
}

interface NominatimAddress {
  house_number?: string;
  house_name?: string;
  building?: string;
  amenity?: string;
  shop?: string;
  road?: string;
  pedestrian?: string;
  footway?: string;
  suburb?: string;
  neighbourhood?: string;
  town?: string;
  city?: string;
  village?: string;
  city_district?: string;
  postcode?: string;
}

interface NominatimReverseResp {
  display_name?: string;
  name?: string;
  address?: NominatimAddress;
}

export async function reverseGeocodeUK(
  lat: number,
  lon: number,
  fetchImpl: typeof fetch = fetch,
): Promise<ReverseAddress | null> {
  const key = `${lat.toFixed(4)},${lon.toFixed(4)}`;
  const hit = reverseCache.get(key);
  if (hit && Date.now() - hit.at < CACHE_TTL_MS) return hit.val;

  try {
    const url = `https://nominatim.openstreetmap.org/reverse?lat=${encodeURIComponent(lat.toFixed(5))}&lon=${encodeURIComponent(lon.toFixed(5))}&format=jsonv2&addressdetails=1`;
    const res = await fetchImpl(url, {
      headers: { 'User-Agent': UA, Accept: 'application/json' },
      signal: AbortSignal.timeout(3500),
    });
    if (!res.ok) return null;
    const data = (await res.json()) as NominatimReverseResp;
    const a = data.address ?? {};
    const houseNumber = (a.house_number ?? '').trim();
    const road = (a.road ?? a.pedestrian ?? a.footway ?? '').trim();
    const place = (a.building ?? a.house_name ?? a.amenity ?? a.shop ?? data.name ?? '').trim();
    const postcode = (a.postcode ?? '').trim().toUpperCase();
    const area = (a.suburb ?? a.neighbourhood ?? a.town ?? a.village ?? a.city ?? '').trim();

    let first = '';
    if (houseNumber && road) {
      first = `${houseNumber} ${road}`;
    } else if (place && road && place.toLowerCase() !== road.toLowerCase()) {
      first = `${place}, ${road}`;
    } else if (road) {
      first = road;
    } else if (place) {
      first = place;
    } else if (area) {
      first = area;
    }

    const parts: string[] = [];
    if (first) parts.push(first);
    if (!houseNumber && area && !first.toLowerCase().includes(area.toLowerCase())) {
      parts.push(area);
    }
    if (postcode && !parts.join(' ').toUpperCase().includes(postcode)) {
      parts.push(postcode);
    }

    const label = parts.join(', ') || (data.display_name ?? '').split(',').slice(0, 2).join(',').trim();
    if (!label) return null;

    const val: ReverseAddress = {
      label,
      road,
      houseNumber,
      postcode,
      area,
      lat: round5(lat),
      lon: round5(lon),
    };
    putCache(reverseCache, key, val);
    return val;
  } catch {
    return null;
  }
}

// --- OpenFreeMap z14 tile lookup for nearby house numbers & named buildings ---

let tileTemplatePromise: Promise<string | null> | null = null;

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

const SKIP_POI_CLASSES = new Set([
  'parking',
  'bicycle_parking',
  'lift_gate',
  'gate',
  'post',
  'post_box',
  'fuel',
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

async function fetchTileAddressesNear(
  lat: number,
  lon: number,
  postcode: string,
  defaultRoad: string,
  fetchImpl: typeof fetch,
): Promise<Suggestion[]> {
  try {
    const tpl = await getOpenFreeMapTemplate(fetchImpl);
    if (!tpl) return [];
    const z = 14;
    const n = 2 ** z;
    const fx = ((lon + 180) / 360) * n;
    const latRad = (lat * Math.PI) / 180;
    const fy = ((1 - Math.log(Math.tan(latRad) + 1 / Math.cos(latRad)) / Math.PI) / 2) * n;
    const tx = Math.floor(fx);
    const ty = Math.floor(fy);

    const url = tpl.replace('{z}', String(z)).replace('{x}', String(tx)).replace('{y}', String(ty));
    const res = await fetchImpl(url, {
      headers: { 'User-Agent': UA },
      signal: AbortSignal.timeout(3500),
    });
    if (!res.ok) return [];
    const buf = new Uint8Array(await res.arrayBuffer());

    const roadsLayer = readMvtLayer(buf, 'transportation_name');
    const hnLayer = readMvtLayer(buf, 'housenumber');
    const poiLayer = readMvtLayer(buf, 'poi');
    const extent = hnLayer?.extent ?? poiLayer?.extent ?? 4096;
    const px0 = (fx - tx) * extent;
    const py0 = (fy - ty) * extent;
    // At z14 in the UK (~51.5 deg), 1 tile ~ 1520 m -> 4096 units => ~2.7 units/m.
    // 430 units ~ 160 m around the postcode centroid.
    const maxRadius = 430;

    // Collect named road segments near the centroid for matching house numbers to streets.
    const roadSegs: Array<{ name: string; lines: Array<Array<[number, number]>> }> = [];
    if (roadsLayer) {
      for (const f of roadsLayer.features) {
        const name = String(f.props.name_en ?? f.props.name ?? '').trim();
        if (!name || f.lines.length === 0) continue;
        // Quick bbox reject
        let nearAny = false;
        for (const line of f.lines) {
          for (const pt of line) {
            if (Math.abs(pt[0] - px0) < maxRadius + 300 && Math.abs(pt[1] - py0) < maxRadius + 300) {
              nearAny = true;
              break;
            }
          }
          if (nearAny) break;
        }
        if (nearAny) roadSegs.push({ name, lines: f.lines });
      }
    }

    function nearestRoad(x: number, y: number): string {
      let bestName = defaultRoad;
      let bestD2 = 240 * 240; // ~90 m max snap distance
      for (const r of roadSegs) {
        for (const line of r.lines) {
          for (let i = 1; i < line.length; i++) {
            const a = line[i - 1]!;
            const b = line[i]!;
            const d2 = pointToSegDistSq(x, y, a[0], a[1], b[0], b[1]);
            if (d2 < bestD2) {
              bestD2 = d2;
              bestName = r.name;
            }
          }
        }
      }
      return bestName;
    }

    interface Candidate {
      dist: number;
      sameRoad: boolean;
      label: string;
      q: string;
      k: 'o';
    }
    const candidates: Candidate[] = [];
    const defaultRoadLower = defaultRoad.toLowerCase();

    if (hnLayer) {
      for (const f of hnLayer.features) {
        const hn = String(f.props.housenumber ?? '').trim();
        const pt = f.lines[0]?.[0];
        if (!hn || !pt) continue;
        const d = Math.hypot(pt[0] - px0, pt[1] - py0);
        if (d > maxRadius) continue;
        const road = nearestRoad(pt[0], pt[1]);
        if (!road) continue;
        const [fLat, fLon] = tileToLatLon(z, tx, ty, pt[0], pt[1], extent);
        candidates.push({
          dist: d,
          sameRoad: defaultRoadLower.length > 0 && road.toLowerCase() === defaultRoadLower,
          label: `${hn} ${road}, ${postcode}`,
          q: `${fLat.toFixed(5)},${fLon.toFixed(5)}`,
          k: 'o',
        });
      }
    }

    if (poiLayer) {
      for (const f of poiLayer.features) {
        const cls = String(f.props.class ?? '');
        const sub = String(f.props.subclass ?? '');
        if (SKIP_POI_CLASSES.has(cls) || SKIP_POI_CLASSES.has(sub)) continue;
        const name = String(f.props.name_en ?? f.props.name ?? '').trim();
        const pt = f.lines[0]?.[0];
        if (!name || !pt) continue;
        const d = Math.hypot(pt[0] - px0, pt[1] - py0);
        if (d > maxRadius) continue;
        const road = nearestRoad(pt[0], pt[1]);
        const [fLat, fLon] = tileToLatLon(z, tx, ty, pt[0], pt[1], extent);
        const label = road ? `${name}, ${road}, ${postcode}` : `${name}, ${postcode}`;
        candidates.push({
          dist: d,
          sameRoad: defaultRoadLower.length > 0 && road.toLowerCase() === defaultRoadLower,
          label,
          q: `${fLat.toFixed(5)},${fLon.toFixed(5)}`,
          k: 'o',
        });
      }
    }

    // Prefer addresses on the postcode's own street first, then closest nearby.
    candidates.sort((a, b) => {
      if (a.sameRoad !== b.sameRoad) return a.sameRoad ? -1 : 1;
      return a.dist - b.dist;
    });

    const out: Suggestion[] = [];
    const seen = new Set<string>();
    for (const c of candidates) {
      const key = c.label.toLowerCase();
      if (seen.has(key)) continue;
      seen.add(key);
      out.push({ l: c.label, q: c.q, k: c.k });
      if (out.length >= 25) break;
    }
    return out;
  } catch {
    return [];
  }
}

// --- Optional official Royal Mail PAF providers (when user adds an API key) ---

async function lookupIdealPostcodes(
  postcode: string,
  apiKey: string,
  fetchImpl: typeof fetch,
): Promise<Suggestion[] | null> {
  try {
    const clean = postcode.replace(/\s+/g, '');
    const url = `https://api.ideal-postcodes.co.uk/v1/postcodes/${encodeURIComponent(clean)}?api_key=${encodeURIComponent(apiKey)}`;
    const res = await fetchImpl(url, { signal: AbortSignal.timeout(4000) });
    if (!res.ok) return null;
    const json = (await res.json()) as {
      result?: Array<{
        line_1?: string;
        line_2?: string;
        post_town?: string;
        postcode?: string;
        latitude?: number;
        longitude?: number;
      }>;
    };
    const items = json.result;
    if (!Array.isArray(items) || items.length === 0) return null;
    return items.slice(0, 60).map((r) => {
      const label = [r.line_1, r.line_2, r.postcode || postcode].filter(Boolean).join(', ');
      const q =
        typeof r.latitude === 'number' && typeof r.longitude === 'number'
          ? `${round5(r.latitude).toFixed(5)},${round5(r.longitude).toFixed(5)}`
          : label;
      return { l: label, q, k: 'o' as const };
    });
  } catch {
    return null;
  }
}

async function lookupGetAddress(
  postcode: string,
  apiKey: string,
  fetchImpl: typeof fetch,
): Promise<Suggestion[] | null> {
  try {
    const clean = postcode.replace(/\s+/g, '');
    const url = `https://api.getaddress.io/find/${encodeURIComponent(clean)}?api-key=${encodeURIComponent(apiKey)}&expand=true`;
    const res = await fetchImpl(url, { signal: AbortSignal.timeout(4000) });
    if (!res.ok) return null;
    const json = (await res.json()) as {
      latitude?: number;
      longitude?: number;
      addresses?: Array<{ formatted_address?: string[] }>;
    };
    const items = json.addresses;
    if (!Array.isArray(items) || items.length === 0) return null;
    const coord =
      typeof json.latitude === 'number' && typeof json.longitude === 'number'
        ? `${round5(json.latitude).toFixed(5)},${round5(json.longitude).toFixed(5)}`
        : postcode;
    return items.slice(0, 60).map((a) => {
      const parts = (a.formatted_address ?? []).map((s) => s.trim()).filter(Boolean);
      const label = [...parts.slice(0, 2), postcode].join(', ');
      return { l: label, q: coord, k: 'o' as const };
    });
  } catch {
    return null;
  }
}

export interface PostcodeAddressOptions {
  idealPostcodesApiKey?: string;
  getAddressApiKey?: string;
}

export async function lookupPostcodeAddressesUK(
  rawPostcode: string,
  fetchImpl: typeof fetch = fetch,
  options: PostcodeAddressOptions = {},
): Promise<Suggestion[]> {
  const postcode = normalizeUkPostcode(rawPostcode);
  if (!postcode) return [];

  const hit = postcodeAddrCache.get(postcode);
  if (hit && Date.now() - hit.at < CACHE_TTL_MS) return hit.val;

  // 1. Optional Royal Mail PAF lookup, only when IDEAL_POSTCODES_API_KEY / GETADDRESS_API_KEY is set
  if (options.idealPostcodesApiKey) {
    const paf = await lookupIdealPostcodes(postcode, options.idealPostcodesApiKey, fetchImpl);
    if (paf && paf.length > 0) {
      putCache(postcodeAddrCache, postcode, paf);
      return paf;
    }
  }
  if (options.getAddressApiKey) {
    const paf = await lookupGetAddress(postcode, options.getAddressApiKey, fetchImpl);
    if (paf && paf.length > 0) {
      putCache(postcodeAddrCache, postcode, paf);
      return paf;
    }
  }

  // 2. Free keyless path: postcodes.io centroid + Nominatim reverse + OpenFreeMap housenumber/POI layer
  try {
    const clean = postcode.replace(/\s+/g, '');
    const pcRes = await fetchImpl(`https://api.postcodes.io/postcodes/${encodeURIComponent(clean)}`, {
      headers: { 'User-Agent': UA },
      signal: AbortSignal.timeout(3500),
    });
    if (!pcRes.ok) return [];
    const pcJson = (await pcRes.json()) as {
      result?: { latitude?: number; longitude?: number; admin_ward?: string; admin_district?: string };
    };
    const r = pcJson.result;
    if (!r || typeof r.latitude !== 'number' || typeof r.longitude !== 'number') return [];
    const lat = round5(r.latitude);
    const lon = round5(r.longitude);
    const coord = `${lat.toFixed(5)},${lon.toFixed(5)}`;

    const rev = await reverseGeocodeUK(lat, lon, fetchImpl);
    const defaultRoad = rev?.road ?? '';
    const tileItems = await fetchTileAddressesNear(lat, lon, postcode, defaultRoad, fetchImpl);

    const out: Suggestion[] = [];
    const seen = new Set<string>();
    const add = (item: Suggestion) => {
      const k = item.l.toLowerCase();
      if (seen.has(k)) return;
      seen.add(k);
      out.push(item);
    };

    // Put exact postcode centroid street address first
    if (rev?.label) {
      add({ l: rev.label, q: coord, k: 'p' });
    }
    if (defaultRoad) {
      add({ l: `${defaultRoad}, ${postcode}`, q: coord, k: 'p' });
    }
    const area = r.admin_ward || r.admin_district || '';
    if (!defaultRoad) {
      add({ l: area ? `${postcode}, ${area}` : postcode, q: coord, k: 'p' });
    }
    for (const item of tileItems) {
      add(item);
    }

    if (out.length > 0) {
      putCache(postcodeAddrCache, postcode, out);
    }
    return out;
  } catch {
    return [];
  }
}

// --- Rich web search-as-you-type: keeps multiple branches, shows full address & distance ---

const webSuggestCache = new Map<string, { at: number; val: WebSuggestion[] }>();

function formatDistLabel(meters: number): string {
  if (meters < 1000) return `${Math.max(50, Math.round(meters / 10) * 10)} m`;
  if (meters < 10000) return `${(meters / 1000).toFixed(1)} km`;
  return `${Math.round(meters / 1000)} km`;
}

interface PhotonWebProps {
  name?: string;
  housenumber?: string;
  street?: string;
  locality?: string;
  district?: string;
  city?: string;
  county?: string;
  postcode?: string;
  countrycode?: string;
  type?: string;
  osm_key?: string;
}

interface PhotonWebResp {
  features?: Array<{
    geometry?: { coordinates?: [number, number] };
    properties?: PhotonWebProps;
  }>;
}

function buildPhotonParts(p: PhotonWebProps): { title: string; sub: string; areaShort: string } | null {
  const rawName = (p.name ?? '').trim();
  const num = (p.housenumber ?? '').trim();
  const street = (p.street ?? '').trim();
  const streetLine = num && street ? `${num} ${street}` : street;
  const title = rawName || streetLine;
  if (!title) return null;

  const district = (p.district ?? '').trim();
  const locality = (p.locality ?? '').trim();
  const city = (p.city ?? '').trim();
  const postcode = (p.postcode ?? '').trim().toUpperCase();

  const subParts: string[] = [];
  const pushUnique = (s: string) => {
    if (!s) return;
    const low = s.toLowerCase();
    if (title.toLowerCase() === low) return;
    if (subParts.some((x) => x.toLowerCase() === low || x.toLowerCase().includes(low))) return;
    subParts.push(s);
  };

  if (rawName && streetLine) pushUnique(streetLine);
  pushUnique(district || locality);
  if (city && (!district || city.toLowerCase() !== 'london' || !postcode)) {
    pushUnique(city);
  }
  pushUnique(postcode);

  const areaShort = district || (city && city.toLowerCase() !== 'london' ? city : '') || postcode || street;
  return { title, sub: subParts.join(', '), areaShort };
}

export async function suggestPlacesWebUK(
  rawQuery: string,
  fetchImpl: typeof fetch = fetch,
  options: {
    near?: Coord | null;
    tflAppKey?: string;
    idealPostcodesApiKey?: string;
    getAddressApiKey?: string;
  } = {},
): Promise<{ s: WebSuggestion[]; fullPostcode?: boolean }> {
  const q = rawQuery.trim().replace(/\s+/g, ' ').slice(0, 64);
  if (q.length < 2) return { s: [] };

  // 1. Full UK postcode -> full list of addresses at that postcode
  if (isFullUkPostcode(q)) {
    const addrs = await lookupPostcodeAddressesUK(q, fetchImpl, {
      idealPostcodesApiKey: options.idealPostcodesApiKey,
      getAddressApiKey: options.getAddressApiKey,
    });
    if (addrs.length > 0) {
      return { s: addrs, fullPostcode: true };
    }
  }

  const near = options.near ?? null;
  const cacheKey = `${q.toLowerCase()}|${near ? `${near[0].toFixed(2)},${near[1].toFixed(2)}` : ''}`;
  const hit = webSuggestCache.get(cacheKey);
  if (hit && Date.now() - hit.at < CACHE_TTL_MS) return { s: hit.val };

  const pcPrefix = looksLikePostcodePrefix(q);
  const isCat = isCategoryQuery(q);

  const prettyCategory = (sub: string, cls: string): string => {
    const raw = (sub || cls || '').replace(/_/g, ' ').trim();
    if (!raw || raw === 'shop') return 'Shop';
    return raw.charAt(0).toUpperCase() + raw.slice(1);
  };

  // 1. Ultra-fast keyless local 4.5x4.5km OpenFreeMap POI search (ZERO rate limits,
  //    finds every nearby Tesco Express, Sainsbury's Local, Costa, cafe, supermarket, etc.)
  const localPoiPromise =
    near && !pcPrefix
      ? searchLocalTilePois(q, near, fetchImpl, 12).then((hits) =>
          hits.map((h) => {
            const cat = prettyCategory(h.sub, h.cls);
            const subParts = [h.road, cat].filter(Boolean);
            const full = h.road && !h.name.toLowerCase().includes(h.road.toLowerCase())
              ? `${h.name}, ${h.road}`
              : h.name;
            return {
              coord: [h.lat, h.lon] as Coord,
              distM: h.distM,
              richness: 10 + (h.road ? 2 : 0),
              item: {
                l: h.name,
                ...(subParts.length ? { sub: subParts.join(' · ') } : {}),
                dist: formatDistLabel(h.distM),
                full,
                q: `${h.lat.toFixed(5)},${h.lon.toFixed(5)}`,
                k: 'o' as SuggestKind,
              },
            };
          }),
        )
      : Promise.resolve([] as Array<{ item: WebSuggestion; coord: Coord; distM: number; richness: number }>);

  // 2. Single Photon call (never double-call Photon!) with strong local bias + Nominatim fallback
  const photonPromise = (async () => {
    if (pcPrefix || (isCat && near)) {
      return [] as Array<{ item: WebSuggestion; coord: Coord; distM: number | null; richness: number }>;
    }
    try {
      const url = new URL('https://photon.komoot.io/api/');
      url.searchParams.set('q', q);
      url.searchParams.set('limit', '20');
      url.searchParams.set('bbox', '-8.7,49.8,1.8,60.9');
      if (near) {
        url.searchParams.set('lat', String(round5(near[0])));
        url.searchParams.set('lon', String(round5(near[1])));
        url.searchParams.set('location_bias_scale', '0.9');
      }
      const res = await fetchImpl(url.toString(), {
        headers: { 'User-Agent': UA, Accept: 'application/json' },
        signal: AbortSignal.timeout(3200),
      });
      if (!res.ok) throw new Error(`photon_${res.status}`);
      const data = (await res.json()) as PhotonWebResp;
      const list: Array<{ item: WebSuggestion; coord: Coord; distM: number | null; richness: number }> = [];
      for (const f of data.features ?? []) {
        const p = f.properties ?? {};
        const c = f.geometry?.coordinates;
        if (!c || typeof c[0] !== 'number' || typeof c[1] !== 'number') continue;
        if (p.countrycode && p.countrycode.toUpperCase() !== 'GB') continue;
        if (p.type === 'country' || p.type === 'state') continue;
        const parts = buildPhotonParts(p);
        if (!parts) continue;
        const coord: Coord = [round5(c[1]), round5(c[0])];
        const distM = near ? haversineMeters(near, coord) : null;
        const full =
          parts.areaShort && !parts.title.toLowerCase().includes(parts.areaShort.toLowerCase())
            ? `${parts.title}, ${parts.areaShort}`
            : parts.title;
        list.push({
          coord,
          distM,
          richness: (p.postcode ? 2 : 0) + (p.street ? 2 : 0) + (p.housenumber ? 1 : 0) + (p.district ? 1 : 0),
          item: {
            l: parts.title,
            ...(parts.sub ? { sub: parts.sub } : {}),
            ...(distM !== null ? { dist: formatDistLabel(distM) } : {}),
            full,
            q: `${coord[0].toFixed(5)},${coord[1].toFixed(5)}`,
            k: 'o' as SuggestKind,
          },
        });
      }
      return list;
    } catch {
      // Fallback to Nominatim if Photon rate-limits or errors out
      try {
        const u = new URL('https://nominatim.openstreetmap.org/search');
        u.searchParams.set('format', 'jsonv2');
        u.searchParams.set('addressdetails', '1');
        u.searchParams.set('countrycodes', 'gb');
        u.searchParams.set('q', q);
        u.searchParams.set('limit', '12');
        if (near) {
          const dLat = 0.12;
          const dLon = 0.18;
          u.searchParams.set(
            'viewbox',
            [near[1] - dLon, near[0] + dLat, near[1] + dLon, near[0] - dLat].map((x) => x.toFixed(4)).join(','),
          );
        }
        const res = await fetchImpl(u.toString(), {
          headers: { 'User-Agent': UA, Accept: 'application/json' },
          signal: AbortSignal.timeout(3500),
        });
        if (!res.ok) return [];
        const rows = (await res.json()) as Array<{
          lat?: string;
          lon?: string;
          name?: string;
          display_name?: string;
          address?: NominatimAddress;
        }>;
        const list: Array<{ item: WebSuggestion; coord: Coord; distM: number | null; richness: number }> = [];
        for (const r of Array.isArray(rows) ? rows : []) {
          const lat = Number.parseFloat(r.lat ?? '');
          const lon = Number.parseFloat(r.lon ?? '');
          if (!Number.isFinite(lat) || !Number.isFinite(lon)) continue;
          const a = r.address ?? {};
          const title =
            (r.name ?? '').trim() ||
            [a.house_number, a.road].filter(Boolean).join(' ').trim() ||
            (r.display_name ?? '').split(',')[0]?.trim() ||
            '';
          if (!title) continue;
          const streetLine = [a.house_number, a.road].filter(Boolean).join(' ').trim();
          const area = (a.suburb ?? a.neighbourhood ?? a.town ?? a.city ?? '').trim();
          const pc = (a.postcode ?? '').trim().toUpperCase();
          const subParts = [streetLine && streetLine.toLowerCase() !== title.toLowerCase() ? streetLine : '', area, pc].filter(Boolean);
          const coord: Coord = [round5(lat), round5(lon)];
          const distM = near ? haversineMeters(near, coord) : null;
          const full = area && !title.toLowerCase().includes(area.toLowerCase()) ? `${title}, ${area}` : title;
          list.push({
            coord,
            distM,
            richness: (pc ? 2 : 0) + (a.road ? 2 : 0) + (area ? 1 : 0),
            item: {
              l: title,
              ...(subParts.length ? { sub: subParts.join(', ') } : {}),
              ...(distM !== null ? { dist: formatDistLabel(distM) } : {}),
              full,
              q: `${coord[0].toFixed(5)},${coord[1].toFixed(5)}`,
              k: 'o' as SuggestKind,
            },
          });
        }
        return list;
      } catch {
        return [];
      }
    }
  })();

  // 3. Postcodes (only for postcode prefixes) + TfL stations (skip stations for pure category queries)
  const postcodesPromise = pcPrefix ? suggestPostcodes(q, fetchImpl, near) : Promise.resolve([] as Suggestion[]);
  const stationsPromise =
    isCat || pcPrefix
      ? Promise.resolve([] as Suggestion[])
      : suggestStations(q, fetchImpl, near, options.tflAppKey ?? '');

  const [localPois, photonRaw, postcodes, stations] = await Promise.all([
    localPoiPromise,
    photonPromise,
    postcodesPromise,
    stationsPromise,
  ]);

  // Combine local POIs + Photon/Nominatim results, deduplicating nearby duplicates
  // (preferring Photon/Nominatim metadata if it has a postcode within 150 m of a local POI)
  const combined: Array<{ item: WebSuggestion; coord: Coord; distM: number | null; richness: number; local?: boolean }> = [
    ...localPois.map((p) => ({ ...p, local: true })),
    ...photonRaw.map((p) => ({ ...p, local: false })),
  ];

  // Sort closest-first when caller location is known so nearby branches win!
  if (near) {
    combined.sort((a, b) => (a.distM ?? 1e9) - (b.distM ?? 1e9));
  }

  const dedupedPlaces: typeof combined = [];
  for (const cand of combined) {
    const norm = normalizePlaceName(cand.item.l);
    const dedupDist = cand.local ? 150 : 350;
    const dupIdx = dedupedPlaces.findIndex(
      (ex) => normalizePlaceName(ex.item.l) === norm && haversineMeters(ex.coord, cand.coord) < dedupDist,
    );
    if (dupIdx >= 0) {
      // If the duplicate has a richer address (e.g., postcode from Photon) and is basically the same spot, enrich sub!
      const existing = dedupedPlaces[dupIdx]!;
      if (!existing.item.sub && cand.item.sub) {
        existing.item = { ...existing.item, sub: cand.item.sub };
      } else if (cand.item.sub && existing.local && !cand.local && /\b[A-Z]{1,2}\d/.test(cand.item.sub)) {
        existing.item = { ...existing.item, sub: cand.item.sub };
      }
      continue;
    }
    dedupedPlaces.push(cand);
  }

  const out: WebSuggestion[] = [];
  const addedCoords: Array<{ norm: string; coord: Coord | null }> = [];

  const addBase = (s: Suggestion) => {
    const m = s.q.match(/^(-?\d+(?:\.\d+)?),(-?\d+(?:\.\d+)?)$/);
    const coord: Coord | null = m ? [Number(m[1]), Number(m[2])] : null;
    const distM = near && coord ? haversineMeters(near, coord) : null;
    out.push({
      ...s,
      ...(distM !== null ? { dist: formatDistLabel(distM) } : {}),
      full: s.l,
    });
    addedCoords.push({ norm: normalizePlaceName(s.l), coord });
  };

  // Postcodes first if postcode prefix
  for (const s of postcodes) addBase(s);

  // TfL stations: only put stations ahead of local POIs when the station name matches
  // on a word boundary (so "lidl" never puts "Lidlington" 81 km away ahead of local Lidl!).
  const normQ = normalizePlaceName(q);
  const matchingStations = stations.filter((s) => {
    const ns = normalizePlaceName(s.l);
    if (localPois.length > 0) {
      // Require exact match or whole-word match when local shops/POIs already matched
      return ns === normQ || ns.startsWith(normQ + ' ') || ns.includes(' ' + normQ);
    }
    return ns.includes(normQ) || normQ.includes(ns);
  });
  for (const s of matchingStations.slice(0, localPois.length > 0 ? 2 : 4)) {
    addBase(s);
  }

  // Add distance-sorted local POIs & Photon/Nominatim branches/addresses
  for (const p of dedupedPlaces) {
    if (out.length >= 10) break;
    const norm = normalizePlaceName(p.item.l);
    const alreadyAdded = addedCoords.some(
      (a) => a.norm === norm && (!a.coord || haversineMeters(a.coord, p.coord) < 300),
    );
    if (alreadyAdded) continue;
    out.push(p.item);
    addedCoords.push({ norm, coord: p.coord });
  }

  const finalList = out.slice(0, 10);
  if (finalList.length > 0) {
    putCache(webSuggestCache, cacheKey, finalList);
  }
  return { s: finalList };
}

