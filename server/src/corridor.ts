// Navigate corridor map: the street geometry around a trip's walking legs, sent
// to the watch once at Start (and with a reroute) so walking needs no network.
//
// Cells are z17 slippy-map tiles (~190 m square in London). Points inside a cell
// are z17 world pixels relative to the cell's corner (0..256), which is exactly
// one screen pixel in Navigate's zoom, so the watch draws them unscaled.
// Each cell is one ASCII string: Google-polyline style zig-zag varints (5 bits
// per char, chars 63..126) laid out as  cls n x0 y0 dx1 dy1 ... per line.
// Street names (0.3.2): a second string per cell in the same layout, where the
// first number is an index into the page's name table `nm` instead of a class.
//
// Source: OpenFreeMap's OpenMapTiles vector tiles (OSM data, z14), cached on disk.
import fs from 'node:fs/promises';
import path from 'node:path';
import { writeFileAtomic } from './fsutil.js';
import { readMvtLayer } from './mvt.js';
import { shortStreet } from './turns.js';
import type { Coord, StoredTrip } from './types.js';

export const CELL_Z = Number(process.env.CORRIDOR_CELL_Z ?? 17);
const SRC_Z = 14;
const SUB = 1 << (CELL_Z - SRC_Z); // 4 x 4 cells per source tile
export const CELL_PX = 256 << (17 - CELL_Z); // z17 pixels per cell
export const CORRIDOR_BUFFER_M = Number(process.env.CORRIDOR_BUFFER_M ?? 220);
export const CORRIDOR_PAGE_BYTES = 14 * 1024; // = BYTE_BUDGETS.corridorPage
const SIMPLIFY_PX = Number(process.env.CORRIDOR_EPS ?? 1.5);
/** Label lines only place text, so they are simplified harder. */
const LABEL_SIMPLIFY_PX = 4;
const CACHE_VERSION = `c3-z${CELL_Z}-e${SIMPLIFY_PX}-s${process.env.CORRIDOR_SERVICE ?? 0}`;

/** Line classes on the watch: 0 major road, 1 minor road, 2 path/footway, 3 railway. */
export function lineClass(props: Record<string, string | number | boolean>): number | null {
  const cls = String(props.class ?? '');
  const sub = String(props.subclass ?? '');
  if (props.brunnel === 'tunnel') return null;
  switch (cls) {
    case 'motorway':
    case 'trunk':
    case 'primary':
    case 'secondary':
    case 'tertiary':
      return 0;
    case 'service':
      return process.env.CORRIDOR_SERVICE === '1' ? 1 : null;
    case 'minor':
    case 'busway':
    case 'raceway':
      return 1;
    case 'path':
      return sub === 'platform' ? null : 2;
    case 'track':
      return 2;
    case 'rail':
      return sub === 'rail' || sub === 'light_rail' ? 3 : null;
    default:
      return null;
  }
}

/**
 * The short name to label a street with on the watch ("Park Lane" -> "Park Ln"),
 * or null for lines that never get a label (railways, tunnels, refs like "590").
 */
export function labelName(props: Record<string, string | number | boolean>): string | null {
  const cls = String(props.class ?? '');
  if (props.brunnel === 'tunnel') return null;
  if (!['motorway', 'trunk', 'primary', 'secondary', 'tertiary', 'minor', 'path', 'pedestrian'].includes(cls)) return null;
  if (String(props.subclass ?? '') === 'platform') return null;
  const raw = String(props.name ?? props['name:latin'] ?? props.name_en ?? '').trim();
  if (!raw || /^[A-Z]?\d+[a-z]?$/i.test(raw)) return null;
  const s = shortStreet(raw);
  return s && s !== 'Station entrance' && s !== 'Station exit' ? s : null;
}

// ---------------------------------------------------------------------------
// Tile maths
// ---------------------------------------------------------------------------

export function lonToWorld(lon: number, z: number): number {
  return ((lon + 180) / 360) * 2 ** z;
}

