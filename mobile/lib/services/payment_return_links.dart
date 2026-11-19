import 'package:flutter/foundation.dart';

/// Accept only the RoadAssist payment-return URI shape.
/// An external link provides navigation, NEVER evidence of payment.
int? paymentReturnRequestId(Uri uri) {
  if (uri.scheme != 'roadassist' ||
      uri.host != 'payment-return' ||
      (uri.path.isNotEmpty && uri.path != '/') ||
      uri.queryParametersAll.length != 1 ||
      !uri.queryParametersAll.containsKey('request_id')) {
    return null;
  }
  final values = uri.queryParametersAll['request_id'];
  if (values == null || values.length != 1) return null;
  final text = values.single;
  if (!RegExp(r'^[1-9][0-9]{0,9}$').hasMatch(text)) return null;
  final id = int.tryParse(text);
  return id != null && id <= 2147483647 ? id : null;
}

class PaymentReturnLinks extends ChangeNotifier {
  int? _pendingRequestId;
  int? get pendingRequestId => _pendingRequestId;

  void onUri(Uri uri) {
    final id = paymentReturnRequestId(uri);
    if (id == null) return;
    _pendingRequestId = id;
    notifyListeners();
  }

  void consume(int id) {
    if (_pendingRequestId != id) return;
    _pendingRequestId = null;
    // No notification required: the Driver shell already received the link.
  }
}
