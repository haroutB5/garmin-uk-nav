import sharp from 'sharp';
import { BYTE_BUDGETS } from './budget.js';
import { isRetryableStatus } from './errors.js';
import { douglasPeucker, haversineMeters, latLonToWorldPixel, round5, STORED_WALK_PTS, worldPixelToLatLon } from './geo.js';
import { routeOsrmPath } from './providers/osrm.js';
import { formatHHMM } from './providers/tfl.js';
import {
  buildRouteOverlaySvg,
  fetchOrCacheBaseTile,
  shouldDarkTransformBase,
} from './tiles.js';
import { encodeDeltaPoly, withArrival } from './turns.js';
import type { BBox, Coord, PlanMode, StoredLegGeo, StoredTrip, TripLeg, TripResponse, WalkTurn } from './types.js';

// ---------------------------------------------------------------------------
// Trip payload for Navigate: per-leg geometry (p) and stop coordinates (sp)
// ---------------------------------------------------------------------------

/** Max points per leg geometry sent to the watch (walking needs detail, transit only the shape). */
const MAX_WALK_PTS = 70;
const MAX_TRANSIT_PTS = 24;

/** `np` = walking points this watch can take. Builds up to 0.4.1 don't send it and keep 70. */
export function clampWalkPts(raw: string | undefined): number {
  const n = Number.parseInt(raw ?? '', 10);
  return Number.isFinite(n) ? Math.max(MAX_WALK_PTS, Math.min(STORED_WALK_PTS, n)) : MAX_WALK_PTS;
}

export function legGeometryFor(stored: StoredTrip, legIndex: number, walkPts = MAX_WALK_PTS): number[] {
  const lg = stored.legGeos[legIndex];
  if (!lg || lg.poly.length < 2) return [];
  const onFoot = lg.m === 'walk' || lg.m === 'cycle';
  const pts = onFoot
    ? douglasPeucker(lg.poly, 5, walkPts)
    : douglasPeucker(lg.poly, 25, MAX_TRANSIT_PTS);
  return encodeDeltaPoly(pts);
}

/** Stop coordinates (in `stops` order) for transit legs, delta-encoded; omitted unless every stop is known. */
export function stopCoordsFor(stored: StoredTrip, legIndex: number): number[] {
  const coords = stored.legGeos[legIndex]?.stopCoords;
  const stops = stored.trip.legs[legIndex]?.stops;
  if (!coords || coords.length === 0) return [];
  if (stops && coords.length !== stops.length) return [];
  const known: Coord[] = [];
  for (const c of coords) {
    if (!c) return [];
    known.push(c);
  }
  return encodeDeltaPoly(known, false);
}

/** Adds `p` and `sp` to each leg (before the trip byte budget is enforced). */
export function withNavGeometry(
  trip: Omit<TripResponse, 'tiles'>,
  stored: StoredTrip,
  walkPts = MAX_WALK_PTS,
): Omit<TripResponse, 'tiles'> {
  return {
    ...trip,
    legs: trip.legs.map((leg, i) => {
      const out: TripLeg = { ...leg };
      const p = legGeometryFor(stored, i, walkPts);
      if (p.length >= 4) out.p = p;
      const sp = stopCoordsFor(stored, i);
      if (sp.length >= 2) out.sp = sp;
      return out;
    }),
  };
}

// ---------------------------------------------------------------------------
// TfL stop coordinates (for counting stops from GPS on the train)
// ---------------------------------------------------------------------------

const stopCoordCache = new Map<string, Coord>();

interface TflStopPointLite {
  id?: string;
  naptanId?: string;
  lat?: number;
  lon?: number;
  children?: TflStopPointLite[];
}

