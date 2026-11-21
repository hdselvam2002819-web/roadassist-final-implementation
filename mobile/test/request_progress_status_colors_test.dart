import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:roadassist_mobile/widgets/request_progress_status_colors.dart';

void main() {
  test('each active request stage has its own consistent colour palette', () {
    final expected = <String, (Color, Color, Color)>{
      'accepted': (
        const Color(0xFFDCEEFF),
        const Color(0xFF0D5EA8),
        const Color(0xFFA9CFF5),
      ),
      'on_the_way': (
        const Color(0xFFFFE7C7),
        const Color(0xFF9A5B00),
        const Color(0xFFF2C27D),
      ),
      'arrived': (
        const Color(0xFFDDF5EE),
        const Color(0xFF0F766E),
        const Color(0xFF9BD8CB),
      ),
      'in_progress': (
        const Color(0xFFECE4FF),
        const Color(0xFF6B46C1),
        const Color(0xFFC8B5F6),
      ),
    };
    for (final entry in expected.entries) {
      expect(requestProgressStatusColors(entry.key), entry.value);
    }
    expect(
      expected.keys.map((status) => requestProgressStatusColors(status)!.$1).toSet(),
      hasLength(4),
    );
  });

  test('payment, completed and unknown states retain existing badge rules', () {
    expect(requestProgressStatusColors('completed'), isNull);
    expect(requestProgressStatusColors('cancelled'), isNull);
    expect(requestProgressStatusColors('payment_pending'), isNull);
    expect(requestProgressStatusColors('requested'), isNull);
  });
}
