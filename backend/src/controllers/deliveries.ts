// ==========================================
// DELIVERY CONTROLLER - TypeScript Edition
// ==========================================

import { Response } from 'express';
import { Op, QueryTypes } from 'sequelize';
import { Server as SocketIOServer } from 'socket.io';

import { User, Trip, Location, sequelize } from '@models/index';
import { isValidUuid } from '@utils/validation';
import type {
  ApiResponse,
  AuthenticatedRequest,
  ActiveDelivery,
  TripDTO,
  CreateTripRequest,
  UpdateLocationRequest,
  UpdateMetricsRequest,
  TripEvent,
  TripCompletedEvent,
} from '../types/index';
import {
  calculateTotalDistance,
  calculateHaversineDistance,
  filterGPSNoise,
  calculateAverageSpeed,
  isValidCoordinate,
} from '@utils/geo';
import { markDeliverySeen, getDeliveryLastSeen } from '@utils/connectionState';
import {
  getDeliveryDestinationHistory,
  getLastDeliveryDestination,
} from '@utils/deliveryDestinationStore';

const getIO = (req: AuthenticatedRequest): SocketIOServer => {
  return (req as AuthenticatedRequest & { io: SocketIOServer }).io;
};

const toTripDTO = (trip: Trip): TripDTO => ({
  id: (trip as any).id,
  deliveryId: (trip as any).deliveryId,
  startTime: (trip as any).startTime,
  endTime: (trip as any).endTime,
  status: (trip as any).status,
  mileage: (trip as any).mileage,
  duration: (trip as any).duration,
  averageSpeed: (trip as any).averageSpeed,
  totalLocations: (trip as any).totalLocations ?? 0,
});

// ==========================================
// GET ACTIVE DELIVERIES
// ==========================================

export const getActiveDeliveries = async (
  _req: AuthenticatedRequest,
  res: Response<ApiResponse<{ deliveries: ActiveDelivery[]; count: number }>>
): Promise<void> => {
  try {
    const activeTrips = await Trip.findAll({
      where: { status: 'active' },
      include: [
        {
          model: User,
          as: 'delivery',
          attributes: ['id', 'name', 'employeeId'],
        },
      ],
      order: [['startTime', 'DESC']],
    });

    const tripIds = activeTrips.map((t) => (t as any).id as string);
    const countByTripId = new Map<string, number>();
    const lastLocByTripId = new Map<string, any>();

    if (tripIds.length > 0) {
      const counts = await sequelize.query<{ tripId: string; count: number }>(
        `SELECT "tripId", COUNT(*)::int AS "count" FROM "locations" WHERE "tripId" IN (:tripIds) GROUP BY "tripId"`,
        { replacements: { tripIds }, type: QueryTypes.SELECT }
      );
      for (const row of counts) {
        countByTripId.set(row.tripId, Number(row.count) || 0);
      }

      const latestLocs = await sequelize.query<any>(
        `SELECT DISTINCT ON ("tripId") "tripId", "latitude", "longitude", "accuracy", "speed", "heading", "batteryLevel", "timestamp"
         FROM "locations"
         WHERE "tripId" IN (:tripIds)
         ORDER BY "tripId", "timestamp" DESC`,
        { replacements: { tripIds }, type: QueryTypes.SELECT }
      );
      for (const loc of latestLocs) {
        lastLocByTripId.set(loc.tripId, loc);
      }
    }

    const deliveries = activeTrips.map((trip) => {
      const tripId = (trip as any).id as string;
      const deliveryId = (trip as any).deliveryId as string;
      const locationCount = countByTripId.get(tripId) ?? 0;
      const lastLoc = lastLocByTripId.get(tripId) ?? null;

      const lastSeenAt =
        getDeliveryLastSeen(deliveryId) ??
        (lastLoc ? new Date(lastLoc.timestamp) : new Date((trip as any).startTime));
      const isOnline = Date.now() - lastSeenAt.getTime() <= 3 * 60 * 1000;

      const rtMetrics = trip.getRealTimeMetrics ? trip.getRealTimeMetrics() : null;
      const normalizedMetrics = rtMetrics
        ? {
            ...rtMetrics,
            totalDistance: (rtMetrics as any).totalDistance ?? (trip as any).mileage ?? 0,
          }
        : {
            currentSpeed: 0,
            averageSpeed: trip.getAverageSpeed(),
            maxSpeed: 0,
            totalDistance: (trip as any).mileage ?? 0,
            totalTime: trip.getDuration() * 60,
            validLocations: locationCount,
          };

      return {
        id: tripId,
        deliveryId,
        deliveryName: (trip as any).delivery?.name,
        employeeId: (trip as any).delivery?.employeeId,
        delivery: (trip as any).delivery
          ? {
              name: (trip as any).delivery.name,
              employeeId: (trip as any).delivery.employeeId,
            }
          : null,
        startTime: (trip as any).startTime,
        mileage: (trip as any).mileage,
        duration: trip.getDuration(),
        averageSpeed: trip.getAverageSpeed(),
        status: (trip as any).status,
        totalLocations: locationCount,
        lastSeenAt,
        isOnline,
        lastLocation: lastLoc
          ? {
              latitude: lastLoc.latitude,
              longitude: lastLoc.longitude,
              accuracy: lastLoc.accuracy,
              speed: lastLoc.speed ?? 0,
              heading: lastLoc.heading ?? 0,
              batteryLevel: lastLoc.batteryLevel ?? null,
              timestamp: lastLoc.timestamp,
            }
          : null,
        metrics: normalizedMetrics,
        lastDestination: getLastDeliveryDestination(deliveryId),
        destinationHistory: getDeliveryDestinationHistory(deliveryId).slice().reverse(),
      };
    });

    res.json({
      success: true,
      data: {
        deliveries: deliveries as unknown as ActiveDelivery[],
        count: deliveries.length,
      },
    });
  } catch (error) {
    console.error('Get active deliveries error:', error);
    res.status(500).json({
      success: false,
      message: 'Error interno del servidor',
      error: error instanceof Error ? error.message : 'Unknown error',
    });
  }
};

