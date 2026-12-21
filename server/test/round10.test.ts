import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import sharp from 'sharp';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { createApp, type CreatedApp } from '../src/app.js';
import { BYTE_BUDGETS, enforceTripBudget, jsonByteLength } from '../src/budget.js';
import { haversineMeters } from '../src/geo.js';
import { _clearStopCoordCache, resolveStopCoords } from '../src/nav.js';
import { geocodeUK } from '../src/providers/geocode.js';
import { planGoogleRoutes } from '../src/providers/google.js';
import { renderTripMapTile } from '../src/tiles.js';
import { decodeDeltaPoly, encodeDeltaPoly, makeTurn } from '../src/turns.js';
import type { Coord, PlanResponse, StoredTrip, TripResponse, WalkTurn } from '../src/types.js';
import { encodeMvt } from './mvt-encode.js';

// All places here are public landmarks or made-up grids.
const LONDON: Coord = [51.5152, -0.1419];
const dirs: string[] = [];
const apps: CreatedApp[] = [];

const urlOf = (input: Parameters<typeof fetch>[0]): string =>
  typeof input === 'string' ? input : input instanceof URL ? input.toString() : input.url;

async function tempDir(): Promise<string> {
  const d = await fs.mkdtemp(path.join(os.tmpdir(), 'uknav-r10-'));
  dirs.push(d);
  return d;
}

async function setup(fetchImpl: typeof fetch): Promise<CreatedApp> {
  const created = createApp({
    config: {
      dataDir: await tempDir(),
      watchApiToken: '',
      tflAppKey: '',
      googleMapsApiKey: '',
      publicBaseUrl: 'https://uknav.example.ts.net',
      upstashRedisRestUrl: '',
      upstashRedisRestToken: '',
    },
    fetchImpl,
  });
  apps.push(created);
  return created;
}

beforeEach(() => _clearStopCoordCache());
afterEach(async () => {
  vi.useRealTimers();
  while (apps.length) apps.pop()!.store.close();
  while (dirs.length) await fs.rm(dirs.pop()!, { recursive: true, force: true });
});

const json = (r: Response) => r.json() as Promise<any>;
const post = (app: CreatedApp['app'], url: string, body: string) =>
  app.request(url, { method: 'POST', headers: { 'Content-Type': 'application/json' }, body });

/** A staircase walk: `n` blocks of ~100 m with a real turn at every corner. */
function staircase(n: number): { coords: Array<[number, number]>; steps: unknown[] } {
  const coords: Array<[number, number]> = [];
  let lat = 51.5;
  let lon = -0.12;
  for (let i = 0; i <= n; i++) {
    coords.push([Number(lon.toFixed(5)), Number(lat.toFixed(5))]);
    if (i % 2 === 0) lat += 0.0009;
    else lon += 0.00145;
  }
  const steps = coords.map((location, i) => ({
    distance: i === n ? 0 : 100,
    name: `Road ${i}`,
    maneuver: {
      type: i === 0 ? 'depart' : i === n ? 'arrive' : 'turn',
      modifier: i % 2 ? 'right' : 'left',
      location,
    },
  }));
  return { coords, steps };
}

function osrm(n: number): Response {
  const { coords, steps } = staircase(n);
  return Response.json({
    code: 'Ok',
    routes: [{ duration: n * 75, distance: n * 100, geometry: { type: 'LineString', coordinates: coords }, legs: [{ steps }] }],
  });
}

const osrmOnly =
  (n: number): typeof fetch =>
  async (input) =>
    urlOf(input).includes('/routed-foot/') ? osrm(n) : new Response('no', { status: 404 });

