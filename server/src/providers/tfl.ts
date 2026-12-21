import { getLineColor, mapTflMode } from '../colors.js';
import { isRetryableStatus, UpstreamError } from '../errors.js';
import { douglasPeucker, parseLatLon, round5, STORED_WALK_PTS } from '../geo.js';
import { capTurns, collapseStraight, makeTurn, tflMod, withArrival } from '../turns.js';
import type {
  Coord,
  Departure,
  NearbyStop,
  PlanMode,
  RoutePref,
  StoredLegGeo,
  TransitMode,
  TripLeg,
  WalkTurn,
} from '../types.js';

export interface PlannedRouteCandidate {
  from: string;
  to: string;
  mins: number;
  eta: string;
  dep: string;
  /** Parsed epoch ms (best-effort) for comparing exact arrival order across TfL strategies. */
  arrMs?: number;
  depMs?: number;
  /** Optional Citymapper-style highlight tag ("Fastest", "Direct", "Less walk"). */
  tag?: string;
  walkM: number;
  disr: string | null;
  legs: TripLeg[];
  legGeos: StoredLegGeo[];
}

export function cleanStopName(raw: string | undefined): string {
  if (!raw) return '';
  return raw
    .replace(/\s+Underground Station$/i, '')
    .replace(/\s+DLR Station$/i, '')
    .replace(/\s+Rail Station$/i, '')
    .replace(/\s+Overground Station$/i, '')
    .replace(/\s+Tram Stop$/i, '')
    .replace(/\s+\(London\)$/i, '')
    .replace(/\s+/g, ' ')
    .trim();
}

export function compactPlatform(raw: string | undefined): string {
  if (!raw) return '';
  const s = raw.trim();
  const dirMatch = s.match(/\b(North|South|East|West)bound\b/i);
  const platMatch = s.match(/Platform\s+([A-Z0-9]+)/i);
  const stopMatch = s.match(/Stop\s+([A-Z0-9]+)/i);
  if (dirMatch && platMatch) {
    const dirChar = dirMatch[1]![0]!.toUpperCase();
    return `${dirChar}B ${platMatch[1]}`;
  }
  if (platMatch) return `P${platMatch[1]}`;
  if (stopMatch) return `Stop ${stopMatch[1]}`;
  if (dirMatch) return `${dirMatch[1]![0]!.toUpperCase()}B`;
  return s.slice(0, 12);
}

const LONDON_HHMM = new Intl.DateTimeFormat('en-GB', {
  timeZone: 'Europe/London',
  hour: '2-digit',
  minute: '2-digit',
  hour12: false,
});

function formatDateInLondon(d: Date): string {
  const parts = LONDON_HHMM.formatToParts(d);
  let hh = parts.find((p) => p.type === 'hour')?.value ?? '00';
  const mm = parts.find((p) => p.type === 'minute')?.value ?? '00';
  if (hh === '24') hh = '00';
  return `${hh.padStart(2, '0')}:${mm.padStart(2, '0')}`;
}

/**
 * Formats an ISO timestamp or Date as UK local `HH:MM` (Europe/London, handling GMT/BST).
 * TfL Journey Planner returns naive UK local ISO strings without an offset (e.g. "2026-07-15T14:30:00");
 * those are already UK local time, whereas offset-bearing strings (e.g. Google "...Z") and Date
 * objects are converted explicitly to Europe/London so UTC servers (Docker / Vercel) stay accurate in BST.
 */
export function formatHHMM(iso: string | undefined, fallbackDate = new Date()): string {
  if (iso) {
    const trimmed = iso.trim();
    const naive = trimmed.match(/^\d{4}-\d{2}-\d{2}T(\d{2}):(\d{2})(?::\d{2}(?:\.\d+)?)?$/);
    if (naive) {
      const h = Number.parseInt(naive[1]!, 10);
      const m = Number.parseInt(naive[2]!, 10);
      if (h >= 0 && h <= 23 && m >= 0 && m <= 59) {
        return `${naive[1]}:${naive[2]}`;
      }
    }
    const d = new Date(trimmed);
    if (!Number.isNaN(d.getTime())) {
      return formatDateInLondon(d);
    }
  }
  return formatDateInLondon(fallbackDate);
}

