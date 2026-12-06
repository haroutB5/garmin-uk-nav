import { describe, expect, it } from 'vitest';
import { loadConfig } from '../src/config.js';
import { isTrustedTileTemplate } from '../src/providers/localPoi.js';

describe('OpenFreeMap tile template pinning', () => {
  it('accepts https openfreemap.org templates', () => {
    expect(isTrustedTileTemplate('https://tiles.openfreemap.org/planet/20251203_001001_pt/{z}/{x}/{y}.pbf')).toBe(true);
  });

  it('rejects other hosts, plain http and look-alikes', () => {
    expect(isTrustedTileTemplate('https://evil.example/{z}/{x}/{y}.pbf')).toBe(false);
    expect(isTrustedTileTemplate('http://tiles.openfreemap.org/planet/{z}/{x}/{y}.pbf')).toBe(false);
    expect(isTrustedTileTemplate('https://openfreemap.org.evil.example/{z}/{x}/{y}.pbf')).toBe(false);
    expect(isTrustedTileTemplate('https://tiles.openfreemap.org/planet/no-placeholders.pbf')).toBe(false);
    expect(isTrustedTileTemplate(undefined)).toBe(false);
  });
});

describe('Upstash env alias stays dormant', () => {
  it('uses no Upstash without UPSTASH_* or KV_* vars', () => {
    const cfg = loadConfig({ WATCH_API_TOKEN: 't' } as NodeJS.ProcessEnv);
    expect(cfg.upstashRedisRestUrl).toBe('');
    expect(cfg.upstashRedisRestToken).toBe('');
  });

  it('reads the Vercel KV alias only when it is set', () => {
    const cfg = loadConfig({
      WATCH_API_TOKEN: 't',
      KV_REST_API_URL: 'https://example.upstash.io/',
      KV_REST_API_TOKEN: 'kv',
    } as NodeJS.ProcessEnv);
    expect(cfg.upstashRedisRestUrl).toBe('https://example.upstash.io');
    expect(cfg.upstashRedisRestToken).toBe('kv');
  });
});