// ==========================================
// START DELIVERY TRIP
// ==========================================

export const startDeliveryTrip = async (
  req: AuthenticatedRequest,
  res: Response<ApiResponse<TripDTO>>
): Promise<void> => {
  try {
    const { id: deliveryId } = req.params;
    if (!isValidUuid(deliveryId)) {
      res.status(400).json({ success: false, message: 'ID de delivery inválido', error: 'Invalid UUID' });
      return;
    }
    const { latitude, longitude, accuracy } = req.body as CreateTripRequest;

    const delivery = await User.findByPk(deliveryId);
    if (!delivery || delivery.role !== 'delivery') {
      res.status(404).json({
        success: false,
        message: 'Delivery no encontrado',
        error: 'Delivery not found',
      });
      return;
    }

    if (!delivery.isActive) {
      res.status(400).json({
        success: false,
        message: 'No se puede iniciar un viaje para un usuario desactivado',
        error: 'User inactive',
      });
      return;
    }

    const { trip, initialLocationCreated } = await sequelize.transaction(async (transaction) => {
      const existingTrip = await Trip.findOne({
        where: { deliveryId, status: 'active' },
        transaction,
        lock: transaction.LOCK.UPDATE,
      });

      if (existingTrip) {
        throw Object.assign(new Error('Active trip exists'), { name: 'ActiveTripExists' });
      }

      const createdTrip = await Trip.create(
        {
          deliveryId,
          startTime: new Date(),
          status: 'active',
          mileage: 0,
          duration: 0,
          averageSpeed: 0,
          realTimeMetrics: JSON.stringify({
            currentSpeed: 0,
            averageSpeed: 0,
            maxSpeed: 0,
            totalDistance: 0,
            totalTime: 0,
            validLocations: 0,
          }),
        },
        { transaction }
      );

      let createdLoc = false;
      if (
        typeof latitude === 'number' &&
        typeof longitude === 'number' &&
        Number.isFinite(latitude) &&
        Number.isFinite(longitude) &&
        isValidCoordinate(latitude, longitude)
      ) {
        await Location.create(
          {
            tripId: (createdTrip as any).id,
            latitude,
            longitude,
            accuracy,
            timestamp: new Date(),
          },
          { transaction }
        );
        createdLoc = true;
      }

      return { trip: createdTrip, initialLocationCreated: createdLoc };
    });

    if (initialLocationCreated) {
      (trip as any).totalLocations = 1;
    }

    markDeliverySeen(deliveryId);

    const io = getIO(req);
    io.to('admins').emit('tripStarted', {
      tripId: (trip as any).id,
      deliveryId: (trip as any).deliveryId,
      deliveryName: delivery.name,
      employeeId: delivery.employeeId,
      startTime: (trip as any).startTime,
    } as TripEvent);

    res.status(201).json({
      success: true,
      message: 'Viaje iniciado exitosamente',
      data: toTripDTO(trip),
    });
  } catch (error: any) {
    if (error?.name === 'SequelizeUniqueConstraintError' || error?.name === 'ActiveTripExists') {
      res.status(400).json({
        success: false,
        message: 'Ya hay un viaje activo para este delivery',
        error: 'Active trip exists',
      });
      return;
    }
    console.error('Start delivery trip error:', error);
    res.status(500).json({
      success: false,
      message: 'Error interno del servidor',
      error: error instanceof Error ? error.message : 'Unknown error',
    });
  }
};

