import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'android_compatibility_player.dart';
import 'device_profile.dart';
import 'focus_return.dart';
import 'library.dart';
import 'network_path.dart';
import 'playback_mode.dart';
import 'stats.dart';

/// Reconnect configuration — tweak via [PlaybackController.reconnectConfig].
class ReconnectConfig {
  /// Maximum number of automatic retry attempts before giving up.
  final int maxAttempts;

  /// Base delay before the first retry. Each subsequent attempt doubles this
  /// (exponential back-off), capped at [maxDelay].
  final Duration baseDelay;

  /// Upper bound for the back-off delay.
  final Duration maxDelay;

  /// Restrict automatic stall recovery to live streams when enabled.
  final bool liveOnly;

  const ReconnectConfig({
    this.maxAttempts = 2,
    this.baseDelay = const Duration(seconds: 1),
    this.maxDelay = const Duration(seconds: 4),
    this.liveOnly = false,
  });
}

/// Startup and recovery limits shared by movies, episodes, and live streams.
/// VOD gets one automatic clean retry; live streams get the configured retry
/// count because short provider-side disconnects are common.
class PlaybackPolicy {
  // Initial buffering is intentionally enabled, so the watchdog must leave
  // enough room for provider redirects, manifests, codec probing and prefetch.
  static const vodStartupTimeout = Duration(seconds: 45);
  static const liveStartupTimeout = Duration(seconds: 35);
  static const progressingStartupTimeout = Duration(seconds: 75);
  static const playerErrorGrace = Duration(seconds: 8);
  static const liveStallTimeout = Duration(seconds: 15);
  static const vodStallTimeout = Duration(seconds: 35);

  static Duration startupTimeout(bool live, {bool hasBufferedData = false}) =>
      hasBufferedData
      ? progressingStartupTimeout
      : (live ? liveStartupTimeout : vodStartupTimeout);

  static int retryLimit(bool live, ReconnectConfig config) =>
      live ? config.maxAttempts.clamp(0, 5) : 1;

  static Duration retryDelay(int attempt, ReconnectConfig config) {
    final safeAttempt = attempt.clamp(1, 8);
    final rawMs = config.baseDelay.inMilliseconds * (1 << (safeAttempt - 1));
    return Duration(
      milliseconds: rawMs.clamp(0, config.maxDelay.inMilliseconds),
    );
  }

  static Duration stallTimeout(bool live) =>
      live ? liveStallTimeout : vodStallTimeout;

  /// Startup/recovery owns the player status area. mpv reports "playing"
  /// optimistically while opening, so transport stays hidden until playback
  /// is ready or recovery has completed.
  static bool showTransport({
    required String? reconnectStatus,
    required bool retryExhausted,
  }) => reconnectStatus == null && !retryExhausted;

  static String openingStatus({
    required bool live,
    required int reconnectAttempt,
    required int retryLimit,
  }) {
    if (!live) {
      return reconnectAttempt > 0 ? 'Recovering video…' : 'Starting playback…';
    }
    return reconnectAttempt > 0
        ? 'Reconnecting to live stream ($reconnectAttempt/$retryLimit)…'
        : 'Connecting to live stream…';
  }
}

/// Memory-buffer targets for network playback.
///
/// Live streams keep a smaller window to avoid drifting too far behind the
/// broadcast. Movies and episodes trade a little startup time for a deeper
/// buffer that can absorb normal provider and Wi-Fi jitter.
class PlaybackBufferPolicy {
  // `bufferSize` is the demuxer's forward-memory ceiling. 128 MiB is large
  // enough to hold a useful cushion for high-bitrate VOD without creating an
  // unbounded cache. Android TV uses the separately bounded Media3 profile.
  static const maxMemoryBytes = 128 * 1024 * 1024;

  // Do not let already-played packets consume the forward-buffer budget. A
  // small back buffer is still useful for quick backwards seeks.
  static const maxBackBufferBytes = 16 * 1024 * 1024;

  static const vodAhead = Duration(seconds: 90);
  static const vodResume = Duration(seconds: 15);

  static Duration aheadFor(bool live, {PlaybackMode? mode}) {
    if (!live) return vodAhead;
    return switch (mode ?? PlaybackModeController.instance.mode.value) {
      PlaybackMode.balanced => const Duration(seconds: 30),
      PlaybackMode.stable => const Duration(seconds: 60),
      PlaybackMode.lowLatency => const Duration(seconds: 12),
    };
  }

  static Duration resumeFor(bool live, {PlaybackMode? mode}) {
    if (!live) return vodResume;
    return switch (mode ?? PlaybackModeController.instance.mode.value) {
      PlaybackMode.balanced => const Duration(seconds: 3),
      PlaybackMode.stable => const Duration(seconds: 6),
      PlaybackMode.lowLatency => const Duration(seconds: 1),
    };
  }
}

const streamingPlayerConfiguration = PlayerConfiguration(
  bufferSize: PlaybackBufferPolicy.maxMemoryBytes,
  protocolWhitelist: [
    'udp',
    'rtp',
    'tcp',
    'tls',
    'data',
    'file',
    'http',
    'https',
    'crypto',
    'rtsp',
    'rtmp',
    'rtmps',
    'mms',
    'mmsh',
    'mmst',
  ],
);

/// Android's embedded MediaCodec surface is substantially more reliable on TV
/// compositors than the default texture path (which can produce audio over a
/// permanently black frame on some Google TV hardware).
const androidSurfaceVideoConfiguration = VideoControllerConfiguration(
  vo: 'mediacodec_embed',
  hwdec: 'mediacodec',
  enableHardwareAcceleration: true,
  androidAttachSurfaceAfterVideoParameters: false,
);

VideoControllerConfiguration videoConfigurationFor(
  TargetPlatform platform, {
  bool television = false,
}) => platform == TargetPlatform.android && television
    ? androidSurfaceVideoConfiguration
    : const VideoControllerConfiguration();

