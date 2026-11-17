import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' as foundation;
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:provider/provider.dart';
import 'package:latlong2/latlong.dart';

import '../../services/driver_location_service.dart';
import '../../services/map_place_search_service.dart';

/// Garage business pin selection. This only selects a point; it never saves to Django.
/// The fixed garage coordinates accepted by ProviderHomeScreen. Saving still
/// happens only through the existing parent-controlled authenticated PATCH.
class ProviderBusinessPin {
  const ProviderBusinessPin(
    this.latitude,
    this.longitude, {
    this.locationLabel = '',
  });
  final double latitude;
  final double longitude;
  final String locationLabel;
}

enum GarageLocationSource { gps, map }

class GarageLocationSelection {
  const GarageLocationSelection({
    required this.latitude,
    required this.longitude,
    required this.source,
    this.accuracyMeters,
    this.precision,
    this.placeLabel,
  });

  final double latitude;
  final double longitude;
  final GarageLocationSource source;
  final double? accuracyMeters;
  final DriverLocationPrecision? precision;

  /// Label returned by an explicit place search. Null for GPS and map taps.
  /// Never use this as a verified street address.
  final String? placeLabel;

  String? get selectedPlaceLabel {
    if (source != GarageLocationSource.map) {
      return null;
    }
    final label = placeLabel?.trim();
    return label == null || label.isEmpty ? null : label;
  }

  String get displayLabel =>
      selectedPlaceLabel ?? 'Coordinates: $coordinateLabel';

  String get coordinateLabel =>
      '${latitude.toStringAsFixed(6)}, '
      '${longitude.toStringAsFixed(6)}';

  bool get needsExtraReview =>
      source == GarageLocationSource.map ||
      precision != DriverLocationPrecision.precise ||
      (accuracyMeters != null && accuracyMeters! > 100);
}

/// Garage-only adaptation of the tested Driver location picker. This retains
/// Driver's tile lifecycle, map surface key, debounced/rate-limited Photon
/// suggestions, GPS verification, tile diagnostics, and explicit pin confirm.
/// The saved business address is NOT inferred or changed from Photon labels.
class ProviderBusinessLocationPicker extends StatefulWidget {
  const ProviderBusinessLocationPicker({
    required this.isSessionCurrent,
    required this.onConfirmed,
    this.initialLatitude,
    this.initialLongitude,
    this.initialLocationLabel = '',
    this.placeSearchService,
    this.locationService,
    this.tileLayerOverride,
    this.tileProviderOverride,
    this.visible = true,
    super.key,
  });

  final bool Function() isSessionCurrent;
  final ValueChanged<ProviderBusinessPin> onConfirmed;
  final double? initialLatitude;
  final double? initialLongitude;
  final String initialLocationLabel;
  final MapPlaceSearchService? placeSearchService;
  final DriverLocationService? locationService;
  final Widget? tileLayerOverride;
  final TileProvider? tileProviderOverride;
  final bool visible;

  @override
  State<ProviderBusinessLocationPicker> createState() =>
      _ProviderBusinessLocationPickerState();
}