function indexStopTree(sp: TflStopPointLite, wanted: Set<string>, parentCoord?: Coord): void {
  const ownCoord: Coord | undefined =
    typeof sp.lat === 'number' && typeof sp.lon === 'number'
      ? [round5(sp.lat), round5(sp.lon)]
      : parentCoord;
  if (ownCoord) {
    for (const key of [sp.id, sp.naptanId]) {
      if (key && wanted.has(key)) {
        stopCoordCache.set(key, ownCoord);
      }
    }
  }
  if (Array.isArray(sp.children)) {
    for (const child of sp.children) {
      indexStopTree(child, wanted, ownCoord);
    }
  }
}

/** How long a trip waits for stop coordinates; without them the watch counts stops by timetable. */
const STOP_COORD_WAIT_MS = 2500;

/** Stop id -> the running batch that covers it. Resolves true once TfL has given an answer. */
const stopFetches = new Map<string, Promise<boolean>>();

async function fetchStopChunk(chunk: string[], tflAppKey: string, fetchImpl: typeof fetch): Promise<boolean> {
  const chunkSet = new Set(chunk);
  const url = new URL(`https://api.tfl.gov.uk/StopPoint/${chunk.map(encodeURIComponent).join(',')}`);
  if (tflAppKey) url.searchParams.set('app_key', tflAppKey);
  try {
    const res = await fetchImpl(url.toString(), { signal: AbortSignal.timeout(6000) });
    if (!res.ok) return !isRetryableStatus(res.status);
    const body = (await res.json()) as TflStopPointLite | TflStopPointLite[];
    const list = Array.isArray(body) ? body : [body];
    // Match by explicit id / naptanId / hub children first so omitted or deduplicated
    // hub responses never shift coordinates onto the wrong stop.
    for (const sp of list) {
      indexStopTree(sp, chunkSet);
    }
    // Only fall back to positional matching when TfL returned an exact 1:1 count
    // (e.g., when a station id was swapped for a hub without children in the payload).
    if (list.length === chunk.length) {
      list.forEach((sp, idx) => {
        const reqId = chunk[idx];
        if (reqId && !stopCoordCache.has(reqId) && typeof sp.lat === 'number' && typeof sp.lon === 'number') {
          stopCoordCache.set(reqId, [round5(sp.lat), round5(sp.lon)]);
        }
      });
    }
    return true;
  } catch {
    // No coordinates: the watch falls back to the timetable for stop counting.
    return false;
  }
}

/** Starts the lookups that are missing (all batches at once) and returns the ones to wait for. */
function requestStopCoords(ids: Iterable<string>, tflAppKey: string, fetchImpl: typeof fetch): Map<string, Promise<boolean>> {
  const pending = new Map<string, Promise<boolean>>();
  const fresh: string[] = [];
  for (const id of new Set(ids)) {
    if (!id || stopCoordCache.has(id)) continue;
    const running = stopFetches.get(id);
    if (running) pending.set(id, running);
    else fresh.push(id);
  }
  for (let i = 0; i < fresh.length; i += 20) {
    const chunk = fresh.slice(i, i + 20);
    const job = fetchStopChunk(chunk, tflAppKey, fetchImpl).finally(() => {
      for (const id of chunk) stopFetches.delete(id);
    });
    for (const id of chunk) {
      stopFetches.set(id, job);
      pending.set(id, job);
    }
  }
  return pending;
}

/** Warms the cache while the walker is still choosing a route. Never throws. */
export function prefetchStopCoords(legGeos: StoredLegGeo[], tflAppKey: string, fetchImpl: typeof fetch = fetch): void {
  requestStopCoords(legGeos.flatMap((lg) => lg.stopIds ?? []), tflAppKey, fetchImpl);
}

/**
 * Looks up coordinates for every transit stop in the trip (TfL StopPoint batch,
 * cached in memory). Returns true when the stored trip changed and should be saved.
 * A leg TfL didn't answer for stays open, so the next request tries again.
 */