VideoController createVideoController(Player player) => VideoController(
  player,
  configuration: videoConfigurationFor(
    defaultTargetPlatform,
    television: DeviceProfile.isTelevision,
  ),
);

Map<String, String> streamingPropertiesFor(TargetPlatform platform) => {
  'cache': 'yes',
  'cache-on-disk': 'no',
  'cache-pause': 'yes',
  'demuxer-max-back-bytes': '${PlaybackBufferPolicy.maxBackBufferBytes}',
  'demuxer-hysteresis-secs': '0',
  'network-timeout': '15',
  if (platform == TargetPlatform.android) ...{
    // Make audio the clock master and drop late video frames instead of
    // allowing picture and sound to drift apart over long IPTV sessions.
    'video-sync': 'audio',
    'autosync': '30',
    'framedrop': 'vo',
    'untimed': 'no',
  },
};

Map<String, String> streamingPropertiesForItem(
  TargetPlatform platform,
  PlayerItem item, {
  PlaybackMode? mode,
  String? sourceUrl,
}) {
  final uri = Uri.tryParse((sourceUrl ?? item.url).trim());
  final reconnectAtEof =
      item.isLive &&
      (uri?.scheme == 'http' || uri?.scheme == 'https') &&
      (uri?.path.toLowerCase().endsWith('.ts') ?? false);
  final selectedMode = mode ?? PlaybackModeController.instance.mode.value;
  final ahead = PlaybackBufferPolicy.aheadFor(
    item.isLive,
    mode: selectedMode,
  ).inSeconds;
  final resume = PlaybackBufferPolicy.resumeFor(
    item.isLive,
    mode: selectedMode,
  ).inSeconds;
  return {
    'cache-pause-initial': 'yes',
    'cache-secs': '$ahead',
    'demuxer-readahead-secs': '$ahead',
    'cache-pause-wait': '$resume',
    // Xtream MPEG-TS endpoints sometimes close a successful HTTP response
    // every few seconds. These are stream-layer FFmpeg options (not demuxer
    // options): reconnecting at EOF lets mpv join those responses into one
    // continuous live session while the existing buffer keeps playing.
    // HLS must reach the end of each playlist to discover its segments.
    'stream-lavf-o':
        'reconnect=1,reconnect_streamed=1,reconnect_at_eof=${reconnectAtEof ? 1 : 0},'
        'reconnect_on_network_error=1,reconnect_delay_max=2',
    if (platform == TargetPlatform.android) 'audio-delay': '0',
  };
}

bool isPlayableMediaUrl(String value) {
  final raw = value.trim();
  if (raw.isEmpty) return false;
  if (raw.startsWith('/') || RegExp(r'^[A-Za-z]:[\\/]').hasMatch(raw)) {
    return true;
  }
  final uri = Uri.tryParse(raw);
  if (uri == null || !uri.hasScheme) return false;
  return const {
    'asset',
    'file',
    'http',
    'https',
    'rtp',
    'rtsp',
    'rtmp',
    'rtmps',
    'udp',
    'mms',
    'mmsh',
    'mmst',
  }.contains(uri.scheme.toLowerCase());
}

Media mediaForPlayerItem(PlayerItem item, {String? sourceUrl}) => Media(
  (sourceUrl ?? item.url).trim(),
  httpHeaders: {
    'User-Agent': 'VLC/3.0.20 LibVLC/3.0.20',
    'Accept': '*/*',
    ...item.httpHeaders,
  },
);

/// Keep network packets in memory so slow flash storage on phones and TVs does
/// not become part of the playback path.
Future<void> configureStreamingPlayer(Player player) async {
  final platform = player.platform;
  if (platform is! NativePlayer) return;
  for (final property in streamingPropertiesFor(
    defaultTargetPlatform,
  ).entries) {
    await platform.setProperty(property.key, property.value);
  }
}

Future<void> configurePlayerForItem(
  Player player,
  PlayerItem item, {
  String? sourceUrl,
}) async {
  final platform = player.platform;
  if (platform is! NativePlayer) return;
  for (final property in streamingPropertiesForItem(
    defaultTargetPlatform,
    item,
    sourceUrl: sourceUrl,
  ).entries) {
    await platform.setProperty(property.key, property.value);
  }
}

/// Root navigator key so the floating mini-player overlay (which lives above the
/// Navigator) can push the full player route.
final GlobalKey<NavigatorState> rootNavKey = GlobalKey<NavigatorState>();

/// A playable entry (episode / channel / movie).
class PlayerItem {
  final String url;
  final String title;
  final bool isLive;
  final String?
  progressKey; // continue-watching key, e.g. 'movie:123' / 'ep:456'
  final String poster; // thumbnail for continue-watching / recents
  final String ext;
  final Map<String, String> httpHeaders;
  final MediaRef? favRef; // what the heart toggles (movie/series/channel)
  const PlayerItem(
    this.url,
    this.title, {
    this.isLive = false,
    this.progressKey,
    this.poster = '',
    this.ext = '',
    this.httpHeaders = const {},
    this.favRef,
  });
}

/// Returns the active playlist item without trusting transient controller
/// state. Session changes can clear [items] before the native player has been
/// disposed, so cleanup code must treat an empty or stale index as no media.
PlayerItem? playbackItemAt(List<PlayerItem> items, int index) {
  if (index < 0 || index >= items.length) return null;
  return items[index];
}

enum PlaybackFailureKind {
  invalidAddress,
  authorization,
  rateLimited,
  notFound,
  timeout,
  secureConnection,
  network,
  decoder,
  stalled,
  unknown,
}

/// A provider-safe failure description. Raw URLs and credentials are never
/// retained or displayed in diagnostics.
class PlaybackFailure {
  const PlaybackFailure({
    required this.kind,
    required this.code,
    required this.message,
    required this.suggestion,
    required this.retryable,
  });

