import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { afterEach, describe, expect, it } from 'vitest';
import { createApp, type CreatedApp } from '../src/app.js';
import { BYTE_BUDGETS, enforceHomeBudget, jsonByteLength } from '../src/budget.js';
import type { Favourite, HomeResponse } from '../src/types.js';

const TOKEN = 'places-test-token';
const H = { 'X-Api-Key': TOKEN, 'Content-Type': 'application/json' };
const dirs: string[] = [];
const apps: CreatedApp[] = [];

// Postcodes.io answers any postcode; everything else is "not found".
const mockFetch: typeof fetch = async (input) => {
  const url = typeof input === 'string' ? input : input instanceof URL ? input.toString() : input.url;
  if (url.startsWith('https://api.postcodes.io/postcodes/')) {
    return Response.json({ status: 200, result: { postcode: 'SW1A 1AA', latitude: 51.50101, longitude: -0.14159 } });
  }
  return Response.json([]);
};

async function makeApp(dir?: string): Promise<{ app: CreatedApp['app']; dir: string; created: CreatedApp }> {
  const d = dir ?? (await fs.mkdtemp(path.join(os.tmpdir(), 'uknav-places-')));
  if (!dir) dirs.push(d);
  const created = createApp({
    config: {
      dataDir: d,
      watchApiToken: TOKEN,
      tflAppKey: '',
      googleMapsApiKey: '',
      publicBaseUrl: 'https://uknav.example.ts.net',
      upstashRedisRestUrl: '',
      upstashRedisRestToken: '',
    },
    fetchImpl: mockFetch,
  });
  apps.push(created);
  return { app: created.app, dir: d, created };
}

afterEach(async () => {
  while (apps.length) apps.pop()!.store.close();
  while (dirs.length) await fs.rm(dirs.pop()!, { recursive: true, force: true });
});

const post = (app: CreatedApp['app'], url: string, body: unknown) =>
  app.request(url, { method: 'POST', headers: H, body: JSON.stringify(body) });

