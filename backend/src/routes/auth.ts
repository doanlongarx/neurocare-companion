import crypto from 'node:crypto';
import bcrypt from 'bcryptjs';
import type { FastifyInstance } from 'fastify';
import { z } from 'zod';
import { pool } from '../db/pool.js';
import {
  requireCaregiverAuth,
  sha256Hex,
  signAccessToken,
} from '../middleware/auth.js';

const registerSchema = z
  .object({
    email: z.string().email().optional(),
    phone: z.string().min(8).max(20).optional(),
    fullName: z.string().min(2).max(100),
    password: z.string().min(8).max(128),
    deviceName: z.string().max(100).default('Android Caregiver'),
    platform: z.enum(['ANDROID', 'IOS', 'OTHER']).default('ANDROID'),
    pushToken: z.string().optional(),
    localeCode: z.string().default('vi_VN'),
    countryCode: z.string().default('VN'),
  })
  .refine((d) => Boolean(d.email || d.phone), {
    message: 'Cần cung cấp email hoặc số điện thoại.',
  });

const loginSchema = z.object({
  identifier: z.string().min(3),
  password: z.string().min(1),
  deviceName: z.string().max(100).default('Android Caregiver'),
  platform: z.enum(['ANDROID', 'IOS', 'OTHER']).default('ANDROID'),
  pushToken: z.string().optional(),
});

const refreshSchema = z.object({
  refreshToken: z.string().min(20),
});

async function createSession(
  userId: string,
  fullName: string,
  deviceName: string,
  platform: 'ANDROID' | 'IOS' | 'OTHER',
  pushToken?: string,
) {
  const rawRefresh = crypto.randomBytes(40).toString('hex');
  const refreshHash = sha256Hex(rawRefresh);
  const expiresAt = new Date(Date.now() + 30 * 86_400_000);

  const res = await pool.query<{ id: string }>(
    `INSERT INTO device_sessions (
       user_id, refresh_token_hash, device_name, platform, push_token, expires_at
     ) VALUES ($1, $2, $3, $4, $5, $6)
     RETURNING id`,
    [userId, refreshHash, deviceName, platform, pushToken ?? null, expiresAt],
  );
  const sessionId = res.rows[0].id;
  const accessToken = signAccessToken({ userId, sessionId, fullName });

  return {
    accessToken,
    refreshToken: rawRefresh,
    sessionId,
    expiresInSeconds: 900,
  };
}