  final PlaybackFailureKind kind;
  final String code;
  final String message;
  final String suggestion;
  final bool retryable;
}

PlaybackFailure classifyPlaybackFailure(
  String raw, {
  bool stalled = false,
  bool live = false,
  bool invalidAddress = false,
}) {
  if (invalidAddress) {
    return const PlaybackFailure(
      kind: PlaybackFailureKind.invalidAddress,
      code: 'ADDRESS',
      message: 'This item has no valid stream address.',
      suggestion: 'Refresh the library and try the item again.',
      retryable: false,
    );
  }
  if (stalled) {
    return PlaybackFailure(
      kind: PlaybackFailureKind.stalled,
      code: 'STALL',
      message: live
          ? 'The live stream stopped sending data.'
          : 'The video stopped receiving data.',
      suggestion: live
          ? 'Lumen will reconnect without changing the channel.'
          : 'Lumen will reopen the video and preserve your progress.',
      retryable: true,
    );
  }

  final value = raw.toLowerCase();
  if (value.contains('401') ||
      value.contains('403') ||
      value.contains('unauthorized') ||
      value.contains('forbidden')) {
    return const PlaybackFailure(
      kind: PlaybackFailureKind.authorization,
      code: 'ACCESS',
      message:
          'The provider rejected this stream. Check the account or device limit.',
      suggestion: 'Confirm the subscription and disconnect another device.',
      retryable: false,
    );
  }
  if (value.contains('429') || value.contains('too many requests')) {
    return const PlaybackFailure(
      kind: PlaybackFailureKind.rateLimited,
      code: 'RATE_LIMIT',
      message: 'The provider is temporarily limiting connection attempts.',
      suggestion:
          'Wait a moment before trying again so the provider can reset.',
      retryable: false,
    );
  }
  if (value.contains('404') || value.contains('not found')) {
    return const PlaybackFailure(
      kind: PlaybackFailureKind.notFound,
      code: 'SOURCE',
      message: 'The provider no longer has this stream at that address.',
      suggestion: 'Try an alternate provider format or refresh the library.',
      retryable: true,
    );
  }
  if (value.contains('timed out') || value.contains('timeout')) {
    return const PlaybackFailure(
      kind: PlaybackFailureKind.timeout,
      code: 'TIMEOUT',
      message: 'The provider took too long to respond.',
      suggestion: 'Retry once the connection or provider is stable.',
      retryable: true,
    );
  }
  if (value.contains('tls') ||
      value.contains('ssl') ||
      value.contains('certificate')) {
    return const PlaybackFailure(
      kind: PlaybackFailureKind.secureConnection,
      code: 'TLS',
      message: 'A secure connection to the provider could not be established.',
      suggestion: 'Check the device clock and the provider certificate.',
      retryable: false,
    );
  }
  if (value.contains('decoder') ||
      value.contains('codec') ||
      value.contains('decode')) {
    return const PlaybackFailure(
      kind: PlaybackFailureKind.decoder,
      code: 'CODEC',
      message: 'This playback engine could not decode the stream format.',
      suggestion: 'Try the alternate source or Android compatibility player.',
      retryable: true,
    );
  }
  if (value.contains('network') ||
      value.contains('resolve') ||
      value.contains('dns') ||
      value.contains('connection refused') ||
      value.contains('connection reset') ||
      value.contains('host unreachable') ||
      value.contains('no route')) {
    return const PlaybackFailure(
      kind: PlaybackFailureKind.network,
      code: 'NETWORK',
      message: 'The provider could not be reached from this device.',
      suggestion: 'Check the network, VPN, DNS, and provider availability.',
      retryable: true,
    );
  }
  return const PlaybackFailure(
    kind: PlaybackFailureKind.unknown,
    code: 'STREAM',
    message: 'The provider did not start this stream.',
    suggestion: 'Try again or use a compatible playback option.',
    retryable: true,
  );
}

PlaybackFailure? playbackFailureForProviderPath(
  ProviderPathCheck check, {
  required String networkLabel,
}) => switch (check.state) {
  ProviderPathState.dnsFailure => PlaybackFailure(
    kind: PlaybackFailureKind.network,
    code: 'DNS',
    message: 'The provider hostname could not be resolved on $networkLabel.',
    suggestion: 'Check Private DNS, router filtering, or try another network.',
    retryable: true,
  ),
  ProviderPathState.routeFailure => PlaybackFailure(
    kind: PlaybackFailureKind.network,
    code: 'ROUTE',
    message: 'The provider is not reachable through $networkLabel.',
    suggestion:
        'The ISP, router, provider IP policy, or IPv6 route may be blocking it.',
    retryable: true,
  ),
  ProviderPathState.reachable || ProviderPathState.unsupported => null,
};

/// Safe source URLs for Xtream-style paths. The provider-supplied extension is
/// tried first, then Lumen can fall back between HLS and MPEG-TS. Preserving the
/// supplied format avoids an unnecessary failed HLS request on accounts whose
/// API explicitly issues TS URLs only. Arbitrary M3U addresses are left
/// untouched; only a recognized /kind/user/pass/id.ext shape is eligible.
List<String> playbackSourceCandidates(PlayerItem item) {
  final original = item.url.trim();
  if (!isPlayableMediaUrl(original)) return [original];
  final uri = Uri.tryParse(original);
  if (uri == null ||
      !const {'http', 'https'}.contains(uri.scheme.toLowerCase())) {
    return [original];
  }
  final segments = uri.pathSegments.toList();
  if (segments.length < 4) return [original];
  final kind = segments[segments.length - 4].toLowerCase();
  if (!const {'live', 'movie', 'series'}.contains(kind)) return [original];
  if ((kind == 'live') != item.isLive) return [original];

  final tail = RegExp(r'^(\d+)\.([a-zA-Z0-9]+)$').firstMatch(segments.last);
  if (tail == null) return [original];
  final id = tail.group(1)!;
  final currentExtension = tail.group(2)!.toLowerCase();
  final alternatives = kind == 'live'
      ? const ['m3u8', 'ts']
      : const ['mp4', 'mkv'];
  final sources = <String>[original];
  for (final extension in alternatives) {
    if (extension == currentExtension) continue;
    segments[segments.length - 1] = '$id.$extension';
    sources.add(uri.replace(pathSegments: segments).toString());
  }
  return sources;
}

