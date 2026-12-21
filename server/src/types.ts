export type TransitMode =
  | 'tube'
  | 'elizabeth'
  | 'overground'
  | 'dlr'
  | 'bus'
  | 'rail'
  | 'tram'
  | 'walk'
  | 'cycle';

export type PlanMode = 'transit' | 'walk' | 'cycle';

export type RoutePref = 'classic' | 'direct' | 'lesswalk';

export type Coord = [lat: number, lon: number];

export type BBox = [minLat: number, minLon: number, maxLat: number, maxLon: number];

export interface Favourite {
  id: string;
  n: string;
  q: string;
  lat: number;
  lon: number;
}

export interface QueuedTripSummary {
  id: string;
  to: string;
  mins: number;
  eta: string;
  sum: string;
  at: number;
}

export interface HomeResponse {
  /** Favourites other than Home and Work. */
  favs: Favourite[];
  queued: QueuedTripSummary | null;
  /** The saved Home and Work places (favourites with the fixed ids "home" and "work"). */
  home: Favourite | null;
  work: Favourite | null;
}

export interface Departure {
  ln: string;
  c: string;
  dir: string;
  min: number;
  plat: string;
}

export interface NearbyStop {
  id: string;
  n: string;
  m: TransitMode;
  dist: number;
  deps: Departure[];
}

export interface NearbyResponse {
  stops: NearbyStop[];
}

export interface PlanLegSummary {
  m: TransitMode;
  ln: string;
  c: string;
}

export interface PlanOption {
  id: string;
  mins: number;
  eta: string;
  dep?: string;
  tag?: string;
  walkM: number;
  legs: PlanLegSummary[];
  disr: boolean;
}

export interface PlanResponse {
  from?: string;
  to: string;
  opts: PlanOption[];
}

/** dep | turn | cont | rb (roundabout) | fork | merge | end | arr (see turns.ts) */
export type ManeuverType = 'dep' | 'turn' | 'cont' | 'rb' | 'fork' | 'merge' | 'end' | 'arr';
/** Arrow choice: left, right, slight, sharp, U-turn, straight, or none. */
export type ManeuverMod = 'l' | 'r' | 'sl' | 'sr' | 'shl' | 'shr' | 'u' | 's' | '';

/**
 * `[lat, lon, text, distM, typ, mod, street]`. Older builds read only the first four.
 * The point is where the manoeuvre happens; distM is the length of the step after it.
 */
export type WalkTurn = [
  lat: number,
  lon: number,
  instruction: string,
  distM: number,
  typ?: ManeuverType,
  mod?: ManeuverMod,
  street?: string,
];

export interface TripLeg {
  m: TransitMode;
  ln: string;
  c: string;
  mins: number;
  dist: number;
  from: string;
  to: string;
  dep: string;
  arr: string;
  dir: string;
  plat: string;
  stops: string[];
  turns: WalkTurn[];
  /** Leg geometry for Navigate, delta-encoded 1e-5 degrees (see turns.ts encodeDeltaPoly). */
  p?: number[];
  /** Transit legs: stop coordinates in `stops` order, delta-encoded like `p` (may be shorter if unknown). */
  sp?: number[];
}

export interface TileDescriptor {
  id: string;
  lbl: string;
  leg: number;
  bbox: BBox;
  url: string;
}

export interface TripResponse {
  id: string;
  from: string;
  to: string;
  mins: number;
  eta: string;
  dep: string;
  disr: string | null;
  legs: TripLeg[];
  poly: Coord[];
  tiles: TileDescriptor[];
  /** Signature for /api/nav-tile (HMAC of the trip id) so image requests need no key header. */
  nt?: string;
}

/** Internal rich leg polyline/marker metadata cached server-side for high-quality map tile rendering */
export interface StoredLegGeo {
  m: TransitMode;
  c: string;
  poly: Coord[];
  start?: Coord;
  end?: Coord;
  fromName: string;
  toName: string;
  /** TfL stop ids for transit legs (same order as TripLeg.stops), resolved to coordinates lazily. */
  stopIds?: string[];
  stopCoords?: Array<Coord | null>;
}

export interface StoredTileTarget {
  id: string;
  lbl: string;
  leg: number;
  points: Coord[];
}

/** What a trip was planned from, so a timetable trip opened later can be planned again. */
export interface StoredPlanQuery {
  from: Coord;
  to: Coord;
  fromName: string;
  toName: string;
  pref: RoutePref;
  /** Unix seconds */
  at: number;
}

export interface StoredTrip {
  trip: Omit<TripResponse, 'tiles'>;
  /** Public-transport trips only. */
  plan?: StoredPlanQuery;
  legGeos: StoredLegGeo[];
  tileTargets: StoredTileTarget[];
  summary: string;
}