export function latToWorld(lat: number, z: number): number {
  const r = (lat * Math.PI) / 180;
  return ((1 - Math.log(Math.tan(r) + 1 / Math.cos(r)) / Math.PI) / 2) * 2 ** z;
}

export function cellKey(cx: number, cy: number): string {
  return `${cx.toString(36)}.${cy.toString(36)}`;
}

export function parseCellKeys(s: string | undefined): Set<string> {
  const out = new Set<string>();
  for (const k of (s ?? '').split(',')) {
    const t = k.trim().toLowerCase();
    if (/^[0-9a-z]{1,6}\.[0-9a-z]{1,6}$/.test(t)) out.add(t);
    if (out.size >= 200) break;
  }
  return out;
}

/**
 * z16 cells within `bufferM` of a polyline, in walking order. Samples the line
 * every ~25 m and adds every cell whose square comes within the buffer.
 */
export function cellsAlong(poly: Coord[], bufferM = CORRIDOR_BUFFER_M): Array<[number, number]> {
  const out: Array<[number, number]> = [];
  const seen = new Set<string>();
  if (poly.length === 0) return out;
  const add = (lat: number, lon: number) => {
    const mPerCell = (40075016.7 * Math.cos((lat * Math.PI) / 180)) / 2 ** CELL_Z;
    const r = bufferM / mPerCell; // buffer in cell units
    const wx = lonToWorld(lon, CELL_Z);
    const wy = latToWorld(lat, CELL_Z);
    const x0 = Math.floor(wx - r);
    const x1 = Math.floor(wx + r);
    const y0 = Math.floor(wy - r);
    const y1 = Math.floor(wy + r);
    // Nearest first, so a page cut keeps the cells under the walker.
    const cand: Array<[number, number, number]> = [];
    for (let cy = y0; cy <= y1; cy++) {
      for (let cx = x0; cx <= x1; cx++) {
        const dx = wx < cx ? cx - wx : wx > cx + 1 ? wx - cx - 1 : 0;
        const dy = wy < cy ? cy - wy : wy > cy + 1 ? wy - cy - 1 : 0;
        const d = Math.hypot(dx, dy);
        if (d <= r) cand.push([cx, cy, d]);
      }
    }
    cand.sort((a, b) => a[2] - b[2]);
    for (const [cx, cy] of cand) {
      const k = cellKey(cx, cy);
      if (!seen.has(k)) {
        seen.add(k);
        out.push([cx, cy]);
      }
    }
  };
  add(poly[0]![0], poly[0]![1]);
  for (let i = 1; i < poly.length; i++) {
    const a = poly[i - 1]!;
    const b = poly[i]!;
    const dLat = (b[0] - a[0]) * 111320;
    const dLon = (b[1] - a[1]) * 111320 * Math.cos((a[0] * Math.PI) / 180);
    const steps = Math.max(1, Math.ceil(Math.hypot(dLat, dLon) / 25));
    for (let s = 1; s <= steps; s++) {
      const f = s / steps;
      add(a[0] + (b[0] - a[0]) * f, a[1] + (b[1] - a[1]) * f);
    }
  }
  return out;
}

/** Cells for the trip's walking (and cycling) legs, from `fromLeg` on, in trip order. */
export function corridorCellsForTrip(stored: StoredTrip, fromLeg = 0): Array<[number, number]> {
  const out: Array<[number, number]> = [];
  const seen = new Set<string>();
  stored.legGeos.forEach((lg, i) => {
    if (i < fromLeg || (lg.m !== 'walk' && lg.m !== 'cycle') || lg.poly.length < 2) return;
    for (const c of cellsAlong(lg.poly)) {
      const k = cellKey(c[0], c[1]);
      if (!seen.has(k)) {
        seen.add(k);
        out.push(c);
      }
    }
  });
  return out;
}

// ---------------------------------------------------------------------------
// Geometry: clip, simplify, encode
// ---------------------------------------------------------------------------

type Pt = [number, number];

