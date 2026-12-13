import 'dart:async';
import 'dart:convert';

import 'package:battery_plus/battery_plus.dart';
import 'package:dio/dio.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart'
    as local_notifications;
import 'package:geolocator/geolocator.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../config/api_config.dart';

class DeliveryForegroundService {
  static const int serviceId = 24601;
  static const String channelId = 'delivery_foreground_service';

  static const String keyUserId = 'fg_user_id';
  static const String keyToken = 'fg_token';
  static const String keyRefreshToken = 'fg_refresh_token';
  static const String keyTrackingActive = 'fg_tracking_active';
  static const String keyDeliveryName = 'fg_delivery_name';
  static const String keyMainHeartbeatMs = 'fg_main_heartbeat_ms';
  static const String keyLastDestKey = 'fg_last_dest_key';

  static void init() {
    FlutterForegroundTask.init(
      androidNotificationOptions: AndroidNotificationOptions(
        channelId: channelId,
        channelName: 'Boston Tracker Delivery',
        channelDescription: 'Mantiene activo el GPS durante el reparto',
        onlyAlertOnce: true,
        showWhen: false,
        channelImportance: NotificationChannelImportance.LOW,
        priority: NotificationPriority.LOW,
        visibility: NotificationVisibility.VISIBILITY_PUBLIC,
      ),
      iosNotificationOptions: const IOSNotificationOptions(
        showNotification: false,
        playSound: false,
      ),
      foregroundTaskOptions: ForegroundTaskOptions(
        eventAction: ForegroundTaskEventAction.repeat(5000),
        autoRunOnBoot: false,
        autoRunOnMyPackageReplaced: false,
        allowWakeLock: true,
        allowWifiLock: true,
      ),
    );
  }

  /// Syncs session and tracking state to persistent storage + running TaskHandler.
  static Future<void> syncState({
    String? userId,
    String? token,
    String? refreshToken,
    bool? trackingActive,
    String? deliveryName,
    int? mainHeartbeatMs,
    String? lastDestinationKey,
  }) async {
    try {
      if (userId != null) {
        await FlutterForegroundTask.saveData(key: keyUserId, value: userId);
      }
      if (token != null) {
        await FlutterForegroundTask.saveData(key: keyToken, value: token);
      }
      if (refreshToken != null) {
        await FlutterForegroundTask.saveData(
            key: keyRefreshToken, value: refreshToken);
      }
      if (trackingActive != null) {
        await FlutterForegroundTask.saveData(
            key: keyTrackingActive, value: trackingActive);
      }
      if (deliveryName != null) {
        await FlutterForegroundTask.saveData(
            key: keyDeliveryName, value: deliveryName);
      }
      if (mainHeartbeatMs != null) {
        await FlutterForegroundTask.saveData(
            key: keyMainHeartbeatMs, value: mainHeartbeatMs);
      }
      if (lastDestinationKey != null) {
        await FlutterForegroundTask.saveData(
            key: keyLastDestKey, value: lastDestinationKey);
      }

      if (await FlutterForegroundTask.isRunningService) {
        FlutterForegroundTask.sendDataToTask({
          'type': 'syncState',
          if (userId != null) 'userId': userId,
          if (token != null) 'token': token,
          if (refreshToken != null) 'refreshToken': refreshToken,
          if (trackingActive != null) 'trackingActive': trackingActive,
          if (deliveryName != null) 'deliveryName': deliveryName,
          if (mainHeartbeatMs != null) 'mainHeartbeatMs': mainHeartbeatMs,
          if (lastDestinationKey != null)
            'lastDestinationKey': lastDestinationKey,
        });
      }
    } catch (_) {}
  }

  static Future<void> clearState() async {
    try {
      await FlutterForegroundTask.clearAllData();
      if (await FlutterForegroundTask.isRunningService) {
        FlutterForegroundTask.sendDataToTask({'type': 'clearState'});
      }
    } catch (_) {}
  }

  /// Starts or updates the single persistent location foreground service.
  /// Guards against Android 14+ SecurityException when location permission isn't granted yet.
  static Future<bool> start({
    String title = 'Boston Tracker activo',
    String text = 'Esperando viaje',
  }) async {
    try {
      final hasLocationPerm = await Permission.locationWhenInUse.isGranted ||
          await Permission.locationAlways.isGranted;
      if (!hasLocationPerm) {
        return false;
      }

      final running = await FlutterForegroundTask.isRunningService;
      final result = running
          ? await FlutterForegroundTask.updateService(
              notificationTitle: title,
              notificationText: text,
            )
          : await FlutterForegroundTask.startService(
              serviceId: serviceId,
              notificationTitle: title,
              notificationText: text,
              callback: startCallback,
            );
      return result is ServiceRequestSuccess;
    } catch (_) {
      return false;
    }
  }

