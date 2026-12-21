import fsp from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { afterEach, beforeEach, describe, expect, it } from 'vitest';
import { createApp, type CreatedApp } from '../src/app.js';
import { BYTE_BUDGETS, enforceTripBudget, jsonByteLength } from '../src/budget.js';
import { getLineColor } from '../src/colors.js';
import { _resetCorridorCaches, cellFromSource, corridorPage, encodeCellLines } from '../src/corridor.js';
import { readMvtLayer } from '../src/mvt.js';
import { _clearStopCoordCache, resolveStopCoords, stopCoordsFor } from '../src/nav.js';
import { planGoogleRoutes } from '../src/providers/google.js';
import { planOsrmRoute } from '../src/providers/osrm.js';
import { formatHHMM } from '../src/providers/tfl.js';
import { decodeDeltaPoly, encodeDeltaPoly, makeTurn } from '../src/turns.js';
import type { StoredTrip, TripResponse } from '../src/types.js';
import { gridTile } from './mvt-encode.js';

const cleanup: Array<{ dir: string; app?: CreatedApp }> = [];

afterEach(async () => {
  while (cleanup.length > 0) {
    const item = cleanup.pop()!;
    item.app?.store.close();
    await fsp.rm(item.dir, { recursive: true, force: true });
  }
});

describe('BST/GMT timezone formatting (formatHHMM)', () => {
  it('formats UTC timestamps and Dates in Europe/London (BST +01:00 in summer, GMT in winter)', () => {
    // 15 July is BST (UTC+1): 13:30Z -> 14:30 London time
    expect(formatHHMM('2026-07-15T13:30:00Z')).toBe('14:30');
    expect(formatHHMM(undefined, new Date('2026-07-15T13:30:00Z'))).toBe('14:30');
    // Midnight rollover in BST: 23:15Z -> 00:15 London time (not 24:15)
    expect(formatHHMM('2026-07-15T23:15:00Z')).toBe('00:15');
    // 15 January is GMT (UTC+0): 13:30Z -> 13:30 London time
    expect(formatHHMM('2026-01-15T13:30:00Z')).toBe('13:30');
  });

  it('preserves naive UK local ISO strings from TfL verbatim in both summer and winter', () => {
    expect(formatHHMM('2026-07-15T14:30:00')).toBe('14:30');
    expect(formatHHMM('2026-01-15T09:05:00')).toBe('09:05');
  });
});