// ==========================================
// STOP DELIVERY TRIP
// ==========================================

export const stopDeliveryTrip = async (
  req: AuthenticatedRequest,
  res: Response<ApiResponse<TripDTO>>
): Promise<void> => {
  try {
    const { id: deliveryId } = req.params;
    if (!isValidUuid(deliveryId)) {
      res.status(400).json({ success: false, message: 'ID de delivery inválido', error: 'Invalid UUID' });
      return;
    }

    const activeTrip = await sequelize.transaction(async (transaction) => {
      const trip = await Trip.findOne({
        where: { deliveryId, status: 'active' },
        transaction,
        lock: transaction.LOCK.UPDATE,
      });

      if (!trip) return null;

      const locations = await Location.findAll({
        where: { tripId: (trip as any).id },
        order: [['timestamp', 'ASC']],
        transaction,
      });

      const filteredLocations = filterGPSNoise(locations as unknown as Location[]);
      const finalMileage = calculateTotalDistance(filteredLocations);
      const finalDuration = trip.getDuration();
      const finalAvgSpeed = calculateAverageSpeed(filteredLocations, finalDuration);

      (trip as any).endTime = new Date();
      (trip as any).status = 'completed';
      (trip as any).mileage = finalMileage;
      (trip as any).duration = finalDuration;
      (trip as any).averageSpeed = finalAvgSpeed;

      await trip.save({ transaction });
      return trip;
    });

    if (!activeTrip) {
      res.status(404).json({
        success: false,
        message: 'No hay viaje activo para este delivery',
        error: 'No active trip',
      });
      return;
    }

    const deliveryUser = await User.findByPk(deliveryId, { attributes: ['name'] });
    const deliveryName = deliveryUser?.name || '';

    const io = getIO(req);
    io.to('admins').emit('tripCompleted', {
      tripId: (activeTrip as any).id,
      deliveryId: (activeTrip as any).deliveryId,
      deliveryName,
      endTime: (activeTrip as any).endTime,
      totalMileage: (activeTrip as any).mileage,
      duration: (activeTrip as any).duration,
    } as TripCompletedEvent);

    io.to('admins').emit('tripStopped', {
      tripId: (activeTrip as any).id,
      deliveryId: (activeTrip as any).deliveryId,
      endTime: (activeTrip as any).endTime,
      totalMileage: (activeTrip as any).mileage,
      duration: (activeTrip as any).duration,
      stoppedBy: 'admin',
      message: 'Viaje detenido por administrador',
    });

    const deliveryRoom = `delivery-${deliveryId}`;
    const roomSockets = await io.in(deliveryRoom).allSockets();
    console.log(`📱 Emitting tripStopped to ${deliveryRoom} - sockets in room: ${roomSockets.size}`);
    io.to(deliveryRoom).emit('tripStopped', {
      tripId: (activeTrip as any).id,
      deliveryId: (activeTrip as any).deliveryId,
      endTime: (activeTrip as any).endTime,
      totalMileage: (activeTrip as any).mileage,
      duration: (activeTrip as any).duration,
      stoppedBy: 'admin',
      message: 'Tu viaje ha sido detenido desde el dashboard',
    });

    res.json({
      success: true,
      message: 'Viaje completado exitosamente',
      data: toTripDTO(activeTrip),
    });
  } catch (error) {
    console.error('Stop delivery trip error:', error);
    res.status(500).json({
      success: false,
      message: 'Error interno del servidor',
      error: error instanceof Error ? error.message : 'Unknown error',
    });
  }
};