describe('long walks', () => {
  it('keeps every turn of a 30-turn walk, within 8 KB', async () => {
    const { app } = await setup(osrmOnly(30));
    const plan = (await json(await app.request('/api/plan?from=53.48,-2.24&to=53.49,-2.23&mode=walk'))) as PlanResponse;
    const res = await app.request(`/api/trip/${plan.opts[0]!.id}?np=160`);
    const text = await res.text();
    expect(Buffer.byteLength(text)).toBeLessThanOrEqual(BYTE_BUDGETS.trip);
    const turns = (JSON.parse(text) as TripResponse).legs[0]!.turns;
    expect(turns).toHaveLength(31);
    expect(turns.at(-1)![4]).toBe('arr');
  });

  // The straight-back route and one that carries on the way he walks, `extra` metres longer.
  const twoWays = (extra: number, seen: string[], best = 500): typeof fetch => async (input) => {
    const url = urlOf(input);
    seen.push(url);
    const body = (await osrm(4).json()) as any;
    body.routes[0].distance = url.includes('&bearings=') ? best + extra : best;
    return new Response(JSON.stringify(body));
  };

  it('carries on the way he is walking when that is hardly longer', async () => {
    const seen: string[] = [];
    const { app } = await setup(twoWays(100, seen));
    const r = await json(await app.request('/api/reroute?from=51.5,-0.12&to=51.52,-0.1&hdg=-10'));
    expect(r.dist).toBe(600);
    expect(seen.some((u) => u.includes('&bearings=350,60;'))).toBe(true);
  });

  it('turns back when the destination is close behind, not round the block', async () => {
    const { app } = await setup(twoWays(110, [], 40));
    expect((await json(await app.request('/api/reroute?from=51.5,-0.12&to=51.52,-0.1&hdg=90'))).dist).toBe(40);
  });

  it('turns him round when carrying on is a long way round, or when he stands still', async () => {
    const seen: string[] = [];
    const { app } = await setup(twoWays(400, seen));
    expect((await json(await app.request('/api/reroute?from=51.5,-0.12&to=51.52,-0.1&hdg=90'))).dist).toBe(500);
    seen.length = 0;
    expect((await json(await app.request('/api/reroute?from=51.5,-0.12&to=51.52,-0.1&hdg=x'))).dist).toBe(500);
    expect(seen).toHaveLength(1);
  });

  it('keeps every turn of a 25-turn reroute', async () => {
    const { app } = await setup(osrmOnly(25));
    const r = await json(await app.request('/api/reroute?from=51.5,-0.12&to=51.52,-0.1&np=160'));
    expect(r.turns).toHaveLength(26);
    expect(jsonByteLength(r)).toBeLessThanOrEqual(BYTE_BUDGETS.reroute);
  });

  it('sends the route shape the watch asks for, and 70 points to builds that do not ask', async () => {
    const { app } = await setup(osrmOnly(120));
    const plan = (await json(await app.request('/api/plan?from=53.48,-2.24&to=53.49,-2.23&mode=walk'))) as PlanResponse;
    const points = async (q: string) =>
      decodeDeltaPoly(((await json(await app.request(`/api/trip/${plan.opts[0]!.id}${q}`))) as TripResponse).legs[0]!.p!);
    const old = await points('');
    expect(old.length).toBeLessThanOrEqual(70);
    const now = await points('?np=160');
    expect(now.length).toBeGreaterThan(100);
    // Every real corner is on the line, so following the road never looks off route.
    for (const [lon, lat] of staircase(120).coords) {
      expect(Math.min(...now.map((p) => haversineMeters(p, [lat, lon])))).toBeLessThan(2);
    }
  });

  it('gives up stop names and geometry before it gives up turns', () => {
    const turns: WalkTurn[] = Array.from({ length: 24 }, (_, i) =>
      makeTurn(51.5 + i * 0.001, -0.1, 'turn', i % 2 ? 'l' : 'r', `Long Street Name ${i}`, 120),
    );
    const poly = Array.from({ length: 150 }, (_, i): Coord => [51.5 + i * 0.0003, -0.1 + (i % 2) * 0.0004]);
    const base = { ln: 'Walk', c: '8E9AAF', mins: 10, dist: 900, from: 'A', to: 'B', dep: '10:00', arr: '10:10', dir: '', plat: '' };
    const trip: TripResponse = {
      id: 'trp_x', from: 'A', to: 'B', mins: 40, eta: '10:40', dep: '10:00', disr: null,
      legs: [
        { ...base, m: 'walk', stops: [], turns, p: encodeDeltaPoly(poly) },
        { ...base, m: 'bus', stops: Array.from({ length: 30 }, (_, i) => `Bus Stop Number ${i}`), turns: [], p: encodeDeltaPoly(poly.slice(0, 24)) },
        { ...base, m: 'walk', stops: [], turns, p: encodeDeltaPoly(poly) },
      ],
      poly: poly.slice(0, 48),
      tiles: [],
    };
    const out = enforceTripBudget(trip);
    expect(jsonByteLength(out)).toBeLessThanOrEqual(BYTE_BUDGETS.trip);
    expect(out.legs[0]!.turns).toHaveLength(24);
    expect(out.legs[2]!.turns).toHaveLength(24);
  });
});