describe('Home and Work places', () => {
  it('starts empty and reports 0.3.4 on /api/health', async () => {
    const { app } = await makeApp();
    const home = (await (await app.request('/api/home', { headers: H })).json()) as HomeResponse;
    expect(home.home).toBeNull();
    expect(home.work).toBeNull();
    expect(home.favs).toEqual([]);
    const health = (await (await app.request('/api/health')).json()) as { version: string };
    expect(health.version).toBe('0.3.4');
  });

  it('saves Home with a postcode (geocoded) and Work with explicit coordinates', async () => {
    const { app } = await makeApp();
    const h = await post(app, '/api/places/home', { n: 'SW1A 1AA', q: 'SW1A 1AA' });
    expect(h.status).toBe(200);
    const home = (await h.json()) as Favourite;
    expect(home.id).toBe('home');
    expect(home.lat).toBeCloseTo(51.50101, 4);

    const w = await post(app, '/api/places/work', { n: "King's Cross", q: "King's Cross", lat: 51.5308, lon: -0.1238 });
    expect(w.status).toBe(200);
    expect(((await w.json()) as Favourite).id).toBe('work');

    const res = (await (await app.request('/api/home', { headers: H })).json()) as HomeResponse;
    expect(res.home).toMatchObject({ id: 'home', n: 'SW1A 1AA' });
    expect(res.work).toMatchObject({ id: 'work', n: "King's Cross", lat: 51.5308, lon: -0.1238 });
    expect(res.favs).toEqual([]);
    expect(jsonByteLength(res)).toBeLessThanOrEqual(BYTE_BUDGETS.home);

    const places = (await (await app.request('/api/places', { headers: H })).json()) as { home: Favourite; work: Favourite };
    expect(places.home.id).toBe('home');
    expect(places.work.id).toBe('work');
  });

  it('changing a slot replaces it, never duplicates it, and leaves other favourites alone', async () => {
    const { app } = await makeApp();
    await post(app, '/api/favourites', { n: 'Gym', q: 'SW1A 1AA' });
    await post(app, '/api/places/home', { n: 'First', q: 'SW1A 1AA' });
    await post(app, '/api/places/home', { n: 'Second', q: 'SW1A 1AA' });
    const res = (await (await app.request('/api/home', { headers: H })).json()) as HomeResponse;
    expect(res.home?.n).toBe('Second');
    expect(res.favs.map((f) => f.n)).toEqual(['Gym']); // Home/Work never repeat in the normal list
    const favs = (await (await app.request('/api/favourites', { headers: H })).json()) as {
      favs: Favourite[];
      home: Favourite | null;
      work: Favourite | null;
    };
    expect(favs.favs.map((f) => f.n)).toEqual(['Gym']);
    expect(favs.home?.n).toBe('Second');
    expect(favs.work).toBeNull();
  });

  it('clears a slot; clearing an empty slot still succeeds', async () => {
    const { app } = await makeApp();
    await post(app, '/api/places/work', { n: 'Office', q: 'SW1A 1AA' });
    const del = await app.request('/api/places/work', { method: 'DELETE', headers: H });
    expect(del.status).toBe(200);
    const again = await app.request('/api/places/work', { method: 'DELETE', headers: H });
    expect(again.status).toBe(200);
    const res = (await (await app.request('/api/home', { headers: H })).json()) as HomeResponse;
    expect(res.work).toBeNull();
  });

  it('rejects unknown slots, bad bodies, ungeocodable places and reserved favourite ids', async () => {
    const { app } = await makeApp();
    expect((await post(app, '/api/places/school', { n: 'x', q: 'SW1A 1AA' })).status).toBe(404);
    expect((await app.request('/api/places/school', { method: 'DELETE', headers: H })).status).toBe(404);
    expect((await post(app, '/api/places/home', { n: '', q: 'SW1A 1AA' })).status).toBe(400);
    expect((await post(app, '/api/places/home', { q: 'SW1A 1AA' })).status).toBe(400);
    const bad = await app.request('/api/places/home', { method: 'POST', headers: H, body: '{nope' });
    expect(bad.status).toBe(400);
    const nogeo = await post(app, '/api/places/home', { n: 'Nowhere', q: 'zzzz qqqq' });
    expect(nogeo.status).toBe(400);
    expect(((await nogeo.json()) as { err: string }).err).toBe('geocode_failed');
    expect((await post(app, '/api/favourites', { id: 'home', n: 'x', q: 'SW1A 1AA' })).status).toBe(400);
    expect((await post(app, '/api/favourites', { id: 'Work', n: 'x', q: 'SW1A 1AA' })).status).toBe(400);
    const res = (await (await app.request('/api/home', { headers: H })).json()) as HomeResponse;
    expect(res.home).toBeNull();
  });

  it('needs the access key like every other /api route', async () => {
    const { app } = await makeApp();
    const r = await app.request('/api/places/home', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ n: 'x', q: 'SW1A 1AA' }),
    });
    expect(r.status).toBe(401);
    expect((await app.request('/api/places')).status).toBe(401);
  });

  it('survives a restart (an app update): Home and Work are read back from the same data dir', async () => {
    const first = await makeApp();
    await post(first.app, '/api/places/home', { n: 'Flat', q: 'SW1A 1AA' });
    await post(first.app, '/api/places/work', { n: 'Office', q: 'SW1A 1AA' });
    first.created.store.close();
    apps.splice(apps.indexOf(first.created), 1);

    const second = await makeApp(first.dir);
    const res = (await (await second.app.request('/api/home', { headers: H })).json()) as HomeResponse;
    expect(res.home?.n).toBe('Flat');
    expect(res.work?.n).toBe('Office');
  });

  it('keeps Home and Work in the /api/home byte budget even with long names', () => {
    const long = 'x'.repeat(60);
    const mk = (id: string): Favourite => ({ id, n: long, q: long, lat: 51.5, lon: -0.1 });
    const out = enforceHomeBudget({
      favs: Array.from({ length: 30 }, (_, i) => mk(`f${i}`)),
      queued: null,
      home: mk('home'),
      work: mk('work'),
    });
    expect(jsonByteLength(out)).toBeLessThanOrEqual(BYTE_BUDGETS.home);
    expect(out.home?.n.length).toBeLessThanOrEqual(24);
    expect(out.work).not.toBeNull();
  });
});
