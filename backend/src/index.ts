import os from 'node:os';
import { buildApp } from './app.js';
import { config } from './config.js';
import { runMigrations } from './db/migrate.js';
import { pool } from './db/pool.js';
import {
  startWatchdogWorker,
  stopWatchdogWorker,
} from './services/WatchdogWorker.js';

function getLocalLanIpv4Addresses(): Array<{ iface: string; address: string }> {
  const nets = os.networkInterfaces();
  const out: Array<{ iface: string; address: string }> = [];
  for (const [iface, infos] of Object.entries(nets)) {
    if (!infos) continue;
    for (const info of infos) {
      if (
        info.family === 'IPv4' &&
        !info.internal &&
        !info.address.startsWith('169.254.')
      ) {
        out.push({ iface, address: info.address });
      }
    }
  }
  return out;
}

async function main() {
  await runMigrations();
  const app = buildApp();

  // Always bind 0.0.0.0 (unless explicitly overridden) so real Android devices on Wi-Fi LAN can connect
  const bindHost = config.host || '0.0.0.0';
  await app.listen({ port: config.port, host: bindHost });
  startWatchdogWorker();

  const lanIps = getLocalLanIpv4Addresses();
  console.log('\n============================================================');
  console.log(`NeuroCare Companion Backend đang lắng nghe tại ${bindHost}:${config.port}`);
  console.log(`• Localhost / USB adb reverse : http://127.0.0.1:${config.port}/v1/health`);
  if (lanIps.length > 0) {
    for (const { iface, address } of lanIps) {
      console.log(
        `• Wi-Fi / LAN (${iface})       : http://${address}:${config.port}/v1/health`,
      );
    }
  } else {
    console.log('• Không phát hiện địa chỉ IPv4 LAN nào đang hoạt động.');
  }
  console.log('============================================================\n');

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