describe('when an outside service is down', () => {
  const down: typeof fetch = async () => new Response('busy', { status: 503 });

  it('nearby says so instead of "no stops"', async () => {
    const { app } = await setup(down);
    const res = await app.request('/api/nearby?lat=51.5152&lon=-0.1419');
    expect(res.status).toBe(503);
    expect(await json(res)).toEqual({ err: 'upstream' });
  });

  it('plan and queue answer 503, not "no route"', async () => {
    const { app } = await setup(down);
    const res = await app.request('/api/plan?from=51.5152,-0.1419&to=51.5308,-0.1238');
    expect(res.status).toBe(503);
    expect(await json(res)).toEqual({ err: 'upstream' });
    const q = await post(app, '/api/queue', JSON.stringify({ from: '51.5152,-0.1419', to: '51.5308,-0.1238' }));
    expect(q.status).toBe(503);
  });

  it('a place search that nobody answered is not "place not found"', async () => {
    const { app } = await setup(down);
    const res = await app.request('/api/plan?from=51.5152,-0.1419&to=Somewhere');
    expect(res.status).toBe(503);
  });
});

describe('public transport requests', () => {
  it('never turns a cross-country trip into a walk', async () => {
    const { app } = await setup(osrmOnly(10));
    const far = await app.request('/api/plan?from=53.4808,-2.2426&to=53.7965,-1.5478&mode=transit');
    expect(far.status).toBe(404);
    const short = await app.request('/api/plan?from=53.4808,-2.2426&to=53.49,-2.23&mode=transit');
    expect(short.status).toBe(200);
  });
});

describe('public transport planner down', () => {
  it('a walk given instead says why', async () => {
    const down = (walkOnly: boolean): typeof fetch => async (input, init) =>
      urlOf(input).includes('/JourneyResults/') ? new Response('', { status: walkOnly ? 404 : 503 }) : osrmOnly(10)(input, init);
    const ask = async (app: CreatedApp['app'], mode: string) => {
      const plan = await json(await app.request(`/api/plan?from=51.5308,-0.1238&to=51.511,-0.1175&mode=${mode}`));
      return [plan.opts[0].disr, (await json(await app.request(`/api/trip/${plan.opts[0].id}`))).disr];
    };
    const { app } = await setup(down(false));
    expect(await ask(app, 'transit')).toEqual([true, expect.stringContaining('trains and buses')]);
    expect(await ask(app, 'walk')).toEqual([false, null]);
  });
});

describe('bad request bodies', () => {
  it('answers 400 JSON, never a crash', async () => {
    const { app } = await setup(osrmOnly(4));
    for (const url of ['/api/queue', '/api/favourites', '/api/places/home']) {
      for (const body of ['null', '[]', '7', '{', '{"from":1,"to":2,"tripId":0,"n":5,"q":{}}']) {
        const res = await post(app, url, body);
        expect([400, 404], `${url} ${body}`).toContain(res.status);
        expect(typeof (await json(res)).err).toBe('string');
      }
    }
    expect((await post(app, '/api/queue', '{"tripId":7}')).status).toBe(404);
  });

  it('refuses a Home that is not on Earth', async () => {
    const { app } = await setup(osrmOnly(4));
    const res = await post(app, '/api/places/home', '{"n":"x","q":"x","lat":951.5,"lon":-0.1}');
    expect(res.status).toBe(400);
    expect((await json(await app.request('/api/places'))).home).toBeNull();
  });
});

