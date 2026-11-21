import 'package:flutter_test/flutter_test.dart';
import 'package:roadassist_mobile/services/driver_requests_service.dart';

void main() {
  test('an unaccepted request opens New', () {
    expect(blockingRequestTabFromStatuses(['requested']), 0);
    expect(blockingRequestTabFromStatuses(['matched']), 0);
    expect(blockingRequestTabFromStatuses(['cancelled', 'matched']), 0);
  });

  test('an accepted or progressing request opens Active', () {
    for (final status in [
      'accepted', 'on_the_way', 'arrived', 'in_progress',
      'awaiting_driver_confirmation',
    ]) {
      expect(blockingRequestTabFromStatuses([status]), 1);
    }
    expect(blockingRequestTabFromStatuses(['matched', 'accepted']), 1);
  });

  test('a settled or absent request cannot masquerade as active', () {
    expect(blockingRequestTabFromStatuses([]), isNull);
    expect(blockingRequestTabFromStatuses(['completed', 'cancelled']), isNull);
  });
}