function appendTflKey(url: URL, appKey: string): void {
  if (appKey) {
    url.searchParams.set('app_key', appKey);
  }
}

interface TflStopPoint {
  naptanId?: string;
  id?: string;
  commonName?: string;
  distance?: number;
  modes?: string[];
  stopLetter?: string;
}

interface TflArrival {
  lineName?: string;
  lineId?: string;
  modeName?: string;
  destinationName?: string;
  towards?: string;
  timeToStation?: number;
  platformName?: string;
}

export async function getTflNearby(
  lat: number,
  lon: number,
  appKey: string,
  fetchImpl: typeof fetch = fetch,
): Promise<NearbyStop[]> {
  const url = new URL('https://api.tfl.gov.uk/StopPoint');
  url.searchParams.set('lat', String(round5(lat)));
  url.searchParams.set('lon', String(round5(lon)));
  url.searchParams.set('radius', '650');
  url.searchParams.set(
    'stopTypes',
    'NaptanMetroStation,NaptanRailStation,NaptanPublicBusCoachTram',
  );
  url.searchParams.set('modes', 'tube,elizabeth-line,overground,dlr,bus,tram,national-rail');
  url.searchParams.set('returnLines', 'true');
  appendTflKey(url, appKey);

  const res = await fetchImpl(url.toString(), { signal: AbortSignal.timeout(7000) });
  if (!res.ok) throw new UpstreamError('TfL');

  const data = (await res.json()) as { stopPoints?: TflStopPoint[] };
  const rawStops = (data.stopPoints ?? [])
    .filter((s) => Boolean(s.naptanId || s.id))
    .sort((a, b) => (a.distance ?? 9999) - (b.distance ?? 9999));

  // Deduplicate by cleaned name + primary mode so we get up to 6 distinct nearby stops
  const seen = new Set<string>();
  const picked: Array<{ id: string; name: string; mode: TransitMode; dist: number; stopLetter?: string }> = [];

  for (const s of rawStops) {
    const id = s.naptanId ?? s.id!;
    const mode = pickPrimaryMode(s.modes ?? []);
    const name = cleanStopName(s.commonName) || id;
    const key = `${name.toLowerCase()}:${mode}`;
    if (seen.has(key)) continue;
    seen.add(key);
    picked.push({
      id,
      name,
      mode,
      dist: Math.max(0, Math.round(s.distance ?? 0)),
      stopLetter: s.stopLetter,
    });
    if (picked.length >= 6) break;
  }

  // Fetch live arrivals concurrently
  const results = await Promise.all(
    picked.map(async (stop): Promise<NearbyStop> => {
      const arrUrl = new URL(
        `https://api.tfl.gov.uk/StopPoint/${encodeURIComponent(stop.id)}/Arrivals`,
      );
      appendTflKey(arrUrl, appKey);
      let deps: Departure[] = [];
      try {
        const arrRes = await fetchImpl(arrUrl.toString(), { signal: AbortSignal.timeout(5000) });
        if (arrRes.ok) {
          const arrivals = (await arrRes.json()) as TflArrival[];
          deps = arrivals
            .filter((a) => typeof a.timeToStation === 'number')
            .sort((a, b) => (a.timeToStation ?? 9999) - (b.timeToStation ?? 9999))
            .slice(0, 3)
            .map((a) => {
              const mode = mapTflMode(a.modeName ?? stop.mode);
              const ln = (a.lineName ?? a.lineId ?? mode).trim();
              return {
                ln,
                c: getLineColor(ln, mode),
                dir: cleanStopName(a.destinationName || a.towards || 'Service'),
                min: Math.max(0, Math.round((a.timeToStation ?? 0) / 60)),
                plat: compactPlatform(a.platformName || (stop.stopLetter ? `Stop ${stop.stopLetter}` : '')),
              };
            });
        }
      } catch {
        deps = [];
      }

      return {
        id: stop.id,
        n: stop.name,
        m: stop.mode,
        dist: stop.dist,
        deps,
      };
    }),
  );

  return results;
}

