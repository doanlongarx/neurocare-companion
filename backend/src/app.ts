import cors from '@fastify/cors';
import multipart from '@fastify/multipart';
import Fastify, { type FastifyInstance } from 'fastify';
import { config } from './config.js';
import { appUpdatesRoutes } from './routes/appUpdates.js';
import { authRoutes } from './routes/auth.js';
import { dosesAndSyncRoutes } from './routes/dosesAndSync.js';
import { healthRoutes } from './routes/health.js';
import { incidentsAndClockRoutes } from './routes/incidentsAndClock.js';
import { createMedicationRoutes } from './routes/medications.js';
import { pairingRoutes } from './routes/pairing.js';
import { createPdplRoutes } from './routes/pdpl.js';
import { scheduleRoutes } from './routes/schedules.js';
import { LocalDiskStorageProvider } from './storage/LocalDiskStorageProvider.js';
import type { StorageProvider } from './storage/StorageProvider.js';

export function buildApp(customStorage?: StorageProvider): FastifyInstance {
  const app = Fastify({
    logger: process.env.NODE_ENV !== 'test',
    bodyLimit: 16 * 1024 * 1024,
  });

  const storage = customStorage ?? new LocalDiskStorageProvider(config.storageDir);

  app.register(cors, { origin: true });
  app.register(multipart, {
    limits: {
      fileSize: 15 * 1024 * 1024,
      files: 1,
    },
  });

  app.register(healthRoutes);
  app.register(appUpdatesRoutes);
  app.register(authRoutes);
  app.register(pairingRoutes);
  app.register(createMedicationRoutes(storage));
  app.register(scheduleRoutes);
  app.register(dosesAndSyncRoutes);
  app.register(incidentsAndClockRoutes);
  app.register(createPdplRoutes(storage));

  return app;
}
