import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show debugPrint, kDebugMode;

/// A place name/landmark suggestion. The driver still reviews the map pin.
class RoadAssistPlace {
  const RoadAssistPlace({
    required this.label,
    required this.latitude,
    required this.longitude,
  });

  final String label;
  final double latitude;
  final double longitude;
}

/// Injectable HTTP boundary so tests never contact a public geocoder.
typedef PlaceSearchFetch = Future<Object?> Function(Uri url);

/// Low-volume, debounced place suggestions for the university prototype.
/// The free Photon public instance is NOT a production availability guarantee.
/// No GPS coordinates or user credentials are sent to the search service.
class MapPlaceSearchService {
  MapPlaceSearchService({PlaceSearchFetch? fetch})
    : _fetch = fetch ?? _fetchPhoton;

  final PlaceSearchFetch _fetch;
  DateTime? _lastRequest;

  // Temporary debug comparison only; independent of normal search state.
  bool _debugComparisonRunning = false;

  static final Dio _http = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 20),
      receiveTimeout: const Duration(seconds: 20),
      sendTimeout: const Duration(seconds: 8),
    ),
  );

  static Future<Object?> _fetchPhoton(Uri url) async {
    final response = await _http.getUri<dynamic>(
      url,
      options: Options(
        headers: const {
          'User-Agent':
              'RoadAssist-UniversityPrototype/1.0 (manual place search)',
          'Accept': 'application/json',
        },
      ),
    );
    return response.data;
  }

  /// Search calls are initiated by the picker's debounced text changes.
  /// A separate UI rate window limits repeated requests; the demo server still has a
  /// global fair-use policy and must not be used as a production dependency.
  Future<List<RoadAssistPlace>> search(String query) async {
    final cleaned = query.trim();
    if (cleaned.length < 3 || cleaned.length > 120) {
      throw const FormatException('Enter 3–120 characters to search.');
    }

    final now = DateTime.now();
    final previous = _lastRequest;
    if (previous != null &&
        now.difference(previous) < const Duration(milliseconds: 1200)) {
      throw const FormatException(
        'Please wait a moment before searching again.',
      );
    }
    _lastRequest = now;

    final url = Uri.https('photon.komoot.io', '/api', {
      'q': cleaned,
      'limit': '5',
      'lang': 'en',
      'countrycode': 'LK',
    });
    final raw = await _fetch(url);
    if (raw is! Map) {
      throw const FormatException('Place search response was invalid.');
    }
    final features = raw['features'];
    if (features is! List) {
      throw const FormatException('Place search results were invalid.');
    }

    final results = <RoadAssistPlace>[];
    for (final feature in features.take(5)) {
      if (feature is! Map) continue;
      final geometry = feature['geometry'];
      final properties = feature['properties'];
      if (geometry is! Map || properties is! Map) continue;

      // Accept only Sri Lankan search results.
      // Prefer the official country code when available.
      final countryCode = properties['countrycode'];
      final country = properties['country'];

      if (countryCode is String && countryCode.trim().isNotEmpty) {
        if (countryCode.trim().toUpperCase() != 'LK') {
          continue;
        }
      } else if (country is! String ||
          country.trim().toLowerCase() != 'sri lanka') {
        continue;
      }

      final coordinates = geometry['coordinates'];
      if (coordinates is! List || coordinates.length < 2) continue;
      final longitude = _number(coordinates[0]); // GeoJSON: lon, lat
      final latitude = _number(coordinates[1]);
      if (latitude == null ||
          longitude == null ||
          !latitude.isFinite ||
          !longitude.isFinite ||
          latitude < -90 ||
          latitude > 90 ||
          longitude < -180 ||
          longitude > 180) {
        continue;
      }

      final pieces = <String>[];
      for (final field in [
        'name',
        'street',
        'city',
        'district',
        'state',
        'country',
      ]) {
        final part = properties[field];
        if (part is String &&
            part.trim().isNotEmpty &&
            !pieces.contains(part.trim())) {
          pieces.add(part.trim());
        }
      }
      if (pieces.isEmpty) continue;
      results.add(
        RoadAssistPlace(
          label: pieces.join(', '),
          latitude: latitude,
          longitude: longitude,
        ),
      );
    }
    return results;
  }

  /// Temporary, manually triggered comparison of Photon endpoints.
  /// Never uses driver-entered search text or location coordinates.
  Future<void> debugCompareHttps({
    HttpClientAdapter Function()? adapterFactory,
    CancelToken? cancelToken,
    bool Function()? shouldContinue,
  }) async {
    if (!kDebugMode ||
        _debugComparisonRunning ||
        cancelToken?.isCancelled == true ||
        !(shouldContinue?.call() ?? true)) {
      return;
    }

    _debugComparisonRunning = true;

    final targets = <String, Uri>{
      'photon_status': Uri.https('photon.komoot.io', '/status'),
      'photon_search': Uri.https('photon.komoot.io', '/api', {
        'q': 'Colombo',
        'limit': '5',
        'lang': 'en',
        'countrycode': 'LK',
      }),
    };

    try {
      for (final target in targets.entries) {
        if (cancelToken?.isCancelled == true ||
            !(shouldContinue?.call() ?? true)) {
          break;
        }

        final watch = Stopwatch()..start();

        // A separate native HTTP client for each endpoint.
        final client = Dio(
          BaseOptions(
            connectTimeout: const Duration(seconds: 20),
            receiveTimeout: const Duration(seconds: 20),
            sendTimeout: const Duration(seconds: 8),
            headers: const {
              'User-Agent':
                  'RoadAssist-UniversityPrototype/1.0 (manual place search)',
              'Accept': 'application/json',
            },
          ),
        );

        void report({
          required String outcome,
          int? status,
          String kind = 'none',
          String cause = 'none',
        }) {
          debugPrint(
            'RoadAssist HTTPS comparison: '
            'target=${target.key}; outcome=$outcome; '
            'http=${status ?? 'none'}; kind=$kind; cause=$cause; '
            'elapsedMs=${watch.elapsedMilliseconds}',
          );
        }

        try {
          if (adapterFactory != null) {
            client.httpClientAdapter = adapterFactory();
          }

          final response = await client.getUri<dynamic>(
            target.value,
            cancelToken: cancelToken,
            options: Options(
              responseType: ResponseType.bytes,
              followRedirects: false,
              receiveDataWhenStatusError: false,
            ),
          );

          report(outcome: 'success', status: response.statusCode);
        } on DioException catch (error) {
          report(
            outcome: 'failure',
            status: error.response?.statusCode,
            kind: 'dio.${error.type.name}',
            cause: error.error?.runtimeType.toString() ?? 'none',
          );
        } catch (error) {
          report(
            outcome: 'failure',
            kind: 'nonDio',
            cause: error.runtimeType.toString(),
          );
        } finally {
          watch.stop();
          client.close(force: true);
        }
      }
    } finally {
      _debugComparisonRunning = false;
    }
  }

  static double? _number(Object? value) {
    if (value is num) return value.toDouble();
    if (value is String) return double.tryParse(value);
    return null;
  }
}
