import 'package:flutter_test/flutter_test.dart';

import 'package:roadassist_mobile/services/payment_return_links.dart';

void main() {
  test('accepts only valid RoadAssist request references', () {
    expect(
      paymentReturnRequestId(
        Uri.parse('roadassist://payment-return?request_id=12'),
      ),
      12,
    );
    expect(
      paymentReturnRequestId(
        Uri.parse('roadassist://payment-return?request_id=0'),
      ),
      isNull,
    );
    expect(
      paymentReturnRequestId(
        Uri.parse('roadassist://payment-return?request_id=abc'),
      ),
      isNull,
    );
    expect(
      paymentReturnRequestId(
        Uri.parse('roadassist://payment-return?request_id=12&request_id=13'),
      ),
      isNull,
    );
    expect(
      paymentReturnRequestId(
        Uri.parse('roadassist://payment-return?request_id=12&paid=true'),
      ),
      isNull,
    );
    expect(
      paymentReturnRequestId(Uri.parse('https://example.org/?request_id=12')),
      isNull,
    );
  });

  test(
    'link coordinator only provides an untrusted, consumable navigation hint',
    () {
      final coordinator = PaymentReturnLinks();
      var notifications = 0;
      coordinator.addListener(() => notifications++);
      coordinator.onUri(Uri.parse('roadassist://payment-return?request_id=12'));
      expect(coordinator.pendingRequestId, 12);
      expect(notifications, 1);
      coordinator.consume(12);
      expect(coordinator.pendingRequestId, isNull);
      coordinator.onUri(
        Uri.parse('roadassist://payment-return?request_id=abc'),
      );
      expect(coordinator.pendingRequestId, isNull);
      coordinator.dispose();
    },
  );
}
