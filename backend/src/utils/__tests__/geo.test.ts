import {
  calculateAverageSpeed,
  calculateHaversineDistance,
  calculateTotalDistance,
  filterGPSNoise,
  formatDistance,
  formatDuration,
  isValidCoordinate,
} from '../geo';

describe('geographic utilities', () => {
  const start = { latitude: -34.617, longitude: -68.33, timestamp: '2026-08-17T12:00:00Z' };
  const nearby = { latitude: -34.6165, longitude: -68.33, timestamp: '2026-08-17T12:01:00Z' };

  it('calculates distance in kilometers and meters', () => {
    const pointA = { lat: start.latitude, lng: start.longitude };
    const pointB = { lat: nearby.latitude, lng: nearby.longitude };

    const kilometers = calculateHaversineDistance(pointA, pointB);
    const meters = calculateHaversineDistance(pointA, pointB, 'm');

    expect(kilometers).toBeCloseTo(0.0556, 3);
    expect(meters).toBeCloseTo(kilometers * 1000, 6);
  });

  it('filters stationary points and unrealistic jumps from traveled distance', () => {
    const jump = { latitude: -34.6, longitude: -68.33, timestamp: '2026-08-17T12:02:00Z' };

    expect(calculateTotalDistance([start, start, nearby, jump])).toBeCloseTo(0.0556, 3);
  });

  it('filters GPS noise and impossible speeds', () => {
    const tooFast = { latitude: -34.607, longitude: -68.33, timestamp: '2026-08-17T12:00:05Z' };

    expect(filterGPSNoise([start, nearby], 15, 120)).toEqual([start, nearby]);
    expect(filterGPSNoise([start, tooFast], 15, 120)).toEqual([start]);
  });

  it('calculates and caps average speed', () => {
    expect(calculateAverageSpeed([start, nearby], 1)).toBeCloseTo(3.34, 1);
    expect(calculateAverageSpeed([start, nearby], 0.01, 45)).toBe(45);
  });

  it('validates coordinates and formats values', () => {
    expect(isValidCoordinate(-34.617, -68.33)).toBe(true);
    expect(isValidCoordinate(91, -68.33)).toBe(false);
    expect(formatDistance(0.125)).toBe('125m');
    expect(formatDistance(1.25)).toBe('1.25km');
    expect(formatDuration(90)).toBe('1h 30min');
  });
});