String playbackEndpointLabel(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null || uri.host.isEmpty) return 'Local media';
  final port = uri.hasPort ? ':${uri.port}' : '';
  return '${uri.scheme.toUpperCase()} · ${uri.host}$port';
}

class PlaybackDiagnosticEvent {
  const PlaybackDiagnosticEvent({
    required this.time,
    required this.label,
    required this.detail,
  });

  final DateTime time;
  final String label;
  final String detail;
}

/// App-level playback so the video keeps running while you browse. The full
/// PlayerScreen and the floating mini-player are both views over this one
/// Player/VideoController; the controller owns the playlist and
/// continue-watching persistence.
class PlaybackController extends ChangeNotifier {
  PlaybackController._();
  static final PlaybackController instance = PlaybackController._();

  Player? player;
  VideoController? controller;
  List<PlayerItem> items = [];
  int index = 0;
  bool minimized = false;
  // Whether to auto-play the next item when this one finishes (user can cancel
  // from the "Up next" card to watch the credits). Reset per item.
  bool autoAdvance = true;

  bool _resumed = false;
  int _lastSave = 0;
  StreamSubscription<Duration>? _posSub;
  StreamSubscription<bool>? _completedSub;
  StreamSubscription<String>? _errorSub;
  StreamSubscription<NetworkPathSnapshot>? _networkSub;
  Timer? _statsTimer;
  Timer? _watchdog; // startup/stall detector (drives bounded recovery)
  Duration _lastPos = Duration.zero;
  int _lastProgressMs =
      0; // last time playback was healthy (advancing / not buffering)
  int _openedAtMs = 0;
  int _lastStatsTickMs = 0;
  bool _wantsPlayback = false;
  bool _startedCurrent = false;
  bool _retryExhausted = false;
  int _openToken = 0;
  Future<void>? _nativeSetup;
  List<String> _sourceCandidates = const [];
  int _sourceIndex = 0;
  Duration? _resumeAfterRecovery;
  final List<PlaybackDiagnosticEvent> _diagnosticEvents = [];
  Future<void>? _pathProbe;
  String _networkSignature = '';
  Timer? _networkRecoveryTimer;
  int _lastNetworkRecoveryMs = 0;
  bool _networkWasOffline = false;
  final FocusReturnTarget _returnFocus = FocusReturnTarget();

  // ---- auto-reconnect state ----
  /// Active reconnect configuration (can be overridden by the user).
  ReconnectConfig reconnectConfig = const ReconnectConfig();

  /// Current reconnect attempt number (0 = not reconnecting).
  int reconnectAttempt = 0;

  /// Human-readable reconnect status shown in the UI, e.g. "Reconnecting (2/3)…".
  /// Null when idle.
  String? reconnectStatus;
  String? playbackError;
  PlaybackFailure? failure;

  Timer? _reconnectTimer;

  PlayerItem? get currentItem =>
      player == null ? null : playbackItemAt(items, index);
  bool get hasMedia => currentItem != null;
  PlayerItem get item => currentItem!;
  bool get isLive => hasMedia && item.isLive;
  bool get hasNext => index < items.length - 1;
  bool get hasPrev => index > 0;
  int get retryLimit =>
      hasMedia ? PlaybackPolicy.retryLimit(isLive, reconnectConfig) : 0;
  bool get retryExhausted => _retryExhausted;
  String get activeSourceUrl => _sourceCandidates.isEmpty
      ? (hasMedia ? item.url : '')
      : _sourceCandidates[_sourceIndex];
  int get sourceNumber => _sourceCandidates.isEmpty ? 0 : _sourceIndex + 1;
  int get sourceCount => _sourceCandidates.length;
  String get endpointLabel => playbackEndpointLabel(activeSourceUrl);
  String get playbackStateLabel {
    if (_retryExhausted) return 'Unavailable';
    if (reconnectStatus != null) {
      return reconnectAttempt > 0 ? 'Recovering' : 'Opening';
    }
    if (player?.state.buffering ?? false) return 'Buffering';
    if (player?.state.playing ?? false) return 'Playing';
    return _wantsPlayback ? 'Waiting' : 'Paused';
  }

  Duration get startupElapsed => _openedAtMs <= 0
      ? Duration.zero
      : Duration(
          milliseconds: DateTime.now().millisecondsSinceEpoch - _openedAtMs,
        );

  Duration get bufferedAhead {
    final state = player?.state;
    if (state == null) return Duration.zero;
    final value = state.buffer - state.position;
    return value.isNegative ? Duration.zero : value;
  }

  double get bufferingPercentage =>
      (player?.state.bufferingPercentage ?? 0).toDouble();
  String get sourceFormat {
    final uri = Uri.tryParse(activeSourceUrl);
    final tail = uri?.pathSegments.isNotEmpty == true
        ? uri!.pathSegments.last
        : activeSourceUrl;
    final extension = tail.contains('.') ? tail.split('.').last : '';
    return extension.isEmpty ? 'Automatic' : extension.toUpperCase();
  }

  List<PlaybackDiagnosticEvent> get diagnosticEvents =>
      List.unmodifiable(_diagnosticEvents);

  String get diagnosticSummary => [
    'Lumen playback diagnostic',
    'State: $playbackStateLabel',
    'Endpoint: $endpointLabel',
    'Format: $sourceFormat',
    'Source: $sourceNumber/$sourceCount',
    'Recovery: $reconnectAttempt/$retryLimit',
    'Buffered: ${bufferedAhead.inSeconds}s',
    if (failure != null) 'Failure: ${failure!.code}',
  ].join('\n');

