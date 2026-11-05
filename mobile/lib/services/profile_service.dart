import 'dart:typed_data';

import 'package:dio/dio.dart';

import '../config/api_config.dart';
import '../models/user_model.dart';
import 'api_client.dart';
import 'api_exception.dart';

/// Account-image operations only.
///
/// This service does not select files, publish session state, manage
/// credentials, renew tokens, navigate, or retry mutations.
class ProfileService {
  ProfileService(this._apiClient);

  final ApiClient _apiClient;

  static const int maxProfileImageBytes = 5 * 1024 * 1024;

  static final RegExp _controlCharacters = RegExp(r'[\x00-\x1F\x7F]');
  static final RegExp _unsafeUrlCharacters = RegExp(r'[\x00-\x20\x7F\\]');

  static final RegExp _absoluteImageUrl = RegExp(
    r'^https?://[^/?#]+(/[^?#]*)$',
    caseSensitive: false,
  );

  /// Uploads or replaces the currently authenticated account's image.
  ///
  /// Filename checks are preliminary only. Django validates the actual
  /// image contents. Every invocation creates fresh multipart data.
  Future<UserModel> uploadProfileImage({
    required Uint8List bytes,
    required String fileName,
  }) async {
    if (bytes.isEmpty) {
      throw _invalidImage('Please choose a non-empty image.');
    }

    if (bytes.length > maxProfileImageBytes) {
      throw _invalidImage('Profile image must not exceed 5 MB.');
    }

    final extension = _imageExtension(fileName);
    final subtype = extension == 'jpg' || extension == 'jpeg'
        ? 'jpeg'
        : extension;

    // Snapshot the supplied bytes before awaiting transport work.
    final uploadBytes = Uint8List.fromList(bytes);

    final formData = FormData.fromMap({
      'profile_image': MultipartFile.fromBytes(
        uploadBytes,
        filename: 'profile_image.$extension',
        contentType: DioMediaType('image', subtype),
      ),
    });

    final response = await _apiClient.patch(
      ApiConfig.profileImageEndpoint,
      data: formData,
    );

    return _parseUpdatedUser(response, expectImage: true);
  }

  /// Removes the currently authenticated account's image.
  ///
  /// The backend also returns HTTP 200 when no image was set.
  Future<UserModel> removeProfileImage() async {
    final response = await _apiClient.delete(ApiConfig.profileImageEndpoint);

    return _parseUpdatedUser(response, expectImage: false);
  }

  /// Resolves a permitted profile-image URL without fetching it.
  ///
  /// Accepts root-relative URLs or absolute same-origin HTTP(S) URLs
  /// pointing directly into /media/profile_images/.
  ///
  /// Returns null for absent, malformed, or unsupported URLs.
  /// The eventual image loader must separately enforce redirect and
  /// credential policies.
  Uri? resolveProfileImageUrl(String? imageUrl) {
    if (imageUrl == null || imageUrl.isEmpty) {
      return null;
    }

    if (_unsafeUrlCharacters.hasMatch(imageUrl) ||
        imageUrl.contains('?') ||
        imageUrl.contains('#')) {
      return null;
    }

    try {
      // Inspect the original string before Uri parsing or resolution
      // can normalize its path and remove traversal evidence.
      final originalPath = _originalImagePath(imageUrl);

      if (originalPath == null || !_isAllowedImagePath(originalPath)) {
        return null;
      }

      final backend = Uri.tryParse(ApiConfig.baseUrl);
      final reference = Uri.tryParse(imageUrl);

      if (backend == null ||
          reference == null ||
          !backend.hasAuthority ||
          backend.host.isEmpty ||
          backend.userInfo.isNotEmpty ||
          backend.hasQuery ||
          backend.hasFragment ||
          (backend.scheme != 'http' && backend.scheme != 'https')) {
        return null;
      }

      if ((!reference.hasScheme && reference.hasAuthority) ||
          reference.hasQuery ||
          reference.hasFragment) {
        return null;
      }

      final resolved = backend.resolveUri(reference);

      if (!resolved.hasAuthority ||
          resolved.host.isEmpty ||
          resolved.userInfo.isNotEmpty ||
          resolved.scheme != backend.scheme ||
          resolved.host.toLowerCase() != backend.host.toLowerCase() ||
          resolved.port != backend.port ||
          resolved.hasQuery ||
          resolved.hasFragment ||
          !_isAllowedImagePath(resolved.path)) {
        return null;
      }

      return resolved;
    } on FormatException {
      return null;
    }
  }

