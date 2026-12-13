class ApiConfig {
  /// Public VPS host (overridable at build time via --dart-define=API_HOST=...)
  static const String serverHost = String.fromEnvironment(
    'API_HOST',
    defaultValue: '186.64.123.103',
  );
  static const int serverPort = int.fromEnvironment(
    'API_PORT',
    defaultValue: 80,
  );

  static String get _origin {
    const customOrigin = String.fromEnvironment('API_ORIGIN');
    if (customOrigin.isNotEmpty) return customOrigin;
    return serverPort == 80 || serverPort == 443
        ? 'http://$serverHost'
        : 'http://$serverHost:$serverPort';
  }

  static String get baseUrl => '$_origin/api';
  static String get socketUrl => _origin;
}
