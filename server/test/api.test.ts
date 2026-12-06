import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import sharp from 'sharp';
import { afterEach, describe, expect, it } from 'vitest';
import { createApp, type CreatedApp } from '../src/app.js';
import { BYTE_BUDGETS, jsonByteLength } from '../src/budget.js';
import { FALLBACK_DATA_DIR, resolveWritableDataDir } from '../src/config.js';
import { createUpstashStore } from '../src/db.js';
import type { HomeResponse, NearbyResponse, PlanResponse, TripResponse } from '../src/types.js';

const cleanup: Array<{ dir: string; app?: CreatedApp }> = [];

async function setupTestApp(options?: {
  watchApiToken?: string;
  googleMapsApiKey?: string;
  fetchImpl?: typeof fetch;
}): Promise<CreatedApp> {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), 'uknav-api-test-'));
  const created = createApp({
    config: {
      dataDir: dir,
      watchApiToken: options?.watchApiToken ?? 'test-secret-token-123',
      tflAppKey: '',
      googleMapsApiKey: options?.googleMapsApiKey ?? '',
      publicBaseUrl: 'https://uknav.example.ts.net',
      upstashRedisRestUrl: '',
      upstashRedisRestToken: '',
    },
    fetchImpl: options?.fetchImpl ?? createMockUpstreamFetch(),
  });
  cleanup.push({ dir, app: created });
  return created;
}

afterEach(async () => {
  while (cleanup.length > 0) {
    const item = cleanup.pop()!;
    item.app?.store.close();
    await fs.rm(item.dir, { recursive: true, force: true });
  }
});

