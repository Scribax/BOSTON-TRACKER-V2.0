// ==========================================
// TRIPS ROUTES - TypeScript Edition
// ==========================================

import { Router, Response } from 'express';
import { Op, QueryTypes } from 'sequelize';

import { Trip, User, Location, sequelize } from '@models/index';
import { authenticate, authorize } from '@middleware/auth';
import { isValidUuid } from '@utils/validation';
import type { ApiResponse, AuthenticatedRequest } from '../types/index';

const router = Router();

// ==========================================
// GET TRIP HISTORY (Admin)
// ==========================================

router.get('/history', authenticate, authorize('admin'), async (
  req: AuthenticatedRequest,
  res: Response<ApiResponse>
): Promise<void> => {
  try {
    const page = Math.max(1, parseInt(req.query.page as string, 10) || 1);
    const limit = Math.min(500, Math.max(1, parseInt(req.query.limit as string, 10) || 20));
    const allowedSortFields = new Set(['startTime', 'endTime', 'mileage', 'duration', 'averageSpeed']);
    const rawSortBy = (req.query.sortBy as string) || 'endTime';
    const sortBy = allowedSortFields.has(rawSortBy) ? rawSortBy : 'endTime';
    const rawSortOrder = ((req.query.sortOrder as string) || 'DESC').toUpperCase();
    const sortOrder = rawSortOrder === 'ASC' ? 'ASC' : 'DESC';
    const offset = (page - 1) * limit;

    const { count, rows: trips } = await Trip.findAndCountAll({
      where: { status: 'completed' },
      include: [
        {
          model: User,
          as: 'delivery',
          attributes: ['id', 'name', 'employeeId'],
        },
      ],
      order: [[sortBy, sortOrder]],
      limit,
      offset,
    });

    const tripIds = trips.map((t) => (t as any).id as string);
    const statsByTripId = new Map<string, { locationCount: number; maxSpeed: number }>();

    if (tripIds.length > 0) {
      const statsRows = await sequelize.query<{
        tripId: string;
        locationCount: number;
        maxSpeed: number;
      }>(
        `SELECT "tripId", COUNT(*)::int AS "locationCount", COALESCE(MAX("speed"), 0)::float AS "maxSpeed"
         FROM "locations"
         WHERE "tripId" IN (:tripIds)
         GROUP BY "tripId"`,
        { replacements: { tripIds }, type: QueryTypes.SELECT }
      );
      for (const row of statsRows) {
        statsByTripId.set(row.tripId, {
          locationCount: Number(row.locationCount) || 0,
          maxSpeed: Number(row.maxSpeed) || 0,
        });
      }
    }

    const tripsData = trips.map((trip) => {
      const id = (trip as any).id as string;
      const stats = statsByTripId.get(id);
      const durationMin = (trip as any).duration ?? trip.getDuration() ?? 0;
      const avgSpeed = (trip as any).averageSpeed ?? trip.getAverageSpeed() ?? 0;

      return {
        id,
        deliveryId: (trip as any).deliveryId,
        delivery: (trip as any).delivery
          ? {
              name: (trip as any).delivery.name,
              employeeId: (trip as any).delivery.employeeId,
            }
          : null,
        startTime: (trip as any).startTime,
        endTime: (trip as any).endTime,
        totalMileage: (trip as any).mileage || 0,
        totalTime: durationMin * 60,
        averageSpeed: avgSpeed,
        maxSpeed: stats?.maxSpeed ?? 0,
        status: (trip as any).status,
        totalLocations: stats?.locationCount ?? 0,
      };
    });

    res.json({
      success: true,
      data: tripsData,
      meta: {
        count,
        page,
        total: count,
        limit,
      },
    });
  } catch (error) {
    console.error('Get trip history error:', error);
    res.status(500).json({
      success: false,
      message: 'Error interno del servidor',
      error: error instanceof Error ? error.message : 'Unknown error',
    });
  }
});

// ==========================================
// GET TRIP DETAILS
// ==========================================

