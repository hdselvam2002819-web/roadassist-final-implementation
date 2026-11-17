import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:roadassist_mobile/config/api_config.dart';
import 'package:roadassist_mobile/widgets/request_profile_photo.dart';

void main() {
  group('Accepted contact photo refresh URLs', () {
    test('a fresh view uses the configured API origin only', () {
      final original = requestProfilePhotoUrl(
        '/media/profile_images/example.png',
      );
      final refreshed = requestProfilePhotoFetchUrl(
        '/media/profile_images/example.png',
        'view-1',
      );

      expect(original, isNotNull);
      expect(refreshed, isNotNull);
      final originalUri = Uri.parse(original!);
      final refreshedUri = Uri.parse(refreshed!);
      final apiUri = Uri.parse(ApiConfig.baseUrl);
      expect(refreshedUri.scheme, apiUri.scheme);
      expect(refreshedUri.host, apiUri.host);
      expect(refreshedUri.port, apiUri.port);
      expect(refreshedUri.path, originalUri.path);
      expect(refreshedUri.queryParameters, {'ra_photo_refresh': 'view-1'});
    });

    test('a different refresh token produces a different network URL', () {
      final a = requestProfilePhotoFetchUrl(
        '/media/profile_images/example.png',
        'view-1',
      );
      final b = requestProfilePhotoFetchUrl(
        '/media/profile_images/example.png',
        'view-2',
      );
      expect(a, isNotNull);
      expect(b, isNotNull);
      expect(a, isNot(b));
    });

    test('the server cannot supply a query, fragment or other host', () {
      for (final value in [
        'https://untrusted.invalid/media/profile_images/example.png',
        '/media/profile_images/example.png?foreign=1',
        '/media/profile_images/example.png#fragment',
        '/not-media/example.png',
        '',
      ]) {
        expect(requestProfilePhotoFetchUrl(value, 'view-1'), isNull);
      }
      expect(requestProfilePhotoFetchUrl(null, 'view-1'), isNull);
    });
  });

  testWidgets('missing contact photo uses a neutral placeholder', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Center(
          child: RequestProfilePhoto(
            imageUrl: null,
            displayName: 'Assigned driver',
            semanticLabel: 'Accepted driver profile photo',
          ),
        ),
      ),
    );
    expect(find.byIcon(Icons.person_outline), findsOneWidget);
    expect(find.byType(Image), findsNothing);
  });

  testWidgets('untrusted contact photo is never requested', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Center(
          child: RequestProfilePhoto(
            imageUrl: 'https://untrusted.invalid/media/other.png',
            displayName: 'Assigned garage',
            semanticLabel: 'Accepted garage operator photo',
          ),
        ),
      ),
    );
    expect(find.byIcon(Icons.person_outline), findsOneWidget);
    expect(find.byType(Image), findsNothing);
  });
}
