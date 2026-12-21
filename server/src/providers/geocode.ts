import { isRetryableStatus, UpstreamError } from '../errors.js';
import { haversineMeters, parseLatLon, round5 } from '../geo.js';
import type { Coord } from '../types.js';
import { isBrandQuery, isCategoryQuery, searchLocalTilePois, type LocalPoiMatch } from './localPoi.js';
import { cleanStopName } from './tfl.js';

export interface GeocodedPlace {
  lat: number;
  lon: number;
  label: string;
}

const UK_POSTCODE_RE = /\b([A-Z]{1,2}\d[A-Z\d]?\s*\d[A-Z]{2})\b/i;

export function isUkPostcode(input: string): boolean {
  return /^\s*[A-Z]{1,2}\d[A-Z\d]?\s*\d[A-Z]{2}\s*$/i.test(input);
}

/**
 * Extracts a usable destination query or lat,lon from Android Chrome Web Share Target params
 * (Google Maps, Citymapper, Apple Maps, or plain text with postcode/address).
 */
export function extractShareQuery(params: {
  title?: string;
  text?: string;
  url?: string;
}): { query: string; label: string } {
  const title = (params.title ?? '').trim();
  const text = (params.text ?? '').trim();
  const url = (params.url ?? '').trim();

  // Check if text itself contains a URL
  const combinedText = [url, text].filter(Boolean).join(' ');
  const urlMatch = combinedText.match(/https?:\/\/\S+/i);
  const candidateUrl = url || urlMatch?.[0] || '';

  if (candidateUrl) {
    try {
      const parsed = new URL(candidateUrl);

      // Citymapper: ?endcoord=51.5308,-0.1238&endname=King's+Cross
      const endCoord = parsed.searchParams.get('endcoord');
      const endName = parsed.searchParams.get('endname');
      if (endCoord && parseLatLon(endCoord)) {
        return {
          query: endCoord.trim(),
          label: endName?.trim() || title || endCoord.trim(),
        };
      }

      // Google Maps / Apple Maps query params: q=, query=, destination=, ll=
      for (const key of ['destination', 'query', 'q', 'll']) {
        const val = parsed.searchParams.get(key)?.trim();
        if (val) {
          const clean = val.replace(/\+/g, ' ');
          return { query: clean, label: title || clean };
        }
      }

      // Google Maps /maps/place/<Place+Name>/@lat,lon,17z
      const placeMatch = parsed.pathname.match(/\/maps\/place\/([^/]+)/i);
      if (placeMatch?.[1]) {
        const decoded = decodeURIComponent(placeMatch[1]).replace(/\+/g, ' ').trim();
        if (decoded) {
          return { query: decoded, label: title || decoded };
        }
      }

      // Google Maps /@lat,lon,zoom
      const atMatch = parsed.href.match(/@(-?\d+\.\d+),(-?\d+\.\d+)/);
      if (atMatch?.[1] && atMatch[2]) {
        const coord = `${round5(Number(atMatch[1]))},${round5(Number(atMatch[2]))}`;
        return { query: coord, label: title || coord };
      }
    } catch {
      // Fall through to text parsing
    }
  }

  // Extract UK postcode if present in text or title
  const pcMatch = `${title} ${text}`.match(UK_POSTCODE_RE);
  if (pcMatch?.[1]) {
    const pc = pcMatch[1].toUpperCase().replace(/\s+/g, ' ').trim();
    return { query: pc, label: title || pc };
  }

  // Strip URLs from text if any
  const strippedText = text.replace(/https?:\/\/\S+/gi, '').trim();
  const fallback = title || strippedText || url;
  return { query: fallback, label: fallback };
}

/** Places within this distance of the caller's position win over UK-wide matches. */
export const NEAR_RADIUS_M = 50_000;

const NOMINATIM_UA = 'garmin-uk-nav/0.1.0 (self-hosted UK transit watch backend)';

/** TfL modes that mean "a station", as opposed to a bus stop pole. */
const STATION_MODES = new Set([
  'tube',
  'national-rail',
  'international-rail',
  'elizabeth-line',
  'overground',
  'dlr',
  'tram',
]);

export interface GeocodeOptions {
  /** Caller's position (the watch's lat/lon). Biases lookups to places near it. */
  near?: Coord | null;
  /** TfL app key for StopPoint search (optional; anonymous calls work at low volume). */
  tflAppKey?: string;
}

/** Set by a lookup that broke, so "nothing found" isn't reported when nobody answered. */
interface LookupHealth {
  failed: boolean;
}

