import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart';
import 'package:geolocator/geolocator.dart';
import 'package:dio/dio.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:homesense/services/apiClient.dart';
import 'package:homesense/services/geo_privacy.dart';

/// Represents a resolved GPS fix, either freshly sampled or restored from cache.
class GeoCoordinates {
  final double latitude;
  final double longitude;
  final bool fromCache;

  const GeoCoordinates({
    required this.latitude,
    required this.longitude,
    this.fromCache = false,
  });

  String get formatted {
    final latHemisphere = latitude >= 0 ? 'N' : 'S';
    final lonHemisphere = longitude >= 0 ? 'E' : 'W';
    return '${latitude.abs().toStringAsFixed(4)}° $latHemisphere, '
        '${longitude.abs().toStringAsFixed(4)}° $lonHemisphere';
  }
}

/// Live local microclimate and astronomical photoperiod parsed from OpenWeatherMap.
class WeatherTelemetry {
  final double tempCelsius;
  final int humidityPercent;
  final int cloudCoverPercent;
  final String conditionSummary;
  final String cityName;
  final DateTime sunrise;
  final DateTime sunset;

  const WeatherTelemetry({
    required this.tempCelsius,
    required this.humidityPercent,
    required this.cloudCoverPercent,
    required this.conditionSummary,
    required this.cityName,
    required this.sunrise,
    required this.sunset,
  });

  /// Daylight duration between local sunrise and sunset in decimal hours.
  double get photoperiodHours {
    final minutes = sunset.difference(sunrise).inMinutes;
    if (minutes <= 0) return 0.0;
    return minutes / 60.0;
  }

  /// Human-readable photoperiod string (e.g., "10h 14m").
  String get formattedPhotoperiod {
    final totalMinutes =
        sunset.difference(sunrise).inMinutes.clamp(0, 1440).toInt();
    final hours = totalMinutes ~/ 60;
    final mins = totalMinutes % 60;
    return '${hours}h ${mins.toString().padLeft(2, '0')}m';
  }

  /// Atmospheric solar transmittance factor attenuated by live cloud cover.
  double get skyTransmittance =>
      (1.0 - (cloudCoverPercent / 100.0) * 0.65).clamp(0.35, 1.0).toDouble();

  /// Generates a dynamic care rationale based on live humidity, temperature,
  /// cloud cover, and daylight photoperiod.
  String buildCareRationale({
    bool isNutrition = false,
    bool isRecovery = false,
  }) {
    final tempRounded = tempCelsius.round();

    if (isNutrition) {
      if (photoperiodHours < 10.5) {
        return 'Dose halved for $cityName: solar photoperiod is $formattedPhotoperiod '
            'with $cloudCoverPercent% cloud cover, slowing active growth and nutrient uptake.';
      }
      if (cloudCoverPercent >= 70) {
        return 'Light feeding recommended: $cloudCoverPercent% cloud cover in $cityName '
            'reduces indoor PAR by ~${((1.0 - skyTransmittance) * 100).round()}% today.';
      }
      return 'Standard feeding supported: $formattedPhotoperiod daylight and '
          '$tempRounded°C ($conditionSummary) in $cityName sustain steady photosynthesis.';
    }

    if (isRecovery) {
      if (humidityPercent <= 45) {
        return 'Low ambient humidity ($humidityPercent% in $cityName at $tempRounded°C) '
            'raises leaf VPD—keep a humidifier nearby and mist surrounding air.';
      }
      if (tempCelsius <= 12.0) {
        return 'Cold-draft alert ($tempRounded°C in $cityName): keep recovering foliage '
            'at least 30 cm away from chilly window glass and avoid cold tap water.';
      }
      return 'Ambient conditions are $tempRounded°C and $humidityPercent% humidity '
          '($conditionSummary) in $cityName—monitor leaf recovery closely over the next 72 hours.';
    }

    // Default watering / VPD / cold-draft rationale
    if (tempCelsius <= 10.0) {
      return 'Cold-draft caution ($tempRounded°C in $cityName): cool window zones slow root '
          'uptake and soil evaporation ($humidityPercent% humidity). Water sparingly with lukewarm water.';
    }
    if (humidityPercent >= 75 && cloudCoverPercent >= 60) {
      final slowerPct = (((humidityPercent - 45) * 0.6) + (cloudCoverPercent * 0.2))
          .round()
          .clamp(15, 55)
          .toInt();
      return 'Pushed back due to $cityName microclimate: $humidityPercent% humidity and '
          '$cloudCoverPercent% cloud cover ($conditionSummary) slow soil drying by about $slowerPct%.';
    }
    if (humidityPercent <= 40 || (tempCelsius >= 26.0 && humidityPercent <= 55)) {
      return 'Elevated VPD in $cityName ($tempRounded°C, $humidityPercent% humidity): '
          'transpiration and substrate drying are accelerated—check top soil 1–2 days early.';
    }
    if (cloudCoverPercent >= 70) {
      return 'Overcast skies ($cloudCoverPercent% cloud cover, $formattedPhotoperiod daylight) '
          'in $cityName reduce transpiration—verify the top 3 cm of soil is dry before watering.';
    }
    return 'Calibrated to $cityName ($tempRounded°C, $humidityPercent% humidity, '
        '$conditionSummary, $formattedPhotoperiod daylight). Soil drying rate is on schedule.';
  }

