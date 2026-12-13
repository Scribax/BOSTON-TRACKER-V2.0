#!/usr/bin/env node
// ==========================================
// BOSTON TRACKER - MAIN SERVER (TypeScript)
// Modern Express + Socket.io + PostgreSQL
// ==========================================

import express, { Application, Request, Response, NextFunction } from 'express';
import http from 'http';
import { Server as SocketIOServer } from 'socket.io';
import cors from 'cors';
import helmet from 'helmet';
import rateLimit from 'express-rate-limit';
import jwt from 'jsonwebtoken';

import 'dotenv/config';
import { getJwtSecret } from '@config/auth';
import { sequelize, testConnection } from '@config/database';
import { User } from '@models/index';
import authRoutes from './routes/auth';
import deliveryRoutes from './routes/deliveries';
import tripRoutes from './routes/trips';
import apkRoutes from './routes/apk';
import { markDeliverySeen } from './utils/connectionState';
import { isValidCoordinate } from './utils/geo';
import { isValidUuid } from './utils/validation';
import type {
  ApiResponse,
  AuthenticatedRequest,
  ServerToClientEvents,
  ClientToServerEvents,
  DeliveryDestinationPayload,
} from './types/index';
import {
  acknowledgeDeliveryDestination,
  getLastDeliveryDestination,
  storeDeliveryDestination,
} from './utils/deliveryDestinationStore';

const PORT = parseInt(process.env.PORT || '5000', 10);
const NODE_ENV = process.env.NODE_ENV || 'development';

const app: Application = express();
const server = http.createServer(app);

// Trust proxy for rate limiting behind Nginx reverse proxy
app.set('trust proxy', 1);

const io = new SocketIOServer<ClientToServerEvents, ServerToClientEvents>(server, {
  cors: {
    origin: true,
    methods: ['GET', 'POST'],
    credentials: true,
  },
  pingInterval: 25000,
  pingTimeout: 20000,
});

app.use(helmet());
app.use(
  cors({
    origin: true,
    credentials: true,
  })
);

// Rate limiting: protect general routes without throttling multiple couriers behind shared NAT/Wi-Fi
const limiter = rateLimit({
  windowMs: 1 * 60 * 1000,
  max: 300,
  message: {
    success: false,
    message: 'Demasiadas peticiones, intenta de nuevo en un momento',
  },
  standardHeaders: true,
  legacyHeaders: false,
  keyGenerator: (req: Request) => req.ip || 'unknown',
  skip: (req: Request) => req.path.startsWith('/api/deliveries'),
});

const locationLimiter = rateLimit({
  windowMs: 1 * 60 * 1000,
  max: 1500,
  standardHeaders: true,
  legacyHeaders: false,
  keyGenerator: (req: Request) => {
    const auth = req.headers.authorization;
    if (auth) return `${req.ip || 'unknown'}:${auth.slice(-16)}`;
    return req.ip || 'unknown';
  },
  message: {
    success: false,
    message: 'Límite de actualizaciones de ubicación alcanzado',
  },
});

app.use(limiter);
app.use('/api/deliveries', locationLimiter);
app.use(express.json({ limit: '10mb' }));
app.use(express.urlencoded({ extended: true }));

if (NODE_ENV === 'development') {
  app.use((req: Request, _res: Response, next: NextFunction) => {
    const timestamp = new Date().toISOString();
    console.log(`📝 ${timestamp} - ${req.method} ${req.originalUrl}`);
    if (Object.keys(req.body).length > 0) {
      console.log(`   Body:`, JSON.stringify(req.body, null, 2));
    }
    next();
  });
}

// ==========================================
// SOCKET.IO AUTHENTICATION
// ==========================================