router.get('/details/:id', authenticate, authorize('admin'), async (
  req: AuthenticatedRequest,
  res: Response<ApiResponse>
): Promise<void> => {
  try {
    const { id } = req.params;
    if (!isValidUuid(id)) {
      res.status(400).json({ success: false, message: 'ID de viaje inválido', error: 'Invalid UUID' });
      return;
    }

    const trip = await Trip.findByPk(id, {
      include: [
        {
          model: User,
          as: 'delivery',
          attributes: ['id', 'name', 'employeeId'],
        },
        {
          model: Location,
          as: 'tripLocations',
          separate: true,
          order: [['timestamp', 'ASC']],
        },
      ],
    });

    if (!trip) {
      res.status(404).json({
        success: false,
        message: 'Viaje no encontrado',
        error: 'Trip not found',
      });
      return;
    }

    res.json({
      success: true,
      data: {
        id: (trip as any).id,
        deliveryId: (trip as any).deliveryId,
        employeeId: (trip as any).delivery?.employeeId,
        startTime: (trip as any).startTime,
        endTime: (trip as any).endTime,
        mileage: (trip as any).mileage,
        duration: (trip as any).duration ?? trip.getDuration(),
        averageSpeed: (trip as any).averageSpeed ?? trip.getAverageSpeed(),
        status: (trip as any).status,
        locations: (trip as any).tripLocations || [],
      },
    });
  } catch (error) {
    console.error('Get trip details error:', error);
    res.status(500).json({
      success: false,
      message: 'Error interno del servidor',
      error: error instanceof Error ? error.message : 'Unknown error',
    });
  }
});

// ==========================================
// DELETE TRIP (Admin)
// ==========================================

router.delete('/details/:id', authenticate, authorize('admin'), async (
  req: AuthenticatedRequest,
  res: Response<ApiResponse>
): Promise<void> => {
  try {
    const { id } = req.params;
    if (!isValidUuid(id)) {
      res.status(400).json({ success: false, message: 'ID de viaje inválido', error: 'Invalid UUID' });
      return;
    }

    const result = await sequelize.transaction(async (transaction) => {
      const trip = await Trip.findByPk(id, { transaction, lock: transaction.LOCK.UPDATE });
      if (!trip) return 'not_found' as const;
      if ((trip as any).status === 'active') return 'active' as const;
      await Location.destroy({ where: { tripId: id }, transaction });
      await trip.destroy({ transaction });
      return 'deleted' as const;
    });

    if (result === 'not_found') {
      res.status(404).json({
        success: false,
        message: 'Viaje no encontrado',
        error: 'Trip not found',
      });
      return;
    }

    if (result === 'active') {
      res.status(400).json({
        success: false,
        message: 'No se puede eliminar un viaje activo',
        error: 'Cannot delete active trip',
      });
      return;
    }

    res.json({
      success: true,
      message: 'Viaje eliminado exitosamente',
    });
  } catch (error) {
    console.error('Delete trip error:', error);
    res.status(500).json({
      success: false,
      message: 'Error interno del servidor',
      error: error instanceof Error ? error.message : 'Unknown error',
    });
  }
});

// ==========================================
// BULK DELETE TRIPS (Admin)
// ==========================================

router.delete('/history/bulk-delete', authenticate, authorize('admin'), async (
  req: AuthenticatedRequest,
  res: Response<ApiResponse>
): Promise<void> => {
  try {
    const ids = Array.isArray(req.body?.ids) ? req.body.ids.filter(isValidUuid) : [];

    if (ids.length === 0) {
      res.status(400).json({
        success: false,
        message: 'No se recibieron viajes para eliminar',
        error: 'No trip ids provided',
      });
      return;
    }

    const bulkResult = await sequelize.transaction(async (transaction) => {
      const trips = await Trip.findAll({
        where: { id: ids },
        transaction,
        lock: transaction.LOCK.UPDATE,
      });
      const activeTrips = trips.filter((trip) => (trip as any).status === 'active');
      if (activeTrips.length > 0) {
        return { error: 'active' as const, deleted: 0 };
      }
      const tripIds = trips.map((t) => (t as any).id as string);
      if (tripIds.length > 0) {
        await Location.destroy({ where: { tripId: tripIds }, transaction });
        await Trip.destroy({ where: { id: tripIds }, transaction });
      }
      return { error: null, deleted: tripIds.length };
    });

    if (bulkResult.error === 'active') {
      res.status(400).json({
        success: false,
        message: 'No se pueden eliminar viajes activos',
        error: 'Cannot delete active trips',
      });
      return;
    }

    res.json({
      success: true,
      message: 'Viajes eliminados exitosamente',
      data: { deleted: bulkResult.deleted },
    });
  } catch (error) {
    console.error('Bulk delete trips error:', error);
    res.status(500).json({
      success: false,
      message: 'Error interno del servidor',
      error: error instanceof Error ? error.message : 'Unknown error',
    });
  }
});

export default router;
