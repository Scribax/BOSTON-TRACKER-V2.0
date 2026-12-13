// Load .env before any module reads authentication settings.
import 'dotenv/config';

export const getJwtSecret = (): string => {
  const secret = process.env.JWT_SECRET?.trim();
  if (secret) return secret;
  if (process.env.NODE_ENV === 'production') {
    throw new Error('JWT_SECRET environment variable is required in production');
  }
  return 'dev-only-jwt-secret';
};

export const getJwtExpire = (): string => process.env.JWT_EXPIRE || '7d';

export const getJwtRefreshExpire = (): string => process.env.JWT_REFRESH_EXPIRE || '30d';
