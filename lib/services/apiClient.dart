import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:flutter/foundation.dart';
import 'package:geolocator/geolocator.dart';
import 'package:homesense/location_helper.dart';
import 'package:homesense/services/geo_privacy.dart';
import 'package:homesense/services/photo_privacy.dart';
import 'package:homesense/services/pinned_ca.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'secure_token_storage.dart';

/// Thrown by [ApiClient.authenticate] when the account has MFA enabled and a
/// second factor (authenticator code or backup code) is still required.
class MfaRequiredException implements Exception {
  final String mfaToken;
  final String email;
  MfaRequiredException(this.mfaToken, this.email);

  @override
  String toString() => 'MFA verification required';
}

class ApiClient {
  static final ApiClient _instance = ApiClient._internal();
  factory ApiClient() => _instance;

  late final Dio dio;
  static final RegExp _mongoIdRegex = RegExp(r'^[a-fA-F0-9]{24}$');

  /// Optional build-time override (not a secret), e.g.
  /// `flutter run --dart-define=API_BASE_URL=https://api.homesense.local`
  static const String _baseUrlOverride = String.fromEnvironment('API_BASE_URL');

  static bool get _usesHttps => baseUrl.startsWith('https://');

  static String get baseUrl {
    if (_baseUrlOverride.isNotEmpty) return _baseUrlOverride;
    if (kIsWeb || defaultTargetPlatform == TargetPlatform.windows) {
      return 'http://127.0.0.1:8000';
    }
    // Replace with your laptop's IPv4 address from ipconfig:
    return 'http://10.202.35.200:8000';
  }