describe('enforceTripBudget and stopCoordsFor alignment', () => {
  it('keeps leg.sp aligned 1:1 with leg.stops when Step 1 trims stops, and drops sp in Step 4', () => {
    const stops = Array.from({ length: 14 }, (_, i) => `Station Number ${i + 1} Underground`);
    const spCoords = Array.from({ length: 14 }, (_, i) => [51.5 + i * 0.002, -0.14 + i * 0.002] as [number, number]);
    const longPoly = Array.from({ length: 70 }, (_, i) => [51.5 + i * 0.0003, -0.1 + (i % 2) * 0.0004] as [number, number]);
    const turns = Array.from({ length: 12 }, (_, i) =>
      makeTurn(51.5 + i * 0.001, -0.1, 'turn', i % 2 ? 'l' : 'r', `Long Street Name ${i}`, 100),
    );
    const transitLeg = {
      m: 'tube' as const,
      ln: 'Victoria',
      c: '0098D4',
      mins: 22,
      dist: 8000,
      from: 'Start',
      to: 'End',
      dep: '10:00',
      arr: '10:22',
      dir: 'Walthamstow',
      plat: 'NB 1',
      stops,
      turns: [],
      sp: encodeDeltaPoly(spCoords, false),
    };
    const walkLeg = {
      m: 'walk' as const,
      ln: 'Walk',
      c: '8E9AAF',
      mins: 10,
      dist: 800,
      from: 'A',
      to: 'B',
      dep: '10:22',
      arr: '10:32',
      dir: 'Walk',
      plat: '',
      stops: [],
      turns,
      p: encodeDeltaPoly(longPoly),
    };
    const trip: TripResponse = {
      id: 'trp_sp',
      from: 'A',
      to: 'B',
      mins: 60,
      eta: '11:00',
      dep: '10:00',
      disr: null,
      legs: [walkLeg, transitLeg, { ...walkLeg }, { ...walkLeg }],
      poly: longPoly,
      tiles: [],
    };
    const out = enforceTripBudget(trip);
    expect(jsonByteLength(out)).toBeLessThanOrEqual(BYTE_BUDGETS.trip);
    const outTransit = out.legs[1]!;
    if (outTransit.sp) {
      const decoded = decodeDeltaPoly(outTransit.sp);
      expect(decoded.length).toBe(outTransit.stops.length);
      expect(decoded[decoded.length - 1]![0]).toBeCloseTo(spCoords[13]![0], 4);
    }
  });

  it('stopCoordsFor preserves consecutive duplicate stop coordinates and omits incomplete lists', () => {
    const baseStored = (stopCoords: Array<[number, number] | null>): StoredTrip => ({
      trip: {
        id: 'trp_dup',
        from: 'A',
        to: 'B',
        mins: 10,
        eta: '10:10',
        dep: '10:00',
        disr: null,
        legs: [
          {
            m: 'tube',
            ln: 'Victoria',
            c: '0098D4',
            mins: 10,
            dist: 2000,
            from: 'A',
            to: 'B',
            dep: '10:00',
            arr: '10:10',
            dir: 'B',
            plat: '',
            stops: ['S1', 'S2', 'S3'],
            turns: [],
          },
        ],
        poly: [[51.5, -0.1], [51.51, -0.1]],
      },
      legGeos: [
        {
          m: 'tube',
          c: '0098D4',
          poly: [[51.5, -0.1], [51.51, -0.1]],
          fromName: 'A',
          toName: 'B',
          stopCoords,
        },
      ],
      tileTargets: [],
      summary: 'Victoria',
    });

    const dup = stopCoordsFor(baseStored([[51.5, -0.1], [51.5, -0.1], [51.51, -0.1]]), 0);
    expect(decodeDeltaPoly(dup)).toHaveLength(3);

    const incomplete = stopCoordsFor(baseStored([[51.5, -0.1], null, [51.51, -0.1]]), 0);
    expect(incomplete).toEqual([]);
  });
});

describe('resolveStopCoords ID matching', () => {
  beforeEach(() => _clearStopCoordCache());

  it('does not shift coordinates onto wrong stops when TfL omits an unknown ID or returns a hub with children', async () => {
    const stored: StoredTrip = {
      trip: {
        id: 'trp_ids',
        from: 'A',
        to: 'B',
        mins: 10,
        eta: '10:10',
        dep: '10:00',
        disr: null,
        legs: [
          {
            m: 'tube',
            ln: 'Victoria',
            c: '0098D4',
            mins: 10,
            dist: 2000,
            from: 'A',
            to: 'B',
            dep: '10:00',
            arr: '10:10',
            dir: 'B',
            plat: '',
            stops: ['Missing', 'Euston', "King's Cross"],
            turns: [],
          },
        ],
        poly: [[51.5, -0.1], [51.53, -0.12]],
      },
      legGeos: [
        {
          m: 'tube',
          c: '0098D4',
          poly: [[51.5, -0.1], [51.53, -0.12]],
          fromName: 'A',
          toName: 'B',
          stopIds: ['BAD_ID', '940GZZLUEUS', '940GZZLUKSX'],
        },
      ],
      tileTargets: [],
      summary: 'Victoria',
    };

    const fetchImpl: typeof fetch = async () =>
      Response.json([
        { id: '940GZZLUEUS', naptanId: '940GZZLUEUS', lat: 51.5282, lon: -0.1337 },
        {
          id: 'HUBKGX',
          lat: 51.5308,
          lon: -0.1238,
          children: [{ id: '940GZZLUKSX', naptanId: '940GZZLUKSX', lat: 51.5316, lon: -0.1235 }],
        },
      ]);

    const changed = await resolveStopCoords(stored, '', fetchImpl);
    expect(changed).toBe(true);
    expect(stored.legGeos[0]!.stopCoords).toEqual([
      null,
      [51.5282, -0.1337],
      [51.5316, -0.1235],
    ]);
  });
});

