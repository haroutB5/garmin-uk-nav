import { douglasPeucker } from './geo.js';
import { capTurns, decodeDeltaPoly, encodeDeltaPoly } from './turns.js';
import type {
  HomeResponse,
  NearbyResponse,
  PlanResponse,
  TripResponse,
  WalkTurn,
} from './types.js';

export const BYTE_BUDGETS = {
  home: 3 * 1024, // 3 KB
  plan: 4 * 1024, // 4 KB
  nearby: 6 * 1024, // 6 KB
  trip: 8 * 1024, // 8 KB
  mapTile: 35 * 1024, // 35 KB
  navTile: 25 * 1024, // 25 KB (heading-up Navigate map)
  reroute: 6 * 1024, // a new route: turns and geometry
  rerouteTotal: 13 * 1024, // the new route plus the streets sent with it
  corridorPage: 14 * 1024, // one /api/nav-corridor page
} as const;

export function jsonByteLength(data: unknown): number {
  return Buffer.byteLength(JSON.stringify(data), 'utf8');
}

function trunc(s: string, max: number): string {
  if (s.length <= max) return s;
  return `${s.slice(0, Math.max(1, max - 1))}…`;
}

export function enforceHomeBudget(res: HomeResponse): HomeResponse {
  const out: HomeResponse = {
    favs: res.favs.map((f) => ({
      ...f,
      n: trunc(f.n, 24),
      q: trunc(f.q, 32),
    })),
    queued: res.queued
      ? {
          ...res.queued,
          to: trunc(res.queued.to, 32),
          sum: trunc(res.queued.sum, 40),
        }
      : null,
    home: res.home ? { ...res.home, n: trunc(res.home.n, 24), q: trunc(res.home.q, 32) } : null,
    work: res.work ? { ...res.work, n: trunc(res.work.n, 24), q: trunc(res.work.q, 32) } : null,
  };

  while (jsonByteLength(out) > BYTE_BUDGETS.home && out.favs.length > 0) {
    out.favs.pop();
  }
  return out;
}

export function enforceNearbyBudget(res: NearbyResponse): NearbyResponse {
  const out: NearbyResponse = {
    stops: res.stops.slice(0, 6).map((s) => ({
      ...s,
      n: trunc(s.n, 32),
      deps: s.deps.slice(0, 3).map((d) => ({
        ...d,
        ln: trunc(d.ln, 20),
        dir: trunc(d.dir, 28),
        plat: trunc(d.plat, 12),
      })),
    })),
  };

  while (jsonByteLength(out) > BYTE_BUDGETS.nearby && out.stops.length > 1) {
    out.stops.pop();
  }
  return out;
}

export function enforcePlanBudget(res: PlanResponse): PlanResponse {
  const out: PlanResponse = {
    ...(res.from ? { from: trunc(res.from, 40) } : {}),
    to: trunc(res.to, 40),
    opts: res.opts.slice(0, 3).map((o) => ({
      ...o,
      legs: o.legs.slice(0, 6).map((l) => ({
        ...l,
        ln: trunc(l.ln, 20),
      })),
    })),
  };

  while (jsonByteLength(out) > BYTE_BUDGETS.plan && out.opts.length > 1) {
    out.opts.pop();
  }
  return out;
}

function thinEveryOther<T>(pts: T[]): T[] {
  if (pts.length <= 2) return pts;
  const next: T[] = [];
  for (let i = 0; i < pts.length; i += 2) next.push(pts[i]!);
  const last = pts[pts.length - 1]!;
  if (next[next.length - 1] !== last) next.push(last);
  return next;
}

/** Short wording for a tight payload: the street is in its own field anyway. */
function shortTurnText(t: WalkTurn): WalkTurn {
  if (t.length <= 4 || !t[6]) return t;
  return [t[0], t[1], t[2].replace(/ onto .*$/, ''), t[3], t[4], t[5], t[6]];
}

/**
 * Fits a trip into 8 KB by dropping what the walker misses least, in order:
 * overview detail, the train's shape, spare map descriptors, long wording, some
 * walking geometry, stop names, and only then turn instructions.
 */