  ApiClient._internal() {
    dio = Dio(
      BaseOptions(
        baseUrl: baseUrl,
        connectTimeout: const Duration(seconds: 12),
        receiveTimeout: const Duration(seconds: 15),
        headers: {'Accept': 'application/json'},
      ),
    );

    // Certificate pinning: when talking HTTPS, trust ONLY our Root CA (system
    // CAs are ignored), so a valid-looking cert from any other CA is rejected.
    // We pin the Root CA rather than the leaf so the 90-day server-cert
    // rotation keeps working. Not applied to plain-http local dev or web.
    if (!kIsWeb && _usesHttps) {
      final caBytes = utf8.encode(kPinnedRootCaPem);
      dio.httpClientAdapter = IOHttpClientAdapter(createHttpClient: () {
        final ctx = SecurityContext(withTrustedRoots: false);
        ctx.setTrustedCertificatesBytes(caBytes); // throws if the PEM is invalid
        return HttpClient(context: ctx);
      });
    }

    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) async {
          // final prefs = await SharedPreferences.getInstance();
          // final token = prefs.getString('jwt_token');
          // if (token != null && token.isNotEmpty) {
          //   options.headers['Authorization'] = 'Bearer $token';
          // }

          final token = await SecureTokenStorage.getToken();
          if (token != null && token.isNotEmpty) {
            options.headers['Authorization'] = 'Bearer $token';
          }

          return handler.next(options);
        },
        onError: (DioException e, handler) {
          final responseData = e.response?.data;
          String cleanMessage = 'Network error occurred';

          if (responseData is Map && responseData['detail'] != null) {
            final detail = responseData['detail'];
            cleanMessage = detail is List
                ? '${detail.first['loc']}: ${detail.first['msg']}'
                : detail.toString();
          } else if (e.message != null) {
            cleanMessage = e.message!;
          }

          return handler.next(
            DioException(
              requestOptions: e.requestOptions,
              response: e.response,
              type: e.type,
              error: cleanMessage,
            ),
          );
        },
      ),
    );
  }

  bool isValidMongoId(String id) => _mongoIdRegex.hasMatch(id);

  Future<String> authenticate({
    required String email,
    required String password,
    required bool isRegister,
    required String fullName, // Strictly required parameter
  }) async {
    if (isRegister && fullName.trim().isEmpty) {
      throw ArgumentError('Full name is required for registration.');
    }

    final String path = isRegister ? '/auth/signup' : '/auth/login';

    final Map<String, dynamic> payload = isRegister
        ? {
      'email': email,
      'password': password,
      'full_name': fullName.trim(), // Guaranteed non-empty string
      'gps_lat': null,
      'gps_lon': null,
      'city_name': null,
      'has_pets': false,
      'has_children': false,
    }
        : {
      'username': email,
      'password': password,
    };


    final Response response = await dio.post(
      path,
      data: payload,
      options: isRegister
          ? null
          : Options(contentType: Headers.formUrlEncodedContentType),
    );

    final data = response.data;

    // MFA-protected account: the password step succeeded, a code is still needed.
    if (!isRegister && data is Map && data['mfa_required'] == true) {
      throw MfaRequiredException(data['mfa_token'].toString(), email);
    }

    final String? token =
    data is Map ? (data['access_token'] ?? data['token']) : null;


    if (token != null) {
      final prefs = await SharedPreferences.getInstance();
      //await prefs.setString('jwt_token', token);
      await prefs.setString('user_email', email);

      await SecureTokenStorage.saveToken(token);

      // Hydrate onboarding & household safety state from login response (or /auth/me)
      Map<String, dynamic>? userMap;
      if (data is Map && data['user'] is Map) {
        userMap = Map<String, dynamic>.from(data['user']);
      } else if (!isRegister) {
        userMap = await fetchCurrentUser();
      }

      if (isRegister) {
        await prefs.setBool('has_home_location', false);
        await prefs.setBool('onboarding_complete', false);
      } else if (userMap != null) {
        final double? lat = (userMap['gps_lat'] as num?)?.toDouble();
        final double? lon = (userMap['gps_lon'] as num?)?.toDouble();
        final String? city = userMap['city_name']?.toString();
        final bool pets = userMap['has_pets'] == true;
        final bool children = userMap['has_children'] == true;
        final bool hasLoc = lat != null && lon != null;

        await prefs.setBool('has_home_location', hasLoc);
        await prefs.setBool('onboarding_complete', hasLoc);
        await prefs.setBool('has_pets', pets);
        await prefs.setBool('has_children', children);
        if (lat != null) await prefs.setDouble('cached_lat', lat);
        if (lon != null) await prefs.setDouble('cached_lon', lon);
        if (city != null && city.isNotEmpty) {
          await prefs.setString('cached_city', city);
        }

        final rawNotifPrefs = userMap['notification_prefs'];
        if (rawNotifPrefs is Map) {
          await prefs.setBool(
            'remind_watering',
            rawNotifPrefs['remind_watering'] != false,
          );
          await prefs.setBool(
            'remind_seasonal',
            rawNotifPrefs['remind_seasonal'] != false,
          );
          await prefs.setBool(
            'remind_recovery',
            rawNotifPrefs['remind_recovery'] != false,
          );
        }
      }

      return token;
    }

    if (isRegister) {
      return authenticate(
        email: email,
        password: password,
        isRegister: false,
        fullName: fullName,
      );
    }
    return '';
  }

  /// Persists the session and hydrates local state (shared by password and MFA logins).
  Future<String> _finishLogin(
      Map data, String token, String email, bool isRegister) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('user_email', email);
    await SecureTokenStorage.saveToken(token);

    Map<String, dynamic>? userMap;
    if (data['user'] is Map) {
      userMap = Map<String, dynamic>.from(data['user']);
    } else if (!isRegister) {
      userMap = await fetchCurrentUser();
    }

    if (isRegister) {
      await prefs.setBool('has_home_location', false);
      await prefs.setBool('onboarding_complete', false);
    } else if (userMap != null) {
      final double? lat = (userMap['gps_lat'] as num?)?.toDouble();
      final double? lon = (userMap['gps_lon'] as num?)?.toDouble();
      final String? city = userMap['city_name']?.toString();
      final bool pets = userMap['has_pets'] == true;
      final bool children = userMap['has_children'] == true;
      final bool hasLoc = lat != null && lon != null;

      await prefs.setBool('has_home_location', hasLoc);
      await prefs.setBool('onboarding_complete', hasLoc);
      await prefs.setBool('has_pets', pets);
      await prefs.setBool('has_children', children);
      if (lat != null) await prefs.setDouble('cached_lat', lat);
      if (lon != null) await prefs.setDouble('cached_lon', lon);
      if (city != null && city.isNotEmpty) {
        await prefs.setString('cached_city', city);
      }

      final rawNotifPrefs = userMap['notification_prefs'];
      if (rawNotifPrefs is Map) {
        await prefs.setBool('remind_watering', rawNotifPrefs['remind_watering'] != false);
        await prefs.setBool('remind_seasonal', rawNotifPrefs['remind_seasonal'] != false);
        await prefs.setBool('remind_recovery', rawNotifPrefs['remind_recovery'] != false);
      }
    }
    return token;
  }


  /// Second login step for MFA accounts: POST /auth/mfa/verify-login
  Future<String> verifyMfaLogin({
    required String mfaToken,
    required String code,
    required String email,
  }) async {
    final Response response = await dio.post(
      '/auth/mfa/verify-login',
      data: {'mfa_token': mfaToken, 'code': code.trim()},
    );
    final data = response.data;
    final String? token = data is Map ? data['access_token']?.toString() : null;
    if (token == null || token.isEmpty) return '';
    return _finishLogin(data as Map, token, email, false);
  }

  // ---- MFA management (all require a logged-in session) ----

  /// POST /auth/mfa/setup -> {secret, otpauth_uri}
  Future<Map<String, dynamic>> mfaSetup() async {
    final Response r = await dio.post('/auth/mfa/setup', options: await _authHeaders());
    return Map<String, dynamic>.from(r.data);
  }

  /// POST /auth/mfa/enable -> {mfa_enabled, backup_codes}
  Future<List<String>> mfaEnable(String code) async {
    final Response r = await dio.post(
      '/auth/mfa/enable',
      data: {'code': code.trim()},
      options: await _authHeaders(),
    );
    return List<String>.from(r.data['backup_codes'] ?? const []);
  }

  /// POST /auth/mfa/disable
  Future<void> mfaDisable({required String password, required String code}) async {
    await dio.post(
      '/auth/mfa/disable',
      data: {'password': password, 'code': code.trim()},
      options: await _authHeaders(),
    );
  }



  Future<Map<String, dynamic>> updateOnboardingProfile({
    required double? gpsLat,
    required double? gpsLon,
    required String? cityName,
    required bool hasPets,
    required bool hasChildren,
    Map<String, bool>? notificationPrefs,
  }) async {
    // Privacy: only ~1 km precision ever leaves the device.
    gpsLat = GeoPrivacy.truncateNullable(gpsLat);
    gpsLon = GeoPrivacy.truncateNullable(gpsLon);

    final Map<String, dynamic> payload = {
      'gps_lat': gpsLat,
      'gps_lon': gpsLon,
      'city_name': cityName,
      'has_pets': hasPets,
      'has_children': hasChildren,
      if (notificationPrefs != null) 'notification_prefs': notificationPrefs,
    };

    final Response response = await dio.patch(
      '/auth/onboarding',
      data: payload,
      options: await _authHeaders(),
    );

    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('has_home_location', gpsLat != null && gpsLon != null);
    await prefs.setBool('onboarding_complete', true);
    await prefs.setBool('has_pets', hasPets);
    await prefs.setBool('has_children', hasChildren);
    if (gpsLat != null) await prefs.setDouble('cached_lat', gpsLat);
    if (gpsLon != null) await prefs.setDouble('cached_lon', gpsLon);
    if (cityName != null) await prefs.setString('cached_city', cityName);
    if (notificationPrefs != null) {
      if (notificationPrefs.containsKey('remind_watering')) {
        await prefs.setBool(
          'remind_watering',
          notificationPrefs['remind_watering']!,
        );
      }
      if (notificationPrefs.containsKey('remind_seasonal')) {
        await prefs.setBool(
          'remind_seasonal',
          notificationPrefs['remind_seasonal']!,
        );
      }
      if (notificationPrefs.containsKey('remind_recovery')) {
        await prefs.setBool(
          'remind_recovery',
          notificationPrefs['remind_recovery']!,
        );
      }
    }

    return Map<String, dynamic>.from(response.data);
  }

  Future<Map<String, dynamic>?> fetchCurrentUser() async {
    try {
      final Response response = await dio.get(
        '/auth/me',
        options: await _authHeaders(),
      );
      return Map<String, dynamic>.from(response.data);
    } catch (_) {
      return null;
    }
  }


  // 2. PLANT IDENTIFICATION & INVENTORY ENDPOINTS
  Future<Options> _authHeaders() async {
    final prefs = await SharedPreferences.getInstance();
    //final token = prefs.getString('jwt_token');
    final token = await SecureTokenStorage.getToken();
    return Options(
      headers: {
        if (token != null) 'Authorization': 'Bearer $token',
      },
    );
  }

  /// Matches @router.post("/upload-identify")
  Future<Map<String, dynamic>> uploadPlantImage(String filePath) async {
    // Privacy: strip metadata + blur background on-device BEFORE upload.
    final safePath = await PhotoPrivacy.prepareForUpload(filePath);
    try {
      final formData = FormData.fromMap({
        'file': await MultipartFile.fromFile(
          safePath,
          filename: 'plant_scan.jpg',
          contentType: DioMediaType('image', 'jpeg'), // Required for FastAPI image/* check
        ),
      });

      final Response response = await dio.post(
        '/plants/upload-identify',
        data: formData,
        options: await _authHeaders(),
      );

      return Map<String, dynamic>.from(response.data);
    } finally {
      try { await File(safePath).delete(); } catch (_) {}
    }
  }



  /// Matches @router.post("/confirm-add")
  Future<Map<String, dynamic>> confirmAndAddPlant({
    required String selectedSpeciesId,
    required String nickname,
    required double heightCm,
    required double potSizeInches,
    required String currentRoom,
    required String tempImagePath,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final bool hasHomeLocation = prefs.getBool('has_home_location') ?? false;

    double? lat;
    double? lon;

    // Fetch GPS only if the user's home location has not been set yet
    if (!hasHomeLocation) {
      final pos = await LocationHelper.getCurrentLocation();
      if (pos != null) {
        lat = GeoPrivacy.truncate(pos.latitude);
        lon = GeoPrivacy.truncate(pos.longitude);
      }
    }

    //_________________________________changes for error finding_______________________________
    try {
      final Response response = await dio.post(
        '/plants/confirm-add',
        data: {
          'selected_species_id': selectedSpeciesId,
          'nickname': nickname,
          'height_cm': heightCm,
          'pot_size_inches': potSizeInches,
          'current_room': currentRoom,
          'temp_image_path': tempImagePath,
          if (lat != null) 'gps_lat': lat,
          if (lon != null) 'gps_lon': lon,
        },
        options: await _authHeaders(),
      );

      if (!hasHomeLocation && lat != null && lon != null) {
        await prefs.setBool('has_home_location', true);
      }

      return Map<String, dynamic>.from(response.data);
    } on DioException catch (e) {
      debugPrint('❌ [API ERROR] Status: ${e.response?.statusCode}');
      debugPrint('❌ [API ERROR] Response Data: ${e.response?.data}');
      debugPrint('❌ [API ERROR] Request Data: ${e.requestOptions.data}');
      rethrow;
    }
    //______________________________________________________________________
  }


  //----------------Fetching Plants---------------
  Future<List<Map<String, dynamic>>> fetchMyPlants() async {
    try {
      final Response response = await dio.get(
        '/plants/my-plants', // <-- Matches your existing FastAPI route
        options: await _authHeaders(),
      );
      // Unwrap the "plants" array from {"count": ..., "plants": [...]}
      final List<dynamic> list = response.data['plants'] ?? [];
      return List<Map<String, dynamic>>.from(list);
    } on DioException catch (e) {
      debugPrint('❌ [FETCH PLANTS ERROR] ${e.response?.statusCode}: ${e.response?.data}');
      return [];
    }
  }
//--------------------------------------------------------------------------------


  /// Matches @router.post("/diagnose")
  Future<Map<String, dynamic>> diagnosePlantImage({
    required String filePath,
    required String plantId,
  }) async {
    // Privacy: strip metadata + blur background on-device BEFORE upload.
    final safePath = await PhotoPrivacy.prepareForUpload(filePath);
    try {
      final formData = FormData.fromMap({
        'plant_id': plantId,
        'file': await MultipartFile.fromFile(
          safePath,
          filename: 'plant_checkup.jpg',
          contentType: DioMediaType('image', 'jpeg'),
        ),
      });

      final Response response = await dio.post(
        '/plants/diagnose',
        data: formData,
        options: await _authHeaders(),
      );

      return Map<String, dynamic>.from(response.data);
    } finally {
      try { await File(safePath).delete(); } catch (_) {}
    }
  }


  // 3. NOTIFICATION & SCHEDULE SYNC ENDPOINTS

  /// POST /users/fcm-token
  Future<void> registerFcmToken(String fcmToken) async {
    await dio.post(
      '/auth/users/fcm-token',
      data: {'fcm_token': fcmToken},
      options: await _authHeaders(),
    );
  }


  /// GET /plants/{plant_id}
  Future<PlantScheduleData> fetchPlantById(String plantId) async {
    if (!isValidMongoId(plantId)) {
      throw ArgumentError('Invalid 24-char MongoDB plant_id: $plantId');
    }
    final Response response = await dio.get(
      '/plants/$plantId',
      options: await _authHeaders(),
    );
    return PlantScheduleData.fromJson(Map<String, dynamic>.from(response.data));
  }

  /// POST /plants/{plant_id}/complete-task
  Future<PlantScheduleData> completeCareTask({
    required String plantId,
    required String actionType, // 'WATER' | 'NUTRITION' | 'RELOCATE'
    String? notes,
  }) async {
    if (!isValidMongoId(plantId)) {
      throw ArgumentError('Invalid 24-char MongoDB plant_id: $plantId');
    }
    final Response response = await dio.post(
      '/plants/$plantId/complete-task',
      data: {
        'action_type': actionType.toUpperCase(),
        if (notes != null) 'notes': notes,
      },
      options: await _authHeaders(),
    );

    return PlantScheduleData.fromJson(
      Map<String, dynamic>.from(response.data),
    );
  }
}