// ==========================================
// UPDATE LOCATION
// ==========================================

export const updateLocation = async (
  req: AuthenticatedRequest,
  res: Response<ApiResponse>
): Promise<void> => {
  try {
    const { id: deliveryId } = req.params;
    if (!isValidUuid(deliveryId)) {
      res.status(400).json({ success: false, message: 'ID de delivery inválido', error: 'Invalid UUID' });
      return;
    }
    const { latitude, longitude, accuracy, speed, heading, timestamp, batteryLevel } =
      req.body as UpdateLocationRequest & { batteryLevel?: number };

    if (
      typeof latitude !== 'number' ||
      typeof longitude !== 'number' ||
      !Number.isFinite(latitude) ||
      !Number.isFinite(longitude) ||
      !isValidCoordinate(latitude, longitude)
    ) {
      res.status(400).json({
        success: false,
        message: 'Coordenadas inválidas',
        error: 'Invalid coordinates',
      });
      return;
    }

    const now = new Date();
    const parsedTimestamp = timestamp ? new Date(timestamp) : now;
    const rawRecordedAt = Number.isNaN(parsedTimestamp.getTime()) ? now : parsedTimestamp;
    const recordedAt = rawRecordedAt.getTime() > now.getTime() + 60_000 ? now : rawRecordedAt;

    const result = await sequelize.transaction(async (transaction) => {
      const activeTrip = await Trip.findOne({
        where: { deliveryId, status: 'active' },
        transaction,
        lock: transaction.LOCK.UPDATE,
      });

      if (!activeTrip) return null;

      // Look up chronological neighbors before inserting so out-of-order offline points stay accurate
      const previousLocation = await Location.findOne({
        where: {
          tripId: (activeTrip as any).id,
          timestamp: { [Op.lt]: recordedAt },
        },
        order: [['timestamp', 'DESC']],
        transaction,
      });
      const newerLocation = await Location.findOne({
        where: {
          tripId: (activeTrip as any).id,
          timestamp: { [Op.gt]: recordedAt },
        },
        transaction,
      });

      await Location.create(
        {
          tripId: (activeTrip as any).id,
          latitude,
          longitude,
          accuracy,
          speed,
          heading,
          batteryLevel,
          timestamp: recordedAt,
        },
        { transaction }
      );

      if (previousLocation && !newerLocation) {
        const segmentDistance = calculateHaversineDistance(
          { lat: (previousLocation as any).latitude, lng: (previousLocation as any).longitude },
          { lat: latitude, lng: longitude },
          'km'
        );
        if (segmentDistance < 0.5 && segmentDistance > 0.001) {
          (activeTrip as any).mileage = ((activeTrip as any).mileage || 0) + segmentDistance;
        }
      }

      (activeTrip as any).duration = activeTrip.getDuration();
      await activeTrip.save({ transaction });

      const totalLocations = await Location.count({
        where: { tripId: (activeTrip as any).id },
        transaction,
      });

      return {
        mileage: (activeTrip as any).mileage,
        duration: (activeTrip as any).duration,
        totalLocations,
      };
    });

    if (!result) {
      res.status(404).json({
        success: false,
        message: 'No hay viaje activo',
        error: 'No active trip',
      });
      return;
    }

    const seenNow = new Date();
    markDeliverySeen(deliveryId, seenNow);

    const io = getIO(req);
    io.to('admins').emit('locationUpdate', {
      deliveryId,
      latitude,
      longitude,
      accuracy,
      speed: speed || 0,
      heading: heading || 0,
      batteryLevel: batteryLevel ?? null,
      timestamp: recordedAt.toISOString(),
      lastSeenAt: seenNow.toISOString(),
      totalLocations: result.totalLocations,
      currentLocation: {
        latitude,
        longitude,
        accuracy,
        timestamp: recordedAt,
      },
      mileage: result.mileage,
      duration: result.duration,
    });

    res.json({
      success: true,
      message: 'Ubicación actualizada',
    });
  } catch (error) {
    console.error('Update location error:', error);
    res.status(500).json({
      success: false,
      message: 'Error interno del servidor',
      error: error instanceof Error ? error.message : 'Unknown error',
    });
  }
};

