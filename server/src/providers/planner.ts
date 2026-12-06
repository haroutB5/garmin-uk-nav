import crypto from 'node:crypto';
import { enforcePlanBudget } from '../budget.js';
import type { Store } from '../db.js';
import { douglasPeucker, isGreaterLondon, parseLatLon } from '../geo.js';
import type {
  Coord,
  PlanMode,
  PlanOption,
  PlanResponse,
  QueuedTripSummary,
  RoutePref,
  StoredLegGeo,
  StoredTileTarget,
  StoredTrip,
  TripLeg,
} from '../types.js';
import { geocodeUK } from './geocode.js';
import { planGoogleRoutes } from './google.js';
import { planOsrmRoute } from './osrm.js';
import { planTflJourney, type PlannedRouteCandidate } from './tfl.js';

export interface PlannerDeps {
  store: Store;
  tflAppKey: string;
  googleMapsApiKey: string;
  fetchImpl?: typeof fetch;
  /** Optional caller position, used to bias text lookups when neither end is a lat,lon. */
  near?: Coord | null;
  /** Display name for a lat,lon `from` (a picked address/place), instead of "Current location". */
  fromName?: string;
  /** Display name for a lat,lon `to` (a tapped watch suggestion), instead of "51.5, -0.1". */
  toName?: string;
  /** Route preference for transit planning (Citymapper-style classic / direct / lesswalk). */
  pref?: RoutePref;
}

export interface PlanResult {
  plan: PlanResponse;
  primarySummary: QueuedTripSummary | null;
}

function buildTileTargets(legGeos: StoredLegGeo[], allPoly: Coord[]): StoredTileTarget[] {
  const targets: StoredTileTarget[] = [
    {
      id: 'ov',
      lbl: 'Overview',
      leg: -1,
      points: allPoly,
    },
  ];

  // Up to 4 zoomed segment tiles (max 5 total per API_CONTRACT.md)
  for (let i = 0; i < legGeos.length && targets.length < 5; i++) {
    const lg = legGeos[i]!;
    const pts = lg.poly.length > 0 ? lg.poly : [lg.start, lg.end].filter((p): p is Coord => Boolean(p));
    if (pts.length === 0) continue;

    let lbl: string;
    if (i === 0 && (lg.m === 'walk' || lg.m === 'cycle')) {
      lbl = 'Start';
    } else if (i === legGeos.length - 1 && (lg.m === 'walk' || lg.m === 'cycle')) {
      lbl = 'Finish';
    } else if (lg.m === 'walk') {
      lbl = 'Change';
    } else {
      lbl = lg.toName.slice(0, 16) || `Leg ${i + 1}`;
    }

    targets.push({
      id: `l${i}`,
      lbl,
      leg: i,
      points: pts,
    });
  }

  return targets.slice(0, 5);
}

function summarizeLegs(legs: TripLeg[]): string {
  const transitLegs = legs.filter((l) => l.m !== 'walk' && l.m !== 'cycle');
  if (transitLegs.length === 0) {
    const first = legs[0];
    if (!first) return 'Direct';
    return `${first.ln} • ${Math.round(first.dist / 100) / 10} km`;
  }
  const primary = transitLegs[0]!;
  const stopsPart = primary.stops.length > 0 ? ` • ${primary.stops.length} stops` : '';
  if (transitLegs.length === 1) {
    return `${primary.ln}${stopsPart}`;
  }
  return `${primary.ln} → ${transitLegs[transitLegs.length - 1]!.ln}`;
}