  /// Starts native decoder/video initialization without opening media. Called
  /// after the app's first frame so the first Play tap does not pay this cost.
  void prewarm() => _ensurePlayer();

  void _ensurePlayer() {
    if (player != null) return;
    player = Player(configuration: streamingPlayerConfiguration);
    controller = createVideoController(player!);
    _nativeSetup = configureStreamingPlayer(player!).catchError((_) {});
    _posSub = player!.stream.position.listen(_onPosition);
    _completedSub = player!.stream.completed.listen((done) {
      if (done && !isLive && hasNext && autoAdvance) go(index + 1);
    });
    _errorSub = player!.stream.error.listen(_onPlayerError);
    _networkSignature = NetworkPathMonitor.instance.current.signature;
    _networkSub = NetworkPathMonitor.instance.changes.listen(_onNetworkChanged);
    _statsTimer = Timer.periodic(
      const Duration(seconds: 15),
      (_) => _tickStats(),
    );
    // Reconnect is driven by a stall watchdog (below), NOT directly by libmpv
    // error events, some of which are recoverable HLS segment failures.
    _watchdog = Timer.periodic(
      const Duration(seconds: 1),
      (_) => _checkStall(),
    );
  }

  void open(
    List<PlayerItem> newItems,
    int i, {
    bool captureReturnFocus = true,
  }) {
    if (newItems.isEmpty) return;
    if (captureReturnFocus) _returnFocus.capture();
    final safeIndex = i.clamp(0, newItems.length - 1);
    if (DeviceProfile.isTelevision && AndroidCompatibilityPlayer.isAvailable) {
      // A native SurfaceView avoids the audio-only/black-frame failure seen
      // when some Android TV compositors combine Flutter's texture surface
      // with MediaCodec. Media3 also owns the audio clock, eliminating the A/V
      // drift reported during longer TV playback sessions.
      _openNativeTelevision(newItems, safeIndex);
      return;
    }
    _openEmbedded(newItems, safeIndex);
  }

  Future<void> _openNativeTelevision(
    List<PlayerItem> newItems,
    int safeIndex,
  ) async {
    final selected = newItems[safeIndex];
    final selectedSources = playbackSourceCandidates(selected);
    final opened = await AndroidCompatibilityPlayer.open(
      url: selectedSources.first,
      title: selected.title,
      isLive: selected.isLive,
      playlist: [
        for (final item in newItems)
          () {
            final sources = playbackSourceCandidates(item);
            final saved = item.progressKey == null
                ? null
                : Library.instance.progress[item.progressKey];
            return AndroidCompatibilityPlaylistItem(
              url: sources.first,
              title: item.title,
              alternateUrl: sources.length > 1 ? sources[1] : null,
              favoriteRef: item.favRef,
              progressKey: item.progressKey,
              poster: item.poster,
              ext: item.ext,
              resumePositionSeconds: saved?.position ?? 0,
            );
          }(),
      ],
      initialIndex: safeIndex,
      headers: {
        'User-Agent': 'VLC/3.0.20 LibVLC/3.0.20',
        'Accept': '*/*',
        ...selected.httpHeaders,
      },
    );
    if (opened) {
      _returnFocus.restore();
    } else {
      _openEmbedded(newItems, safeIndex);
    }
  }

  void _openEmbedded(List<PlayerItem> newItems, int safeIndex) {
    _ensurePlayer();
    items = newItems;
    index = safeIndex;
    minimized = false;
    _openCurrent();
    notifyListeners();
  }

  void go(int i) {
    if (i < 0 || i >= items.length) return;
    _cancelReconnect();
    index = i;
    _openCurrent();
    notifyListeners();
  }

  void cancelAutoAdvance() {
    autoAdvance = false;
    notifyListeners();
  }

  void _openCurrent() {
    _resumed = false;
    autoAdvance = true;
    _networkRecoveryTimer?.cancel();
    _networkRecoveryTimer = null;
    _cancelReconnect();
    playbackError = null;
    failure = null;
    _wantsPlayback = true;
    _openedAtMs = DateTime.now().millisecondsSinceEpoch;
    _lastProgressMs = _openedAtMs;
    _lastStatsTickMs = _openedAtMs;
    _lastPos = Duration.zero;
    _startedCurrent = false;
    _retryExhausted = false;
    _sourceCandidates = playbackSourceCandidates(item);
    _sourceIndex = 0;
    _resumeAfterRecovery = null;
    _diagnosticEvents.clear();
    _pathProbe = null;
    reconnectStatus = PlaybackPolicy.openingStatus(
      live: isLive,
      reconnectAttempt: reconnectAttempt,
      retryLimit: retryLimit,
    );
    final current = item;
    if (!isPlayableMediaUrl(current.url)) {
      _setFailure(
        classifyPlaybackFailure('', invalidAddress: true),
        record: false,
      );
      _recordDiagnostic('Address rejected', failure!.code);
      _finishUnavailable(failure!.message);
      return;
    }
    _recordDiagnostic('Opening', _sourceDetail);
    final token = ++_openToken;
    unawaited(_openMedia(current, token));
    if (item.favRef != null) Library.instance.addRecent(item.favRef!);
  }

  // ---- reconnect logic ----

  Future<void> _openMedia(PlayerItem target, int token) async {
    final source = activeSourceUrl;
    try {
      await _nativeSetup;
      if (token != _openToken || player == null || item != target) return;
      await configurePlayerForItem(player!, target, sourceUrl: source);
      if (token != _openToken || player == null || item != target) return;
      await player!.open(mediaForPlayerItem(target, sourceUrl: source));
    } catch (error) {
      if (token != _openToken || player == null || item != target) return;
      _setFailure(classifyPlaybackFailure('$error'));
      _handleFailedAttempt();
    }
  }

