// Load .env before any module reads authentication settings.
import 'dotenv/config';

export const getJwtSecret = (): string => process.env.JWT_SECRET || 'your-secret-key';

export const getJwtExpire = (): string => process.env.JWT_EXPIRE || '7d';

export const getJwtRefreshExpire = (): string => process.env.JWT_REFRESH_EXPIRE || '30d';
