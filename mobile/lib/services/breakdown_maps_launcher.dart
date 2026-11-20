import 'package:url_launcher/url_launcher.dart';

/// Uses only backend-validated breakdown GPS coordinates. No driver's
/// current GPS or private details are sent to the external map application.
String _coordinates(double latitude, double longitude) {
  if (!latitude.isFinite ||
      !longitude.isFinite ||
      latitude < -90 ||
      latitude > 90 ||
      longitude < -180 ||
      longitude > 180) {
    throw const FormatException('Invalid breakdown coordinates.');
  }
  return '${latitude.toStringAsFixed(6)},${longitude.toStringAsFixed(6)}';
}

/// Legacy geo URI builder kept for compatibility with older code/tests.
/// Do not use this for the Provider's navigation button: Android's geo
/// search can resolve a nearby business instead of the exact breakdown pin.
Uri breakdownGeoUri(double latitude, double longitude) => Uri(
  scheme: 'geo',
  path: '0,0',
  queryParameters: {'q': _coordinates(latitude, longitude)},
);

/// Legacy directions helper retained for compatibility. The Provider's
/// "Open breakdown in Maps" action does not use this URL.
Uri breakdownDirectionsUri(double latitude, double longitude) =>
    Uri.https('www.google.com', '/maps/dir/', {
      'api': '1',
      'destination': _coordinates(latitude, longitude),
      'travelmode': 'driving',
    });

/// Opens an exact saved breakdown coordinate as a map pin, without starting
/// route planning. The user may choose Directions separately in Google Maps.
/// A nearby business name shown by Maps is not authoritative; the saved
/// latitude/longitude remains the source of truth for the reported pin.
Uri breakdownMapUri(double latitude, double longitude) => Uri.https(
  'www.google.com',
  '/maps/search/',
  {'api': '1', 'query': _coordinates(latitude, longitude)},
);

/// Only called after job acceptance, from a user tap. Never auto-navigate.
/// [openUrl] is injectable for tests and does not launch Maps by itself.
Future<bool> openBreakdownInMaps(
  double latitude,
  double longitude, {
  Future<bool> Function(Uri)? openUrl,
}) async {
  try {
    final pin = breakdownMapUri(latitude, longitude);
    if (openUrl != null) return await openUrl(pin);
    return await launchUrl(pin, mode: LaunchMode.externalApplication);
  } catch (_) {
    return false;
  }
}