// ==========================================
// UPDATE METRICS
// ==========================================

export const updateMetrics = async (
  req: AuthenticatedRequest,
  res: Response<ApiResponse>
): Promise<void> => {
  try {
    const { id: deliveryId } = req.params;
    if (!isValidUuid(deliveryId)) {
      res.status(400).json({ success: false, message: 'ID de delivery inválido', error: 'Invalid UUID' });
      return;
    }
    const body = req.body;
    const safeNonNeg = (v: unknown): number => {
      const n = Number(v);
      return Number.isFinite(n) && n > 0 ? n : 0;
    };
    const metrics: UpdateMetricsRequest = {
      currentSpeed: safeNonNeg(body.currentSpeed),
      averageSpeed: safeNonNeg(body.averageSpeed),
      maxSpeed: safeNonNeg(body.maxSpeed),
      totalDistance:
        body.totalDistance != null
          ? safeNonNeg(body.totalDistance)
          : body.totalDistanceM != null
            ? safeNonNeg(body.totalDistanceM) / 1000
            : 0,
      totalTime: safeNonNeg(body.totalTime),
      validLocations: Math.floor(safeNonNeg(body.validLocations)),
    };

    const mergedMetrics = await sequelize.transaction(async (transaction) => {
      const activeTrip = await Trip.findOne({
        where: { deliveryId, status: 'active' },
        transaction,
        lock: transaction.LOCK.UPDATE,
      });

      if (!activeTrip) return null;

      const prev = activeTrip.getRealTimeMetrics();
      const next: UpdateMetricsRequest = {
        currentSpeed: metrics.currentSpeed,
        averageSpeed: metrics.averageSpeed > 0 ? metrics.averageSpeed : prev?.averageSpeed || 0,
        maxSpeed: Math.max(prev?.maxSpeed || 0, metrics.maxSpeed),
        totalDistance: Math.max((activeTrip as any).mileage || 0, metrics.totalDistance),
        totalTime: Math.max(prev?.totalTime || 0, metrics.totalTime),
        validLocations: Math.max(prev?.validLocations || 0, metrics.validLocations),
      };

      activeTrip.setRealTimeMetrics({
        ...next,
        lastSpeedUpdate: new Date(),
      });

      await activeTrip.save({ transaction });
      return next;
    });

    if (!mergedMetrics) {
      res.status(404).json({
        success: false,
        message: 'No hay viaje activo',
        error: 'No active trip',
      });
      return;
    }

    markDeliverySeen(deliveryId);

    const io = getIO(req);
    io.to('admins').emit('metricsUpdate', {
      deliveryId,
      currentSpeed: mergedMetrics.currentSpeed,
      averageSpeed: mergedMetrics.averageSpeed,
      maxSpeed: mergedMetrics.maxSpeed,
      totalDistance: mergedMetrics.totalDistance,
      totalTime: mergedMetrics.totalTime,
    });

    res.json({
      success: true,
      message: 'Métricas actualizadas',
    });
  } catch (error) {
    console.error('Update metrics error:', error);
    res.status(500).json({
      success: false,
      message: 'Error interno del servidor',
      error: error instanceof Error ? error.message : 'Unknown error',
    });
  }
};

// ==========================================
// HANDLE INACTIVITY ALERT
// ==========================================

export const handleInactivityAlert = async (
  req: AuthenticatedRequest,
  res: Response<ApiResponse>
): Promise<void> => {
  try {
    const { id: deliveryId } = req.params;
    if (!isValidUuid(deliveryId)) {
      res.status(400).json({ success: false, message: 'ID de delivery inválido', error: 'Invalid UUID' });
      return;
    }
    const { lastLocation, minutesInactive, reason } = req.body;

    console.warn(`🚨 Inactivity Alert - Delivery ${deliveryId}:`, {
      lastLocation,
      minutesInactive,
      reason,
      timestamp: new Date().toISOString(),
    });

    const io = getIO(req);
    io.to('admins').emit('inactivityAlert', {
      deliveryId,
      lastLocation,
      minutesInactive,
      reason,
      timestamp: new Date(),
    });

    res.json({
      success: true,
      message: 'Alerta de inactividad recibida',
    });
  } catch (error) {
    console.error('Inactivity alert error:', error);
    res.status(500).json({
      success: false,
      message: 'Error interno del servidor',
      error: error instanceof Error ? error.message : 'Unknown error',
    });
  }
};

