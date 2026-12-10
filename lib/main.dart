import 'dart:async';
import 'dart:io' show Platform;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:window_manager/window_manager.dart';
import 'catalog_cache.dart';
import 'demo_catalog.dart';
import 'downloads.dart';
import 'device_profile.dart';
import 'diagnostics.dart';
import 'home_config.dart';
import 'models.dart';
import 'multi_source.dart';
import 'network_path.dart';
import 'playback.dart';
import 'playback_mode.dart';
import 'responsive.dart';
import 'session.dart';
import 'split.dart';
import 'stats.dart';
import 'store.dart';
import 'viewing_profiles.dart';
import 'library.dart';
import 'legal.dart';
import 'theme.dart';
import 'updater.dart';
import 'widgets.dart';
import 'xtream.dart';
import 'screens/login_screen.dart';
import 'screens/legal_screen.dart';
import 'screens/player_host.dart';
import 'screens/shell.dart';
import 'screens/splash_screen.dart';
import 'screens/viewer_picker_screen.dart';

Future<void> main(List<String> arguments) async {
  WidgetsFlutterBinding.ensureInitialized();
  final previousFlutterError = FlutterError.onError;
  FlutterError.onError = (details) {
    AppDiagnostics.instance.record(
      'App',
      'Framework error (${details.exception.runtimeType})',
    );
    if (previousFlutterError != null) {
      previousFlutterError(details);
    } else {
      FlutterError.presentError(details);
    }
  };
  final previousPlatformError = PlatformDispatcher.instance.onError;
  PlatformDispatcher.instance.onError = (error, stack) {
    AppDiagnostics.instance.record(
      'App',
      'Unhandled error (${error.runtimeType})',
    );
    return previousPlatformError?.call(error, stack) ?? false;
  };
  await DeviceProfile.detect(arguments);
  await Updater.instance.initialize();
  await NetworkPathMonitor.instance.initialize();
  AppDiagnostics.instance.record(
    'App',
    DeviceProfile.isTelevision ? 'Started on television' : 'Started',
  );
  if (!kIsWeb && Platform.isAndroid && !DeviceProfile.isTelevision) {
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  }
  // Catalog artwork is decoded to tile-sized buffers. Keep a generous but
  // bounded cache so large libraries cannot crowd video playback out of RAM.
  final imageCache = PaintingBinding.instance.imageCache;
  if (!kIsWeb && Platform.isAndroid) {
    imageCache.maximumSize = DeviceProfile.isTelevision ? 220 : 400;
    imageCache.maximumSizeBytes =
        (DeviceProfile.isTelevision ? 64 : 128) * 1024 * 1024;
  } else {
    imageCache.maximumSize = 700;
    imageCache.maximumSizeBytes = 224 * 1024 * 1024;
  }
  // Desktop: enable window control (used for real fullscreen in the player).
  if (!kIsWeb && (Platform.isMacOS || Platform.isWindows || Platform.isLinux)) {
    await windowManager.ensureInitialized();
  }
  MediaKit.ensureInitialized(); // libmpv — native TS/MKV/HLS playback
  final startup = DemoCatalog.preparePlayback();

  // Never show a blank/white error screen — paint errors on the dark canvas.
  ErrorWidget.builder = (details) => Container(
    color: bg,
    alignment: Alignment.center,
    padding: const EdgeInsets.all(24),
    child: Text(
      details.exceptionAsString(),
      textAlign: TextAlign.center,
      style: TextStyle(color: dangerInk, fontSize: 13),
    ),
  );

  runApp(LumenApp(startup: startup));
  if (const bool.fromEnvironment('LUMEN_LOG_FOCUS')) {
    FocusManager.instance.addListener(() {
      final focus = FocusManager.instance.primaryFocus;
      final path = <String>[
        ?focus?.debugLabel,
        ...?focus?.ancestors.map((node) => node.debugLabel).whereType<String>(),
      ];
      debugPrint('LUMEN_FOCUS ${path.join(' > ')}');
    });
  }
  // Android TV playback uses the native Media3 SurfaceView. Avoid waking the
  // secondary libmpv decoder at launch; that saves memory and removes a burst
  // of native setup work while the first catalog is becoming focusable.
  if (!DeviceProfile.isTelevision) {
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => PlaybackController.instance.prewarm(),
    );
  }
}

