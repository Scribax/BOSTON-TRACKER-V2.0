import fs from 'fs';
import path from 'path';
import {
  acknowledgeDeliveryDestination,
  getDeliveryDestinationHistory,
  getLastDeliveryDestination,
  storeDeliveryDestination,
} from '../deliveryDestinationStore';

describe('deliveryDestinationStore', () => {
  const storePath = path.join(process.cwd(), '.runtime-destinations.json');

  afterAll(() => {
    if (fs.existsSync(storePath)) {
      fs.unlinkSync(storePath);
    }
  });

  it('stores, acknowledges, and retrieves destination history', () => {
    const assignedAt = '2026-11-27T22:00:00.000Z';
    const stored = storeDeliveryDestination('delivery-test-1', {
      deliveryId: 'delivery-test-1',
      deliveryName: 'Test Driver',
      latitude: -34.617,
      longitude: -68.33,
      label: 'Pedido #42',
      assignedAt,
    });

    expect(stored.receivedAt).toBeDefined();
    expect(getLastDeliveryDestination('delivery-test-1')?.label).toBe('Pedido #42');

    acknowledgeDeliveryDestination('delivery-test-1', assignedAt);
    expect(getLastDeliveryDestination('delivery-test-1')?.acknowledgedAt).toBeDefined();
    expect(getDeliveryDestinationHistory('delivery-test-1').length).toBeGreaterThanOrEqual(1);
  });
});