function pickPrimaryMode(modes: string[]): TransitMode {
  const priority = ['tube', 'elizabeth-line', 'overground', 'dlr', 'national-rail', 'tram', 'bus'];
  for (const p of priority) {
    if (modes.includes(p)) return mapTflMode(p);
  }
  return mapTflMode(modes[0]);
}

interface TflJourneyResponse {
  journeys?: Array<{
    startDateTime?: string;
    arrivalDateTime?: string;
    duration?: number;
    legs?: Array<{
      duration?: number;
      distance?: number;
      departureTime?: string;
      arrivalTime?: string;
      isDisrupted?: boolean;
      disruptions?: Array<{ description?: string; summary?: string }>;
      mode?: { id?: string; name?: string };
      departurePoint?: { commonName?: string; lat?: number; lon?: number; platformName?: string };
      arrivalPoint?: { commonName?: string; lat?: number; lon?: number };
      instruction?: {
        summary?: string;
        detailed?: string;
        steps?: Array<{
          description?: string;
          descriptionHeading?: string;
          latitude?: number;
          longitude?: number;
          distance?: number;
          turnDirection?: string;
          streetName?: string;
        }>;
      };
      routeOptions?: Array<{
        name?: string;
        directions?: string[];
        lineIdentifier?: { name?: string; id?: string };
      }>;
      path?: {
        lineString?: string;
        stopPoints?: Array<{ name?: string; id?: string }>;
      };
    }>;
  }>;
}

/** "Oxford Street for 120 metres" / "on to Regent Street, continue for 42 metres" -> street */
export function streetFromDescription(desc: string | undefined): string {
  if (!desc) return '';
  const d = desc.trim().replace(/^on to\s+/i, '');
  const m = d.match(/^(.*?)(?:,\s*continue)?\s+for\s+\d+\s*metres?/i);
  const street = (m ? m[1]! : '').trim();
  return street.length > 1 ? street : '';
}

function parseTflLineString(raw: string | undefined): Coord[] {
  if (!raw) return [];
  try {
    const parsed = JSON.parse(raw) as unknown;
    if (!Array.isArray(parsed)) return [];
    const pts: Coord[] = [];
    for (const pair of parsed) {
      if (
        Array.isArray(pair) &&
        pair.length >= 2 &&
        typeof pair[0] === 'number' &&
        typeof pair[1] === 'number'
      ) {
        pts.push([round5(pair[0]), round5(pair[1])]);
      }
    }
    return pts;
  } catch {
    return [];
  }
}

function parseTflIsoMs(iso: string | undefined): number | undefined {
  if (!iso) return undefined;
  const d = new Date(iso.trim());
  return Number.isNaN(d.getTime()) ? undefined : d.getTime();
}