  void _onPlayerError(String error) {
    if (!_wantsPlayback) return;
    _setFailure(classifyPlaybackFailure(error));
    notifyListeners();
    // The watchdog gives libmpv a short grace period before reopening because
    // some HLS segment errors recover without intervention.
  }

  String get _sourceDetail => sourceCount <= 1
      ? endpointLabel
      : '$endpointLabel · source $sourceNumber/$sourceCount';

  void _recordDiagnostic(String label, String detail) {
    _diagnosticEvents.insert(
      0,
      PlaybackDiagnosticEvent(
        time: DateTime.now(),
        label: label,
        detail: detail,
      ),
    );
    if (_diagnosticEvents.length > 10) {
      _diagnosticEvents.removeRange(10, _diagnosticEvents.length);
    }
  }

  void _setFailure(PlaybackFailure next, {bool record = true}) {
    final changed = failure?.code != next.code;
    failure = next;
    playbackError = next.message;
    if (record && changed) {
      _recordDiagnostic('Player report', next.code);
    }
  }

  void _markHealthy(int now) {
    final firstFrame = !_startedCurrent;
    _startedCurrent = true;
    _lastProgressMs = now;
    if (firstFrame) {
      _recordDiagnostic(
        'Playback ready',
        '${Duration(milliseconds: now - _openedAtMs).inSeconds}s · '
            'source $sourceNumber/$sourceCount',
      );
      final resume = _resumeAfterRecovery;
      _resumeAfterRecovery = null;
      if (!isLive && resume != null && resume > const Duration(seconds: 5)) {
        unawaited(player?.seek(resume));
        _recordDiagnostic(
          'Position restored',
          '${resume.inMinutes}m ${resume.inSeconds.remainder(60)}s',
        );
      }
    }
    if (reconnectStatus != null ||
        reconnectAttempt != 0 ||
        playbackError != null) {
      _cancelReconnect();
      playbackError = null;
      failure = null;
      _retryExhausted = false;
      notifyListeners();
    }
  }

  void _updateStartupStatus(Duration elapsed, bool buffering) {
    if (!buffering || reconnectAttempt > 0) return;
    final next = elapsed >= const Duration(seconds: 25)
        ? 'Provider is responding slowly…'
        : elapsed >= const Duration(seconds: 8)
        ? (isLive
              ? 'Building a stable live buffer…'
              : 'Building a stable video buffer…')
        : null;
    if (next != null && reconnectStatus != next) {
      reconnectStatus = next;
      notifyListeners();
    }
  }

  /// Enforces a bounded first-frame deadline for every media type, then keeps
  /// monitoring already-started streams for sustained stalls.
  void _checkStall() {
    if (player == null || items.isEmpty) return;
    if (!_wantsPlayback) return;
    if (_reconnectTimer != null) return; // a reconnect is already pending
    final s = player!.state;
    final now = DateTime.now().millisecondsSinceEpoch;

    // libmpv can report "playing" before it has presented a frame. Only
    // position advancement marks startup healthy; after that, a non-buffering
    // playing state keeps the stall clock fresh.
    if (_startedCurrent && s.playing && !s.buffering) {
      _lastProgressMs = now;
      return;
    }

    final sinceOpen = Duration(milliseconds: now - _openedAtMs);
    if (!_startedCurrent) {
      final hasBufferedData =
          s.buffer > s.position || s.bufferingPercentage > 0;
      _updateStartupStatus(sinceOpen, s.buffering || hasBufferedData);
      final errorReady =
          playbackError != null &&
          !s.buffering &&
          !hasBufferedData &&
          sinceOpen >= PlaybackPolicy.playerErrorGrace;
      final deadline = PlaybackPolicy.startupTimeout(
        isLive,
        hasBufferedData: hasBufferedData,
      );
      if (!errorReady && sinceOpen < deadline) {
        return;
      }
      if (failure == null) {
        _setFailure(classifyPlaybackFailure('timeout'));
      }
      _handleFailedAttempt();
      return;
    }

    if (reconnectConfig.liveOnly && !isLive) return;
    final sinceProgress = Duration(milliseconds: now - _lastProgressMs);
    if (sinceProgress > PlaybackPolicy.stallTimeout(isLive)) {
      _setFailure(classifyPlaybackFailure('', stalled: true, live: isLive));
      _handleFailedAttempt();
    }
  }

  void _handleFailedAttempt() {
    if (!_wantsPlayback || _reconnectTimer != null) return;
    if (failure != null && !failure!.retryable) {
      _finishUnavailable(failure!.message);
      return;
    }
    _startProviderPathCheck();
    if (reconnectAttempt >= retryLimit) {
      _finishUnavailable(
        playbackError ?? 'The stream is currently unavailable.',
      );
      return;
    }
    _scheduleReconnect();
  }

  void _startProviderPathCheck() {
    if (_pathProbe != null || !hasMedia) return;
    final source = activeSourceUrl;
    final future = _checkProviderPath(source);
    _pathProbe = future;
    unawaited(
      future.whenComplete(() {
        if (identical(_pathProbe, future)) _pathProbe = null;
      }),
    );
  }

  Future<void> _checkProviderPath(String source) async {
    final result = await checkProviderPath(source);
    if (!hasMedia || activeSourceUrl != source) return;
    final network = NetworkPathMonitor.instance.current.label;
    _recordDiagnostic('Network path', '$network · ${result.safeSummary}');
    final pathFailure = playbackFailureForProviderPath(
      result,
      networkLabel: network,
    );
    if (pathFailure != null) {
      _setFailure(pathFailure, record: false);
      notifyListeners();
    }
  }