class PlantScheduleData {
  final String plantId; // Exact 24-char MongoDB ObjectId
  final String name;
  final String healthStatus; // Thriving | Needs Attention | Recovering
  final DateTime? nextWaterDate;
  final DateTime? nextNutritionDate;
  final DateTime? nextCheckupDate;
  final List<dynamic> historyLogs;
  final Map<String, dynamic> rawJson;

  PlantScheduleData({
    required this.plantId,
    required this.name,
    required this.healthStatus,
    this.nextWaterDate,
    this.nextNutritionDate,
    this.nextCheckupDate,
    this.historyLogs = const [],
    this.rawJson = const {},
  });

  factory PlantScheduleData.fromJson(Map<String, dynamic> json) {
    DateTime? parseIso(dynamic val) =>
        val is String && val.isNotEmpty ? DateTime.tryParse(val)?.toLocal() : null;

    return PlantScheduleData(
      plantId: (json['plant_id'] ?? json['_id'] ?? json['id'] ?? '').toString(),
      name: (json['nickname'] ?? json['common_name'] ?? json['name'] ?? 'Unknown Plant').toString(),
      healthStatus: (json['health_status'] ?? 'Thriving').toString(),
      nextWaterDate: parseIso(json['next_water_date']),
      nextNutritionDate: parseIso(json['next_nutrition_date']),
      nextCheckupDate: parseIso(json['next_checkup_date']),
      historyLogs: (json['history_logs'] as List<dynamic>?) ?? const [],
      rawJson: Map<String, dynamic>.from(json),
    );
  }
}