  static Future<void> update({
    String? title,
    String? text,
  }) async {
    try {
      if (!await FlutterForegroundTask.isRunningService) return;
      await FlutterForegroundTask.updateService(
        notificationTitle: title,
        notificationText: text,
      );
    } catch (_) {}
  }

  static Future<void> stop() async {
    try {
      final running = await FlutterForegroundTask.isRunningService;
      if (!running) return;
      await FlutterForegroundTask.stopService();
    } catch (_) {}
  }
}

@pragma('vm:entry-point')
void startCallback() {
  FlutterForegroundTask.setTaskHandler(DeliveryTaskHandler());
}

class DeliveryTaskHandler extends TaskHandler {
  final Dio _dio = Dio(BaseOptions(
    baseUrl: ApiConfig.baseUrl,
    connectTimeout: const Duration(seconds: 10),
    receiveTimeout: const Duration(seconds: 15),
    headers: const {
      'Content-Type': 'application/json',
      'Accept': 'application/json',
    },
  ));

  final Battery _battery = Battery();
  final local_notifications.FlutterLocalNotificationsPlugin _notifications =
      local_notifications.FlutterLocalNotificationsPlugin();

  String? _userId;
  String? _token;
  String? _refreshToken;
  String? _deliveryName;
  String? _lastDestinationKey;
  bool _trackingActive = false;
  int _mainHeartbeatMs = 0;

  DateTime? _tickStartedAt;
  DateTime? _lastDestinationPollAt;
  DateTime? _lastBackgroundLocationSentAt;
  DateTime? _lastBackgroundStreamEventAt;
  StreamSubscription<Position>? _bgPositionSub;
  Position? _lastBgPosition;
  bool _refreshing = false;

  @override
  Future<void> onStart(DateTime timestamp, TaskStarter starter) async {
    const androidInit =
        local_notifications.AndroidInitializationSettings('@mipmap/ic_launcher');
    await _notifications.initialize(
      const local_notifications.InitializationSettings(android: androidInit),
    );
    await _ensureDestinationChannel();
    await _reloadStateFromStorage();
    await _pollDestination(force: true);
    await _manageBackgroundTracking();
  }

  @override
  void onReceiveData(Object data) {
    if (data is! Map) return;
    final map = Map<String, dynamic>.from(data);
    final type = map['type'];

    if (type == 'clearState') {
      _userId = null;
      _token = null;
      _refreshToken = null;
      _trackingActive = false;
      _mainHeartbeatMs = 0;
      _stopBackgroundGpsStream();
      return;
    }

    if (type == 'syncState') {
      if (map['userId'] is String) _userId = map['userId'] as String;
      if (map['token'] is String) _token = map['token'] as String;
      if (map['refreshToken'] is String) {
        _refreshToken = map['refreshToken'] as String;
      }
      if (map['deliveryName'] is String) {
        _deliveryName = map['deliveryName'] as String;
      }
      if (map['trackingActive'] is bool) {
        _trackingActive = map['trackingActive'] as bool;
        if (!_trackingActive) {
          _stopBackgroundGpsStream();
        }
      }
      if (map['mainHeartbeatMs'] is int) {
        _mainHeartbeatMs = map['mainHeartbeatMs'] as int;
      }
      if (map['lastDestinationKey'] is String) {
        _lastDestinationKey = map['lastDestinationKey'] as String;
      }
    }
  }

  @override
  void onRepeatEvent(DateTime timestamp) {
    // Safety valve: never stay stuck if an async call hung past 30s.
    if (_tickStartedAt != null &&
        DateTime.now().difference(_tickStartedAt!).inSeconds < 30) {
      return;
    }
    _tickStartedAt = DateTime.now();

    Future.wait([
      _pollDestination(),
      _manageBackgroundTracking(),
    ]).whenComplete(() {
      _tickStartedAt = null;
    });
  }

  @override
  Future<void> onDestroy(DateTime timestamp) async {
    await _stopBackgroundGpsStream();
  }