export async function resolveStopCoords(
  stored: StoredTrip,
  tflAppKey: string,
  fetchImpl: typeof fetch = fetch,
  maxWaitMs = STOP_COORD_WAIT_MS,
): Promise<boolean> {
  const open = stored.legGeos.filter((lg) => lg.stopIds && !lg.stopCoords);
  if (open.length === 0) return false;

  const answered = new Set<string>();
  const pending = requestStopCoords(open.flatMap((lg) => lg.stopIds ?? []), tflAppKey, fetchImpl);
  if (pending.size > 0) {
    const all = Promise.all(
      [...pending].map(async ([id, job]) => {
        if (await job) answered.add(id);
      }),
    );
    let timer: ReturnType<typeof setTimeout> | undefined;
    const cap = new Promise<void>((resolve) => {
      timer = setTimeout(resolve, maxWaitMs);
    });
    await Promise.race([all, cap]);
    clearTimeout(timer);
  }

  let changed = false;
  for (const lg of open) {
    const ids = lg.stopIds ?? [];
    if (!ids.every((id) => !id || stopCoordCache.has(id) || answered.has(id))) continue;
    lg.stopCoords = ids.map((id) => stopCoordCache.get(id) ?? null);
    changed = true;
  }
  return changed;
}

export function _clearStopCoordCache(): void {
  stopCoordCache.clear();
  stopFetches.clear();
}

// ---------------------------------------------------------------------------
// Reroute: new walking path from where the walker is to the end of the leg
// ---------------------------------------------------------------------------

export interface RerouteResponse {
  leg: number;
  mins: number;
  dist: number;
  arr: string;
  turns: WalkTurn[];
  p: number[];
}

/** A new route may be a quarter longer, and never more than this, to spare a turn round. */
const ONWARD_EXTRA_M = 120;

/** Whole degrees 0..359, or undefined when absent or not a number. */
export function parseHeading(raw: string | undefined): number | undefined {
  const v = Number.parseFloat(raw ?? '');
  return Number.isFinite(v) ? ((Math.round(v) % 360) + 360) % 360 : undefined;
}

export async function computeReroute(
  from: Coord,
  to: Coord,
  mode: PlanMode,
  toName: string,
  legIndex: number,
  fetchImpl: typeof fetch = fetch,
  walkPts = MAX_WALK_PTS,
  heading?: number,
): Promise<{ res: RerouteResponse; poly: Coord[] } | null> {
  const m = mode === 'cycle' ? 'cycle' : 'walk';
  // The shortest way from a wrong turn is often straight back. One that carries on
  // the way he is walking is better when it is hardly longer: ask for both.
  const [best, onward] = await Promise.all([
    routeOsrmPath(from, to, m, toName, fetchImpl),
    heading === undefined ? null : routeOsrmPath(from, to, m, toName, fetchImpl, heading).catch(() => null),
  ]);
  const path = onward && (!best || onward.dist <= best.dist + Math.min(best.dist * 0.25, ONWARD_EXTRA_M)) ? onward : best;
  if (!path || path.raw.length < 2) return null;
  const poly = douglasPeucker(path.raw, 4, STORED_WALK_PTS);
  const turns = withArrival(path.turns, poly[poly.length - 1], toName);
  const mins = Math.max(1, Math.round(path.sec / 60));
  const res: RerouteResponse = {
    leg: legIndex,
    mins,
    dist: path.dist,
    arr: formatHHMM(undefined, new Date(Date.now() + path.sec * 1000)),
    turns: turns.map(([lat, lon, text, d, typ, mod, st]) => [lat, lon, text.slice(0, 34), d, typ, mod, (st ?? '').slice(0, 24)]),
    p: encodeDeltaPoly(douglasPeucker(poly, 5, walkPts)),
  };
  return { res, poly };
}

