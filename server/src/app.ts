import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { Hono, type Context } from 'hono';
import { createAuthMiddleware, signNavTile } from './auth.js';
import {
  BYTE_BUDGETS,
  enforceHomeBudget,
  enforceNearbyBudget,
  enforceRerouteBudget,
  enforceTripBudget,
  jsonByteLength,
} from './budget.js';
import { loadConfig, type ServerConfig } from './config.js';
import { cellsAlong, corridorCellsForTrip, corridorPage, parseCellKeys } from './corridor.js';
import { createStore, type Store } from './db.js';
import { UpstreamError } from './errors.js';
import { parseLatLon } from './geo.js';
import {
  applyRerouteToStored,
  clampNavParams,
  clampWalkPts,
  computeReroute,
  parseHeading,
  renderNavTile,
  resolveStopCoords,
  withNavGeometry,
} from './nav.js';
import { geocodeUK } from './providers/geocode.js';
import { reverseGeocodeUK, suggestPlacesWebUK } from './providers/address.js';
import { planUkJourney, refreshStaleTrip, type PlannerDeps } from './providers/planner.js';
import { suggestPlacesUK } from './providers/suggest.js';
import { getTflNearby } from './providers/tfl.js';
import {
  buildTripTileDescriptors,
  clampTileColors,
  clampTileSize,
  renderTripMapTile,
} from './tiles.js';
import type { Favourite, PlanMode, QueuedTripSummary, RoutePref } from './types.js';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const PUBLIC_DIR = path.resolve(__dirname, '..', 'public');

export interface AppDeps {
  config?: Partial<ServerConfig>;
  store?: Store;
  fetchImpl?: typeof fetch;
}

export interface CreatedApp {
  app: Hono;
  config: ServerConfig;
  store: Store;
}

/** Fixed favourite ids for the two quick-pick places on the watch's main menu. */
export const PLACE_SLOTS = ['home', 'work'] as const;
export type PlaceSlot = (typeof PLACE_SLOTS)[number];

function isPlaceSlot(v: string): v is PlaceSlot {
  return (PLACE_SLOTS as readonly string[]).includes(v);
}

/** Splits the stored favourites into Home, Work and everything else. */
export function splitPlaces(all: Favourite[]): { home: Favourite | null; work: Favourite | null; favs: Favourite[] } {
  return {
    home: all.find((f) => f.id === 'home') ?? null,
    work: all.find((f) => f.id === 'work') ?? null,
    favs: all.filter((f) => !isPlaceSlot(f.id)),
  };
}

function readPublicFile(filename: string): string {
  const candidates = [
    path.join(PUBLIC_DIR, filename),
    path.join(process.cwd(), 'public', filename),
    path.join(process.cwd(), 'server', 'public', filename),
  ];
  for (const fullPath of candidates) {
    if (fs.existsSync(fullPath)) {
      return fs.readFileSync(fullPath, 'utf8');
    }
  }
  throw new Error(`Public asset not found: ${filename}`);
}

/**
 * One compact access-log line per API request, so the server log shows whether the
 * watch's requests (e.g. /api/nav-tile images) arrive and what they return. Never
 * logs the query string: image URLs carry the trip signature or the access key there.
 */
export function requestLogLine(
  method: string,
  pathname: string,
  status: number,
  bytes: number | null,
  ms: number,
  userAgent: string | null,
): string {
  const ua = (userAgent ?? '-').replace(/[^\x20-\x7e]/g, '?').slice(0, 48);
  const size = bytes === null ? '-' : `${bytes}B`;
  return `[req] ${method} ${pathname} ${status} ${size} ${Math.round(ms)}ms ua="${ua}"`;
}

function shouldLogRequests(): boolean {
  const flag = process.env.REQUEST_LOG?.trim().toLowerCase();
  if (flag === '0' || flag === 'false') return false;
  return !process.env.VITEST && process.env.NODE_ENV !== 'test';
}

