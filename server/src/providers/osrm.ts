import { getLineColor } from '../colors.js';
import { isRetryableStatus, UpstreamError } from '../errors.js';
import { douglasPeucker, round5, STORED_WALK_PTS } from '../geo.js';
import type { Coord, PlanMode, TransitMode, WalkTurn } from '../types.js';
import { capTurns, collapseStraight, makeTurn, osrmMod, osrmType, withArrival } from '../turns.js';
import { formatHHMM, type PlannedRouteCandidate } from './tfl.js';

interface OsrmResponse {
  code?: string;
  routes?: Array<{
    duration?: number;
    distance?: number;
    geometry?: {
      type?: string;
      coordinates?: Array<[number, number]>;
    };
    legs?: Array<{
      steps?: Array<{
        distance?: number;
        name?: string;
        maneuver?: {
          type?: string;
          modifier?: string;
          location?: [number, number];
          exit?: number;
        };
      }>;
    }>;
  }>;
}

/**
 * Walking and cycling routes. The public router.project-osrm.org demo only has
 * the car profile (it ignores "foot" in the URL and returns driving routes), so
 * foot and bike go to the FOSSGIS OSRM servers, which run real foot/bike
 * profiles. Override with OSRM_FOOT_URL / OSRM_BIKE_URL (base up to /route/v1/<profile>).
 */
export function osrmBaseUrl(mode: PlanMode): string {
  if (mode === 'cycle') {
    return process.env.OSRM_BIKE_URL?.trim() || 'https://routing.openstreetmap.de/routed-bike/route/v1/driving';
  }
  return process.env.OSRM_FOOT_URL?.trim() || 'https://routing.openstreetmap.de/routed-foot/route/v1/driving';
}

export interface OsrmPath {
  sec: number;
  dist: number;
  /** Full-resolution path (rounded to 1e-5) */
  raw: Coord[];
  turns: WalkTurn[];
}

export async function routeOsrmPath(
  fromCoord: Coord,
  toCoord: Coord,
  mode: PlanMode,
  toLabel: string,
  fetchImpl: typeof fetch = fetch,
  /** Set off within 60° of this direction (degrees from north). */
  heading?: number,
): Promise<OsrmPath | null> {
  const bearings = heading === undefined ? '' : `&bearings=${heading},60;`;
  const url = `${osrmBaseUrl(mode)}/${round5(fromCoord[1])},${round5(fromCoord[0])};${round5(toCoord[1])},${round5(toCoord[0])}?overview=full&geometries=geojson&steps=true${bearings}`;
  let data: OsrmResponse;
  try {
    const res = await fetchImpl(url, {
      headers: { 'User-Agent': 'garmin-uk-nav/0.5.0 (https://github.com/haroutB5/garmin-uk-nav)' },
      signal: AbortSignal.timeout(8000),
    });
    if (isRetryableStatus(res.status)) throw new UpstreamError('OSRM');
    if (!res.ok) return null;
    data = (await res.json()) as OsrmResponse;
  } catch {
    throw new UpstreamError('OSRM');
  }
  const route = data.routes?.[0];
  if (!route) return null;

  const raw: Coord[] = (route.geometry?.coordinates ?? []).map(([lon, lat]) => [round5(lat), round5(lon)]);
  const rawTurns: WalkTurn[] = (route.legs?.[0]?.steps ?? [])
    .filter((s) => Array.isArray(s.maneuver?.location) && s.maneuver!.location!.length >= 2)
    .map((s) => {
      const [lon, lat] = s.maneuver!.location!;
      const typ = osrmType(s.maneuver?.type);
      return makeTurn(
        lat,
        lon,
        typ,
        typ === 'arr' || typ === 'dep' ? '' : osrmMod(s.maneuver?.modifier),
        typ === 'arr' ? toLabel : (s.name ?? ''),
        s.distance ?? 0,
        s.maneuver?.exit,
      );
    });
  const turns = capTurns(collapseStraight(rawTurns));
  return {
    sec: Math.max(60, Math.round(route.duration ?? 60)),
    dist: Math.max(0, Math.round(route.distance ?? 0)),
    raw,
    turns,
  };
}

export async function planOsrmRoute(
  fromCoord: Coord,
  fromLabel: string,
  toCoord: Coord,
  toLabel: string,
  mode: PlanMode,
  fetchImpl: typeof fetch = fetch,
): Promise<PlannedRouteCandidate[]> {
  const path = await routeOsrmPath(fromCoord, toCoord, mode, toLabel, fetchImpl);
  if (!path) return [];

  const { sec, dist, turns } = path;
  const mins = Math.max(1, Math.round(sec / 60));
  const now = new Date();
  const eta = new Date(now.getTime() + sec * 1000);

  const m: TransitMode = mode === 'cycle' ? 'cycle' : 'walk';
  const ln = m === 'cycle' ? 'Cycle' : 'Walk';
  const c = getLineColor(ln, m);

  const poly = path.raw.length >= 2 ? douglasPeucker(path.raw, 4, STORED_WALK_PTS) : [fromCoord, toCoord];
  const finalTurns = withArrival(turns, poly[poly.length - 1] ?? toCoord, toLabel);

  return [
    {
      from: fromLabel,
      to: toLabel,
      mins,
      dep: formatHHMM(undefined, now),
      eta: formatHHMM(undefined, eta),
      walkM: m === 'walk' ? dist : 0,
      disr: null,
      legs: [
        {
          m,
          ln,
          c,
          mins,
          dist,
          from: fromLabel,
          to: toLabel,
          dep: formatHHMM(undefined, now),
          arr: formatHHMM(undefined, eta),
          dir: finalTurns[0]?.[2] || `${ln} to ${toLabel}`,
          plat: '',
          stops: [],
          turns: finalTurns,
        },
      ],
      legGeos: [
        {
          m,
          c,
          poly,
          start: poly[0] ?? fromCoord,
          end: poly[poly.length - 1] ?? toCoord,
          fromName: fromLabel,
          toName: toLabel,
        },
      ],
    },
  ];
}
