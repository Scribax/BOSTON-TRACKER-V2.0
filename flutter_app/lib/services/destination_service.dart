import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:logger/logger.dart';

import '../models/delivery_destination.dart';
import 'foreground_service.dart';
import 'storage_service.dart';

class DestinationService {
  final StorageService _storage;
  final FlutterLocalNotificationsPlugin _notifications =
      FlutterLocalNotificationsPlugin();
  final Logger _logger = Logger();
  final _controller = StreamController<DeliveryDestination>.broadcast();
  final Queue<String> _processedDestinationOrder = Queue<String>();
  final Set<String> _processedDestinationKeys = <String>{};
  final List<Map<String, dynamic>> _pendingAcks = <Map<String, dynamic>>[];
  bool Function(Map<String, dynamic>)? _emitAck;

  Stream<DeliveryDestination> get destinations => _controller.stream;

  DestinationService(this._storage);

  void bindAckEmitter(bool Function(Map<String, dynamic>) emitAck) {
    _emitAck = emitAck;
  }

  void flushPendingAcks() {
    if (_emitAck == null || _pendingAcks.isEmpty) return;
    final remaining = <Map<String, dynamic>>[];
    for (final ack in _pendingAcks) {
      if (!_emitAck!(ack)) {
        remaining.add(ack);
      }
    }
    _pendingAcks
      ..clear()
      ..addAll(remaining);
  }

  Future<void> init() async {
    const android = AndroidInitializationSettings('@mipmap/ic_launcher');
    const settings = InitializationSettings(android: android);
    await _notifications.initialize(settings);

    try {
      final androidPlugin =
          _notifications.resolvePlatformSpecificImplementation<
              AndroidFlutterLocalNotificationsPlugin>();
      await androidPlugin?.createNotificationChannel(
        const AndroidNotificationChannel(
          'delivery_destination',
          'Delivery destination',
          description: 'Destination sent by admin',
          importance: Importance.high,
          playSound: true,
          enableVibration: true,
        ),
      );
    } catch (_) {}

    _logger.i('DestinationService initialized');
  }

  Future<void> handleIncomingPayload(Map<String, dynamic> payload) async {
    _logger.i('Incoming destination payload: $payload');
    final destination = DeliveryDestination.fromJson(payload);
    final rawAssignedAt =
        destination.rawAssignedAt ?? destination.assignedAt.toIso8601String();
    final destinationKey = '${destination.deliveryId}:$rawAssignedAt';
    if (_processedDestinationKeys.contains(destinationKey)) {
      _logger.w('Duplicate destination ignored: $destinationKey');
      return;
    }

    if (_processedDestinationOrder.length >= 100) {
      final oldest = _processedDestinationOrder.removeFirst();
      _processedDestinationKeys.remove(oldest);
    }
    _processedDestinationOrder.addLast(destinationKey);
    _processedDestinationKeys.add(destinationKey);

    await _storage.saveLastDestination(destination);
    await DeliveryForegroundService.syncState(lastDestinationKey: destinationKey);
    _controller.add(destination);
    await _showNotification(destination);
    final ackPayload = {
      'deliveryId': destination.deliveryId,
      'deliveryName': destination.deliveryName,
      'assignedAt': rawAssignedAt,
      'receivedAt': DateTime.now().toIso8601String(),
    };
    final sent = _emitAck?.call(ackPayload) ?? false;
    if (!sent) {
      _pendingAcks.add(ackPayload);
    }
    _logger.i(
        'Destination stored and notification shown for ${destination.deliveryId}');
  }

  Future<void> _showNotification(DeliveryDestination destination) async {
    const details = NotificationDetails(
      android: AndroidNotificationDetails(
        'delivery_destination',
        'Delivery destination',
        channelDescription: 'Destination sent by admin',
        importance: Importance.high,
        priority: Priority.high,
        playSound: true,
        enableVibration: true,
      ),
    );

    await _notifications.show(
      destination.deliveryId.hashCode,
      'Nueva ubicación asignada',
      destination.label ?? destination.deliveryName,
      details,
      payload: jsonEncode(destination.toJson()),
    );
  }

  Future<bool> openInMaps(DeliveryDestination destination) async {
    _logger.i(
        'Opening Maps for ${destination.latitude}, ${destination.longitude}');
    final label = destination.label ?? destination.deliveryName;
    final webUri = Uri.parse(
      'https://www.google.com/maps/search/?api=1&query=${destination.latitude},${destination.longitude}',
    );
    final primaryUri = defaultTargetPlatform == TargetPlatform.android
        ? Uri.parse(
            'geo:${destination.latitude},${destination.longitude}?q=${destination.latitude},${destination.longitude}(${Uri.encodeComponent(label)})',
          )
        : webUri;

    try {
      final launched = await launchUrl(
        primaryUri,
        mode: LaunchMode.externalApplication,
      );
      if (launched) return true;

      if (primaryUri != webUri) {
        return await launchUrl(
          webUri,
          mode: LaunchMode.externalApplication,
        );
      }
      return false;
    } catch (e, st) {
      _logger.e('Failed to open primary Maps URI', error: e, stackTrace: st);
      try {
        return await launchUrl(webUri, mode: LaunchMode.externalApplication);
      } catch (_) {
        return false;
      }
    }
  }

  Future<DeliveryDestination?> getLastDestination() async {
    return _storage.getLastDestination();
  }

  void dispose() {
    _controller.close();
  }
}