class LumenApp extends StatelessWidget {
  const LumenApp({
    super.key,
    this.startup,
    this.minimumSplashDuration = const Duration(milliseconds: 1850),
  });

  final Future<void>? startup;
  final Duration minimumSplashDuration;
  static final RemoteFocusTraversalPolicy _remoteFocusPolicy =
      RemoteFocusTraversalPolicy();

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      // Rebuild on theme-mode AND accent-colour changes.
      animation: ThemeController.instance.listenable,
      builder: (context, _) {
        final mode = ThemeController.instance.mode.value;
        final accent = ThemeController.instance.accent.value;
        return MaterialApp(
          title: 'Lumen',
          debugShowCheckedModeBanner: false,
          navigatorKey: rootNavKey,
          theme: buildTheme(lightPaletteFor(accent)),
          darkTheme: buildTheme(darkPaletteFor(accent)),
          themeMode: mode,
          // Flip instantly (no lerp) — our global palette getters switch at once,
          // and a non-const home forces the whole subtree to re-read them.
          themeAnimationDuration: Duration.zero,
          // The player floats above every screen (full-screen or docked mini).
          // A bare Overlay (+ Material) gives the controls an Overlay (seek
          // slider) and a text style, while passing clicks through wherever the
          // player isn't painting — so the app stays interactive (e.g. while the
          // mini is docked).
          builder: (context, child) {
            return TelevisionDensityViewport(
              child: LumenPaletteScope(
                mode: mode,
                child: FocusTraversalGroup(
                  policy: _remoteFocusPolicy,
                  child: RemoteFocusVisibility(
                    child: AnimatedBuilder(
                      animation: PlaybackController.instance,
                      child: Stack(
                        children: [
                          AnimatedBuilder(
                            animation: PlaybackController.instance,
                            child: child ?? const SizedBox.shrink(),
                            builder: (context, app) {
                              final playback = PlaybackController.instance;
                              return ExcludeFocus(
                                excluding:
                                    playback.hasMedia && !playback.minimized,
                                child: app!,
                              );
                            },
                          ),
                          const Positioned.fill(child: _PlayerOverlayLayer()),
                        ],
                      ),
                      builder: (context, stack) {
                        final playback = PlaybackController.instance;
                        final playerOwnsBack =
                            playback.hasMedia && !playback.minimized;
                        return PopScope(
                          canPop: !playerOwnsBack,
                          onPopInvokedWithResult: (didPop, _) {
                            if (!didPop) PlayerHost.handleSystemBack();
                          },
                          child: stack!,
                        );
                      },
                    ),
                  ),
                ),
              ),
            );
          },
          home: LaunchGate(
            startup: startup,
            minimumDuration: minimumSplashDuration,
            child: const SessionGate(),
          ),
        );
      },
    );
  }
}

/// Owns the persistent player [OverlayEntry] for exactly as long as its
/// [Overlay] exists.
///
/// Keeping the entry inside a prebuilt AnimatedBuilder child allowed Flutter
/// to briefly reuse it while rebuilding the root for a different TV density.
/// A 4K viewport change could then try to mount one entry in two overlays.
class _PlayerOverlayLayer extends StatefulWidget {
  const _PlayerOverlayLayer();

  @override
  State<_PlayerOverlayLayer> createState() => _PlayerOverlayLayerState();
}

class _PlayerOverlayLayerState extends State<_PlayerOverlayLayer> {
  late final OverlayEntry _entry;

  @override
  void initState() {
    super.initState();
    _entry = OverlayEntry(
      maintainState: true,
      opaque: false,
      builder: (_) => PlayerHost.overlay(),
    );
  }

