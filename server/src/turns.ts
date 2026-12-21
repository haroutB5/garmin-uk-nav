import { round5 } from './geo.js';
import type { Coord, ManeuverMod, ManeuverType, WalkTurn } from './types.js';

/**
 * Compact turn-by-turn data for the watch's Navigate view.
 *
 * Every turn is `[lat, lon, text, distM, typ, mod, street]`. The first four
 * fields are what watch 0.2.0 already reads, so older builds keep working.
 *  - typ: dep | turn | cont | rb | fork | merge | end | arr
 *  - mod: l | r | sl | sr | shl | shr | u | s | ''   (arrow choice)
 *  - street: the street the walker is on AFTER the manoeuvre ("Oxford St")
 */

const MOD_FROM_WORDS: Record<string, ManeuverMod> = {
  left: 'l',
  right: 'r',
  'slight left': 'sl',
  'slight right': 'sr',
  'sharp left': 'shl',
  'sharp right': 'shr',
  uturn: 'u',
  'u-turn': 'u',
  straight: 's',
};

export function osrmMod(modifier: string | undefined): ManeuverMod {
  if (!modifier) return '';
  return MOD_FROM_WORDS[modifier.toLowerCase()] ?? '';
}

export function osrmType(type: string | undefined): ManeuverType {
  switch ((type ?? '').toLowerCase()) {
    case 'depart':
      return 'dep';
    case 'arrive':
      return 'arr';
    case 'turn':
    case 'end of road':
      return 'turn';
    case 'roundabout':
    case 'rotary':
    case 'roundabout turn':
    case 'exit roundabout':
    case 'exit rotary':
      return 'rb';
    case 'fork':
      return 'fork';
    case 'merge':
    case 'on ramp':
    case 'off ramp':
      return 'merge';
    default:
      // continue, new name, notification, use lane
      return 'cont';
  }
}

/** TfL Journey step turnDirection: STRAIGHT, LEFT, RIGHT, SLIGHT_LEFT, SHARP_RIGHT, U_TURN, UNKNOWN… */
export function tflMod(turnDirection: string | undefined): ManeuverMod {
  const t = (turnDirection ?? '').toUpperCase().replace(/[\s-]+/g, '_');
  switch (t) {
    case 'LEFT':
      return 'l';
    case 'RIGHT':
      return 'r';
    case 'SLIGHT_LEFT':
      return 'sl';
    case 'SLIGHT_RIGHT':
      return 'sr';
    case 'SHARP_LEFT':
      return 'shl';
    case 'SHARP_RIGHT':
      return 'shr';
    case 'U_TURN':
    case 'UTURN':
      return 'u';
    case 'STRAIGHT':
      return 's';
    default:
      return '';
  }
}

/** Google Routes navigationInstruction.maneuver (TURN_LEFT, ROUNDABOUT_RIGHT, DEPART…) */
export function googleTurn(maneuver: string | undefined): { typ: ManeuverType; mod: ManeuverMod } {
  const m = (maneuver ?? '').toUpperCase();
  if (!m) return { typ: 'cont', mod: '' };
  if (m === 'DEPART') return { typ: 'dep', mod: '' };
  if (m.startsWith('ROUNDABOUT')) return { typ: 'rb', mod: m.endsWith('LEFT') ? 'l' : 'r' };
  if (m.startsWith('FORK')) return { typ: 'fork', mod: m.endsWith('LEFT') ? 'sl' : 'sr' };
  if (m.startsWith('MERGE') || m.startsWith('RAMP')) return { typ: 'merge', mod: m.endsWith('LEFT') ? 'sl' : 'sr' };
  if (m.startsWith('UTURN')) return { typ: 'turn', mod: 'u' };
  if (m === 'STRAIGHT' || m === 'NAME_CHANGE') return { typ: 'cont', mod: 's' };
  const mod = tflMod(m.replace(/^TURN_/, ''));
  return { typ: mod ? 'turn' : 'cont', mod };
}