describe('OSRM and Google provider fixes', () => {
  it('preserves the arrive turn on OSRM routes with more than 14 turns', async () => {
    const steps = Array.from({ length: 18 }, (_, i) => ({
      distance: 100,
      name: `Road ${i}`,
      maneuver: {
        type: i === 0 ? 'depart' : i === 17 ? 'arrive' : 'turn',
        modifier: i % 2 === 0 ? 'left' : 'right',
        location: [-0.14 + i * 0.001, 51.51 + i * 0.001] as [number, number],
      },
    }));
    const fetchImpl: typeof fetch = async () =>
      Response.json({
        code: 'Ok',
        routes: [
          {
            duration: 1200,
            distance: 1800,
            geometry: {
              type: 'LineString',
              coordinates: steps.map((s) => s.maneuver.location),
            },
            legs: [{ steps }],
          },
        ],
      });

    const routes = await planOsrmRoute([51.51, -0.14], 'Start', [51.527, -0.123], 'Finish', 'walk', fetchImpl);
    expect(routes).toHaveLength(1);
    const turns = routes[0]!.legs[0]!.turns;
    expect(turns).toHaveLength(18); // dropping turns left walkers without an instruction
    expect(turns[turns.length - 1]![4]).toBe('arr');
  });

  it('Google Routes sums walk step seconds accurately, sets intermediate walk destination, and appends arrival', async () => {
    const fetchImpl: typeof fetch = async () =>
      Response.json({
        routes: [
          {
            duration: '2400s',
            distanceMeters: 10000,
            legs: [
              {
                steps: [
                  // 6 short 25s walk steps = 150s = 3 min (previously summed to 6 min!)
                  ...Array.from({ length: 6 }, (_, i) => ({
                    distanceMeters: 40,
                    staticDuration: '25s',
                    travelMode: 'WALK',
                    polyline: { encodedPolyline: '_p~iF~ps|U_ulLnnqC' },
                    startLocation: { latLng: { latitude: 53.48 + i * 0.0003, longitude: -2.24 } },
                    navigationInstruction: { instructions: `Step ${i}`, maneuver: i === 0 ? 'DEPART' : 'TURN_LEFT' },
                  })),
                  {
                    distanceMeters: 9000,
                    staticDuration: '1800s',
                    travelMode: 'TRANSIT',
                    polyline: { encodedPolyline: '_p~iF~ps|U_ulLnnqC' },
                    transitDetails: {
                      headsign: 'Leeds',
                      stopDetails: {
                        departureStop: { name: 'Manchester Piccadilly' },
                        arrivalStop: { name: 'Leeds' },
                        departureTime: '2026-07-15T13:05:00Z',
                        arrivalTime: '2026-07-15T13:35:00Z',
                      },
                      transitLine: { name: 'Northern Rail', vehicle: { type: 'HEAVY_RAIL' } },
                    },
                  },
                ],
              },
            ],
          },
        ],
      });

    const routes = await planGoogleRoutes(
      [53.48, -2.24],
      'Current location',
      [53.79, -1.54],
      'Leeds Market',
      'transit',
      'fake-key',
      fetchImpl,
    );
    expect(routes).toHaveLength(1);
    const [walk, rail] = routes[0]!.legs;
    expect(walk!.mins).toBe(3);
    expect(walk!.to).toBe('Manchester Piccadilly');
    expect(walk!.turns[walk!.turns.length - 1]![4]).toBe('arr');
    // BST conversion on UTC Z timestamps: 13:05Z -> 14:05, 13:35Z -> 14:35
    expect(rail!.dep).toBe('14:05');
    expect(rail!.arr).toBe('14:35');
    // Northern Rail gets rail blue, not London Northern Line grey
    expect(rail!.c).toBe('60A5FA');
  });
});

