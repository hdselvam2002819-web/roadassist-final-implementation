import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' as foundation;
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';

import '../../services/driver_location_service.dart';
import '../../services/map_place_search_service.dart';

/// A proposed location to be reviewed by the driver. This is NOT a request.
enum BreakdownLocationSource { gps, map }

class BreakdownLocationSelection {
  const BreakdownLocationSelection({
    required this.latitude,
    required this.longitude,
    required this.source,
    this.accuracyMeters,
    this.precision,
    this.placeLabel,
  });

  final double latitude;
  final double longitude;
  final BreakdownLocationSource source;
  final double? accuracyMeters;
  final DriverLocationPrecision? precision;

  /// Label returned by an explicit place search. Null for GPS and map taps.
  /// Never use this as a verified street address.
  final String? placeLabel;

  String? get selectedPlaceLabel {
    if (source != BreakdownLocationSource.map) {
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
      source == BreakdownLocationSource.map ||
      precision != DriverLocationPrecision.precise ||
      (accuracyMeters != null && accuracyMeters! > 100);
}

/// Location-only UI. Its parent (D4C.5/D4D) owns the account scope,
/// request draft, and any later API submission.
///
/// No GPS call occurs on construction. The parent MUST provide an account-
/// scope guard which becomes false as soon as the originating session changes.
class BreakdownLocationPicker extends StatefulWidget {
  const BreakdownLocationPicker({
    required this.locationService,
    required this.isSessionCurrent,
    required this.onConfirmed,
    this.visible = true,
    this.initialSelection,
    this.tileLayerOverride,
    this.tileProviderOverride,
    this.searchService,
    super.key,
  });

  final DriverLocationService locationService;
  final bool Function() isSessionCurrent;
  final ValueChanged<BreakdownLocationSelection> onConfirmed;
  final bool visible;
  final BreakdownLocationSelection? initialSelection;

  /// Test-only: replaces network tiles with an inert layer. Production callers
  /// should omit this so actual OpenStreetMap tiles are displayed.
  final Widget? tileLayerOverride;

  /// Test-only provider for exercising the configured TileLayer without HTTP.
  /// Fixed for this picker State's lifetime. Production callers omit it.
  final TileProvider? tileProviderOverride;

  /// Optional dependency for widget tests; normally uses low-volume Photon.
  final MapPlaceSearchService? searchService;

  @override
  State<BreakdownLocationPicker> createState() =>
      _BreakdownLocationPickerState();
}

class _BreakdownLocationPickerState extends State<BreakdownLocationPicker> {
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

  BreakdownLocationSelection? _selection;
  DriverLocationStatus? _lastStatus;
  bool _detecting = false;
  bool _mapReady = false;
  bool _tileLoadFailed = false;
  final TextEditingController _searchInput = TextEditingController();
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
    _selection = widget.initialSelection;
    _searchService = widget.searchService ?? MapPlaceSearchService();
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
    setState(() {
      _selection = BreakdownLocationSelection(
        latitude: point.latitude,
        longitude: point.longitude,
        source: BreakdownLocationSource.map,
        placeLabel: placeLabel,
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
      final result = await widget.locationService.detectAfterUserAction();
      if (!_current) return;
      final fix = result.fix;
      if (result.status == DriverLocationStatus.found && fix != null) {
        final selected = BreakdownLocationSelection(
          latitude: fix.latitude,
          longitude: fix.longitude,
          source: BreakdownLocationSource.gps,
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
    DriverLocationStatus.found => 'Location detected. Check the map pin.',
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
    final initialCenter = widget.initialSelection == null
        ? _initialMapCenter
        : LatLng(
            widget.initialSelection!.latitude,
            widget.initialSelection!.longitude,
          );

    return Column(
      key: const Key('breakdown_location_picker'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('Breakdown location', style: theme.textTheme.titleLarge),
        const SizedBox(height: 8),
        const Text(
          'Choose where your VEHICLE is stopped, not necessarily where '
          'your phone is now. Check the map before confirming.',
        ),
        const SizedBox(height: 12),
        FilledButton.icon(
          key: const Key('breakdown_detect_button'),
          onPressed: (_current && !_detecting && !_searching)
              ? () => unawaited(_detect())
              : null,
          icon: const Icon(Icons.my_location),
          label: Text(
            _detecting ? 'Detecting location…' : 'Detect my location',
          ),
        ),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            key: const Key('breakdown_toggle_search'),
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
            key: const Key('breakdown_search_field'),
            controller: _searchInput,
            maxLength: 120,
            textInputAction: TextInputAction.search,
            decoration: const InputDecoration(
              labelText: 'Town, road or landmark',
              hintText: 'e.g. Negombo, Sri Lanka',
              border: OutlineInputBorder(),
            ),
            onChanged: _onSearchChanged,
          ),
          if (_searching)
            const LinearProgressIndicator(key: Key('breakdown_search_loading')),
          if (_searchNotice != null)
            Text(_searchNotice!, key: const Key('breakdown_search_notice')),
          for (var i = 0; i < _searchResults.length; i++)
            ListTile(
              key: Key('breakdown_search_result_$i'),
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
            key: const Key('breakdown_location_status'),
          ),
        ],
        const SizedBox(height: 14),
        Text(
          'Or tap the map to adjust the breakdown pin.',
          style: theme.textTheme.bodyMedium,
        ),
        const SizedBox(height: 8),
        ClipRRect(
          key: const Key('breakdown_map_surface'),
          borderRadius: BorderRadius.circular(14),
          child: SizedBox(
            height: 270,
            child: Stack(
              children: [
                Positioned.fill(
                  child: FlutterMap(
                    key: const Key('breakdown_location_map'),
                    mapController: _mapController,
                    options: MapOptions(
                      initialCenter: initialCenter,
                      initialZoom: widget.initialSelection == null ? 12 : 16,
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
                                key: Key('breakdown_location_pin'),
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
                                key: Key('breakdown_map_attribution'),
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
                          key: const Key('breakdown_zoom_in'),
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
                          key: const Key('breakdown_zoom_out'),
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
            key: Key('breakdown_map_tile_warning'),
          ),
        ],
        const SizedBox(height: 12),
        if (selection == null)
          const Text(
            'No breakdown location selected. The map starts over Colombo '
            'only as a browsing reference; it is NOT your current location.',
            key: Key('breakdown_location_unselected'),
          )
        else ...[
          Text(
            selection.displayLabel,
            key: selection.selectedPlaceLabel != null
                ? const Key('breakdown_location_place_label')
                : const Key('breakdown_location_description'),
            style: theme.textTheme.titleMedium,
          ),
          const SizedBox(height: 6),
          if (selection.source == BreakdownLocationSource.gps) ...[
            Text(
              'Reported GPS accuracy: approximately '
              '${selection.accuracyMeters!.toStringAsFixed(0)} metres.',
              key: const Key('breakdown_location_accuracy'),
            ),
            if (selection.needsExtraReview)
              const Text(
                'This is an approximate reading. Move the pin if needed.',
                key: Key('breakdown_location_review_warning'),
              ),
          ] else if (selection.placeLabel != null)
            const Text(
              'Selected from place search. Check the exact pin before confirming.',
              key: Key('breakdown_location_search_notice'),
            )
          else
            const Text(
              'Pin placed manually. Confirm it matches the vehicle location.',
              key: Key('breakdown_location_manual_notice'),
            ),
        ],
        const SizedBox(height: 12),
        const Text(
          'Do not travel or move into traffic to improve GPS accuracy. '
          'In immediate danger, prioritize safety and contact emergency services.',
        ),
        const SizedBox(height: 14),
        FilledButton(
          key: const Key('breakdown_confirm_location'),
          onPressed:
              (_current && !_detecting && !_searching && selection != null)
              ? () {
                  if (_current) widget.onConfirmed(selection);
                }
              : null,
          child: const Text('Use this breakdown location'),
        ),
      ],
    );
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _rateWindowTimer?.cancel();
    _searchInput.dispose();
    _mapController.dispose();
    super.dispose();
  }
}