  Future<void> _ensureDestinationChannel() async {
    try {
      final androidPlugin = _notifications.resolvePlatformSpecificImplementation<
          local_notifications.AndroidFlutterLocalNotificationsPlugin>();
      await androidPlugin?.createNotificationChannel(
        const local_notifications.AndroidNotificationChannel(
          'delivery_destination',
          'Delivery destination',
          description: 'Destination sent by admin',
          importance: local_notifications.Importance.high,
          playSound: true,
          enableVibration: true,
        ),
      );
    } catch (_) {}
  }

  Future<void> _reloadStateFromStorage() async {
    try {
      _userId = await FlutterForegroundTask.getData<String>(
              key: DeliveryForegroundService.keyUserId) ??
          _userId;
      _token = await FlutterForegroundTask.getData<String>(
              key: DeliveryForegroundService.keyToken) ??
          _token;
      _refreshToken = await FlutterForegroundTask.getData<String>(
              key: DeliveryForegroundService.keyRefreshToken) ??
          _refreshToken;
      _deliveryName = await FlutterForegroundTask.getData<String>(
              key: DeliveryForegroundService.keyDeliveryName) ??
          _deliveryName;
      _trackingActive = await FlutterForegroundTask.getData<bool>(
              key: DeliveryForegroundService.keyTrackingActive) ??
          _trackingActive;
      _mainHeartbeatMs = await FlutterForegroundTask.getData<int>(
              key: DeliveryForegroundService.keyMainHeartbeatMs) ??
          _mainHeartbeatMs;
      _lastDestinationKey = await FlutterForegroundTask.getData<String>(
              key: DeliveryForegroundService.keyLastDestKey) ??
          _lastDestinationKey;

      // Fallback to 'user' json in SharedPreferences if fg_* keys aren't set yet
      if (_userId == null || _token == null) {
        final prefs = await SharedPreferences.getInstance();
        await prefs.reload();
        final rawUser = prefs.getString('user');
        if (rawUser != null && rawUser.isNotEmpty) {
          final user = jsonDecode(rawUser) as Map<String, dynamic>;
          _userId ??= user['id'] as String?;
          _token ??= user['token'] as String?;
          _refreshToken ??= user['refreshToken'] as String?;
        }
        if (!_trackingActive) {
          _trackingActive = prefs.getBool('delivery_tracking_active') ?? false;
        }
        final legacyMainAt = prefs.getInt('delivery_main_location_at') ?? 0;
        if (legacyMainAt > _mainHeartbeatMs) {
          _mainHeartbeatMs = legacyMainAt;
        }
      }
    } catch (_) {}
  }

  Future<bool> _refreshTokenIfPossible() async {
    if (_refreshing) return false;
    final refreshToken = _refreshToken;
    if (refreshToken == null || refreshToken.isEmpty) return false;

    _refreshing = true;
    try {
      final response = await _dio.post(
        '/auth/refresh',
        data: {'refreshToken': refreshToken},
      );
      if (response.data is Map && response.data['success'] == true) {
        final inner = response.data['data'] ?? {};
        final newToken = inner['token'] as String?;
        final newRefresh = inner['refreshToken'] as String?;
        if (newToken != null && newToken.isNotEmpty) {
          _token = newToken;
          await FlutterForegroundTask.saveData(
              key: DeliveryForegroundService.keyToken, value: newToken);
          if (newRefresh != null && newRefresh.isNotEmpty) {
            _refreshToken = newRefresh;
            await FlutterForegroundTask.saveData(
                key: DeliveryForegroundService.keyRefreshToken,
                value: newRefresh);
          }
          FlutterForegroundTask.sendDataToMain({
            'type': 'tokenRefreshed',
            'token': newToken,
            if (newRefresh != null) 'refreshToken': newRefresh,
          });
          return true;
        }
      }
    } catch (_) {} finally {
      _refreshing = false;
    }
    return false;
  }