io.use(async (socket, next) => {
  const token = socket.handshake.auth.token as string | undefined;

  if (!token || token === 'undefined' || token === 'null') {
    return next(new Error('Unauthorized: token required'));
  }

  try {
    const decoded = jwt.verify(token, getJwtSecret()) as { id: string; role?: string; type?: string };
    if (decoded.type === 'refresh') {
      return next(new Error('Unauthorized: refresh token not allowed'));
    }
    const user = await User.findByPk(decoded.id, {
      attributes: ['id', 'role', 'isActive'],
    });
    if (!user || !user.isActive) {
      console.warn(`⚠️ Socket auth rejected (inactive/missing user): ${socket.id} user=${decoded.id}`);
      return next(new Error('Unauthorized: user inactive or not found'));
    }
    socket.data.userId = user.id;
    socket.data.role = user.role;
    console.log(`🔐 Socket auth OK: ${socket.id} user=${user.id} role=${user.role}`);
    next();
  } catch (error) {
    const reason = error instanceof Error ? error.name : 'UnknownError';
    console.warn(`⚠️ Socket auth failed: ${socket.id} reason=${reason}`);
    next(new Error(`Unauthorized: ${reason}`));
  }
});

// ==========================================
// SOCKET.IO EVENT HANDLERS
// ==========================================

io.on('connection', (socket) => {
  console.log(`🔌 Client connected: ${socket.id} (User: ${socket.data.userId})`);

  socket.on('join-admin', () => {
    if (socket.data.role === 'admin' && socket.data.userId) {
      socket.join('admins');
      console.log(`👤 ${socket.id} joined admin room (verified)`);
    } else {
      console.warn(`⚠️ Non-admin tried to join admin room: ${socket.id} role=${socket.data.role ?? 'unknown'}`);
    }
  });

  socket.on('join-delivery', async (userId: string) => {
    if (socket.data.userId !== userId && socket.data.role !== 'admin') {
      console.warn(`⚠️ Unauthorized delivery room join: ${socket.id} target=${userId}`);
      return;
    }

    const roomName = `delivery-${userId}`;
    const alreadyJoined = socket.rooms.has(roomName);
    if (!alreadyJoined) {
      socket.join(roomName);
    }
    markDeliverySeen(userId);
    console.log(`🚚 ${socket.id} joined delivery room: ${roomName}${alreadyJoined ? ' (re-sync)' : ''}`);

    const lastDestination = getLastDeliveryDestination(userId);
    if (lastDestination && !lastDestination.acknowledgedAt) {
      socket.emit('deliveryDestination', lastDestination as DeliveryDestinationPayload);
      console.log(`📍 Re-sent pending destination to ${roomName}`);
    }
  });

  socket.on('location-update', async (data) => {
    try {
      if (
        !socket.data.userId ||
        !data?.userId ||
        (socket.data.userId !== data.userId && socket.data.role !== 'admin')
      ) {
        console.warn(`⚠️ Unauthorized location-update: ${socket.id}`);
        return;
      }
      if (
        typeof data.latitude !== 'number' ||
        typeof data.longitude !== 'number' ||
        !isValidCoordinate(data.latitude, data.longitude)
      ) {
        return;
      }

      markDeliverySeen(data.userId);

      io.to('admins').emit('locationUpdate', {
        deliveryId: data.userId,
        currentLocation: {
          latitude: data.latitude,
          longitude: data.longitude,
          accuracy: data.accuracy,
          timestamp: new Date(data.timestamp || Date.now()),
        },
      } as any);
    } catch (error) {
      console.error('Error handling location update:', error);
    }
  });

  socket.on('deliveryDestination', async (data: DeliveryDestinationPayload) => {
    try {
      if (socket.data.role !== 'admin') {
        console.warn(`⚠️ Non-admin tried to send destination: ${socket.id}`);
        return;
      }
      if (
        !data ||
        !isValidUuid(data.deliveryId) ||
        typeof data.latitude !== 'number' ||
        typeof data.longitude !== 'number' ||
        !isValidCoordinate(data.latitude, data.longitude)
      ) {
        console.warn(`⚠️ Invalid deliveryDestination payload from ${socket.id}`);
        return;
      }
      const normalizedData: DeliveryDestinationPayload = {
        ...data,
        assignedAt: data.assignedAt || new Date().toISOString(),
      };
      console.log('📍 deliveryDestination received from admin', {
        socketId: socket.id,
        userId: socket.data.userId,
        data: normalizedData,
      });
      const roomName = `delivery-${normalizedData.deliveryId}`;
      const stored = storeDeliveryDestination(normalizedData.deliveryId, normalizedData);
      io.to(roomName).emit('deliveryDestination', stored);
      io.to('admins').emit('deliveryDestination', stored);
      console.log(`📍 Destination sent to ${roomName}:`, stored);
    } catch (error) {
      console.error('Error handling delivery destination:', error);
    }
  });

  socket.on('deliveryDestinationAck', (data: { deliveryId: string; assignedAt: string }) => {
    if (!data?.deliveryId || !data?.assignedAt) return;
    if (
      !socket.data.userId ||
      (socket.data.userId !== data.deliveryId && socket.data.role !== 'admin')
    ) {
      console.warn(`⚠️ Unauthorized deliveryDestinationAck: ${socket.id}`);
      return;
    }
    acknowledgeDeliveryDestination(data.deliveryId, data.assignedAt);
    console.log(`✅ deliveryDestination acknowledged for ${data.deliveryId} at ${data.assignedAt}`);
    io.to('admins').emit('deliveryDestinationAck', {
      deliveryId: data.deliveryId,
      assignedAt: data.assignedAt,
      receivedAt: new Date().toISOString(),
    });
  });

  socket.on('disconnect', (reason) => {
    console.log(`🔌 Client disconnected: ${socket.id} (Reason: ${reason})`);
  });
});

