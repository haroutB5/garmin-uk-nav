import fs from 'node:fs';
import path from 'node:path';

export interface ServerConfig {
  port: number;
  dataDir: string;
  watchApiToken: string;
  tflAppKey: string;
  googleMapsApiKey: string;
  publicBaseUrl: string;
  upstashRedisRestUrl: string;
  upstashRedisRestToken: string;
}

export const FALLBACK_DATA_DIR = '/tmp/uknav-data';

/**
 * Ensures a writable data directory. Uses `preferredDir` when writable (e.g. Docker `/data`
 * or local `./data`), and gracefully falls back to `/tmp/uknav-data` on read-only serverless
 * filesystems such as Vercel.
 */
export function resolveWritableDataDir(preferredDir: string): string {
  const candidate = path.resolve(preferredDir);
  try {
    fs.mkdirSync(candidate, { recursive: true });
    fs.accessSync(candidate, fs.constants.W_OK);
    return candidate;
  } catch {
    fs.mkdirSync(FALLBACK_DATA_DIR, { recursive: true });
    return FALLBACK_DATA_DIR;
  }
}

export function loadConfig(env: NodeJS.ProcessEnv = process.env): ServerConfig {
  const port = Number.parseInt(env.PORT ?? '3000', 10);
  const preferredDataDir = env.DATA_DIR ?? (env.VERCEL ? FALLBACK_DATA_DIR : './data');
  return {
    port: Number.isFinite(port) && port > 0 ? port : 3000,
    dataDir: resolveWritableDataDir(preferredDataDir),
    watchApiToken: (env.WATCH_API_TOKEN ?? '').trim(),
    tflAppKey: (env.TFL_APP_KEY ?? '').trim(),
    googleMapsApiKey: (env.GOOGLE_MAPS_API_KEY ?? '').trim(),
    publicBaseUrl: (env.PUBLIC_BASE_URL ?? '').trim().replace(/\/+$/, ''),
    upstashRedisRestUrl: (env.UPSTASH_REDIS_REST_URL ?? env.KV_REST_API_URL ?? '').trim().replace(/\/+$/, ''),
    upstashRedisRestToken: (env.UPSTASH_REDIS_REST_TOKEN ?? env.KV_REST_API_TOKEN ?? '').trim(),
  };
}
