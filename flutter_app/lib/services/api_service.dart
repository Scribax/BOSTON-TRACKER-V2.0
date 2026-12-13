import 'dart:async';
import 'package:dio/dio.dart';
import 'package:logger/logger.dart';
import '../config/api_config.dart';
import '../models/user.dart';
import '../models/trip.dart';
import 'foreground_service.dart';
import 'storage_service.dart';

class ApiService {
  final StorageService _storage;
  late final Dio _dio;
  late final Dio _refreshDio;
  final Logger _logger = Logger();
  User? _cachedUser;
  final _unauthorizedController = StreamController<void>.broadcast();
  final _tokenRefreshController = StreamController<String>.broadcast();
  Completer<bool>? _refreshCompleter;
  bool _lastRefreshWasNetworkError = false;

  Stream<void> get onUnauthorized => _unauthorizedController.stream;
  Stream<String> get onTokenRefreshed => _tokenRefreshController.stream;
  bool get lastRefreshWasNetworkError => _lastRefreshWasNetworkError;

  static String get baseUrl => ApiConfig.baseUrl;

  ApiService(this._storage) {
    final options = BaseOptions(
      baseUrl: baseUrl,
      connectTimeout: const Duration(seconds: 10),
      receiveTimeout: const Duration(seconds: 20),
      headers: const {
        'Content-Type': 'application/json',
        'Accept': 'application/json',
      },
    );
    _dio = Dio(options);
    _refreshDio = Dio(options);

    _dio.interceptors.add(InterceptorsWrapper(
      onRequest: (options, handler) async {
        final token = await _storage.getToken();
        if (token != null && token.isNotEmpty) {
          options.headers['Authorization'] = 'Bearer $token';
        }
        _logger.d('Request: ${options.method} ${options.path}');
        return handler.next(options);
      },
      onResponse: (response, handler) {
        _logger.d('Response: ${response.statusCode} ${response.data}');
        return handler.next(response);
      },
      onError: (error, handler) {
        _handleErrorAsync(error, handler);
      },
    ));
  }

  bool _isAuthEndpoint(String path) {
    return path.contains('/auth/login') || path.contains('/auth/refresh');
  }

  Future<void> _handleErrorAsync(
      DioException error, ErrorInterceptorHandler handler) async {
    final statusCode = error.response?.statusCode;
    final requestOptions = error.requestOptions;

    if (statusCode == 401 && !_isAuthEndpoint(requestOptions.path)) {
      _logger.w(
          'HTTP 401 on ${requestOptions.method} ${requestOptions.path}; trying refresh');
      final alreadyRetried =
          requestOptions.extra['retried_after_refresh'] == true;
      if (!alreadyRetried && await refreshSession()) {
        try {
          requestOptions.extra['retried_after_refresh'] = true;
          final token = await _storage.getToken();
          if (token != null && token.isNotEmpty) {
            requestOptions.headers['Authorization'] = 'Bearer $token';
          }
          final retryResponse = await _dio.fetch(requestOptions);
          _logger.i(
              'Request recovered after token refresh: ${requestOptions.path}');
          handler.resolve(retryResponse);
          return;
        } on DioException catch (retryError) {
          if (retryError.response?.statusCode != 401) {
            handler.next(retryError);
            return;
          }
        } catch (_) {
          handler.next(error);
          return;
        }
      }

      // Only force logout when auth itself is rejected, not on transient network drop.
      if (!_lastRefreshWasNetworkError) {
        _cachedUser = null;
        _logger.e('Unauthorized after refresh attempt; emitting logout');
        _unauthorizedController.add(null);
      }
      handler.next(error);
      return;
    }

    _logger.e('Error: ${error.message}', error: error);
    handler.next(error);
  }

  // Auth
  Future<ApiResponse<User>> login({
    String? email,
    String? employeeId,
    required String password,
  }) async {
    try {
      final response = await _dio.post('/auth/login', data: {
        if (email != null) 'email': email,
        if (employeeId != null) 'employeeId': employeeId,
        'password': password,
      });

      if (response.data is Map && response.data['success'] == true) {
        final inner = response.data['data'] ?? {};
        final token = inner['token'] as String?;
        final refreshToken = inner['refreshToken'] as String?;
        final userJson = inner['user'] ?? inner;
        final user = User.fromJson({
          ...Map<String, dynamic>.from(userJson),
          'token': token,
          'refreshToken': refreshToken,
        });

        if (token != null) {
          await _storage.saveToken(token);
          _tokenRefreshController.add(token);
        }
        if (refreshToken != null) {
          await _storage.saveRefreshToken(refreshToken);
        }
        await _storage.saveUser(user);
        _cachedUser = user;
        await DeliveryForegroundService.syncState(
          userId: user.id,
          token: token,
          refreshToken: refreshToken,
          deliveryName: user.name,
        );

        return ApiResponse.success(user);
      } else {
        return ApiResponse.error(
          response.data?['message']?.toString() ?? 'Error en login',
        );
      }
    } on DioException catch (e) {
      return _handleDioError<User>(e);
    } catch (e) {
      return ApiResponse.error('Error de conexión');
    }
  }