  void _onNetworkChanged(NetworkPathSnapshot next) {
    final previous = _networkSignature;
    _networkSignature = next.signature;
    if (previous.isEmpty || previous == next.signature || !hasMedia) return;
    _recordDiagnostic('Network changed', next.label);
    _pathProbe = null;
    _networkRecoveryTimer?.cancel();
    _networkRecoveryTimer = null;
    if (!next.hasNetwork) {
      if (_networkWasOffline) return;
      _networkWasOffline = true;
      _reconnectTimer?.cancel();
      _reconnectTimer = null;
      if (!_wantsPlayback) return;
      reconnectStatus = 'Waiting for a network…';
      _setFailure(
        const PlaybackFailure(
          kind: PlaybackFailureKind.network,
          code: 'OFFLINE',
          message: 'This device is offline.',
          suggestion: 'Playback will retry when a network becomes available.',
          retryable: true,
        ),
        record: false,
      );
      notifyListeners();
      return;
    }
    final recoveringFromOffline = _networkWasOffline;
    _networkWasOffline = false;
    if (!_wantsPlayback && (!_retryExhausted || failure?.code == 'PAUSED')) {
      return;
    }

    // Android can report several route changes while Wi-Fi, mobile data, VPN,
    // and validated internet settle. Coalesce those callbacks and reopen only
    // once. A healthy route change is intentionally silent; the normal delayed
    // buffering indicator appears only if reopening actually takes long enough.
    final now = DateTime.now().millisecondsSinceEpoch;
    final cooldownRemaining =
        const Duration(seconds: 3).inMilliseconds -
        (now - _lastNetworkRecoveryMs);
    final delay = Duration(
      milliseconds: cooldownRemaining > 750 ? cooldownRemaining : 750,
    );
    final expectedSignature = next.signature;
    _networkRecoveryTimer = Timer(delay, () {
      _networkRecoveryTimer = null;
      if (!hasMedia ||
          _networkSignature != expectedSignature ||
          (!NetworkPathMonitor.instance.current.hasNetwork) ||
          (!_wantsPlayback &&
              (!_retryExhausted || failure?.code == 'PAUSED'))) {
        return;
      }
      _recoverAfterNetworkChange(announce: recoveringFromOffline);
    });
  }

  void _recoverAfterNetworkChange({required bool announce}) {
    // Existing HTTP sockets belong to the old default route. Reopening once is
    // faster and more reliable than waiting for a stale socket to exhaust the
    // normal stall watchdog. Do not surface generic connected/restored popups.
    _lastNetworkRecoveryMs = DateTime.now().millisecondsSinceEpoch;
    _cancelReconnect();
    _wantsPlayback = true;
    _retryExhausted = false;
    playbackError = null;
    failure = null;
    _openedAtMs = DateTime.now().millisecondsSinceEpoch;
    _lastProgressMs = _openedAtMs;
    _lastPos = Duration.zero;
    _startedCurrent = false;
    reconnectStatus = announce ? 'Reconnecting to the stream…' : null;
    final current = item;
    final token = ++_openToken;
    notifyListeners();
    unawaited(_openMedia(current, token));
  }

  void _finishUnavailable(String message) {
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _openToken++;
    reconnectStatus = null;
    playbackError = message;
    _retryExhausted = true;
    _wantsPlayback = false;
    _recordDiagnostic('Recovery stopped', failure?.code ?? 'UNAVAILABLE');
    unawaited(player?.stop());
    notifyListeners();
  }

  void _scheduleReconnect() {
    _rememberRecoveryPosition();
    reconnectAttempt++;
    final delay = PlaybackPolicy.retryDelay(reconnectAttempt, reconnectConfig);
    reconnectStatus = PlaybackPolicy.openingStatus(
      live: isLive,
      reconnectAttempt: reconnectAttempt,
      retryLimit: retryLimit,
    );
    _recordDiagnostic(
      'Recovery scheduled',
      'attempt $reconnectAttempt/$retryLimit',
    );
    notifyListeners();
    _reconnectTimer = Timer(delay, _doReconnect);
  }

  void _doReconnect() {
    _reconnectTimer = null;
    if (player == null || items.isEmpty) return;
    if (_shouldAdvanceSource) {
      _sourceIndex++;
      _recordDiagnostic('Alternate source', _sourceDetail);
    }
    // Give the reopened stream a fresh grace window before the watchdog judges it.
    _openedAtMs = DateTime.now().millisecondsSinceEpoch;
    _lastProgressMs = _openedAtMs;
    _lastPos = Duration.zero;
    _startedCurrent = false;
    failure = null;
    playbackError = null;
    reconnectStatus = PlaybackPolicy.openingStatus(
      live: isLive,
      reconnectAttempt: reconnectAttempt,
      retryLimit: retryLimit,
    );
    final current = item;
    final token = ++_openToken;
    notifyListeners();
    unawaited(_openMedia(current, token));
  }

  bool get _shouldAdvanceSource {
    if (_sourceIndex + 1 >= _sourceCandidates.length) return false;
    return switch (failure?.kind) {
      PlaybackFailureKind.notFound ||
      PlaybackFailureKind.decoder ||
      PlaybackFailureKind.unknown => true,
      PlaybackFailureKind.stalled ||
      PlaybackFailureKind.timeout ||
      PlaybackFailureKind.network => reconnectAttempt > 1,
      _ => false,
    };
  }

  void _cancelReconnect() {
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _openToken++;
    reconnectAttempt = 0;
    reconnectStatus = null;
  }

  /// Call this from the UI when the user taps "Retry" after all attempts fail.
  void retryNow() {
    _networkRecoveryTimer?.cancel();
    _networkRecoveryTimer = null;
    _cancelReconnect();
    if (player == null || items.isEmpty) return;
    _rememberRecoveryPosition();
    playbackError = null;
    failure = null;
    _wantsPlayback = true;
    _openedAtMs = DateTime.now().millisecondsSinceEpoch;
    _lastProgressMs = _openedAtMs;
    _lastPos = Duration.zero;
    _startedCurrent = false;
    _retryExhausted = false;
    if (_sourceCandidates.length > 1) {
      _sourceIndex = (_sourceIndex + 1) % _sourceCandidates.length;
    }
    _recordDiagnostic('Manual retry', _sourceDetail);
    reconnectStatus = PlaybackPolicy.openingStatus(
      live: isLive,
      reconnectAttempt: reconnectAttempt,
      retryLimit: retryLimit,
    );
    if (!isPlayableMediaUrl(item.url)) {
      _setFailure(classifyPlaybackFailure('', invalidAddress: true));
      _finishUnavailable(failure!.message);
      return;
    }
    final current = item;
    final token = ++_openToken;
    unawaited(_openMedia(current, token));
    notifyListeners();
  }

