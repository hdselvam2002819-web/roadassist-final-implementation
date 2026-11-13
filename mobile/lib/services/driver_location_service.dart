import 'dart:async';

import 'package:geolocator/geolocator.dart';

/// A single foreground location reading, not a continuous tracking stream.
/// No location is fetched when this service is constructed.
enum DriverLocationStatus {
  found,
  locationServicesOff,
  permissionDenied,
  permissionDeniedForever,
  timedOut,
  invalidReading,
  staleReading,
  unavailable,
  alreadyDetecting,
}

enum DriverLocationPrecision { precise, approximate, unknown }

class DriverLocationReading {
  const DriverLocationReading({
    required this.latitude,
    required this.longitude,
    required this.accuracyMeters,
    required this.recordedAt,
  });

  final double latitude;
  final double longitude;
  final double accuracyMeters;
  final DateTime recordedAt;
}

class DriverLocationFix {
  const DriverLocationFix({
    required this.latitude,
    required this.longitude,
    required this.accuracyMeters,
    required this.recordedAt,
    required this.precision,
  });

  final double latitude;
  final double longitude;
  final double accuracyMeters;
  final DateTime recordedAt;
  final DriverLocationPrecision precision;

  /// A driver always confirms the pin, especially for a coarse reading.
  bool get needsExtraReview =>
      precision != DriverLocationPrecision.precise || accuracyMeters > 100;
}

class DriverLocationResult {
  const DriverLocationResult(this.status, {this.fix});

  final DriverLocationStatus status;
  final DriverLocationFix? fix;
}

/// Injectable boundary: tests never call native Android location APIs.
abstract class DriverLocationGateway {
  Future<bool> servicesEnabled();
  Future<LocationPermission> checkPermission();
  Future<LocationPermission> requestPermission();
  Future<DriverLocationReading> readCurrentLocation();
  Future<LocationAccuracyStatus> readAccuracyStatus();
}

class GeolocatorDriverLocationGateway implements DriverLocationGateway {
  const GeolocatorDriverLocationGateway();

  @override
  Future<bool> servicesEnabled() => Geolocator.isLocationServiceEnabled();

  @override
  Future<LocationPermission> checkPermission() => Geolocator.checkPermission();

  @override
  Future<LocationPermission> requestPermission() =>
      Geolocator.requestPermission();

  @override
  Future<DriverLocationReading> readCurrentLocation() async {
    final position = await Geolocator.getCurrentPosition(
      locationSettings: const LocationSettings(
        accuracy: LocationAccuracy.high,
        timeLimit: Duration(seconds: 20),
      ),
    );
    return DriverLocationReading(
      latitude: position.latitude,
      longitude: position.longitude,
      accuracyMeters: position.accuracy,
      recordedAt: position.timestamp,
    );
  }

  @override
  Future<LocationAccuracyStatus> readAccuracyStatus() =>
      Geolocator.getLocationAccuracy();
}

class DriverLocationService {
  DriverLocationService({
    DriverLocationGateway? gateway,
    DateTime Function()? clock,
  }) : _gateway = gateway ?? const GeolocatorDriverLocationGateway(),
       _clock = clock ?? DateTime.now;

  final DriverLocationGateway _gateway;
  final DateTime Function() _clock;
  bool _detecting = false;

  /// Call only from a foreground user action on the assistance screen.
  /// The calling widget must re-check its account scope AFTER awaiting.
  /// This service intentionally caches no coordinates and sends no requests.
  Future<DriverLocationResult> detectAfterUserAction() async {
    if (_detecting) {
      return const DriverLocationResult(DriverLocationStatus.alreadyDetecting);
    }
    _detecting = true;

    try {
      if (!await _gateway.servicesEnabled()) {
        return const DriverLocationResult(
          DriverLocationStatus.locationServicesOff,
        );
      }

      var permission = await _gateway.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await _gateway.requestPermission();
      }

      if (permission == LocationPermission.deniedForever) {
        return const DriverLocationResult(
          DriverLocationStatus.permissionDeniedForever,
        );
      }
      if (permission == LocationPermission.denied) {
        return const DriverLocationResult(
          DriverLocationStatus.permissionDenied,
        );
      }
      if (permission != LocationPermission.always &&
          permission != LocationPermission.whileInUse) {
        return const DriverLocationResult(DriverLocationStatus.unavailable);
      }

      final reading = await _gateway.readCurrentLocation();
      if (!reading.latitude.isFinite ||
          reading.latitude < -90 ||
          reading.latitude > 90 ||
          !reading.longitude.isFinite ||
          reading.longitude < -180 ||
          reading.longitude > 180 ||
          !reading.accuracyMeters.isFinite ||
          reading.accuracyMeters < 0) {
        return const DriverLocationResult(DriverLocationStatus.invalidReading);
      }

      final age = _clock().toUtc().difference(reading.recordedAt.toUtc());
      if (age > const Duration(minutes: 2) ||
          age < const Duration(minutes: -1)) {
        return const DriverLocationResult(DriverLocationStatus.staleReading);
      }

      // Accuracy-status lookup is supplementary. A plugin error here must not
      // discard an otherwise valid position; mark precision unknown instead.
      var precision = DriverLocationPrecision.unknown;
      try {
        final status = await _gateway.readAccuracyStatus();
        precision = switch (status) {
          LocationAccuracyStatus.precise => DriverLocationPrecision.precise,
          LocationAccuracyStatus.reduced => DriverLocationPrecision.approximate,
          LocationAccuracyStatus.unknown => DriverLocationPrecision.unknown,
        };
      } catch (_) {
        // Accuracy lookup is supplementary. Even an unexpected
        // platform error must not discard a valid GPS position.
        // Keep precision unknown and require driver review.
      }

      return DriverLocationResult(
        DriverLocationStatus.found,
        fix: DriverLocationFix(
          latitude: reading.latitude,
          longitude: reading.longitude,
          accuracyMeters: reading.accuracyMeters,
          recordedAt: reading.recordedAt,
          precision: precision,
        ),
      );
    } on TimeoutException {
      return const DriverLocationResult(DriverLocationStatus.timedOut);
    } on LocationServiceDisabledException {
      return const DriverLocationResult(
        DriverLocationStatus.locationServicesOff,
      );
    } on PermissionDeniedException {
      return const DriverLocationResult(DriverLocationStatus.permissionDenied);
    } catch (_) {
      // Unexpected platform failures must not crash the location flow.
      // Do not expose raw errors, credentials, or location details.
      // The driver can still choose a location manually.
      return const DriverLocationResult(DriverLocationStatus.unavailable);
    } finally {
      _detecting = false;
    }
  }
}