/** Swap the rerouted path into the stored trip so later nav tiles draw it. */
export function applyRerouteToStored(stored: StoredTrip, legIndex: number, poly: Coord[], r: RerouteResponse): boolean {
  const lg = stored.legGeos[legIndex];
  const leg = stored.trip.legs[legIndex];
  if (!lg || !leg) return false;
  lg.poly = poly;
  lg.start = poly[0];
  leg.turns = r.turns;
  leg.dist = r.dist;
  leg.mins = r.mins;
  leg.arr = r.arr;
  return true;
}

// ---------------------------------------------------------------------------
// Following map tile: dark, heading-up, centred on the walker
// ---------------------------------------------------------------------------

export interface NavTileParams {
  lat: number;
  lon: number;
  /** Heading in degrees clockwise from north; the map is rotated so this points up. */
  hdg: number;
  z: number;
  w: number;
  h: number;
  /** Row of the tile where the walker sits (the watch draws its arrow there). */
  ay: number;
  /** Round screen diameter and the tile's top offset on screen, to black out the invisible corners. */
  sw?: number;
  top?: number;
  leg?: number;
}

export function clampNavParams(q: Record<string, string | undefined>): NavTileParams | null {
  const num = (k: string) => Number.parseFloat(q[k] ?? '');
  const lat = num('lat');
  const lon = num('lon');
  if (!Number.isFinite(lat) || !Number.isFinite(lon) || Math.abs(lat) > 85 || Math.abs(lon) > 180) return null;
  const hdgRaw = num('hdg');
  const hdg = Number.isFinite(hdgRaw) ? ((Math.round(hdgRaw) % 360) + 360) % 360 : 0;
  const zRaw = num('z');
  const z = Number.isFinite(zRaw) ? Math.max(14, Math.min(18, Math.round(zRaw))) : 17;
  const clampInt = (v: number, lo: number, hi: number, d: number) =>
    Number.isFinite(v) ? Math.max(lo, Math.min(hi, Math.round(v))) : d;
  const w = clampInt(num('w'), 120, 480, 454);
  const h = clampInt(num('h'), 80, 480, 260);
  const ay = clampInt(num('ay'), 0, h, Math.round(h * 0.75));
  const swRaw = num('sw');
  const sw = Number.isFinite(swRaw) ? clampInt(swRaw, 120, 480, w) : undefined;
  const topRaw = num('top');
  const top = Number.isFinite(topRaw) ? clampInt(topRaw, 0, 480, 0) : undefined;
  const legRaw = num('leg');
  const leg = Number.isFinite(legRaw) && legRaw >= 0 ? Math.round(legRaw) : undefined;
  return { lat, lon, hdg, z, w, h, ay, sw, top, leg };
}

/** Metres per tile pixel at this latitude and zoom (the watch uses the same formula). */
export function metresPerPixel(lat: number, z: number): number {
  return (156543.03392 * Math.cos((lat * Math.PI) / 180)) / Math.pow(2, z);
}

/**
 * Recolours a standard OSM Carto raster for the following map: streets light slate,
 * main roads lighter, buildings a hint above black, everything else (land, parks,
 * water, labels) black. OSM's land colour (~#F2EFE9) is almost as bright as its white
 * streets, so a brightness curve cannot separate them; colour classes can.
 */
export function gradeOsmPixels(rgb: Buffer): Buffer {
  const out = Buffer.alloc(rgb.length);
  for (let i = 0; i + 2 < rgb.length; i += 3) {
    const r = rgb[i]!;
    const g = rgb[i + 1]!;
    const b = rgb[i + 2]!;
    const mn = Math.min(r, g, b);
    const mx = Math.max(r, g, b);
    let o: [number, number, number];
    if (mn >= 250) {
      o = NAV_STREET; // residential / minor streets (white)
    } else if (r >= 235 && g >= 180 && b <= 200 && r - b >= 40) {
      o = NAV_MAJOR; // primary / secondary / trunk (orange, yellow, pink)
    } else if (r >= 235 && g >= 110 && g <= 165 && b >= 90 && b <= 150) {
      o = NAV_STREET; // footways and paths (salmon)
    } else if (mn >= 212 && b >= 228 && b - r >= 8 && b - g >= 8) {
      o = NAV_STREET; // pedestrian streets and squares (lilac grey #DDDDE8), e.g. Croydon's North End
    } else if (mn >= 232 && mx - mn <= 4) {
      o = NAV_STREET; // living streets / service roads (#EDEDED family); land (#F2EFE9) is warmer
    } else if (mx - mn <= 20 && mx >= 196 && mx <= 226) {
      o = NAV_BUILDING; // buildings (#D9D0C9 family)
    } else {
      o = NAV_GROUND;
    }
    out[i] = o[0];
    out[i + 1] = o[1];
    out[i + 2] = o[2];
  }
  return out;
}