  /// Stops automatic recovery but keeps the selected item available for a
  /// later manual retry.
  void cancelRecovery() {
    if (player == null || items.isEmpty) return;
    _networkRecoveryTimer?.cancel();
    _networkRecoveryTimer = null;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _openToken++;
    _wantsPlayback = false;
    reconnectStatus = null;
    failure = const PlaybackFailure(
      kind: PlaybackFailureKind.unknown,
      code: 'PAUSED',
      message: 'Automatic recovery was stopped.',
      suggestion: 'Choose Try again whenever you want to resume this item.',
      retryable: true,
    );
    playbackError = failure!.message;
    _retryExhausted = true;
    _recordDiagnostic('Recovery paused', 'User action');
    unawaited(player?.stop());
    notifyListeners();
  }

  void _rememberRecoveryPosition() {
    if (isLive || player == null) return;
    final position = player!.state.position;
    if (position > const Duration(seconds: 5)) {
      _resumeAfterRecovery = position;
    }
  }

  void play() {
    if (player == null) return;
    _wantsPlayback = true;
    _openedAtMs = DateTime.now().millisecondsSinceEpoch;
    _lastProgressMs = _openedAtMs;
    player!.play();
  }

  void pause() {
    _wantsPlayback = false;
    _networkRecoveryTimer?.cancel();
    _networkRecoveryTimer = null;
    _cancelReconnect();
    player?.pause();
    notifyListeners();
  }

  void togglePlayPause() {
    if (player?.state.playing ?? false) {
      pause();
    } else {
      play();
    }
  }

  void _onPosition(Duration pos) {
    if (player == null) return;
    // Watchdog health signal for ALL stream types: playback advanced → healthy,
    // so refresh the clock and clear any in-progress reconnect (recovery).
    if (pos > _lastPos) {
      _lastPos = pos;
      _markHealthy(DateTime.now().millisecondsSinceEpoch);
    }
    if (isLive || item.progressKey == null) return;
    final dur = player!.state.duration;
    if (dur.inSeconds <= 0) return;
    if (!_resumed) {
      _resumed = true;
      final saved = Library.instance.progress[item.progressKey];
      if (saved != null &&
          saved.position > 10 &&
          saved.position < dur.inSeconds * 0.95) {
        player!.seek(Duration(seconds: saved.position));
      }
      return;
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - _lastSave > 5000) {
      _lastSave = now;
      persistProgress();
    }
  }

  void _tickStats() {
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final elapsed = ((nowMs - _lastStatsTickMs) ~/ 1000).clamp(0, 15);
    _lastStatsTickMs = nowMs;
    if (player == null ||
        items.isEmpty ||
        !player!.state.playing ||
        player!.state.buffering ||
        elapsed == 0) {
      return;
    }
    final kind = isLive
        ? 'live'
        : ((item.progressKey?.startsWith('ep:') ?? false) ? 'series' : 'movie');
    final now = DateTime.now();
    String two(int n) => n.toString().padLeft(2, '0');
    final day = '${now.year}-${two(now.month)}-${two(now.day)}';
    WatchStats.instance.add(
      seconds: elapsed,
      kind: kind,
      cat: item.favRef?.cat ?? '',
      titleKey: item.favRef?.key ?? item.progressKey ?? '',
      day: day,
    );
  }

  void persistProgress() {
    final current = currentItem;
    if (current == null || current.isLive || current.progressKey == null) {
      return;
    }
    final dur = player!.state.duration, pos = player!.state.position;
    if (dur.inSeconds <= 0) return;
    Library.instance.saveProgress(
      Progress(
        key: current.progressKey!,
        title: current.title,
        poster: current.poster,
        url: current.url,
        ext: current.ext,
        position: pos.inSeconds,
        duration: dur.inSeconds,
        updatedAt: DateTime.now().millisecondsSinceEpoch,
      ),
    );
  }

  void minimize() {
    if (!hasMedia) return;
    minimized = true;
    notifyListeners();
    _returnFocus.restore(clearAfterRestore: false);
  }

  void expand() {
    minimized = false;
    notifyListeners();
  }

  void stop({bool restoreFocus = false, bool preserveReturnFocus = false}) {
    persistProgress();
    _networkRecoveryTimer?.cancel();
    _networkRecoveryTimer = null;
    _cancelReconnect();
    _posSub?.cancel();
    _posSub = null;
    _completedSub?.cancel();
    _completedSub = null;
    _errorSub?.cancel();
    _errorSub = null;
    _networkSub?.cancel();
    _networkSub = null;
    _statsTimer?.cancel();
    _statsTimer = null;
    _watchdog?.cancel();
    _watchdog = null;
    _wantsPlayback = false;
    _startedCurrent = false;
    _retryExhausted = false;
    failure = null;
    playbackError = null;
    _openToken++;
    _nativeSetup = null;
    player?.dispose();
    player = null;
    controller = null;
    items = [];
    _sourceCandidates = const [];
    _sourceIndex = 0;
    _resumeAfterRecovery = null;
    _diagnosticEvents.clear();
    _pathProbe = null;
    _networkWasOffline = false;
    _lastNetworkRecoveryMs = 0;
    index = 0;
    minimized = false;
    notifyListeners();
    if (restoreFocus) {
      _returnFocus.restore();
    } else if (!preserveReturnFocus) {
      _returnFocus.clear();
    }
  }
}
