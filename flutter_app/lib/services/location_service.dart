import 'dart:async';
import 'dart:math' show pi, sin, cos, sqrt, atan2;
import 'package:battery_plus/battery_plus.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:geolocator/geolocator.dart';
import 'package:logger/logger.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'api_service.dart';
import 'foreground_service.dart';
import 'storage_service.dart';

class TrackingReadiness {
  final bool gpsEnabled;
  final bool locationWhenInUseGranted;
  final bool locationAlwaysGranted;
  final bool notificationGranted;
  final bool batteryOptimizationIgnored;

  const TrackingReadiness({
    required this.gpsEnabled,
    required this.locationWhenInUseGranted,
    required this.locationAlwaysGranted,
    required this.notificationGranted,
    required this.batteryOptimizationIgnored,
  });

  bool get canStartTrip => gpsEnabled && locationWhenInUseGranted;
  bool get isFullyOptimized =>
      gpsEnabled &&
      locationWhenInUseGranted &&
      locationAlwaysGranted &&
      notificationGranted &&
      batteryOptimizationIgnored;
}

/// LocationService handles GPS tracking, watchdog recovery, persisted offline queue,
/// and backend synchronization. Foreground survival is anchored by DeliveryForegroundService.
class LocationService {
  final ApiService _apiService;
  final StorageService _storage;
  final Logger _logger = Logger();
  final Battery _battery = Battery();

  final _metricsController = StreamController<TripMetrics>.broadcast();
  final _tripNotFoundController = StreamController<void>.broadcast();
  final _gpsWarningController = StreamController<String?>.broadcast();

  Stream<TripMetrics> get metrics => _metricsController.stream;
  Stream<void> get onTripNotFound => _tripNotFoundController.stream;
  Stream<String?> get gpsWarnings => _gpsWarningController.stream;

  StreamSubscription<Position>? _positionStream;
  Timer? _metricsTimer;
  Timer? _batteryTimer;
  Timer? _watchdogTimer;

  Position? _lastPosition;
  Position? _pendingJumpCandidate;
  int _consecutiveJumpCount = 0;

  double _totalDistanceKm = 0.0;
  double _maxSpeed = 0.0;
  final List<double> _speedSamples = [];
  int _validLocations = 0;
  DateTime? _startTime;
  DateTime? _lastSentTime;
  DateTime? _lastStreamEventAt;
  DateTime? _lastValidFixAt;
  int? _batteryLevel;

  String? _activeDeliveryName;
  bool _isTracking = false;
  bool _isFlushing = false;
  bool _isSendingLive = false;
  bool _useLocationManagerFallback = false;
  int _consecutiveStalls = 0;

  final List<Map<String, dynamic>> _offlineQueue = [];
  static const int _maxOfflineQueue = 1000;

  bool get isTracking => _isTracking;
  int get queuedOfflineCount => _offlineQueue.length;

  LocationService(this._apiService, this._storage);

  Future<TrackingReadiness> getTrackingReadiness() async {
    bool gpsEnabled = false;
    try {
      gpsEnabled = await Geolocator.isLocationServiceEnabled();
    } catch (_) {}

    bool whenInUse = false;
    bool always = false;
    bool notification = true;
    bool batteryIgnored = false;

    try {
      whenInUse = await Permission.locationWhenInUse.isGranted;
      always = await Permission.locationAlways.isGranted;
      if (await Permission.notification.isDenied) {
        notification = false;
      } else {
        notification = await Permission.notification.isGranted;
      }
      batteryIgnored =
          await FlutterForegroundTask.isIgnoringBatteryOptimizations;
    } catch (e) {
      _logger.w('Readiness check error: $e');
    }

    return TrackingReadiness(
      gpsEnabled: gpsEnabled,
      locationWhenInUseGranted: whenInUse || always,
      locationAlwaysGranted: always,
      notificationGranted: notification,
      batteryOptimizationIgnored: batteryIgnored,
    );
  }