app.use((req: Request, _res: Response, next: NextFunction) => {
  (req as AuthenticatedRequest & { io: typeof io }).io = io;
  next();
});

// ==========================================
// API ROUTES
// ==========================================

app.use('/api/auth', authRoutes);
app.use('/api/deliveries', deliveryRoutes);
app.use('/api/trips', tripRoutes);
app.use('/api/apk', apkRoutes);

app.get(
  '/api/health',
  (_req: Request, res: Response<ApiResponse<{ status: string; timestamp: string; version: string }>>) => {
    res.json({
      success: true,
      data: {
        status: 'healthy',
        timestamp: new Date().toISOString(),
        version: '2.0.0-typescript',
      },
    });
  }
);

app.use((_req: Request, res: Response<ApiResponse>) => {
  res.status(404).json({
    success: false,
    message: 'Ruta no encontrada',
    error: 'Endpoint not found',
  });
});

app.use((err: Error, _req: Request, res: Response<ApiResponse>, _next: NextFunction) => {
  console.error('💥 Error:', err.message);
  console.error(err.stack);

  res.status(500).json({
    success: false,
    message: NODE_ENV === 'production' ? 'Error interno del servidor' : err.message,
    error: NODE_ENV === 'production' ? undefined : err.stack,
  });
});

const startServer = async (): Promise<void> => {
  try {
    const dbConnected = await testConnection();
    if (!dbConnected) {
      throw new Error('Failed to connect to database');
    }

    await sequelize.sync({ alter: NODE_ENV === 'development' });
    console.log('✅ Database synchronized');

    server.listen(PORT, () => {
      console.log(`
🚀 =========================================
   BOSTON TRACKER SERVER v2.0.0 (TypeScript)
   Environment: ${NODE_ENV}
   Port: ${PORT}
   Database: PostgreSQL (Sequelize)
   Socket.io: Enabled
========================================= 🚀
      `);
    });
  } catch (error) {
    console.error('❌ Failed to start server:', error);
    process.exit(1);
  }
};

const gracefulShutdown = (signal: string) => {
  console.log(`${signal} received, shutting down gracefully...`);
  const forceTimer = setTimeout(() => {
    console.warn('Force exiting after shutdown timeout');
    process.exit(1);
  }, 5000);
  forceTimer.unref();

  io.close(() => {
    server.close(async () => {
      try {
        await sequelize.close();
      } catch (err) {
        console.error('Error closing database:', err);
      }
      console.log('Server closed');
      process.exit(0);
    });
  });
};

process.on('SIGTERM', () => gracefulShutdown('SIGTERM'));
process.on('SIGINT', () => gracefulShutdown('SIGINT'));

startServer();

export { app, server, io };
