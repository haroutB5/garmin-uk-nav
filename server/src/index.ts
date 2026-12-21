import { serve } from '@hono/node-server';
import { createApp } from './app.js';
import { pruneMapCaches } from './fsutil.js';

const { app, config, store } = createApp();

if (!config.watchApiToken) {
  console.warn('[garmin-uk-nav] WATCH_API_TOKEN is not set: anyone who can reach this server can use it and read the saved places.');
}

if (!process.env.VERCEL) {
  // Prune expired trips periodically in long-running self-hosted Docker/Node mode
  const pruneInterval = setInterval(() => {
    void store.pruneExpiredTrips().catch(() => {});
  }, 10 * 60 * 1000);
  pruneInterval.unref();

  // Map caches would otherwise grow for ever on the data disk.
  const pruneMaps = () => {
    void pruneMapCaches(config.dataDir, { maxAgeMs: 60 * 86400 * 1000, maxBytes: 1024 ** 3 }).catch(() => {});
  };
  const mapPruneInterval = setInterval(pruneMaps, 24 * 60 * 60 * 1000);
  mapPruneInterval.unref();
  setTimeout(pruneMaps, 60 * 1000).unref();

  const server = serve(
    {
      fetch: app.fetch,
      port: config.port,
      hostname: '0.0.0.0',
    },
    (info) => {
      console.log(
        `[garmin-uk-nav] listening on http://0.0.0.0:${info.port} (store=${store.backend}, dataDir=${config.dataDir})`,
      );
    },
  );

  function shutdown() {
    clearInterval(pruneInterval);
    clearInterval(mapPruneInterval);
    server.close(() => {
      store.close();
      process.exit(0);
    });
  }

  process.on('SIGINT', shutdown);
  process.on('SIGTERM', shutdown);
}

export default app;
