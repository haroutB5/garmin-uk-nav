import type { BBox, Coord } from './types.js';

const DEG2RAD = Math.PI / 180;
const RAD2DEG = 180 / Math.PI;
const EARTH_RADIUS_M = 6371008.8;
const MAX_MERC_LAT = 85.05112878;

export function round5(n: number): number {
  return Math.round(n * 1e5) / 1e5;
}

export function roundCoord(c: Coord): Coord {
  return [round5(c[0]), round5(c[1])];
}

export function clampLat(lat: number): number {
  return Math.max(-MAX_MERC_LAT, Math.min(MAX_MERC_LAT, lat));
}

/**
 * Standard Web Mercator Y matching API_CONTRACT.md:
 * mercY(lat) = ln(tan(pi/4 + lat*pi/360))
 */
export function mercY(lat: number): number {
  const clamped = clampLat(lat);
  return Math.log(Math.tan(Math.PI / 4 + (clamped * Math.PI) / 360));
}

export function invMercY(y: number): number {
  return (2 * Math.atan(Math.exp(y)) - Math.PI / 2) * RAD2DEG;
}

/** World pixel coordinate [0 .. 256 * 2^z] at integer or fractional zoom z */
export function latLonToWorldPixel(lat: number, lon: number, zoom: number): [number, number] {
  const scale = 256 * Math.pow(2, zoom);
  const x = ((lon + 180) / 360) * scale;
  const sinLat = Math.sin(clampLat(lat) * DEG2RAD);
  const y = (0.5 - Math.log((1 + sinLat) / (1 - sinLat)) / (4 * Math.PI)) * scale;
  return [x, y];
}

export function worldPixelToLatLon(px: number, py: number, zoom: number): Coord {
  const scale = 256 * Math.pow(2, zoom);
  const lon = (px / scale) * 360 - 180;
  const n = Math.PI - (2 * Math.PI * py) / scale;
  const lat = RAD2DEG * Math.atan(0.5 * (Math.exp(n) - Math.exp(-n)));
  return [lat, lon];
}

/**
 * Exact watch pixel projection from API_CONTRACT.md:
 * x = (lon - minLon) / (maxLon - minLon) * w
 * y = (mercY(maxLat) - mercY(lat)) / (mercY(maxLat) - mercY(minLat)) * h
 */
export function projectToTilePixel(
  lat: number,
  lon: number,
  bbox: BBox,
  w: number,
  h: number,
): [number, number] {
  const [minLat, minLon, maxLat, maxLon] = bbox;
  const x = ((lon - minLon) / (maxLon - minLon)) * w;
  const yMax = mercY(maxLat);
  const yMin = mercY(minLat);
  const y = ((yMax - mercY(lat)) / (yMax - yMin)) * h;
  return [x, y];
}

export interface TileViewport {
  zoom: number;
  /** Top-left world pixel at integer `zoom` */
  originX: number;
  originY: number;
  /** Exact Web Mercator bbox corresponding to [originX..originX+w, originY..originY+h] */
  bbox: BBox;
}

/**
 * Computes an integer-zoom Web Mercator viewport of exact pixel size `w x h` that frames
 * `points` with padding, and returns the EXACT bbox matching those pixel bounds.
 * Because `bbox` is inverted from the exact integer-zoom crop `[originX, originY, originX+w, originY+h]`,
 * there is zero projection drift between the rendered PNG and the watch GPS overlay.
 */
