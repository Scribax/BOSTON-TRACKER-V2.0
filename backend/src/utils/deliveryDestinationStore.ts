import fs from 'fs';
import path from 'path';
import type { DeliveryDestinationPayload } from '../types';

type StoredDestination = DeliveryDestinationPayload & {
  receivedAt: string;
  acknowledgedAt?: string;
};

const STORE_FILE = path.join(process.cwd(), '.runtime-destinations.json');
const lastDestinationByDelivery = new Map<string, StoredDestination>();
const destinationHistoryByDelivery = new Map<string, StoredDestination[]>();

function loadFromDisk(): void {
  try {
    if (!fs.existsSync(STORE_FILE)) return;
    const raw = fs.readFileSync(STORE_FILE, 'utf8');
    if (!raw) return;
    const parsed = JSON.parse(raw) as {
      last?: Record<string, StoredDestination>;
      history?: Record<string, StoredDestination[]>;
    };
    if (parsed.last) {
      for (const [k, v] of Object.entries(parsed.last)) {
        lastDestinationByDelivery.set(k, v);
      }
    }
    if (parsed.history) {
      for (const [k, v] of Object.entries(parsed.history)) {
        if (Array.isArray(v)) {
          destinationHistoryByDelivery.set(k, v.slice(-20));
        }
      }
    }
  } catch (err) {
    console.warn('Could not load destination store:', err);
  }
}

function saveToDisk(): void {
  try {
    const payload = {
      last: Object.fromEntries(lastDestinationByDelivery.entries()),
      history: Object.fromEntries(destinationHistoryByDelivery.entries()),
    };
    const tmpFile = `${STORE_FILE}.tmp-${process.pid}`;
    fs.writeFileSync(tmpFile, JSON.stringify(payload), 'utf8');
    fs.renameSync(tmpFile, STORE_FILE);
  } catch (err) {
    console.warn('Could not persist destination store:', err);
  }
}

loadFromDisk();

export const storeDeliveryDestination = (
  deliveryId: string,
  payload: DeliveryDestinationPayload
): StoredDestination => {
  const stored: StoredDestination = {
    ...payload,
    receivedAt: new Date().toISOString(),
  };

  lastDestinationByDelivery.set(deliveryId, stored);

  const history = destinationHistoryByDelivery.get(deliveryId) ?? [];
  history.push(stored);
  destinationHistoryByDelivery.set(deliveryId, history.slice(-20));
  saveToDisk();

  return stored;
};

export const getLastDeliveryDestination = (deliveryId: string): StoredDestination | null => {
  return lastDestinationByDelivery.get(deliveryId) ?? null;
};

export const getDeliveryDestinationHistory = (deliveryId: string): StoredDestination[] => {
  return destinationHistoryByDelivery.get(deliveryId) ?? [];
};

export const acknowledgeDeliveryDestination = (deliveryId: string, assignedAt: string): void => {
  const current = lastDestinationByDelivery.get(deliveryId);
  if (current && current.assignedAt === assignedAt) {
    current.acknowledgedAt = new Date().toISOString();
    lastDestinationByDelivery.set(deliveryId, current);
  }

  const history = destinationHistoryByDelivery.get(deliveryId);
  if (!history) {
    saveToDisk();
    return;
  }

  const updated = history.map((item) =>
    item.assignedAt === assignedAt
      ? { ...item, acknowledgedAt: new Date().toISOString() }
      : item
  );
  destinationHistoryByDelivery.set(deliveryId, updated);
  saveToDisk();
};

export const clearDeliveryDestinations = (deliveryId: string): void => {
  lastDestinationByDelivery.delete(deliveryId);
  destinationHistoryByDelivery.delete(deliveryId);
  saveToDisk();
};
