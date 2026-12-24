import fs from 'node:fs/promises';
import path from 'node:path';
import sharp, { type Sharp } from 'sharp';
import { signMapTile } from './auth.js';
import { BYTE_BUDGETS } from './budget.js';
import { writeFileAtomic } from './fsutil.js';
import { computeTileViewport, projectToTilePixel } from './geo.js';
import type { BBox, Coord, StoredTrip, TileDescriptor } from './types.js';

export function clampTileSize(val: number | undefined, fallback = 454): number {
  if (!Number.isFinite(val)) return fallback;
  return Math.max(128, Math.min(800, Math.round(val!)));
}

export function clampTileColors(val: number | undefined, fallback = 64): number {
  if (!Number.isFinite(val)) return fallback;
  return Math.max(16, Math.min(128, Math.round(val!)));
}

export function buildTripTileDescriptors(
  tripId: string,
  stored: StoredTrip,
  w: number,
  h: number,
  colors: number,
  watchApiToken: string,
): TileDescriptor[] {
  const width = clampTileSize(w, 454);
  const height = clampTileSize(h, 454);
  const paletteColors = clampTileColors(colors, 64);

  return stored.tileTargets.slice(0, 5).map((target) => {
    const vp = computeTileViewport(target.points, width, height);
    const sig = signMapTile(watchApiToken, tripId, target.id, width, height, paletteColors);
    const sigPart = sig ? `&t=${sig}` : '';
    return {
      id: target.id,
      lbl: target.lbl,
      leg: target.leg,
      bbox: vp.bbox,
      url: `/api/map-tile?tripId=${encodeURIComponent(tripId)}&tileId=${encodeURIComponent(target.id)}&w=${width}&h=${height}&colors=${paletteColors}${sigPart}`,
    };
  });
}

export interface TileRenderOptions {
  dataDir: string;
  fetchImpl?: typeof fetch;
}

const PNG_MAGIC = Buffer.from([0x89, 0x50, 0x4e, 0x47]);

function isPngBuffer(buf: Buffer): boolean {
  return buf.length >= 8 && buf.subarray(0, 4).equals(PNG_MAGIC);
}

const DEFAULT_TILE_URL = 'https://tile.openstreetmap.org/{z}/{x}/{y}.png';

function getTileUrlTemplate(): string {
  const envUrl = process.env.MAP_TILE_URL_TEMPLATE?.trim();
  return envUrl && envUrl.includes('{z}') && envUrl.includes('{x}') && envUrl.includes('{y}')
    ? envUrl
    : DEFAULT_TILE_URL;
}

export function shouldDarkTransformBase(): boolean {
  const flag = process.env.MAP_TILE_DARK_TRANSFORM?.trim().toLowerCase();
  if (flag === 'false' || flag === '0') return false;
  if (flag === 'true' || flag === '1') return true;
  // Default: apply dark transform for standard OSM light tiles, skip if custom dark template supplied
  return !process.env.MAP_TILE_URL_TEMPLATE?.trim();
}

export async function fetchOrCacheBaseTile(
  z: number,
  x: number,
  y: number,
  dataDir: string,
  fetchImpl: typeof fetch,
  source?: { template: string; cacheName: string },
): Promise<Buffer | null> {
  const cacheName = source?.cacheName ?? 'osm';
  const cachePath = path.join(dataDir, 'tiles', cacheName, String(z), String(x), `${y}.png`);

  // 1. Check local disk cache
  try {
    const cached = await fs.readFile(cachePath);
    if (isPngBuffer(cached)) {
      return cached;
    }
  } catch {
    // Cache miss
  }

  // 2. Fetch from OpenStreetMap (or custom configured raster tile server)
  const url = (source?.template ?? getTileUrlTemplate())
    .replace('{s}', 'abcd'[(x + y) % 4]!)
    .replace('{z}', String(z))
    .replace('{x}', String(x))
    .replace('{y}', String(y));
  try {
    const res = await fetchImpl(url, {
      headers: {
        'User-Agent': 'garmin-uk-nav/0.1.0 (https://github.com/haroutB5/garmin-uk-nav)',
        Accept: 'image/png',
      },
      signal: AbortSignal.timeout(6000),
    });
    if (!res.ok) return null;
    const arrBuf = await res.arrayBuffer();
    const buf = Buffer.from(arrBuf);
    if (!isPngBuffer(buf)) return null;

    // Persist to local disk cache (best effort)
    try {
      await writeFileAtomic(cachePath, buf);
    } catch {
      // Ignore disk cache write errors on constrained/read-only filesystems
    }
    return buf;
  } catch {
    return null;
  }
}