export function computeTileViewport(
  points: Coord[],
  w: number,
  h: number,
  options?: { minZoom?: number; maxZoom?: number; padRatio?: number },
): TileViewport {
  const minZoom = options?.minZoom ?? 10;
  const maxZoom = options?.maxZoom ?? 17;
  const padRatio = options?.padRatio ?? 0.16;

  const pts = points.length > 0 ? points : ([[51.5074, -0.1278]] as Coord[]);
  let minLat = Infinity;
  let maxLat = -Infinity;
  let minLon = Infinity;
  let maxLon = -Infinity;

  for (const [lat, lon] of pts) {
    if (lat < minLat) minLat = lat;
    if (lat > maxLat) maxLat = lat;
    if (lon < minLon) minLon = lon;
    if (lon > maxLon) maxLon = lon;
  }

  // Ensure a minimum span (~120m) so single-point tiles zoom sensibly
  if (maxLat - minLat < 0.001) {
    const mid = (minLat + maxLat) / 2;
    minLat = mid - 0.0006;
    maxLat = mid + 0.0006;
  }
  if (maxLon - minLon < 0.0015) {
    const mid = (minLon + maxLon) / 2;
    minLon = mid - 0.0008;
    maxLon = mid + 0.0008;
  }

  const usableW = Math.max(32, w * (1 - 2 * padRatio));
  const usableH = Math.max(32, h * (1 - 2 * padRatio));

  let chosenZoom = minZoom;
  for (let z = maxZoom; z >= minZoom; z--) {
    const [x0, yTop] = latLonToWorldPixel(maxLat, minLon, z);
    const [x1, yBot] = latLonToWorldPixel(minLat, maxLon, z);
    const spanX = Math.abs(x1 - x0);
    const spanY = Math.abs(yBot - yTop);
    if (spanX <= usableW && spanY <= usableH) {
      chosenZoom = z;
      break;
    }
  }

  const [x0, yTop] = latLonToWorldPixel(maxLat, minLon, chosenZoom);
  const [x1, yBot] = latLonToWorldPixel(minLat, maxLon, chosenZoom);
  const cx = (x0 + x1) / 2;
  const cy = (yTop + yBot) / 2;

  const originX = Math.round(cx - w / 2);
  const originY = Math.round(cy - h / 2);

  const [topLat, leftLon] = worldPixelToLatLon(originX, originY, chosenZoom);
  const [botLat, rightLon] = worldPixelToLatLon(originX + w, originY + h, chosenZoom);

  return {
    zoom: chosenZoom,
    originX,
    originY,
    bbox: [round5(botLat), round5(leftLon), round5(topLat), round5(rightLon)],
  };
}

export function haversineMeters(a: Coord, b: Coord): number {
  const dLat = (b[0] - a[0]) * DEG2RAD;
  const dLon = (b[1] - a[1]) * DEG2RAD;
  const lat1 = a[0] * DEG2RAD;
  const lat2 = b[0] * DEG2RAD;
  const sinDLat = Math.sin(dLat / 2);
  const sinDLon = Math.sin(dLon / 2);
  const h = sinDLat * sinDLat + Math.cos(lat1) * Math.cos(lat2) * sinDLon * sinDLon;
  return 2 * EARTH_RADIUS_M * Math.asin(Math.min(1, Math.sqrt(h)));
}

function perpendicularDistanceMeters(pt: Coord, lineStart: Coord, lineEnd: Coord): number {
  // Equirectangular local projection in meters (accurate over UK trip distances)
  const cosLat = Math.cos(((lineStart[0] + lineEnd[0]) / 2) * DEG2RAD);
  const mPerDegLat = 111320;
  const mPerDegLon = 111320 * cosLat;

  const x0 = pt[1] * mPerDegLon;
  const y0 = pt[0] * mPerDegLat;
  const x1 = lineStart[1] * mPerDegLon;
  const y1 = lineStart[0] * mPerDegLat;
  const x2 = lineEnd[1] * mPerDegLon;
  const y2 = lineEnd[0] * mPerDegLat;

  const dx = x2 - x1;
  const dy = y2 - y1;
  const lenSq = dx * dx + dy * dy;
  if (lenSq === 0) {
    return Math.hypot(x0 - x1, y0 - y1);
  }
  const t = Math.max(0, Math.min(1, ((x0 - x1) * dx + (y0 - y1) * dy) / lenSq));
  const projX = x1 + t * dx;
  const projY = y1 + t * dy;
  return Math.hypot(x0 - projX, y0 - projY);
}