export async function authRoutes(app: FastifyInstance): Promise<void> {
  app.post('/v1/auth/register', async (req, reply) => {
    const parsed = registerSchema.safeParse(req.body);
    if (!parsed.success) {
      return reply.code(400).send({
        error: 'VALIDATION_ERROR',
        details: parsed.error.flatten(),
      });
    }
    const {
      email,
      phone,
      fullName,
      password,
      deviceName,
      platform,
      pushToken,
      localeCode,
      countryCode,
    } = parsed.data;
    const normalizedEmail = email?.trim().toLowerCase() ?? null;
    const normalizedPhone = phone?.trim() ?? null;
    const passwordHash = await bcrypt.hash(password, 10);

    try {
      const userRes = await pool.query<{ id: string; full_name: string }>(
        `INSERT INTO users (email, phone, full_name, password_hash, locale_code, country_code)
         VALUES ($1, $2, $3, $4, $5, $6)
         RETURNING id, full_name`,
        [
          normalizedEmail,
          normalizedPhone,
          fullName.trim(),
          passwordHash,
          localeCode,
          countryCode,
        ],
      );
      const user = userRes.rows[0];
      const session = await createSession(
        user.id,
        user.full_name,
        deviceName,
        platform,
        pushToken,
      );
      return reply.code(201).send({
        user: {
          id: user.id,
          email: normalizedEmail,
          phone: normalizedPhone,
          fullName: user.full_name,
        },
        ...session,
      });
    } catch (err: unknown) {
      const pgErr = err as { code?: string };
      if (pgErr.code === '23505') {
        return reply.code(409).send({
          error: 'ACCOUNT_EXISTS',
          message: 'Email hoặc số điện thoại đã được đăng ký.',
        });
      }
      throw err;
    }
  });

  app.post('/v1/auth/login', async (req, reply) => {
    const parsed = loginSchema.safeParse(req.body);
    if (!parsed.success) {
      return reply.code(400).send({ error: 'VALIDATION_ERROR' });
    }
    const ident = parsed.data.identifier.trim().toLowerCase();
    const res = await pool.query<{
      id: string;
      email: string | null;
      phone: string | null;
      full_name: string;
      password_hash: string;
    }>(
      `SELECT id, email, phone, full_name, password_hash
       FROM users
       WHERE LOWER(email) = $1 OR phone = $2`,
      [ident, parsed.data.identifier.trim()],
    );
    if (res.rowCount === 0) {
      return reply.code(401).send({
        error: 'INVALID_CREDENTIALS',
        message: 'Sai thông tin đăng nhập hoặc mật khẩu.',
      });
    }
    const user = res.rows[0];
    const ok = await bcrypt.compare(parsed.data.password, user.password_hash);
    if (!ok) {
      return reply.code(401).send({
        error: 'INVALID_CREDENTIALS',
        message: 'Sai thông tin đăng nhập hoặc mật khẩu.',
      });
    }
    const session = await createSession(
      user.id,
      user.full_name,
      parsed.data.deviceName,
      parsed.data.platform,
      parsed.data.pushToken,
    );
    return {
      user: {
        id: user.id,
        email: user.email,
        phone: user.phone,
        fullName: user.full_name,
      },
      ...session,
    };
  });

  app.post('/v1/auth/refresh', async (req, reply) => {
    const parsed = refreshSchema.safeParse(req.body);
    if (!parsed.success) {
      return reply.code(400).send({ error: 'VALIDATION_ERROR' });
    }
    const hash = sha256Hex(parsed.data.refreshToken);
    const res = await pool.query<{
      id: string;
      user_id: string;
      full_name: string;
    }>(
      `SELECT ds.id, ds.user_id, u.full_name
       FROM device_sessions ds
       JOIN users u ON u.id = ds.user_id
       WHERE ds.refresh_token_hash = $1
         AND ds.revoked_at IS NULL
         AND ds.expires_at > NOW()`,
      [hash],
    );
    if (res.rowCount === 0) {
      return reply.code(401).send({
        error: 'SESSION_REVOKED',
        message: 'Phiên làm việc đã hết hạn hoặc bị thu hồi.',
      });
    }
    const row = res.rows[0];
    const newRefresh = crypto.randomBytes(40).toString('hex');
    await pool.query(
      `UPDATE device_sessions
       SET refresh_token_hash = $1, last_active_at = NOW()
       WHERE id = $2`,
      [sha256Hex(newRefresh), row.id],
    );
    return {
      accessToken: signAccessToken({
        userId: row.user_id,
        sessionId: row.id,
        fullName: row.full_name,
      }),
      refreshToken: newRefresh,
      expiresInSeconds: 900,
    };
  });

  app.post(
    '/v1/auth/logout',
    { preHandler: requireCaregiverAuth },
    async (req) => {
      await pool.query(
        `UPDATE device_sessions SET revoked_at = NOW() WHERE id = $1`,
        [req.caregiver!.sessionId],
      );
      return { ok: true };
    },
  );

  app.put(
    '/v1/auth/push-token',
    { preHandler: requireCaregiverAuth },
    async (req, reply) => {
      const body = z.object({ pushToken: z.string().min(10) }).safeParse(req.body);
      if (!body.success) return reply.code(400).send({ error: 'VALIDATION_ERROR' });
      await pool.query(
        `UPDATE device_sessions SET push_token = $1 WHERE id = $2`,
        [body.data.pushToken, req.caregiver!.sessionId],
      );
      return { ok: true };
    },
  );
}
