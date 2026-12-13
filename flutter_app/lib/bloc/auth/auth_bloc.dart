import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:equatable/equatable.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import '../../models/user.dart';
import '../../services/api_service.dart';
import '../../services/app_session.dart';
import '../../services/foreground_service.dart';
import '../../services/storage_service.dart';

// Events
abstract class AuthEvent extends Equatable {
  const AuthEvent();

  @override
  List<Object?> get props => [];
}

class AppStarted extends AuthEvent {}

class LoginRequested extends AuthEvent {
  final String employeeId;
  final String password;

  const LoginRequested({
    required this.employeeId,
    required this.password,
  });

  @override
  List<Object?> get props => [employeeId, password];
}

class LogoutRequested extends AuthEvent {}

// States
abstract class AuthState extends Equatable {
  const AuthState();

  @override
  List<Object?> get props => [];
}

class AuthInitial extends AuthState {}

class AuthLoading extends AuthState {}

class AuthAuthenticated extends AuthState {
  final User user;

  const AuthAuthenticated(this.user);

  @override
  List<Object?> get props => [user];
}

class AuthUnauthenticated extends AuthState {
  final String? error;

  const AuthUnauthenticated({this.error});

  @override
  List<Object?> get props => [error];
}

// BLoC
class AuthBloc extends Bloc<AuthEvent, AuthState> {
  final ApiService _apiService;
  final StorageService _storageService;

  AuthBloc(this._apiService, this._storageService) : super(AuthInitial()) {
    on<AppStarted>(_onAppStarted);
    on<LoginRequested>(_onLoginRequested);
    on<LogoutRequested>(_onLogoutRequested);
  }

  Future<void> _onAppStarted(AppStarted event, Emitter<AuthState> emit) async {
    emit(AuthLoading());

    try {
      var token = await _storageService.getToken();
      var refreshToken = await _storageService.getRefreshToken();
      final cachedUser = await _storageService.getUser();

      // Reconcile tokens refreshed by background isolate while main UI was dead
      try {
        final fgToken = await FlutterForegroundTask.getData<String>(
            key: DeliveryForegroundService.keyToken);
        final fgRefresh = await FlutterForegroundTask.getData<String>(
            key: DeliveryForegroundService.keyRefreshToken);
        if (fgToken != null && fgToken.isNotEmpty && fgToken != token) {
          token = fgToken;
          await _storageService.saveToken(fgToken);
        }
        if (fgRefresh != null &&
            fgRefresh.isNotEmpty &&
            fgRefresh != refreshToken) {
          refreshToken = fgRefresh;
          await _storageService.saveRefreshToken(fgRefresh);
        }
      } catch (_) {}

      if (token != null && token.isNotEmpty) {
        final response = await _apiService.getMe();

        if (response.success && response.data != null) {
          final currentToken = await _storageService.getToken() ?? token;
          final currentRefresh =
              await _storageService.getRefreshToken() ?? refreshToken;
          final refreshedUser = response.data!.copyWith(
            token: currentToken,
            refreshToken: currentRefresh,
          );
          await _storageService.saveUser(refreshedUser);
          await DeliveryForegroundService.syncState(
            userId: refreshedUser.id,
            token: currentToken,
            refreshToken: currentRefresh,
            deliveryName: refreshedUser.name,
          );
          emit(AuthAuthenticated(refreshedUser));
          return;
        }

        // Preserve offline session instead of wiping login/GPS queue during temporary signal loss
        if ((response.isNetworkError || _apiService.lastRefreshWasNetworkError) &&
            cachedUser != null) {
          final currentToken = await _storageService.getToken() ?? token;
          final currentRefresh =
              await _storageService.getRefreshToken() ?? refreshToken;
          final hydrated = cachedUser.copyWith(
            token: currentToken,
            refreshToken: currentRefresh,
          );
          await DeliveryForegroundService.syncState(
            userId: hydrated.id,
            token: currentToken,
            refreshToken: currentRefresh,
            deliveryName: hydrated.name,
          );
          emit(AuthAuthenticated(hydrated));
          return;
        }

        if (response.code != 401 && await _apiService.refreshSession()) {
          final refreshed = await _apiService.getMe();
          if (refreshed.success && refreshed.data != null) {
            final storedToken = await _storageService.getToken();
            final storedRefreshToken = await _storageService.getRefreshToken();
            final refreshedUser = refreshed.data!.copyWith(
              token: storedToken,
              refreshToken: storedRefreshToken,
            );
            await _storageService.saveUser(refreshedUser);
            emit(AuthAuthenticated(refreshedUser));
            return;
          }
        }

        if (_apiService.lastRefreshWasNetworkError && cachedUser != null) {
          final hydrated = cachedUser.copyWith(
            token: token,
            refreshToken: refreshToken,
          );
          emit(AuthAuthenticated(hydrated));
          return;
        }

        AppSession.instance.socketService.disconnect();
        await DeliveryForegroundService.clearState();
        await DeliveryForegroundService.stop();
        await _storageService.clearAll();
        emit(const AuthUnauthenticated());
      } else {
        emit(const AuthUnauthenticated());
      }
    } catch (_) {
      final cachedUser = await _storageService.getUser();
      final token = await _storageService.getToken();
      final refreshToken = await _storageService.getRefreshToken();
      if (cachedUser != null && token != null && token.isNotEmpty) {
        await DeliveryForegroundService.syncState(
          userId: cachedUser.id,
          token: token,
          refreshToken: refreshToken,
          deliveryName: cachedUser.name,
        );
        emit(AuthAuthenticated(
          cachedUser.copyWith(token: token, refreshToken: refreshToken),
        ));
      } else {
        emit(const AuthUnauthenticated());
      }
    }
  }

  Future<void> _onLoginRequested(
    LoginRequested event,
    Emitter<AuthState> emit,
  ) async {
    emit(AuthLoading());

    try {
      final response = await _apiService.login(
        employeeId: event.employeeId,
        password: event.password,
      );

      if (response.success && response.data != null) {
        await _storageService.saveUser(response.data!);

        if (response.data!.token != null) {
          await _storageService.saveToken(response.data!.token!);
        }
        if (response.data!.refreshToken != null) {
          await _storageService.saveRefreshToken(response.data!.refreshToken!);
        }

        emit(AuthAuthenticated(response.data!));
      } else {
        emit(AuthUnauthenticated(error: response.error ?? 'Error de login'));
      }
    } catch (_) {
      emit(const AuthUnauthenticated(error: 'Error de conexión'));
    }
  }

  Future<void> _onLogoutRequested(
    LogoutRequested event,
    Emitter<AuthState> emit,
  ) async {
    emit(AuthLoading());
    _apiService.invalidateCache();
    AppSession.instance.socketService.disconnect();
    await DeliveryForegroundService.clearState();
    await DeliveryForegroundService.stop();
    await _storageService.clearAll();
    emit(const AuthUnauthenticated());
  }
}