  Future<ApiResponse<User>> getMe() async {
    try {
      final response = await _dio.get('/auth/me');

      if (response.data is Map && response.data['success'] == true) {
        final inner = response.data['data'];
        final userJson = inner is Map && inner.containsKey('user')
            ? inner['user']
            : inner;
        final user = User.fromJson(Map<String, dynamic>.from(userJson));
        return ApiResponse.success(user);
      } else {
        return ApiResponse.error(
            response.data?['message']?.toString() ?? 'Error');
      }
    } on DioException catch (e) {
      return _handleDioError<User>(e);
    } catch (e) {
      return ApiResponse.error('Error de conexión');
    }
  }

  // Trips
  Future<ApiResponse<Trip>> startTrip({
    double? latitude,
    double? longitude,
    double? accuracy,
  }) async {
    try {
      final user = await getCachedUser();
      if (user == null) {
        return ApiResponse.error('Usuario no autenticado');
      }

      final response = await _dio.post(
        '/deliveries/${user.id}/start',
        data: {
          if (latitude != null && longitude != null) ...{
            'latitude': latitude,
            'longitude': longitude,
            if (accuracy != null) 'accuracy': accuracy,
          }
        },
      );

      if (response.data is Map && response.data['success'] == true) {
        final trip =
            Trip.fromJson(Map<String, dynamic>.from(response.data['data']));
        return ApiResponse.success(trip);
      } else {
        return ApiResponse.error(
            response.data?['message']?.toString() ?? 'Error iniciando viaje');
      }
    } on DioException catch (e) {
      return _handleDioError<Trip>(e);
    } catch (e) {
      return ApiResponse.error('Error de conexión');
    }
  }

  Future<ApiResponse<Trip?>> getActiveTrip() async {
    try {
      final response = await _dio.get('/deliveries/my-trip');

      if (response.data is Map && response.data['success'] == true) {
        final inner = response.data['data'];
        final tripData = inner is Map ? (inner['trip'] ?? inner) : null;
        if (tripData is Map && tripData['id'] != null) {
          final trip = Trip.fromJson(Map<String, dynamic>.from(tripData));
          return ApiResponse.success(trip);
        }
        return ApiResponse.success(null);
      } else {
        return ApiResponse.error(
            response.data?['message']?.toString() ?? 'Error');
      }
    } on DioException catch (e) {
      return _handleDioError<Trip?>(e);
    } catch (e) {
      return ApiResponse.error('Error de conexión');
    }
  }

  Future<ApiResponse<void>> updateLocation({
    required double latitude,
    required double longitude,
    double? accuracy,
    double? speed,
    double? heading,
    int? batteryLevel,
    DateTime? capturedAt,
  }) async {
    try {
      final user = await getCachedUser();
      if (user == null) {
        return ApiResponse.error('Usuario no autenticado', code: 401);
      }

      final response = await _dio.post(
        '/deliveries/${user.id}/location',
        data: {
          'latitude': latitude,
          'longitude': longitude,
          if (accuracy != null) 'accuracy': accuracy,
          if (speed != null) 'speed': speed,
          if (heading != null) 'heading': heading,
          if (batteryLevel != null) 'batteryLevel': batteryLevel,
          'timestamp': (capturedAt ?? DateTime.now()).toIso8601String(),
        },
      );

      if (response.data is Map && response.data['success'] == true) {
        return ApiResponse.success(null);
      } else {
        return ApiResponse.error(
            response.data?['message']?.toString() ?? 'Error');
      }
    } on DioException catch (e) {
      return _handleDioError<void>(e);
    } catch (e) {
      return ApiResponse.error('Error de conexión');
    }
  }