  @override
  void dispose() {
    if (_entry.mounted) _entry.remove();
    _entry.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Material(
      type: MaterialType.transparency,
      child: Overlay(initialEntries: [_entry]),
    );
  }
}

/// Publishes the semantic palette below MaterialApp's MediaQuery.
///
/// Keeping this as a widget makes System brightness changes observable and
/// regression-testable. Resolving above MaterialApp has no MediaQuery and can
/// leave palette-backed cards on the previous brightness.
class LumenPaletteScope extends StatelessWidget {
  const LumenPaletteScope({super.key, required this.mode, required this.child});

  final ThemeMode mode;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    resolvePalette(mode, MediaQuery.platformBrightnessOf(context));
    return child;
  }
}

/// Decides login vs main shell based on stored credentials.
typedef ProfileStateActivator =
    Future<void> Function(XtreamCredentials? credentials);

class SessionGate extends StatefulWidget {
  final ProfileStateActivator? profileActivator;

  const SessionGate({super.key, this.profileActivator});

  @override
  State<SessionGate> createState() => _SessionGateState();
}

class _SessionGateState extends State<SessionGate> {
  XtreamCredentials? _creds;
  List<XtreamCredentials> _viewerProfiles = const [];
  bool _legalAccepted = false;
  bool _loading = true;
  bool _selectingViewer = false;
  String _loadingLabel = 'RESTORING YOUR SESSION';
  int _sessionChange = 0;
  bool _exitDialogOpen = false;

  @override
  void initState() {
    super.initState();
    _bootstrap();
  }

  Future<void> _bootstrap() async {
    final values = await Future.wait<dynamic>([
      Store.active(),
      LegalAcceptance.isAccepted(),
      ThemeController.instance.load(),
      PlaybackModeController.instance.load(),
      ViewingProfiles.instance.load(),
    ]);
    final credentials = values[0] as XtreamCredentials?;
    final viewerProfiles = credentials == null
        ? <XtreamCredentials>[]
        : await Store.viewerProfiles(credentials);
    final profileState = _activateProfileState(credentials);
    if (!mounted) return;
    setState(() {
      _creds = credentials;
      _viewerProfiles = viewerProfiles;
      _legalAccepted = values[1] as bool;
      _loading = false;
      _selectingViewer =
          credentials != null && ViewingProfiles.instance.profiles.length > 1;
    });
    AppDiagnostics.instance.record(
      'Session',
      credentials == null
          ? 'Restored signed-out session'
          : 'Restored ${AppDiagnostics.sourceLabel(credentials)} session',
    );
    unawaited(_guardProfileState(profileState));
  }

  Future<void> _acceptLegal() async {
    await LegalAcceptance.accept();
    if (mounted) setState(() => _legalAccepted = true);
  }

  XtreamClient? _client; // cached so theme rebuilds don't recreate it

  Future<void> _activateProfileState(XtreamCredentials? credentials) {
    final override = widget.profileActivator;
    if (override != null) return override(credentials);
    return Future.wait([
      _activateViewingState(credentials),
      Downloads.instance.activate(credentials),
    ]);
  }

  Future<void> _activateViewingState(XtreamCredentials? credentials) {
    final viewingId = ViewingProfiles.instance.activeId;
    return Future.wait([
      Library.instance.activate(credentials, viewingId: viewingId),
      HomeConfig.instance.activate(credentials, viewingId: viewingId),
      WatchStats.instance.activate(credentials, viewingId: viewingId),
    ]);
  }

  Future<void> _selectViewer(String id) async {
    final credentials = _creds;
    if (credentials == null) return;
    final change = ++_sessionChange;
    _guardSessionStep('playback', PlaybackController.instance.stop);
    await SplitController.instance.close();
    await ViewingProfiles.instance.select(id);
    if (!mounted || change != _sessionChange) return;
    await _guardProfileState(_activateViewingState(credentials));
    if (mounted && change == _sessionChange) {
      setState(() => _selectingViewer = false);
    }
  }

