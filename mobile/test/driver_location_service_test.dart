import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:roadassist_mobile/services/driver_location_service.dart';

final _now = DateTime.utc(2026, 11, 11, 12);

DriverLocationReading _reading({
  double latitude = 6.914,
  double longitude = 79.965,
  double accuracyMeters = 12,
  DateTime? recordedAt,
}) => DriverLocationReading(
  latitude: latitude,
  longitude: longitude,
  accuracyMeters: accuracyMeters,
  recordedAt: recordedAt ?? _now,
);

class _FakeGateway implements DriverLocationGateway {
  bool enabled = true;
  LocationPermission permission = LocationPermission.whileInUse;
  LocationPermission requestedPermission = LocationPermission.whileInUse;
  LocationAccuracyStatus precision = LocationAccuracyStatus.precise;
  DriverLocationReading reading = _reading();
  Future<DriverLocationReading> Function()? onRead;
  bool throwOnPrecision = false;
  int checkCalls = 0;
  int permissionRequests = 0;
  int readCalls = 0;
  int precisionCalls = 0;

  @override
  Future<bool> servicesEnabled() async => enabled;

  @override
  Future<LocationPermission> checkPermission() async {
    checkCalls++;
    return permission;
  }

  @override
  Future<LocationPermission> requestPermission() async {
    permissionRequests++;
    return requestedPermission;
  }

  @override
  Future<DriverLocationReading> readCurrentLocation() {
    readCalls++;
    return onRead?.call() ?? Future.value(reading);
  }

  @override
  Future<LocationAccuracyStatus> readAccuracyStatus() async {
    precisionCalls++;
    if (throwOnPrecision) throw StateError('Not available');
    return precision;
  }
}

DriverLocationService _service(_FakeGateway gateway) =>
    DriverLocationService(gateway: gateway, clock: () => _now);