const STREET_ABBREV: Array<[RegExp, string]> = [
  [/\bStreet\b/g, 'St'],
  [/\bRoad\b/g, 'Rd'],
  [/\bAvenue\b/g, 'Ave'],
  [/\bPlace\b/g, 'Pl'],
  [/\bSquare\b/g, 'Sq'],
  [/\bLane\b/g, 'Ln'],
  [/\bGardens\b/g, 'Gdns'],
  [/\bTerrace\b/g, 'Ter'],
  [/\bCrescent\b/g, 'Cres'],
  [/\bBridge\b/g, 'Br'],
];

/** Short street label for the watch banner: "Oxford Street" -> "Oxford St". */
export function shortStreet(raw: string | undefined): string {
  if (!raw) return '';
  let s = raw.replace(/\s+/g, ' ').trim();
  if (!s) return '';
  // TfL sometimes puts station-entrance notes in streetName ("enter Underground Victoria: step 0 cm").
  if (/^enter\b/i.test(s) || /\bstep \d/i.test(s)) {
    return /underground|station|rail/i.test(s) ? 'Station entrance' : '';
  }
  if (/^exit\b/i.test(s)) return 'Station exit';
  // A bare number or OSM way ref ("7", "12a") is not a street name: "onto 7" reads as nonsense.
  if (/^\d+[a-z]?$/i.test(s)) return '';
  for (const [re, rep] of STREET_ABBREV) s = s.replace(re, rep);
  return s.slice(0, 24);
}

const MOD_WORDS: Record<ManeuverMod, string> = {
  l: 'left',
  r: 'right',
  sl: 'slight left',
  sr: 'slight right',
  shl: 'sharp left',
  shr: 'sharp right',
  u: 'U-turn',
  s: 'straight',
  '': '',
};

/** Human text, kept for watch 0.2.0 and the journey screen. */
export function turnText(typ: ManeuverType, mod: ManeuverMod, street: string, exit?: number): string {
  const onto = street ? ` onto ${street}` : '';
  switch (typ) {
    case 'dep':
      return street ? `Head along ${street}` : 'Start walking';
    case 'arr':
      return 'Arrive';
    case 'rb':
      return exit ? `Roundabout, exit ${exit}${onto}` : `Roundabout${onto}`;
    case 'fork':
      return `Keep ${mod === 'sl' || mod === 'l' ? 'left' : 'right'}${onto}`;
    case 'cont':
      if (street === 'Station entrance') return 'Enter the station';
      return street ? `Continue on ${street}` : 'Continue';
    default:
      if (mod === 'u') return `Make a U-turn${onto}`;
      return mod && mod !== 's' ? `Turn ${MOD_WORDS[mod]}${onto}` : `Continue${onto}`;
  }
}

export function makeTurn(
  lat: number,
  lon: number,
  typ: ManeuverType,
  mod: ManeuverMod,
  street: string,
  distM: number,
  exit?: number,
): WalkTurn {
  const st = shortStreet(street);
  return [round5(lat), round5(lon), turnText(typ, mod, st, exit), Math.max(0, Math.round(distM)), typ, mod, st];
}

/**
 * Drop "keep going straight" steps that are not real decisions (TfL emits a
 * "Continue along … for 12 metres" between almost every turn), folding their
 * distance into the previous step. Keeps the first and last step, and keeps a
 * straight step when the street name changes and nothing else announces it.
 */