  factory WeatherTelemetry.fromOpenWeatherJson(Map<String, dynamic> json) {
    final main = (json['main'] as Map<String, dynamic>?) ?? const {};
    final clouds = (json['clouds'] as Map<String, dynamic>?) ?? const {};
    final sys = (json['sys'] as Map<String, dynamic>?) ?? const {};
    final weatherList = (json['weather'] as List<dynamic>?) ?? const [];
    final firstWeather = weatherList.isNotEmpty && weatherList.first is Map
        ? Map<String, dynamic>.from(weatherList.first as Map)
        : const <String, dynamic>{};

    final rawSummary =
        (firstWeather['description'] ?? firstWeather['main'] ?? 'Clear')
            .toString()
            .trim();
    final formattedSummary = rawSummary.isEmpty
        ? 'Clear'
        : '${rawSummary[0].toUpperCase()}${rawSummary.substring(1)}';

    final now = DateTime.now();
    final sunriseUnix = (sys['sunrise'] as num?)?.toInt();
    final sunsetUnix = (sys['sunset'] as num?)?.toInt();

    final sunrise = sunriseUnix != null
        ? DateTime.fromMillisecondsSinceEpoch(sunriseUnix * 1000, isUtc: true)
            .toLocal()
        : DateTime(now.year, now.month, now.day, 6, 30);
    final sunset = sunsetUnix != null
        ? DateTime.fromMillisecondsSinceEpoch(sunsetUnix * 1000, isUtc: true)
            .toLocal()
        : DateTime(now.year, now.month, now.day, 18, 30);

    final rawCity = (json['name'] ?? '').toString().trim();

    return WeatherTelemetry(
      tempCelsius: ((main['temp'] ?? 20.0) as num).toDouble(),
      humidityPercent:
          ((main['humidity'] ?? 50) as num).round().clamp(0, 100).toInt(),
      cloudCoverPercent:
          ((clouds['all'] ?? 0) as num).round().clamp(0, 100).toInt(),
      conditionSummary: formattedSummary,
      cityName: rawCity.isEmpty ? 'Local Station' : rawCity,
      sunrise: sunrise,
      sunset: sunset,
    );
  }
}

/// Singleton hardware & atmospheric telemetry service wrapping:
/// - Live GPS (`geolocator`) with `SharedPreferences` offline fallback cache
/// - Live weather (`OpenWeatherMap Current Weather API`)
/// - Android hardware ambient photodiode (`light_sensor`)
/// - Solar declination & elevation math for DLI modeling
class TelemetryService {
  TelemetryService._();
  static final TelemetryService instance = TelemetryService._();
  static const MethodChannel _lightMethodChannel =
  MethodChannel('com.floratwin/light_sensor_methods');
  static const EventChannel _lightEventChannel =
  EventChannel('com.floratwin/light_sensor_stream');

  // static const String _openWeatherApiKey = String.fromEnvironment(
  //   'OWM_API_KEY',
  //   defaultValue: 'YOUR_OPENWEATHERMAP_API_KEY',
  // );