// 0.3.1: lifted from near-black so the map reads at a glance on the watch and
// visibly fills the circle (areas without streets used to look like empty margins).
const NAV_GROUND: [number, number, number] = [20, 26, 36];
const NAV_BUILDING: [number, number, number] = [44, 53, 68];
const NAV_STREET: [number, number, number] = [150, 163, 186];
const NAV_MAJOR: [number, number, number] = [200, 208, 222];
/** Streets are thickened by this many pixels on each side (max filter) after grading. */
const NAV_STREET_GROW = 1;

export async function renderNavTile(
  p: NavTileParams,
  stored: StoredTrip | null,
  options: { dataDir: string; fetchImpl?: typeof fetch; budget?: number },
): Promise<Buffer> {
  const fetchImpl = options.fetchImpl ?? fetch;
  const budget = options.budget ?? BYTE_BUDGETS.navTile;
  const { z, w, h, ay } = p;

  // Square canvas big enough that the w x h window still has map in every corner after rotation.
  const reach = Math.hypot(w / 2, Math.max(ay, h - ay));
  const S = 2 * Math.ceil(reach) + 4;
  const [ux, uy] = latLonToWorldPixel(p.lat, p.lon, z);
  const originX = Math.round(ux - S / 2);
  const originY = Math.round(uy - S / 2);
  const numTiles = Math.pow(2, z);

  const txMin = Math.floor(originX / 256);
  const txMax = Math.floor((originX + S - 1) / 256);
  const tyMin = Math.floor(originY / 256);
  const tyMax = Math.floor((originY + S - 1) / 256);

  const fetchGrid = async () => {
    const jobs: Array<Promise<{ input: Buffer; left: number; top: number } | null>> = [];
    let expected = 0;
    for (let ty = tyMin; ty <= tyMax; ty++) {
      if (ty < 0 || ty >= numTiles) continue;
      for (let tx = txMin; tx <= txMax; tx++) {
        expected++;
        const wrappedX = ((tx % numTiles) + numTiles) % numTiles;
        const left = (tx - txMin) * 256;
        const top = (ty - tyMin) * 256;
        jobs.push(
          fetchOrCacheBaseTile(z, wrappedX, ty, options.dataDir, fetchImpl).then((buf) =>
            buf ? { input: buf, left, top } : null,
          ),
        );
      }
    }
    const got = (await Promise.all(jobs)).filter(
      (x): x is { input: Buffer; left: number; top: number } => x !== null,
    );
    return { got, expected };
  };

  const { got: fetched } = await fetchGrid();

  const gridW = (txMax - txMin + 1) * 256;
  const gridH = (tyMax - tyMin + 1) * 256;
  let canvas = sharp({
    create: { width: gridW, height: gridH, channels: 4, background: { r: 8, g: 10, b: 14, alpha: 1 } },
  });
  if (fetched.length > 0) canvas = canvas.composite(fetched);
  const grid = await canvas.png().toBuffer();
  const cropped = sharp(grid).extract({
    left: originX - txMin * 256,
    top: originY - tyMin * 256,
    width: S,
    height: S,
  });

  let base: Buffer;
  if (fetched.length > 0 && shouldDarkTransformBase()) {
    const raw = await cropped.removeAlpha().raw().toBuffer({ resolveWithObject: true });
    base = await sharp(gradeOsmPixels(raw.data), {
      raw: { width: raw.info.width, height: raw.info.height, channels: 3 },
    })
      .median(3) // drops label glyphs and speckle, keeps street edges
      .dilate(NAV_STREET_GROW) // lighter classes win: streets get thicker
      .png({ palette: true, colours: 4, dither: 0 })
      .toBuffer();
  } else {
    base = await cropped.png().toBuffer();
  }
  const anyMissing = fetched.length === 0;

  const [topLat, leftLon] = worldPixelToLatLon(originX, originY, z);
  const [botLat, rightLon] = worldPixelToLatLon(originX + S, originY + S, z);
  const bbox: BBox = [botLat, leftLon, topLat, rightLon];
  const overlay = buildRouteOverlaySvg(stored, bbox, S, S, anyMissing, {
    roundMask: false,
    focusLeg: p.leg,
    dimBase: false,
  });

  const maskSvg = (() => {
    if (!p.sw) return null;
    const r = p.sw / 2;
    // The tile is drawn horizontally centred on the screen, `top` px down.
    const cxTile = r - (p.sw - w) / 2;
    const cyTile = r - (p.top ?? 0);
    return Buffer.from(
      `<svg xmlns="http://www.w3.org/2000/svg" width="${w}" height="${h}"><path fill="#000" fill-rule="evenodd" d="M0 0H${w}V${h}H0Z M${(cxTile - r).toFixed(1)} ${cyTile.toFixed(1)} a${r} ${r} 0 1 0 ${(2 * r).toFixed(1)} 0 a${r} ${r} 0 1 0 ${(-2 * r).toFixed(1)} 0Z"/></svg>`,
    );
  })();

  const build = async (baseBuf: Buffer, colours: number): Promise<Buffer> => {
    const withRoute = await sharp(baseBuf)
      .toColourspace('srgb')
      .ensureAlpha()
      .composite([{ input: overlay, top: 0, left: 0 }])
      .png()
      .toBuffer();
    const rotated = await sharp(withRoute)
      .rotate(-p.hdg, { background: { r: 0, g: 0, b: 0, alpha: 1 } })
      .png()
      .toBuffer({ resolveWithObject: true });
    const rw = rotated.info.width;
    const rh = rotated.info.height;
    // The walker is at the canvas centre; rotation keeps it there.
    const userX = rw / 2 + (ux - originX - S / 2);
    const userY = rh / 2 + (uy - originY - S / 2);
    let win = sharp(rotated.data).extract({
      left: Math.max(0, Math.min(rw - w, Math.round(userX - w / 2))),
      top: Math.max(0, Math.min(rh - h, Math.round(userY - ay))),
      width: w,
      height: h,
    });
    if (maskSvg) {
      win = sharp(await win.png().toBuffer()).composite([{ input: maskSvg, top: 0, left: 0 }]);
    }
    return win
      .png({ palette: true, colours, compressionLevel: 9, effort: 10, dither: 0 })
      .toBuffer();
  };

  let png: Buffer = Buffer.alloc(0);
  for (const colours of [24, 16, 12]) {
    png = await build(base, colours);
    if (png.byteLength <= budget) return png;
  }
  // Dense streets: soften the base map texture, keep the route crisp.
  for (const size of [3, 5, 7]) {
    const soft = await sharp(base).median(size).png({ palette: true, colours: 4, dither: 0 }).toBuffer();
    png = await build(soft, 12);
    if (png.byteLength <= budget) break;
  }
  return png;
}

/** Straight-line metres from a point to the end of a stored leg (for sanity checks in reroute). */
export function distanceToLegEnd(stored: StoredTrip, legIndex: number, from: Coord): number | null {
  const end = stored.legGeos[legIndex]?.end;
  return end ? haversineMeters(from, end) : null;
}