  /// Requests location, background location, notification, and battery exemption permissions.
  Future<TrackingReadiness> requestTrackingPermissions() async {
    try {
      if (!await Permission.locationWhenInUse.isGranted) {
        await Permission.locationWhenInUse.request();
      }
      if (await Permission.notification.isDenied) {
        await Permission.notification.request();
      }
      if (await Permission.locationWhenInUse.isGranted &&
          !await Permission.locationAlways.isGranted) {
        await Permission.locationAlways.request();
      }
      if (!await FlutterForegroundTask.isIgnoringBatteryOptimizations) {
        await FlutterForegroundTask.requestIgnoreBatteryOptimization();
      }
    } catch (e) {
      _logger.w('Permission request warning: $e');
    }
    return getTrackingReadiness();
  }

  Future<bool> checkPermissions() async {
    final readiness = await requestTrackingPermissions();
    return readiness.canStartTrip;
  }

  Future<Position?> getCurrentQuickPosition() async {
    try {
      return await Geolocator.getCurrentPosition(
        locationSettings: AndroidSettings(
          accuracy: LocationAccuracy.high,
          distanceFilter: 0,
          timeLimit: const Duration(seconds: 6),
        ),
      );
    } catch (_) {
      try {
        return await Geolocator.getLastKnownPosition();
      } catch (_) {
        return null;
      }
    }
  }

  void startTracking({
    String? deliveryName,
    double initialDistanceKm = 0.0,
    DateTime? initialStartTime,
    int initialValidLocations = 0,
  }) {
    if (_isTracking) return;
    _isTracking = true;
    _activeDeliveryName = deliveryName;
    _startTime = initialStartTime ?? DateTime.now();
    _totalDistanceKm = initialDistanceKm;
    _maxSpeed = 0.0;
    _speedSamples.clear();
    _validLocations = initialValidLocations;
    _lastPosition = null;
    _pendingJumpCandidate = null;
    _consecutiveJumpCount = 0;
    _lastSentTime = null;
    _lastStreamEventAt = DateTime.now();
    _lastValidFixAt = null;
    _batteryLevel = null;
    _useLocationManagerFallback = false;
    _consecutiveStalls = 0;

    // Load persisted offline queue from previous run
    _offlineQueue
      ..clear()
      ..addAll(_storage.getOfflineLocationQueue());

    _startGpsStream();
    _setTrackingState(true, deliveryName: deliveryName);
    _startMetricsTimer();
    _refreshBatteryLevel();
    _startBatteryTimer();
    _startWatchdogTimer();

    // Flush any leftover offline points (and any points buffered by background isolate) right away
    _mergeBackgroundOfflineQueue().then((_) {
      if (_offlineQueue.isNotEmpty) {
        _flushPendingOfflineLocations();
      }
    });

    _logger.i(
        'LocationService started (queued=${_offlineQueue.length}, initialKm=$_totalDistanceKm)');
  }

  void stopTracking() {
    if (_isTracking) {
      _isTracking = false;
      _positionStream?.cancel();
      _positionStream = null;
      _metricsTimer?.cancel();
      _metricsTimer = null;
      _batteryTimer?.cancel();
      _batteryTimer = null;
      _watchdogTimer?.cancel();
      _watchdogTimer = null;
      _gpsWarningController.add(null);
      _logger.i('LocationService stopped');
    }
    _setTrackingState(false);
  }

  Future<void> clearOfflineQueue() async {
    _offlineQueue.clear();
    await _storage.clearOfflineLocationQueue();
  }

  Future<void> _mergeBackgroundOfflineQueue() async {
    final bgPoints = await _storage.drainBackgroundOfflineQueue();
    if (bgPoints.isEmpty) return;

    _offlineQueue.addAll(bgPoints);
    _offlineQueue.sort((a, b) {
      final ta = a['timestamp']?.toString() ?? '';
      final tb = b['timestamp']?.toString() ?? '';
      return ta.compareTo(tb);
    });
    if (_offlineQueue.length > _maxOfflineQueue) {
      _offlineQueue.removeRange(0, _offlineQueue.length - _maxOfflineQueue);
    }
    await _storage.saveOfflineLocationQueue(
      List<Map<String, dynamic>>.from(_offlineQueue),
    );
    _logger.i('Merged ${bgPoints.length} background offline GPS points');
  }