function parseTflJourneys(
  journeys: NonNullable<TflJourneyResponse['journeys']>,
  fromLabel: string,
  toLabel: string,
): PlannedRouteCandidate[] {
  const candidates: PlannedRouteCandidate[] = [];

  for (const j of journeys) {
    const rawLegs = j.legs ?? [];
    if (rawLegs.length === 0) continue;

    let walkM = 0;
    let firstDisr: string | null = null;
    const legs: TripLeg[] = [];
    const legGeos: StoredLegGeo[] = [];

    for (const [i, rl] of rawLegs.entries()) {
      const m = mapTflMode(rl.mode?.id);
      const routeOpt = rl.routeOptions?.[0];
      const ln =
        m === 'walk'
          ? 'Walk'
          : m === 'cycle'
            ? 'Cycle'
            : (routeOpt?.name || routeOpt?.lineIdentifier?.name || rl.mode?.name || m).trim();
      const c = getLineColor(ln, m);
      const dist = Math.max(0, Math.round(rl.distance ?? 0));
      if (m === 'walk') walkM += dist;

      if (!firstDisr && (rl.isDisrupted || (rl.disruptions && rl.disruptions.length > 0))) {
        firstDisr =
          rl.disruptions?.[0]?.summary ||
          rl.disruptions?.[0]?.description ||
          'Service disruption';
      }

      const legFrom = cleanStopName(rl.departurePoint?.commonName) || fromLabel;
      // TfL calls the end of the last walk by the nearest postal address ("152-172 STRAND"),
      // which means nothing to someone who asked for "Somerset House".
      const namedEnd = i === rawLegs.length - 1 && (m === 'walk' || m === 'cycle') && !parseLatLon(toLabel);
      const legTo = (namedEnd ? toLabel : cleanStopName(rl.arrivalPoint?.commonName)) || toLabel;

      const rawPoly = parseTflLineString(rl.path?.lineString);
      const fallbackPts: Coord[] = [];
      if (
        typeof rl.departurePoint?.lat === 'number' &&
        typeof rl.departurePoint?.lon === 'number'
      ) {
        fallbackPts.push([round5(rl.departurePoint.lat), round5(rl.departurePoint.lon)]);
      }
      if (typeof rl.arrivalPoint?.lat === 'number' && typeof rl.arrivalPoint?.lon === 'number') {
        fallbackPts.push([round5(rl.arrivalPoint.lat), round5(rl.arrivalPoint.lon)]);
      }
      const onFoot = m === 'walk' || m === 'cycle';
      // Walking legs keep street-level detail for turn-by-turn; transit only needs the shape.
      const poly =
        rawPoly.length >= 2
          ? onFoot
            ? douglasPeucker(rawPoly, 4, STORED_WALK_PTS)
            : douglasPeucker(rawPoly, 15, 40)
          : fallbackPts;

      const stopPts = onFoot
        ? []
        : (rl.path?.stopPoints ?? []).filter((sp) => Boolean(cleanStopName(sp.name)));
      const stops = stopPts.map((sp) => cleanStopName(sp.name));
      const stopIds = stopPts.map((sp) => sp.id ?? '');

      const turns: WalkTurn[] = onFoot
        ? withArrival(
            capTurns(collapseStraight(
              (rl.instruction?.steps ?? [])
                .filter((st) => typeof st.latitude === 'number' && typeof st.longitude === 'number')
                .map((st, idx) => {
                  const heading = (st.descriptionHeading ?? '').toLowerCase();
                  const mod = tflMod(st.turnDirection);
                  const typ = idx === 0
                    ? 'dep'
                    : heading.includes('roundabout')
                      ? 'rb'
                      : mod === 's' || mod === ''
                        ? 'cont'
                        : 'turn';
                  const street = st.streetName || streetFromDescription(st.description);
                  return makeTurn(st.latitude!, st.longitude!, typ, typ === 'dep' ? '' : mod, street, st.distance ?? 0);
                }),
            )),
            poly[poly.length - 1] ?? fallbackPts[fallbackPts.length - 1],
            legTo,
          )
        : [];

      const dir =
        m === 'walk' || m === 'cycle'
          ? `${m === 'cycle' ? 'Cycle' : 'Walk'} to ${legTo}` // TfL's own sentence has the full station name, cut off on the watch
          : cleanStopName(routeOpt?.directions?.[0] || rl.instruction?.summary || legTo);

      legs.push({
        m,
        ln,
        c,
        mins: Math.max(1, Math.round(rl.duration ?? 1)),
        dist,
        from: legFrom,
        to: legTo,
        dep: formatHHMM(rl.departureTime),
        arr: formatHHMM(rl.arrivalTime),
        dir,
        plat: compactPlatform(rl.departurePoint?.platformName),
        stops,
        turns,
      });

      legGeos.push({
        m,
        c,
        poly,
        start: poly[0] ?? fallbackPts[0],
        end: poly[poly.length - 1] ?? fallbackPts[fallbackPts.length - 1],
        fromName: legFrom,
        toName: legTo,
        ...(stopIds.length > 0 ? { stopIds } : {}),
      });
    }

    candidates.push({
      from: fromLabel,
      to: toLabel,
      mins: Math.max(1, Math.round(j.duration ?? legs.reduce((a, b) => a + b.mins, 0))),
      dep: formatHHMM(j.startDateTime),
      eta: formatHHMM(j.arrivalDateTime),
      arrMs: parseTflIsoMs(j.arrivalDateTime),
      depMs: parseTflIsoMs(j.startDateTime),
      walkM,
      disr: firstDisr,
      legs,
      legGeos,
    });
  }

  return candidates;
}

