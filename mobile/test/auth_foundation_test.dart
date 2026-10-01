import 'package:flutter_test/flutter_test.dart';
import 'package:roadassist_mobile/models/user_model.dart';
import 'package:roadassist_mobile/services/api_exception.dart';

void main() {
  group('Phase 5B authentication foundation', () {
    test('UserModel parses backend user response', () {
      final user = UserModel.fromJson({
        'id': 1,
        'username': 'test_driver',
        'email': 'driver@example.com',
        'role': 'driver',
        'phone_number': '0770000000',
        'is_email_verified': true,
        'profile_image': null,
      });

      expect(user.id, 1);
      expect(user.username, 'test_driver');
      expect(user.email, 'driver@example.com');
      expect(user.role, 'driver');
      expect(user.phoneNumber, '0770000000');
      expect(user.isEmailVerified, true);
      expect(user.profileImage, isNull);
    });

    test('ApiException returns a field-specific error', () {
      const exception = ApiException(
        'Please check the information.',
        fieldErrors: {
          'email': ['A user with this email already exists.'],
        },
      );

      expect(
        exception.firstErrorFor('email'),
        'A user with this email already exists.',
      );

      expect(exception.firstErrorFor('username'), isNull);
    });
  });
}