export function collapseStraight(turns: WalkTurn[]): WalkTurn[] {
  const out: WalkTurn[] = [];
  for (let i = 0; i < turns.length; i++) {
    const t = turns[i]!;
    const isEdge = i === 0 || i === turns.length - 1;
    const typ = t[4];
    const mod = t[5];
    const straightish = typ === 'cont' && (mod === 's' || mod === '' || mod === 'sl' || mod === 'sr');
    const prev = out[out.length - 1];
    if (!isEdge && straightish && prev) {
      const sameStreet = !t[6] || t[6] === prev[6];
      if (sameStreet || mod === 's' || mod === '') {
        prev[3] += t[3];
        if (!prev[6] && t[6]) {
          prev[6] = t[6];
          prev[2] = turnText(prev[4] ?? 'cont', prev[5] ?? '', t[6]);
        }
        continue;
      }
    }
    out.push([...t] as WalkTurn);
  }
  return out;
}

/** Most turns kept per walking leg. A 5 km city walk has about 40 real decisions. */
export const MAX_TURNS = 40;

/** How much the walker loses if this turn is missing (higher = keep longer). */
function turnWeight(t: WalkTurn): number {
  const typ = t[4];
  const mod = t[5];
  if (typ === undefined) return 3; // 0.2.0-style turn without a type: assume it matters
  if (typ === 'cont') return mod === 'sl' || mod === 'sr' ? 1 : 0;
  if (mod === 's' || mod === '') return 1;
  if (mod === 'sl' || mod === 'sr') return 2;
  return 3;
}

/**
 * Cut a turn list to `max`, always keeping the first and the last. The least
 * useful instructions go first ("continue on ..."), then slight bends, and only
 * then real turns. Among equals the FARTHEST from the start goes first: a
 * walker who reroutes or reopens the trip gets those back, while a missing
 * nearby turn sends them the wrong way.
 */
export function capTurns(turns: WalkTurn[], max: number = MAX_TURNS): WalkTurn[] {
  if (turns.length <= max) return turns;
  if (max <= 2) return [turns[0]!, turns[turns.length - 1]!].slice(0, Math.max(1, max));
  const out = turns.map((t) => [...t] as WalkTurn);
  while (out.length > max) {
    let worst = -1;
    let worstWeight = Infinity;
    for (let i = 1; i < out.length - 1; i++) {
      const w = turnWeight(out[i]!);
      if (w <= worstWeight) {
        worstWeight = w;
        worst = i;
      }
    }
    // The dropped step's length belongs to the step before it.
    out[worst - 1]![3] += out[worst]![3];
    out.splice(worst, 1);
  }
  return out;
}

/** Append an arrival turn at the leg's end point unless the last turn already is one. */
export function withArrival(turns: WalkTurn[], end: Coord | undefined, toName: string): WalkTurn[] {
  if (!end) return turns;
  const last = turns[turns.length - 1];
  if (last && last[4] === 'arr') return turns;
  return [...turns, makeTurn(end[0], end[1], 'arr', '', toName, 0)];
}

/**
 * Compact polyline for the watch: `[lat0e5, lon0e5, dLat1, dLon1, …]` integers
 * (1e-5 degree ≈ 1.1 m). Small JSON and cheap to decode in Monkey C.
 */
export function encodeDeltaPoly(points: Coord[], dedupe = true): number[] {
  const out: number[] = [];
  let pLat = 0;
  let pLon = 0;
  for (let i = 0; i < points.length; i++) {
    const lat = Math.round(points[i]![0] * 1e5);
    const lon = Math.round(points[i]![1] * 1e5);
    if (i === 0) {
      out.push(lat, lon);
    } else {
      if (dedupe && lat === pLat && lon === pLon) continue;
      out.push(lat - pLat, lon - pLon);
    }
    pLat = lat;
    pLon = lon;
  }
  return out;
}

export function decodeDeltaPoly(flat: number[]): Coord[] {
  const pts: Coord[] = [];
  let lat = 0;
  let lon = 0;
  for (let i = 0; i + 1 < flat.length; i += 2) {
    if (i === 0) {
      lat = flat[0]!;
      lon = flat[1]!;
    } else {
      lat += flat[i]!;
      lon += flat[i + 1]!;
    }
    pts.push([lat / 1e5, lon / 1e5]);
  }
  return pts;
}