  void flushQueue() {
    if (!_isTracking) return;
    _mergeBackgroundOfflineQueue().then((_) {
      _flushPendingOfflineLocations();
    });
    if (_lastPosition != null) {
      _sendMetrics(_lastPosition!);
    }
  }

  void _startGpsStream() {
    _positionStream?.cancel();
    if (!_isTracking) return;

    final settings = AndroidSettings(
      accuracy: LocationAccuracy.bestForNavigation,
      distanceFilter: 0,
      intervalDuration: const Duration(seconds: 3),
      forceLocationManager: _useLocationManagerFallback,
    );

    _positionStream =
        Geolocator.getPositionStream(locationSettings: settings).listen(
      (position) {
        _lastStreamEventAt = DateTime.now();
        _consecutiveStalls = 0;
        _gpsWarningController.add(null);
        _onPosition(position);
      },
      onError: (e) {
        _logger.e('GPS stream error: $e — restarting in 3s');
        _gpsWarningController.add('Reconectando señal GPS...');
        Future.delayed(const Duration(seconds: 3), () {
          if (_isTracking) _startGpsStream();
        });
      },
      onDone: () {
        _logger.w('GPS stream closed unexpectedly — restarting in 2s');
        Future.delayed(const Duration(seconds: 2), () {
          if (_isTracking) _startGpsStream();
        });
      },
    );
  }

  void _startWatchdogTimer() {
    _watchdogTimer?.cancel();
    _watchdogTimer =
        Timer.periodic(const Duration(seconds: 10), (_) async {
      if (!_isTracking) return;

      // Keep background isolate informed that main isolate is alive
      await _markMainLocationHeartbeat();

      final serviceEnabled = await Geolocator.isLocationServiceEnabled()
          .catchError((_) => true);
      if (!serviceEnabled) {
        _gpsWarningController.add('GPS del teléfono desactivado');
        return;
      }

      final now = DateTime.now();
      final sinceLastStream = _lastStreamEventAt != null
          ? now.difference(_lastStreamEventAt!).inSeconds
          : 999;

      // If stream went silent for >= 15s, try an explicit one-shot fix
      if (sinceLastStream >= 15) {
        _logger.w('GPS stream silent for ${sinceLastStream}s — probing fix');
        try {
          final pos = await Geolocator.getCurrentPosition(
            locationSettings: AndroidSettings(
              accuracy: LocationAccuracy.high,
              distanceFilter: 0,
              forceLocationManager: _useLocationManagerFallback,
              timeLimit: const Duration(seconds: 8),
            ),
          );
          _lastStreamEventAt = DateTime.now();
          _consecutiveStalls = 0;
          _gpsWarningController.add(null);
          _onPosition(pos);
          return;
        } catch (e) {
          _logger.w('Watchdog getCurrentPosition failed: $e');
        }
      }

      // If stream is still silent >= 25s, restart the stream (and swap provider if stalled twice)
      if (sinceLastStream >= 25) {
        _consecutiveStalls++;
        if (_consecutiveStalls >= 2) {
          _useLocationManagerFallback = !_useLocationManagerFallback;
          _consecutiveStalls = 0;
          _logger.w(
              'Switching GPS provider fallback: forceLocationManager=$_useLocationManagerFallback');
        }
        _startGpsStream();
      }

      // Keep server online if indoors/no valid GPS fix recently (> 25s) and we have a recent anchor
      final sinceLastSent = _lastSentTime != null
          ? now.difference(_lastSentTime!).inSeconds
          : 999;
      if (sinceLastSent >= 25 && _lastPosition != null) {
        _sendMetrics(_lastPosition!);
      }
    });
  }

