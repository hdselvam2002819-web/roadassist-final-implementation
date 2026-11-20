import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:roadassist_mobile/services/driver_requests_service.dart';
import 'package:roadassist_mobile/config/api_config.dart';
import 'package:roadassist_mobile/widgets/request_guidance.dart';
import 'package:roadassist_mobile/widgets/request_profile_photo.dart';

void main() {
  test('Driver tabs group requested/matched, accepted and finished states', () {
    expect(driverRequestTabForStatus('requested'), 0);
    expect(driverRequestTabForStatus('matched'), 0);
    for (final state in [
      'accepted',
      'on_the_way',
      'arrived',
      'in_progress',
      'awaiting_driver_confirmation',
    ]) {
      expect(driverRequestTabForStatus(state), 1);
    }
    expect(driverRequestTabForStatus('completed'), 2);
    expect(driverRequestTabForStatus('cancelled'), 2);
    expect(driverRequestTabForStatus('future_unknown_state'), 1);
  });

  test('Presentation names never claim push notification was delivered', () {
    expect(
      driverRequestFriendlyStatus('matched', 'Matched'),
      'Pending response',
    );
    expect(driverRequestHistoryLabel('matched', 'Matched'), 'Offers created');
    expect(
      driverRequestHistoryNote(
        'matched',
        'Suitable Provider matches were generated.',
      ),
      'Suitable garages can now review your request.',
    );
    expect(driverRequestFriendlyStatus('completed', 'Completed'), 'Completed');
  });

  test('Image URL resolver permits only own Django media origin', () {
    final ownMedia = requestProfilePhotoUrl(
      '/media/profile_images/test-avatar.jpg',
    );
    expect(
      ownMedia,
      '${ApiConfig.baseUrl}/media/profile_images/test-avatar.jpg',
    );
    expect(
      requestProfilePhotoUrl('https://example.net/media/photo.jpg'),
      isNull,
    );
    expect(requestProfilePhotoUrl('https://example.net/other.png'), isNull);
    expect(requestProfilePhotoUrl('/api/auth/me/'), isNull);
    expect(requestProfilePhotoUrl(''), isNull);
  });

  test('Preview limits text but preserves the original guidance', () {
    const warning =
        'Do not drive the car. Stop if there is smoke. Contact emergency services when in danger.';
    expect(requestGuidancePreview(warning).length, 2);
    expect(requestGuidancePreview(warning).first, 'Do not drive the car.');
  });

  testWidgets('All safety guidance is visible without expanding', (
    tester,
  ) async {
    const original =
        'Do not drive the car. Stop if you notice smoke. Contact emergency services if there is immediate danger.';
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: RequestGuidance(
              title: 'Safety guidance',
              fullText: original,
              expansionKey: Key('full_safety'),
              safety: true,
            ),
          ),
        ),
      ),
    );
    expect(find.text('Read remaining safety advice'), findsNothing);
    expect(find.byType(ExpansionTile), findsNothing);
    expect(find.text('Do not drive the car.'), findsOneWidget);
    expect(find.text('Stop if you notice smoke.'), findsOneWidget);
    expect(
      find.text('Contact emergency services if there is immediate danger.'),
      findsOneWidget,
    );
  });

  testWidgets('Non-safety guidance keeps optional details expandable', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: RequestGuidance(
              title: 'Suggested next steps',
              fullText: 'Assess the car. Check the battery. Ask for recovery if needed.',
              expansionKey: Key('more_actions'),
            ),
          ),
        ),
      ),
    );
    expect(find.text('More guidance'), findsOneWidget);
    expect(find.text('Ask for recovery if needed.'), findsNothing);
    await tester.tap(find.text('More guidance'));
    await tester.pumpAndSettle();
    expect(find.text('Ask for recovery if needed.'), findsOneWidget);
  });

  testWidgets('Two-sentence guidance does not repeat the same paragraph', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: RequestGuidance(
            title: 'Suggested next steps',
            fullText: 'Assess the vehicle. Call a recovery service if needed.',
            expansionKey: Key('two_actions'),
          ),
        ),
      ),
    );
    expect(find.text('Assess the vehicle.'), findsOneWidget);
    expect(find.text('Call a recovery service if needed.'), findsOneWidget);
    expect(find.text('More guidance'), findsNothing);
  });

  testWidgets('Missing photo uses placeholder, not an external image', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: RequestProfilePhoto(
            imageUrl: 'https://example.net/media/other-user.png',
            displayName: 'Test Driver',
            semanticLabel: 'Driver photo',
          ),
        ),
      ),
    );
    expect(find.byIcon(Icons.person_outline), findsOneWidget);
    expect(find.byType(Image), findsNothing);
  });
}
