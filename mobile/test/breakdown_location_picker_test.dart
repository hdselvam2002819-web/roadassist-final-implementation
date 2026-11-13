import 'dart:async';

import 'package:flutter/foundation.dart' as foundation;
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:roadassist_mobile/screens/driver/breakdown_location_picker.dart';
import 'package:roadassist_mobile/services/driver_location_service.dart';

final _now = DateTime.utc(2026, 11, 11, 0, 0);

class _Gateway implements DriverLocationGateway {
  bool enabled = true;
  LocationPermission permission = LocationPermission.whileInUse;
  LocationAccuracyStatus precision = LocationAccuracyStatus.precise;
  int reads = 0;
  int permissionRequests = 0;
  Future<DriverLocationReading>? readingFuture;
  bool throwTimeoutOnRead = false;
  DriverLocationReading reading = DriverLocationReading(
    latitude: 6.915,
    longitude: 79.97,
    accuracyMeters: 12,
    recordedAt: _now,
  );

  @override
  Future<bool> servicesEnabled() async => enabled;

  @override
  Future<LocationPermission> checkPermission() async => permission;

  @override
  Future<LocationPermission> requestPermission() async {
    permissionRequests++;
    return permission;
  }

  @override
  Future<DriverLocationReading> readCurrentLocation() {
    reads++;
    if (throwTimeoutOnRead) {
      return Future<DriverLocationReading>.error(
        TimeoutException('test timeout'),
      );
    }
    return readingFuture ?? Future.value(reading);
  }

  @override
  Future<LocationAccuracyStatus> readAccuracyStatus() async => precision;
}

class _MemoryTileProvider extends TileProvider {
  final image = MemoryImage(TileProvider.transparentImage);
  int imageCalls = 0;
  int disposeCalls = 0;

  @override
  ImageProvider<Object> getImage(
    TileCoordinates coordinates,
    TileLayer options,
  ) {
    if (disposeCalls != 0) {
      throw StateError('A disposed test tile provider was reused.');
    }
    imageCalls++;
    return image;
  }

  @override
  void dispose() {
    disposeCalls++;
    super.dispose();
  }
}