function transitSignature(c: PlannedRouteCandidate): string {
  const tLegs = c.legs.filter((l) => l.m !== 'walk' && l.m !== 'cycle');
  if (tLegs.length === 0) return 'walk-only';
  return tLegs.map((l) => `${l.m}:${l.ln.toLowerCase()}`).join('|');
}

function transitLegCount(c: PlannedRouteCandidate): number {
  return c.legs.filter((l) => l.m !== 'walk' && l.m !== 'cycle').length;
}

function effectiveArrivalMins(c: PlannedRouteCandidate, baseArrMs: number | null): number {
  // Prefer relative arrival delta against the earliest candidate arrival so TfL naive local timestamps
  // and server UTC clock never skew wait times; fall back to duration.
  if (c.arrMs !== undefined && baseArrMs !== null) {
    return Math.round((c.arrMs - baseArrMs) / 60000);
  }
  return c.mins;
}

function scoreCandidate(
  c: PlannedRouteCandidate,
  baseArrMs: number | null,
  pref: RoutePref,
): number {
  const tLegs = c.legs.filter((l) => l.m !== 'walk' && l.m !== 'cycle');
  const transfers = Math.max(0, tLegs.length - 1);
  const hasBusFeeder = tLegs.length >= 2 && tLegs.some((l) => l.m === 'bus');
  const arrDelta = effectiveArrivalMins(c, baseArrMs);
  // Blend actual arrival earliness (75%) with active travel time (25%), just like Citymapper
  const timeTerm = baseArrMs !== null ? arrDelta * 0.75 + c.mins * 0.25 : c.mins;
  const disrPen = c.disr ? 4.5 : 0;

  if (pref === 'direct') {
    return timeTerm + transfers * 11 + (hasBusFeeder ? 4 : 0) + Math.max(0, (c.walkM - 1500) / 250) + disrPen;
  }
  if (pref === 'lesswalk') {
    return timeTerm + c.walkM / 95 + transfers * 2 + disrPen;
  }
  // Classic Citymapper: fastest arrival + penalize extra transfers & unnecessary feeder buses & excessive walks
  return timeTerm + transfers * 4 + (hasBusFeeder ? 3.5 : 0) + Math.max(0, (c.walkM - 1300) / 220) + disrPen;
}

/**
 * Deduplicates identical transit-line patterns (keeping the earliest arrival for each),
 * ranks candidates with Citymapper-style scoring, and ensures diverse top-3 options
 * (Fastest, Direct / 0-transfer when competitive, and Less walk when meaningful).
 */