export function createApp(deps: AppDeps = {}): CreatedApp {
  const baseConfig = loadConfig();
  const config: ServerConfig = { ...baseConfig, ...deps.config };
  const fetchImpl = deps.fetchImpl ?? fetch;

  const store =
    deps.store ??
    createStore({
      dataDir: config.dataDir,
      upstashRedisRestUrl: config.upstashRedisRestUrl,
      upstashRedisRestToken: config.upstashRedisRestToken,
      fetchImpl,
    });

  const plannerDeps: PlannerDeps = {
    store,
    tflAppKey: config.tflAppKey,
    googleMapsApiKey: config.googleMapsApiKey,
    fetchImpl,
  };

  const app = new Hono();

  // Always JSON, so the watch and the web page can tell what went wrong.
  app.onError((err, c) => {
    if (err instanceof UpstreamError) return c.json({ err: 'upstream' }, 503);
    console.error(`[err] ${c.req.method} ${new URL(c.req.url).pathname}: ${err.name}: ${err.message}`);
    return c.json({ err: 'server_error' }, 500);
  });

  if (shouldLogRequests()) {
    app.use('/api/*', async (c, next) => {
      const t0 = performance.now();
      await next();
      const path = new URL(c.req.url).pathname;
      if (path === '/api/health') return;
      const res = c.res as unknown as { headers: { get(name: string): string | null }; status: number };
      const len = res.headers.get('content-length');
      console.log(
        requestLogLine(c.req.method, path, res.status, len ? Number(len) : null, performance.now() - t0, c.req.header('user-agent') ?? null),
      );
    });
  }

  // Fail-closed auth middleware for all /api/* routes (exempts /api/health, allows HMAC on /api/map-tile)
  app.use('/api/*', createAuthMiddleware(config.watchApiToken));

  // --- Public health check ---
  app.get('/api/health', (c) => {
    return c.json({ ok: true, service: 'garmin-uk-nav', version: '0.4.1', storage: store.backend });
  });

  // --- Watch home screen (Budget <= 3 KB) ---
  app.get('/api/home', async (c) => {
    const [allFavs, rawQueued] = await Promise.all([
      store.listFavourites(),
      store.getQueuedTrip(),
    ]);
    const { home, work, favs } = splitPlaces(allFavs);
    // Drop expired queued trips so the watch doesn't show a stale entry that 404s on tap.
    let queued = rawQueued;
    if (queued) {
      const existing = await store.getTrip(queued.id);
      if (!existing) {
        queued = null;
        await store.clearQueuedTrip().catch(() => {});
      }
    }
    return c.json(enforceHomeBudget({ favs, queued, home, work }));
  });

  // --- Nearby stops & live departures (Budget <= 6 KB) ---
  app.get('/api/nearby', async (c) => {
    const lat = Number.parseFloat(c.req.query('lat') ?? '');
    const lon = Number.parseFloat(c.req.query('lon') ?? '');
    if (!Number.isFinite(lat) || !Number.isFinite(lon) || lat < -90 || lat > 90 || lon < -180 || lon > 180) {
      return c.json({ err: 'invalid_coords' }, 400);
    }

    try {
      const stops = await getTflNearby(lat, lon, config.tflAppKey, fetchImpl);
      return c.json(enforceNearbyBudget({ stops }));
    } catch {
      // Not an empty list: that reads as "no stops here".
      return c.json({ err: 'upstream' }, 503);
    }
  });

  // --- Journey planner (Budget <= 4 KB) ---
  app.get('/api/plan', async (c) => {
    const from = (c.req.query('from') ?? '').trim();
    const to = (c.req.query('to') ?? '').trim();
    const rawMode = (c.req.query('mode') ?? 'transit').toLowerCase();
    const mode: PlanMode =
      rawMode === 'walk' || rawMode === 'cycle' ? rawMode : 'transit';

    const rawPref = (c.req.query('pref') ?? 'classic').toLowerCase();
    const pref: RoutePref =
      rawPref === 'direct' || rawPref === 'lesswalk' ? rawPref : 'classic';

    if (!from || !to) {
      return c.json({ err: 'missing_params' }, 400);
    }

    const result = await planUkJourney(from, to, mode, {
      ...plannerDeps,
      near: parseLatLon(c.req.query('near') ?? ''),
      fromName: c.req.query('fromName') ?? undefined,
      toName: c.req.query('toName') ?? undefined,
      pref,
    });

    if (!result) {
      return c.json({ err: 'no_route' }, 404);
    }

    return c.json(result.plan);
  });

  // --- Search-as-you-type for watch keyboard (<= 2 KB) and phone webapp (scope=web) ---
  app.get('/api/suggest', async (c) => {
    const q = (c.req.query('q') ?? '').trim();
    if (q.length < 2) return c.json({ s: [] });
    const scope = (c.req.query('scope') ?? '').trim().toLowerCase();
    if (scope === 'web') {
      const res = await suggestPlacesWebUK(q, fetchImpl, {
        near: parseLatLon(c.req.query('near') ?? ''),
        tflAppKey: config.tflAppKey,
        idealPostcodesApiKey: (process.env.IDEAL_POSTCODES_API_KEY ?? '').trim() || undefined,
        getAddressApiKey: (process.env.GETADDRESS_API_KEY ?? '').trim() || undefined,
      });
      return c.json(res);
    }
    const res = await suggestPlacesUK(q, fetchImpl, {
      near: parseLatLon(c.req.query('near') ?? ''),
      tflAppKey: config.tflAppKey,
    });
    return c.json(res);
  });

  // --- Reverse geocode GPS coordinates to a readable UK street address ---
  app.get('/api/reverse', async (c) => {
    const lat = Number.parseFloat(c.req.query('lat') ?? '');
    const lon = Number.parseFloat(c.req.query('lon') ?? '');
    if (!Number.isFinite(lat) || !Number.isFinite(lon) || lat < -90 || lat > 90 || lon < -180 || lon > 180) {
      return c.json({ err: 'invalid_coords' }, 400);
    }
    const rev = await reverseGeocodeUK(lat, lon, fetchImpl);
    if (!rev) {
      return c.json({ err: 'reverse_failed' }, 404);
    }
    return c.json(rev);
  });

  // --- Full watch trip itinerary + signed tile descriptors (Budget <= 8 KB) ---
  // ?np=<walking points the watch can take>  ?fresh=1: plan an old timetable again
  // (the answer then has a new trip id).
  app.get('/api/trip/:id', async (c) => {
    let id = c.req.param('id');
    let stored = await store.getTrip(id);
    if (!stored) {
      return c.json({ err: 'trip_not_found' }, 404);
    }
    if (c.req.query('fresh') === '1') {
      const next = await refreshStaleTrip(id, stored, plannerDeps);
      if (next) ({ id, stored } = next);
    }

    const w = clampTileSize(Number.parseInt(c.req.query('w') ?? '454', 10), 454);
    const h = clampTileSize(Number.parseInt(c.req.query('h') ?? '454', 10), 454);
    const colors = clampTileColors(Number.parseInt(c.req.query('colors') ?? '64', 10), 64);

    const tiles = buildTripTileDescriptors(
      id,
      stored,
      w,
      h,
      colors,
      config.watchApiToken,
    );

    // Stop coordinates let the watch count stops from GPS on the train (once per trip).
    try {
      if (await resolveStopCoords(stored, config.tflAppKey, fetchImpl)) {
        await store.saveTrip(id, stored);
      }
    } catch {
      // Timetable-only stop counting
    }

    const nt = signNavTile(config.watchApiToken, id);
    const payload = enforceTripBudget({
      ...withNavGeometry(stored.trip, stored, clampWalkPts(c.req.query('np'))),
      tiles,
      ...(nt ? { nt } : {}),
    });

    return c.json(payload);
  });

  // --- Dark-mode composited PNG map tile (Budget <= 35 KB) ---
  app.get('/api/map-tile', async (c) => {
    const tripId = (c.req.query('tripId') ?? '').trim();
    const tileId = (c.req.query('tileId') ?? 'ov').trim();
    const w = clampTileSize(Number.parseInt(c.req.query('w') ?? '454', 10), 454);
    const h = clampTileSize(Number.parseInt(c.req.query('h') ?? '454', 10), 454);
    const colors = clampTileColors(Number.parseInt(c.req.query('colors') ?? '64', 10), 64);

    if (!tripId) {
      return c.json({ err: 'missing_trip_id' }, 400);
    }

    const stored = await store.getTrip(tripId);
    if (!stored) {
      return c.json({ err: 'tile_not_found' }, 404);
    }

    const rendered = await renderTripMapTile(stored, tileId, w, h, colors, {
      dataDir: config.dataDir,
      fetchImpl,
    });

    if (!rendered) {
      return c.json({ err: 'tile_not_found' }, 404);
    }

    return new Response(new Uint8Array(rendered.png), {
      status: 200,
      headers: {
        'Content-Type': 'image/png',
        'Content-Length': String(rendered.png.byteLength),
        'Cache-Control': 'public, max-age=1800',
      },
    });
  });

  // --- Navigate: heading-up following map centred on the walker (Budget <= 25 KB) ---
  // /api/nav-tile?lat&lon&hdg&z&w&h&ay[&sw&top]&trip&leg&t=<nt>
  app.get('/api/nav-tile', async (c) => {
    const params = clampNavParams(c.req.query());
    if (!params) {
      return c.json({ err: 'invalid_coords' }, 400);
    }
    const tripId = (c.req.query('trip') ?? '').trim();
    // An expired trip still gets a map (the watch draws the route itself).
    const stored = tripId ? await store.getTrip(tripId) : null;
    const png = await renderNavTile(params, stored, { dataDir: config.dataDir, fetchImpl });
    return new Response(new Uint8Array(png), {
      status: 200,
      headers: {
        'Content-Type': 'image/png',
        'Content-Length': String(png.byteLength),
        'Cache-Control': 'private, max-age=60',
      },
    });
  });

  // --- Navigate: street geometry around the walking legs (Budget <= 14 KB a page) ---
  // /api/nav-corridor?trip=<id>[&leg=<n>][&at=lat,lon][&have=<cell keys>]
  // The watch fetches it at Start (paging while `more` is 1) and never while
  // walking on route. `at` (past the corridor's edge) asks for the cells around
  // that point instead.
  app.get('/api/nav-corridor', async (c) => {
    const tripId = (c.req.query('trip') ?? '').trim();
    const at = parseLatLon(c.req.query('at') ?? '');
    const have = parseCellKeys(c.req.query('have'));
    let want: Array<[number, number]>;
    if (at) {
      want = cellsAlong([at], 250);
    } else {
      const stored = tripId ? await store.getTrip(tripId) : null;
      if (!stored) {
        return c.json({ err: 'trip_not_found' }, 404);
      }
      const fromLeg = Math.max(0, Number.parseInt(c.req.query('leg') ?? '0', 10) || 0);
      want = corridorCellsForTrip(stored, fromLeg);
    }
    const page = await corridorPage(want, have, { dataDir: config.dataDir, fetchImpl });
    return c.json(page);
  });

  // --- Navigate: off-route, new walking path to the end of the current leg (Budget <= 6 KB) ---
  // /api/reroute?from=lat,lon&to=lat,lon[&trip=<id>&leg=<n>&mode=walk|cycle&name=<dest>&np=<walking points>]
  app.get('/api/reroute', async (c) => {
    const from = parseLatLon(c.req.query('from') ?? '');
    const tripId = (c.req.query('trip') ?? '').trim();
    const parsedLeg = Number.parseInt(c.req.query('leg') ?? '-1', 10);
    const legIndex = Number.isFinite(parsedLeg) ? parsedLeg : -1;
    const stored = tripId ? await store.getTrip(tripId) : null;
    const storedLeg = stored && legIndex >= 0 ? stored.legGeos[legIndex] : undefined;
    const to = parseLatLon(c.req.query('to') ?? '') ?? storedLeg?.end ?? null;
    if (!from || !to) {
      return c.json({ err: 'missing_params' }, 400);
    }
    if (storedLeg && storedLeg.m !== 'walk' && storedLeg.m !== 'cycle') {
      return c.json({ err: 'not_a_walking_leg' }, 400);
    }
    const rawMode = (c.req.query('mode') ?? storedLeg?.m ?? 'walk').toLowerCase();
    const mode: PlanMode = rawMode === 'cycle' ? 'cycle' : 'walk';
    const name = (c.req.query('name') ?? storedLeg?.toName ?? 'Destination').slice(0, 40);

    let result: Awaited<ReturnType<typeof computeReroute>> = null;
    try {
      result = await computeReroute(from, to, mode, name, Math.max(0, legIndex), fetchImpl, clampWalkPts(c.req.query('np')), parseHeading(c.req.query('hdg')));
    } catch {
      result = null;
    }
    if (!result) {
      return c.json({ err: 'no_route' }, 502);
    }

    // Store every turn before the answer is cut to size for the watch.
    if (stored && storedLeg && applyRerouteToStored(stored, legIndex, result.poly, result.res)) {
      await store.saveTrip(tripId, stored);
    }
    const res = enforceRerouteBudget({ ...result.res });
    // The new route's streets ride along (only cells the watch doesn't hold), so
    // the map is right the moment the new route shows. `more` = fetch the rest
    // with /api/nav-corridor.
    if (c.req.query('have') !== undefined) {
      try {
        const cor = await corridorPage(
          cellsAlong(result.poly),
          parseCellKeys(c.req.query('have')),
          { dataDir: config.dataDir, fetchImpl },
          BYTE_BUDGETS.rerouteTotal - jsonByteLength(res) - 10, // `,"cor":` and closing
        );
        return c.json({ ...res, cor });
      } catch {
        // route without streets: the watch keeps what it holds
      }
    }
    return c.json(res);
  });

  /** The request body when it is a JSON object, else null ("null", a list, or not JSON). */
  async function readBody(c: Context): Promise<Record<string, unknown> | null> {
    try {
      const body: unknown = await c.req.json();
      return body && typeof body === 'object' && !Array.isArray(body) ? (body as Record<string, unknown>) : null;
    } catch {
      return null;
    }
  }
  const str = (v: unknown): string => (typeof v === 'string' ? v.trim() : '');

  // --- Place resolution shared by favourites and Home/Work ---
  type PlaceBody = Record<string, unknown>;
  type PlaceInput = { n: string; q: string; lat: number; lon: number };

  /** Validates a place body and resolves its coordinates (postcode/place search if lat/lon are absent). */
  async function resolvePlace(body: PlaceBody): Promise<{ place: PlaceInput } | { err: string }> {
    const n = (typeof body.n === 'string' ? body.n : '').trim();
    const q = (typeof body.q === 'string' ? body.q : '').trim();
    if (!n || !q) {
      return { err: 'missing_fields' };
    }
    if (typeof body.lat === 'number' && typeof body.lon === 'number' && (Math.abs(body.lat) > 90 || Math.abs(body.lon) > 180)) {
      return { err: 'invalid_coords' };
    }
    let lat = typeof body.lat === 'number' && Number.isFinite(body.lat) ? body.lat : NaN;
    let lon = typeof body.lon === 'number' && Number.isFinite(body.lon) ? body.lon : NaN;
    if (!Number.isFinite(lat) || !Number.isFinite(lon)) {
      const parsed = parseLatLon(q);
      if (parsed) {
        [lat, lon] = parsed;
      } else {
        const geo = await geocodeUK(q, fetchImpl, {
          near: parseLatLon(typeof body.near === 'string' ? body.near : ''),
          tflAppKey: config.tflAppKey,
        });
        if (!geo) {
          return { err: 'geocode_failed' };
        }
        lat = geo.lat;
        lon = geo.lon;
      }
    }
    return { place: { n, q, lat, lon } };
  }

  // --- PWA Favourites CRUD ---
  // `favs` leaves out Home and Work (they are in `home` / `work`), so nothing shows twice.
  app.get('/api/favourites', async (c) => {
    return c.json(splitPlaces(await store.listFavourites()));
  });

  app.post('/api/favourites', async (c) => {
    const body = await readBody(c);
    if (!body) {
      return c.json({ err: 'invalid_json' }, 400);
    }
    // "home" and "work" belong to /api/places so a favourite can never shadow them.
    if (typeof body.id === 'string' && isPlaceSlot(str(body.id).toLowerCase())) {
      return c.json({ err: 'reserved_id' }, 400);
    }
    const r = await resolvePlace(body);
    if ('err' in r) {
      return c.json({ err: r.err }, 400);
    }
    const fav = await store.addFavourite({ id: str(body.id) || undefined, ...r.place });
    return c.json(fav, 201);
  });

  app.delete('/api/favourites/:id', async (c) => {
    const id = c.req.param('id');
    const deleted = await store.deleteFavourite(id);
    if (!deleted) {
      return c.json({ err: 'not_found' }, 404);
    }
    return c.json({ ok: true, id });
  });

  // --- Home and Work: two fixed favourites (ids "home" and "work") ---
  app.get('/api/places', async (c) => {
    const { home, work } = splitPlaces(await store.listFavourites());
    return c.json({ home, work });
  });

  app.post('/api/places/:slot', async (c) => {
    const slot = c.req.param('slot');
    if (!isPlaceSlot(slot)) {
      return c.json({ err: 'unknown_slot' }, 404);
    }
    const body = await readBody(c);
    if (!body) {
      return c.json({ err: 'invalid_json' }, 400);
    }
    const r = await resolvePlace(body);
    if ('err' in r) {
      return c.json({ err: r.err }, 400);
    }
    const place = await store.addFavourite({ id: slot, ...r.place });
    return c.json(place, 200);
  });

  app.delete('/api/places/:slot', async (c) => {
    const slot = c.req.param('slot');
    if (!isPlaceSlot(slot)) {
      return c.json({ err: 'unknown_slot' }, 404);
    }
    // Clearing an empty slot is fine: the watch only needs it to be empty afterwards.
    await store.deleteFavourite(slot);
    return c.json({ ok: true, id: slot });
  });

  // --- Send-to-Watch Queue ---
  app.post('/api/queue', async (c) => {
    const body = await readBody(c);
    if (!body) {
      return c.json({ err: 'invalid_json' }, 400);
    }

    // Queue an already-planned trip by ID
    if (body.tripId !== undefined && body.tripId !== null && body.tripId !== '') {
      const stored = await store.getTrip(str(body.tripId));
      if (!stored) {
        return c.json({ err: 'trip_not_found' }, 404);
      }
      const queued: QueuedTripSummary = {
        id: stored.trip.id,
        to: stored.trip.to,
        mins: stored.trip.mins,
        eta: stored.trip.eta,
        sum: stored.summary,
        at: Math.floor(Date.now() / 1000),
      };
      await store.setQueuedTrip(queued);
      return c.json({ ok: true, queued });
    }

    const from = str(body.from);
    const to = str(body.to);
    if (!from || !to) {
      return c.json({ err: 'missing_params' }, 400);
    }

    const rawMode = (str(body.mode) || 'transit').toLowerCase();
    const mode: PlanMode =
      rawMode === 'walk' || rawMode === 'cycle' ? rawMode : 'transit';
    const rawPref = (str(body.pref) || 'classic').toLowerCase();
    const pref: RoutePref =
      rawPref === 'direct' || rawPref === 'lesswalk' ? rawPref : 'classic';

    const result = await planUkJourney(from, to, mode, {
      ...plannerDeps,
      near: parseLatLon(typeof body.near === 'string' ? body.near : ''),
      fromName: typeof body.fromName === 'string' ? body.fromName : undefined,
      toName: typeof body.toName === 'string' ? body.toName : undefined,
      pref,
    });

    if (!result || !result.primarySummary) {
      return c.json({ err: 'no_route' }, 404);
    }

    await store.setQueuedTrip(result.primarySummary);
    return c.json({ ok: true, queued: result.primarySummary, plan: result.plan });
  });

  app.delete('/api/queue', async (c) => {
    await store.clearQueuedTrip();
    return c.json({ ok: true });
  });

  // --- PWA Static Assets (public, no auth) ---
  app.get('/', (c) => {
    return c.html(readPublicFile('index.html'), 200, {
      'Cache-Control': 'no-cache',
    });
  });

  app.get('/share', (c) => {
    return c.html(readPublicFile('index.html'), 200, {
      'Cache-Control': 'no-cache',
    });
  });

  app.get('/manifest.webmanifest', (c) => {
    return c.text(readPublicFile('manifest.webmanifest'), 200, {
      'Content-Type': 'application/manifest+json; charset=utf-8',
      'Cache-Control': 'public, max-age=3600',
    });
  });

  app.get('/sw.js', (c) => {
    return c.text(readPublicFile('sw.js'), 200, {
      'Content-Type': 'application/javascript; charset=utf-8',
      'Cache-Control': 'no-cache, no-store, must-revalidate',
    });
  });

  app.get('/icon.svg', (c) => {
    return c.text(readPublicFile('icon.svg'), 200, {
      'Content-Type': 'image/svg+xml; charset=utf-8',
      'Cache-Control': 'public, max-age=86400',
    });
  });

  return { app, config, store };
}
