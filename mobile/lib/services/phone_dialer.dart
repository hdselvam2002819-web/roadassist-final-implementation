import 'package:url_launcher/url_launcher.dart';

/// Converts a human-readable phone number to a safe `tel:` dialer target.
///
/// Letters, URI separators, control characters and service/USSD strings are
/// rejected instead of being forwarded to an external application.
String? normalizeDialablePhoneNumber(String? raw) {
  final value = raw?.trim() ?? '';
  if (value.isEmpty) return null;
  if (!RegExp(r'^\+?[0-9 ()\-.]+$').hasMatch(value)) return null;

  final compact = value.replaceAll(RegExp(r'[ ()\-.]'), '');
  if (!RegExp(r'^\+?[0-9]{7,15}$').hasMatch(compact)) return null;
  return compact;
}

/// Opens the phone dialer with the number prefilled. The user must still tap
/// Call in the phone app. This never places a call automatically.
Future<bool> openPhoneDialer(String? rawNumber) async {
  final number = normalizeDialablePhoneNumber(rawNumber);
  if (number == null) return false;

  try {
    return await launchUrl(
      Uri(scheme: 'tel', path: number),
      mode: LaunchMode.externalApplication,
    );
  } catch (_) {
    // Devices such as emulators may not have a suitable phone application.
    return false;
  }
}