function createMockUpstreamFetch(): typeof fetch {
  return async (input) => {
    const url = typeof input === 'string' ? input : input instanceof URL ? input.toString() : input.url;

    // Postcodes.io
    if (url.startsWith('https://api.postcodes.io/postcodes/')) {
      return Response.json({
        status: 200,
        result: {
          postcode: 'SW1A 1AA',
          latitude: 51.50101,
          longitude: -0.14159,
          admin_ward: 'St James\'s',
        },
      });
    }

    // Nominatim
    if (url.startsWith('https://nominatim.openstreetmap.org/search')) {
      if (url.includes('Manchester')) {
        return Response.json([
          { lat: '53.4808', lon: '-2.2426', name: 'Manchester Piccadilly' },
        ]);
      }
      if (url.includes('Leeds')) {
        return Response.json([
          { lat: '53.7965', lon: '-1.5478', name: 'Leeds Station' },
        ]);
      }
      return Response.json([
        { lat: '51.5308', lon: '-0.1238', name: "King's Cross St. Pancras" },
      ]);
    }

    // TfL StopPoint nearby
    if (url.startsWith('https://api.tfl.gov.uk/StopPoint?')) {
      return Response.json({
        stopPoints: [
          {
            naptanId: '940GZZLUOXC',
            commonName: 'Oxford Circus Underground Station',
            distance: 140,
            modes: ['tube'],
          },
          {
            naptanId: '940GZZLUEUS',
            commonName: 'Euston Underground Station',
            distance: 420,
            modes: ['tube'],
          },
        ],
      });
    }

    // TfL Arrivals
    if (url.includes('/Arrivals')) {
      return Response.json([
        {
          lineName: 'Victoria',
          modeName: 'tube',
          destinationName: 'Brixton Underground Station',
          timeToStation: 120,
          platformName: 'Southbound - Platform 6',
        },
        {
          lineName: 'Northern',
          modeName: 'tube',
          destinationName: 'Morden Underground Station',
          timeToStation: 240,
          platformName: 'Southbound - Platform 4',
        },
      ]);
    }

    // TfL JourneyResults
    if (url.startsWith('https://api.tfl.gov.uk/Journey/JourneyResults/')) {
      return Response.json({
        journeys: [
          {
            startDateTime: '2026-11-30T13:54:00',
            arrivalDateTime: '2026-11-30T14:18:00',
            duration: 24,
            legs: [
              {
                duration: 5,
                distance: 380,
                departureTime: '2026-11-30T13:54:00',
                arrivalTime: '2026-11-30T13:59:00',
                mode: { id: 'walking', name: 'walking' },
                departurePoint: { commonName: 'Current location', lat: 51.5142, lon: -0.1419 },
                arrivalPoint: { commonName: 'Oxford Circus Underground Station', lat: 51.51522, lon: -0.14185 },
                instruction: {
                  summary: 'Walk to Oxford Circus',
                  steps: [
                    { descriptionHeading: 'Head north', description: 'on Regent St', latitude: 51.5142, longitude: -0.1419, distance: 180 },
                    { descriptionHeading: 'Turn left', description: 'onto Oxford St', latitude: 51.51522, longitude: -0.14185, distance: 200 },
                  ],
                },
                path: {
                  lineString: JSON.stringify([[51.5142, -0.1419], [51.5148, -0.14188], [51.51522, -0.14185]]),
                },
              },
              {
                duration: 8,
                distance: 2900,
                departureTime: '2026-11-30T14:01:00',
                arrivalTime: '2026-11-30T14:09:00',
                mode: { id: 'tube', name: 'tube' },
                departurePoint: { commonName: 'Oxford Circus Underground Station', lat: 51.51522, lon: -0.14185, platformName: 'Northbound - Platform 5' },
                arrivalPoint: { commonName: "King's Cross St. Pancras Underground Station", lat: 51.5308, lon: -0.1238 },
                routeOptions: [{ name: 'Victoria', directions: ['Walthamstow Central'] }],
                path: {
                  lineString: JSON.stringify([[51.51522, -0.14185], [51.5247, -0.1384], [51.5282, -0.1337], [51.5308, -0.1238]]),
                  stopPoints: [
                    { name: 'Warren Street Underground Station' },
                    { name: 'Euston Underground Station' },
                    { name: "King's Cross St. Pancras Underground Station" },
                  ],
                },
              },
            ],
          },
        ],
      });
    }

    // Google Routes API v2
    if (url.startsWith('https://routes.googleapis.com/directions/v2:computeRoutes')) {
      return Response.json({
        routes: [
          {
            duration: '3300s',
            distanceMeters: 64000,
            legs: [
              {
                steps: [
                  {
                    distanceMeters: 64000,
                    staticDuration: '3300s',
                    travelMode: 'TRANSIT',
                    polyline: { encodedPolyline: '_p~iF~ps|U_ulLnnqC_mqNvxq`@' },
                    transitDetails: {
                      headsign: 'Leeds',
                      stopDetails: {
                        departureStop: { name: 'Manchester Piccadilly' },
                        arrivalStop: { name: 'Leeds' },
                        departureTime: '2026-11-30T14:00:00Z',
                        arrivalTime: '2026-11-30T14:55:00Z',
                      },
                      transitLine: {
                        name: 'TransPennine Express',
                        nameShort: 'TPE',
                        vehicle: { type: 'HEAVY_RAIL' },
                      },
                    },
                  },
                ],
              },
            ],
          },
        ],
      });
    }

    // OSRM fallback
    if (url.startsWith('https://routing.openstreetmap.de/routed-')) {
      return Response.json({
        code: 'Ok',
        routes: [
          {
            duration: 900,
            distance: 1200,
            geometry: {
              type: 'LineString',
              coordinates: [
                [-2.2426, 53.4808],
                [-2.235, 53.482],
                [-2.23, 53.485],
              ],
            },
            legs: [
              {
                steps: [
                  { distance: 600, name: 'Piccadilly', maneuver: { type: 'depart', modifier: 'east', location: [-2.2426, 53.4808] } },
                  { distance: 600, name: 'Oldham St', maneuver: { type: 'turn', modifier: 'left', location: [-2.235, 53.482] } },
                ],
              },
            ],
          },
        ],
      });
    }

    // Carto dark map tiles
    if (url.startsWith('https://basemaps.cartocdn.com/dark_all/')) {
      const tilePng = await sharp({
        create: { width: 256, height: 256, channels: 4, background: { r: 16, g: 22, b: 30, alpha: 1 } },
      })
        .png()
        .toBuffer();
      return new Response(new Uint8Array(tilePng), {
        status: 200,
        headers: { 'Content-Type': 'image/png' },
      });
    }

    return new Response('Not Found', { status: 404 });
  };
}