/** Clip a polyline to the axis-aligned box [0,size]^2 (Liang-Barsky per segment). */
export function clipLine(line: Pt[], size: number): Pt[][] {
  const out: Pt[][] = [];
  let cur: Pt[] | null = null;
  for (let i = 1; i < line.length; i++) {
    const [x0, y0] = line[i - 1]!;
    const [x1, y1] = line[i]!;
    const dx = x1 - x0;
    const dy = y1 - y0;
    let t0 = 0;
    let t1 = 1;
    let ok = true;
    const p = [-dx, dx, -dy, dy];
    const q = [x0, size - x0, y0, size - y0];
    for (let k = 0; k < 4 && ok; k++) {
      if (p[k] === 0) {
        if (q[k]! < 0) ok = false;
      } else {
        const r = q[k]! / p[k]!;
        if (p[k]! < 0) {
          if (r > t1) ok = false;
          else if (r > t0) t0 = r;
        } else {
          if (r < t0) ok = false;
          else if (r < t1) t1 = r;
        }
      }
    }
    if (!ok) {
      cur = null;
      continue;
    }
    const a: Pt = [x0 + t0 * dx, y0 + t0 * dy];
    const b: Pt = [x0 + t1 * dx, y0 + t1 * dy];
    if (!cur || t0 > 0) {
      cur = [a];
      out.push(cur);
    }
    cur.push(b);
    if (t1 < 1) cur = null;
  }
  return out.filter((l) => l.length >= 2);
}

function segDist(p: Pt, a: Pt, b: Pt): number {
  const dx = b[0] - a[0];
  const dy = b[1] - a[1];
  const l2 = dx * dx + dy * dy;
  const t = l2 === 0 ? 0 : Math.max(0, Math.min(1, ((p[0] - a[0]) * dx + (p[1] - a[1]) * dy) / l2));
  return Math.hypot(p[0] - a[0] - t * dx, p[1] - a[1] - t * dy);
}

export function simplifyPx(pts: Pt[], eps = SIMPLIFY_PX): Pt[] {
  if (pts.length <= 2) return pts;
  const keep = new Uint8Array(pts.length);
  keep[0] = 1;
  keep[pts.length - 1] = 1;
  const stack: Array<[number, number]> = [[0, pts.length - 1]];
  while (stack.length) {
    const [s, e] = stack.pop()!;
    let md = -1;
    let mi = -1;
    for (let i = s + 1; i < e; i++) {
      const d = segDist(pts[i]!, pts[s]!, pts[e]!);
      if (d > md) {
        md = d;
        mi = i;
      }
    }
    if (md > eps && mi > 0) {
      keep[mi] = 1;
      stack.push([s, mi], [mi, e]);
    }
  }
  return pts.filter((_, i) => keep[i]);
}

function encInt(v: number, out: string[]): void {
  let n = v < 0 ? ~(v << 1) : v << 1;
  while (n >= 0x20) {
    out.push(String.fromCharCode((0x20 | (n & 0x1f)) + 63));
    n >>= 5;
  }
  out.push(String.fromCharCode(n + 63));
}

/** Encode lines (cell pixels, already rounded) as one string. */
export function encodeCellLines(lines: Array<{ cls: number; pts: Pt[] }>): string {
  const out: string[] = [];
  for (const l of lines) {
    if (l.pts.length < 2) continue;
    encInt(l.cls, out);
    encInt(l.pts.length, out);
    let px = 0;
    let py = 0;
    for (const [x, y] of l.pts) {
      encInt(x - px, out);
      encInt(y - py, out);
      px = x;
      py = y;
    }
  }
  return out.join('');
}

