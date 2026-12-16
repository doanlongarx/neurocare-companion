import type { FastifyInstance } from 'fastify';
import { config } from '../config.js';
import { pool } from '../db/pool.js';
import { pushDispatcher } from '../services/PushDispatcher.js';

export async function healthRoutes(app: FastifyInstance): Promise<void> {
  app.get('/v1/health', async (_req, reply) => {
    try {
      await pool.query('SELECT 1');
      return {
        status: 'ok',
        serverUtcMs: Date.now(),
        serverIso: new Date().toISOString(),
        fcmMode: pushDispatcher.isRealFcmEnabled()
          ? 'FCM_HTTP_V1_REAL'
          : 'STUB_NO_FCM_CREDENTIALS',
        smsMode:
          config.smsGatewayMode === 'STUB'
            ? 'STUB_NOT_SENT_REAL_SMS'
            : config.smsGatewayMode,
      };
    } catch {
      return reply.code(503).send({
        status: 'degraded',
        error: 'DATABASE_UNAVAILABLE',
        serverUtcMs: Date.now(),
      });
    }
  });
}