void main() {
  test('constructing service never calls native location APIs', () {
    final gateway = _FakeGateway();
    _service(gateway);
    expect(gateway.checkCalls, 0);
    expect(gateway.readCalls, 0);
  });

  test(
    'fresh precise reading is returned with accuracy and timestamp',
    () async {
      final gateway = _FakeGateway();
      final result = await _service(gateway).detectAfterUserAction();
      expect(result.status, DriverLocationStatus.found);
      expect(result.fix?.latitude, 6.914);
      expect(result.fix?.longitude, 79.965);
      expect(result.fix?.accuracyMeters, 12);
      expect(result.fix?.recordedAt, _now);
      expect(result.fix?.precision, DriverLocationPrecision.precise);
      expect(result.fix?.needsExtraReview, isFalse);
      expect(gateway.permissionRequests, 0);
      expect(gateway.readCalls, 1);
    },
  );

  test(
    'approximate permission still returns a pin with review warning',
    () async {
      final gateway = _FakeGateway()
        ..precision = LocationAccuracyStatus.reduced
        ..reading = _reading(accuracyMeters: 600);
      final result = await _service(gateway).detectAfterUserAction();
      expect(result.status, DriverLocationStatus.found);
      expect(result.fix?.precision, DriverLocationPrecision.approximate);
      expect(result.fix?.needsExtraReview, isTrue);
    },
  );

  test('inaccurate precise reading also requires extra review', () async {
    final gateway = _FakeGateway()..reading = _reading(accuracyMeters: 140);
    final result = await _service(gateway).detectAfterUserAction();
    expect(result.fix?.needsExtraReview, isTrue);
  });

  test(
    'disabled location services never request permission or position',
    () async {
      final gateway = _FakeGateway()..enabled = false;
      final result = await _service(gateway).detectAfterUserAction();
      expect(result.status, DriverLocationStatus.locationServicesOff);
      expect(result.fix, isNull);
      expect(gateway.permissionRequests, 0);
      expect(gateway.readCalls, 0);
    },
  );

  test('permission denied requests once then stops if still denied', () async {
    final gateway = _FakeGateway()
      ..permission = LocationPermission.denied
      ..requestedPermission = LocationPermission.denied;
    final result = await _service(gateway).detectAfterUserAction();
    expect(result.status, DriverLocationStatus.permissionDenied);
    expect(gateway.permissionRequests, 1);
    expect(gateway.readCalls, 0);
  });

  test('permission request can grant foreground access', () async {
    final gateway = _FakeGateway()..permission = LocationPermission.denied;
    final result = await _service(gateway).detectAfterUserAction();
    expect(result.status, DriverLocationStatus.found);
    expect(gateway.permissionRequests, 1);
    expect(gateway.readCalls, 1);
  });

  test('permanently denied permission does not open prompt again', () async {
    final gateway = _FakeGateway()
      ..permission = LocationPermission.deniedForever;
    final result = await _service(gateway).detectAfterUserAction();
    expect(result.status, DriverLocationStatus.permissionDeniedForever);
    expect(gateway.permissionRequests, 0);
    expect(gateway.readCalls, 0);
  });

  test(
    'permanently denied result from prompt is reported separately',
    () async {
      final gateway = _FakeGateway()
        ..permission = LocationPermission.denied
        ..requestedPermission = LocationPermission.deniedForever;
      final result = await _service(gateway).detectAfterUserAction();
      expect(result.status, DriverLocationStatus.permissionDeniedForever);
      expect(gateway.permissionRequests, 1);
      expect(gateway.readCalls, 0);
    },
  );

  test(
    'timeout produces no coordinate and allows a later fresh attempt',
    () async {
      final gateway = _FakeGateway()
        ..onRead = () async => throw TimeoutException('GPS timeout');
      final service = _service(gateway);
      expect(
        (await service.detectAfterUserAction()).status,
        DriverLocationStatus.timedOut,
      );
      gateway.onRead = null;
      expect(
        (await service.detectAfterUserAction()).status,
        DriverLocationStatus.found,
      );
      expect(gateway.readCalls, 2);
    },
  );

  test('native location-off error is mapped to a safe status', () async {
    final gateway = _FakeGateway()
      ..onRead = () async => throw const LocationServiceDisabledException();
    final result = await _service(gateway).detectAfterUserAction();
    expect(result.status, DriverLocationStatus.locationServicesOff);
    expect(result.fix, isNull);
  });

  test(
    'native permission error is mapped without exposing exception',
    () async {
      final gateway = _FakeGateway()
        ..onRead = () async => throw const PermissionDeniedException('denied');
      final result = await _service(gateway).detectAfterUserAction();
      expect(result.status, DriverLocationStatus.permissionDenied);
      expect(result.fix, isNull);
    },
  );

  test('unexpected platform error keeps manual fallback possible', () async {
    final gateway = _FakeGateway()
      ..onRead = () async => throw StateError('sensitive platform details');
    final result = await _service(gateway).detectAfterUserAction();
    expect(result.status, DriverLocationStatus.unavailable);
    expect(result.fix, isNull);
  });

  test('invalid coordinates cannot become a confirmed location', () async {
    final gateway = _FakeGateway()..reading = _reading(latitude: 91);
    final result = await _service(gateway).detectAfterUserAction();
    expect(result.status, DriverLocationStatus.invalidReading);
    expect(result.fix, isNull);
    expect(gateway.precisionCalls, 0);
  });

  test('invalid accuracy is rejected', () async {
    final gateway = _FakeGateway()
      ..reading = _reading(accuracyMeters: double.nan);
    final result = await _service(gateway).detectAfterUserAction();
    expect(result.status, DriverLocationStatus.invalidReading);
    expect(result.fix, isNull);
  });

  test('stale readings are never presented as current', () async {
    final gateway = _FakeGateway()
      ..reading = _reading(
        recordedAt: _now.subtract(const Duration(minutes: 9)),
      );
    final result = await _service(gateway).detectAfterUserAction();
    expect(result.status, DriverLocationStatus.staleReading);
    expect(result.fix, isNull);
  });

  test(
    'precision lookup failure retains valid coordinates but warns',
    () async {
      final gateway = _FakeGateway()..throwOnPrecision = true;
      final result = await _service(gateway).detectAfterUserAction();
      expect(result.status, DriverLocationStatus.found);
      expect(result.fix?.precision, DriverLocationPrecision.unknown);
      expect(result.fix?.needsExtraReview, isTrue);
    },
  );

  test(
    'concurrent detection returns busy and only one reading is made',
    () async {
      final gateway = _FakeGateway();
      final release = Completer<DriverLocationReading>();
      gateway.onRead = () => release.future;
      final service = _service(gateway);
      final first = service.detectAfterUserAction();

      // Let permission checks advance to the pending location reading.
      for (var i = 0; i < 8 && gateway.readCalls == 0; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(gateway.readCalls, 1);
      final second = await service.detectAfterUserAction();
      expect(second.status, DriverLocationStatus.alreadyDetecting);
      release.complete(_reading());
      expect((await first).status, DriverLocationStatus.found);
      expect(gateway.readCalls, 1);
    },
  );
}