function tripWithStops(n: number): StoredTrip {
  const ids = Array.from({ length: n }, (_, i) => `STOP${i}`);
  return {
    trip: { id: 't', from: 'A', to: 'B', mins: 1, eta: '', dep: '', disr: null, poly: [], legs: [] },
    legGeos: [{ m: 'bus', c: '', poly: [], fromName: '', toName: '', stopIds: ids }],
    tileTargets: [],
    summary: '',
  };
}

const stopAnswer = (url: string) =>
  Response.json(
    decodeURIComponent(new URL(url).pathname.split('/').pop()!).split(',').map((id, i) => ({ id, lat: 51.5 + i / 1000, lon: -0.1 })),
  );

describe('stop coordinates', () => {
  it('tries again after a failure instead of remembering it', async () => {
    const trip = tripWithStops(3);
    expect(await resolveStopCoords(trip, '', async () => new Response('', { status: 500 }))).toBe(false);
    expect(trip.legGeos[0]!.stopCoords).toBeUndefined();
    expect(await resolveStopCoords(trip, '', async (u) => stopAnswer(urlOf(u)))).toBe(true);
    expect(trip.legGeos[0]!.stopCoords).toHaveLength(3);
  });

  it('asks for all batches at once and never holds the trip up for long', async () => {
    let running = 0;
    let most = 0;
    const slow: typeof fetch = async (u) => {
      most = Math.max(most, ++running);
      await new Promise((r) => setTimeout(r, 60));
      running--;
      return stopAnswer(urlOf(u));
    };
    const trip = tripWithStops(45);
    const t0 = Date.now();
    expect(await resolveStopCoords(trip, '', slow, 20)).toBe(false);
    expect(Date.now() - t0).toBeLessThan(55);
    expect(most).toBe(3);
    expect(await resolveStopCoords(trip, '', slow)).toBe(true); // joins the running batches
    expect(most).toBe(3);
  });
});

describe('a trip sent from the phone and opened later', () => {
  function tflFetch(state: { dep: string }): typeof fetch {
    return async (input) => {
      const url = urlOf(input);
      if (url.includes('/StopPoint/')) return stopAnswer(url);
      if (!url.includes('/JourneyResults/')) return new Response('', { status: 404 });
      return Response.json({
        journeys: [
          {
            startDateTime: `2026-11-30T${state.dep}:00`,
            arrivalDateTime: '2026-11-30T23:00:00',
            duration: 20,
            legs: [
              {
                duration: 20,
                departureTime: `2026-11-30T${state.dep}:00`,
                arrivalTime: '2026-11-30T23:00:00',
                mode: { id: 'tube' },
                departurePoint: { commonName: 'Oxford Circus Underground Station', lat: 51.51522, lon: -0.14185 },
                arrivalPoint: { commonName: 'Victoria Underground Station', lat: 51.4965, lon: -0.1447 },
                routeOptions: [{ name: 'Victoria', directions: ['Brixton'] }],
                path: { lineString: '[[51.51522,-0.14185],[51.4965,-0.1447]]' },
              },
            ],
          },
        ],
      });
    };
  }

  it('gets new times with ?fresh=1, and keeps the old ones for builds that do not ask', async () => {
    vi.useFakeTimers({ toFake: ['Date'] });
    const state = { dep: '14:00' };
    const { app } = await setup(tflFetch(state));
    const q = await json(await post(app, '/api/queue', '{"from":"51.5152,-0.1419","to":"51.4965,-0.1447"}'));
    const id = q.queued.id as string;
    state.dep = '15:30';

    // Opened straight away: no second search.
    expect((await json(await app.request(`/api/trip/${id}?fresh=1`))).dep).toBe('14:00');

    vi.setSystemTime(Date.now() + 20 * 60 * 1000);
    expect((await json(await app.request(`/api/trip/${id}`))).dep).toBe('14:00');
    const fresh = await json(await app.request(`/api/trip/${id}?fresh=1`));
    expect(fresh.dep).toBe('15:30');
    expect(fresh.id).not.toBe(id);
    expect((await json(await app.request('/api/home'))).queued.id).toBe(fresh.id);
  });
});