describe('API edge cases, colors, MVT, and corridor budget', () => {
  it('clears expired queued trips from /api/home and handles non-numeric leg in /api/reroute', async () => {
    const dir = await fsp.mkdtemp(path.join(os.tmpdir(), 'uknav-bugfix-'));
    const mockFetch: typeof fetch = async (input) => {
      const url = typeof input === 'string' ? input : input instanceof URL ? input.toString() : input.url;
      if (url.startsWith('https://routing.openstreetmap.de/')) {
        return Response.json({
          code: 'Ok',
          routes: [
            {
              duration: 300,
              distance: 400,
              geometry: { type: 'LineString', coordinates: [[-0.14, 51.51], [-0.13, 51.515]] },
              legs: [
                {
                  steps: [
                    { distance: 400, name: 'Oxford St', maneuver: { type: 'depart', location: [-0.14, 51.51] } },
                    { distance: 0, name: '', maneuver: { type: 'arrive', location: [-0.13, 51.515] } },
                  ],
                },
              ],
            },
          ],
        });
      }
      return new Response('nope', { status: 404 });
    };
    const created = createApp({
      config: {
        dataDir: dir,
        watchApiToken: '',
        tflAppKey: '',
        googleMapsApiKey: '',
        publicBaseUrl: 'https://uknav.example.ts.net',
        upstashRedisRestUrl: '',
        upstashRedisRestToken: '',
      },
      fetchImpl: mockFetch,
    });
    cleanup.push({ dir, app: created });

    // Queue a trip ID that does not exist (simulating an expired trip)
    await created.store.setQueuedTrip({
      id: 'trp_expired',
      to: 'Old Trip',
      mins: 12,
      eta: '12:00',
      sum: 'Walk',
      at: 1700000000,
    });
    const homeRes = await created.app.request('/api/home');
    expect(homeRes.status).toBe(200);
    const home = (await homeRes.json()) as { queued: unknown };
    expect(home.queued).toBeNull();

    // Non-numeric leg param on /api/reroute does not produce NaN/null leg
    const rrRes = await created.app.request('/api/reroute?from=51.51,-0.14&to=51.515,-0.13&leg=abc');
    expect(rrRes.status).toBe(200);
    const rr = (await rrRes.json()) as { leg: number };
    expect(rr.leg).toBe(0);

    // POST /api/queue honors toName when destination is a coordinate (PWA favourite Go)
    const qRes = await created.app.request('/api/queue', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ from: '51.51,-0.14', to: '51.515,-0.13', toName: 'Home', mode: 'walk' }),
    });
    expect(qRes.status).toBe(200);
    const qJson = (await qRes.json()) as { queued: { to: string } };
    expect(qJson.queued.to).toBe('Home');
  });

  it('matches Northern Rail separately from London Northern line and avoids short-code false matches', () => {
    expect(getLineColor('Northern Rail', 'rail')).toBe('60A5FA');
    expect(getLineColor('Northern', 'tube')).toBe('9CA3AF');
    expect(getLineColor('EL', 'bus')).toBe('DC241F');
    expect(getLineColor('SE', 'bus')).toBe('DC241F');
  });

  it('corridorPage strictly respects maxBytes even with backslash-heavy encoded strings', async () => {
    _resetCorridorCaches();
    const dir = await fsp.mkdtemp(path.join(os.tmpdir(), 'uknav-cor-budget-'));
    cleanup.push({ dir });
    const fetchImpl: typeof fetch = async (input) => {
      const url = typeof input === 'string' ? input : input instanceof URL ? input.toString() : input.url;
      if (url === 'https://tiles.openfreemap.org/planet') {
        return Response.json({ tiles: ['https://tiles.test/v1/{z}/{x}/{y}.pbf'] });
      }
      return new Response(gridTile());
    };
    const want: Array<[number, number]> = Array.from({ length: 20 }, (_, i) => [65500 + i, 43700]);
    const page = await corridorPage(want, new Set(), { dataDir: dir, fetchImpl }, 600);
    expect(page.c.length).toBeGreaterThan(0);
    expect(Buffer.byteLength(JSON.stringify(page), 'utf8')).toBeLessThanOrEqual(600);
    // Sanity check backslash escaping awareness: delta = -15 -> zigzag 29 -> ASCII 92 (`\\`)
    expect(encodeCellLines([{ cls: 0, pts: [[15, 15], [0, 0]] }])).toContain('\\');
    expect(cellFromSource({ extent: 4096, lines: [], labels: [] }, 0, 0).e).toBe('');
    expect(readMvtLayer(new Uint8Array(), 'transportation', 2)).toBeNull();
  });
});
