// ==========================================
// AUTHENTICATION & AUTHORIZATION MIDDLEWARE
// ==========================================

import { Response, NextFunction } from 'express';
import jwt from 'jsonwebtoken';

import { getJwtSecret } from '@config/auth';
import { User } from '@models/index';
import type { ApiResponse, AuthenticatedRequest, UserRole } from '../types/index';

export const authenticate = async (
  req: AuthenticatedRequest,
  res: Response<ApiResponse>,
  next: NextFunction
): Promise<void> => {
  try {
    let token: string | undefined;

    if (req.headers.authorization?.startsWith('Bearer ')) {
      token = req.headers.authorization.split(' ')[1];
    }

    if (!token) {
      res.status(401).json({
        success: false,
        message: 'No autorizado, token requerido',
        error: 'Token not provided',
      });
      return;
    }

    const decoded = jwt.verify(token, getJwtSecret()) as { id: string; type?: string };
    if (decoded.type === 'refresh') {
      res.status(401).json({
        success: false,
        message: 'Token no válido para esta operación',
        error: 'Refresh token not allowed',
      });
      return;
    }
    const user = await User.findByPk(decoded.id);

    if (!user) {
      res.status(401).json({
        success: false,
        message: 'Token no válido, usuario no encontrado',
        error: 'User not found',
      });
      return;
    }

    if (!user.isActive) {
      res.status(401).json({
        success: false,
        message: 'Usuario desactivado',
        error: 'User inactive',
      });
      return;
    }

    const { password: _password, ...userWithoutPassword } = user.get();
    req.user = userWithoutPassword as any;

    next();
  } catch (error) {
    const errName = error instanceof Error ? error.name : 'UnknownError';
    if (errName === 'TokenExpiredError') {
      console.warn('Auth warning: JWT expired');
    } else {
      console.error('Auth error:', errName);
    }
    res.status(401).json({
      success: false,
      message: 'Token no válido',
      error: 'Invalid token',
    });
  }
};

export const authorize = (...roles: UserRole[]) => {
  return (req: AuthenticatedRequest, res: Response<ApiResponse>, next: NextFunction): void => {
    if (!req.user) {
      res.status(401).json({
        success: false,
        message: 'No autorizado',
        error: 'User not authenticated',
      });
      return;
    }

    if (!roles.includes(req.user.role)) {
      res.status(403).json({
        success: false,
        message: 'Acceso denegado. Permisos insuficientes',
        error: 'Insufficient permissions',
      });
      return;
    }

    next();
  };
};

export const authorizeOwnership = async (
  req: AuthenticatedRequest,
  res: Response<ApiResponse>,
  next: NextFunction
): Promise<void> => {
  try {
    if (!req.user) {
      res.status(401).json({
        success: false,
        message: 'No autorizado',
        error: 'User not authenticated',
      });
      return;
    }

    if (req.user.role === 'admin') {
      next();
      return;
    }

    const resourceId = req.params.id;
    if (req.user.id !== resourceId) {
      res.status(403).json({
        success: false,
        message: 'Acceso denegado. No puedes acceder a recursos de otro usuario',
        error: 'Not authorized for this resource',
      });
      return;
    }

    next();
  } catch (error) {
    console.error('Ownership auth error:', error);
    res.status(500).json({
      success: false,
      message: 'Error de autorización',
      error: 'Authorization error',
    });
  }
};
