import 'dart:async';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'api_service.dart';
import 'destination_service.dart';
import 'location_service.dart';
import 'socket_service.dart';
import 'storage_service.dart';

class AppSession {
  AppSession._();

  static final AppSession instance = AppSession._();

  late final StorageService storageService;
  late final ApiService apiService;
  late final LocationService locationService;
  late final DestinationService destinationService;
  final SocketService socketService = SocketService();

  final _backgroundTripStoppedController = StreamController<void>.broadcast();
  Stream<void> get onBackgroundTripStopped =>
      _backgroundTripStoppedController.stream;

  bool _initialized = false;

  Future<void> init() async {
    if (_initialized) return;

    storageService = StorageService();
    await storageService.init();

    apiService = ApiService(storageService);
    locationService = LocationService(apiService, storageService);
    destinationService = DestinationService(storageService);
    await destinationService.init();
    destinationService.bindAckEmitter((payload) {
      if (!socketService.isConnected) return false;
      socketService.emit('deliveryDestinationAck', payload);
      return true;
    });
    socketService.onConnected = () {
      destinationService.flushPendingAcks();
    };

    FlutterForegroundTask.addTaskDataCallback(_handleForegroundTaskData);

    _initialized = true;
  }

  void _handleForegroundTaskData(Object data) {
    if (data is! Map) return;
    final map = Map<String, dynamic>.from(data);
    final type = map['type'];

    if (type == 'deliveryDestination' && map['data'] is Map) {
      destinationService
          .handleIncomingPayload(Map<String, dynamic>.from(map['data']));
    } else if (type == 'tokenRefreshed') {
      final token = map['token'] as String?;
      final refreshToken = map['refreshToken'] as String?;
      if (token != null && token.isNotEmpty) {
        storageService.saveToken(token);
        socketService.updateToken(token);
      }
      if (refreshToken != null && refreshToken.isNotEmpty) {
        storageService.saveRefreshToken(refreshToken);
      }
    } else if (type == 'tripStoppedRemote') {
      locationService.stopTracking();
      _backgroundTripStoppedController.add(null);
    }
  }
}