  /// Extracts the original, still-encoded path without parsing a URI.
  String? _originalImagePath(String value) {
    if (value.startsWith('/')) {
      // Reject protocol-relative URLs and multiple leading slashes.
      return value.startsWith('//') ? null : value;
    }

    return _absoluteImageUrl.firstMatch(value)?.group(1);
  }

  /// Checks the original encoded components before normalization.
  ///
  /// Current Django uploads use one filename directly inside
  /// /media/profile_images/, not nested user-supplied directories.
  bool _isAllowedImagePath(String path) {
    final encodedSegments = path.split('/');

    if (encodedSegments.length != 4 || encodedSegments.first.isNotEmpty) {
      return false;
    }

    final decodedSegments = <String>[];

    for (final encoded in encodedSegments.skip(1)) {
      late final String decoded;

      try {
        decoded = Uri.decodeComponent(encoded);
      } on ArgumentError {
        return false;
      } on FormatException {
        return false;
      }

      if (decoded.isEmpty ||
          decoded == '.' ||
          decoded == '..' ||
          decoded.contains('/') ||
          decoded.contains('\\') ||
          decoded.contains('%') ||
          _controlCharacters.hasMatch(decoded)) {
        return false;
      }

      decodedSegments.add(decoded);
    }

    return decodedSegments[0] == 'media' &&
        decodedSegments[1] == 'profile_images';
  }

  String _imageExtension(String fileName) {
    if (_controlCharacters.hasMatch(fileName)) {
      throw _invalidImage('Please choose a JPG, PNG, or WebP image.');
    }

    final name = fileName.trim();
    final separator = name.lastIndexOf('.');

    if (separator < 0 || separator == name.length - 1) {
      throw _invalidImage('Please choose a JPG, PNG, or WebP image.');
    }

    final extension = name.substring(separator + 1).toLowerCase();

    if (!const {'jpg', 'jpeg', 'png', 'webp'}.contains(extension)) {
      throw _invalidImage('Please choose a JPG, PNG, or WebP image.');
    }

    return extension;
  }

  UserModel _parseUpdatedUser(
    Response<dynamic> response, {
    required bool expectImage,
  }) {
    if (response.statusCode != 200) {
      throw _unexpectedResponse(response.statusCode);
    }

    final body = response.data;

    if (body is! Map || body['user'] is! Map) {
      throw _unexpectedResponse(response.statusCode);
    }

    final userData = body['user'] as Map;
    final id = userData['id'];

    if (id is! int || id <= 0) {
      throw _unexpectedResponse(response.statusCode);
    }

    for (final field in ['username', 'email', 'role', 'phone_number']) {
      if (userData[field] is! String) {
        throw _unexpectedResponse(response.statusCode);
      }
    }

    if (userData['is_email_verified'] is! bool ||
        !userData.containsKey('profile_image')) {
      throw _unexpectedResponse(response.statusCode);
    }

    final image = userData['profile_image'];

    if (image != null && image is! String) {
      throw _unexpectedResponse(response.statusCode);
    }

    if (expectImage) {
      if (image is! String || image.trim().isEmpty) {
        throw _unexpectedResponse(response.statusCode);
      }
    } else if (image != null) {
      throw _unexpectedResponse(response.statusCode);
    }

    // Copy only the verified response fields expected by UserModel.
    // Do not retain backend messages, extra fields, or raw responses.
    return UserModel.fromJson({
      'id': id,
      'username': userData['username'],
      'email': userData['email'],
      'role': userData['role'],
      'phone_number': userData['phone_number'],
      'is_email_verified': userData['is_email_verified'],
      'profile_image': image,
    });
  }

  ApiException _invalidImage(String message) {
    return ApiException(
      message,
      fieldErrors: {
        'profile_image': [message],
      },
    );
  }

  ApiException _unexpectedResponse(int? statusCode) {
    return ApiException(
      'The server could not confirm the profile image change. '
      'The change may already have been saved. '
      'Please refresh your profile before trying again.',
      statusCode: statusCode,
    );
  }
}
