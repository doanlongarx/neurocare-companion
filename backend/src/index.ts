import { buildApp } from './app.js';
import { config } from './config.js';
import { runMigrations } from './db/migrate.js';
import { pool } from './db/pool.js';
import {
  startWatchdogWorker,
  stopWatchdogWorker,
} from './services/WatchdogWorker.js';

async function main() {
  await runMigrations();
  const app = buildApp();

  await app.listen({ port: config.port, host: config.host });
  startWatchdogWorker();

  const shutdown = async () => {
    stopWatchdogWorker();
    await app.close();
    await pool.end();
    process.exit(0);
  };
  process.on('SIGINT', shutdown);
  process.on('SIGTERM', shutdown);
}

main().catch(async (err) => {
  console.error('[Server] Fatal startup error:', err);
  await pool.end();
  process.exit(1);
});