export function optimizeTransitCandidates(
  raw: PlannedRouteCandidate[],
  pref: RoutePref = 'classic',
): PlannedRouteCandidate[] {
  if (raw.length <= 1) return raw;

  const arrTimes = raw.map((c) => c.arrMs).filter((t): t is number => typeof t === 'number');
  const earliestArrMs = arrTimes.length > 0 ? Math.min(...arrTimes) : null;

  // 1. Deduplicate identical transit signatures (e.g. two Thameslink departures 15m apart)
  const bestBySig = new Map<string, PlannedRouteCandidate>();
  for (const c of raw) {
    const sig = transitSignature(c);
    const prev = bestBySig.get(sig);
    if (!prev) {
      bestBySig.set(sig, c);
      continue;
    }
    const prevScore = scoreCandidate(prev, earliestArrMs, pref);
    const curScore = scoreCandidate(c, earliestArrMs, pref);
    if (curScore < prevScore) {
      bestBySig.set(sig, c);
    }
  }

  const unique = Array.from(bestBySig.values()).sort(
    (a, b) => scoreCandidate(a, earliestArrMs, pref) - scoreCandidate(b, earliestArrMs, pref),
  );
  if (unique.length === 0) return [];

  // Identify benchmark candidates for diversity & Citymapper badges
  const fastest = [...unique].sort((a, b) => {
    const da = effectiveArrivalMins(a, earliestArrMs);
    const db = effectiveArrivalMins(b, earliestArrMs);
    if (da !== db) return da - db;
    return a.mins - b.mins;
  })[0]!;
  const fastestArr = effectiveArrivalMins(fastest, earliestArrMs);

  const directCand = unique.find(
    (c) => transitLegCount(c) === 1 && effectiveArrivalMins(c, earliestArrMs) <= fastestArr + 14,
  );
  const lessWalkCand = [...unique]
    .filter((c) => effectiveArrivalMins(c, earliestArrMs) <= fastestArr + 14)
    .sort((a, b) => a.walkM - b.walkM)[0];

  const picked: PlannedRouteCandidate[] = [];
  const pickedSigs = new Set<string>();
  const add = (c: PlannedRouteCandidate | undefined) => {
    if (!c || picked.length >= 3) return;
    const sig = transitSignature(c);
    if (pickedSigs.has(sig)) return;
    pickedSigs.add(sig);
    picked.push(c);
  };

  // Pick best overall first
  add(unique[0]);

  if (pref === 'classic') {
    // Guarantee the direct 0-transfer option if competitive
    if (directCand) add(directCand);
    // Guarantee the earliest arrival option if not already picked
    add(fastest);
    // Guarantee a meaningfully lower-walk option if there is still a slot
    if (lessWalkCand && picked[0] && lessWalkCand.walkM <= picked[0].walkM - 350) {
      add(lessWalkCand);
    }
  }

  // Fill remaining slots up to 3 in ranked score order
  for (const c of unique) {
    add(c);
    if (picked.length >= 3) break;
  }

  // Re-sort the final 3 cleanly by score and apply concise badges
  picked.sort((a, b) => scoreCandidate(a, earliestArrMs, pref) - scoreCandidate(b, earliestArrMs, pref));
  const minWalk = Math.min(...picked.map((c) => c.walkM));
  const maxWalk = Math.max(...picked.map((c) => c.walkM));
  const minArr = Math.min(...picked.map((c) => effectiveArrivalMins(c, earliestArrMs)));

  for (const c of picked) {
    const isDirect = transitLegCount(c) === 1;
    const isFastest = effectiveArrivalMins(c, earliestArrMs) === minArr;
    const isLessWalk = c.walkM === minWalk && maxWalk - minWalk >= 350;
    if (isDirect && isFastest) {
      c.tag = 'Direct · Fastest';
    } else if (isFastest) {
      c.tag = 'Fastest';
    } else if (isDirect) {
      c.tag = 'Direct';
    } else if (isLessWalk) {
      c.tag = 'Less walk';
    }
  }

  return picked;
}

/** Once one search has routes, the slower ones get this long to add theirs. */
const STRATEGY_GRACE_MS = 2500;

/**
 * Runs the searches side by side and returns what arrived within the grace window.
 * Throws only when nothing was found and at least one search failed outright.
 */
export async function collectStrategies<T>(jobs: Array<Promise<T[]>>, graceMs = STRATEGY_GRACE_MS): Promise<T[][]> {
  const out: T[][] = jobs.map(() => []);
  let failed = false;
  let timer: ReturnType<typeof setTimeout> | undefined;
  await new Promise<void>((resolve) => {
    let left = jobs.length;
    if (left === 0) resolve();
    jobs.forEach((job, i) => {
      job
        .then((r) => {
          out[i] = r;
          if (r.length > 0 && timer === undefined) timer = setTimeout(resolve, graceMs);
        })
        .catch(() => {
          failed = true;
        })
        .finally(() => {
          if (--left === 0) resolve();
        });
    });
  });
  clearTimeout(timer);
  const got = [...out]; // late answers must not change what we return
  if (failed && got.every((r) => r.length === 0)) throw new UpstreamError('TfL');
  return got;
}