  Future<void> _guardProfileState(Future<void> activation) async {
    try {
      await activation;
    } catch (error, stack) {
      AppDiagnostics.instance.record(
        'Session',
        'Profile state hydration failed (${error.runtimeType})',
      );
      debugPrint('Profile state hydration failed: $error\n$stack');
    }
  }

  /// Make these credentials active: stop account-bound work, atomically switch
  /// persisted state, then rebuild with a fresh client and catalog namespace.
  void _activate(XtreamCredentials? credentials) {
    ++_sessionChange;
    final previousClient = _client;

    // Commit the authenticated session first. Cleanup and profile hydration
    // must never be able to strand a successfully saved account on Login.
    if (!mounted) return;
    setState(() {
      _creds = credentials;
      _viewerProfiles = credentials == null ? const [] : [credentials];
      _client = null;
      _loading = false;
      _selectingViewer = false;
    });
    AppDiagnostics.instance.record(
      'Session',
      credentials == null
          ? 'Activated signed-out state'
          : 'Activated ${AppDiagnostics.sourceLabel(credentials)}',
    );

    _guardSessionStep('previous client', () => previousClient?.close());
    activeClient = null;
    _guardSessionStep('playback', PlaybackController.instance.stop);
    unawaited(_guardProfileState(SplitController.instance.close()));
    _guardSessionStep('catalog cache', CatalogCache.instance.clear);

    // Each controller clears its previous profile synchronously before its
    // first await. Let slower secure-storage and download-folder hydration
    // finish behind Home instead of trapping the user on a loading screen.
    unawaited(
      _guardProfileState(
        Future<void>.sync(() => _activateProfileState(credentials)),
      ),
    );
    if (credentials != null) {
      unawaited(_reloadViewerProfiles(credentials, _sessionChange));
    }
  }

  Future<void> _reloadViewerProfiles(
    XtreamCredentials credentials,
    int change,
  ) async {
    final profiles = await Store.viewerProfiles(credentials);
    if (!mounted || change != _sessionChange || _creds == null) return;
    // Reading the same saved services after login must not close the client
    // that Home just started using or reset its in-flight catalog requests.
    // Include credentials, not only profileScope (which excludes passwords).
    if (_sameViewerProfiles(_viewerProfiles, profiles)) return;
    final previousClient = _client;
    setState(() {
      _viewerProfiles = profiles;
      _client = null;
    });
    _guardSessionStep('previous service viewer', () => previousClient?.close());
    CatalogCache.instance.clear();
  }