  Future<void> _pollDestination({bool force = false}) async {
    if (!force &&
        _lastDestinationPollAt != null &&
        DateTime.now().difference(_lastDestinationPollAt!).inSeconds < 10) {
      return;
    }
    _lastDestinationPollAt = DateTime.now();

    if (_userId == null || _token == null) {
      await _reloadStateFromStorage();
    }
    if (_userId == null || _token == null) return;

    try {
      Response response;
      try {
        response = await _dio.get(
          '/deliveries/my-destination',
          options: Options(headers: {'Authorization': 'Bearer $_token'}),
        );
      } on DioException catch (e) {
        if (e.response?.statusCode == 401 && await _refreshTokenIfPossible()) {
          response = await _dio.get(
            '/deliveries/my-destination',
            options: Options(headers: {'Authorization': 'Bearer $_token'}),
          );
        } else {
          rethrow;
        }
      }

      if (response.data is! Map) return;
      final data = Map<String, dynamic>.from(response.data as Map);
      final destination = data['data']?['destination'];
      if (destination is! Map) return;

      final destMap = Map<String, dynamic>.from(destination);
      final assignedAt = destMap['assignedAt']?.toString();
      if (assignedAt == null) return;

      final key = '$_userId:$assignedAt';
      if (key == _lastDestinationKey) return;

      _lastDestinationKey = key;
      await FlutterForegroundTask.saveData(
          key: DeliveryForegroundService.keyLastDestKey, value: key);

      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final mainIsAlive =
          _mainHeartbeatMs > 0 && (nowMs - _mainHeartbeatMs) < 12000;
      if (!mainIsAlive) {
        try {
          final prefs = await SharedPreferences.getInstance();
          await prefs.setString('lastDestination', jsonEncode(destMap));
        } catch (_) {}
        await _showDestinationNotification(destMap);
      }
      FlutterForegroundTask.sendDataToMain({
        'type': 'deliveryDestination',
        'data': destMap,
      });
    } catch (_) {}
  }

  Future<void> _showDestinationNotification(
      Map<String, dynamic> destination) async {
    try {
      const details = local_notifications.NotificationDetails(
        android: local_notifications.AndroidNotificationDetails(
          'delivery_destination',
          'Delivery destination',
          channelDescription: 'Destination sent by admin',
          importance: local_notifications.Importance.high,
          priority: local_notifications.Priority.high,
          playSound: true,
          enableVibration: true,
        ),
      );
      final deliveryId =
          destination['deliveryId']?.toString() ?? _userId ?? 'delivery';
      final deliveryName = destination['deliveryName']?.toString() ?? 'Delivery';
      final label = destination['label']?.toString() ?? 'Nuevo destino';
      await _notifications.show(
        deliveryId.hashCode,
        'Nueva ubicación asignada',
        '$deliveryName · $label',
        details,
      );
    } catch (_) {}
  }

  Future<void> _manageBackgroundTracking() async {
    await _reloadStateFromStorage();

    if (!_trackingActive || _userId == null || _token == null) {
      await _stopBackgroundGpsStream();
      return;
    }

    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final mainIsAlive =
        _mainHeartbeatMs > 0 && (nowMs - _mainHeartbeatMs) < 12000;

    if (mainIsAlive) {
      await _stopBackgroundGpsStream();
      return;
    }

    // Main UI isolate appears paused/killed while trip is still active -> take over GPS!
    await _ensureBackgroundGpsStream();

    // Watchdog: if stream hasn't delivered recently, run a bounded one-shot fetch
    final streamStale = _lastBackgroundStreamEventAt == null ||
        DateTime.now().difference(_lastBackgroundStreamEventAt!).inSeconds >=
            15;
    final sendStale = _lastBackgroundLocationSentAt == null ||
        DateTime.now().difference(_lastBackgroundLocationSentAt!).inSeconds >=
            8;

    if (streamStale && sendStale) {
      try {
        final pos = await Geolocator.getCurrentPosition(
          locationSettings: AndroidSettings(
            accuracy: LocationAccuracy.high,
            distanceFilter: 0,
            timeLimit: const Duration(seconds: 8),
          ),
        ).timeout(const Duration(seconds: 9));
        await _sendBackgroundPosition(pos);
      } catch (_) {
        // Fallback: if GPS cannot lock inside a building, send heartbeat with last known position if recent (< 5 min)
        if (_lastBgPosition != null &&
            sendStale &&
            DateTime.now().difference(_lastBgPosition!.timestamp).inMinutes <
                5) {
          await _sendBackgroundPosition(_lastBgPosition!, useNowTimestamp: true);
        }
      }
    }
  }

  Future<void> _ensureBackgroundGpsStream() async {
    if (_bgPositionSub != null) return;
    try {
      final settings = AndroidSettings(
        accuracy: LocationAccuracy.bestForNavigation,
        distanceFilter: 0,
        intervalDuration: const Duration(seconds: 3),
      );
      _bgPositionSub = Geolocator.getPositionStream(locationSettings: settings)
          .listen(
        (pos) {
          _lastBackgroundStreamEventAt = DateTime.now();
          _lastBgPosition = pos;
          _sendBackgroundPosition(pos);
        },
        onError: (_) {
          _stopBackgroundGpsStream();
        },
        onDone: () {
          _stopBackgroundGpsStream();
        },
      );
    } catch (_) {
      _bgPositionSub = null;
    }
  }

