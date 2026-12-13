import 'dart:convert';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/user.dart';
import '../models/trip.dart';
import '../models/delivery_destination.dart';

class StorageService {
  late final SharedPreferences _prefs;
  final _secureStorage = const FlutterSecureStorage();
  static const String _offlineQueueKey = 'offline_location_queue_v1';
  static const String _bgOfflineQueueKey = 'fg_offline_location_queue';

  Future<void> init() async {
    _prefs = await SharedPreferences.getInstance();
  }

  Future<void> reload() async {
    await _prefs.reload();
  }

  // Token
  Future<void> saveToken(String token) async {
    await _secureStorage.write(key: 'token', value: token);
  }

  Future<void> saveRefreshToken(String token) async {
    await _secureStorage.write(key: 'refreshToken', value: token);
  }

  Future<String?> getToken() async {
    return await _secureStorage.read(key: 'token');
  }

  Future<String?> getRefreshToken() async {
    return await _secureStorage.read(key: 'refreshToken');
  }

  Future<void> deleteToken() async {
    await _secureStorage.delete(key: 'token');
  }

  Future<void> deleteRefreshToken() async {
    await _secureStorage.delete(key: 'refreshToken');
  }

  // User
  Future<void> saveUser(User user) async {
    await _prefs.setString('user', jsonEncode(user.toJson()));
  }

  Future<User?> getUser() async {
    final userJson = _prefs.getString('user');
    if (userJson != null) {
      return User.fromJson(jsonDecode(userJson));
    }
    return null;
  }

  Future<void> deleteUser() async {
    await _prefs.remove('user');
  }

  // Trip Data
  Future<void> saveCurrentTrip(String tripJson) async {
    await _prefs.setString('currentTrip', tripJson);
  }

  Future<String?> getCurrentTrip() async {
    return _prefs.getString('currentTrip');
  }

  Future<void> deleteCurrentTrip() async {
    await _prefs.remove('currentTrip');
  }

  Future<void> saveActiveTrip(Trip? trip) async {
    if (trip == null) {
      await _prefs.remove('currentTrip');
    } else {
      await _prefs.setString('currentTrip', jsonEncode(trip.toJson()));
    }
  }

  Trip? getCachedActiveTrip() {
    final raw = _prefs.getString('currentTrip');
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        return Trip.fromJson(decoded);
      }
      if (decoded is Map) {
        return Trip.fromJson(Map<String, dynamic>.from(decoded));
      }
    } catch (_) {}
    return null;
  }

  // Offline location queue persistence
  Future<void> saveOfflineLocationQueue(
      List<Map<String, dynamic>> queue) async {
    await _prefs.setString(_offlineQueueKey, jsonEncode(queue));
  }

  List<Map<String, dynamic>> getOfflineLocationQueue() {
    final raw = _prefs.getString(_offlineQueueKey);
    if (raw == null || raw.isEmpty) return [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        return decoded
            .whereType<Map>()
            .map((e) => Map<String, dynamic>.from(e))
            .toList();
      }
    } catch (_) {}
    return [];
  }

  Future<List<Map<String, dynamic>>> drainBackgroundOfflineQueue() async {
    try {
      await _prefs.reload();
      final raw = _prefs.getString(_bgOfflineQueueKey);
      if (raw == null || raw.isEmpty) return [];
      await _prefs.remove(_bgOfflineQueueKey);
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        return decoded
            .whereType<Map>()
            .map((e) => Map<String, dynamic>.from(e))
            .toList();
      }
    } catch (_) {}
    return [];
  }

  Future<void> clearOfflineLocationQueue() async {
    await _prefs.remove(_offlineQueueKey);
    await _prefs.remove(_bgOfflineQueueKey);
  }

  // Delivery destination
  Future<void> saveLastDestination(DeliveryDestination destination) async {
    await _prefs.setString('lastDestination', jsonEncode(destination.toJson()));
  }

  Future<DeliveryDestination?> getLastDestination() async {
    final raw = _prefs.getString('lastDestination');
    if (raw == null) return null;
    return DeliveryDestination.fromJson(jsonDecode(raw));
  }

  Future<void> deleteLastDestination() async {
    await _prefs.remove('lastDestination');
  }

  // Trip History
  Future<void> saveTripHistory(List<String> trips) async {
    await _prefs.setStringList('tripHistory', trips);
  }

  List<String> getTripHistory() {
    return _prefs.getStringList('tripHistory') ?? [];
  }

  Future<void> clearTripHistory() async {
    await _prefs.remove('tripHistory');
  }

  // Clear all
  Future<void> clearAll() async {
    await _prefs.clear();
    await _secureStorage.deleteAll();
  }
}