// ==========================================
// GET DELIVERY HISTORY
// ==========================================

export const getDeliveryHistory = async (
  req: AuthenticatedRequest,
  res: Response<ApiResponse<{ trips: TripDTO[]; total: number }>>
): Promise<void> => {
  try {
    const { id: deliveryId } = req.params;
    if (!isValidUuid(deliveryId)) {
      res.status(400).json({ success: false, message: 'ID de delivery inválido', error: 'Invalid UUID' });
      return;
    }
    const { limit = 50, offset = 0 } = req.query;

    const trips = await Trip.findAll({
      where: { deliveryId },
      order: [['startTime', 'DESC']],
      limit: Math.min(200, Math.max(1, parseInt(limit as string, 10) || 50)),
      offset: Math.max(0, parseInt(offset as string, 10) || 0),
    });

    const total = await Trip.count({ where: { deliveryId } });

    res.json({
      success: true,
      data: {
        trips: trips.map(toTripDTO),
        total,
      },
    });
  } catch (error) {
    console.error('Get delivery history error:', error);
    res.status(500).json({
      success: false,
      message: 'Error interno del servidor',
      error: error instanceof Error ? error.message : 'Unknown error',
    });
  }
};

// ==========================================
// GET DELIVERY DESTINATION HISTORY
// ==========================================

export const getDeliveryDestinationTimeline = async (
  req: AuthenticatedRequest,
  res: Response<ApiResponse<{ destinations: unknown[]; total: number }>>
): Promise<void> => {
  try {
    const { id: deliveryId } = req.params;
    if (!isValidUuid(deliveryId)) {
      res.status(400).json({ success: false, message: 'ID de delivery inválido', error: 'Invalid UUID' });
      return;
    }
    const destinations = getDeliveryDestinationHistory(deliveryId);

    res.json({
      success: true,
      data: {
        destinations,
        total: destinations.length,
      },
    });
  } catch (error) {
    console.error('Get delivery destination timeline error:', error);
    res.status(500).json({
      success: false,
      message: 'Error interno del servidor',
      error: error instanceof Error ? error.message : 'Unknown error',
    });
  }
};

export const getMyLastDestination = async (
  req: AuthenticatedRequest,
  res: Response<ApiResponse<{ destination: unknown | null }>>
): Promise<void> => {
  try {
    if (!req.user || req.user.role !== 'delivery') {
      res.status(403).json({
        success: false,
        message: 'Solo los repartidores pueden consultar su último destino',
        error: 'Forbidden',
      });
      return;
    }

    const destination = getLastDeliveryDestination(req.user.id);

    res.json({
      success: true,
      data: {
        destination,
      },
    });
  } catch (error) {
    console.error('Error fetching my last destination:', error);
    res.status(500).json({
      success: false,
      message: 'Error al obtener el último destino',
      error: error instanceof Error ? error.message : 'Unknown error',
    });
  }
};

// ==========================================
// GET MY ACTIVE TRIP (for delivery)
// ==========================================

export const getMyActiveTrip = async (
  req: AuthenticatedRequest,
  res: Response<ApiResponse<{ trip: TripDTO | null }>>
): Promise<void> => {
  try {
    if (!req.user) {
      res.status(401).json({
        success: false,
        message: 'No autenticado',
        error: 'Not authenticated',
      });
      return;
    }

    const trip = await Trip.findOne({
      where: { deliveryId: req.user.id, status: 'active' },
    });

    if (trip) {
      (trip as any).totalLocations = await Location.count({
        where: { tripId: (trip as any).id },
      });
    }

    res.json({
      success: true,
      data: {
        trip: trip ? toTripDTO(trip) : null,
      },
    });
  } catch (error) {
    console.error('Get my active trip error:', error);
    res.status(500).json({
      success: false,
      message: 'Error interno del servidor',
      error: error instanceof Error ? error.message : 'Unknown error',
    });
  }
};
