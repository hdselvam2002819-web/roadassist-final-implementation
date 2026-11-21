import 'dart:async';

import 'package:flutter/material.dart';

import '../../services/api_exception.dart';
import '../../services/provider_workflow_service.dart';
import 'provider_business_location_picker.dart';
import 'provider_capability_editor.dart';
import '../../widgets/request_guidance.dart';
import '../../widgets/request_profile_photo.dart';
import '../../widgets/breakdown_location_panel.dart';
import '../../widgets/request_essentials_card.dart';
import '../../widgets/request_urgency_badge.dart';
import '../../widgets/request_progress_status_colors.dart';
import '../../widgets/request_vehicle_icon.dart';
import '../../services/breakdown_maps_launcher.dart';
import '../../services/phone_dialer.dart';

/// The parent SessionGate continues to own the Scaffold, AppBar, Profile,
/// session lifecycle and secure Logout. This is presentation + user actions.
class ProviderHomeScreen extends StatefulWidget {
  const ProviderHomeScreen({
    required this.username,
    this.service,
    this.isSessionCurrent,
    this.selectedTab = 0,
    this.onSelectTab,
    super.key,
  });

  final String username;

  /// Optional to retain the old presentation-only test constructor.
  /// The real authenticated application always provides both dependencies.
  final ProviderWorkflowService? service;
  final bool Function()? isSessionCurrent;

  /// 0 = Home, 1 = Jobs, 2 = Garage. Profile is owned by SessionGate.
  final int selectedTab;
  final ValueChanged<int>? onSelectTab;

  @override
  State<ProviderHomeScreen> createState() => _ProviderHomeScreenState();
}