/** Active walking leg colour in Navigate (bright cyan reads well on the dark base map). */
export const NAV_WALK_COLOR = '22D3EE';

export interface OverlayOptions {
  /** Black out the corners outside a round screen (only for full-screen square tiles). Default true. */
  roundMask?: boolean;
  /** Navigate: draw this leg bold (walking legs solid cyan), the others thin and dim. */
  focusLeg?: number;
  /**
   * Lay the 72 % dark wash over the base map (default true, for the light overview
   * tiles). Navigate grades its base itself, and the wash made it too dim to read.
   */
  dimBase?: boolean;
}

export function buildRouteOverlaySvg(
  stored: StoredTrip | null,
  bbox: BBox,
  w: number,
  h: number,
  drawFallbackGrid: boolean,
  opts: OverlayOptions = {},
): Buffer {
  const parts: string[] = [
    `<svg xmlns="http://www.w3.org/2000/svg" width="${w}" height="${h}" viewBox="0 0 ${w} ${h}">`,
  ];

  // Deepen the monochrome base map into crisp AMOLED obsidian dark behind route lines
  if (!drawFallbackGrid && shouldDarkTransformBase() && opts.dimBase !== false) {
    parts.push(`<rect x="0" y="0" width="${w}" height="${h}" fill="#05080F" fill-opacity="0.72"/>`);
  }

  // Subtle dark grid if upstream Carto tiles were unavailable
  if (drawFallbackGrid) {
    const step = Math.max(36, Math.round(Math.min(w, h) / 8));
    for (let x = step; x < w; x += step) {
      parts.push(`<line x1="${x}" y1="0" x2="${x}" y2="${h}" stroke="#16202C" stroke-width="1"/>`);
    }
    for (let y = step; y < h; y += step) {
      parts.push(`<line x1="0" y1="${y}" x2="${w}" y2="${y}" stroke="#16202C" stroke-width="1"/>`);
    }
  }

  const scale = Math.max(0.75, Math.min(1.2, Math.min(w, h) / 360));
  const casingWidth = (6.8 * scale).toFixed(1);
  const transitWidth = (4.2 * scale).toFixed(1);
  const walkWidth = (3.2 * scale).toFixed(1);

  if (!stored) {
    parts.push('</svg>');
    return Buffer.from(parts.join(''), 'utf8');
  }

  const focus = opts.focusLeg;
  const hasFocus = typeof focus === 'number' && focus >= 0 && focus < stored.legGeos.length;
  // Draw route polylines per leg (the focused leg last, on top)
  const order = stored.legGeos.map((_, i) => i);
  if (hasFocus) {
    order.splice(order.indexOf(focus), 1);
    order.push(focus);
  }
  for (const li of order) {
    const lg = stored.legGeos[li]!;
    if (lg.poly.length < 2) continue;
    const ptsStr = lg.poly
      .map(([lat, lon]) => {
        const [x, y] = projectToTilePixel(lat, lon, bbox, w, h);
        return `${x.toFixed(1)},${y.toFixed(1)}`;
      })
      .join(' ');

    const isWalk = lg.m === 'walk' || lg.m === 'cycle';
    const isFocus = hasFocus && li === focus;
    const dim = hasFocus && !isFocus;
    const dash = isWalk && !isFocus ? ` stroke-dasharray="${(6 * scale).toFixed(1)} ${(5 * scale).toFixed(1)}"` : '';
    let strokeW = isWalk ? walkWidth : transitWidth;
    let color = /^[0-9A-F]{6}$/i.test(lg.c) ? lg.c : '0098D4';
    if (isFocus) {
      strokeW = (6.2 * scale).toFixed(1);
      if (isWalk) color = NAV_WALK_COLOR;
    } else if (dim) {
      strokeW = (2.6 * scale).toFixed(1);
    }

    // Dark outer casing for crisp AMOLED contrast
    parts.push(
      `<polyline points="${ptsStr}" fill="none" stroke="#05080D" stroke-width="${isFocus ? (9.6 * scale).toFixed(1) : casingWidth}" stroke-linecap="round" stroke-linejoin="round"${dash}/>`,
    );
    parts.push(
      `<polyline points="${ptsStr}" fill="none" stroke="#${color}" stroke-width="${strokeW}" stroke-linecap="round" stroke-linejoin="round"${dash}${dim ? ' stroke-opacity="0.55"' : ''}/>`,
    );
  }

  // Markers: start (green), interchanges (amber), end (coral-red)
  const firstStart: Coord | undefined = stored.legGeos[0]?.start ?? stored.trip.poly[0];
  const lastEnd: Coord | undefined =
    stored.legGeos[stored.legGeos.length - 1]?.end ??
    stored.trip.poly[stored.trip.poly.length - 1];

  const rInterchange = (5.0 * scale).toFixed(1);
  const rEnd = (7.2 * scale).toFixed(1);
  const rInner = (2.8 * scale).toFixed(1);

  for (let i = 1; i < stored.legGeos.length; i++) {
    const pt = stored.legGeos[i]?.start;
    if (!pt) continue;
    const [x, y] = projectToTilePixel(pt[0], pt[1], bbox, w, h);
    if (x < -12 || x > w + 12 || y < -12 || y > h + 12) continue;
    parts.push(
      `<circle cx="${x.toFixed(1)}" cy="${y.toFixed(1)}" r="${rInterchange}" fill="#0B1117" stroke="#F8FAFC" stroke-width="2.2"/>`,
    );
    parts.push(
      `<circle cx="${x.toFixed(1)}" cy="${y.toFixed(1)}" r="${(2.2 * scale).toFixed(1)}" fill="#F59E0B"/>`,
    );
  }

  if (firstStart) {
    const [x, y] = projectToTilePixel(firstStart[0], firstStart[1], bbox, w, h);
    if (x >= -14 && x <= w + 14 && y >= -14 && y <= h + 14) {
      parts.push(
        `<circle cx="${x.toFixed(1)}" cy="${y.toFixed(1)}" r="${rEnd}" fill="#22C55E" stroke="#FFFFFF" stroke-width="2.4"/>`,
      );
    }
  }

  if (lastEnd) {
    const [x, y] = projectToTilePixel(lastEnd[0], lastEnd[1], bbox, w, h);
    if (x >= -14 && x <= w + 14 && y >= -14 && y <= h + 14) {
      parts.push(
        `<circle cx="${x.toFixed(1)}" cy="${y.toFixed(1)}" r="${rEnd}" fill="#F43F5E" stroke="#FFFFFF" stroke-width="2.4"/>`,
      );
      parts.push(
        `<circle cx="${x.toFixed(1)}" cy="${y.toFixed(1)}" r="${rInner}" fill="#0B1117"/>`,
      );
    }
  }

  // Mask invisible square corners outside the round watch bezel to pure black
  // (saves ~22% PNG bytes over Bluetooth on Venu 3 & Forerunner).
  if (w === h && opts.roundMask !== false) {
    const r = (w / 2).toFixed(1);
    const d = w.toFixed(1);
    parts.push(
      `<path fill="#000000" fill-rule="evenodd" d="M0 0 H${w} V${h} H0 Z M${r} ${r} m-${r} 0 a${r} ${r} 0 1 0 ${d} 0 a${r} ${r} 0 1 0 -${d} 0"/>`,
    );
  }

  parts.push('</svg>');
  return Buffer.from(parts.join(''), 'utf8');
}

