import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _themeModeKey = 'themeMode';

class StorageService {
  final SharedPreferences _prefs;

  StorageService(this._prefs);

  String? getServerUrl() {
    return _prefs.getString('serverUrl');
  }

  Future<void> saveServerUrl(String serverUrl) async {
    await _prefs.setString('serverUrl', serverUrl);
  }

  int? getCurrentCarId() {
    return _prefs.getInt('currentCarId');
  }

  Future<void> saveCurrentCarId(int carId) async {
    await _prefs.setInt('currentCarId', carId);
  }

  /// Last account and cars from the server, shown while offline.
  String? getCachedUser() => _prefs.getString('cachedUser');

  Future<void> saveCachedUser(String json) async {
    await _prefs.setString('cachedUser', json);
  }

  /// Which server and token the cached account belongs to.
  String? getCacheAccount() => _prefs.getString('cacheAccount');

  Future<void> saveCacheAccount(String key) async {
    await _prefs.setString('cacheAccount', key);
  }

  /// Latest fuel price per liter for a country and fuel type.
  double? getCachedFuelPrice(String countryCode, String fuelType) =>
      _prefs.getDouble('cachedFuelPrice.$countryCode.$fuelType');

  Future<void> saveCachedFuelPrice(
    String countryCode,
    String fuelType,
    double price,
  ) async {
    await _prefs.setDouble('cachedFuelPrice.$countryCode.$fuelType', price);
  }

  /// Removes the cached account, for example after logging in with another
  /// token. Changes waiting to sync and fuel prices are kept.
  Future<void> clearCache() async {
    for (final key in _prefs.getKeys().toList()) {
      if (key == 'cachedUser' ||
          key == 'cacheAccount' ||
          key.startsWith('cachedPrice.')) {
        await _prefs.remove(key);
      }
    }
  }

  /// Car changes that are not on the server yet. Older versions only queued
  /// km changes, under another key.
  String? getPendingChanges() =>
      _prefs.getString('pendingChanges') ??
      _prefs.getString('pendingKmChanges');

  Future<void> savePendingChanges(String json) async {
    await _prefs.setString('pendingChanges', json);
    await _prefs.remove('pendingKmChanges');
  }

  /// Server IDs of cars that were created on the phone, by local ID.
  String? getCarIdMap() => _prefs.getString('carIdMap');

  Future<void> saveCarIdMap(String json) async {
    await _prefs.setString('carIdMap', json);
  }

  ThemeMode getDarkMode() {
    switch (_prefs.getString(_themeModeKey)) {
      case 'light':
        return ThemeMode.light;
      case 'dark':
        return ThemeMode.dark;
      default:
        return ThemeMode.system;
    }
  }

  Future<void> saveDarkMode(ThemeMode mode) async {
    await _prefs.setString('themeMode', mode.name);
  }
}