class _ProviderHomeScreenState extends State<ProviderHomeScreen>
    with WidgetsBindingObserver {
  final _businessForm = GlobalKey<FormState>();
  final _editBusinessForm = GlobalKey<FormState>();
  final _businessName = TextEditingController();
  final _phone = TextEditingController();
  final _address = TextEditingController();
  final _area = TextEditingController();
  final _radius = TextEditingController(text: '15');
  final _description = TextEditingController();

  ProviderBusiness? _business;
  List<ProviderCapabilityInfo> _capabilities = const [];
  List<ProviderOffer> _offers = const [];
  List<ProviderJob> _jobs = const [];
  List<ProviderCategory> _categories = const [];
  ProviderCapabilityOptions? _capabilityOptions;
  int _jobTab = 0; // 0 = New offers, 1 = Active, 2 = Completed.
  final Set<int> _expandedOfferIds = <int>{};
  final Set<int> _expandedJobIds = <int>{};
  Timer? _liveRefreshTimer;
  bool _liveRefreshInFlight = false;
  bool _appInForeground = true;
  static const _refreshEvery = Duration(seconds: 15);
  final GlobalKey _capabilitiesSectionKey = GlobalKey();
  bool _loaded = false;
  bool _loading = false;
  bool _mutating = false;
  bool _locationOpen = false;
  bool _editingBusiness = false;
  ProviderBusiness? _editOriginalBusiness;
  bool _businessEditRetryBlocked = false;
  bool _categoryCatalogLoaded = false;
  bool _categoryCatalogLoading = false;
  String? _message;
  String? _loadError;
  String? _catalogError;
  final Set<String> _attempted = {};

  // A garage-create POST may have reached Django even if its response was lost.
  // Keep the same mounted form locked after an uncertain outcome. The only
  // exceptions are a verified HTTP 400/401 rejection followed by an
  // authenticated GET confirming that no business profile exists.
  bool _businessCreateRetryBlocked = false;
  final Set<Route<dynamic>> _dialogRoutes = {};

  // Closing a session must also close transient routes that might otherwise
  // display a previous Provider account's job details over a new session.
  Future<T?> _showManagedDialog<T>({
    required Widget Function(BuildContext) builder,
  }) async {
    if (!_current) return null;
    final route = DialogRoute<T>(
      context: context,
      barrierDismissible: false,
      builder: builder,
    );
    _dialogRoutes.add(route);
    try {
      final result = await Navigator.of(context).push<T>(route);
      return _current ? result : null;
    } finally {
      _dialogRoutes.remove(route);
    }
  }

  ProviderWorkflowService get _service => widget.service!;
  bool get _current => mounted && (widget.isSessionCurrent?.call() ?? true);
  bool get _busy => _loading || _mutating || _liveRefreshInFlight;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (widget.service != null) {
      _liveRefreshTimer = Timer.periodic(_refreshEvery, (_) {
        if (!_appInForeground || widget.selectedTab == 2 || _busy) return;
        // Retry an unsuccessful initial load automatically, too. No status
        // mutation is triggered by either polling path.
        if (!_loaded || _loadError != null) {
          unawaited(_refresh());
        } else {
          unawaited(_refreshLiveJobs());
        }
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_current) unawaited(_refresh());
      });
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _appInForeground = state == AppLifecycleState.resumed;
    if (_appInForeground) unawaited(_refreshLiveJobs());
  }

  // Foreground-only, read-only offer/job polling; no automatic acceptance or
  // status mutation. Only run on Home/Jobs, not while editing Garage details.
  Future<void> _refreshLiveJobs() async {
    if (!_current ||
        widget.service == null ||
        !_loaded ||
        _business == null ||
        !_appInForeground ||
        widget.selectedTab == 2 ||
        _busy) {
      return;
    }
    _liveRefreshInFlight = true;
    try {
      final business = await _service.profile();
      if (!_current || !_appInForeground || _mutating) {
        return;
      }
      if (business == null) {
        setState(() {
          _business = null;
          _offers = const [];
          _jobs = const [];
        });
        return;
      }
      final offers = await _service.incomingOffers();
      if (!_current || !_appInForeground || _mutating) {
        return;
      }
      final jobs = await _service.assignedJobs();
      if (!_current || !_appInForeground || _mutating) {
        return;
      }
      setState(() {
        _business = business;
        _offers = offers;
        _jobs = jobs;
        _loadError = null;
      });
    } catch (_) {
      // Keep existing jobs through transient read failures. The next
      // foreground polling cycle retries automatically.
    } finally {
      _liveRefreshInFlight = false;
    }
  }

  Future<void> _refresh() async {
    if (!_current || _busy || widget.service == null) return;
    setState(() {
      _loading = true;
      _loadError = null;
    });
    try {
      final business = await _service.profile();
      if (!_current) return;
      final capabilities = business == null
          ? <ProviderCapabilityInfo>[]
          : await _service.listCapabilities();
      if (!_current) return;
      final offers = business == null
          ? <ProviderOffer>[]
          : await _service.incomingOffers();
      if (!_current) return;
      final jobs = business == null
          ? <ProviderJob>[]
          : await _service.assignedJobs();
      if (!_current) return;
      setState(() {
        _business = business;
        _capabilities = capabilities;
        _offers = offers;
        _jobs = jobs;
        _loaded = true;
        _loadError = null;
      });
      if (widget.selectedTab == 2 &&
          business != null &&
          !_categoryCatalogLoaded &&
          !_categoryCatalogLoading) {
        unawaited(_loadCategoryCatalog());
      }
    } catch (_) {
      if (!_current) return;
      setState(() {
        _loadError =
            'Could not load garage data. Check your connection; '
            'RoadAssist will try again automatically.';
      });
    } finally {
      if (_current) setState(() => _loading = false);
    }
  }

  Future<void> _loadCategoryCatalog() async {
    if (!_current || _categoryCatalogLoading || _categoryCatalogLoaded) return;
    setState(() {
      _categoryCatalogLoading = true;
      _catalogError = null;
    });
    try {
      final categories = await _service.listCategories();
      if (!_current) return;
      setState(() {
        _categories = categories;
        _categoryCatalogLoaded = true;
      });
    } catch (_) {
      if (!_current) return;
      setState(() {
        _catalogError =
            'Category choices could not be loaded. '
            'Check that this Provider account can access the category catalog.';
      });
    } finally {
      if (_current) setState(() => _categoryCatalogLoading = false);
    }
  }

  @override
  void didUpdateWidget(covariant ProviderHomeScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.selectedTab != oldWidget.selectedTab &&
        widget.selectedTab != 2) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_current) unawaited(_refreshLiveJobs());
      });
    }
    if (widget.selectedTab != oldWidget.selectedTab) {
      // Do not carry an old result message to unrelated tabs.
      _message = null;
    }
    if (widget.selectedTab == 2 && oldWidget.selectedTab != 2) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!_current) {
          return;
        }
        unawaited(_refresh());
        if (_business != null && !_categoryCatalogLoaded) {
          unawaited(_loadCategoryCatalog());
        }
      });
    }
  }

  void _navigateTo(int tab) {
    if (!_current || _busy) return;
    FocusScope.of(context).unfocus();
    widget.onSelectTab?.call(tab);
  }

  /// Activity shortcuts reuse the existing Provider navigation shell. The
  /// optional Jobs subsection is selected before the Jobs tab is built.
  void _openActivityDestination(
    int tab, {
    int? jobsSection,
    bool focusCapabilities = false,
  }) {
    if (!_current || _busy) return;
    if (jobsSection != null) {
      setState(() => _jobTab = jobsSection);
    }
    _navigateTo(tab);
    if (focusCapabilities) {
      // The outer navigation shell resets its scroll position to the top
      // when switching tabs. Schedule this after that reset.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!_current || widget.selectedTab != 2) return;
        final target = _capabilitiesSectionKey.currentContext;
        if (target == null) return;
        Scrollable.ensureVisible(
          target,
          alignment: 0.06,
          duration: const Duration(milliseconds: 260),
          curve: Curves.easeInOut,
        );
      });
    }
  }

  /// A mutation is dispatched at most once per visible source state. An
  /// uncertain POST/PATCH is reconciled with GET and is never replayed.
  Future<void> _mutate(
    String key,
    Future<void> Function() action, {
    required String completedMessage,
  }) async {
    if (!_current || _busy || _attempted.contains(key)) return;
    _attempted.add(key);
    setState(() {
      _mutating = true;
      _message = null;
    });
    try {
      await action();
      // A confirmed success may be followed by a later, separate user action.
      _attempted.remove(key);
      if (!_current) return;
      setState(() => _message = completedMessage);
    } on ApiException catch (error) {
      // HTTP 400/409 are explicit validation/conflict rejections, not
      // uncertain outcomes. The operator may correct inputs after refreshing.
      if (error.statusCode == 400 || error.statusCode == 409) {
        _attempted.remove(key);
      }
      if (!_current) return;
      setState(() {
        _message =
            '${error.userMessage} The status will refresh automatically. '
            'Do not repeat the same action without checking.';
      });
    } on FormatException catch (error) {
      _attempted.remove(key);
      if (!_current) return;
      setState(() => _message = error.message);
    } catch (_) {
      if (!_current) return;
      setState(() {
        _message =
            'The result could not be confirmed. The status will refresh '
            'automatically. Do not repeat this action before checking it.';
      });
    } finally {
      if (_current) {
        setState(() => _mutating = false);
        await _refresh();
      }
    }
  }

  Future<bool> _confirm({
    required String title,
    required String explanation,
    required String yesLabel,
  }) async {
    if (!_current || _busy) return false;
    final answer = await _showManagedDialog<bool>(
      builder: (context) => AlertDialog(
        title: Text(title),
        content: Text(explanation),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Go back'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(yesLabel),
          ),
        ],
      ),
    );
    return _current && answer == true;
  }

  /// Garage registration has a separate two-stage workflow. An authenticated
  /// profile GET (which supports bounded JWT renewal) must finish before the
  /// single registration POST is dispatched. A lost POST response is reconciled
  /// with another GET, but never automatically re-submitted.
  Future<void> _createBusiness() async {
    if (!_current ||
        _busy ||
        _business != null ||
        _businessCreateRetryBlocked ||
        !(_businessForm.currentState?.validate() ?? false)) {
      return;
    }

    // Freeze this submission's values before any network await. The form
    // controllers remain mounted and retain their contents on failure.
    final businessName = _businessName.text.trim();
    final contactNumber = _phone.text.trim();
    final address = _address.text.trim();
    final area = _area.text.trim();
    final radius = int.parse(_radius.text.trim());
    final description = _description.text.trim();

    FocusScope.of(context).unfocus();
    setState(() {
      _mutating = true;
      _message = null;
    });

    var postDispatched = false;
    var refreshAfterward = false;
    try {
      // This protected GET is explicitly allow-listed for automatic renewal.
      // A 404 is converted to null only after the backend authenticates us.
      final existing = await _service.profile();
      if (!_current) return;

      if (existing != null) {
        setState(() {
          _business = existing;
          _message =
              'A garage profile already exists for this Provider. '
              'No new registration was submitted.';
        });
        refreshAfterward = true;
        return;
      }

      // The POST must remain one-shot: no token renewal or generic replay.
      postDispatched = true;
      _businessCreateRetryBlocked = true;
      final created = await _service.createProfile(
        businessName: businessName,
        contactNumber: contactNumber,
        address: address,
        area: area,
        radiusKm: radius,
        description: description,
      );
      if (!_current) return;

      setState(() {
        _business = created;
        _message =
            'Garage business profile created. '
            'Next, select its fixed location and declare services.';
      });
      refreshAfterward = true;
    } catch (error) {
      if (!_current) return;

      // An unsuccessful preflight never sends a POST, so the user may safely
      // retry that preflight without risking a duplicate registration.
      if (!postDispatched) {
        setState(() {
          _message =
              'Could not verify your garage or sign-in before saving. '
              'No registration was submitted. Check your connection or sign '
              'in again, then retry.';
        });
        return;
      }

      // From this point a POST was dispatched. Even a parsing failure or lost
      // response may mean the server already committed the new business.
      // Reconcile read-only; never replay the original POST automatically.
      try {
        final confirmed = await _service.profile();
        if (!_current) return;

        if (confirmed != null) {
          setState(() {
            _business = confirmed;
            _message =
                'The garage profile exists on the server. '
                'Its details have been loaded without another submission.';
          });
          refreshAfterward = true;
          return;
        }

        // HTTP 400/401 is an explicit server-side rejection, and an
        // authenticated GET has independently confirmed no garage exists.
        // Only a NEW user tap may now start a new preflight and POST.
        if (error is ApiException &&
            (error.statusCode == 400 || error.statusCode == 401)) {
          _businessCreateRetryBlocked = false;
          setState(() {
            _message = error.statusCode == 401
                ? 'The earlier registration was not authorized. The server '
                      'now confirms no garage profile exists. Review your '
                      'details and tap Complete business setup again if you '
                      'are still signed in.'
                : 'The server rejected the registration details. No garage '
                      'profile exists. Review the form and tap Complete '
                      'business setup after correcting the information.';
          });
          return;
        }

        setState(() {
          _message =
              'The registration result remains uncertain. No garage '
              'profile appears in the latest check, but the original '
              'submission may still be finishing. For safety this form '
              'will not submit again. Sign in again later and verify the '
              'garage record before attempting a new registration.';
        });
      } catch (_) {
        if (!_current) return;
        setState(() {
          _message =
              'The registration result could not be verified. '
              'No second registration was sent. Check your connection, '
              'sign in if needed, and inspect your garage profile before '
              'trying again.';
        });
      }
    } finally {
      if (_current) {
        setState(() => _mutating = false);
        if (refreshAfterward) {
          await _refresh();
        }
      }
    }
  }

  void _startEditingBusiness() {
    final business = _business;
    if (!_current || _busy || business == null) return;
    _businessName.text = business.name;
    _phone.text = business.contactNumber;
    _address.text = business.address;
    _area.text = business.area;
    _radius.text = business.serviceRadiusKm.toString();
    _description.text = business.description;
    _editOriginalBusiness = business;
    setState(() => _editingBusiness = true);
  }

  void _cancelEditingBusiness() {
    if (!_current || _busy) return;
    _editOriginalBusiness = null;
    setState(() => _editingBusiness = false);
  }

  bool _businessDetailsMatch(
    ProviderBusiness business, {
    required String name,
    required String phone,
    required String address,
    required String area,
    required int radius,
    required String description,
  }) =>
      business.name == name &&
      business.contactNumber == phone &&
      business.address == address &&
      business.area == area &&
      business.serviceRadiusKm == radius &&
      business.description == description;

  /// A read-only preflight can renew JWT and ensures the business has not
  /// changed since the edit form was opened. PATCH is dispatched once only;
  /// a lost response is reconciled by GET, never automatically retried.
  Future<void> _saveBusinessChanges() async {
    final original = _editOriginalBusiness;
    if (!_current ||
        _busy ||
        !_editingBusiness ||
        _businessEditRetryBlocked ||
        original == null ||
        !(_editBusinessForm.currentState?.validate() ?? false)) {
      return;
    }

    final name = _businessName.text.trim();
    final phone = _phone.text.trim();
    final address = _address.text.trim();
    final area = _area.text.trim();
    final radius = int.parse(_radius.text.trim());
    final description = _description.text.trim();

    bool matches(ProviderBusiness candidate) => _businessDetailsMatch(
      candidate,
      name: name,
      phone: phone,
      address: address,
      area: area,
      radius: radius,
      description: description,
    );

    if (matches(original)) {
      _editOriginalBusiness = null;
      setState(() {
        _editingBusiness = false;
        _message = 'No garage details were changed.';
      });
      return;
    }

    final accepted = await _confirm(
      title: 'Save garage details?',
      explanation:
          'Review the new business information carefully. '
          'Changes to identity, contact, service area or address may require '
          'new administrator verification and pause new offers. '
          'Your saved map pin is not changed by this form.',
      yesLabel: 'Save changes',
    );
    if (!mounted) return;
    if (!accepted || !_current) return;

    FocusScope.of(context).unfocus();
    setState(() {
      _mutating = true;
      _message = null;
    });

    var patchDispatched = false;
    var refreshAfterward = false;
    try {
      final current = await _service.profile();
      if (!_current) return;
      if (current == null || current.id != original.id) {
        setState(
          () => _message =
              'Could not confirm ownership of this garage. '
              'No changes were submitted.',
        );
        return;
      }
      // Prevent submitting stale changes against a server-side edit that
      // happened after this form was opened.
      if (!_businessDetailsMatch(
        current,
        name: original.name,
        phone: original.contactNumber,
        address: original.address,
        area: original.area,
        radius: original.serviceRadiusKm,
        description: original.description,
      )) {
        setState(
          () => _message =
              'Garage information changed on the server. '
              'No changes were submitted. Cancel editing, refresh, and reopen.',
        );
        return;
      }

      patchDispatched = true;
      _businessEditRetryBlocked = true;
      final updated = await _service.updateProfile(
        businessName: name,
        contactNumber: phone,
        address: address,
        area: area,
        radiusKm: radius,
        description: description,
      );
      if (!_current) return;
      _editOriginalBusiness = null;
      setState(() {
        _business = updated;
        _editingBusiness = false;
        _businessEditRetryBlocked = false;
        _message =
            'Garage details saved. Review verification and availability.';
      });
      refreshAfterward = true;
    } catch (error) {
      if (!_current) return;
      if (!patchDispatched) {
        setState(
          () => _message =
              'Garage details could not be verified before '
              'saving. No update was submitted. Check the connection and retry.',
        );
        return;
      }
      try {
        final current = await _service.profile();
        if (!_current) return;
        if (current != null && current.id == original.id && matches(current)) {
          _editOriginalBusiness = null;
          setState(() {
            _business = current;
            _editingBusiness = false;
            _businessEditRetryBlocked = false;
            _message =
                'Updated garage details were found on the server. '
                'No second update was submitted.';
          });
          refreshAfterward = true;
          return;
        }
        // A real HTTP validation/authentication rejection and a fresh,
        // authenticated read permit another user-initiated attempt only.
        if (current != null &&
            current.id == original.id &&
            error is ApiException &&
            (error.statusCode == 400 || error.statusCode == 401)) {
          _businessEditRetryBlocked = false;
          setState(
            () => _message =
                'The update was rejected. '
                'Review your fields and sign-in, then tap Save changes again.',
          );
          return;
        }
        setState(
          () => _message =
              'The update result is uncertain. '
              'For safety Save changes is locked. Do not submit again until '
              'the server state has been checked.',
        );
      } catch (_) {
        if (!_current) return;
        setState(
          () => _message =
              'The update result could not be verified. '
              'No automatic retry occurred. Check the connection and server state.',
        );
      }
    } finally {
      if (_current) {
        setState(() => _mutating = false);
        if (refreshAfterward) await _refresh();
      }
    }
  }

  Future<void> _saveLocation(ProviderBusinessPin pin) async {
    final business = _business;
    if (business == null || !_current || _busy) return;
    final accepted = await _confirm(
      title: 'Save garage location?',
      explanation:
          'This pin identifies the garage business, not a Driver '
          'breakdown or a live phone location. Confirm it is accurate.',
      yesLabel: 'Save location',
    );
    if (!accepted) return;
    await _mutate(
      'location:${business.id}:${business.latitude}:${business.longitude}:${business.locationLabel}',
      () async {
        await _service.setLocation(
          pin.latitude,
          pin.longitude,
          locationLabel: pin.locationLabel,
        );
      },
      completedMessage: 'Garage location saved. It will be used for matching.',
    );
    if (_current) setState(() => _locationOpen = false);
  }

  Future<void> _updateAvailability(bool enabled) async {
    final business = _business;
    if (business == null || !_current || _busy) return;
    if (enabled && !(business.readiness?.canBeAvailable ?? false)) {
      setState(
        () => _message =
            'The server has not confirmed garage readiness. '
            'Complete the required setup and administrator approval first.',
      );
      return;
    }
    final accepted = await _confirm(
      title: enabled ? 'Go available?' : 'Go unavailable?',
      explanation: enabled
          ? 'New matching offers may now be generated for this garage. '
                'This does not automatically accept requests.'
          : 'This stops new offers, but jobs already accepted still need '
                'to be completed.',
      yesLabel: enabled ? 'Go available' : 'Go unavailable',
    );
    if (!accepted) return;
    await _mutate(
      'availability:${business.id}:${business.isAvailable}',
      () => _service.setAvailability(enabled),
      completedMessage: enabled
          ? 'Garage availability is on.'
          : 'Garage availability is off.',
    );
  }

  Future<void> _respondOffer(ProviderOffer offer, bool accept) async {
    if (!_current || _busy) return;
    if (accept && offer.job.assistanceType == 'recovery') {
      setState(
        () => _message =
            'This request requires vehicle recovery. Dedicated towing and '
            'recovery are outside the current garage-only prototype. '
            'Do not accept this offer as a mechanical repair.',
      );
      return;
    }
    final accepted = await _confirm(
      title: accept ? 'Accept this job?' : 'Decline this offer?',
      explanation: accept
          ? 'Accept only if your garage can safely assist this vehicle. '
                'You may manage multiple garage jobs independently.'
          : 'This offer will be declined. The Driver may explicitly '
                'search for an available provider again later.',
      yesLabel: accept ? 'Accept job' : 'Decline offer',
    );
    if (!accepted) return;
    // Navigate only after the accept POST has returned a confirmed success.
    // Declines, explicit rejections and uncertain network outcomes stay put.
    var acceptanceConfirmed = false;
    await _mutate(
      'offer:${offer.matchId}:${accept ? 'accept' : 'reject'}',
      () async {
        if (accept) {
          await _service.acceptOffer(offer.matchId);
          acceptanceConfirmed = true;
        } else {
          await _service.rejectOffer(offer.matchId);
        }
        if (!_current) return;
        // A confirmed response removes only THIS offer, without waiting for
        // unrelated GETs. An ambiguous response never reaches this branch.
        setState(() {
          _offers = [
            for (final current in _offers)
              if (current.matchId != offer.matchId) current,
          ];
          _expandedOfferIds.remove(offer.matchId);
        });
      },
      completedMessage: accept
          ? 'Offer accepted. Job moved to Active.'
          : 'Offer declined.',
    );
    if (accept && acceptanceConfirmed && _current && !_busy) {
      _openActivityDestination(1, jobsSection: 1);
    }
  }

  Future<Map<String, String>?> _chargeDialog(
    ProviderJob job, {
    required bool correction,
  }) async {
    if (!_current || _busy) return null;
    final values = await _showManagedDialog<Map<String, String>>(
      builder: (_) => _ProviderChargeDialog(job: job, correction: correction),
    );
    return _current ? values : null;
  }

  Future<void> _editAssignedMechanic(ProviderJob job) async {
    if (!_current || _busy) return;
    final values = await _showManagedDialog<Map<String, String>>(
      builder: (_) => _AssignedMechanicDialog(job: job),
    );
    if (!_current || values == null) return;
    await _mutate(
      'mechanic:${job.id}:${job.assignedMechanic?.phone ?? 'new'}:${job.status}',
      () async {
        await _service.saveAssignedMechanic(
          job.id,
          name: values['name']!,
          phone: values['phone']!,
          liveLocationUrl: values['live_location_url']!,
        );
        if (!_current || !mounted) return;
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            const SnackBar(
              content: Text(
                'Mechanic details saved. The driver will see the updated '
                'information in My Requests.',
              ),
            ),
          );
      },
      completedMessage: 'Mechanic details saved.',
    );
  }

  Future<void> _advance(ProviderJob job) async {
    if (!_current || _busy) return;
    final next = job.nextStatus;
    if (next == null) return;
    if (next == 'on_the_way' && job.assignedMechanic == null) {
      await _editAssignedMechanic(job);
      return;
    }
    if (next == 'awaiting_driver_confirmation') {
      final values = await _chargeDialog(job, correction: false);
      if (!_current || values == null) return;
      await _mutate(
        'job:${job.id}:${job.status}',
        () async {
          await _service.advanceJob(
            job.id,
            newStatus: next,
            charge: values['charge'],
            workSummary: values['summary'],
          );
        },
        completedMessage:
            'Work marked finished. Waiting for Driver '
            'confirmation of the latest charge.',
      );
      return;
    }
    final accepted = await _confirm(
      title: '${job.nextLabel}?',
      explanation:
          'Only advance the job when this step really occurred. '
          'The Driver will see the status update.',
      yesLabel: job.nextLabel,
    );
    if (!accepted) return;
    await _mutate(
      'job:${job.id}:${job.status}',
      () async {
        await _service.advanceJob(job.id, newStatus: next);
      },
      completedMessage: 'Job progress updated to ${next.replaceAll('_', ' ')}.',
    );
  }

  Future<void> _correct(ProviderJob job) async {
    if (!_current ||
        _busy ||
        job.finalCharge == null ||
        job.status != 'awaiting_driver_confirmation') {
      return;
    }
    final values = await _chargeDialog(job, correction: true);
    if (!_current || values == null) return;
    await _mutate(
      'correct:${job.id}:${job.chargeRevision}',
      () async {
        await _service.correctCharge(
          job.id,
          expectedRevision: job.chargeRevision,
          charge: values['charge']!,
          reason: values['reason']!,
        );
      },
      completedMessage:
          'Correction recorded with an audit entry. '
          'Driver confirmation of the latest revision is required.',
    );
  }

  Future<ProviderCapabilityOptions?> _ensureCapabilityOptions() async {
    if (!_current || _busy) return null;
    if (_capabilityOptions != null) return _capabilityOptions;
    setState(() => _loading = true);
    try {
      final options = await _service.capabilityOptions();
      if (!_current) return null;
      setState(() {
        _capabilityOptions = options;
        _message = null;
      });
      return options;
    } catch (_) {
      if (_current) {
        setState(
          () => _message =
              'Vehicle and manufacturer options could not be loaded. '
              'Check your connection and try again.',
        );
      }
      return null;
    } finally {
      if (_current) setState(() => _loading = false);
    }
  }

  Future<void> _addCapability() async {
    if (!_current || _busy || !_categoryCatalogLoaded || _categories.isEmpty) {
      return;
    }
    final options = await _ensureCapabilityOptions();
    if (!_current || options == null) return;
    final draft = await _showManagedDialog<ProviderCapabilityDraft>(
      builder: (_) =>
          ProviderCapabilityEditor(categories: _categories, options: options),
    );
    if (!_current || draft == null) return;
    final business = _business;
    if (business == null) return;
    await _mutate(
      'batch-capability:${business.id}',
      () async {
        await _service.addCapabilityBatch(
          categoryIds: draft.categoryIds,
          vehicleType: draft.vehicleType,
          supportedMakes: draft.supportedMakes,
          supportsAllMakes: draft.supportsAllMakes,
          fuelTypes: draft.fuelTypes,
          notes: draft.notes,
        );
      },
      completedMessage:
          'Capabilities saved. Your existing business approval is unchanged. '
          'Only declare services you can safely provide.',
    );
  }

  Future<void> _editCapability(ProviderCapabilityInfo item) async {
    if (!_current || _busy) return;
    if (!_categoryCatalogLoaded) await _loadCategoryCatalog();
    if (!_current || !_categoryCatalogLoaded || _categories.isEmpty) return;
    final options = await _ensureCapabilityOptions();
    if (!_current || options == null) return;
    final draft = await _showManagedDialog<ProviderCapabilityDraft>(
      builder: (_) => ProviderCapabilityEditor(
        categories: _categories,
        options: options,
        existing: item,
      ),
    );
    if (!_current || draft == null) return;
    await _mutate(
      'edit-capability:${item.id}',
      () async {
        await _service.editCapability(
          id: item.id,
          categoryId: draft.categoryIds.single,
          vehicleType: draft.vehicleType,
          supportedMakes: draft.supportedMakes,
          supportsAllMakes: draft.supportsAllMakes,
          fuelTypes: draft.fuelTypes,
          notes: draft.notes,
        );
      },
      completedMessage:
          'Capability updated. Your existing business approval is unchanged.',
    );
  }

  Future<void> _changeCapability(
    ProviderCapabilityInfo item,
    bool enabled,
  ) async {
    if (!_current || _busy || item.isActive == enabled) return;
    final accepted = await _confirm(
      title: enabled
          ? 'Activate this capability?'
          : 'Deactivate this capability?',
      explanation: enabled
          ? 'Only activate services you can provide. '
                'This does not turn garage availability on.'
          : 'This stops declaring the capability for new matching offers. '
                'Previously accepted jobs remain your responsibility.',
      yesLabel: enabled ? 'Activate' : 'Deactivate',
    );
    if (!accepted) return;
    await _mutate('capability:${item.id}:${item.isActive}', () async {
      await _service.setCapabilityActive(item.id, enabled);
    }, completedMessage: 'Capability active state updated.');
  }

  Widget _availabilityControl(ProviderBusiness business, {required bool home}) {
    final readiness = business.readiness;
    final canEnable = readiness?.canBeAvailable ?? false;
    final isOn = business.isAvailable;
    final awaitingReconciliation = _attempted.contains(
      'availability:${business.id}:${business.isAvailable}',
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!isOn && !canEnable) ...[
          Text(
            readiness == null
                ? 'Garage readiness could not be confirmed. Refresh to check.'
                : !readiness.setupComplete
                ? 'Finish your garage location and qualifying capabilities '
                      'before enabling availability.'
                : !readiness.approved
                ? 'Your garage setup is complete. Availability unlocks '
                      'after administrator approval.'
                : 'Garage availability cannot be enabled while '
                      'one or more eligibility checks are unmet.',
          ),
          const SizedBox(height: 8),
        ],
        SwitchListTile.adaptive(
          key: Key(
            home
                ? 'provider_home_availability_switch'
                : 'provider_availability_switch',
          ),
          contentPadding: EdgeInsets.zero,
          title: Text(isOn ? 'Available for offers' : 'Not available'),
          subtitle: const Text(
            'OFF stops new offers. Accepted jobs remain active.',
          ),
          value: isOn,
          onChanged: _busy || awaitingReconciliation || (!isOn && !canEnable)
              ? null
              : (value) => unawaited(_updateAvailability(value)),
        ),
      ],
    );
  }

  Widget _section(
    String title,
    List<Widget> content, {
    Widget? trailing,
  }) => Card(
    margin: const EdgeInsets.only(bottom: 18),
    child: Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Text(
                  title,
                  style: Theme.of(context).textTheme.titleMedium
                      ?.copyWith(fontWeight: FontWeight.w700),
                ),
              ),
              if (trailing != null) ...[
                const SizedBox(width: 12),
                trailing,
              ],
            ],
          ),
          const SizedBox(height: 12),
          ...content,
        ],
      ),
    ),
  );

  Widget _field(String label, String? value) => Padding(
    padding: const EdgeInsets.only(bottom: 10),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: const TextStyle(fontWeight: FontWeight.w600)),
        const SizedBox(height: 2),
        Text(value == null || value.trim().isEmpty ? 'Not provided' : value),
      ],
    ),
  );

  Widget _businessFormContent({bool editing = false}) => Form(
    key: editing ? _editBusinessForm : _businessForm,
    autovalidateMode: AutovalidateMode.onUserInteraction,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (editing)
          const Text(
            'Business identity or service area changes may require another '
            'Admin review. Your map pin is changed separately.',
          )
        else
          const Text(
            'Create the garage business profile associated with '
            'your verified Provider account. This does not approve the '
            'business for matching.',
          ),
        const SizedBox(height: 14),
        _input(_businessName, 'Garage business name', max: 150),
        _input(_phone, 'Garage contact number', max: 20),
        _input(_address, 'Full business address', max: 400, lines: 2),
        _input(_area, 'City or area', max: 100),
        TextFormField(
          controller: _radius,
          key: const Key('provider_business_radius'),
          keyboardType: TextInputType.number,
          decoration: const InputDecoration(
            labelText: 'Service radius (km, 1–100)',
            border: OutlineInputBorder(),
          ),
          validator: (value) {
            final number = int.tryParse(value?.trim() ?? '');
            if (number == null || number < 1 || number > 100) {
              return 'Enter a whole number between 1 and 100.';
            }
            return null;
          },
        ),
        const SizedBox(height: 12),
        _input(
          _description,
          'Description (optional)',
          max: 500,
          lines: 3,
          isRequired: false,
        ),
        if (editing) ...[
          FilledButton.icon(
            key: const Key('provider_save_business_changes_button'),
            onPressed: _busy || _businessEditRetryBlocked
                ? null
                : _saveBusinessChanges,
            icon: const Icon(Icons.save_outlined),
            label: const Text('Save garage changes'),
          ),
          TextButton(
            key: const Key('provider_cancel_business_edit_button'),
            onPressed: _busy ? null : _cancelEditingBusiness,
            child: const Text('Cancel editing'),
          ),
        ] else
          FilledButton.icon(
            key: const Key('provider_create_business_button'),
            onPressed: _busy || _businessCreateRetryBlocked
                ? null
                : _createBusiness,
            icon: const Icon(Icons.business_outlined),
            label: const Text('Complete business setup'),
          ),
      ],
    ),
  );

  Widget _input(
    TextEditingController controller,
    String label, {
    required int max,
    int lines = 1,
    bool isRequired = true,
  }) => Padding(
    padding: const EdgeInsets.only(bottom: 12),
    child: TextFormField(
      controller: controller,
      maxLength: max,
      maxLines: lines,
      decoration: InputDecoration(
        border: const OutlineInputBorder(),
        labelText: label,
      ),
      validator: (value) =>
          isRequired && (value == null || value.trim().isEmpty)
          ? 'Enter $label.'
          : null,
    ),
  );

  Widget _overview() {
    final business = _business;
    if (business == null) {
      return _section('Set up your garage', [_businessFormContent()]);
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _section('Garage profile', [
          if (_editingBusiness)
            _businessFormContent(editing: true)
          else ...[
            _field('Business name', business.name),
            _field('Contact', business.contactNumber),
            _field('Address', business.address),
            _field('Area', business.area),
            _field('Service radius', '${business.serviceRadiusKm} km'),
            if (business.description.trim().isNotEmpty)
              _field('Description', business.description),
            OutlinedButton.icon(
              key: const Key('provider_edit_business_details_button'),
              onPressed: _busy ? null : _startEditingBusiness,
              icon: const Icon(Icons.edit_outlined),
              label: const Text('Edit garage details'),
            ),
          ],
          _field('Business active', business.isActive ? 'Yes' : 'No'),
          if (business.hasLocation) ...[
            BreakdownLocationPanel(
              title: 'Garage location',
              location: business.locationLabel.trim().isEmpty
                  ? 'Saved pin (place name unavailable)'
                  : business.locationLabel,
              locationKey: const Key('provider_saved_location_label'),
            ),
            const SizedBox(height: 6),
            Text(
              'GPS: ${business.latitude!.toStringAsFixed(6)}, '
              '${business.longitude!.toStringAsFixed(6)}',
              key: const Key('provider_saved_location_coordinates'),
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 10),
          ] else
            const BreakdownLocationPanel(
              title: 'Garage location',
              location: 'Not selected',
            ),
          OutlinedButton.icon(
            key: const Key('provider_edit_location_button'),
            onPressed: _busy
                ? null
                : () => setState(() => _locationOpen = !_locationOpen),
            icon: const Icon(Icons.place_outlined),
            label: Text(
              _locationOpen
                  ? 'Close location map'
                  : business.hasLocation
                  ? 'Correct location pin'
                  : 'Choose garage location',
            ),
          ),
          if (_locationOpen) ...[
            const SizedBox(height: 12),
            ProviderBusinessLocationPicker(
              key: ValueKey('garage-pin:${business.id}'),
              isSessionCurrent: () => _current,
              initialLatitude: business.latitude,
              initialLongitude: business.longitude,
              initialLocationLabel: business.locationLabel,
              onConfirmed: (pin) => unawaited(_saveLocation(pin)),
            ),
          ],
        ]),
        _section('Availability', [_availabilityControl(business, home: false)]),
        const SizedBox(height: 8),
        KeyedSubtree(key: _capabilitiesSectionKey, child: _capabilitiesPage()),
      ],
    );
  }

  Future<void> _openBreakdownMap(ProviderJob job) async {
    if (!_current || _busy || !job.isAssigned) {
      return;
    }
    final latitude = job.latitude;
    final longitude = job.longitude;

    if (latitude == null || longitude == null) {
      setState(() {
        _message = 'The assigned breakdown location is unavailable.';
      });
      return;
    }

    final opened = await openBreakdownInMaps(latitude, longitude);
    if (!_current || opened) {
      return;
    }
    setState(
      () => _message = 'Could not open a maps application. Check that a map app is installed.',
    );
  }

  void _toggleOfferDetails(int matchId) {
    if (!_current || _busy) {
      return;
    }
    setState(() {
      if (!_expandedOfferIds.add(matchId)) {
        _expandedOfferIds.remove(matchId);
      }
    });
  }

  void _toggleJobDetails(int jobId) {
    if (!_current || _busy) {
      return;
    }
    setState(() {
      if (!_expandedJobIds.add(jobId)) {
        _expandedJobIds.remove(jobId);
      }
    });
  }

  // Only jobs returned as assignments display contact details. Incoming
  // offers always use _jobSummary(..., assigned: false) and remain private.
  Future<void> _openDriverDialer(ProviderJob job) async {
    if (!_current || _busy || !job.isAssigned) return;
    if (normalizeDialablePhoneNumber(job.driverPhone) == null) return;

    // Launches the Phone app with a prefilled number. No call is placed
    // automatically, and no CALL_PHONE permission is requested.
    final opened = await openPhoneDialer(job.driverPhone);
    if (!_current || opened) return;

    setState(() {
      _message =
          'Could not open the Phone app for this number. '
          'Check that a dialer is installed on your device.';
    });
  }

  // The provider sees the same mechanic contact presentation as the Driver.
  // The Phone app opens with a prefilled number; no call starts automatically.
  Future<void> _openMechanicDialer(ProviderJob job) async {
    if (!_current || _busy || !job.isAssigned) return;
    final phone = job.assignedMechanic?.phone.trim();
    if (phone == null || normalizeDialablePhoneNumber(phone) == null) return;

    final opened = await openPhoneDialer(phone);
    if (!_current || opened) return;
    setState(() {
      _message = 'Could not open the Phone app for this number. '
          'Check that a dialer is installed on your device.';
    });
  }

  Widget _driverIdentity(ProviderJob job) {
    final phone = job.driverPhone?.trim() ?? '';
    final canDial = normalizeDialablePhoneNumber(phone) != null;

    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        RequestProfilePhoto(
          imageUrl: job.driverProfileImageUrl,
          displayName: job.driverName ?? 'Driver',
          semanticLabel: 'Accepted driver profile photo',
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                job.driverName ?? 'Name not provided',
                style: Theme.of(context).textTheme.titleSmall
                    ?.copyWith(fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 2),
              if (canDial)
                Tooltip(
                  message: 'Open Phone app for $phone',
                  child: TextButton.icon(
                    key: Key('provider_call_driver_${job.id}'),
                    onPressed: _busy
                        ? null
                        : () => unawaited(_openDriverDialer(job)),
                    style: TextButton.styleFrom(
                      alignment: Alignment.centerLeft,
                      minimumSize: const Size(0, 48),
                      padding: const EdgeInsets.symmetric(vertical: 6),
                    ),
                    icon: const Icon(Icons.call_outlined, size: 19),
                    label: Text(phone, softWrap: true),
                  ),
                )
              else
                Text(
                  'Phone number unavailable',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _jobSummary(
    ProviderJob job, {
    String? distanceKm,
    bool assigned = false,
    bool showVehicle = true,
  }) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      if (showVehicle) _field('Vehicle', job.vehicle),
      RequestEssentialsCard(
        items: [
          RequestEssentialItem(
            label: 'Issue',
            value: job.category,
            icon: Icons.info_outline,
          ),
          RequestEssentialItem(
            label: 'Problem',
            value: job.issueDescription.trim().isEmpty
                ? 'Not specified'
                : job.issueDescription,
            icon: Icons.report_problem_outlined,
          ),
          RequestEssentialItem(
            label: 'Assistance',
            value: switch (job.assistanceType) {
              'assessment' => 'Roadside assistance',
              'recovery' => 'Recovery / towing',
              _ => 'Not recorded',
            },
            icon: Icons.build_outlined,
          ),
          if (assigned)
            RequestEssentialItem(
              label: 'Landmark',
              value: job.breakdownAddress,
              icon: Icons.place_outlined,
            ),
        ],
      ),
      const SizedBox(height: 12),
      if (distanceKm != null) _field('Distance at matching', '$distanceKm km'),
      _urgencyField(job.urgency),
      if (assigned) ...[
        BreakdownLocationPanel(location: job.place),
        const SizedBox(height: 12),
        if (job.safetyWarning.trim().isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.warning_amber_rounded,
                    color: Theme.of(context).colorScheme.error, size: 20),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Review safety guidance in Show details before starting work.',
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
          ),
        const SizedBox(height: 10),
        _driverIdentity(job),
      ],
    ],
  );

  // Same urgency chip on both Driver and Provider screens.
  Widget _urgencyField(String? value) => RequestUrgencyBadge(value: value);

  Widget _jobInfo(
    ProviderJob job, {
    required bool assigned,
    bool showCoreDetails = true,
    bool showDriverIdentity = true,
  }) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      if (showCoreDetails) ...[
        _field('Vehicle', job.vehicle),
        _field('Issue', job.category),
        _field('Reported problem', job.issueDescription),
      ],
      RequestGuidance(
        title: 'Suggested next steps',
        fullText: job.recommendedAction,
        expansionKey: Key('provider_full_action_${job.id}'),
      ),
      // Full safety guidance is available under Show details. The main
      // assigned-job card retains a visible warning before progression.
      if (assigned && job.safetyWarning.trim().isNotEmpty)
        RequestGuidance(
          title: 'Safety guidance',
          fullText: job.safetyWarning,
          safety: true,
          important: job.urgency.toLowerCase() == 'high' ||
              job.urgency.toLowerCase() == 'emergency',
          expansionKey: Key('provider_full_warning_${job.id}'),
        ),
      if (assigned) ...[
        if (job.driverNotes.trim().isNotEmpty)
          _field('Driver notes', job.driverNotes),
      ] else
        const Padding(
          padding: EdgeInsets.symmetric(vertical: 8),
          child: Text(
            'Exact breakdown location and Driver contact details '
            'are shared only after acceptance.',
          ),
        ),
      if (assigned && showDriverIdentity) ...[
        const Divider(),
        _driverIdentity(job),
      ],
      if (assigned && job.providerNotes.trim().isNotEmpty) ...[
        const Divider(),
        _field('Garage notes', job.providerNotes),
      ],
    ],
  );

  /// Incoming offers: one actionable preliminary result and complete safety
  /// instructions. This is not a confirmed diagnosis or driving clearance.
  Widget _incomingAssessment(ProviderJob job) {
    final theme = Theme.of(context);
    final safetyText = <String>{
      job.safetyWarning.trim(),
      job.recommendedAction.trim(),
    }.where((text) => text.isNotEmpty).join('\n\n');
    final assessment = switch (job.assessmentMode) {
      'structured' => job.preliminaryAssessment,
      'skipped' =>
        'Troubleshooting was skipped. No preliminary assessment was completed.',
      _ =>
        'A structured preliminary assessment is not recorded for this request.',
    };

    return Padding(
      key: Key('provider_offer_assessment_${job.id}'),
      padding: const EdgeInsets.symmetric(vertical: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Semantics(
            header: true,
            child: Text(
              'Preliminary assessment',
              style: theme.textTheme.titleSmall?.copyWith(
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          const SizedBox(height: 6),
          Text(
            assessment,
            key: Key('provider_preliminary_assessment_${job.id}'),
          ),
          if (job.assessmentMode == 'structured') ...[
            const SizedBox(height: 6),
            const Text(
              'Rule-based guidance only—not a confirmed mechanical '
              'diagnosis or confirmation that driving is safe.',
            ),
          ],
          if (safetyText.isNotEmpty) ...[
            const SizedBox(height: 12),
            RequestGuidance(
              title: 'Safety and handling information',
              fullText: safetyText,
              safety: true,
              important: true,
              expansionKey: Key('provider_offer_full_safety_${job.id}'),
            ),
          ],
        ],
      ),
    );
  }

  Widget _offersPage() {
    if (_business == null) {
      return const Text('Complete your garage business setup first.');
    }
    if (_offers.isEmpty) {
      return _section('Incoming offers', [
        const Text('No new offers. We’ll check again automatically.'),
      ]);
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Text(
          'Driver contact details appear after acceptance.',
        ),
        const SizedBox(height: 12),
        for (final offer in _offers)
          _section('Incoming assistance offer', [
            _jobSummary(offer.job, distanceKm: offer.distanceKm),
            _incomingAssessment(offer.job),
            const SizedBox(height: 8),
            OutlinedButton.icon(
              key: Key('provider_offer_toggle_details_${offer.matchId}'),
              onPressed: _busy
                  ? null
                  : () => _toggleOfferDetails(offer.matchId),
              icon: Icon(
                _expandedOfferIds.contains(offer.matchId)
                    ? Icons.expand_less
                    : Icons.expand_more,
              ),
              label: Text(
                _expandedOfferIds.contains(offer.matchId)
                    ? 'Hide details'
                    : 'Show details',
              ),
            ),
            if (_expandedOfferIds.contains(offer.matchId)) ...[
              const SizedBox(height: 12),
              const Text(
                'Exact breakdown location and Driver contact details '
                'are shared only after acceptance.',
              ),
            ],
            const SizedBox(height: 8),
            OutlinedButton.icon(
              key: Key('provider_reject_offer_${offer.matchId}'),
              onPressed:
                  _busy || _attempted.contains('offer:${offer.matchId}:reject')
                  ? null
                  : () => unawaited(_respondOffer(offer, false)),
              icon: const Icon(Icons.close),
              label: const Text('Decline offer'),
            ),
            const SizedBox(height: 8),
            if (offer.job.assistanceType == 'recovery')
              const Text(
                'Recovery requires a qualified towing service; this prototype'
                ' does not dispatch one.',
              ),
            FilledButton.icon(
              key: Key('provider_accept_offer_${offer.matchId}'),
              onPressed:
                  _busy ||
                      offer.job.assistanceType == 'recovery' ||
                      _attempted.contains('offer:${offer.matchId}:accept')
                  ? null
                  : () => unawaited(_respondOffer(offer, true)),
              icon: const Icon(Icons.check),
              label: const Text('Accept job'),
            ),
          ], trailing: RequestVehicleIcon(
            key: Key('provider_offer_vehicle_icon_${offer.matchId}'),
            vehicleType: offer.job.vehicleType,
          )),
      ],
    );
  }

  // Match the Driver's status-chip shape, type size and color mapping.
  // Labels still come from the authoritative server/payment state.
  Widget _jobStatusBadge(ProviderJob job) {
    final label = job.status == 'completed'
        ? _completedPaymentLabel(job)
        : job.statusLabel;
    final theme = Theme.of(context);
    final (background, foreground, border) =
        requestProgressStatusColors(job.status) ??
        (switch (label.toLowerCase()) {
      'payment verified' || 'paid' => (
        const Color(0xFFDFF4E6),
        const Color(0xFF155D35),
        const Color(0xFF9DCEAC),
      ),
      'cancelled' || 'canceled' => (
        const Color(0xFFFCE6EA),
        const Color(0xFF94263A),
        const Color(0xFFE8ADB7),
      ),
      'payment pending' => (
        const Color(0xFFFFF1D9),
        const Color(0xFF78500B),
        const Color(0xFFE9C785),
      ),
      'payment unavailable' => (
        const Color(0xFFF2E8F7),
        const Color(0xFF674078),
        const Color(0xFFD0B4DC),
      ),
      'no payment required' => (
        const Color(0xFFE5F3ED),
        const Color(0xFF265E4E),
        const Color(0xFFAACDBD),
      ),
      _ => (
        theme.colorScheme.surfaceContainerHigh,
        theme.colorScheme.onSurface,
        theme.colorScheme.outlineVariant,
      ),
    });
    return Align(
      alignment: AlignmentDirectional.centerStart,
      child: Chip(
        key: Key('provider_job_status_badge_${job.id}'),
        label: Text(label, softWrap: true),
        backgroundColor: background,
        labelStyle: TextStyle(
          color: foreground,
          fontWeight: FontWeight.w700,
        ),
        side: BorderSide(color: border),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        visualDensity: VisualDensity.compact,
      ),
    );
  }

  // Historical mechanic contact stays accessible in Done > Show details.
  // A completed job never exposes the tracking URL or an Edit action here.
  Widget _completedMechanicContact(ProviderJob job) {
    final mechanic = job.assignedMechanic;
    if (job.status != 'completed' || mechanic == null) {
      return const SizedBox.shrink();
    }
    final canDial = normalizeDialablePhoneNumber(mechanic.phone) != null;
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Divider(height: 24),
        Text(
          'Assigned Mechanic',
          style: theme.textTheme.titleMedium,
        ),
        const SizedBox(height: 8),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            CircleAvatar(
              radius: 21,
              backgroundColor: theme.colorScheme.primaryContainer,
              child: Icon(
                Icons.engineering_outlined,
                color: theme.colorScheme.onPrimaryContainer,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    mechanic.name,
                    key: Key('provider_completed_mechanic_name_${job.id}'),
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 2),
                  if (canDial)
                    Tooltip(
                      message: 'Open Phone app for ${mechanic.phone}',
                      child: TextButton.icon(
                        key: Key('provider_completed_call_mechanic_${job.id}'),
                        onPressed: _busy
                            ? null
                            : () => unawaited(_openMechanicDialer(job)),
                        style: TextButton.styleFrom(
                          alignment: Alignment.centerLeft,
                          minimumSize: const Size(0, 48),
                          padding: const EdgeInsets.symmetric(vertical: 6),
                        ),
                        icon: const Icon(Icons.call_outlined, size: 19),
                        label: Text(
                          mechanic.phone,
                          key: Key('provider_completed_mechanic_phone_${job.id}'),
                          softWrap: true,
                        ),
                      ),
                    )
                  else
                    Text(
                      mechanic.phone,
                      key: Key('provider_completed_mechanic_phone_${job.id}'),
                    ),
                ],
              ),
            ),
          ],
        ),
      ],
    );
  }

  String _completedPaymentLabel(ProviderJob job) => switch (job.paymentStatus) {
    'paid' => 'Payment verified',
    'pending' => 'Payment pending',
    'no_charge' => 'No payment required',
    _ => 'Payment unavailable',
  };

  Widget _jobsPage({required bool completed}) {
    if (_business == null) {
      return const Text('Complete your garage business setup first.');
    }
    final filteredJobs = _jobs
        .where((job) => (job.status == 'completed') == completed)
        .toList(growable: false);
    // Keep existing server order within each group. Completed jobs needing
    // payment attention appear before verified and no-charge jobs.
    final jobs = completed
        ? <ProviderJob>[
            ...filteredJobs.where((job) => job.paymentStatus == 'pending'),
            ...filteredJobs.where((job) => job.paymentStatus == 'unavailable'),
            ...filteredJobs.where((job) => job.paymentStatus == 'no_charge'),
            ...filteredJobs.where((job) => job.paymentStatus == 'paid'),
          ]
        : filteredJobs;
    if (jobs.isEmpty) {
      return _section(completed ? 'Completed jobs' : 'Active jobs', [
        Text(
          completed
              ? 'No completed jobs yet.'
              : 'No active jobs. Accepted offers will appear here.',
        ),
      ]);
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!completed) ...[
          const Text('Update progress for accepted jobs.'),
          const SizedBox(height: 12),
        ],
        for (final job in jobs)
          _section(
            job.status == 'completed' ? 'Completed job' : 'Assigned job',
            [
              _jobStatusBadge(job),
              const SizedBox(height: 12),
              if (completed && job.paymentStatus == 'paid') ...[
                // Keep verified paid jobs compact. Full read-only details
                // remain available when the operator expands this card.
                _field('Vehicle', job.vehicle),
                if (job.finalCharge != null)
                  _field('Final service charge', 'LKR ${job.finalCharge}'),
              ] else
                _jobSummary(job, assigned: true),
              const SizedBox(height: 8),
              OutlinedButton.icon(
                key: Key('provider_job_toggle_details_${job.id}'),
                onPressed: _busy ? null : () => _toggleJobDetails(job.id),
                icon: Icon(
                  _expandedJobIds.contains(job.id)
                      ? Icons.expand_less
                      : Icons.expand_more,
                ),
                label: Text(
                  _expandedJobIds.contains(job.id)
                      ? 'Hide details'
                      : 'Show details',
                ),
              ),
              if (_expandedJobIds.contains(job.id)) ...[
                const SizedBox(height: 10),
                if (completed && job.paymentStatus == 'paid') ...[
                  _jobSummary(job, assigned: true, showVehicle: false),
                  const SizedBox(height: 8),
                ],
                _jobInfo(
                  job,
                  assigned: true,
                  showCoreDetails: false,
                  showDriverIdentity: false,
                ),
                if (completed && job.assignedMechanic != null)
                  _completedMechanicContact(job),
                if (completed && job.paymentStatus == 'paid') ...[
                  const Divider(),
                  _field('Charge revision', '${job.chargeRevision}'),
                  _field('Work summary', job.workSummary),
                  _field('Payment status', _completedPaymentLabel(job)),
                  _field('Payment method', 'Online card'),
                ],
              ],
              const SizedBox(height: 8),
              if (!completed &&
                  const {
                    'accepted', 'on_the_way', 'arrived', 'in_progress',
                  }.contains(job.status)) ...[
                const Divider(height: 24),
                Text(
                  'Assigned Mechanic',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                const SizedBox(height: 8),
                if (job.assignedMechanic == null)
                  const Text(
                    'Add mechanic details before marking On the way.',
                  )
                else ...[
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      CircleAvatar(
                        radius: 21,
                        backgroundColor: Theme.of(context).colorScheme.primaryContainer,
                        child: Icon(
                          Icons.engineering_outlined,
                          color: Theme.of(context).colorScheme.onPrimaryContainer,
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              job.assignedMechanic!.name,
                              key: Key('provider_assigned_mechanic_name_${job.id}'),
                              style: Theme.of(context).textTheme.titleSmall
                                  ?.copyWith(fontWeight: FontWeight.w700),
                            ),
                            const SizedBox(height: 2),
                            if (normalizeDialablePhoneNumber(
                                  job.assignedMechanic!.phone,
                                ) != null)
                              Tooltip(
                                message: 'Open Phone app for ${job.assignedMechanic!.phone}',
                                child: TextButton.icon(
                                  key: Key('provider_call_mechanic_${job.id}'),
                                  onPressed: _busy
                                      ? null
                                      : () => unawaited(_openMechanicDialer(job)),
                                  style: TextButton.styleFrom(
                                    alignment: Alignment.centerLeft,
                                    minimumSize: const Size(0, 48),
                                    padding: const EdgeInsets.symmetric(vertical: 6),
                                  ),
                                  icon: const Icon(Icons.call_outlined, size: 19),
                                  label: Text(
                                    job.assignedMechanic!.phone,
                                    key: Key('provider_assigned_mechanic_phone_${job.id}'),
                                    softWrap: true,
                                  ),
                                ),
                              )
                            else
                              Text(
                                job.assignedMechanic!.phone,
                                key: Key('provider_assigned_mechanic_phone_${job.id}'),
                              ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    'Google Maps sharing link saved',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ],
                const SizedBox(height: 12),
                OutlinedButton.icon(
                  key: Key('provider_edit_mechanic_${job.id}'),
                  onPressed: _busy || _attempted.contains(
                    'mechanic:${job.id}:${job.assignedMechanic?.phone ?? 'new'}:${job.status}',
                  ) ? null : () => unawaited(_editAssignedMechanic(job)),
                  icon: Icon(job.assignedMechanic == null
                      ? Icons.person_add_alt_1_outlined
                      : Icons.edit_outlined),
                  label: Text(job.assignedMechanic == null
                      ? 'Add Mechanic Details'
                      : 'Edit Mechanic Details'),
                ),
                const SizedBox(height: 16),
              ],
              if (!completed) ...[
                const SizedBox(height: 10),
                OutlinedButton.icon(
                  key: Key('provider_job_open_map_${job.id}'),
                  onPressed: _busy
                      ? null
                      : () => unawaited(_openBreakdownMap(job)),
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size.fromHeight(48),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 12,
                    ),
                  ),
                  icon: const Icon(Icons.map_outlined),
                  label: const Text('Open breakdown in Maps'),
                ),
              ],
              if (!completed && job.nextStatus != null)
                const SizedBox(height: 20),
              if (job.finalCharge != null &&
                  !(completed && job.paymentStatus == 'paid')) ...[
                const Divider(),
                _field('Final service charge', 'LKR ${job.finalCharge}'),
                _field('Charge revision', '${job.chargeRevision}'),
                _field('Work summary', job.workSummary),
              ],
              if (job.status == 'awaiting_driver_confirmation') ...[
                const Text(
                  'Waiting for Driver to confirm the charge and work summary. '
                  'Payment is not verified.',
                ),
                const SizedBox(height: 8),
                OutlinedButton.icon(
                  key: Key('provider_correct_charge_${job.id}'),
                  onPressed:
                      _busy ||
                          _attempted.contains(
                            'correct:${job.id}:${job.chargeRevision}',
                          )
                      ? null
                      : () => unawaited(_correct(job)),
                  icon: const Icon(Icons.edit_note),
                  label: const Text('Correct charge (reason required)'),
                ),
              ] else if (job.status == 'completed' &&
                  job.paymentStatus != 'paid') ...[
                _field('Payment status', _completedPaymentLabel(job)),
                if (job.paymentStatus == 'pending')
                  const Text(
                    'Driver confirmed the work. Payment is still pending verification. '
                    'The service charge is locked.',
                  )
                else if (job.paymentStatus == 'no_charge')
                  const Text(
                    'No online payment is required. The service charge is locked.',
                  )
                else
                  const Text(
                    'Payment status unavailable. Verify with the server or an '
                    'administrator before treating this as paid.',
                  ),
              ] else if (job.nextStatus != null) ...[
                FilledButton.icon(
                  key: Key('provider_advance_job_${job.id}'),
                  onPressed:
                      _busy ||
                          _attempted.contains('job:${job.id}:${job.status}')
                      ? null
                      : () => unawaited(_advance(job)),
                  icon: const Icon(Icons.arrow_forward),
                  label: Text(job.nextLabel),
                ),
              ],
            ],
            trailing: RequestVehicleIcon(
              key: Key('provider_job_vehicle_icon_${job.id}'),
              vehicleType: job.vehicleType,
            ),
          ),
      ],
    );
  }

  String _displayMake(String key) {
    for (final choice
        in _capabilityOptions?.makes ?? const <ProviderOption>[]) {
      if (choice.value == key) return choice.label;
    }
    const abbreviations = {
      'bmw',
      'byd',
      'dfsk',
      'jac',
      'kia',
      'ktm',
      'mg',
      'tvs',
    };
    return key
        .split('_')
        .map((word) {
          if (abbreviations.contains(word)) return word.toUpperCase();
          if (word.isEmpty) return word;
          return '${word[0].toUpperCase()}${word.substring(1)}';
        })
        .join(' ');
  }

  Widget _capabilitiesPage() {
    if (_business == null) {
      return const Text('Complete your garage business setup first.');
    }
    String labelList(List<String> values) => values.isEmpty
        ? 'Not declared'
        : values
              .map((v) {
                if (v.isEmpty) return v;
                return '${v[0].toUpperCase()}${v.substring(1)}';
              })
              .join(', ');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _section('Garage capabilities', [
          const Text(
            'Only declare vehicles and issues your garage can actually assess. '
            'A grouped declaration applies to every selected combination. '
            'Use separate declarations when your coverage differs.',
          ),
          const SizedBox(height: 12),
          if (_categoryCatalogLoading) const LinearProgressIndicator(),
          if (_catalogError != null)
            Text(_catalogError!, key: const Key('provider_category_error')),
          if (!_categoryCatalogLoaded)
            OutlinedButton.icon(
              onPressed: _busy || _categoryCatalogLoading
                  ? null
                  : () => unawaited(_loadCategoryCatalog()),
              icon: const Icon(Icons.refresh),
              label: const Text('Load issue categories'),
            ),
          if (_categoryCatalogLoaded && _categories.isNotEmpty)
            FilledButton.icon(
              key: const Key('provider_add_capability_button'),
              onPressed:
                  _busy ||
                      _attempted.contains('batch-capability:${_business!.id}')
                  ? null
                  : () => unawaited(_addCapability()),
              icon: const Icon(Icons.add),
              label: const Text('Declare capabilities'),
            ),
          if (_categoryCatalogLoaded && _categories.isEmpty)
            const Text('No issue categories are available for selection.'),
        ]),
        if (_capabilities.isEmpty)
          _section('Saved capabilities', [
            const Text('No garage capabilities have been saved yet.'),
          ]),
        for (final item in _capabilities)
          _section(item.categoryName, [
            _field('Vehicle type', item.vehicleTypeLabel),
            _field(
              'Supported makes',
              item.supportsAllMakes
                  ? 'All recognized makes'
                  : item.supportedMakes.isEmpty
                  ? 'Not declared — edit to complete'
                  : item.supportedMakes.map(_displayMake).join(', '),
            ),
            _field('Fuel types', labelList(item.fuelTypes)),
            if (item.faultAreaName != null)
              _field('Specific fault area', item.faultAreaName),
            if (item.notes.trim().isNotEmpty)
              _field('Notes', item.notes.trim()),
            OutlinedButton.icon(
              key: Key('provider_edit_capability_${item.id}'),
              onPressed:
                  _busy || _attempted.contains('edit-capability:${item.id}')
                  ? null
                  : () => unawaited(_editCapability(item)),
              icon: const Icon(Icons.edit_outlined),
              label: const Text('Edit service coverage'),
            ),
            SwitchListTile.adaptive(
              key: Key('provider_capability_active_${item.id}'),
              contentPadding: EdgeInsets.zero,
              title: const Text('Active'),
              subtitle: const Text('Include in new matches'),
              value: item.isActive,
              onChanged:
                  _busy ||
                      _attempted.contains(
                        'capability:${item.id}:${item.isActive}',
                      )
                  ? null
                  : (enabled) => unawaited(_changeCapability(item, enabled)),
            ),
          ]),
      ],
    );
  }

  Widget _activityMetric(
    String label,
    int value,
    IconData icon, {
    required String keyName,
    required VoidCallback onTap,
    required Color tileColor,
    required Color accentColor,
  }) => Expanded(
    child: Card(
      clipBehavior: Clip.antiAlias,
      margin: EdgeInsets.zero,
      color: tileColor,
      elevation: 3.5,
      shadowColor: accentColor.withValues(alpha: 0.24),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(17),
        side: BorderSide(color: accentColor.withValues(alpha: 0.27)),
      ),
      child: InkWell(
        key: Key(keyName),
        onTap: _busy ? null : onTap,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 126),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 14),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(icon, color: accentColor, size: 26),
                const SizedBox(height: 8),
                Text(
                  '$value',
                  style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                    color: const Color(0xFF193B44),
                  ),
                ),
                const SizedBox(height: 4),
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Flexible(
                      child: Text(
                        label,
                        textAlign: TextAlign.center,
                        softWrap: true,
                        style: Theme.of(context).textTheme.labelMedium?.copyWith(
                          color: const Color(0xFF193B44),
                        ),
                      ),
                    ),
                    Icon(Icons.chevron_right, size: 16, color: accentColor),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );

  Widget _homePage() {
    final business = _business;
    if (business == null) {
      return _section('Set up your garage', [
        const Text(
          'Add your garage details, location and services to get started.',
        ),
        const SizedBox(height: 12),
        FilledButton.icon(
          key: const Key('provider_open_business_setup_button'),
          onPressed: _busy ? null : () => _navigateTo(2),
          icon: const Icon(Icons.storefront_outlined),
          label: const Text('Set up my garage'),
        ),
      ]);
    }

    final activeJobs = _jobs.where((j) => j.status != 'completed').length;
    final completedJobs = _jobs.where((j) => j.status == 'completed').length;
    final setupComplete = business.readiness?.setupComplete ?? false;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _section('Garage status', [
          Text(business.name, style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 10),
          _availabilityControl(business, home: true),
          if (!setupComplete) ...[
            const SizedBox(height: 8),
            OutlinedButton.icon(
              key: const Key('provider_continue_garage_setup_button'),
              onPressed: _busy ? null : () => _navigateTo(2),
              icon: const Icon(Icons.settings_outlined),
              label: const Text('Continue garage setup'),
            ),
          ],
        ]),
        _section('Activity', [
          Row(
            children: [
              _activityMetric(
                'New offers',
                _offers.length,
                Icons.markunread_mailbox_outlined,
                keyName: 'provider_activity_new_offers_tile',
                onTap: () => _openActivityDestination(1, jobsSection: 0),
                tileColor: const Color(0xFFE1F1FF),
                accentColor: const Color(0xFF236EAE),
              ),
              const SizedBox(width: 12),
              _activityMetric(
                'Active jobs',
                activeJobs,
                Icons.build_circle_outlined,
                keyName: 'provider_activity_active_jobs_tile',
                onTap: () => _openActivityDestination(1, jobsSection: 1),
                tileColor: const Color(0xFFDDF7F5),
                accentColor: const Color(0xFF0B716B),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              _activityMetric(
                'Work finished',
                completedJobs,
                Icons.task_alt_outlined,
                keyName: 'provider_activity_completed_tile',
                onTap: () => _openActivityDestination(1, jobsSection: 2),
                tileColor: const Color(0xFFE1F8E9),
                accentColor: const Color(0xFF24754D),
              ),
              const SizedBox(width: 12),
              _activityMetric(
                'Capabilities',
                _capabilities.length,
                Icons.handyman_outlined,
                keyName: 'provider_activity_capabilities_tile',
                onTap: () =>
                    _openActivityDestination(2, focusCapabilities: true),
                tileColor: const Color(0xFFF0EAFF),
                accentColor: const Color(0xFF67519D),
              ),
            ],
          ),
        ]),
        if (_offers.isNotEmpty)
          _section('New requests need your attention', [
            Text('${_offers.length} offer(s) ready to review.'),
            const SizedBox(height: 8),
            OutlinedButton(
              onPressed: _busy ? null : () => _navigateTo(1),
              child: const Text('Review new offers'),
            ),
          ]),
      ],
    );
  }

  Widget _jobsHub() {
    if (_business == null) {
      return _section('Jobs', [
        const Text('Complete garage setup to receive matching offers.'),
        OutlinedButton.icon(
          onPressed: _busy ? null : () => _navigateTo(2),
          icon: const Icon(Icons.storefront_outlined),
          label: const Text('Go to Garage'),
        ),
      ]);
    }
    final activeCount = _jobs.where((j) => j.status != 'completed').length;
    final completedCount = _jobs.where((j) => j.status == 'completed').length;
    return DefaultTabController(
      // Recreate the controller when switching Jobs sections programmatically
      // so the highlighted tab stays in sync with the displayed cards.
      key: ValueKey('provider_jobs_section_$_jobTab'),
      length: 3,
      initialIndex: _jobTab,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TabBar(
            key: const Key('provider_jobs_tab_bar'),
            onTap: (value) => setState(() => _jobTab = value),
            tabs: [
              Tab(text: 'New (${_offers.length})'),
              Tab(text: 'Active ($activeCount)'),
              Tab(text: 'Done ($completedCount)'),
            ],
          ),
          const SizedBox(height: 16),
          switch (_jobTab) {
            0 => _offersPage(),
            1 => _jobsPage(completed: false),
            _ => _jobsPage(completed: true),
          },
        ],
      ),
    );
  }

  Widget _garagePage() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      _overview(),
      if (_business == null)
        const Padding(
          padding: EdgeInsets.only(top: 10),
          child: Text('Complete your garage setup to receive matching offers.'),
        ),
    ],
  );

  Widget _liveContent() {
    final theme = Theme.of(context);
    final page = widget.selectedTab;
    final isHome = page == 0;
    final title = switch (page) {
      1 => 'Jobs',
      2 => 'Garage',
      _ => 'Garage dashboard',
    };
    final icon = switch (page) {
      1 => Icons.assignment_outlined,
      2 => Icons.storefront_outlined,
      _ => Icons.home_repair_service_outlined,
    };
    return ConstrainedBox(
      key: const Key('provider_home_content'),
      constraints: const BoxConstraints(maxWidth: 560),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (isHome) ...[
            // Match the Driver Home introduction without altering the
            // authenticated Provider shell, Jobs or Garage tab content.
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                DecoratedBox(
                  decoration: BoxDecoration(
                    color: theme.colorScheme.primaryContainer,
                    borderRadius: BorderRadius.circular(18),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.all(15),
                    child: ExcludeSemantics(
                      child: Icon(
                        Icons.home_repair_service_outlined,
                        size: 36,
                        color: theme.colorScheme.onPrimaryContainer,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 16),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Semantics(
                        header: true,
                        child: Text(
                          'Garage Home',
                          key: const Key('provider_home_heading'),
                          style: theme.textTheme.headlineSmall?.copyWith(
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                      const SizedBox(height: 5),
                      Text(
                        'Welcome, ${widget.username}',
                        key: const Key('provider_home_welcome'),
                        style: theme.textTheme.bodyLarge?.copyWith(
                          color: theme.colorScheme.onSurface,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 16),
            Row(
              children: [
                Icon(
                  Icons.person_outline,
                  size: 18,
                  color: theme.colorScheme.primary,
                ),
                const SizedBox(width: 7),
                Flexible(
                  child: Text(
                    'Provider Account',
                    key: const Key('provider_home_account_type'),
                    softWrap: true,
                    style: theme.textTheme.labelLarge?.copyWith(
                      color: theme.colorScheme.primary,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ],
            ),
            if (_business != null) ...[
              const SizedBox(height: 14),
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: _business!.isVerified
                        ? const Color(0xFFD7F6E5)
                        : const Color(0xFFFFF0D3),
                    border: Border.all(
                      color: _business!.isVerified
                          ? const Color(0xFF70BD92)
                          : const Color(0xFFD3A359),
                      width: 1.25,
                    ),
                    borderRadius: BorderRadius.circular(20),
                    boxShadow: const [
                      BoxShadow(
                        color: Color(0x260B5D6B),
                        blurRadius: 9,
                        offset: Offset(0, 3),
                      ),
                    ],
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 7,
                    ),
                    child: Wrap(
                      spacing: 7,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Icon(
                          _business!.isVerified
                              ? Icons.verified_outlined
                              : Icons.schedule_outlined,
                          size: 18,
                          color: _business!.isVerified
                              ? const Color(0xFF12633F)
                              : const Color(0xFF87571D),
                        ),
                        Text(
                          _business!.isVerified
                              ? 'Admin approved'
                              : 'Pending admin approval',
                          key: const Key('provider_admin_approval_status'),
                          style: theme.textTheme.labelMedium?.copyWith(
                            fontWeight: FontWeight.w700,
                            color: _business!.isVerified
                                ? const Color(0xFF12633F)
                                : const Color(0xFF87571D),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ] else ...[
            // Preserve the existing headings for Jobs and Garage tabs.
            Row(
              children: [
                Icon(icon, color: theme.colorScheme.primary, size: 30),
                const SizedBox(width: 12),
                Expanded(
                  child: Semantics(
                    header: true,
                    child: Text(
                      title,
                      key: const Key('provider_home_heading'),
                      style: theme.textTheme.headlineSmall?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ],
          const SizedBox(height: 16),
          // Home/Jobs refresh automatically every 15 seconds while foregrounded.
          if (_loading) const LinearProgressIndicator(),
          if (_mutating)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 8),
              child: Center(child: CircularProgressIndicator()),
            ),
          if (_loadError != null)
            Text(_loadError!, key: const Key('provider_load_error')),
          if (_message != null) ...[
            const SizedBox(height: 8),
            Semantics(
              liveRegion: true,
              child: Text(
                _message!,
                key: const Key('provider_action_feedback'),
              ),
            ),
          ],
          if (_loaded) ...[
            const SizedBox(height: 18),
            switch (page) {
              1 => _jobsHub(),
              2 => _garagePage(),
              _ => _homePage(),
            },
          ],
        ],
      ),
    );
  }

  // Original presentation is retained when a standalone widget test creates
  // ProviderHomeScreen(username: ...) without a network-backed service.
  Widget _legacyContent() {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return ConstrainedBox(
      key: const Key('provider_home_content'),
      constraints: const BoxConstraints(maxWidth: 560),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: colors.primaryContainer,
                borderRadius: BorderRadius.circular(20),
              ),
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: ExcludeSemantics(
                  child: Icon(
                    Icons.home_repair_service_outlined,
                    size: 40,
                    color: colors.onPrimaryContainer,
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(height: 24),
          Semantics(
            header: true,
            child: Text(
              'Provider Home',
              key: const Key('provider_home_heading'),
              style: theme.textTheme.headlineMedium?.copyWith(
                fontWeight: FontWeight.w700,
                color: colors.onSurface,
              ),
            ),
          ),
          const SizedBox(height: 12),
          Text(
            'Welcome, ${widget.username}',
            key: const Key('provider_home_welcome'),
            style: theme.textTheme.titleLarge?.copyWith(
              color: colors.onSurface,
            ),
          ),
          const SizedBox(height: 24),
          Container(
            padding: const EdgeInsets.all(20),
            decoration: BoxDecoration(
              color: colors.surface,
              borderRadius: BorderRadius.circular(20),
              border: Border.all(color: colors.outlineVariant),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  'Provider Account',
                  key: const Key('provider_home_account_type'),
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                    color: colors.primary,
                  ),
                ),
                const SizedBox(height: 12),
                Text(
                  'This is your RoadAssist home.',
                  style: theme.textTheme.bodyLarge?.copyWith(
                    color: colors.onSurface,
                  ),
                ),
                const SizedBox(height: 16),
                const Divider(height: 1),
                const SizedBox(height: 16),
                Text(
                  'Provider availability and assistance-request tools '
                  'will be introduced in later phases. They are not '
                  'available from this screen yet.',
                  key: const Key('provider_home_upcoming_message'),
                  style: theme.textTheme.bodyLarge?.copyWith(
                    color: colors.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!(_current)) return const SizedBox.shrink();
    return widget.service == null ? _legacyContent() : _liveContent();
  }

  @override
  void dispose() {
    _liveRefreshTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    final routes = _dialogRoutes.toList(growable: false);
    _dialogRoutes.clear();
    for (final route in routes) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final navigator = route.navigator;
        if (navigator != null && navigator.mounted && route.isActive) {
          navigator.removeRoute(route);
        }
      });
    }
    _businessName.dispose();
    _phone.dispose();
    _address.dispose();
    _area.dispose();
    _radius.dispose();
    _description.dispose();
    super.dispose();
  }
}

class _AssignedMechanicDialog extends StatefulWidget {
  const _AssignedMechanicDialog({required this.job});
  final ProviderJob job;

  @override
  State<_AssignedMechanicDialog> createState() => _AssignedMechanicDialogState();
}

class _AssignedMechanicDialogState extends State<_AssignedMechanicDialog> {
  final _form = GlobalKey<FormState>();
  late final TextEditingController _name;
  late final TextEditingController _phone;
  late final TextEditingController _link;
  bool _consent = false;
  bool _showConsentError = false;

  @override
  void initState() {
    super.initState();
    _name = TextEditingController(text: widget.job.assignedMechanic?.name ?? '');
    _phone = TextEditingController(text: widget.job.assignedMechanic?.phone ?? '');
    _link = TextEditingController(
      text: widget.job.assignedMechanic?.liveLocationUrl ?? '',
    );
  }

  @override
  void dispose() {
    _name.dispose();
    _phone.dispose();
    _link.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    title: Text(widget.job.assignedMechanic == null
        ? 'Assign Mechanic' : 'Edit Mechanic Details'),
    content: Form(
      key: _form,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text('Add the mechanic’s contact and Google Maps '
              'live-location link.'),
          const SizedBox(height: 20),
          TextFormField(
            key: const Key('provider_mechanic_name'),
            controller: _name,
            maxLength: 120,
            textCapitalization: TextCapitalization.words,
            decoration: const InputDecoration(
              labelText: 'Mechanic full name *',
              counterText: '',
              border: OutlineInputBorder(),
            ),
            validator: (value) => (value?.trim().length ?? 0) < 2
                ? "Enter the mechanic's name." : null,
          ),
          const SizedBox(height: 8),
          TextFormField(
            key: const Key('provider_mechanic_phone'),
            controller: _phone,
            maxLength: 25,
            keyboardType: TextInputType.phone,
            decoration: const InputDecoration(
              labelText: 'Mechanic phone number *',
              counterText: '',
              border: OutlineInputBorder(),
            ),
            validator: (value) =>
                !RegExp(r'^\+?[0-9][0-9 ()-]{7,24}$')
                    .hasMatch(value?.trim() ?? '')
                ? 'Enter a valid phone number.' : null,
          ),
          const SizedBox(height: 8),
          TextFormField(
            key: const Key('provider_mechanic_link'),
            controller: _link,
            maxLength: 2048,
            minLines: 2,
            maxLines: 3,
            keyboardType: TextInputType.url,
            decoration: const InputDecoration(
              labelText: 'Google Maps live-location link *',
              counterText: '',
              border: OutlineInputBorder(),
            ),
            validator: (value) {
              final uri = Uri.tryParse(value?.trim() ?? '');
              if (uri == null || uri.scheme != 'https' ||
                  !const {'maps.app.goo.gl', 'maps.google.com',
                    'www.google.com', 'google.com'}.contains(uri.host) ||
                  uri.path.isEmpty || uri.userInfo.isNotEmpty || uri.hasPort) {
                return 'Paste an HTTPS Google Maps sharing link.';
              }
              return null;
            },
          ),
          const SizedBox(height: 12),
          CheckboxListTile(
            key: const Key('provider_mechanic_consent'),
            contentPadding: EdgeInsets.zero,
            controlAffinity: ListTileControlAffinity.leading,
            title: const Text('Mechanic agreed to share their contact '
                'and live location with the driver.'),
            value: _consent,
            onChanged: (value) => setState(() {
              _consent = value == true;
              if (_consent) _showConsentError = false;
            }),
          ),
          if (_showConsentError && !_consent)
            Text(
              'Confirm the mechanic’s consent to continue.',
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
      FilledButton(
        key: const Key('provider_mechanic_save'),
        onPressed: () {
          final validFields = _form.currentState?.validate() ?? false;
          if (!_consent) {
            setState(() => _showConsentError = true);
          }
          if (!_consent || !validFields) return;
          Navigator.pop(context, <String, String>{
            'name': _name.text.trim(),
            'phone': _phone.text.trim(),
            'live_location_url': _link.text.trim(),
          });
        },
        child: const Text('Save Mechanic Details'),
      ),
    ],
  );
}

/// Controllers belong to the dialog route, and are disposed only when its
/// State is actually unmounted (not during its closing animation).
class _ProviderChargeDialog extends StatefulWidget {
  const _ProviderChargeDialog({required this.job, required this.correction});
  final ProviderJob job;
  final bool correction;

  @override
  State<_ProviderChargeDialog> createState() => _ProviderChargeDialogState();
}

class _ProviderChargeDialogState extends State<_ProviderChargeDialog> {
  final _form = GlobalKey<FormState>();
  late final TextEditingController _charge;
  late final TextEditingController _summary;
  final _reason = TextEditingController();

  @override
  void initState() {
    super.initState();
    _charge = TextEditingController(text: widget.job.finalCharge ?? '');
    _summary = TextEditingController(
      text: widget.correction ? widget.job.workSummary : '',
    );
  }

  @override
  void dispose() {
    _charge.dispose();
    _summary.dispose();
    _reason.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      scrollable: true,
      title: Text(
        widget.correction ? 'Correct service charge' : 'Mark work finished',
      ),
      content: Form(
        key: _form,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text(
              'All amounts are in LKR. Enter 0.00 for a genuinely '
              'free service. Never guess a missing amount.',
            ),
            const SizedBox(height: 20),
            TextFormField(
              key: const Key('provider_final_charge_field'),
              controller: _charge,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              maxLength: 11,
              decoration: const InputDecoration(
                border: OutlineInputBorder(),
                labelText: 'Final service charge (LKR)',
              ),
              validator: (value) {
                try {
                  normalizeCharge(value ?? '');
                  return null;
                } on FormatException catch (error) {
                  return error.message;
                }
              },
            ),
            const SizedBox(height: 12),
            if (widget.correction) ...[
              Text('Current work summary: ${widget.job.workSummary}'),
              const SizedBox(height: 12),
              TextFormField(
                key: const Key('provider_correction_reason_field'),
                controller: _reason,
                maxLength: 500,
                minLines: 2,
                maxLines: 4,
                decoration: const InputDecoration(
                  border: OutlineInputBorder(),
                  labelText: 'Reason for charge correction',
                ),
                validator: (value) => value == null || value.trim().isEmpty
                    ? 'A correction reason is required.'
                    : null,
              ),
              const Text('The Driver must review the new amount again.'),
            ] else ...[
              TextFormField(
                key: const Key('provider_work_summary_field'),
                controller: _summary,
                minLines: 2,
                maxLines: 5,
                maxLength: 2000,
                decoration: const InputDecoration(
                  border: OutlineInputBorder(),
                  labelText: 'Work performed',
                ),
                validator: (value) => value == null || value.trim().isEmpty
                    ? 'Describe the completed work.'
                    : null,
              ),
              const SizedBox(height: 12),
              const Text(
                'This records the work as finished, but the '
                'Driver must still review and confirm the charge.',
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Go back'),
        ),
        FilledButton(
          key: const Key('provider_submit_charge_dialog'),
          onPressed: () {
            if (!(_form.currentState?.validate() ?? false)) return;
            Navigator.pop(context, <String, String>{
              'charge': normalizeCharge(_charge.text),
              'summary': _summary.text.trim(),
              'reason': _reason.text.trim(),
            });
          },
          child: Text(
            widget.correction ? 'Save correction' : 'Mark work finished',
          ),
        ),
      ],
    );
  }
}