export function enforceTripBudget(res: TripResponse): TripResponse {
  const out: TripResponse = {
    ...res,
    from: trunc(res.from, 36),
    to: trunc(res.to, 36),
    disr: res.disr ? trunc(res.disr, 96) : null,
    legs: res.legs.map((l) => ({
      ...l,
      ln: trunc(l.ln, 22),
      from: trunc(l.from, 30),
      to: trunc(l.to, 30),
      dir: trunc(l.dir, 36),
      plat: trunc(l.plat, 16),
      stops: l.stops.map((s) => trunc(s, 26)),
      turns: l.turns.map((t) =>
        t.length > 4
          ? [t[0], t[1], trunc(t[2], 34), t[3], t[4], t[5], trunc(t[6] ?? '', 24)]
          : [t[0], t[1], trunc(t[2], 34), t[3]],
      ),
      ...(l.p ? { p: [...l.p] } : {}),
      ...(l.sp ? { sp: [...l.sp] } : {}),
    })),
    poly: [...res.poly],
    tiles: res.tiles.slice(0, 5),
  };

  const fits = () => jsonByteLength(out) <= BYTE_BUDGETS.trip;
  if (fits()) return out;

  // 1: intermediate stops, max 8 per leg (keeping the stop to get off at).
  // `sp` stays aligned 1:1 with `stops` so the watch's GPS stop count stays valid.
  for (const leg of out.legs) {
    if (leg.stops.length > 8) {
      const origLen = leg.stops.length;
      leg.stops = [...leg.stops.slice(0, 7), leg.stops[origLen - 1]!];
      if (leg.sp) {
        const spPts = decodeDeltaPoly(leg.sp);
        if (spPts.length === origLen) {
          leg.sp = encodeDeltaPoly([...spPts.slice(0, 7), spPts[origLen - 1]!], false);
        } else {
          delete leg.sp;
        }
      }
    }
  }
  if (fits()) return out;

  // 2: the overview line (Navigate uses each leg's own geometry)
  while (!fits() && out.poly.length > 12) out.poly = thinEveryOther(out.poly);
  if (fits()) return out;

  // 3: transit legs only need their stops on the watch
  for (const leg of out.legs) {
    if (leg.m !== 'walk' && leg.m !== 'cycle' && leg.p) delete leg.p;
  }
  if (fits()) return out;

  // 4: saved-map descriptors past the overview and the first two legs
  while (!fits() && out.tiles.length > 3) out.tiles.pop();
  if (fits()) return out;

  // 5: shorter wording
  for (const leg of out.legs) leg.turns = leg.turns.map(shortTurnText);
  if (fits()) return out;

  // 6: walking geometry, spending the points where the line bends (never below 16 a leg)
  for (const maxPts of [100, 70, 48, 32, 24, 16]) {
    for (const leg of out.legs) {
      if (!leg.p || leg.p.length <= maxPts * 2) continue;
      leg.p = encodeDeltaPoly(douglasPeucker(decodeDeltaPoly(leg.p), 5, maxPts));
    }
    if (fits()) return out;
  }

  // 7: the remaining descriptors, then stop names
  while (!fits() && out.tiles.length > 1) out.tiles.pop();
  if (fits()) return out;
  for (const leg of out.legs) {
    if (leg.stops.length > 2) {
      leg.stops = [leg.stops[leg.stops.length - 1]!];
      if (leg.sp) delete leg.sp;
    }
  }
  if (fits()) return out;

  // 8: turns last, least useful first (turns.ts capTurns)
  for (const maxTurns of [30, 24, 18, 14, 10, 6, 2]) {
    for (const leg of out.legs) leg.turns = capTurns(leg.turns, maxTurns);
    if (fits()) return out;
  }
  return out;
}

/**
 * Fits a reroute into its byte budget: thinner geometry first, instructions last.
 */
export function enforceRerouteBudget<T extends { turns: WalkTurn[]; p: number[] }>(res: T): T {
  const fits = () => jsonByteLength(res) <= BYTE_BUDGETS.reroute;
  if (fits()) return res;
  res.turns = res.turns.map(shortTurnText);
  for (const maxPts of [100, 70, 48, 32]) {
    if (fits()) return res;
    if (res.p.length > maxPts * 2) res.p = encodeDeltaPoly(douglasPeucker(decodeDeltaPoly(res.p), 5, maxPts));
  }
  for (const maxTurns of [30, 24, 18, 14, 10, 6]) {
    if (fits()) return res;
    res.turns = capTurns(res.turns, maxTurns);
  }
  return res;
}