  static const String _cachedLatKey = 'cached_lat';
  static const String _cachedLonKey = 'cached_lon';
  static const String _luxFactorKey = 'lux_calibration_factor';
  static const String _lastCalibratedLuxKey = 'last_calibrated_lux';

  // bool get hasConfiguredWeatherApiKey =>
  //     _openWeatherApiKey.isNotEmpty &&
  //     _openWeatherApiKey != 'YOUR_OPENWEATHERMAP_API_KEY';

  /// Fetches live device GPS coordinates with a 10-second timeout, persists
  /// them to `SharedPreferences`, and falls back to cached coordinates if GPS
  /// is disabled, permission is denied, or the device is offline.
  Future<GeoCoordinates?> fetchLivePosition() async {
    try {
      final serviceEnabled = await Geolocator.isLocationServiceEnabled();
      if (!serviceEnabled) {
        debugPrint('TelemetryService: Location services disabled; using cache.');
        return getCachedPosition();
      }

      var permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
      }

      if (permission == LocationPermission.denied ||
          permission == LocationPermission.deniedForever) {
        debugPrint('TelemetryService: Location permission $permission; using cache.');
        return getCachedPosition();
      }

      final position = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.medium,
          timeLimit: Duration(seconds: 10),
        ),
      );

      final lat = GeoPrivacy.truncate(position.latitude);
      final lon = GeoPrivacy.truncate(position.longitude);
      await _cachePosition(lat, lon);
      return GeoCoordinates(latitude: lat, longitude: lon, fromCache: false);
    } catch (e) {
      debugPrint('TelemetryService: Live GPS error ($e); attempting fallback.');
      try {
        if (!kIsWeb) {
          final lastKnown = await Geolocator.getLastKnownPosition();
          if (lastKnown != null) {
            final lat = GeoPrivacy.truncate(lastKnown.latitude);
            final lon = GeoPrivacy.truncate(lastKnown.longitude);
            await _cachePosition(lat, lon);
            return GeoCoordinates(latitude: lat, longitude: lon, fromCache: true);
          }
        }
      } catch (_) {
        // Ignore platform-specific getLastKnownPosition errors and fall through.
      }
      return getCachedPosition();
    }
  }

  /// Reads previously cached GPS coordinates from `SharedPreferences`, if any.
  Future<GeoCoordinates?> getCachedPosition() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final lat = prefs.getDouble(_cachedLatKey);
      final lon = prefs.getDouble(_cachedLonKey);
      if (lat != null && lon != null) {
        // Older app versions cached full-precision GPS; truncate on read too.
        return GeoCoordinates(
          latitude: GeoPrivacy.truncate(lat),
          longitude: GeoPrivacy.truncate(lon),
          fromCache: true,
        );
      }
    } catch (e) {
      debugPrint('TelemetryService: Failed reading cached GPS: $e');
    }
    return null;
  }

  Future<void> _cachePosition(double lat, double lon) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setDouble(_cachedLatKey, GeoPrivacy.truncate(lat));
      await prefs.setDouble(_cachedLonKey, GeoPrivacy.truncate(lon));
    } catch (e) {
      debugPrint('TelemetryService: Failed caching GPS: $e');
    }
  }

  /// Persists the ambient Lux calibration multiplier locally.
  Future<void> saveLuxCalibration({
    required double factor,
    required double measuredLux,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setDouble(_luxFactorKey, factor);
      await prefs.setDouble(_lastCalibratedLuxKey, measuredLux);
    } catch (e) {
      debugPrint('TelemetryService: Failed saving Lux calibration: $e');
    }
  }

  /// Loads any saved ambient Lux calibration values from `SharedPreferences`.
  Future<({double factor, double? lastLux})> loadLuxCalibration() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final factor = prefs.getDouble(_luxFactorKey) ?? 1.0;
      final lastLux = prefs.getDouble(_lastCalibratedLuxKey);
      return (factor: factor.clamp(0.25, 4.0).toDouble(), lastLux: lastLux);
    } catch (_) {
      return (factor: 1.0, lastLux: null);
    }
  }

  /// Fetches live weather through our backend proxy (`/weather/current` and
  /// `/weather/reverse-geocode`). It uses the app's shared Dio client, so the
  /// JWT header and certificate pinning apply, and coordinates are truncated
  /// to ~1 km before they leave the device.
  Future<WeatherTelemetry?> fetchLiveWeather({
    required double lat,
    required double lon,
  }) async {
    final tLat = GeoPrivacy.truncate(lat);
    final tLon = GeoPrivacy.truncate(lon);

    try {
      final results = await Future.wait<Object?>([
        ApiClient().dio.get<dynamic>(
          '/weather/current',
          queryParameters: {'lat': tLat, 'lon': tLon, 'units': 'metric'},
        ),
        _resolveCityName(lat: tLat, lon: tLon),
      ]);

      final res = results[0] as Response<dynamic>;
      final resolvedCity = results[1] as String?;

      final data = Map<String, dynamic>.from(res.data as Map);
      final parsed = WeatherTelemetry.fromOpenWeatherJson(data);

      // Override station name with reverse-geocoded city name if available
      if (resolvedCity != null && resolvedCity.isNotEmpty) {
        return WeatherTelemetry(
          tempCelsius: parsed.tempCelsius,
          humidityPercent: parsed.humidityPercent,
          cloudCoverPercent: parsed.cloudCoverPercent,
          conditionSummary: parsed.conditionSummary,
          cityName: resolvedCity,
          sunrise: parsed.sunrise,
          sunset: parsed.sunset,
        );
      }

      return parsed;
    } catch (e) {
      debugPrint('TelemetryService: Live weather error (${e.runtimeType})');
      return null;
    }
  }

  /// Resolves administrative city name via the backend `/weather/reverse-geocode`.
  Future<String?> _resolveCityName({
    required double lat,
    required double lon,
  }) async {
    try {
      final res = await ApiClient().dio.get<dynamic>(
        '/weather/reverse-geocode',
        queryParameters: {'lat': lat, 'lon': lon, 'limit': 1},
      );
      final list = res.data;
      if (list is List && list.isNotEmpty) {
        final place = list.first as Map;
        final name = place['name']?.toString().trim();
        if (name != null && name.isNotEmpty) return name;
      }
    } catch (e) {
      debugPrint('TelemetryService: Reverse geocoding fallback (${e.runtimeType})');
    }
    return null;
  }

  /// Safely checks whether an Android hardware ambient light sensor is present.
  Future<bool> hasAmbientLightSensor() async {
    if (kIsWeb || !Platform.isAndroid) return false;
    try {
      final result = await _lightMethodChannel.invokeMethod<bool>('hasSensor');
      return result ?? false;
    } catch (_) {
      return false;
    }
  }


  /// Returns a live stream of integer Lux readings on Android devices, or an
  /// empty stream on iOS, Web, and Desktop platforms.

  Stream<int> ambientLuxStream() {
    if (kIsWeb || !Platform.isAndroid) {
      return const Stream<int>.empty();
    }
    return _lightEventChannel
        .receiveBroadcastStream()
        .map((event) => (event as num).toInt());
  }

  /// Computes a normalized solar elevation factor in `[0.0, 1.0]` using
  /// site latitude, day-of-year solar declination, and local solar hour.
  double computeSolarElevationFactor({
    required double latitude,
    required double hourOfDay,
    DateTime? date,
  }) {
    final now = date ?? DateTime.now();
    final dayOfYear = now.difference(DateTime(now.year, 1, 1)).inDays + 1;

    // Solar declination angle (degrees) via Cooper's equation
    final declinationDeg =
        23.44 * math.sin((2.0 * math.pi / 365.0) * (284 + dayOfYear));

    final latRad = latitude * math.pi / 180.0;
    final declRad = declinationDeg * math.pi / 180.0;
    final hourAngleRad = ((hourOfDay - 12.0) * 15.0) * math.pi / 180.0;

    final sinElevation = (math.sin(latRad) * math.sin(declRad)) +
        (math.cos(latRad) * math.cos(declRad) * math.cos(hourAngleRad));

    return sinElevation.clamp(0.0, 1.0).toDouble();
  }
}