  void _onPosition(Position p) {
    // Allow initial fixes up to 150m accuracy for fast startup; 100m afterwards
    final maxAccuracyAllowed = _validLocations < 3 ? 150.0 : 100.0;
    if (p.accuracy > maxAccuracyAllowed) {
      _logger.d('Discarded low-accuracy fix: ${p.accuracy.toStringAsFixed(1)}m');
      return;
    }

    double distKm = 0;
    double speedKmh = 0;
    bool isStationary = false;

    if (_lastPosition != null) {
      distKm = _haversine(
        _lastPosition!.latitude,
        _lastPosition!.longitude,
        p.latitude,
        p.longitude,
      );
      if (distKm * 1000 < 3) {
        isStationary = true;
        _pendingJumpCandidate = null;
        _consecutiveJumpCount = 0;
      } else {
        final timeDiffSeconds =
            p.timestamp.difference(_lastPosition!.timestamp).inMilliseconds.abs() /
                1000.0;
        final timeDiffHours =
            (timeDiffSeconds >= 0.5 ? timeDiffSeconds : 0.5) / 3600.0;
        speedKmh = distKm / timeDiffHours;

        if (speedKmh > 150) {
          // Guard against permanent lock-out after tunnels / dead zones:
          // if 3 consecutive points agree on the new area, re-anchor without adding jump distance.
          if (_pendingJumpCandidate != null) {
            final jumpConsistencyKm = _haversine(
              _pendingJumpCandidate!.latitude,
              _pendingJumpCandidate!.longitude,
              p.latitude,
              p.longitude,
            );
            if (jumpConsistencyKm < 0.3) {
              _consecutiveJumpCount++;
            } else {
              _consecutiveJumpCount = 1;
            }
          } else {
            _consecutiveJumpCount = 1;
          }
          _pendingJumpCandidate = p;

          if (_consecutiveJumpCount < 3) {
            _logger.w(
                'Filtered GPS jump (${speedKmh.toStringAsFixed(0)} km/h, count=$_consecutiveJumpCount)');
            return;
          }
          _logger.i(
              'Re-anchoring GPS position after $_consecutiveJumpCount consistent fixes post-deadzone');
          _pendingJumpCandidate = null;
          _consecutiveJumpCount = 0;
          distKm = 0;
        } else {
          _pendingJumpCandidate = null;
          _consecutiveJumpCount = 0;
          _totalDistanceKm += distKm;
        }
      }
    }

    speedKmh = p.speed > 0 ? p.speed * 3.6 : speedKmh;
    if (speedKmh > 150) speedKmh = 0.0;
    if (speedKmh > _maxSpeed) _maxSpeed = speedKmh;

    if (!isStationary) {
      _speedSamples.add(speedKmh);
      if (_speedSamples.length > 10) _speedSamples.removeAt(0);
    }

    _validLocations++;
    _lastPosition = p;
    _lastValidFixAt = DateTime.now();

    final avgSpeed = _speedSamples.isEmpty
        ? 0.0
        : _speedSamples.reduce((a, b) => a + b) / _speedSamples.length;
    final durationSeconds = _startTime != null
        ? DateTime.now().difference(_startTime!).inSeconds
        : 0;

    _metricsController.add(TripMetrics(
      currentSpeed: isStationary ? 0 : speedKmh.round(),
      averageSpeed: avgSpeed.round(),
      maxSpeed: _maxSpeed.round(),
      totalDistanceM: (_totalDistanceKm * 1000).round(),
      totalTime: durationSeconds,
      validLocations: _validLocations,
    ));

    // Send every 3s when moving, or 12s heartbeat when stationary so dashboard keeps driver Online
    final now = DateTime.now();
    final minIntervalSeconds = isStationary ? 12 : 3;
    if (_lastSentTime != null &&
        now.difference(_lastSentTime!).inSeconds < minIntervalSeconds) {
      return;
    }
    _lastSentTime = now;
    _markMainLocationHeartbeat();

    final effectiveSpeed = isStationary ? 0.0 : speedKmh;
    final capturedAt = p.timestamp;
    final locationPayload = {
      'latitude': p.latitude,
      'longitude': p.longitude,
      'accuracy': p.accuracy,
      'speed': effectiveSpeed,
      'heading': p.heading,
      'batteryLevel': _batteryLevel,
      'timestamp': capturedAt.toIso8601String(),
    };

    // Preserve chronological order: if a queue/flush or live POST is active, append directly and flush sequentially
    if (_offlineQueue.isNotEmpty || _isFlushing || _isSendingLive) {
      _bufferOfflineLocation(locationPayload);
      _flushPendingOfflineLocations();
      return;
    }

    _isSendingLive = true;
    _apiService
        .updateLocation(
      latitude: p.latitude,
      longitude: p.longitude,
      accuracy: p.accuracy,
      speed: effectiveSpeed,
      heading: p.heading,
      batteryLevel: _batteryLevel,
      capturedAt: capturedAt,
    )
        .then((res) {
      _isSendingLive = false;
      if (res.success) {
        if (_offlineQueue.isNotEmpty) {
          _flushPendingOfflineLocations();
        }
      } else if (res.code == 404) {
        // Trip no longer active on server
        _logger.w('Server returned 404 on /location — stopping tracking');
        _offlineQueue.clear();
        _storage.clearOfflineLocationQueue();
        stopTracking();
        _tripNotFoundController.add(null);
      } else {
        _logger.w('Location HTTP failed (${res.code}): ${res.error}; queuing');
        _bufferOfflineLocation(locationPayload);
      }
    }).catchError((e) {
      _isSendingLive = false;
      _logger.w('Location HTTP send error, queuing: $e');
      _bufferOfflineLocation(locationPayload);
      return null;
    });
  }