/** Inverse of encodeCellLines (tests, and the reference for the watch decoder). */
export function decodeCellLines(s: string): Array<{ cls: number; pts: Pt[] }> {
  let i = 0;
  const next = (): number => {
    let result = 0;
    let shift = 0;
    let b: number;
    do {
      b = s.charCodeAt(i++) - 63;
      result |= (b & 0x1f) << shift;
      shift += 5;
    } while (b >= 0x20);
    return result & 1 ? ~(result >> 1) : result >> 1;
  };
  const out: Array<{ cls: number; pts: Pt[] }> = [];
  while (i < s.length) {
    const cls = next();
    const n = next();
    const pts: Pt[] = [];
    let x = 0;
    let y = 0;
    for (let k = 0; k < n; k++) {
      x += next();
      y += next();
      pts.push([x, y]);
    }
    out.push({ cls, pts });
  }
  return out;
}

export interface SrcLine {
  cls: number;
  /** Source-tile units (0..extent). */
  pts: Pt[];
}

export interface SrcLabel {
  name: string;
  pts: Pt[];
}

export interface Source {
  extent: number;
  lines: SrcLine[];
  labels: SrcLabel[];
}

/** Read the transportation lines (and street names) of one z14 vector tile. */
export function linesFromMvt(buf: Uint8Array): Source {
  const layer = readMvtLayer(buf, 'transportation', 2);
  if (!layer) return { extent: 4096, lines: [], labels: [] };
  const lines: SrcLine[] = [];
  // Wide classes first so the watch draws paths over roads.
  for (const f of layer.features) {
    const cls = lineClass(f.props);
    if (cls === null) continue;
    for (const l of f.lines) {
      if (l.length >= 2) lines.push({ cls, pts: l });
    }
  }
  lines.sort((a, b) => order(a.cls) - order(b.cls));
  const labels: SrcLabel[] = [];
  const names = readMvtLayer(buf, 'transportation_name', 2);
  if (names) {
    const k = layer.extent / names.extent;
    for (const f of names.features) {
      const name = labelName(f.props);
      if (!name) continue;
      for (const l of f.lines) {
        if (l.length >= 2) labels.push({ name, pts: l.map(([x, y]): Pt => [x * k, y * k]) });
      }
    }
  }
  return { extent: layer.extent, lines, labels };
}

function order(cls: number): number {
  return cls === 3 ? 0 : cls === 1 ? 1 : cls === 0 ? 2 : 3;
}

/** One cell: encoded street lines plus the named lines for labels (cell pixels). */
export interface CellData {
  e: string;
  l: Array<{ n: string; p: Pt[] }>;
}

function cutLines(pts: Pt[], sx: number, sy: number, span: number, k: number, eps: number): Pt[][] {
  const local = pts.map(([x, y]): Pt => [(x - sx * span) * k, (y - sy * span) * k]);
  const out: Pt[][] = [];
  for (const piece of clipLine(local, CELL_PX)) {
    const simp = simplifyPx(piece, eps);
    const rounded: Pt[] = [];
    for (const [x, y] of simp) {
      const rx = Math.round(x);
      const ry = Math.round(y);
      const prev = rounded[rounded.length - 1];
      if (!prev || prev[0] !== rx || prev[1] !== ry) rounded.push([rx, ry]);
    }
    if (rounded.length >= 2) out.push(rounded);
  }
  return out;
}

/** Cut one cell (sx, sy = its index inside the z14 tile) out of the source lines. */
export function cellFromSource(src: Source, sx: number, sy: number): CellData {
  const span = src.extent / SUB; // source units per cell
  const k = CELL_PX / span; // -> cell pixels
  const out: Array<{ cls: number; pts: Pt[] }> = [];
  for (const l of src.lines) {
    for (const pts of cutLines(l.pts, sx, sy, span, k, SIMPLIFY_PX)) out.push({ cls: l.cls, pts });
  }
  const labels: CellData['l'] = [];
  for (const l of src.labels ?? []) {
    for (const p of cutLines(l.pts, sx, sy, span, k, LABEL_SIMPLIFY_PX)) {
      // A label needs room: skip stubs shorter than ~40 px (30 m).
      let len = 0;
      for (let i = 1; i < p.length; i++) len += Math.hypot(p[i]![0] - p[i - 1]![0], p[i]![1] - p[i - 1]![1]);
      if (len >= 40) labels.push({ n: l.name, p });
    }
  }
  return { e: encodeCellLines(out), l: labels };
}