describe('the end of the trip', () => {
  it('is called what the user calls it, not the nearest postal address', async () => {
    const walk = (from: string, to: string) => ({
      duration: 7, distance: 600, mode: { id: 'walking' }, instruction: { summary: `Walk to ${to}`, steps: [] },
      departurePoint: { commonName: from, lat: 51.5117, lon: -0.124 },
      arrivalPoint: { commonName: to, lat: 51.511, lon: -0.1175 },
      path: { lineString: '[[51.5117,-0.124],[51.511,-0.1175]]' },
    });
    const { app } = await setup(async (input) =>
      urlOf(input).includes('/JourneyResults/')
        ? Response.json({ journeys: [{ startDateTime: '2026-11-30T14:00:00', arrivalDateTime: '2026-11-30T14:07:00', duration: 14, legs: [walk('5 KING STREET', 'Covent Garden Underground Station'), walk('Covent Garden Underground Station', '152-172 STRAND')] }] })
        : new Response('', { status: 404 }));
    const open = async (q: string) => {
      const plan = await json(await app.request(`/api/plan?from=51.5117,-0.124&to=51.511,-0.1175&${q}`));
      return (await json(await app.request(`/api/trip/${plan.opts[0].id}`))).legs;
    };
    const named = await open('toName=Somerset%20House');
    expect(named[0].dir).toBe('Walk to Covent Garden');
    expect([named[0].to, named[1].to, named[1].dir]).toEqual(['Covent Garden', 'Somerset House', 'Walk to Somerset House']);
    // Coordinates alone are worse than an address.
    expect((await open('mode=walk'))[1].to).toBe('152-172 STRAND');
  });
});

describe('place search', () => {
  /** One shop at the centre of every tile, plus whatever stations and towns the test needs. */
  function placesFetch(shop: string, stations: string[], towns: Array<{ name: string; lat: string; lon: string }>): typeof fetch {
    return async (input) => {
      const url = urlOf(input);
      if (url === 'https://tiles.openfreemap.org/planet') return Response.json({ tiles: ['https://poi.openfreemap.org/{z}/{x}/{y}.pbf'] });
      if (url.startsWith('https://poi.openfreemap.org/')) {
        return new Response(
          encodeMvt([{ name: 'poi', features: [{ props: { class: 'shop', subclass: 'shop', name: shop }, lines: [[[2048, 2048], [2049, 2048]]] }] }]),
        );
      }
      if (url.includes('/StopPoint/Search/')) {
        return Response.json({ matches: stations.map((name) => ({ id: `HUB${name}`, name, lat: 51.513, lon: -0.089, modes: ['tube'] })) });
      }
      if (url.includes('nominatim')) {
        const bounded = new URL(url).searchParams.get('bounded') === '1';
        return Response.json(bounded ? [] : towns.map((t) => ({ ...t, category: 'place' })));
      }
      return new Response('', { status: 404 });
    };
  }
  // The tile cache is shared, so each case looks somewhere else.
  const spot = (i: number): Coord => [51.3 + i * 0.1, -0.1];

  it('a town beats a shop that only contains its name', async () => {
    const f = placesFetch('Leeds Building Society', [], [{ name: 'Leeds', lat: '53.7965', lon: '-1.5478' }]);
    expect((await geocodeUK('Leeds', f, { near: spot(0) }))!.lat).toBeCloseTo(53.7965, 3);
  });

  it('"Bank of England" is not Bank station', async () => {
    const f = placesFetch('Bank of England Museum', ['Bank Underground Station'], []);
    expect((await geocodeUK('Bank of England', f, { near: spot(1) }))!.label).toContain('Bank of England');
    expect((await geocodeUK('Bank tube', f, { near: spot(1) }))!.label).toBe('Bank');
  });

  it('a shop beats a station that merely starts with the same letters', async () => {
    const f = placesFetch('Lidl', ['Lidlington Rail Station'], []);
    expect((await geocodeUK('lidl', f, { near: spot(2) }))!.label).toContain('Lidl');
    expect((await geocodeUK('lidl', f, { near: spot(2) }))!.label).not.toContain('Lidlington');
  });
});