Future<void> _mount(
  WidgetTester tester, {
  required _Gateway gateway,
  required void Function(BreakdownLocationSelection) onConfirmed,
  bool Function()? isCurrent,
  TileProvider? tileProvider,
  BreakdownLocationSelection? initialSelection,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: BreakdownLocationPicker(
              locationService: DriverLocationService(
                gateway: gateway,
                clock: () => _now,
              ),
              isSessionCurrent: isCurrent ?? () => true,
              onConfirmed: onConfirmed,
              initialSelection: initialSelection,
              tileProviderOverride: tileProvider,
              // Existing tests keep inert tiles. New tests use an in-memory
              // provider through the actual configured TileLayer.
              tileLayerOverride: tileProvider == null
                  ? const ColoredBox(color: Color(0xFFEEEEEE))
                  : null,
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _tap(WidgetTester tester, String key) async {
  final finder = find.byKey(Key(key));
  await tester.ensureVisible(finder);
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Future<void> _tapMap(WidgetTester tester) async {
  final map = find.byKey(const Key('breakdown_location_map'));

  await tester.ensureVisible(map);

  // Simulate a user's tap away from the map centre.
  await tester.tapAt(tester.getCenter(map) + const Offset(65, 30));

  // flutter_map may delay a single-tap callback while checking
  // whether the user intends to double-tap to zoom.
  // Advance the widget-test clock so the callback can finish
  // before the test checks the resulting location selection.
  await tester.pump(const Duration(milliseconds: 350));

  await tester.pumpAndSettle();
}

void main() {
  testWidgets('Configured tile layer survives GPS rebuilds and zoom changes', (
    tester,
  ) async {
    final gateway = _Gateway();
    final reading = Completer<DriverLocationReading>();
    gateway.readingFuture = reading.future;
    addTearDown(() {
      if (!reading.isCompleted) {
        reading.complete(gateway.reading);
      }
    });

    final provider = _MemoryTileProvider();
    final selected = <BreakdownLocationSelection>[];

    await _mount(
      tester,
      gateway: gateway,
      tileProvider: provider,
      onConfirmed: selected.add,
    );

    final mapFinder = find.byKey(const Key('breakdown_location_map'));
    final layerFinder = find.byType(TileLayer);
    final pickerFinder = find.byType(BreakdownLocationPicker);

    final originalPickerState = tester.state(pickerFinder);
    final originalMapElement = tester.element(mapFinder);
    final originalMapState = tester.state(mapFinder);
    final originalLayerElement = tester.element(layerFinder);
    final originalLayerState = tester.state(layerFinder);
    final originalLayer = tester.widget<TileLayer>(layerFinder);

    final map = tester.widget<FlutterMap>(mapFinder);
    final controller = map.mapController!;

    void expectOriginalMountedMap() {
      expect(tester.state(pickerFinder), same(originalPickerState));
      expect(tester.element(mapFinder), same(originalMapElement));
      expect(tester.state(mapFinder), same(originalMapState));
      expect(tester.element(layerFinder), same(originalLayerElement));
      expect(tester.state(layerFinder), same(originalLayerState));
      expect(tester.widget<TileLayer>(layerFinder), same(originalLayer));
      expect(originalMapState.mounted, isTrue);
      expect(originalLayerState.mounted, isTrue);
      expect(provider.disposeCalls, 0);
    }

    expect(find.byKey(const Key('breakdown_map_surface')), findsOneWidget);
    expect(
      originalLayer.urlTemplate,
      'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
    );
    expect(originalLayer.maxNativeZoom, 19);
    expect(originalLayer.tileDisplay, isA<InstantaneousTileDisplay>());
    expect(originalLayer.tileProvider, same(provider));
    expect(
      provider.headers['User-Agent'],
      contains('com.roadassist.roadassist_mobile'),
    );
    expect(map.options.minZoom, 2);
    expect(map.options.maxZoom, 19);
    expect(controller.camera.zoom, 12);
    expect(gateway.reads, 0);
    expectOriginalMountedMap();

    // Observe the loading transition separately from GPS completion.
    final detect = find.byKey(const Key('breakdown_detect_button'));
    await tester.ensureVisible(detect);
    await tester.tap(detect);
    await tester.pump();

    expect(gateway.reads, 1);
    expect(find.text('Detecting location…'), findsOneWidget);
    expectOriginalMountedMap();

    reading.complete(gateway.reading);
    await tester.pumpAndSettle();

    expectOriginalMountedMap();
    expect(controller.camera.zoom, 16);
    expect(controller.camera.center.latitude, closeTo(6.915, 0.000001));
    expect(controller.camera.center.longitude, closeTo(79.97, 0.000001));

    // Inserting/removing search controls must not reconstruct the map.
    // No text is entered, so no Photon search is requested.
    await _tap(tester, 'breakdown_toggle_search');
    expectOriginalMountedMap();
    await _tap(tester, 'breakdown_toggle_search');
    expectOriginalMountedMap();

    await _tap(tester, 'breakdown_zoom_in');
    await _tap(tester, 'breakdown_zoom_out');
    expect(controller.camera.zoom, 16);
    expectOriginalMountedMap();

    // Only synthetic in-memory tiles are involved.
    controller.move(controller.camera.center, 19);
    await tester.pumpAndSettle();
    await _tap(tester, 'breakdown_zoom_in');

    expect(controller.camera.zoom, 19);
    expect(selected, isEmpty);
    expectOriginalMountedMap();

    // This harness callback only records the selection; it does not navigate.
    await _tap(tester, 'breakdown_confirm_location');

    expect(selected, hasLength(1));
    expect(selected.single.source, BreakdownLocationSource.gps);
    expect(selected.single.latitude, 6.915);
    expect(selected.single.longitude, 79.97);
    expect(selected.single.accuracyMeters, 12);
    expectOriginalMountedMap();

    // Disposal is correct only when the picker subtree is actually removed.
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();

    expect(originalMapState.mounted, isFalse);
    expect(originalLayerState.mounted, isFalse);
    expect(provider.disposeCalls, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Restored named location opens at its exact center and zoom', (
    tester,
  ) async {
    final gateway = _Gateway();
    final provider = _MemoryTileProvider();
    final selected = <BreakdownLocationSelection>[];
    const restored = BreakdownLocationSelection(
      latitude: 6.915,
      longitude: 79.97,
      source: BreakdownLocationSource.map,
      placeLabel: 'Fictional selected landmark',
    );

    await _mount(
      tester,
      gateway: gateway,
      tileProvider: provider,
      initialSelection: restored,
      onConfirmed: selected.add,
    );

    final map = tester.widget<FlutterMap>(
      find.byKey(const Key('breakdown_location_map')),
    );
    final camera = map.mapController!.camera;

    expect(camera.zoom, 16);
    expect(camera.center.latitude, closeTo(restored.latitude, 0.000001));
    expect(camera.center.longitude, closeTo(restored.longitude, 0.000001));
    expect(find.text(restored.placeLabel!), findsOneWidget);
    expect(gateway.reads, 0);

    await _tap(tester, 'breakdown_confirm_location');
    expect(selected.single, same(restored));
    expect(selected.single.selectedPlaceLabel, restored.placeLabel);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Tile errors are sanitized and do not change a selected fix', (
    tester,
  ) async {
    final messages = <String>[];
    final originalDebugPrint = foundation.debugPrint;
    foundation.debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) messages.add(message);
    };

    try {
      final gateway = _Gateway();
      final provider = _MemoryTileProvider();
      final selected = <BreakdownLocationSelection>[];

      await _mount(
        tester,
        gateway: gateway,
        tileProvider: provider,
        onConfirmed: selected.add,
      );
      await _tap(tester, 'breakdown_detect_button');

      final mapFinder = find.byKey(const Key('breakdown_location_map'));
      final layerFinder = find.byType(TileLayer);
      final originalMapState = tester.state(mapFinder);
      final originalLayerState = tester.state(layerFinder);
      final layer = tester.widget<TileLayer>(layerFinder);

      expect(provider.disposeCalls, 0);
      expect(tester.binding.hasScheduledFrame, isFalse);

      final tile = TileImage(
        vsync: tester,
        coordinates: const TileCoordinates(0, 0, 16),
        imageProvider: provider.image,
        onLoadComplete: (_) {},
        onLoadError: (_, _, _) {},
        tileDisplay: const TileDisplay.instantaneous(),
        errorImage: null,
        cancelLoading: Completer<void>(),
      );
      addTearDown(tile.dispose);

      final privateUri = Uri.parse(
        'https://tiles.example.test/do-not-log-this-path',
      );

      for (final status in [503, 403, 403]) {
        layer.errorTileCallback!(
          tile,
          NetworkImageLoadException(statusCode: status, uri: privateUri),
          StackTrace.empty,
        );
      }

      // The production reporter must schedule its own visual update.
      // Do not manually call scheduleFrame() here: that would hide the defect.
      expect(
        tester.binding.hasScheduledFrame,
        isTrue,
        reason: 'An idle tile error must request a frame for its warning.',
      );

      // First frame runs the deferred callback; second renders its setState.
      await tester.pump();
      await tester.pump();

      expect(
        find.byKey(const Key('breakdown_map_tile_warning')),
        findsOneWidget,
      );
      expect(tester.state(mapFinder), same(originalMapState));
      expect(tester.state(layerFinder), same(originalLayerState));
      expect(tester.widget<TileLayer>(layerFinder), same(layer));
      expect(provider.disposeCalls, 0);

      List<String> errorMessages() => messages
          .where((message) => message.startsWith('RoadAssist OSM tile error:'))
          .toList();

      final errors = errorMessages();
      expect(errors, hasLength(2));
      expect(errors.any((message) => message.contains('http=503')), isTrue);
      expect(errors.any((message) => message.contains('http=403')), isTrue);
      expect(errors.join('\n'), isNot(contains(privateUri.toString())));
      expect(errors.join('\n'), isNot(contains('do-not-log-this-path')));

      await _tap(tester, 'breakdown_confirm_location');

      expect(selected, hasLength(1));
      expect(selected.single.source, BreakdownLocationSource.gps);
      expect(selected.single.latitude, 6.915);
      expect(selected.single.longitude, 79.97);
      expect(selected.single.accuracyMeters, 12);
      expect(gateway.reads, 1);
      expect(provider.disposeCalls, 0);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(provider.disposeCalls, 1);

      // A retained callback must be harmless after its picker is disposed.
      final errorCountBeforeLateCallback = errorMessages().length;
      layer.errorTileCallback!(
        tile,
        NetworkImageLoadException(statusCode: 500, uri: privateUri),
        StackTrace.empty,
      );
      await tester.pump();

      expect(errorMessages(), hasLength(errorCountBeforeLateCallback));
      expect(tester.takeException(), isNull);
    } finally {
      foundation.debugPrint = originalDebugPrint;
    }
  });

  testWidgets('Map attribution fits a narrow driver screen', (tester) async {
    await tester.binding.setSurfaceSize(const Size(360, 800));

    addTearDown(() async {
      await tester.binding.setSurfaceSize(null);
    });

    final gateway = _Gateway();
    final selected = <BreakdownLocationSelection>[];

    await _mount(tester, gateway: gateway, onConfirmed: selected.add);

    expect(find.byKey(const Key('breakdown_location_map')), findsOneWidget);

    expect(find.byKey(const Key('breakdown_map_attribution')), findsOneWidget);

    expect(find.textContaining('OpenStreetMap contributors'), findsOneWidget);

    expect(gateway.reads, 0);
    expect(selected, isEmpty);
  });
  testWidgets('No GPS access or selectable location on initial mount', (
    tester,
  ) async {
    final gateway = _Gateway();
    final selected = <BreakdownLocationSelection>[];
    await _mount(tester, gateway: gateway, onConfirmed: selected.add);
    expect(gateway.reads, 0);
    expect(gateway.permissionRequests, 0);
    expect(
      find.byKey(const Key('breakdown_location_unselected')),
      findsOneWidget,
    );
    expect(find.byKey(const Key('breakdown_location_pin')), findsNothing);
    expect(
      tester
          .widget<FilledButton>(
            find.byKey(const Key('breakdown_confirm_location')),
          )
          .onPressed,
      isNull,
    );
    expect(selected, isEmpty);
  });

  testWidgets(
    'Explicit GPS detection selects a fix and asks for confirmation',
    (tester) async {
      final gateway = _Gateway();
      final selected = <BreakdownLocationSelection>[];
      await _mount(tester, gateway: gateway, onConfirmed: selected.add);
      await _tap(tester, 'breakdown_detect_button');
      expect(gateway.reads, 1);
      expect(find.byKey(const Key('breakdown_location_pin')), findsOneWidget);
      expect(
        find.byKey(const Key('breakdown_location_accuracy')),
        findsOneWidget,
      );
      expect(selected, isEmpty); // No automatic confirmation or POST.
      await _tap(tester, 'breakdown_confirm_location');
      expect(selected, hasLength(1));
      expect(selected.single.source, BreakdownLocationSource.gps);
      expect(selected.single.latitude, 6.915);
      expect(selected.single.longitude, 79.97);
    },
  );

  testWidgets('Denied GPS permission allows manual map placement', (
    tester,
  ) async {
    final gateway = _Gateway()..permission = LocationPermission.deniedForever;
    final selected = <BreakdownLocationSelection>[];
    await _mount(tester, gateway: gateway, onConfirmed: selected.add);
    await _tap(tester, 'breakdown_detect_button');
    expect(gateway.reads, 0);
    expect(find.textContaining('Android Settings'), findsOneWidget);
    await _tapMap(tester);
    expect(
      find.byKey(const Key('breakdown_location_manual_notice')),
      findsOneWidget,
    );
    await _tap(tester, 'breakdown_confirm_location');
    expect(selected.single.source, BreakdownLocationSource.map);
    expect(selected.single.accuracyMeters, isNull);
    expect(selected.single.latitude.isFinite, isTrue);
    expect(selected.single.longitude.isFinite, isTrue);
  });

  testWidgets('Approximate or low-accuracy GPS is visibly marked for review', (
    tester,
  ) async {
    final gateway = _Gateway()
      ..precision = LocationAccuracyStatus.reduced
      ..reading = DriverLocationReading(
        latitude: 6.915,
        longitude: 79.97,
        accuracyMeters: 300,
        recordedAt: _now,
      );
    final selected = <BreakdownLocationSelection>[];
    await _mount(tester, gateway: gateway, onConfirmed: selected.add);
    await _tap(tester, 'breakdown_detect_button');
    expect(
      find.byKey(const Key('breakdown_location_review_warning')),
      findsOneWidget,
    );
    await _tap(tester, 'breakdown_confirm_location');
    expect(selected.single.needsExtraReview, isTrue);
  });

  testWidgets('Manual correction replaces GPS precision metadata', (
    tester,
  ) async {
    final gateway = _Gateway();
    final selected = <BreakdownLocationSelection>[];
    await _mount(tester, gateway: gateway, onConfirmed: selected.add);
    await _tap(tester, 'breakdown_detect_button');
    expect(
      find.byKey(const Key('breakdown_location_accuracy')),
      findsOneWidget,
    );
    await _tapMap(tester);
    expect(find.byKey(const Key('breakdown_location_accuracy')), findsNothing);
    expect(
      find.byKey(const Key('breakdown_location_manual_notice')),
      findsOneWidget,
    );
    await _tap(tester, 'breakdown_confirm_location');
    expect(selected.single.source, BreakdownLocationSource.map);
    expect(selected.single.precision, isNull);
  });

  testWidgets('Network/GPS timeout does not discard existing manual pin', (
    tester,
  ) async {
    final gateway = _Gateway()..throwTimeoutOnRead = true;
    final selected = <BreakdownLocationSelection>[];
    await _mount(tester, gateway: gateway, onConfirmed: selected.add);
    await _tapMap(tester);
    await _tap(tester, 'breakdown_detect_button');
    expect(find.textContaining('timed out'), findsOneWidget);
    expect(
      find.byKey(const Key('breakdown_location_manual_notice')),
      findsOneWidget,
    );
    await _tap(tester, 'breakdown_confirm_location');
    expect(selected.single.source, BreakdownLocationSource.map);
  });

  testWidgets('Obsolete session drops a late GPS result and cannot confirm', (
    tester,
  ) async {
    final gateway = _Gateway();
    final delayed = Completer<DriverLocationReading>();
    gateway.readingFuture = delayed.future;
    var current = true;
    final selected = <BreakdownLocationSelection>[];
    await _mount(
      tester,
      gateway: gateway,
      isCurrent: () => current,
      onConfirmed: selected.add,
    );
    final detect = find.byKey(const Key('breakdown_detect_button'));
    await tester.ensureVisible(detect);
    await tester.tap(detect);
    await tester.pump();
    current = false;
    delayed.complete(gateway.reading);
    await tester.pumpAndSettle();
    expect(selected, isEmpty);
    expect(find.byKey(const Key('breakdown_location_picker')), findsNothing);
  });
}