// ---------------------------------------------------------------------------
// Fetching and caching
// ---------------------------------------------------------------------------

export interface CorridorDeps {
  dataDir: string;
  fetchImpl?: typeof fetch;
}

const UA = 'garmin-uk-nav/0.5.1 (https://github.com/haroutB5/garmin-uk-nav)';
const DEFAULT_TILEJSON = 'https://tiles.openfreemap.org/planet';
let tileTemplate: { url: string; at: number } | null = null;
const srcCache = new Map<string, Promise<Source | null>>();
const cellCache = new Map<string, CellData>();

export function _resetCorridorCaches(): void {
  tileTemplate = null;
  srcCache.clear();
  cellCache.clear();
}

async function getTemplate(fetchImpl: typeof fetch): Promise<string | null> {
  const env = process.env.CORRIDOR_TILE_URL_TEMPLATE?.trim();
  if (env && env.includes('{z}')) return env;
  if (tileTemplate && Date.now() - tileTemplate.at < 6 * 3600 * 1000) return tileTemplate.url;
  try {
    const res = await fetchImpl(process.env.CORRIDOR_TILEJSON_URL?.trim() || DEFAULT_TILEJSON, {
      headers: { 'User-Agent': UA, Accept: 'application/json' },
      signal: AbortSignal.timeout(6000),
    });
    if (!res.ok) return tileTemplate?.url ?? null;
    const tj = (await res.json()) as { tiles?: string[] };
    const url = tj.tiles?.[0];
    if (!url || !url.includes('{z}')) return tileTemplate?.url ?? null;
    tileTemplate = { url, at: Date.now() };
    return url;
  } catch {
    return tileTemplate?.url ?? null;
  }
}

async function loadSource(tx: number, ty: number, deps: CorridorDeps): Promise<Source | null> {
  const fetchImpl = deps.fetchImpl ?? fetch;
  const file = path.join(deps.dataDir, 'vtiles', String(SRC_Z), String(tx), `${ty}.pbf`);
  let buf: Uint8Array | null = null;
  try {
    const st = await fs.stat(file);
    if (Date.now() - st.mtimeMs < 30 * 86400 * 1000) buf = new Uint8Array(await fs.readFile(file));
  } catch {
    // cache miss
  }
  if (!buf) {
    const tpl = await getTemplate(fetchImpl);
    if (!tpl) return null;
    const url = tpl.replace('{z}', String(SRC_Z)).replace('{x}', String(tx)).replace('{y}', String(ty));
    try {
      const res = await fetchImpl(url, { headers: { 'User-Agent': UA }, signal: AbortSignal.timeout(8000) });
      if (!res.ok) return null;
      buf = new Uint8Array(await res.arrayBuffer());
      try {
        await writeFileAtomic(file, buf);
      } catch {
        // read-only disk: memory only
      }
    } catch {
      return null;
    }
  }
  try {
    return linesFromMvt(buf);
  } catch {
    return null;
  }
}

/** Streets change slowly; rebuild a cell after a month, like its source tile. */
const CELL_MAX_AGE_MS = 30 * 86400 * 1000;
const MAX_MEMORY_CELLS = 2000;

function rememberCell(key: string, cd: CellData): void {
  cellCache.set(key, cd);
  if (cellCache.size > MAX_MEMORY_CELLS) cellCache.delete(cellCache.keys().next().value!);
}

export function _cellCacheSize(): number {
  return cellCache.size;
}