interface TflSearchMatch {
  id?: string;
  name?: string;
  lat?: number;
  lon?: number;
  modes?: string[];
}

interface NominatimItem {
  lat?: string;
  lon?: string;
  name?: string;
  display_name?: string;
  category?: string;
}

/** Lowercase, drop apostrophes and punctuation, "&" -> "and", so "King's Cross" == "kings cross". */
export function normalizePlaceName(raw: string): string {
  return raw
    .toLowerCase()
    .replace(/['’`]/g, '')
    .replace(/&/g, ' and ')
    .replace(/[^a-z0-9]+/g, ' ')
    .trim();
}

const STREET_WORD_RE =
  /\b(road|rd|street|st|lane|ln|avenue|ave|way|close|drive|dr|place|pl|square|sq|crescent|terrace|gardens|grove|hill|row|walk|court|mews|parade|broadway|high)\b/;

/**
 * A nearby street or bus stop only counts as a confident match when the user typed a
 * street-like name, or the name is exactly what they typed. Otherwise "Leeds" from
 * London would land on "Leeds Road" in Ilford rather than the city.
 */
function isConfidentMinorMatch(name: string, query: string): boolean {
  const q = normalizePlaceName(stripStationSuffix(query));
  return normalizePlaceName(name) === q || STREET_WORD_RE.test(normalizePlaceName(query));
}

/** "Kings Cross station" / "Victoria stn" -> "Kings Cross" / "Victoria" for TfL's name search. */
export function stripStationSuffix(query: string): string {
  const stripped = query.replace(/\s+(?:rail(?:way)?\s+|tube\s+|underground\s+)?(?:station|stn)\.?$/i, '').trim();
  return stripped || query;
}

const STATION_FILLER = new Set(['london', 'uk', 'station', 'stn', 'tube', 'underground', 'overground', 'rail', 'railway', 'train', 'dlr', 'tram', 'stop']);

/** "Paddington London", "Bank tube": the station's name followed only by filler. */
function isStationPlusFiller(query: string, station: string): boolean {
  if (!station || !query.startsWith(`${station} `)) return false;
  return query
    .slice(station.length + 1)
    .split(' ')
    .every((w) => STATION_FILLER.has(w));
}

/**
 * The town or city called exactly `query`, when the best local shop only contains the
 * word in its name. Brand names and exact shop names never reach the extra lookup.
 */
async function townNamed(
  query: string,
  best: LocalPoiMatch,
  osmNear: Array<{ item: NominatimItem; coord: Coord }>,
  fetchImpl: typeof fetch,
  health: LookupHealth,
): Promise<GeocodedPlace | null> {
  const q = normalizePlaceName(query);
  if (normalizePlaceName(best.name) === q || isBrandQuery(query)) return null;
  const isTown = (o: { item: NominatimItem }) =>
    (o.item.category === 'place' || o.item.category === 'boundary') && normalizePlaceName(o.item.name ?? '') === q;
  const found = osmNear.find(isTown) ?? (await searchNominatim(query, fetchImpl, null, health)).find(isTown);
  return found ? place(found.coord, nominatimLabel(found.item, query)) : null;
}

function isStationMatch(m: TflSearchMatch): boolean {
  if (m.id?.startsWith('HUB')) return true;
  return (m.modes ?? []).some((mode) => STATION_MODES.has(mode));
}

/** TfL StopPoint name search (covers London stops plus UK national-rail stations). */
async function searchTflStopPoints(
  query: string,
  appKey: string,
  fetchImpl: typeof fetch,
  health: LookupHealth,
): Promise<Array<{ match: TflSearchMatch; coord: Coord }>> {
  try {
    const url = new URL(
      `https://api.tfl.gov.uk/StopPoint/Search/${encodeURIComponent(stripStationSuffix(query))}`,
    );
    url.searchParams.set(
      'modes',
      // 'international-rail' is reported on matches but rejected as a filter (HTTP 400).
      'tube,elizabeth-line,overground,dlr,national-rail,tram,bus',
    );
    url.searchParams.set('maxResults', '20');
    if (appKey) url.searchParams.set('app_key', appKey);

    const res = await fetchImpl(url.toString(), { signal: AbortSignal.timeout(5000) });
    if (!res.ok) {
      if (isRetryableStatus(res.status)) health.failed = true;
      return [];
    }
    const json = (await res.json()) as { matches?: TflSearchMatch[] };
    const out: Array<{ match: TflSearchMatch; coord: Coord }> = [];
    for (const m of json.matches ?? []) {
      if (typeof m.lat === 'number' && typeof m.lon === 'number' && Number.isFinite(m.lat) && Number.isFinite(m.lon)) {
        out.push({ match: m, coord: [m.lat, m.lon] });
      }
    }
    return out;
  } catch {
    health.failed = true;
    return [];
  }
}

/** Bounding box of roughly `radiusM` around a point, as Nominatim's viewbox (lon1,lat1,lon2,lat2). */
function viewboxAround(center: Coord, radiusM: number): string {
  const dLat = radiusM / 111_320;
  const dLon = dLat / Math.max(0.2, Math.cos((center[0] * Math.PI) / 180));
  return [
    round5(center[1] - dLon),
    round5(center[0] + dLat),
    round5(center[1] + dLon),
    round5(center[0] - dLat),
  ].join(',');
}

async function searchNominatim(
  query: string,
  fetchImpl: typeof fetch,
  near: Coord | null,
  health: LookupHealth,
  radiusM = NEAR_RADIUS_M,
): Promise<Array<{ item: NominatimItem; coord: Coord }>> {
  try {
    const url = new URL('https://nominatim.openstreetmap.org/search');
    url.searchParams.set('format', 'jsonv2');
    url.searchParams.set('countrycodes', 'gb');
    url.searchParams.set('q', query);
    if (near) {
      url.searchParams.set('limit', '10');
      url.searchParams.set('viewbox', viewboxAround(near, radiusM));
      url.searchParams.set('bounded', '1');
    } else {
      url.searchParams.set('limit', '1');
    }

    const res = await fetchImpl(url.toString(), {
      headers: { 'User-Agent': NOMINATIM_UA, Accept: 'application/json' },
      signal: AbortSignal.timeout(7000),
    });
    if (!res.ok) {
      if (isRetryableStatus(res.status)) health.failed = true;
      return [];
    }
    const items = (await res.json()) as NominatimItem[];
    const out: Array<{ item: NominatimItem; coord: Coord }> = [];
    for (const item of Array.isArray(items) ? items : []) {
      const lat = Number.parseFloat(item.lat ?? '');
      const lon = Number.parseFloat(item.lon ?? '');
      if (Number.isFinite(lat) && Number.isFinite(lon)) out.push({ item, coord: [lat, lon] });
    }
    return out;
  } catch {
    health.failed = true;
    return [];
  }
}

function nominatimLabel(item: NominatimItem, query: string): string {
  return (
    item.name?.trim() ||
    item.display_name?.split(',').slice(0, 2).join(',').trim() ||
    query
  );
}

function place(coord: Coord, label: string): GeocodedPlace {
  return { lat: round5(coord[0]), lon: round5(coord[1]), label };
}

/**
 * Resolves a UK place query to a point.
 *
 * Order: lat,lon literal -> postcode (postcodes.io) -> [when `near` is given]
 * TfL station within 50 km -> OSM place within 50 km -> TfL bus stop within 50 km
 * -> UK-wide OSM match. Null means no such place; throws UpstreamError when nothing
 * was found and a lookup service was down.
 */
export async function geocodeUK(
  rawQuery: string,
  fetchImpl: typeof fetch = fetch,
  options: GeocodeOptions = {},
): Promise<GeocodedPlace | null> {
  const query = rawQuery.trim();
  if (!query) return null;
  const health: LookupHealth = { failed: false };

  const directCoord = parseLatLon(query);
  if (directCoord) {
    return {
      lat: directCoord[0],
      lon: directCoord[1],
      label: `${directCoord[0]}, ${directCoord[1]}`,
    };
  }

  // 1. Postcodes.io for exact UK postcodes, OR addresses containing an embedded UK postcode
  //    (e.g. "55 Edridge Road, CR0 1EG") so start/end points NEVER hallucinate into another town.
  const embeddedPc = query.match(UK_POSTCODE_RE)?.[1] ?? null;
  if (isUkPostcode(query) || embeddedPc) {
    const cleanPc = (embeddedPc ?? query).replace(/\s+/g, '').toUpperCase();
    try {
      const res = await fetchImpl(
        `https://api.postcodes.io/postcodes/${encodeURIComponent(cleanPc)}`,
        { signal: AbortSignal.timeout(6000) },
      );
      if (res.ok) {
        const json = (await res.json()) as {
          status?: number;
          result?: {
            postcode?: string;
            latitude?: number;
            longitude?: number;
            admin_ward?: string;
            admin_district?: string;
          };
        };
        if (
          json.result &&
          typeof json.result.latitude === 'number' &&
          typeof json.result.longitude === 'number'
        ) {
          const pcCoord: Coord = [round5(json.result.latitude), round5(json.result.longitude)];
          const pc = json.result.postcode ?? cleanPc;
          const area = json.result.admin_ward || json.result.admin_district;
          if (isUkPostcode(query)) {
            return {
              lat: pcCoord[0],
              lon: pcCoord[1],
              label: area ? `${pc}, ${area}` : pc,
            };
          }
          // Full street + postcode (e.g. "55 Edridge Road, CR0 1EG"): try bounded Nominatim
          // right around the postcode centroid for building-level precision, else use centroid.
          const tight = await searchNominatim(query, fetchImpl, pcCoord, health, 1500);
          const bestTight = tight
            .filter((o) => haversineMeters(pcCoord, o.coord) <= 1500)
            .sort((a, b) => haversineMeters(pcCoord, a.coord) - haversineMeters(pcCoord, b.coord))[0];
          if (bestTight) {
            return place(bestTight.coord, query);
          }
          return place(pcCoord, query);
        }
      }
    } catch {
      health.failed = true; // Fall through to name search
    }
  }

  // 2. Near the caller: TfL stations, local 4.5 km OpenFreeMap POIs (closest-first!),
  //    then distance-sorted Nominatim within 50 km, then TfL bus stops.
  const near = options.near ?? null;
  let weakNear: GeocodedPlace | null = null;
  if (near) {
    const isNear = (c: Coord) => haversineMeters(near, c) <= NEAR_RADIUS_M;
    const isCat = isCategoryQuery(query);
    const [tfl, localPois, osm] = await Promise.all([
      isCat ? Promise.resolve([]) : searchTflStopPoints(query, options.tflAppKey ?? '', fetchImpl, health),
      searchLocalTilePois(query, near, fetchImpl, 5),
      isCat ? Promise.resolve([]) : searchNominatim(query, fetchImpl, near, health),
    ]);
    const tflNear = tfl.filter((t) => isNear(t.coord));
    const osmNear = osm
      .filter((o) => isNear(o.coord))
      .sort((a, b) => haversineMeters(near, a.coord) - haversineMeters(near, b.coord));

    // Only let a TfL station win over a local shop/cafe when the station name genuinely matches!
    const normQ = normalizePlaceName(stripStationSuffix(query));
    const stationName = (t: { match: TflSearchMatch }) => normalizePlaceName(cleanStopName(t.match.name));
    const stations = tflNear.filter((t) => isStationMatch(t.match));
    // Whole words only: "Victoria" finds "Manchester Victoria", "lidl" does not find
    // "Lidlington", and "Bank of England" is not Bank station.
    const station =
      stations.find((t) => stationName(t) === normQ) ??
      stations.find((t) => ` ${stationName(t)} `.includes(` ${normQ} `) || isStationPlusFiller(normQ, stationName(t)));
    if (station) {
      return place(station.coord, cleanStopName(station.match.name) || query);
    }

    // Closest local OpenFreeMap POI (shops, supermarkets, coffee shops, cafes, chains)
    // unless the words are a town of that name ("Leeds" is not Leeds Building Society).
    const town = localPois.length > 0 && !isCat ? await townNamed(query, localPois[0]!, osmNear, fetchImpl, health) : null;
    if (town) return town;
    if (localPois.length > 0) {
      const best = localPois[0]!;
      const label =
        best.road && !best.name.toLowerCase().includes(best.road.toLowerCase())
          ? `${best.name}, ${best.road}`
          : best.name;
      return place([best.lat, best.lon], label);
    }

    // A half-typed station name ("Kings Cr").
    const partial = normQ.length >= 4 ? stations.find((t) => stationName(t).startsWith(normQ)) : undefined;
    if (partial) return place(partial.coord, cleanStopName(partial.match.name) || query);

    for (const o of osmNear) {
      const label = nominatimLabel(o.item, query);
      if (o.item.category !== 'highway' || isConfidentMinorMatch(label, query)) {
        return place(o.coord, label);
      }
      weakNear ??= place(o.coord, label);
    }

    for (const t of tflNear) {
      const label = cleanStopName(t.match.name) || query;
      if (isConfidentMinorMatch(label, query)) return place(t.coord, label);
      weakNear ??= place(t.coord, label);
    }
  }

  // 3. UK-wide Nominatim (OpenStreetMap) fallback, then a weak nearby match as last resort.
  const [top] = await searchNominatim(query, fetchImpl, null, health);
  if (top) return place(top.coord, nominatimLabel(top.item, query));

  if (!weakNear && health.failed) throw new UpstreamError('Place search');
  return weakNear;
}