async function fetchTflStrategy(
  fromStr: string,
  toStr: string,
  params: Record<string, string>,
  appKey: string,
  fetchImpl: typeof fetch,
): Promise<NonNullable<TflJourneyResponse['journeys']>> {
  const url = new URL(
    `https://api.tfl.gov.uk/Journey/JourneyResults/${encodeURIComponent(fromStr)}/to/${encodeURIComponent(toStr)}`,
  );
  url.searchParams.set('nationalSearch', 'true');
  for (const [k, v] of Object.entries(params)) {
    url.searchParams.set(k, v);
  }
  appendTflKey(url, appKey);
  try {
    const res = await fetchImpl(url.toString(), { signal: AbortSignal.timeout(8500) });
    if (isRetryableStatus(res.status)) throw new UpstreamError('TfL');
    if (!res.ok) return []; // 300 (ambiguous), 400 and 404 mean TfL has no journey
    const data = (await res.json()) as TflJourneyResponse;
    return data.journeys ?? [];
  } catch {
    throw new UpstreamError('TfL');
  }
}

export async function planTflJourney(
  fromCoord: Coord,
  fromLabel: string,
  toCoord: Coord,
  toLabel: string,
  mode: PlanMode,
  appKey: string,
  fetchImpl: typeof fetch = fetch,
  pref: RoutePref = 'classic',
): Promise<PlannedRouteCandidate[]> {
  const fromStr = `${round5(fromCoord[0])},${round5(fromCoord[1])}`;
  const toStr = `${round5(toCoord[0])},${round5(toCoord[1])}`;

  if (mode === 'walk' || mode === 'cycle') {
    const journeys = await fetchTflStrategy(
      fromStr,
      toStr,
      { mode: mode === 'walk' ? 'walking' : 'cycle' },
      appKey,
      fetchImpl,
    );
    return parseTflJourneys(journeys.slice(0, 3), fromLabel, toLabel);
  }

  // Citymapper-style parallel TfL fan-out:
  // 1) Rail/Tube-first (fast walk) catches direct trains & fastest tube links without unnecessary feeder buses.
  // 2) All modes (fast walk) catches genuinely faster bus combos and bus-only trips.
  // 3) Least interchange / least walking catches 0-transfer and low-walk alternatives.
  const railModes = 'tube,national-rail,overground,elizabeth-line,dlr,tram';
  const strategies: Array<Record<string, string>> =
    pref === 'lesswalk'
      ? [
          { journeyPreference: 'LeastWalking', useRealTimeLiveArrivals: 'true' },
          { journeyPreference: 'LeastTime', walkingSpeed: 'average', useRealTimeLiveArrivals: 'true' },
          { mode: railModes, journeyPreference: 'LeastInterchange', walkingSpeed: 'fast', useRealTimeLiveArrivals: 'true' },
        ]
      : [
          { mode: railModes, journeyPreference: 'LeastTime', walkingSpeed: 'fast', useRealTimeLiveArrivals: 'true' },
          { journeyPreference: 'LeastTime', walkingSpeed: 'fast', useRealTimeLiveArrivals: 'true' },
          { mode: railModes, journeyPreference: 'LeastInterchange', walkingSpeed: 'fast', useRealTimeLiveArrivals: 'true' },
        ];

  const batches = await collectStrategies(
    strategies.map((p) => fetchTflStrategy(fromStr, toStr, p, appKey, fetchImpl)),
  );
  const allCandidates = batches.flatMap((j) => parseTflJourneys(j, fromLabel, toLabel));
  return optimizeTransitCandidates(allCandidates, pref);
}