/** Encoded cell, or null when its source tile can't be fetched. */
export async function getCell(cx: number, cy: number, deps: CorridorDeps): Promise<CellData | null> {
  const key = cellKey(cx, cy);
  const mem = cellCache.get(key);
  if (mem !== undefined) return mem;
  const file = path.join(deps.dataDir, 'corridor', CACHE_VERSION, `${key}.json`);
  try {
    const st = await fs.stat(file);
    if (Date.now() - st.mtimeMs < CELL_MAX_AGE_MS) {
      const cd = JSON.parse(await fs.readFile(file, 'utf8')) as CellData;
      rememberCell(key, cd);
      return cd;
    }
  } catch {
    // build it
  }
  const tx = Math.floor(cx / SUB);
  const ty = Math.floor(cy / SUB);
  const sk = `${tx}/${ty}`;
  let p = srcCache.get(sk);
  if (!p) {
    p = loadSource(tx, ty, deps);
    srcCache.set(sk, p);
    if (srcCache.size > 12) srcCache.delete(srcCache.keys().next().value!);
  }
  const src = await p;
  if (!src) {
    srcCache.delete(sk);
    return null;
  }
  const enc = cellFromSource(src, cx - tx * SUB, cy - ty * SUB);
  rememberCell(key, enc);
  try {
    await writeFileAtomic(file, JSON.stringify(enc));
  } catch {
    // memory only
  }
  return enc;
}

export interface CorridorPage {
  /** Cell zoom (17). */
  z: number;
  /** [cellX, cellY, encoded lines, encoded label lines?] */
  c: Array<[number, number, string] | [number, number, string, string]>;
  /** Street names the label lines point into (deduplicated per page). */
  nm?: string[];
  /** 1 when more cells are left: ask again with the new `have`. */
  more: number;
  /** Cells that could not be built (source down); the watch falls back to raster tiles there. */
  miss?: number;
}

/**
 * Up to `maxBytes` of cells from `want` that the watch doesn't `have`, in order.
 */
export async function corridorPage(
  want: Array<[number, number]>,
  have: Set<string>,
  deps: CorridorDeps,
  maxBytes = CORRIDOR_PAGE_BYTES,
): Promise<CorridorPage> {
  const todo = want.filter(([x, y]) => !have.has(cellKey(x, y)));
  const page: CorridorPage = { z: CELL_Z, c: [], more: 0 };
  const names: string[] = [];
  const nameIdx = new Map<string, number>();
  // Reserve headroom for wrapper fields (`{"z":17,"c":[],"nm":[],"more":1,"miss":99}`).
  let bytes = 44;
  let miss = 0;
  const done = (): CorridorPage => {
    if (names.length) page.nm = names;
    if (miss) page.miss = miss;
    return page;
  };
  // Build in small parallel batches (cells of one source tile share a fetch).
  for (let i = 0; i < todo.length; i += 6) {
    const batch = todo.slice(i, i + 6);
    const cells = await Promise.all(batch.map(([x, y]) => getCell(x, y, deps)));
    for (let j = 0; j < batch.length; j++) {
      const cd = cells[j];
      const [x, y] = batch[j]!;
      if (cd === null || cd === undefined) {
        miss++;
        continue;
      }
      const newNames = cd.l.map((l) => l.n).filter((n, k, a) => !nameIdx.has(n) && a.indexOf(n) === k);
      const previewIdx = new Map(nameIdx);
      let nextIdx = names.length;
      for (const n of newNames) previewIdx.set(n, nextIdx++);
      const lab = encodeCellLines(cd.l.map((l) => ({ cls: previewIdx.get(l.n)!, pts: l.p })));
      const entry: [number, number, string] | [number, number, string, string] = lab ? [x, y, cd.e, lab] : [x, y, cd.e];
      // Exact JSON UTF-8 byte cost (accounts for `\\` escaping of ASCII 92 and UTF-8 names).
      const entryBytes = Buffer.byteLength(JSON.stringify(entry), 'utf8') + 1;
      const namesBytes = newNames.reduce((t, n) => t + Buffer.byteLength(JSON.stringify(n), 'utf8') + 1, 0);
      if (page.c.length > 0 && bytes + entryBytes + namesBytes > maxBytes) {
        page.more = 1;
        return done();
      }
      for (const n of newNames) nameIdx.set(n, names.push(n) - 1);
      page.c.push(entry);
      bytes += entryBytes + namesBytes;
    }
  }
  return done();
}
