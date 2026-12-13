import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:geolocator/geolocator.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:url_launcher/url_launcher.dart';

import '../bloc/auth/auth_bloc.dart';
import '../config/theme.dart';
import '../models/delivery_destination.dart';
import '../models/trip.dart';
import '../models/user.dart';
import '../services/api_service.dart';
import '../services/app_session.dart';
import '../services/destination_service.dart';
import '../services/foreground_service.dart';
import '../services/location_service.dart';
import '../services/socket_service.dart';
import '../services/storage_service.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> with WidgetsBindingObserver {
  AppSession get _session => AppSession.instance;
  SocketService get _socketService => _session.socketService;
  LocationService get _locationService => _session.locationService;
  DestinationService get _destinationService => _session.destinationService;
  StorageService get _storageService => _session.storageService;
  ApiService get _apiService => _session.apiService;

  Trip? _activeTrip;
  bool _isLoading = false;
  bool _stoppedDialogOpen = false;
  String? _gpsWarning;
  TrackingReadiness? _readiness;
  TripMetrics? _liveMetrics;
  DeliveryDestination? _lastDestination;

  StreamSubscription<TripMetrics>? _metricsSubscription;
  StreamSubscription<Map<String, dynamic>>? _socketSubscription;
  StreamSubscription<DeliveryDestination>? _destinationSubscription;
  StreamSubscription<void>? _unauthorizedSubscription;
  StreamSubscription<String>? _tokenRefreshSubscription;
  StreamSubscription<void>? _tripNotFoundSubscription;
  StreamSubscription<void>? _bgTripStoppedSubscription;
  StreamSubscription<String?>? _gpsWarningSubscription;
  Timer? _tripPollingTimer;
  Timer? _clockTimer;
  int _elapsedSeconds = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _initServices();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _onAppResumed();
    }
  }

  Future<void> _onAppResumed() async {
    await _refreshReadinessAndEnsureService();

    if (!_socketService.isConnected) {
      final user = await _storageService.getUser();
      final token = await _storageService.getToken() ?? user?.token;
      if (user != null && token != null && token.isNotEmpty) {
        _setupSocketListeners();
        _socketService.connect(user.id, token);
      }
    }

    if (_activeTrip != null) {
      _loadActiveTripSilently();
    }
  }

  Future<void> _refreshReadinessAndEnsureService() async {
    final readiness = await _locationService.getTrackingReadiness();
    if (mounted) {
      setState(() => _readiness = readiness);
    }

    if (readiness.locationWhenInUseGranted && _activeTrip != null) {
      final user = await _storageService.getUser();
      final token = await _storageService.getToken() ?? user?.token;
      final refreshToken =
          await _storageService.getRefreshToken() ?? user?.refreshToken;
      if (user != null) {
        await DeliveryForegroundService.syncState(
          userId: user.id,
          token: token,
          refreshToken: refreshToken,
          deliveryName: user.name,
          trackingActive: true,
        );
        await DeliveryForegroundService.start(
          title: 'Boston Tracker — En ruta',
          text: 'Siguiendo a ${user.name}',
        );
      }
    }
  }

  Future<void> _loadActiveTripSilently() async {
    try {
      final response = await _apiService.getActiveTrip();
      if (response.success && response.data == null && _activeTrip != null) {
        final trip = _activeTrip;
        _handleRemoteTripStopped({
          'totalMileage': _liveMetrics != null
              ? _liveMetrics!.totalDistanceM / 1000
              : (trip?.mileage ?? 0),
          'duration': _liveMetrics != null
              ? _liveMetrics!.totalTime ~/ 60
              : (trip?.duration ?? 0),
        });
      } else if (response.success && response.data != null) {
        await _storageService.saveActiveTrip(response.data);
        if (mounted) setState(() => _activeTrip = response.data);
      }
    } catch (_) {}
  }

  Future<void> _initServices() async {
    await _session.init();
    if (!mounted) return;
    _setupSocketListeners();

    _unauthorizedSubscription = _apiService.onUnauthorized.listen((_) async {
      _locationService.stopTracking();
      _tripPollingTimer?.cancel();
      _clockTimer?.cancel();
      await _destinationSubscription?.cancel();
      _socketService.disconnect();
      await DeliveryForegroundService.clearState();
      await DeliveryForegroundService.stop();
      await _storageService.clearAll();
      if (mounted) context.read<AuthBloc>().add(LogoutRequested());
    });

    _tokenRefreshSubscription =
        _apiService.onTokenRefreshed.listen((token) async {
      _socketService.updateToken(token);
      if (!_socketService.isConnected) {
        final user = await _storageService.getUser();
        if (user != null) {
          _socketService.connect(user.id, token);
        }
      }
    });

    _tripNotFoundSubscription = _locationService.onTripNotFound.listen((_) {
      if (_activeTrip != null) {
        final trip = _activeTrip;
        _handleRemoteTripStopped({
          'totalMileage': _liveMetrics != null
              ? _liveMetrics!.totalDistanceM / 1000
              : (trip?.mileage ?? 0),
          'duration': _liveMetrics != null
              ? _liveMetrics!.totalTime ~/ 60
              : (trip?.duration ?? 0),
        });
      }
    });

    _bgTripStoppedSubscription = _session.onBackgroundTripStopped.listen((_) {
      if (_activeTrip != null) {
        final trip = _activeTrip;
        _handleRemoteTripStopped({
          'totalMileage': trip?.mileage ?? 0,
          'duration': trip?.duration ?? 0,
        });
      }
    });

    _gpsWarningSubscription = _locationService.gpsWarnings.listen((warning) {
      if (mounted && _gpsWarning != warning) {
        setState(() => _gpsWarning = warning);
      }
    });

    final user = await _storageService.getUser();
    if (!mounted) return;
    final token = await _storageService.getToken() ?? user?.token;
    final refreshToken =
        await _storageService.getRefreshToken() ?? user?.refreshToken;

    if (user != null && token != null && token.isNotEmpty) {
      _socketService.connect(user.id, token);
      await DeliveryForegroundService.syncState(
        userId: user.id,
        token: token,
        refreshToken: refreshToken,
        deliveryName: user.name,
      );
    }

    if (!mounted) return;
    _destinationSubscription =
        _destinationService.destinations.listen((destination) {
      if (mounted) {
        setState(() => _lastDestination = destination);
      }
    });
    final lastDest = await _destinationService.getLastDestination();
    if (!mounted) return;
    if (lastDest != null) {
      setState(() => _lastDestination = lastDest);
    }

    await _refreshReadinessAndEnsureService();
    if (!mounted) return;
    await _loadActiveTrip();
  }

  void _setupSocketListeners() {
    _socketSubscription?.cancel();
    _socketSubscription = _socketService.events.listen((event) async {
      if (event['type'] == 'tripStopped') {
        final data = event['data'];
        _handleRemoteTripStopped(
            data is Map ? Map<String, dynamic>.from(data) : {});
      } else if (event['type'] == 'forceLogout') {
        final reason = event['data']?['reason'] as String? ??
            'Tu cuenta fue desactivada.';
        _forceLogout(reason);
      } else if (event['type'] == 'networkRestored') {
        _locationService.flushQueue();
      } else if (event['type'] == 'deliveryDestination') {
        final data = event['data'];
        if (data is Map) {
          _destinationService
              .handleIncomingPayload(Map<String, dynamic>.from(data));
        }
      }
    });
  }

  void _handleRemoteTripStopped(Map<String, dynamic> data) {
    _locationService.stopTracking();
    _locationService.clearOfflineQueue();
    _storageService.saveActiveTrip(null);
    _tripPollingTimer?.cancel();
    _clockTimer?.cancel();
    DeliveryForegroundService.stop();
    _showTripStoppedDialog(data);
  }

  Future<void> _showMapsFallback(DeliveryDestination destination) async {
    if (!mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.open_in_browser),
              title: const Text('Abrir en navegador'),
              onTap: () async {
                Navigator.pop(sheetContext);
                final uri = Uri.parse(
                  'https://www.google.com/maps/search/?api=1&query=${destination.latitude},${destination.longitude}',
                );
                await launchUrl(uri, mode: LaunchMode.externalApplication);
              },
            ),
            ListTile(
              leading: const Icon(Icons.copy),
              title: const Text('Copiar coordenadas'),
              onTap: () async {
                Navigator.pop(sheetContext);
                await Clipboard.setData(
                  ClipboardData(
                      text:
                          '${destination.latitude}, ${destination.longitude}'),
                );
                if (mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('Coordenadas copiadas')),
                  );
                }
              },
            ),
          ],
        ),
      ),
    );
  }

  void _forceLogout(String reason) async {
    _locationService.stopTracking();
    _locationService.clearOfflineQueue();
    await _storageService.saveActiveTrip(null);
    _tripPollingTimer?.cancel();
    _clockTimer?.cancel();
    _socketService.disconnect();
    await DeliveryForegroundService.clearState();
    await DeliveryForegroundService.stop();
    if (!mounted) return;
    setState(() {
      _activeTrip = null;
      _liveMetrics = null;
    });
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => AlertDialog(
        title: const Row(
          children: [
            Icon(Icons.block, color: AppTheme.dangerColor),
            SizedBox(width: 8),
            Text('Sesión cerrada'),
          ],
        ),
        content: Text(reason),
        actions: [
          TextButton(
            onPressed: () {
              Navigator.pop(dialogContext);
              context.read<AuthBloc>().add(LogoutRequested());
            },
            child: const Text('Aceptar'),
          ),
        ],
      ),
    );
  }

  void _showTripStoppedDialog(Map<String, dynamic> data) {
    if (mounted) {
      setState(() {
        _activeTrip = null;
        _liveMetrics = null;
      });
    }
    if (!mounted || _stoppedDialogOpen) return;
    _stoppedDialogOpen = true;

    final mileage = ((data['totalMileage'] ?? 0) as num).toDouble();
    final durationMinutes = ((data['duration'] ?? 0) as num).toInt();

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => PopScope(
        canPop: false,
        child: AlertDialog(
          title: const Row(
            children: [
              Icon(Icons.stop_circle, color: AppTheme.dangerColor),
              SizedBox(width: 8),
              Text('Viaje Detenido'),
            ],
          ),
          content: Text(
            'Tu viaje ha sido detenido desde el dashboard.\n\n'
            'Distancia: ${mileage.toStringAsFixed(2)} km\n'
            'Duración: $durationMinutes min',
          ),
          actions: [
            TextButton(
              onPressed: () {
                _stoppedDialogOpen = false;
                Navigator.pop(dialogContext);
              },
              child: const Text('Entendido'),
            ),
          ],
        ),
      ),
    ).then((_) => _stoppedDialogOpen = false);
  }

  Future<void> _loadActiveTrip() async {
    if (mounted) setState(() => _isLoading = true);

    try {
      final response = await _apiService.getActiveTrip();

      if (response.success) {
        await _storageService.saveActiveTrip(response.data);
        if (mounted) {
          setState(() {
            _activeTrip = response.data;
          });
        }

        if (_activeTrip != null && _activeTrip!.isActive) {
          final user = await _storageService.getUser();
          await _refreshReadinessAndEnsureService();
          _startLocationTracking(
            deliveryName: user?.name,
            initialDistanceKm: _activeTrip!.mileage,
            initialStartTime: _activeTrip!.startTime,
            initialValidLocations: _activeTrip!.totalLocations,
          );
        }
      } else if (response.isNetworkError) {
        await _restoreCachedActiveTripOffline();
      }
    } catch (_) {
      await _restoreCachedActiveTripOffline();
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  Future<void> _restoreCachedActiveTripOffline() async {
    final cached = _storageService.getCachedActiveTrip();
    if (cached == null || !cached.isActive) return;
    if (mounted) {
      setState(() => _activeTrip = cached);
    }
    final user = await _storageService.getUser();
    await _refreshReadinessAndEnsureService();
    _startLocationTracking(
      deliveryName: user?.name,
      initialDistanceKm: cached.mileage,
      initialStartTime: cached.startTime,
      initialValidLocations: cached.totalLocations,
    );
  }

  Future<void> _configurePermissionsAndBattery() async {
    final readiness = await _locationService.requestTrackingPermissions();
    if (mounted) setState(() => _readiness = readiness);

    if (!readiness.gpsEnabled) {
      await Geolocator.openLocationSettings();
    } else if (!readiness.locationAlwaysGranted) {
      if (mounted) {
        await showDialog<void>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('Ubicación en segundo plano'),
            content: const Text(
              'Para que el GPS no se corte al apagar la pantalla o usar Google Maps, '
              'seleccioná "Permitir todo el tiempo" en Permisos -> Ubicación.',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('Cancelar'),
              ),
              ElevatedButton(
                onPressed: () {
                  Navigator.pop(ctx);
                  openAppSettings();
                },
                child: const Text('Abrir Ajustes'),
              ),
            ],
          ),
        );
      }
    } else if (!readiness.batteryOptimizationIgnored) {
      final granted =
          await FlutterForegroundTask.requestIgnoreBatteryOptimization();
      if (!granted) {
        await FlutterForegroundTask.openIgnoreBatteryOptimizationSettings();
      }
    }
    await _refreshReadinessAndEnsureService();
  }

  Future<void> _startTrip() async {
    setState(() => _isLoading = true);

    try {
      // Ensure permissions & GPS are active before starting trip
      final readiness = await _locationService.requestTrackingPermissions();
      if (mounted) setState(() => _readiness = readiness);

      if (!readiness.gpsEnabled) {
        if (mounted) {
          setState(() => _isLoading = false);
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content:
                  Text('Activá el GPS del teléfono para iniciar el viaje.'),
              backgroundColor: AppTheme.dangerColor,
              action: SnackBarAction(
                label: 'Activar',
                textColor: Colors.white,
                onPressed: Geolocator.openLocationSettings,
              ),
            ),
          );
        }
        return;
      }

      if (!readiness.locationWhenInUseGranted) {
        if (mounted) {
          setState(() => _isLoading = false);
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text(
                  'Se necesita permiso de ubicación para iniciar el viaje.'),
              backgroundColor: AppTheme.dangerColor,
              action: SnackBarAction(
                label: 'Permisos',
                textColor: Colors.white,
                onPressed: openAppSettings,
              ),
            ),
          );
        }
        return;
      }

      final initialPos = await _locationService.getCurrentQuickPosition();
      final response = await _apiService.startTrip(
        latitude: initialPos?.latitude,
        longitude: initialPos?.longitude,
        accuracy: initialPos?.accuracy,
      );

      if (response.success && response.data != null) {
        await _storageService.saveActiveTrip(response.data);
        if (mounted) {
          setState(() {
            _activeTrip = response.data;
          });
        }
        final user = await _storageService.getUser();
        await _refreshReadinessAndEnsureService();
        _startLocationTracking(
          deliveryName: user?.name,
          initialStartTime: response.data!.startTime,
        );

        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: const Row(
                children: [
                  Icon(Icons.gps_fixed, color: Colors.white, size: 20),
                  SizedBox(width: 10),
                  Expanded(
                      child:
                          Text('¡Viaje iniciado! GPS activo y enviando señal.')),
                ],
              ),
              backgroundColor: AppTheme.successColor,
              duration: const Duration(seconds: 4),
              behavior: SnackBarBehavior.floating,
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10)),
            ),
          );
        }
      } else {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(response.error ?? 'Error iniciando viaje'),
              backgroundColor: AppTheme.dangerColor,
            ),
          );
        }
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Error de conexión'),
            backgroundColor: AppTheme.dangerColor,
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  void _startLocationTracking({
    String? deliveryName,
    double initialDistanceKm = 0.0,
    DateTime? initialStartTime,
    int initialValidLocations = 0,
  }) {
    _metricsSubscription?.cancel();
    _locationService.startTracking(
      deliveryName: deliveryName,
      initialDistanceKm: initialDistanceKm,
      initialStartTime: initialStartTime,
      initialValidLocations: initialValidLocations,
    );
    DeliveryForegroundService.start(
      title: 'Boston Tracker — En ruta',
      text: deliveryName != null
          ? 'Siguiendo a $deliveryName'
          : 'Seguimiento activo',
    );
    _metricsSubscription = _locationService.metrics.listen((metrics) {
      if (mounted) {
        setState(() => _liveMetrics = metrics);
      }
    });
    _startTripPolling();
    _startClock();
  }

  void _startClock() {
    _clockTimer?.cancel();
    _clockTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && _activeTrip != null) {
        setState(() {
          _elapsedSeconds =
              DateTime.now().difference(_activeTrip!.startTime).inSeconds;
        });
      }
    });
    if (_activeTrip != null) {
      _elapsedSeconds =
          DateTime.now().difference(_activeTrip!.startTime).inSeconds;
    }
  }

  String get _elapsedFormatted {
    final safeSeconds = _elapsedSeconds < 0 ? 0 : _elapsedSeconds;
    final h = safeSeconds ~/ 3600;
    final m = (safeSeconds % 3600) ~/ 60;
    final s = safeSeconds % 60;
    if (h > 0) return '${h}h ${m.toString().padLeft(2, '0')}m';
    return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  }

  void _startTripPolling() {
    _tripPollingTimer?.cancel();
    final String? trackedTripId = _activeTrip?.id;
    final DateTime startedAt = DateTime.now();
    _tripPollingTimer = Timer.periodic(const Duration(seconds: 15), (_) async {
      if (!mounted || _activeTrip == null) return;
      if (DateTime.now().difference(startedAt).inSeconds < 30) return;
      try {
        final response = await _apiService.getActiveTrip();
        if (response.success && response.data == null) {
          if (_activeTrip?.id != trackedTripId) return;
          final trip = _activeTrip;
          _handleRemoteTripStopped({
            'totalMileage': _liveMetrics != null
                ? _liveMetrics!.totalDistanceM / 1000
                : (trip?.mileage ?? 0),
            'duration': _liveMetrics != null
                ? _liveMetrics!.totalTime ~/ 60
                : (trip?.duration ?? 0),
          });
        }
      } catch (_) {}
    });
  }

  void _logout() async {
    _locationService.stopTracking();
    _tripPollingTimer?.cancel();
    _clockTimer?.cancel();
    _socketService.disconnect();
    await DeliveryForegroundService.clearState();
    await DeliveryForegroundService.stop();
    if (mounted) context.read<AuthBloc>().add(LogoutRequested());
  }

  @override
  Widget build(BuildContext context) {
    return BlocBuilder<AuthBloc, AuthState>(
      builder: (context, state) {
        User? user;
        if (state is AuthAuthenticated) {
          user = state.user;
        }

        return Scaffold(
          appBar: AppBar(
            title: const Text('Boston Tracker'),
            actions: [
              IconButton(
                icon: const Icon(Icons.logout),
                onPressed: _activeTrip != null ? null : _logout,
                tooltip: _activeTrip != null
                    ? 'No podés cerrar sesión durante un viaje'
                    : 'Cerrar sesión',
              ),
            ],
          ),
          body: _isLoading
              ? const Center(child: CircularProgressIndicator())
              : _buildContent(user),
        );
      },
    );
  }

  Widget _buildReadinessBanner() {
    final r = _readiness;
    if (r == null || r.isFullyOptimized) return const SizedBox.shrink();

    final issues = <String>[];
    if (!r.gpsEnabled) issues.add('GPS apagado');
    if (!r.locationWhenInUseGranted) {
      issues.add('Falta permiso de ubicación');
    } else if (!r.locationAlwaysGranted) {
      issues.add('Ubicación solo "Al usar" (se corta al bloquear pantalla)');
    }
    if (!r.batteryOptimizationIgnored) {
      issues.add('Optimización de batería activa (Android puede cerrar la app)');
    }
    if (!r.notificationGranted) {
      issues.add('Notificaciones desactivadas');
    }

    return Card(
      color: Colors.amber.shade50,
      margin: const EdgeInsets.only(bottom: 16),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: Colors.amber.shade300),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.warning_amber_rounded,
                    color: Colors.amber.shade900, size: 22),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Configuración recomendada para GPS continuo',
                    style: TextStyle(
                      fontWeight: FontWeight.bold,
                      color: Colors.amber.shade900,
                      fontSize: 13,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            ...issues.map(
              (issue) => Padding(
                padding: const EdgeInsets.only(bottom: 3),
                child: Text(
                  '• $issue',
                  style: TextStyle(fontSize: 12, color: Colors.amber.shade900),
                ),
              ),
            ),
            const SizedBox(height: 10),
            SizedBox(
              width: double.infinity,
              child: ElevatedButton.icon(
                onPressed: _configurePermissionsAndBattery,
                icon: const Icon(Icons.settings, size: 18),
                label: const Text('Configurar ahora'),
                style: ElevatedButton.styleFrom(
                  backgroundColor: Colors.amber.shade800,
                  foregroundColor: Colors.white,
                  padding: const EdgeInsets.symmetric(vertical: 10),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildContent(User? user) {
    final avatarInitial =
        (user != null && user.name.isNotEmpty) ? user.name[0].toUpperCase() : 'D';

    return Padding(
      padding: const EdgeInsets.all(16),
      child: SingleChildScrollView(
        physics: const BouncingScrollPhysics(),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Welcome Card
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Row(
                  children: [
                    CircleAvatar(
                      backgroundColor: AppTheme.primaryColor,
                      child: Text(
                        avatarInitial,
                        style: const TextStyle(color: Colors.white),
                      ),
                    ),
                    const SizedBox(width: 16),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Hola, ${user?.name ?? 'Delivery'}',
                            style: Theme.of(context).textTheme.titleLarge,
                          ),
                          Text(
                            user?.employeeId ?? '',
                            style: Theme.of(context)
                                .textTheme
                                .bodyMedium
                                ?.copyWith(
                                  color: AppTheme.textSecondary,
                                ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),

            const SizedBox(height: 16),

            _buildReadinessBanner(),

            if (_gpsWarning != null) ...[
              Container(
                width: double.infinity,
                margin: const EdgeInsets.only(bottom: 12),
                padding:
                    const EdgeInsets.symmetric(vertical: 10, horizontal: 14),
                decoration: BoxDecoration(
                  color: Colors.red.shade50,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: Colors.red.shade200),
                ),
                child: Row(
                  children: [
                    Icon(Icons.gps_off, color: Colors.red.shade700, size: 18),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        _gpsWarning!,
                        style: TextStyle(
                            color: Colors.red.shade800,
                            fontSize: 13,
                            fontWeight: FontWeight.w500),
                      ),
                    ),
                  ],
                ),
              ),
            ],

            if (_lastDestination != null) ...[
              Card(
                color: Colors.blue.shade50,
                child: ListTile(
                  leading: const Icon(Icons.place, color: Colors.blue),
                  title: Text(
                      _lastDestination!.label ?? 'Última ubicación asignada'),
                  subtitle: Text(
                    '${_lastDestination!.latitude.toStringAsFixed(5)}, ${_lastDestination!.longitude.toStringAsFixed(5)}',
                  ),
                  trailing: ElevatedButton(
                    onPressed: () async {
                      final opened = await _destinationService
                          .openInMaps(_lastDestination!);
                      if (!opened) {
                        await _showMapsFallback(_lastDestination!);
                      }
                    },
                    child: const Text('Abrir'),
                  ),
                ),
              ),
              const SizedBox(height: 16),
            ],

            // Trip Status
            if (_activeTrip != null) ...[
              Text(
                'Viaje Activo',
                style: Theme.of(context).textTheme.headlineSmall,
              ),
              const SizedBox(height: 16),
              _buildTripCard(),
              const SizedBox(height: 16),
              Container(
                width: double.infinity,
                padding:
                    const EdgeInsets.symmetric(vertical: 14, horizontal: 16),
                decoration: BoxDecoration(
                  color: Colors.orange.shade50,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: Colors.orange.shade200),
                ),
                child: Row(
                  children: [
                    Icon(Icons.info_outline,
                        color: Colors.orange.shade700, size: 20),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        'El viaje solo puede ser finalizado por el administrador.',
                        style: TextStyle(
                          color: Colors.orange.shade800,
                          fontSize: 13,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ] else ...[
              SizedBox(
                height: MediaQuery.of(context).size.height * 0.45,
                child: Center(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(
                        Icons.local_shipping,
                        size: 80,
                        color: AppTheme.textSecondary.withValues(alpha: 0.5),
                      ),
                      const SizedBox(height: 16),
                      Text(
                        'No hay viaje activo',
                        style:
                            Theme.of(context).textTheme.headlineSmall?.copyWith(
                                  color: AppTheme.textSecondary,
                                ),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        'Presiona el botón para iniciar',
                        style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                              color: AppTheme.textSecondary,
                            ),
                      ),
                      const SizedBox(height: 32),
                      SizedBox(
                        width: double.infinity,
                        child: ElevatedButton.icon(
                          onPressed: _startTrip,
                          icon: const Icon(Icons.play_arrow),
                          label: const Text('INICIAR VIAJE'),
                          style: ElevatedButton.styleFrom(
                            backgroundColor: AppTheme.successColor,
                            foregroundColor: Colors.white,
                            padding: const EdgeInsets.symmetric(vertical: 20),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildTripCard() {
    final distanceKm = _liveMetrics != null
        ? _liveMetrics!.totalDistanceM / 1000
        : _activeTrip?.mileage ?? 0.0;
    final distanceStr = distanceKm >= 1
        ? '${distanceKm.toStringAsFixed(2)} km'
        : '${(_liveMetrics?.totalDistanceM ?? ((_activeTrip?.mileage ?? 0) * 1000).round())} m';
    final speedStr =
        '${_liveMetrics?.currentSpeed ?? _activeTrip?.averageSpeed.round() ?? 0} km/h';

    return Card(
      color: AppTheme.successColor.withValues(alpha: 0.1),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          children: [
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(vertical: 10),
              decoration: BoxDecoration(
                color: AppTheme.successColor.withValues(alpha: 0.15),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Column(
                children: [
                  Text(
                    _elapsedFormatted,
                    style: const TextStyle(
                      fontSize: 36,
                      fontWeight: FontWeight.bold,
                      fontFeatures: [FontFeature.tabularFigures()],
                      letterSpacing: 2,
                    ),
                  ),
                  const Text('Tiempo transcurrido',
                      style: TextStyle(fontSize: 12, color: Colors.black54)),
                ],
              ),
            ),
            const SizedBox(height: 12),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceAround,
                children: [
                  _buildMetricItem(Icons.route, distanceStr, 'Distancia'),
                  const SizedBox(width: 24),
                  _buildMetricItem(Icons.speed, speedStr, 'Velocidad'),
                ],
              ),
            ),
            if (_liveMetrics != null) ...[
              const SizedBox(height: 12),
              const Divider(height: 1),
              const SizedBox(height: 12),
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceAround,
                  children: [
                    _buildMetricItem(
                      Icons.speed,
                      '${_liveMetrics!.maxSpeed} km/h',
                      'Vel. Máx',
                    ),
                    const SizedBox(width: 24),
                    _buildMetricItem(
                      Icons.gps_fixed,
                      '${_liveMetrics!.validLocations}',
                      'Puntos GPS',
                    ),
                    const SizedBox(width: 24),
                    _buildMetricItem(
                      Icons.trending_up,
                      '${_liveMetrics!.averageSpeed} km/h',
                      'Vel. Prom',
                    ),
                  ],
                ),
              ),
            ],
            if (_locationService.queuedOfflineCount > 0) ...[
              const SizedBox(height: 10),
              Text(
                'Puntos pendientes por sincronizar: ${_locationService.queuedOfflineCount}',
                style: TextStyle(fontSize: 12, color: Colors.orange.shade800),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildMetricItem(IconData icon, String value, String label) {
    return Column(
      children: [
        Icon(icon, color: AppTheme.successColor),
        const SizedBox(height: 8),
        Text(
          value,
          style: Theme.of(context).textTheme.titleLarge?.copyWith(
                fontWeight: FontWeight.bold,
                color: AppTheme.successColor,
              ),
        ),
        Text(
          label,
          style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: AppTheme.textSecondary,
              ),
        ),
      ],
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _metricsSubscription?.cancel();
    _socketSubscription?.cancel();
    _destinationSubscription?.cancel();
    _unauthorizedSubscription?.cancel();
    _tokenRefreshSubscription?.cancel();
    _tripNotFoundSubscription?.cancel();
    _bgTripStoppedSubscription?.cancel();
    _gpsWarningSubscription?.cancel();
    _tripPollingTimer?.cancel();
    _clockTimer?.cancel();
    super.dispose();
  }
}