describe('Google public transport times', () => {
  it('shows when the train leaves and arrives, not now plus the travel time', async () => {
    const at = (min: number) => new Date(Date.now() + min * 60000);
    const hhmm = (d: Date) => new Intl.DateTimeFormat('en-GB', { hour: '2-digit', minute: '2-digit', timeZone: 'Europe/London' }).format(d);
    const dep = at(40);
    const arr = at(95);
    const f: typeof fetch = async () =>
      Response.json({
        routes: [
          {
            duration: '3900s',
            legs: [
              {
                steps: [
                  { distanceMeters: 400, staticDuration: '300s', travelMode: 'WALK', startLocation: { latLng: { latitude: 53.48, longitude: -2.24 } } },
                  {
                    distanceMeters: 60000,
                    staticDuration: '3300s',
                    travelMode: 'TRANSIT',
                    transitDetails: {
                      stopDetails: {
                        departureStop: { name: 'Manchester Piccadilly' },
                        arrivalStop: { name: 'Leeds' },
                        departureTime: dep.toISOString(),
                        arrivalTime: arr.toISOString(),
                      },
                      transitLine: { nameShort: 'TPE', vehicle: { type: 'HEAVY_RAIL' } },
                    },
                  },
                  { distanceMeters: 300, staticDuration: '300s', travelMode: 'WALK', startLocation: { latLng: { latitude: 53.79, longitude: -1.54 } } },
                ],
              },
            ],
          },
        ],
      });
    const [r] = await planGoogleRoutes([53.48, -2.24], 'A', [53.79, -1.54], 'B', 'transit', 'k', f);
    expect(r!.dep).toBe(hhmm(at(35)));
    expect(r!.eta).toBe(hhmm(at(100)));
    expect(r!.mins).toBe(65);
    expect(r!.legs[1]!.dep).toBe(hhmm(dep));
  });
});

describe('overview map image', () => {
  it('puts the base map exactly under the route', async () => {
    // Every base tile is white in its left half: the edge must land where the projection says.
    const half = await sharp({ create: { width: 256, height: 256, channels: 3, background: '#000' } })
      .composite([{ input: { create: { width: 128, height: 256, channels: 3, background: '#fff' } }, left: 0, top: 0 }])
      .png()
      .toBuffer();
    const pts: Coord[] = [LONDON, [51.5308, -0.1238]];
    const stored = { ...tripWithStops(0), legGeos: [], tileTargets: [{ id: 'ov', lbl: '', leg: -1, points: pts }] };
    const out = await renderTripMapTile(stored, 'ov', 454, 454, 64, {
      dataDir: await tempDir(),
      fetchImpl: async () => new Response(new Uint8Array(half), { headers: { 'Content-Type': 'image/png' } }),
    });
    const { data, info } = await sharp(out!.png).greyscale().raw().toBuffer({ resolveWithObject: true });
    const row = 227 * info.width * info.channels;
    const edges: number[] = [];
    for (let x = 20; x < 430; x++) {
      if (Math.abs(data[row + x * info.channels]! - data[row + (x - 1) * info.channels]!) > 20) edges.push(x);
    }
    const { computeTileViewport } = await import('../src/geo.js');
    const { originX } = computeTileViewport(pts, 454, 454);
    expect(edges.length).toBeGreaterThan(1);
    for (const x of edges) expect(((originX + x) % 128 + 128) % 128).toBe(0);
  });
});
