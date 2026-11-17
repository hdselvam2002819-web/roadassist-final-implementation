import 'dart:async';

import 'package:flutter/material.dart';

import '../config/api_config.dart';

/// Resolves a Django media URL to our own configured API origin only.
/// Never follow arbitrary third-party URLs supplied in a profile payload.
String? requestProfilePhotoUrl(String? value) {
  if (value == null || value.trim().isEmpty || value.length > 2048) {
    return null;
  }
  final api = Uri.tryParse(ApiConfig.baseUrl);
  final parsed = Uri.tryParse(value.trim());
  if (api == null || parsed == null || !api.hasAuthority) return null;
  if (api.scheme != 'https' && api.scheme != 'http') return null;
  if (parsed.hasFragment || parsed.hasQuery || parsed.userInfo.isNotEmpty) {
    return null;
  }

  Uri image;
  if (!parsed.hasScheme && !parsed.hasAuthority) {
    // ImageField may send /media/... instead of an absolute URL.
    if (!value.trim().startsWith('/media/')) return null;
    image = api.resolveUri(parsed);
  } else if (parsed.scheme == api.scheme &&
      parsed.host == api.host &&
      parsed.port == api.port) {
    image = parsed;
  } else if (api.host == '10.0.2.2' &&
      (parsed.host == 'localhost' || parsed.host == '127.0.0.1') &&
      parsed.port == api.port &&
      parsed.scheme == api.scheme) {
    // Django can report a localhost origin to an Android emulator.
    image = parsed.replace(host: api.host);
  } else {
    return null;
  }

  if (!image.path.startsWith('/media/') ||
      image.pathSegments.contains('..') ||
      image.pathSegments.contains('.')) {
    return null;
  }
  return image.toString();
}

/// Converts a validated, first-party photo URL into a fresh read-only GET.
///
/// The query is created *after* requestProfilePhotoUrl validates the origin,
/// so the server payload still cannot supply arbitrary query parameters or
/// redirect the widget to another image host. It prevents Flutter (and an HTTP
/// cache) from reusing old bytes when a replacement keeps the same media path.
String? requestProfilePhotoFetchUrl(String? value, String refreshToken) {
  final resolved = requestProfilePhotoUrl(value);
  if (resolved == null) return null;
  return Uri.parse(resolved)
      .replace(queryParameters: {'ra_photo_refresh': refreshToken})
      .toString();
}

/// Visible only when the enclosing accepted request/job is authorized.
/// Missing or inaccessible images display a neutral person icon.
///
/// Both Driver and Provider screens share this widget. It refreshes the
/// rendered avatar on entry, when the app resumes, and periodically while in
/// the foreground. This never changes request status or performs a POST.
class RequestProfilePhoto extends StatefulWidget {
  const RequestProfilePhoto({
    required this.imageUrl,
    required this.displayName,
    required this.semanticLabel,
    this.size = 52,
    super.key,
  });

  final String? imageUrl;
  final String displayName;
  final String semanticLabel;
  final double size;

  @override
  State<RequestProfilePhoto> createState() => _RequestProfilePhotoState();
}

class _RequestProfilePhotoState extends State<RequestProfilePhoto>
    with WidgetsBindingObserver {
  // Photo content changes much less often than job statuses. Avoid fetching
  // potentially large original images every 15 seconds.
  static const _photoRefreshEvery = Duration(seconds: 60);

  Timer? _refreshTimer;
  bool _inForeground = true;
  late int _createdAtMicroseconds;
  int _refreshSequence = 0;

  String get _refreshToken => '${_createdAtMicroseconds}_$_refreshSequence';

  @override
  void initState() {
    super.initState();
    _createdAtMicroseconds = DateTime.now().microsecondsSinceEpoch;
    WidgetsBinding.instance.addObserver(this);
    _refreshTimer = Timer.periodic(_photoRefreshEvery, (_) => _refreshPhoto());
  }

  void _refreshPhoto() {
    if (!mounted ||
        !_inForeground ||
        requestProfilePhotoUrl(widget.imageUrl) == null) {
      return;
    }
    setState(() {
      // Unique even if FakeAsync or the device clock does not advance.
      _refreshSequence++;
    });
  }

  @override
  void didUpdateWidget(covariant RequestProfilePhoto oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.imageUrl != widget.imageUrl ||
        oldWidget.displayName != widget.displayName ||
        oldWidget.semanticLabel != widget.semanticLabel) {
      // A new person or new server image URL must not inherit the previous
      // image identity, even when this element is reused by a list.
      _refreshSequence++;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _inForeground = state == AppLifecycleState.resumed;
    if (_inForeground) _refreshPhoto();
  }

  @override
  void dispose() {
    _refreshTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final url = requestProfilePhotoFetchUrl(widget.imageUrl, _refreshToken);
    final colors = Theme.of(context).colorScheme;

    Widget placeholder() => ColoredBox(
      color: colors.surfaceContainerHighest,
      child: Center(
        child: Icon(
          Icons.person_outline,
          size: widget.size * 0.55,
          color: colors.onSurfaceVariant,
        ),
      ),
    );

    return Semantics(
      label: widget.semanticLabel,
      image: true,
      child: ClipOval(
        child: SizedBox(
          height: widget.size,
          width: widget.size,
          child: url == null
              ? placeholder()
              : Image.network(
                  url,
                  // A fresh image state is required when the URL is changed
                  // only by our refresh token.
                  key: ValueKey(url),
                  fit: BoxFit.cover,
                  width: widget.size,
                  height: widget.size,
                  errorBuilder: (context, error, stackTrace) => placeholder(),
                ),
        ),
      ),
    );
  }
}
