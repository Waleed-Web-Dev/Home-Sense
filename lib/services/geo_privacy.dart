/// Phase 3: GPS coordinates are reduced to ~1 km precision before they are
/// cached, sent to the backend, or used for weather lookups.
/// 2 decimal places of latitude is roughly 1.1 km.
class GeoPrivacy {
  GeoPrivacy._();

  static const int decimals = 2;

  static double truncate(double value) {
    const factor = 100.0; // 10^decimals
    return (value * factor).roundToDouble() / factor;
  }

  static double? truncateNullable(double? value) =>
      value == null ? null : truncate(value);
}
