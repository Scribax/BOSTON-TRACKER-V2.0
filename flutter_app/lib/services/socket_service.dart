import 'package:socket_io_client/socket_io_client.dart' as io;
import 'package:logger/logger.dart';
import 'dart:async';
import '../config/api_config.dart';

class SocketService {
  io.Socket? _socket;
  final Logger _logger = Logger();
  final _eventController = StreamController<Map<String, dynamic>>.broadcast();
  String? _lastUserId;
  String? _lastToken;
  bool _handlersRegistered = false;
  bool _wasDisconnected = false;
  void Function(Map<String, dynamic>)? onDeliveryDestinationAck;
  void Function()? onConnected;

  Stream<Map<String, dynamic>> get events => _eventController.stream;

  bool get isConnected => _socket?.connected ?? false;

  void emit(String event, [dynamic data]) {
    _logger.d('Socket emit: $event connected=$isConnected data=$data');
    _socket?.emit(event, data);
  }

  void updateToken(String token) {
    final tokenChanged = _lastToken != null && _lastToken != token;
    _lastToken = token;
    _applyAuth();
    _logger.i('Socket auth token updated');

    if (tokenChanged && _socket != null) {
      final userId = _lastUserId;
      _disposeSocket();
      if (userId != null && userId.isNotEmpty) {
        connect(userId, token);
      }
    }
  }

  void _applyAuth() {
    final token = _lastToken;
    if (token == null || token.isEmpty) return;
    _socket?.auth = {'token': token};
    _socket?.io.options?['auth'] = {'token': token};
  }

  void _disposeSocket() {
    _socket?.dispose();
    _socket = null;
    _handlersRegistered = false;
  }

  void _joinDeliveryRoom() {
    final userId = _lastUserId;
    if (userId == null || userId.isEmpty) {
      _logger.w('Skipping join-delivery because userId is missing');
      return;
    }

    _socket?.emit('join-delivery', userId);
    _logger.i('Joined delivery room: delivery-$userId');
  }

  void connect(String userId, String token) {
    _lastUserId = userId;
    final tokenChanged = _lastToken != null && _lastToken != token;
    _lastToken = token;

    if (tokenChanged && _socket != null) {
      _disposeSocket();
    }

    final existingSocket = _socket;
    if (existingSocket != null) {
      _applyAuth();
      if (existingSocket.connected) {
        _joinDeliveryRoom();
        return;
      }

      _logger.i('Socket already exists; reconnecting');
      existingSocket.connect();
      return;
    }

    _logger.i('Connecting to Socket.IO at ${ApiConfig.socketUrl}...');

    _socket = io.io(
      ApiConfig.socketUrl,
      io.OptionBuilder()
          .setTransports(['websocket', 'polling'])
          .setAuth({'token': token})
          .enableForceNew()
          .enableReconnection()
          .setReconnectionDelay(1000)
          .setReconnectionDelayMax(5000)
          .setReconnectionAttempts(99999)
          .disableAutoConnect()
          .build(),
    );

    _applyAuth();
    _registerHandlers();
    _socket!.connect();
  }

  void _registerHandlers() {
    if (_socket == null || _handlersRegistered) return;
    _handlersRegistered = true;

    _socket!.onConnect((_) {
      _logger.i('Socket connected: ${_socket!.id}');
      _joinDeliveryRoom();
      onConnected?.call();
      if (_wasDisconnected) {
        _eventController.add({'type': 'networkRestored', 'data': {}});
      }
      _wasDisconnected = false;
    });

    _socket!.onDisconnect((reason) {
      _logger.w('Socket disconnected: $reason');
      _wasDisconnected = true;
      _applyAuth();
    });

    _socket!.onConnectError((error) {
      _logger.e('Socket connection error: $error');
      _applyAuth();
    });

    _socket!.onReconnectAttempt((_) {
      _applyAuth();
    });

    _socket!.onReconnect((attempt) {
      _logger.i('Socket reconnected after $attempt attempts');
    });

    // Trip events
    _socket!.on('tripStopped', (data) {
      _logger.i('Trip stopped remotely: $data');
      _eventController.add({'type': 'tripStopped', 'data': data});
    });

    _socket!.on('tripStarted', (data) {
      _logger.i('Trip started: $data');
      _eventController.add({'type': 'tripStarted', 'data': data});
    });

    _socket!.on('tripCompleted', (data) {
      _logger.i('Trip completed: $data');
      _eventController.add({'type': 'tripCompleted', 'data': data});
    });

    _socket!.on('deliveryDestination', (data) {
      _logger.i('Destination received: $data');
      _eventController.add({'type': 'deliveryDestination', 'data': data});
    });

    _socket!.on('deliveryDestinationAck', (data) {
      _logger.i('Destination ACK received: $data');
      _eventController.add({'type': 'deliveryDestinationAck', 'data': data});
    });

    _socket!.onAny((event, data) {
      _logger.d('Socket event: $event -> $data');
    });

    _socket!.on('notification', (data) {
      _logger.i('Notification: $data');
      _eventController.add({'type': 'notification', 'data': data});
    });

    _socket!.on('forceLogout', (data) {
      _logger.w('Force logout received: $data');
      _eventController.add({'type': 'forceLogout', 'data': data});
    });
  }

  void disconnect() {
    _logger.i('Disconnecting socket...');
    _socket?.disconnect();
    _disposeSocket();
    _wasDisconnected = false;
  }

  void dispose() {
    disconnect();
    _eventController.close();
  }
}