export async function renderTripMapTile(
  stored: StoredTrip,
  tileId: string,
  rawW: number,
  rawH: number,
  rawColors: number,
  options: TileRenderOptions,
): Promise<{ png: Buffer; bbox: BBox } | null> {
  const target = stored.tileTargets.find((t) => t.id === tileId);
  if (!target) return null;

  const w = clampTileSize(rawW, 454);
  const h = clampTileSize(rawH, 454);
  const colors = clampTileColors(rawColors, 64);
  const fetchImpl = options.fetchImpl ?? fetch;

  const vp = computeTileViewport(target.points, w, h);
  const { zoom, originX, originY, bbox } = vp;

  const txMin = Math.floor(originX / 256);
  const txMax = Math.floor((originX + w - 1) / 256);
  const tyMin = Math.floor(originY / 256);
  const tyMax = Math.floor((originY + h - 1) / 256);
  const numTiles = Math.pow(2, zoom);

  const cols = txMax - txMin + 1;
  const rows = tyMax - tyMin + 1;
  const gridW = cols * 256;
  const gridH = rows * 256;

  // Fetch intersecting Carto tiles concurrently
  const tileJobs: Array<Promise<{ input: Buffer; left: number; top: number } | null>> = [];
  let totalExpected = 0;

  for (let ty = tyMin; ty <= tyMax; ty++) {
    if (ty < 0 || ty >= numTiles) continue;
    for (let tx = txMin; tx <= txMax; tx++) {
      totalExpected++;
      const wrappedX = ((tx % numTiles) + numTiles) % numTiles;
      const left = (tx - txMin) * 256;
      const top = (ty - tyMin) * 256;
      tileJobs.push(
        fetchOrCacheBaseTile(zoom, wrappedX, ty, options.dataDir, fetchImpl).then((buf) =>
          buf ? { input: buf, left, top } : null,
        ),
      );
    }
  }

  const fetched = (await Promise.all(tileJobs)).filter(
    (item): item is { input: Buffer; left: number; top: number } => item !== null,
  );
  const anyMissing = fetched.length < totalExpected;

  // Build dark base canvas, composite available OSM tiles, extract exact w x h crop
  let baseCanvas = sharp({
    create: {
      width: gridW,
      height: gridH,
      channels: 4,
      background: { r: 11, g: 17, b: 23, alpha: 1 },
    },
  });

  if (fetched.length > 0) {
    // sharp crops before it composites inside one pipeline, which would shift the map
    // under the route, so finish the grid first.
    baseCanvas = sharp(await baseCanvas.composite(fetched).png({ compressionLevel: 1 }).toBuffer());
  }

  let croppedPipeline = baseCanvas.extract({
    left: Math.max(0, originX - txMin * 256),
    top: Math.max(0, originY - tyMin * 256),
    width: w,
    height: h,
  });

  // Transform standard light OSM tiles into crisp 4-tone monochrome AMOLED dark slate
  // BEFORE overlaying bright transit polylines so:
  // 1) Base map compresses tightly (< 35 KB PNG even for dense central London at 454x454)
  // 2) Vibrant transit lines & start/end markers keep dedicated colour palette slots.
  let baseForComposite: Buffer;
  if (fetched.length > 0 && shouldDarkTransformBase()) {
    baseForComposite = await croppedPipeline
      .grayscale()
      .negate({ alpha: false })
      .linear(0.45, -18)
      .png({ palette: true, colours: 4, dither: 0, compressionLevel: 6 })
      .toBuffer();
  } else {
    baseForComposite = await croppedPipeline.png({ compressionLevel: 6 }).toBuffer();
  }

  const overlaySvg = buildRouteOverlaySvg(stored, bbox, w, h, anyMissing);

  const composited = sharp(baseForComposite)
    .toColourspace('srgb')
    .ensureAlpha()
    .composite([{ input: overlaySvg, top: 0, left: 0 }]);

  // Quantize to requested palette size, stepping down automatically if needed to guarantee <= 35 KB
  const colorSteps = [Math.min(colors, 32), Math.min(colors, 24), 16, 12];
  let png: Buffer = Buffer.alloc(0);

  const quantize = (pipeline: Sharp, cCount: number) =>
    pipeline
      .clone()
      .png({ palette: true, colours: cCount, compressionLevel: 9, effort: 10, dither: 0 })
      .toBuffer();

  for (let i = 0; i < colorSteps.length; i++) {
    const cCount = colorSteps[i]!;
    if (i > 0 && cCount === colorSteps[i - 1]) continue;
    png = await quantize(composited, cCount);
    if (png.byteLength <= BYTE_BUDGETS.mapTile) {
      break;
    }
  }

  // Dense areas (central London at low zoom) can still exceed the budget: soften the
  // base map's fine street/label texture, then re-overlay the crisp route and markers.
  // A median filter drops speckle and small label glyphs but keeps street edges.
  for (const size of [3, 5, 7]) {
    if (png.byteLength <= BYTE_BUDGETS.mapTile) break;
    const softBase = await sharp(baseForComposite)
      .median(size)
      .png({ palette: true, colours: 4, dither: 0 })
      .toBuffer();
    const softened = sharp(softBase)
      .toColourspace('srgb')
      .ensureAlpha()
      .composite([{ input: overlaySvg, top: 0, left: 0 }]);
    png = await quantize(softened, 12);
  }

  return { png, bbox };
}