  Future<ApiResponse<void>> updateMetrics({
    required int currentSpeed,
    required int averageSpeed,
    required int maxSpeed,
    required int totalDistanceM,
    required int totalTime,
    required int validLocations,
    required double latitude,
    required double longitude,
  }) async {
    try {
      final user = await getCachedUser();
      if (user == null) {
        return ApiResponse.error('Usuario no autenticado', code: 401);
      }

      final response = await _dio.post(
        '/deliveries/${user.id}/metrics',
        data: {
          'currentSpeed': currentSpeed,
          'averageSpeed': averageSpeed,
          'maxSpeed': maxSpeed,
          'totalDistanceM': totalDistanceM,
          'totalTime': totalTime,
          'validLocations': validLocations,
          'latitude': latitude,
          'longitude': longitude,
          'lastUpdate': DateTime.now().toIso8601String(),
        },
      );

      if (response.data is Map && response.data['success'] == true) {
        return ApiResponse.success(null);
      } else {
        return ApiResponse.error(
            response.data?['message']?.toString() ?? 'Error');
      }
    } on DioException catch (e) {
      return _handleDioError<void>(e);
    } catch (e) {
      return ApiResponse.error('Error de conexión');
    }
  }

  Future<User?> getCachedUser() async {
    _cachedUser ??= await _storage.getUser();
    return _cachedUser;
  }

  Future<bool> refreshSession() async {
    if (_refreshCompleter != null) {
      _logger.d('Waiting for in-flight token refresh');
      return _refreshCompleter!.future;
    }

    final completer = Completer<bool>();
    _refreshCompleter = completer;
    _lastRefreshWasNetworkError = false;
    _lastRefreshWasNetworkError = false;

    try {
      final refreshToken = await _storage.getRefreshToken();
      if (refreshToken == null || refreshToken.isEmpty) {
        _logger.w('Cannot refresh session: missing refresh token');
        completer.complete(false);
        return false;
      }

      _logger.i('Refreshing auth session...');
      final response = await _refreshDio.post('/auth/refresh', data: {
        'refreshToken': refreshToken,
      });

      if (response.data is Map && response.data['success'] == true) {
        final inner = response.data['data'] ?? {};
        final token = inner['token'] as String?;
        final newRefreshToken = inner['refreshToken'] as String?;
        final userJson = inner['user'] ?? inner;
        final user = User.fromJson({
          ...Map<String, dynamic>.from(userJson),
          'token': token,
          'refreshToken': newRefreshToken,
        });

        if (token != null) {
          await _storage.saveToken(token);
          _tokenRefreshController.add(token);
        }
        if (newRefreshToken != null) {
          await _storage.saveRefreshToken(newRefreshToken);
        }
        await _storage.saveUser(user);
        _cachedUser = user;
        await DeliveryForegroundService.syncState(
          userId: user.id,
          token: token,
          refreshToken: newRefreshToken ?? refreshToken,
          deliveryName: user.name,
        );

        _logger.i('Auth session refreshed successfully for ${user.employeeId}');
        completer.complete(true);
        return true;
      }

      _logger.w('Refresh endpoint returned success=false');
      completer.complete(false);
      return false;
    } on DioException catch (error) {
      final code = error.response?.statusCode;
      _lastRefreshWasNetworkError = code == null || code >= 500;
      _logger.e(
        'Refresh failed: ${code ?? 'network'} ${error.message}',
        error: error,
      );
      completer.complete(false);
      return false;
    } catch (_) {
      _lastRefreshWasNetworkError = true;
      completer.complete(false);
      return false;
    } finally {
      _refreshCompleter = null;
    }
  }

  Future<String?> getToken() async {
    return await _storage.getToken();
  }

  void invalidateCache() {
    _cachedUser = null;
  }

  void dispose() {
    _unauthorizedController.close();
    _tokenRefreshController.close();
  }

  ApiResponse<T> _handleDioError<T>(DioException e) {
    if (e.response != null) {
      final statusCode = e.response?.statusCode;
      final rawData = e.response?.data;
      final message = rawData is Map
          ? (rawData['message']?.toString() ?? 'Error del servidor')
          : 'Error del servidor ($statusCode)';

      return ApiResponse.error(message, code: statusCode);
    } else {
      return ApiResponse.error('Error de conexión', isNetworkError: true);
    }
  }
}

class ApiResponse<T> {
  final bool success;
  final T? data;
  final String? error;
  final int? code;
  final bool isNetworkError;

  const ApiResponse._({
    required this.success,
    this.data,
    this.error,
    this.code,
    this.isNetworkError = false,
  });

  factory ApiResponse.success(T data) {
    return ApiResponse._(success: true, data: data);
  }

  factory ApiResponse.error(String error,
      {int? code, bool isNetworkError = false}) {
    return ApiResponse._(
      success: false,
      error: error,
      code: code,
      isNetworkError: isNetworkError,
    );
  }

  bool get hasError => !success;
  bool get isUnauthorized => code == 401;
}
