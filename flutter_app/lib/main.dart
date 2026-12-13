import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'config/routes.dart';
import 'config/theme.dart';
import 'bloc/auth/auth_bloc.dart';
import 'services/app_session.dart';
import 'services/api_service.dart';
import 'services/storage_service.dart';
import 'services/destination_service.dart';
import 'services/foreground_service.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  FlutterForegroundTask.initCommunicationPort();
  DeliveryForegroundService.init();

  final session = AppSession.instance;
  await session.init();

  runApp(BostonTrackerApp(
    apiService: session.apiService,
    storageService: session.storageService,
    destinationService: session.destinationService,
  ));
}

class BostonTrackerApp extends StatefulWidget {
  final ApiService apiService;
  final StorageService storageService;
  final DestinationService destinationService;

  const BostonTrackerApp({
    super.key,
    required this.apiService,
    required this.storageService,
    required this.destinationService,
  });

  @override
  State<BostonTrackerApp> createState() => _BostonTrackerAppState();
}

class _BostonTrackerAppState extends State<BostonTrackerApp> {
  late final AuthBloc _authBloc;

  @override
  void initState() {
    super.initState();
    _authBloc = AuthBloc(widget.apiService, widget.storageService);
    _authBloc.add(AppStarted());
  }

  @override
  void dispose() {
    _authBloc.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return BlocProvider(
      create: (_) => _authBloc,
      child: MaterialApp.router(
        title: 'Boston Tracker',
        debugShowCheckedModeBanner: false,
        theme: AppTheme.lightTheme,
        darkTheme: AppTheme.darkTheme,
        routerConfig: AppRouter.createRouter(_authBloc),
      ),
    );
  }
}
