import { serve } from '@hono/node-server';
import { createApp } from './app.js';

const { app, config, store } = createApp();

if (!process.env.VERCEL) {
  // Prune expired trips periodically in long-running self-hosted Docker/Node mode
  const pruneInterval = setInterval(() => {
    void store.pruneExpiredTrips().catch(() => {});
  }, 10 * 60 * 1000);
  pruneInterval.unref();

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
    server.close(() => {
      store.close();
      process.exit(0);
    });
  }

  process.on('SIGINT', shutdown);
  process.on('SIGTERM', shutdown);
}

export default app;
