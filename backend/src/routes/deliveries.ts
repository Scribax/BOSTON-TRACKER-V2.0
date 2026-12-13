// ==========================================
// DELIVERY ROUTES - TypeScript Edition
// ==========================================

import { Router } from 'express';

import {
  getActiveDeliveries,
  startDeliveryTrip,
  stopDeliveryTrip,
  updateLocation,
  updateMetrics,
  handleInactivityAlert,
  getDeliveryHistory,
  getMyActiveTrip,
  getDeliveryDestinationTimeline,
  getMyLastDestination,
} from '@controllers/deliveries';
import { authenticate, authorize, authorizeOwnership } from '@middleware/auth';

const router = Router();

// Admin routes
router.get('/', authenticate, authorize('admin'), getActiveDeliveries);

// Delivery routes
router.get('/my-trip', authenticate, authorize('delivery'), getMyActiveTrip);
router.get('/my-destination', authenticate, authorize('delivery'), getMyLastDestination);

// Trip management (delivery or admin)
router.post('/:id/start', authenticate, authorizeOwnership, startDeliveryTrip);
router.post('/:id/stop', authenticate, authorize('admin'), stopDeliveryTrip);
router.post('/:id/location', authenticate, authorizeOwnership, updateLocation);
router.post('/:id/metrics', authenticate, authorizeOwnership, updateMetrics);
router.post('/:id/inactivity-alert', authenticate, authorizeOwnership, handleInactivityAlert);

// History
router.get('/:id/history', authenticate, authorizeOwnership, getDeliveryHistory);
router.get('/:id/destination-timeline', authenticate, authorizeOwnership, getDeliveryDestinationTimeline);

export default router;