  void _bufferOfflineLocation(Map<String, dynamic> payload) {
    if (_offlineQueue.length >= _maxOfflineQueue) {
      _offlineQueue.removeAt(0);
    }
    _offlineQueue.add(payload);
    _storage.saveOfflineLocationQueue(List<Map<String, dynamic>>.from(_offlineQueue));
    _logger.i('Offline location buffered. Total queued: ${_offlineQueue.length}');
  }

  Future<void> _flushPendingOfflineLocations() async {
    if (_isFlushing || _offlineQueue.isEmpty || !_isTracking) return;
    _isFlushing = true;

    try {
      _logger.i('Flushing ${_offlineQueue.length} offline locations...');
      var flushed = 0;

      while (_offlineQueue.isNotEmpty && _isTracking) {
        final item = _offlineQueue.first;
        DateTime? capturedAt;
        final rawTs = item['timestamp']?.toString();
        if (rawTs != null) {
          capturedAt = DateTime.tryParse(rawTs);
        }

        final response = await _apiService.updateLocation(
          latitude: (item['latitude'] as num).toDouble(),
          longitude: (item['longitude'] as num).toDouble(),
          accuracy: (item['accuracy'] as num?)?.toDouble(),
          speed: (item['speed'] as num?)?.toDouble(),
          heading: (item['heading'] as num?)?.toDouble(),
          batteryLevel: (item['batteryLevel'] as num?)?.toInt(),
          capturedAt: capturedAt,
        );

        if (response.success) {
          _offlineQueue.removeAt(0);
          flushed++;
          if (flushed % 5 == 0) {
            await _storage.saveOfflineLocationQueue(
                List<Map<String, dynamic>>.from(_offlineQueue));
          }
        } else if (response.code == 404) {
          _offlineQueue.clear();
          await _storage.clearOfflineLocationQueue();
          stopTracking();
          _tripNotFoundController.add(null);
          break;
        } else if (response.code != null &&
            response.code! >= 400 &&
            response.code! < 500 &&
            response.code != 401 &&
            response.code != 429) {
          // Drop malformed point instead of blocking the entire queue forever
          _offlineQueue.removeAt(0);
        } else {
          // Network or rate-limit failure: preserve chronological order and retry next cycle
          break;
        }
      }

      await _storage.saveOfflineLocationQueue(
          List<Map<String, dynamic>>.from(_offlineQueue));
      _logger.i(
          'Offline flush done: flushed=$flushed remaining=${_offlineQueue.length}');
    } catch (e) {
      _logger.w('Error flushing offline locations: $e');
    } finally {
      _isFlushing = false;
    }
  }