export async function planUkJourney(
  fromRaw: string,
  toRaw: string,
  mode: PlanMode,
  deps: PlannerDeps,
): Promise<PlanResult | null> {
  const fetchImpl = deps.fetchImpl ?? fetch;

  // Anchor-aware geocoding: resolve the more specific end first (lat,lon or UK postcode,
  // or `from` first when both are text) and use its exact coordinates as `near` for the
  // other end so "From: 55 Edridge Road, CR0 1EG" -> "To: tesco" NEVER hallucinates a
  // Tesco in another city!
  const hasPostcode = (s: string) => /\b[A-Z]{1,2}\d[A-Z\d]?\s*\d[A-Z]{2}\b/i.test(s);
  const fromDirect = parseLatLon(fromRaw);
  const toDirect = parseLatLon(toRaw);
  const geoOpts = (near: Coord | null) => ({ near, tflAppKey: deps.tflAppKey });

  let fromPlace: Awaited<ReturnType<typeof geocodeUK>>;
  let toPlace: Awaited<ReturnType<typeof geocodeUK>>;
  if (fromDirect && toDirect) {
    [fromPlace, toPlace] = await Promise.all([
      geocodeUK(fromRaw, fetchImpl, geoOpts(toDirect)),
      geocodeUK(toRaw, fetchImpl, geoOpts(fromDirect)),
    ]);
  } else if ((toDirect || hasPostcode(toRaw)) && !fromDirect && !hasPostcode(fromRaw)) {
    toPlace = await geocodeUK(toRaw, fetchImpl, geoOpts(deps.near ?? null));
    const anchor: Coord | null = toPlace ? [toPlace.lat, toPlace.lon] : (deps.near ?? null);
    fromPlace = await geocodeUK(fromRaw, fetchImpl, geoOpts(anchor));
  } else {
    fromPlace = await geocodeUK(fromRaw, fetchImpl, geoOpts(toDirect ?? deps.near ?? null));
    const anchor: Coord | null = fromPlace ? [fromPlace.lat, fromPlace.lon] : (deps.near ?? null);
    toPlace = await geocodeUK(toRaw, fetchImpl, geoOpts(anchor));
  }
  if (!fromPlace || !toPlace) return null;

  const fromCoord: Coord = [fromPlace.lat, fromPlace.lon];
  const toCoord: Coord = [toPlace.lat, toPlace.lon];
  const fromName = (deps.fromName ?? '').trim().slice(0, 40);
  const fromLabel =
    fromName && parseLatLon(fromRaw)
      ? fromName
      : fromPlace.label === `${fromPlace.lat}, ${fromPlace.lon}`
        ? 'Current location'
        : fromPlace.label;
  const toName = (deps.toName ?? '').trim().slice(0, 40);
  const toLabel = toName && parseLatLon(toRaw) ? toName : toPlace.label;

  let candidates: PlannedRouteCandidate[] = [];

  const inLondon = isGreaterLondon(fromCoord) && isGreaterLondon(toCoord);
  if (inLondon || (mode === 'transit' && (isGreaterLondon(fromCoord) || isGreaterLondon(toCoord)))) {
    try {
      candidates = await planTflJourney(
        fromCoord,
        fromLabel,
        toCoord,
        toLabel,
        mode,
        deps.tflAppKey,
        fetchImpl,
        deps.pref ?? 'classic',
      );
    } catch {
      candidates = [];
    }
  }

  if (candidates.length === 0 && deps.googleMapsApiKey) {
    try {
      candidates = await planGoogleRoutes(
        fromCoord,
        fromLabel,
        toCoord,
        toLabel,
        mode,
        deps.googleMapsApiKey,
        fetchImpl,
      );
    } catch {
      candidates = [];
    }
  }

  if (candidates.length === 0) {
    try {
      candidates = await planOsrmRoute(
        fromCoord,
        fromLabel,
        toCoord,
        toLabel,
        mode,
        fetchImpl,
      );
    } catch {
      candidates = [];
    }
  }

  if (candidates.length === 0) return null;

  const opts: PlanOption[] = [];
  let primarySummary: QueuedTripSummary | null = null;
  const nowSec = Math.floor(Date.now() / 1000);

  for (const cand of candidates.slice(0, 3)) {
    const id = `trp_${crypto.randomBytes(4).toString('hex')}`;
    const rawAllPts: Coord[] = [];
    for (const lg of cand.legGeos) {
      rawAllPts.push(...lg.poly);
    }
    const simplifiedPoly =
      rawAllPts.length >= 2 ? douglasPeucker(rawAllPts, 20, 48) : [fromCoord, toCoord];
    const tileTargets = buildTileTargets(cand.legGeos, simplifiedPoly);
    const summary = summarizeLegs(cand.legs);

    const stored: StoredTrip = {
      trip: {
        id,
        from: cand.from,
        to: cand.to,
        mins: cand.mins,
        eta: cand.eta,
        dep: cand.dep,
        disr: cand.disr,
        legs: cand.legs,
        poly: simplifiedPoly,
      },
      legGeos: cand.legGeos,
      tileTargets,
      summary,
    };

    await deps.store.saveTrip(id, stored);

    opts.push({
      id,
      mins: cand.mins,
      eta: cand.eta,
      ...(cand.dep ? { dep: cand.dep } : {}),
      ...(cand.tag ? { tag: cand.tag } : {}),
      walkM: cand.walkM,
      legs: cand.legs.map((l) => ({ m: l.m, ln: l.ln, c: l.c })),
      disr: Boolean(cand.disr),
    });

    if (!primarySummary) {
      primarySummary = {
        id,
        to: cand.to,
        mins: cand.mins,
        eta: cand.eta,
        sum: summary,
        at: nowSec,
      };
    }
  }

  const plan = enforcePlanBudget({
    from: fromLabel,
    to: toLabel,
    opts,
  });

  return { plan, primarySummary };
}
