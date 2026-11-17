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

/// Android's geo intent lets an installed compatible maps app display a pin.
Uri breakdownGeoUri(double latitude, double longitude) => Uri(
  scheme: 'geo',
  path: '0,0',
  queryParameters: {'q': _coordinates(latitude, longitude)},
);

/// Fallback when no installed app handles the geo intent. Google Maps
/// directions can be opened by a browser or a supported external maps app.
Uri breakdownDirectionsUri(double latitude, double longitude) =>
    Uri.https('www.google.com', '/maps/dir/', {
      'api': '1',
      'destination': _coordinates(latitude, longitude),
      'travelmode': 'driving',
    });

/// Only called after job acceptance, from a user tap. Never auto-navigate.
Future<bool> openBreakdownInMaps(double latitude, double longitude) async {
  try {
    if (await launchUrl(
      breakdownGeoUri(latitude, longitude),
      mode: LaunchMode.externalApplication,
    )) {
      return true;
    }
  } catch (_) {
    // Some devices have no installed application that handles geo: URIs.
  }
  try {
    return await launchUrl(
      breakdownDirectionsUri(latitude, longitude),
      mode: LaunchMode.externalApplication,
    );
  } catch (_) {
    return false;
  }
}