  Future<void> _setTrackingState(bool active, {String? deliveryName}) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('delivery_tracking_active', active);
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      if (active) {
        await prefs.setInt('delivery_main_location_at', nowMs);
      } else {
        await prefs.remove('delivery_main_location_at');
      }
      await DeliveryForegroundService.syncState(
        trackingActive: active,
        deliveryName: deliveryName,
        mainHeartbeatMs: active ? nowMs : 0,
      );
    } catch (e) {
      _logger.w('Unable to persist tracking state: $e');
    }
  }

  Future<void> _markMainLocationHeartbeat() async {
    try {
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt('delivery_main_location_at', nowMs);
      await DeliveryForegroundService.syncState(
        trackingActive: _isTracking,
        mainHeartbeatMs: nowMs,
        deliveryName: _activeDeliveryName,
      );
    } catch (_) {}
  }

  void _startMetricsTimer() {
    _metricsTimer?.cancel();
    _metricsTimer = Timer.periodic(const Duration(seconds: 20), (_) {
      if (_lastPosition != null && _isTracking) {
        _sendMetrics(_lastPosition!);
      }
    });
  }

  void _startBatteryTimer() {
    _batteryTimer?.cancel();
    _batteryTimer = Timer.periodic(const Duration(minutes: 1), (_) {
      _refreshBatteryLevel();
    });
  }

  Future<void> _refreshBatteryLevel() async {
    try {
      _batteryLevel = await _battery.batteryLevel;
      _logger.d('Battery level: $_batteryLevel%');
    } catch (e) {
      _logger.w('Unable to read battery level: $e');
    }
  }

  void _sendMetrics(Position p) {
    final avgSpeed = _speedSamples.isEmpty
        ? 0.0
        : _speedSamples.reduce((a, b) => a + b) / _speedSamples.length;
    final durationSeconds = _startTime != null
        ? DateTime.now().difference(_startTime!).inSeconds
        : 0;
    final recentSpeed = (_lastValidFixAt != null &&
            DateTime.now().difference(_lastValidFixAt!).inSeconds < 15 &&
            p.speed >= 0)
        ? (p.speed * 3.6).round()
        : 0;

    _apiService
        .updateMetrics(
      currentSpeed: recentSpeed,
      averageSpeed: avgSpeed.round(),
      maxSpeed: _maxSpeed.round(),
      totalDistanceM: (_totalDistanceKm * 1000).round(),
      totalTime: durationSeconds,
      validLocations: _validLocations,
      latitude: p.latitude,
      longitude: p.longitude,
    )
        .then((res) {
      if (res.code == 404) {
        _offlineQueue.clear();
        _storage.clearOfflineLocationQueue();
        stopTracking();
        _tripNotFoundController.add(null);
      }
    }).catchError((e) {
      _logger.w('Metrics HTTP send failed silently: $e');
    });
  }

  double _haversine(double lat1, double lon1, double lat2, double lon2) {
    const r = 6371.0;
    final dLat = _toRad(lat2 - lat1);
    final dLon = _toRad(lon2 - lon1);
    final a = sin(dLat / 2) * sin(dLat / 2) +
        cos(_toRad(lat1)) *
            cos(_toRad(lat2)) *
            sin(dLon / 2) *
            sin(dLon / 2);
    return r * 2 * atan2(sqrt(a), sqrt(1 - a));
  }

  double _toRad(double deg) => deg * pi / 180;

  void dispose() {
    stopTracking();
    _metricsController.close();
    _tripNotFoundController.close();
    _gpsWarningController.close();
  }
}

class TripMetrics {
  final int currentSpeed;
  final int averageSpeed;
  final int maxSpeed;
  final int totalDistanceM;
  final int totalTime;
  final int validLocations;

  TripMetrics({
    required this.currentSpeed,
    required this.averageSpeed,
    required this.maxSpeed,
    required this.totalDistanceM,
    required this.totalTime,
    required this.validLocations,
  });
}
