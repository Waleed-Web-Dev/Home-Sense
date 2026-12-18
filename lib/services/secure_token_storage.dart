import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

class SecureTokenStorage {
  static const _tokenKey = 'jwt_token'; // Match your existing SharedPreferences key name

  static const FlutterSecureStorage _storage = FlutterSecureStorage(
    aOptions: AndroidOptions(),
    iOptions: IOSOptions(accessibility: KeychainAccessibility.first_unlock),
  );

  /// Saves the JWT into encrypted storage (call after POST /auth/login)
  static Future<void> saveToken(String token) async {
    await _storage.write(key: _tokenKey, value: token);
  }

  /// Reads the JWT from encrypted storage (call inside Dio interceptor)
  static Future<String?> getToken() async {
    return await _storage.read(key: _tokenKey);
  }

  /// Deletes the JWT on logout or 401 unauthorized
  static Future<void> clearToken() async {
    await _storage.delete(key: _tokenKey);
  }

  /// One-time migration: moves any leftover plaintext token from SharedPreferences and deletes it
  static Future<void> migrateFromSharedPreferences() async {
    final prefs = await SharedPreferences.getInstance();
    final legacyToken = prefs.getString(_tokenKey);
    if (legacyToken != null && legacyToken.isNotEmpty) {
      await _storage.write(key: _tokenKey, value: legacyToken);
      await prefs.remove(_tokenKey);
    }
  }
}