/** Points kept per stored walking leg; each client is sent as many as it can take (nav.ts). */
export const STORED_WALK_PTS = 240;

/**
 * Douglas-Peucker polyline simplification with tolerance in meters.
 * Optionally enforces a maximum point count by increasing tolerance, then
 * narrows it down again so as many of the allowed points as possible are used
 * (a line that cuts corners reads as "off route" on the watch).
 */
export function douglasPeucker(
  points: Coord[],
  toleranceMeters = 18,
  maxPoints = 60,
): Coord[] {
  if (points.length <= 2) {
    return points.map(roundCoord);
  }

  const simplify = (pts: Coord[], eps: number): Coord[] => {
    if (pts.length <= 2) return pts;
    const first = pts[0]!;
    const last = pts[pts.length - 1]!;
    let maxDist = -1;
    let index = 0;

    for (let i = 1; i < pts.length - 1; i++) {
      const d = perpendicularDistanceMeters(pts[i]!, first, last);
      if (d > maxDist) {
        maxDist = d;
        index = i;
      }
    }

    if (maxDist > eps) {
      const left = simplify(pts.slice(0, index + 1), eps);
      const right = simplify(pts.slice(index), eps);
      return [...left.slice(0, -1), ...right];
    }
    return [first, last];
  };

  let eps = toleranceMeters;
  let result = simplify(points, eps);
  let guard = 0;
  let tooFine = eps;
  while (result.length > maxPoints && guard < 12) {
    tooFine = eps;
    eps *= 1.6;
    result = simplify(points, eps);
    guard++;
  }
  if (guard > 0 && result.length <= maxPoints) {
    for (let i = 0; i < 5; i++) {
      const mid = (tooFine + eps) / 2;
      const r = simplify(points, mid);
      if (r.length <= maxPoints) {
        eps = mid;
        result = r;
      } else {
        tooFine = mid;
      }
    }
  }

  return result.map(roundCoord);
}

export function parseLatLon(input: string): Coord | null {
  const m = input.trim().match(/^(-?\d+(?:\.\d+)?)\s*,\s*(-?\d+(?:\.\d+)?)$/);
  if (!m) return null;
  const lat = Number.parseFloat(m[1]!);
  const lon = Number.parseFloat(m[2]!);
  if (!Number.isFinite(lat) || !Number.isFinite(lon)) return null;
  if (lat < -90 || lat > 90 || lon < -180 || lon > 180) return null;
  return [round5(lat), round5(lon)];
}

/** Bounding box covering Greater London + TfL outer zones (Heathrow, Reading, Shenfield, Gatwick) */
export function isGreaterLondon(coord: Coord): boolean {
  const [lat, lon] = coord;
  return lat >= 51.12 && lat <= 51.76 && lon >= -0.65 && lon <= 0.40;
}

/** Decode Google Encoded Polyline Algorithm Format */
export function decodeGooglePolyline(encoded: string): Coord[] {
  const points: Coord[] = [];
  let index = 0;
  let lat = 0;
  let lon = 0;

  while (index < encoded.length) {
    let shift = 0;
    let result = 0;
    let b: number;
    do {
      b = encoded.charCodeAt(index++) - 63;
      result |= (b & 0x1f) << shift;
      shift += 5;
    } while (b >= 0x20 && index < encoded.length);
    const dlat = (result & 1) !== 0 ? ~(result >> 1) : result >> 1;
    lat += dlat;

    shift = 0;
    result = 0;
    do {
      b = encoded.charCodeAt(index++) - 63;
      result |= (b & 0x1f) << shift;
      shift += 5;
    } while (b >= 0x20 && index < encoded.length);
    const dlon = (result & 1) !== 0 ? ~(result >> 1) : result >> 1;
    lon += dlon;

    points.push([round5(lat / 1e5), round5(lon / 1e5)]);
  }
  return points;
}