  Future<void> _stopBackgroundGpsStream() async {
    await _bgPositionSub?.cancel();
    _bgPositionSub = null;
  }

  Future<void> _sendBackgroundPosition(
    Position position, {
    bool useNowTimestamp = false,
  }) async {
    if (!_trackingActive || _userId == null || _token == null) return;
    if (position.accuracy > 150) return;

    if (_lastBackgroundLocationSentAt != null &&
        DateTime.now().difference(_lastBackgroundLocationSentAt!).inSeconds <
            3) {
      return;
    }
    _lastBackgroundLocationSentAt = DateTime.now();

    int? batteryLevel;
    try {
      batteryLevel = await _battery.batteryLevel;
    } catch (_) {}

    final speedKmh = position.speed >= 0 ? position.speed * 3.6 : 0.0;
    final payload = {
      'latitude': position.latitude,
      'longitude': position.longitude,
      'accuracy': position.accuracy,
      'speed': speedKmh,
      'heading': position.heading,
      if (batteryLevel != null) 'batteryLevel': batteryLevel,
      'timestamp': (useNowTimestamp ? DateTime.now() : position.timestamp)
          .toIso8601String(),
    };

    try {
      await _flushBgOfflineQueue();
      await _postLocationWithAuthRetry(payload);
    } on DioException catch (e) {
      if (e.response?.statusCode == 404) {
        // Trip was stopped from dashboard while app was killed
        _trackingActive = false;
        await FlutterForegroundTask.saveData(
            key: DeliveryForegroundService.keyTrackingActive, value: false);
        await _stopBackgroundGpsStream();
        await _clearBgOfflineQueue();
        await DeliveryForegroundService.stop();
        FlutterForegroundTask.sendDataToMain({'type': 'tripStoppedRemote'});
      } else {
        await _bufferBgOfflineLocation(payload);
      }
    } catch (_) {
      await _bufferBgOfflineLocation(payload);
    }
  }

  static const String _bgOfflineQueueKey = 'fg_offline_location_queue';

  Future<void> _bufferBgOfflineLocation(Map<String, dynamic> payload) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_bgOfflineQueueKey);
      final List<Map<String, dynamic>> queue = raw != null
          ? (jsonDecode(raw) as List)
              .map((e) => Map<String, dynamic>.from(e as Map))
              .toList()
          : [];
      if (queue.length >= 500) queue.removeAt(0);
      queue.add(payload);
      await prefs.setString(_bgOfflineQueueKey, jsonEncode(queue));
    } catch (_) {}
  }

  Future<void> _clearBgOfflineQueue() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_bgOfflineQueueKey);
    } catch (_) {}
  }

  Future<void> _flushBgOfflineQueue() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_bgOfflineQueueKey);
      if (raw == null || raw.isEmpty) return;
      final List<Map<String, dynamic>> queue = (jsonDecode(raw) as List)
          .map((e) => Map<String, dynamic>.from(e as Map))
          .toList();
      while (queue.isNotEmpty && _trackingActive) {
        try {
          await _postLocationWithAuthRetry(queue.first);
          queue.removeAt(0);
        } on DioException catch (e) {
          if (e.response?.statusCode == 404) {
            await _clearBgOfflineQueue();
            rethrow;
          }
          break;
        } catch (_) {
          break;
        }
      }
      if (queue.isEmpty) {
        await prefs.remove(_bgOfflineQueueKey);
      } else {
        await prefs.setString(_bgOfflineQueueKey, jsonEncode(queue));
      }
    } catch (_) {}
  }

  Future<void> _postLocationWithAuthRetry(Map<String, dynamic> payload) async {
    try {
      await _dio.post(
        '/deliveries/$_userId/location',
        data: payload,
        options: Options(headers: {'Authorization': 'Bearer $_token'}),
      );
    } on DioException catch (e) {
      if (e.response?.statusCode == 401 && await _refreshTokenIfPossible()) {
        await _dio.post(
          '/deliveries/$_userId/location',
          data: payload,
          options: Options(headers: {'Authorization': 'Bearer $_token'}),
        );
      } else {
        rethrow;
      }
    }
  }
}
