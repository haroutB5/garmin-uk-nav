import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { afterEach, describe, expect, it } from 'vitest';
import { _cellCacheSize, _resetCorridorCaches, getCell } from '../src/corridor.js';
import { pruneMapCaches, writeFileAtomic } from '../src/fsutil.js';
import { withBackup } from '../src/providers/planner.js';
import { collectStrategies } from '../src/providers/tfl.js';
import { capTurns, makeTurn } from '../src/turns.js';
import type { WalkTurn } from '../src/types.js';

const wait = <T>(ms: number, v: T) => new Promise<T>((r) => setTimeout(() => r(v), ms));
const fail = (ms: number) => wait(ms, 0).then((): never => { throw new Error('down'); });

const dirs: string[] = [];
afterEach(async () => {
  while (dirs.length) await fs.rm(dirs.pop()!, { recursive: true, force: true });
});
async function tempDir(): Promise<string> {
  const d = await fs.mkdtemp(path.join(os.tmpdir(), 'uknav-r10u-'));
  dirs.push(d);
  return d;
}

describe('capTurns', () => {
  it('drops straight-on steps before real turns and keeps the distance', () => {
    const turns: WalkTurn[] = Array.from({ length: 50 }, (_, i) =>
      i === 0 ? makeTurn(51.5, -0.1, 'dep', '', '', 10)
        : i === 49 ? makeTurn(51.6, -0.1, 'arr', '', 'End', 0)
          : makeTurn(51.5 + i / 1000, -0.1, i % 3 ? 'turn' : 'cont', i % 3 ? 'l' : 's', 'X Road', 10),
    );
    const out = capTurns(turns, 34);
    expect(out).toHaveLength(34);
    expect(out[0]![4]).toBe('dep');
    expect(out.at(-1)![4]).toBe('arr');
    expect(out.filter((t) => t[4] === 'turn')).toHaveLength(32);
    expect(out.reduce((s, t) => s + t[3], 0)).toBe(490);
  });
});

describe('collectStrategies', () => {
  it('does not wait for a slow search once another has routes', async () => {
    const t0 = Date.now();
    expect(await collectStrategies([wait(5, ['a']), wait(400, ['b']), wait(20, ['c'])], 40)).toEqual([['a'], [], ['c']]);
    expect(Date.now() - t0).toBeLessThan(200);
  });
  it('an empty answer does not start the clock', async () => {
    expect(await collectStrategies([wait(1, [] as string[]), wait(60, ['b'])], 10)).toEqual([[], ['b']]);
  });
  it('throws only when nothing was found and something broke', async () => {
    expect(await collectStrategies([fail(1), wait(5, ['b'])], 10)).toEqual([[], ['b']]);
    expect(await collectStrategies([wait(1, []), wait(1, [])], 10)).toEqual([[], []]);
    await expect(collectStrategies([fail(1), wait(5, [])], 10)).rejects.toThrow();
  });
});

describe('withBackup', () => {
  it('starts the second router only when the first is slow, empty or broken', async () => {
    let started = 0;
    const backup = () => { started++; return wait(5, ['backup']); };
    expect(await withBackup(wait(5, ['main']), backup, 50)).toEqual(['main']);
    expect(started).toBe(0);
    expect(await withBackup(wait(300, ['main']), backup, 10)).toEqual(['backup']);
    expect(await withBackup(wait(1, [] as string[]), backup, 50)).toEqual(['backup']);
    expect(await withBackup(fail(1), backup, 50)).toEqual(['backup']);
    expect(await withBackup(wait(40, ['main']), () => fail(1), 10)).toEqual(['main']);
  });
});

describe('map caches', () => {
  it('keeps at most 2000 cells in memory when they come from disk', async () => {
    _resetCorridorCaches();
    const dataDir = await tempDir();
    // Learn where cells live by building one from an empty source tile.
    const noTiles: typeof fetch = async (u) =>
      String(u).endsWith('/planet') ? Response.json({ tiles: ['https://t.test/{z}/{x}/{y}.pbf'] }) : new Response(new Uint8Array(0));
    await getCell(65_000, 43_000, { dataDir, fetchImpl: noTiles });
    const root = path.join(dataDir, 'corridor');
    const [version] = await fs.readdir(root);
    const [first] = await fs.readdir(path.join(root, version!));
    for (let i = 0; i < 2100; i++) {
      await fs.writeFile(path.join(root, version!, first!.replace('65000', String(66_000 + i))), '{"e":"","l":[]}');
    }
    for (let i = 0; i < 2100; i++) await getCell(66_000 + i, 43_000, { dataDir, fetchImpl: noTiles });
    expect(_cellCacheSize()).toBeLessThanOrEqual(2000);
  });

  it('prunes old and excess map files and never the database', async () => {
    const dir = await tempDir();
    const now = Date.now();
    const put = async (name: string, ageDays: number, size: number) => {
      const f = path.join(dir, name);
      await writeFileAtomic(f, 'x'.repeat(size));
      await fs.utimes(f, new Date(now - ageDays * 86400000), new Date(now - ageDays * 86400000));
    };
    await put('uknav.db', 400, 5000);
    await put('tiles/osm/1/1/1.png', 90, 10);
    await put('vtiles/14/1/1.pbf', 20, 600);
    await put('corridor/v/1_1.json', 1, 600);
    expect(await pruneMapCaches(dir, { maxAgeMs: 60 * 86400000, maxBytes: 1000 }, now)).toBe(2);
    expect((await fs.readdir(dir, { recursive: true })).filter((f) => /\.\w+$/.test(f)).sort()).toEqual(['corridor/v/1_1.json', 'uknav.db']);
  });
});