  static bool _sameViewerProfiles(
    List<XtreamCredentials> a,
    List<XtreamCredentials> b,
  ) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i].baseUrl != b[i].baseUrl ||
          a[i].username != b[i].username ||
          a[i].password != b[i].password ||
          a[i].m3uUrl != b[i].m3uUrl ||
          a[i].demo != b[i].demo) {
        return false;
      }
    }
    return true;
  }

  Future<void> _onServicesChanged() async {
    final credentials = _creds;
    if (credentials == null) return;
    await _reloadViewerProfiles(credentials, _sessionChange);
  }

  void _guardSessionStep(String label, void Function() action) {
    try {
      action();
    } catch (error, stack) {
      AppDiagnostics.instance.record(
        'Session',
        '$label cleanup failed (${error.runtimeType})',
      );
      debugPrint('Session $label cleanup failed: $error\n$stack');
    }
  }

  void _onLogin(XtreamCredentials c) {
    AppDiagnostics.instance.record(
      'Session',
      'Login completed (${AppDiagnostics.sourceLabel(c)})',
    );
    _activate(c);
  }

  Future<void> _switchTo(XtreamCredentials c) async {
    await Store.setActive(c);
    AppDiagnostics.instance.record(
      'Session',
      'Profile switched (${AppDiagnostics.sourceLabel(c)})',
    );
    if (mounted) _activate(c);
  }

  Future<void> _onLogout() async {
    AppDiagnostics.instance.record('Session', 'Sign-out started');
    final change = ++_sessionChange;
    final previousClient = _client;
    if (mounted) {
      setState(() {
        _loading = true;
        _loadingLabel = 'SIGNING OUT SECURELY';
      });
    }
    try {
      await Store.logout().timeout(const Duration(seconds: 6));
    } catch (error) {
      AppDiagnostics.instance.record(
        'Session',
        'Sign-out failed (${error.runtimeType})',
      );
      if (mounted && change == _sessionChange) {
        setState(() => _loading = false);
      }
      rethrow;
    }

    if (!mounted || change != _sessionChange) return;

    // The persisted signed-out marker is now authoritative. Commit the visible
    // session transition before any player, cache, or profile cleanup. Those
    // operations are deliberately best-effort so one slow plugin cannot leave
    // the user staring at an endless loader even though logout succeeded.
    setState(() {
      _creds = null;
      _viewerProfiles = const [];
      _client = null;
      _loading = false;
      _loadingLabel = 'RESTORING YOUR SESSION';
      _selectingViewer = false;
    });
    AppDiagnostics.instance.record('Session', 'Sign-out completed');
    activeClient = null;

    WidgetsBinding.instance.addPostFrameCallback((_) {
      _guardSessionStep('previous client', () => previousClient?.close());
      _guardSessionStep('playback', PlaybackController.instance.stop);
      unawaited(_guardProfileState(SplitController.instance.close()));
      _guardSessionStep('catalog cache', CatalogCache.instance.clear);
      unawaited(
        _guardProfileState(
          Future<void>.sync(() => _activateProfileState(null)),
        ),
      );
    });
  }

  @override
  void dispose() {
    _client?.close();
    if (identical(activeClient, _client)) activeClient = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // Set the active palette and build the screens in ONE builder, below the
    // Navigator route — so a theme change rebuilds this subtree and the new
    // palette is published immediately before the screens read it.
    return ValueListenableBuilder<ThemeMode>(
      valueListenable: ThemeController.instance.mode,
      builder: (context, mode, _) {
        resolvePalette(mode, MediaQuery.platformBrightnessOf(context));
        if (_loading) {
          return PopScope(
            canPop: false,
            child: SessionLoading(message: _loadingLabel),
          );
        }
        if (!_legalAccepted) {
          return _rootExitGuard(LegalWelcomeScreen(onAccepted: _acceptLegal));
        }
        if (_creds == null) {
          return _rootExitGuard(LoginScreen(onLogin: _onLogin));
        }
        if (_selectingViewer) {
          return _rootExitGuard(ViewerPickerScreen(onSelect: _selectViewer));
        }
        _client ??= _viewerProfiles.length > 1
            ? MultiSourceXtreamClient(_creds!, _viewerProfiles)
            : XtreamClient(_creds!);
        activeClient = _client; // expose to the app-level player (split picker)
        // HomeShell caches its tab widgets, and those widgets retain their
        // category/grid state. A combined-service edit replaces _client even
        // when the active account stays the same, so the shell must remount
        // with that client or removed services remain visible in old tabs.
        // Keep the viewing profile in the key because its library state is
        // independent even when it shares the same catalog client.
        return HomeShell(
          key: ValueKey((_client, ViewingProfiles.instance.activeId)),
          client: _client!,
          onLogout: _onLogout,
          onSwitch: _switchTo,
          onServicesChanged: _onServicesChanged,
          onViewerChanged: _selectViewer,
        );
      },
    );
  }

  Widget _rootExitGuard(Widget child) => PopScope(
    canPop: false,
    onPopInvokedWithResult: (didPop, _) {
      if (!didPop) unawaited(_requestRootExit());
    },
    child: child,
  );

  Future<void> _requestRootExit() async {
    if (_exitDialogOpen || !mounted) return;
    _exitDialogOpen = true;
    final shouldExit = await showHomeExitConfirmation(context);
    _exitDialogOpen = false;
    if (shouldExit && mounted) await SystemNavigator.pop();
  }
}