describe('Garmin UK Nav API & PWA', () => {
  it('enforces fail-closed auth while keeping health and PWA assets public', async () => {
    const { app } = await setupTestApp({ watchApiToken: 'secret-xyz' });

    // Public endpoints work without token
    const health = await app.request('/api/health');
    expect(health.status).toBe(200);
    expect(await health.json()).toEqual({
      ok: true,
      service: 'garmin-uk-nav',
      version: '0.4.1',
      storage: 'sqlite',
    });

    const pwa = await app.request('/');
    expect(pwa.status).toBe(200);
    expect(pwa.headers.get('content-type')).toContain('text/html');

    const manifest = await app.request('/manifest.webmanifest');
    expect(manifest.status).toBe(200);
    const manifestJson = (await manifest.json()) as { share_target?: { action?: string } };
    expect(manifestJson.share_target?.action).toBe('/share');

    const sw = await app.request('/sw.js');
    expect(sw.status).toBe(200);
    expect(sw.headers.get('content-type')).toContain('javascript');

    const share = await app.request('/share?title=Kings+Cross&text=N1C+4TB');
    expect(share.status).toBe(200);

    // Protected endpoints fail closed (401) without token
    const unauthHome = await app.request('/api/home');
    expect(unauthHome.status).toBe(401);
    expect(await unauthHome.json()).toEqual({ err: 'unauthorized' });

    const wrongKey = await app.request('/api/home', {
      headers: { 'X-Api-Key': 'wrong-token' },
    });
    expect(wrongKey.status).toBe(401);

    // Valid X-Api-Key and ?k= both work
    const okHeader = await app.request('/api/home', {
      headers: { 'X-Api-Key': 'secret-xyz' },
    });
    expect(okHeader.status).toBe(200);

    const okQuery = await app.request('/api/home?k=secret-xyz');
    expect(okQuery.status).toBe(200);
  });

  it('runs full flow: favourites CRUD, nearby, plan, trip, HMAC map-tile, queue, and enforces all byte budgets', async () => {
    const token = 'watch-token-999';
    const { app } = await setupTestApp({ watchApiToken: token });
    const headers = { 'X-Api-Key': token };

    // 1. Add favourite with Postcodes.io auto-geocoding
    const favCreate = await app.request('/api/favourites', {
      method: 'POST',
      headers: { ...headers, 'Content-Type': 'application/json' },
      body: JSON.stringify({ n: 'Home', q: 'SW1A 1AA' }),
    });
    expect(favCreate.status).toBe(201);
    const fav = (await favCreate.json()) as { id: string; n: string; lat: number; lon: number };
    expect(fav.n).toBe('Home');
    expect(fav.lat).toBeCloseTo(51.50101, 4);

    // 2. Nearby stops & live departures (including Northern line #9CA3AF)
    const nearbyRes = await app.request('/api/nearby?lat=51.5152&lon=-0.1418', { headers });
    expect(nearbyRes.status).toBe(200);
    const nearby = (await nearbyRes.json()) as NearbyResponse;
    expect(jsonByteLength(nearby)).toBeLessThanOrEqual(BYTE_BUDGETS.nearby);
    expect(nearby.stops.length).toBeGreaterThan(0);
    const northernDep = nearby.stops[0]!.deps.find((d) => d.ln === 'Northern');
    expect(northernDep?.c).toBe('9CA3AF');

    // 3. Plan London TfL journey
    const planRes = await app.request(
      "/api/plan?from=51.5142,-0.1419&to=King's+Cross&mode=transit",
      { headers },
    );
    expect(planRes.status).toBe(200);
    const plan = (await planRes.json()) as PlanResponse;
    expect(jsonByteLength(plan)).toBeLessThanOrEqual(BYTE_BUDGETS.plan);
    expect(plan.opts.length).toBeGreaterThan(0);
    const tripId = plan.opts[0]!.id;

    // 4. Fetch full watch trip & signed map tile descriptors
    const tripRes = await app.request(`/api/trip/${tripId}?w=454&h=454&colors=64`, { headers });
    expect(tripRes.status).toBe(200);
    const trip = (await tripRes.json()) as TripResponse;
    expect(jsonByteLength(trip)).toBeLessThanOrEqual(BYTE_BUDGETS.trip);
    expect(trip.tiles.length).toBeGreaterThan(0);
    expect(trip.tiles.length).toBeLessThanOrEqual(5);
    expect(trip.tiles[0]!.url).toContain('&t=');

    // 5. Fetch map tile using ONLY the HMAC signature (no X-Api-Key header)
    const tileUrl = trip.tiles[0]!.url;
    const tileRes = await app.request(tileUrl);
    expect(tileRes.status).toBe(200);
    expect(tileRes.headers.get('content-type')).toBe('image/png');
    const pngBuf = Buffer.from(await tileRes.arrayBuffer());
    expect(pngBuf.byteLength).toBeLessThanOrEqual(BYTE_BUDGETS.mapTile);
    const meta = await sharp(pngBuf).metadata();
    expect(meta.width).toBe(454);
    expect(meta.height).toBe(454);

    // Tampered HMAC parameter (changing w=454 -> w=260 without re-signing) fails closed with 401
    const tamperedUrl = tileUrl.replace('w=454', 'w=260');
    const tamperedRes = await app.request(tamperedUrl);
    expect(tamperedRes.status).toBe(401);

    // 6. Queue trip for watch and check /api/home <= 3 KB
    const queueRes = await app.request('/api/queue', {
      method: 'POST',
      headers: { ...headers, 'Content-Type': 'application/json' },
      body: JSON.stringify({ from: '51.5142,-0.1419', to: "King's Cross", mode: 'transit' }),
    });
    expect(queueRes.status).toBe(200);

    const homeRes = await app.request('/api/home?lat=51.5142&lon=-0.1419', { headers });
    expect(homeRes.status).toBe(200);
    const home = (await homeRes.json()) as HomeResponse;
    expect(jsonByteLength(home)).toBeLessThanOrEqual(BYTE_BUDGETS.home);
    expect(home.favs.length).toBe(1);
    expect(home.queued).not.toBeNull();

    // 7. Clear queue & delete favourite
    const clearRes = await app.request('/api/queue', { method: 'DELETE', headers });
    expect(clearRes.status).toBe(200);

    const delFav = await app.request(`/api/favourites/${fav.id}`, { method: 'DELETE', headers });
    expect(delFav.status).toBe(200);

    const homeAfter = (await (await app.request('/api/home', { headers })).json()) as HomeResponse;
    expect(homeAfter.favs).toEqual([]);
    expect(homeAfter.queued).toBeNull();
  });

  it('uses Google Routes API v2 when GOOGLE_MAPS_API_KEY is set outside London, and OSRM fallback otherwise', async () => {
    // With Google key: Manchester -> Leeds uses Google Routes v2
    const withGoogle = await setupTestApp({
      watchApiToken: '',
      googleMapsApiKey: 'fake-google-key',
    });
    const gPlanRes = await withGoogle.app.request(
      '/api/plan?from=Manchester&to=Leeds&mode=transit',
    );
    expect(gPlanRes.status).toBe(200);
    const gPlan = (await gPlanRes.json()) as PlanResponse;
    expect(gPlan.opts[0]!.legs[0]!.ln).toBe('TPE');

    // Without Google key: Manchester walk uses OSRM fallback
    const withoutGoogle = await setupTestApp({
      watchApiToken: '',
      googleMapsApiKey: '',
    });
    const oPlanRes = await withoutGoogle.app.request(
      '/api/plan?from=53.4808,-2.2426&to=53.485,-2.23&mode=walk',
    );
    expect(oPlanRes.status).toBe(200);
    const oPlan = (await oPlanRes.json()) as PlanResponse;
    expect(oPlan.opts[0]!.legs[0]!.m).toBe('walk');
  });

  it('supports Vercel storage fallbacks: unwritable DATA_DIR -> /tmp/uknav-data and optional Upstash Redis REST', async () => {
    // Unwritable path falls back to /tmp/uknav-data (use a read-only dir in tmpdir)
    const roParent = await fs.mkdtemp(path.join(os.tmpdir(), 'uknav-ro-'));
    await fs.chmod(roParent, 0o555);
    try {
      const resolved = resolveWritableDataDir(path.join(roParent, 'nested-data'));
      expect(resolved).toBe(FALLBACK_DATA_DIR);
    } finally {
      await fs.chmod(roParent, 0o755);
      await fs.rm(roParent, { recursive: true, force: true });
    }

    // Optional Upstash Redis REST store works via fetch without extra dependencies
    const kv = new Map<string, string>();
    const hashes = new Map<string, Map<string, string>>();
    const mockUpstashFetch: typeof fetch = async (_url, init) => {
      const cmd = JSON.parse(String(init?.body)) as Array<string | number>;
      const op = String(cmd[0]).toUpperCase();
      if (op === 'HSET') {
        const key = String(cmd[1]);
        const field = String(cmd[2]);
        const val = String(cmd[3]);
        if (!hashes.has(key)) hashes.set(key, new Map());
        hashes.get(key)!.set(field, val);
        return Response.json({ result: 1 });
      }
      if (op === 'HGETALL') {
        const map = hashes.get(String(cmd[1]));
        const arr: string[] = [];
        map?.forEach((v, k) => arr.push(k, v));
        return Response.json({ result: arr });
      }
      if (op === 'HDEL') {
        const deleted = hashes.get(String(cmd[1]))?.delete(String(cmd[2])) ? 1 : 0;
        return Response.json({ result: deleted });
      }
      if (op === 'SET') {
        kv.set(String(cmd[1]), String(cmd[2]));
        return Response.json({ result: 'OK' });
      }
      if (op === 'GET') {
        return Response.json({ result: kv.get(String(cmd[1])) ?? null });
      }
      if (op === 'DEL') {
        return Response.json({ result: kv.delete(String(cmd[1])) ? 1 : 0 });
      }
      return Response.json({ result: null });
    };

    const upstash = createUpstashStore('https://example.upstash.io', 'tok', mockUpstashFetch);
    expect(upstash.backend).toBe('upstash');
    const added = await upstash.addFavourite({ n: 'Work', q: 'EC1A 1BB', lat: 51.517, lon: -0.097 });
    expect((await upstash.listFavourites()).length).toBe(1);
    expect(await upstash.deleteFavourite(added.id)).toBe(true);
    expect((await upstash.listFavourites()).length).toBe(0);
  });
});

describe('request log', () => {
  it('logs path, status, size and time but never the query string', async () => {
    const { requestLogLine } = await import('../src/app.js');
    const line = requestLogLine('GET', '/api/nav-tile', 200, 8106, 142.4, 'Garmin Connect Mobile\n');
    expect(line).toBe('[req] GET /api/nav-tile 200 8106B 142ms ua="Garmin Connect Mobile?"');
    expect(requestLogLine('GET', '/api/home', 401, null, 1, null)).toContain('401 - 1ms ua="-"');
  });
});