class _ProviderBusinessLocationPickerState
    extends State<ProviderBusinessLocationPicker> {
  // Browsing starting position ONLY, not a detected user location.
  static const _initialMapCenter = LatLng(6.9271, 79.8612);
  final MapController _mapController = MapController();

  static const _tileDiagnosticsEnabled = bool.fromEnvironment(
    'ROADASSIST_TILE_DIAGNOSTICS',
  );

  final _reportedTileErrors = <String>{};

  // Lazy: inert-layer tests do not construct a native network provider.
  // The keyed map surface preserves this subtree across sibling changes.
  // TileLayer owns provider disposal when the subtree is removed.
  late final TileLayer _osmTiles = TileLayer(
    urlTemplate: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
    userAgentPackageName: 'com.roadassist.roadassist_mobile',
    maxNativeZoom: 19,
    tileProvider: widget.tileProviderOverride,
    tileDisplay: const TileDisplay.instantaneous(),
    tileBuilder: foundation.kDebugMode && _tileDiagnosticsEnabled
        ? _diagnosticTileBuilder
        : null,
    errorTileCallback: (tile, error, _) =>
        _reportTileError(error, zoom: tile.coordinates.z),
  );

  GarageLocationSelection? _selection;
  DriverLocationStatus? _lastStatus;
  bool _detecting = false;
  bool _mapReady = false;
  bool _tileLoadFailed = false;
  final TextEditingController _searchInput = TextEditingController();
  final TextEditingController _locationLabelInput = TextEditingController();
  late final MapPlaceSearchService _searchService;
  bool _searchOpen = false;
  bool _searching = false;
  bool _rateWindowActive = false;
  bool _pendingSearch = false;
  int _searchRevision = 0;
  Timer? _searchDebounce;
  Timer? _rateWindowTimer;
  String? _searchNotice;
  List<RoadAssistPlace> _searchResults = const [];

  bool get _current => mounted && widget.visible && widget.isSessionCurrent();

  @override
  void initState() {
    super.initState();
    _locationLabelInput.text = widget.initialLocationLabel.trim();
    final lat = widget.initialLatitude;
    final lng = widget.initialLongitude;
    if (lat != null &&
        lng != null &&
        lat.isFinite &&
        lng.isFinite &&
        lat >= -90 &&
        lat <= 90 &&
        lng >= -180 &&
        lng <= 180) {
      _selection = GarageLocationSelection(
        latitude: lat,
        longitude: lng,
        source: GarageLocationSource.map,
        placeLabel: widget.initialLocationLabel.trim().isEmpty
            ? null
            : widget.initialLocationLabel.trim(),
      );
    }
    _searchService = widget.placeSearchService ?? MapPlaceSearchService();
  }

  void _selectManual(LatLng point, {String? placeLabel}) {
    if (!_current || _detecting) return;
    if (!point.latitude.isFinite ||
        point.latitude < -90 ||
        point.latitude > 90 ||
        !point.longitude.isFinite ||
        point.longitude < -180 ||
        point.longitude > 180) {
      return;
    }
    // A moved pin must never retain a landmark belonging to the old point.
    final label = placeLabel?.trim() ?? '';
    _locationLabelInput.text = label.length > 200
        ? label.substring(0, 200)
        : label;
    setState(() {
      _selection = GarageLocationSelection(
        latitude: point.latitude,
        longitude: point.longitude,
        source: GarageLocationSource.map,
        placeLabel: _locationLabelInput.text.isEmpty
            ? null
            : _locationLabelInput.text,
      );
      _lastStatus = null;
      _searchResults = const [];
    });
    _invalidateSearch();
  }

  void _invalidateSearch() {
    _searchRevision++;
    _searchDebounce?.cancel();
    _pendingSearch = false;
  }

  void _onSearchChanged(String text) {
    _invalidateSearch();
    setState(() {
      _searchResults = const [];
      _searchNotice = null;
    });
    if (!_current || !_searchOpen || text.trim().length < 3) return;

    final revision = _searchRevision;
    _searchDebounce = Timer(const Duration(milliseconds: 650), () {
      unawaited(_loadSuggestions(revision));
    });
  }

  void _maybeContinueSearch() {
    if (!_pendingSearch ||
        _searching ||
        _rateWindowActive ||
        !_current ||
        !_searchOpen ||
        _searchInput.text.trim().length < 3) {
      return;
    }
    _pendingSearch = false;
    final revision = _searchRevision;
    _searchDebounce?.cancel();
    _searchDebounce = Timer(Duration.zero, () {
      unawaited(_loadSuggestions(revision));
    });
  }

  Future<void> _loadSuggestions(int revision) async {
    if (!_current ||
        !_searchOpen ||
        _detecting ||
        revision != _searchRevision) {
      return;
    }
    final query = _searchInput.text.trim();
    if (query.length < 3 || query.length > 120) return;

    // Only one search at a time and at least 1.4s between HTTP starts.
    // A newer typed query is queued instead of starting another request.
    if (_searching || _rateWindowActive) {
      _pendingSearch = true;
      return;
    }
    _rateWindowActive = true;
    _rateWindowTimer?.cancel();
    _rateWindowTimer = Timer(const Duration(milliseconds: 1400), () {
      _rateWindowActive = false;
      _maybeContinueSearch();
    });
    setState(() {
      _searching = true;
      _searchNotice = null;
      _searchResults = const [];
    });

    final searchWatch = Stopwatch()..start();
    try {
      final results = await _searchService.search(query);
      if (!_current ||
          !_searchOpen ||
          revision != _searchRevision ||
          _searchInput.text.trim() != query) {
        return;
      }
      setState(() {
        _searchResults = results;
        _searchNotice = results.isEmpty
            ? 'No matches found. Try a nearby landmark or use the map.'
            : null;
      });
    } catch (error) {
      if (!_current || !_searchOpen || revision != _searchRevision) return;

      _reportSearchFailure(error, searchWatch.elapsedMilliseconds);

      setState(() {
        _searchNotice =
            'Search is unavailable. Detect GPS or tap the map instead.';
      });
    } finally {
      searchWatch.stop();
      if (mounted) {
        setState(() => _searching = false);
        _maybeContinueSearch();
      }
    }
  }

  void _reportSearchFailure(Object error, int elapsedMilliseconds) {
    assert(() {
      var kind = error.runtimeType.toString();
      var httpStatus = 'none';
      var causeType = 'none';

      if (error is DioException) {
        kind = 'dio.${error.type.name}';

        final status = error.response?.statusCode;
        if (status != null) {
          httpStatus = status.toString();
        }

        final cause = error.error;
        if (cause != null) {
          causeType = cause.runtimeType.toString();
        }
      }

      debugPrint(
        'RoadAssist Photon search failure: '
        'kind=$kind; http=$httpStatus; cause=$causeType; '
        'elapsedMs=$elapsedMilliseconds',
      );
      return true;
    }());
  }

  void _reportTileError(Object error, {required int zoom}) {
    if (!mounted) return;

    final status = error is NetworkImageLoadException ? error.statusCode : null;
    final kind = status == null ? error.runtimeType.toString() : 'http';
    final signature = '$zoom:$kind:${status ?? 'none'}';

    assert(() {
      // Bounded and deduplicated. Never print URLs, x/y coordinates,
      // response bodies, headers, exception messages, or stack traces.
      if (_reportedTileErrors.length < 8 &&
          _reportedTileErrors.add(signature)) {
        foundation.debugPrint(
          'RoadAssist OSM tile error: '
          'z=$zoom; kind=$kind; http=${status ?? 'none'}',
        );
      }
      return true;
    }());

    if (_tileLoadFailed) return;
    _tileLoadFailed = true;

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) setState(() {});
    });

    // Registering a post-frame callback does not itself request a frame.
    // Ensure idle/asynchronous errors can display the warning without a
    // subsequent user gesture. During a frame, the callback runs normally.
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  Widget _diagnosticTileBuilder(
    BuildContext context,
    Widget tileWidget,
    TileImage tile,
  ) {
    final image = tile.imageInfo?.image;
    final width = image?.width;
    final height = image?.height;

    final String state;
    if (tile.loadError) {
      state = 'error';
    } else if (image == null) {
      state = tile.loadStarted == null ? 'not-started' : 'pending';
    } else if (width == 1 && height == 1) {
      state = 'tiny-image';
    } else {
      state = 'decoded';
    }

    final label =
        'z=${tile.coordinates.z} $state\n'
        'image=${width ?? 0}x${height ?? 0} '
        'ready=${tile.readyToDisplay} '
        'opacity=${tile.opacity.toStringAsFixed(1)}';

    return Stack(
      fit: StackFit.expand,
      children: [
        tileWidget,
        Positioned(
          top: 4,
          left: 4,
          right: 4,
          child: IgnorePointer(
            child: ExcludeSemantics(
              child: DecoratedBox(
                decoration: const BoxDecoration(color: Colors.black87),
                child: Padding(
                  padding: const EdgeInsets.all(3),
                  child: Text(
                    label,
                    style: const TextStyle(color: Colors.white, fontSize: 10),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  void _zoomMap(double step) {
    if (!_current || !_mapReady) return;
    final camera = _mapController.camera;
    final nextZoom = (camera.zoom + step).clamp(2.0, 19.0).toDouble();
    if (nextZoom == camera.zoom) return;
    // Zoom around the visible map center; never modify the selected pin.
    _mapController.move(camera.center, nextZoom);
  }

  void _chooseSearchResult(RoadAssistPlace place) {
    if (!_current || _detecting || _searching) return;
    _selectManual(
      LatLng(place.latitude, place.longitude),
      placeLabel: place.label,
    );
    if (_mapReady) {
      final moved = _mapController.move(
        LatLng(place.latitude, place.longitude),
        16,
      );

      assert(() {
        final camera = _mapController.camera;
        final size = camera.nonRotatedSize;

        final centerMatches =
            (camera.center.latitude - place.latitude).abs() < 0.000001 &&
            (camera.center.longitude - place.longitude).abs() < 0.000001;

        debugPrint(
          'RoadAssist map search move: '
          'ready=true; changed=$moved; '
          'centerMatches=$centerMatches; '
          'sizeUsable=${size.width > 0 && size.height > 0}',
        );
        return true;
      }());
    } else {
      assert(() {
        debugPrint('RoadAssist map search move: ready=false; skipped=true');
        return true;
      }());
    }
    FocusScope.of(context).unfocus();
    setState(() {
      _searchOpen = false;
      _searchResults = const [];
      _searchNotice = null;
    });
  }

  Future<void> _detect() async {
    if (!_current || _detecting || _searching) return;
    setState(() {
      _detecting = true;
      _lastStatus = null;
    });
    try {
      final result =
          await (widget.locationService ??
                  context.read<DriverLocationService>())
              .detectAfterUserAction();
      if (!_current) return;
      final fix = result.fix;
      if (result.status == DriverLocationStatus.found && fix != null) {
        _locationLabelInput.clear();
        final selected = GarageLocationSelection(
          latitude: fix.latitude,
          longitude: fix.longitude,
          source: GarageLocationSource.gps,
          accuracyMeters: fix.accuracyMeters,
          precision: fix.precision,
        );
        setState(() {
          _selection = selected;
          _lastStatus = result.status;
        });
        if (_mapReady) {
          _mapController.move(LatLng(fix.latitude, fix.longitude), 16);
        }
      } else {
        // Preserve an existing manually corrected pin on GPS failure.
        setState(() => _lastStatus = result.status);
      }
    } finally {
      if (mounted) setState(() => _detecting = false);
    }
  }

  String _statusText(DriverLocationStatus status) => switch (status) {
    DriverLocationStatus.found =>
      'Location detected. Check that the pin is at your garage.',
    DriverLocationStatus.locationServicesOff =>
      'Location services are off. Turn them on or place a pin manually.',
    DriverLocationStatus.permissionDenied =>
      'Location permission was denied. Tap the map to choose a location.',
    DriverLocationStatus.permissionDeniedForever =>
      'Location permission is blocked. Change it in Android Settings or '
          'choose a point on the map.',
    DriverLocationStatus.timedOut =>
      'Location detection timed out. Try again or use the map.',
    DriverLocationStatus.invalidReading || DriverLocationStatus.staleReading =>
      'The location reading could not be trusted. Try again or use the map.',
    DriverLocationStatus.unavailable =>
      'Location is unavailable. Try again or use the map.',
    DriverLocationStatus.alreadyDetecting =>
      'Location detection is already in progress.',
  };

  @override
  Widget build(BuildContext context) {
    if (!widget.isSessionCurrent()) return const SizedBox.shrink();
    final theme = Theme.of(context);
    final selection = _selection;
    // An existing saved garage location, if any, is a starting pin.
    final initialCenter = selection == null
        ? _initialMapCenter
        : LatLng(selection.latitude, selection.longitude);

    return Column(
      key: const Key('provider_business_location_picker'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('Garage location', style: theme.textTheme.titleLarge),
        const SizedBox(height: 8),
        const Text(
          'Select your garage\'s fixed business location. Use GPS only if '
          'you are at the garage; otherwise search or choose a point on the map.',
        ),
        const SizedBox(height: 12),
        FilledButton.icon(
          key: const Key('provider_location_detect_button'),
          onPressed: (_current && !_detecting && !_searching)
              ? () => unawaited(_detect())
              : null,
          icon: const Icon(Icons.my_location),
          label: Text(
            _detecting ? 'Detecting location…' : 'Detect location at my garage',
          ),
        ),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            key: const Key('provider_location_toggle_search'),
            onPressed: _current && !_detecting
                ? () {
                    _invalidateSearch();
                    setState(() {
                      _searchOpen = !_searchOpen;
                      _searchNotice = null;
                      _searchResults = const [];
                    });
                  }
                : null,
            icon: const Icon(Icons.search),
            label: Text(
              _searchOpen ? 'Close search' : 'Search place or address',
            ),
          ),
        ),
        if (_searchOpen) ...[
          TextField(
            key: const Key('provider_location_search_input'),
            controller: _searchInput,
            maxLength: 120,
            textInputAction: TextInputAction.search,
            decoration: const InputDecoration(
              labelText: 'Garage town, road or landmark',
              hintText: 'e.g. Malabe, Sri Lanka',
              border: OutlineInputBorder(),
            ),
            onChanged: _onSearchChanged,
          ),
          if (_searching)
            const LinearProgressIndicator(
              key: Key('provider_location_search_loading'),
            ),
          if (_searchNotice != null)
            Text(
              _searchNotice!,
              key: const Key('provider_location_search_notice'),
            ),
          for (var i = 0; i < _searchResults.length; i++)
            ListTile(
              key: Key('provider_location_result_$i'),
              leading: const Icon(Icons.place_outlined),
              title: Text(_searchResults[i].label),
              onTap: _current && !_detecting && !_searching
                  ? () => _chooseSearchResult(_searchResults[i])
                  : null,
            ),
        ],
        if (_detecting) ...[
          const SizedBox(height: 8),
          const LinearProgressIndicator(),
        ],
        if (_lastStatus != null) ...[
          const SizedBox(height: 8),
          Text(
            _statusText(_lastStatus!),
            key: const Key('provider_location_gps_status'),
          ),
        ],
        const SizedBox(height: 14),
        Text(
          'Or tap the map to adjust the garage pin.',
          style: theme.textTheme.bodyMedium,
        ),
        const SizedBox(height: 8),
        ClipRRect(
          key: const Key('provider_map_surface'),
          borderRadius: BorderRadius.circular(14),
          child: SizedBox(
            height: 270,
            child: Stack(
              children: [
                Positioned.fill(
                  child: FlutterMap(
                    key: const Key('provider_location_map'),
                    mapController: _mapController,
                    options: MapOptions(
                      initialCenter: initialCenter,
                      initialZoom: selection == null ? 12 : 16,
                      minZoom: 2,
                      maxZoom: 19,
                      onMapReady: () {
                        _mapReady = true;

                        assert(() {
                          final size = _mapController.camera.nonRotatedSize;
                          debugPrint(
                            'RoadAssist map ready: '
                            'sizeUsable=${size.width > 0 && size.height > 0}',
                          );
                          return true;
                        }());
                      },
                      onPositionChanged: (camera, hasGesture) {
                        assert(() {
                          final size = camera.nonRotatedSize;
                          debugPrint(
                            'RoadAssist map camera changed: '
                            'gesture=$hasGesture; '
                            'zoom=${camera.zoom.toStringAsFixed(1)}; '
                            'sizeUsable=${size.width > 0 && size.height > 0}',
                          );
                          return true;
                        }());
                      },
                      onTap: (_, point) => _selectManual(point),
                      onLongPress: (_, point) => _selectManual(point),
                    ),
                    children: [
                      widget.tileLayerOverride ?? _osmTiles,
                      if (selection != null)
                        MarkerLayer(
                          markers: [
                            Marker(
                              point: LatLng(
                                selection.latitude,
                                selection.longitude,
                              ),
                              width: 52,
                              height: 52,
                              child: const Icon(
                                Icons.location_pin,
                                key: Key('provider_location_pin'),
                                size: 48,
                                color: Color(0xFFB42318),
                              ),
                            ),
                          ],
                        ),
                      const Align(
                        alignment: Alignment.bottomRight,
                        child: Padding(
                          padding: EdgeInsets.all(6),
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              color: Color(0xEEFFFFFF),
                              borderRadius: BorderRadius.all(
                                Radius.circular(6),
                              ),
                            ),
                            child: Padding(
                              padding: EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 4,
                              ),
                              child: Text(
                                '© OpenStreetMap contributors · flutter_map',
                                key: Key('provider_map_attribution'),
                                softWrap: true,
                                textAlign: TextAlign.right,
                                style: TextStyle(
                                  fontSize: 12,
                                  color: Color(0xFF202020),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                Positioned(
                  top: 12,
                  right: 12,
                  child: Material(
                    elevation: 2,
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(10),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        IconButton(
                          key: const Key('provider_zoom_in'),
                          tooltip: 'Zoom in',
                          onPressed: _current ? () => _zoomMap(1) : null,
                          constraints: const BoxConstraints(
                            minWidth: 48,
                            minHeight: 48,
                          ),
                          icon: const Icon(Icons.add),
                        ),
                        const SizedBox(width: 36, child: Divider(height: 1)),
                        IconButton(
                          key: const Key('provider_zoom_out'),
                          tooltip: 'Zoom out',
                          onPressed: _current ? () => _zoomMap(-1) : null,
                          constraints: const BoxConstraints(
                            minWidth: 48,
                            minHeight: 48,
                          ),
                          icon: const Icon(Icons.remove),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        if (_tileLoadFailed) ...[
          const SizedBox(height: 8),
          const Text(
            'Some map tiles could not load. Double-check your pin location. '
            'You can still use GPS, search, or a manually chosen point.',
            key: Key('provider_map_tile_warning'),
          ),
        ],
        const SizedBox(height: 12),
        if (selection == null)
          const Text(
            'No garage location selected. The map starts over Colombo '
            'only as a browsing reference; it is NOT your current location.',
            key: Key('provider_location_unselected'),
          )
        else ...[
          Text(
            _locationLabelInput.text.trim().isEmpty
                ? 'Coordinates: ${selection.coordinateLabel}'
                : _locationLabelInput.text.trim(),
            key: _locationLabelInput.text.trim().isNotEmpty
                ? const Key('provider_location_place_label')
                : const Key('provider_location_coordinates'),
            style: theme.textTheme.titleMedium,
          ),
          if (_locationLabelInput.text.trim().isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              'Coordinates: ${selection.coordinateLabel}',
              key: const Key('provider_location_coordinates'),
            ),
          ],
          const SizedBox(height: 6),
          if (selection.source == GarageLocationSource.gps) ...[
            Text(
              'Reported GPS accuracy: approximately '
              '${selection.accuracyMeters!.toStringAsFixed(0)} metres.',
              key: const Key('provider_location_gps_accuracy'),
            ),
            if (selection.needsExtraReview)
              const Text(
                'This is an approximate reading. Move the pin if needed.',
                key: Key('provider_location_gps_review_warning'),
              ),
          ] else if (selection.placeLabel != null)
            const Text(
              'Selected from place search. Check the garage pin before confirming.',
              key: Key('provider_location_search_selected_notice'),
            )
          else
            const Text(
              'Pin placed manually. Confirm it matches the garage location.',
              key: Key('provider_location_manual_notice'),
            ),
        ],
        const SizedBox(height: 10),
        TextField(
          key: const Key('provider_location_label_input'),
          controller: _locationLabelInput,
          maxLength: 200,
          onChanged: (_) => setState(() {}),
          decoration: const InputDecoration(
            labelText: 'Map location name or nearby landmark (optional)',
            hintText: 'e.g. Near Pizza Hut, Malabe',
            border: OutlineInputBorder(),
          ),
        ),
        const Text(
          'This name is provided by the garage and is not a verified address. '
          'If the pin is near a landmark, write "Near ..." instead of '
          'claiming the garage is that business.',
        ),
        const SizedBox(height: 12),
        const Text(
          'Use GPS only when physically at the garage. '
          'Emulators may report a simulated position. Review the pin carefully.',
        ),
        const SizedBox(height: 14),
        FilledButton(
          key: const Key('provider_location_confirm_button'),
          onPressed:
              (_current && !_detecting && !_searching && selection != null)
              ? () {
                  if (_current) {
                    widget.onConfirmed(
                      ProviderBusinessPin(
                        selection.latitude,
                        selection.longitude,
                        locationLabel: _locationLabelInput.text.trim(),
                      ),
                    );
                  }
                }
              : null,
          child: const Text('Save this garage location'),
        ),
      ],
    );
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _rateWindowTimer?.cancel();
    _searchInput.dispose();
    _locationLabelInput.dispose();
    _mapController.dispose();
    super.dispose();
  }
}
