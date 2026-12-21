import crypto from 'node:crypto';
import fs from 'node:fs/promises';
import path from 'node:path';

/** Writes beside the target and renames, so a reader never sees half a file. */
export async function writeFileAtomic(file: string, data: string | Uint8Array): Promise<void> {
  await fs.mkdir(path.dirname(file), { recursive: true });
  const tmp = `${file}.${crypto.randomBytes(4).toString('hex')}.tmp`;
  try {
    await fs.writeFile(tmp, data);
    await fs.rename(tmp, file);
  } catch (err) {
    await fs.unlink(tmp).catch(() => {});
    throw err;
  }
}

/** Map caches under the data folder; the SQLite files beside them are never touched. */
export const MAP_CACHE_DIRS = ['tiles', 'vtiles', 'corridor'] as const;

export interface PruneLimits {
  maxAgeMs: number;
  maxBytes: number;
}

/** Deletes cached map files that are too old, then the oldest until the rest fits. */
export async function pruneMapCaches(dataDir: string, limits: PruneLimits, now = Date.now()): Promise<number> {
  const kept: Array<{ file: string; at: number; size: number }> = [];
  let removed = 0;
  const drop = async (file: string) => {
    try {
      await fs.unlink(file);
      removed++;
    } catch {
      // already gone
    }
  };
  for (const dir of MAP_CACHE_DIRS) {
    const root = path.join(dataDir, dir);
    const names = await fs.readdir(root, { recursive: true, withFileTypes: true }).catch(() => []);
    for (const entry of names) {
      if (!entry.isFile()) continue;
      const file = path.join(entry.parentPath, entry.name);
      const st = await fs.stat(file).catch(() => null);
      if (!st) continue;
      if (now - st.mtimeMs > limits.maxAgeMs) await drop(file);
      else kept.push({ file, at: st.mtimeMs, size: st.size });
    }
  }
  let total = kept.reduce((sum, f) => sum + f.size, 0);
  kept.sort((a, b) => a.at - b.at);
  for (const f of kept) {
    if (total <= limits.maxBytes) break;
    await drop(f.file);
    total -= f.size;
  }
  return removed;
}
