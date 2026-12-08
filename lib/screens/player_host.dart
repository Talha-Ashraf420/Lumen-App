import 'dart:async';
import 'dart:io' show Platform;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:screen_brightness/screen_brightness.dart';
import 'package:window_manager/window_manager.dart';
import '../android_compatibility_player.dart';
import '../android_subtitle_picker.dart';
import '../device_profile.dart';
import '../library.dart';
import '../opensubtitles.dart';
import '../pip.dart';
import '../playback.dart';
import '../player_chrome.dart';
import '../session.dart';
import '../split.dart';
import 'live_control_hub.dart';
import 'split_picker.dart';
import '../theme.dart';
import '../tv_subtitle_style.dart';
import '../widgets.dart';

enum PlayerBackAction { closePanel, minimize }

PlayerBackAction playerBackActionFor({required bool panelOpen}) =>
    panelOpen ? PlayerBackAction.closePanel : PlayerBackAction.minimize;

enum PlayerKeyboardCommand {
  togglePlayPause,
  previousItem,
  nextItem,
  seekBackward,
  seekForward,
  volumeUp,
  volumeDown,
  toggleMute,
  toggleFullscreen,
  openLiveHub,
  stop,
}

enum PlayerRecoveryFocusTarget { none, retryAction, player }

enum PlayerHudPlacement { left, center, right }

enum PlayerTransientStatus { none, buffering, connecting }

/// Returns true when the pane being closed is backed by the app's persistent
/// playback controller. In that case the split controller must be promoted so
/// the surviving stream can remain on screen.
bool splitCloseNeedsPromotion({
  required bool persistentPlayerIsPrimary,
  required bool closingPrimaryPane,
}) => persistentPlayerIsPrimary == closingPrimaryPane;

/// A temporary controller handoff is not a real player dismissal, so it must
/// not rotate a phone out of fullscreen while the surviving pane is reopened.
bool playerShouldExitFullscreenOnMediaLoss({
  required bool hadMedia,
  required bool promotingSplitItem,
}) => hadMedia && !promotingSplitItem;

/// Pointer-driven players should always clear transient chrome after playback
/// resumes. Television controls stay visible only when focus has genuinely
/// left the player (for example, for an open side panel).
bool playerControlsCanAutoHide({
  required bool isTelevision,
  required bool focusWithinPlayer,
}) => !isTelevision || focusWithinPlayer;

/// Chooses a single transient playback message. Connection recovery always
/// wins over ordinary buffering, while the terminal recovery panel owns the
/// UI after automatic retries are exhausted.
PlayerTransientStatus playerTransientStatusFor({
  required bool buffering,
  required String? reconnectStatus,
  required bool retryExhausted,
}) {
  if (retryExhausted) return PlayerTransientStatus.none;
  if (reconnectStatus != null) return PlayerTransientStatus.connecting;
  return buffering
      ? PlayerTransientStatus.buffering
      : PlayerTransientStatus.none;
}

/// Keeps the terminal recovery panel above the complete bottom control stack.
double playerRecoveryBottomInsetFor({
  required bool controlsVisible,
  required bool isLive,
}) {
  if (!controlsVisible) return 12;
  return isLive ? 96 : 144;
}

bool playerSubtitleViewVisibleFor({
  required bool minimized,
  required bool subtitlesDisabled,
}) => !minimized && !subtitlesDisabled;

PlayerHudPlacement playerSeekHudPlacementFor({
  required bool isTelevision,
  required int seconds,
}) {
  if (!isTelevision) return PlayerHudPlacement.center;
  return seconds < 0 ? PlayerHudPlacement.left : PlayerHudPlacement.right;
}

int playerHeldSeekDistanceSeconds(int repeatCount) {
  if (repeatCount <= 0) return 10;
  return (1 + ((repeatCount - 1) ~/ 8)) * 60;
}

String playerSeekHudLabelFor(int seconds) {
  final absolute = seconds.abs();
  final amount = absolute >= 60 && absolute % 60 == 0
      ? '${absolute ~/ 60}m'
      : '${absolute}s';
  return seconds < 0 ? '−$amount' : '+$amount';
}

/// Recovery UI is inserted after the player already owns focus. Explicitly
/// move focus into the failure actions when retries end, then return it to the
/// player when a retry starts or a new source is selected.
PlayerRecoveryFocusTarget playerRecoveryFocusTargetFor({
  required bool wasExhausted,
  required bool isExhausted,
  required bool hasMedia,
  required bool minimized,
}) {
  if (!hasMedia || minimized || wasExhausted == isExhausted) {
    return PlayerRecoveryFocusTarget.none;
  }
  return isExhausted
      ? PlayerRecoveryFocusTarget.retryAction
      : PlayerRecoveryFocusTarget.player;
}

/// Maps physical-keyboard shortcuts without stealing D-pad arrows from a TV
/// remote. Letter shortcuts still work when a keyboard is connected to a TV.
PlayerKeyboardCommand? playerKeyboardCommandFor(
  LogicalKeyboardKey key, {
  required bool isTelevision,
}) {
  if (key == LogicalKeyboardKey.space || key == LogicalKeyboardKey.keyK) {
    return PlayerKeyboardCommand.togglePlayPause;
  }
  if (key == LogicalKeyboardKey.keyP ||
      key == LogicalKeyboardKey.mediaTrackPrevious ||
      key == LogicalKeyboardKey.channelDown) {
    return PlayerKeyboardCommand.previousItem;
  }
  if (key == LogicalKeyboardKey.keyN ||
      key == LogicalKeyboardKey.mediaTrackNext ||
      key == LogicalKeyboardKey.channelUp) {
    return PlayerKeyboardCommand.nextItem;
  }
  if (key == LogicalKeyboardKey.keyJ ||
      (!isTelevision && key == LogicalKeyboardKey.arrowLeft)) {
    return PlayerKeyboardCommand.seekBackward;
  }
  if (key == LogicalKeyboardKey.keyL ||
      (!isTelevision && key == LogicalKeyboardKey.arrowRight)) {
    return PlayerKeyboardCommand.seekForward;
  }
  if (!isTelevision && key == LogicalKeyboardKey.arrowUp) {
    return PlayerKeyboardCommand.volumeUp;
  }
  if (!isTelevision && key == LogicalKeyboardKey.arrowDown) {
    return PlayerKeyboardCommand.volumeDown;
  }
  if (key == LogicalKeyboardKey.keyM) {
    return PlayerKeyboardCommand.toggleMute;
  }
  if (key == LogicalKeyboardKey.keyF) {
    return PlayerKeyboardCommand.toggleFullscreen;
  }
  if (key == LogicalKeyboardKey.keyG) {
    return PlayerKeyboardCommand.openLiveHub;
  }
  if (key == LogicalKeyboardKey.keyS || key == LogicalKeyboardKey.mediaStop) {
    return PlayerKeyboardCommand.stop;
  }
  return null;
}

/// The one and only player view — a persistent app-level overlay. A single
/// [Video] (never recreated) animates between full-screen and a docked mini, so
/// playback is continuous and there's never a second video surface (which races
/// / crashes libmpv on desktop).
class PlayerHost extends StatefulWidget {
  static final _hostKey = GlobalKey<_PlayerHostState>();

  const PlayerHost._({super.key});

  static Widget overlay() => PlayerHost._(key: _hostKey);

  static bool handleSystemBack() =>
      _hostKey.currentState?._handleSystemBack() ?? false;

  @override
  State<PlayerHost> createState() => _PlayerHostState();
}

class _PlayerHostState extends State<PlayerHost> {
  final pc = PlaybackController.instance;
  final FocusNode _focus = FocusNode();
  final FocusNode _transportFocus = FocusNode(debugLabel: 'player transport');
  final FocusNode _recoveryActionFocus = FocusNode(
    debugLabel: 'player retry action',
  );
  final FocusScopeNode _playerFocusScope = FocusScopeNode(
    debugLabel: 'player controls',
  );
  final FocusScopeNode _panelFocusScope = FocusScopeNode(
    debugLabel: 'player panel',
  );
  final RemoteFocusTraversalPolicy _remoteTraversalPolicy =
      RemoteFocusTraversalPolicy();

  bool _controls = true;
  bool _fullscreen = false;
  bool _muted = false;
  Timer? _hideTimer;
  BoxFit _fit = BoxFit.contain;
  double _rate = 1.0;
  double _zoomScale = 1.0, _zoomStart = 1.0;
  bool _hadMedia = false;
  bool _wasRetryExhausted = false;
  String? _lastItemUrl;
  bool _introDismissed = false; // hides the Skip-intro pill once used/dismissed

  // split-screen: whether the MAIN (big, audio) slot is the primary player (pc).
  // Swapping flips this — audio + big size follow the main slot.
  bool _splitMainIsPc = true;
  bool _closingSplitPane = false;
  bool _promotingSplitItem = false;
  SplitController get sc => SplitController.instance;

  // gesture state
  String? _gMode;
  double _curVol = 100, _curBri = 0.5, _gAccum = 0;
  bool _brightnessChanged = false;
  Duration _gStartPos = Duration.zero, _gSeekTarget = Duration.zero;
  double _doubleTapX = 0;

  // HUD
  String? _hud;
  IconData? _hudIcon;
  double? _hudValue;
  PlayerHudPlacement _hudPlacement = PlayerHudPlacement.center;
  Timer? _hudTimer;
  LogicalKeyboardKey? _heldSeekKey;
  Duration _heldSeekAnchor = Duration.zero;
  int _heldSeekRepeats = 0;

  // sleep
  Timer? _sleepTimer;
  int _sleepMin = 0;

  // in-player panel ('subs' | 'settings' | null) — used instead of bottom
  // sheets since the player isn't inside a Navigator.
  String? _panelKind;

  // subtitle appearance + sync
  double _subScale = 1.0;
  bool _subBg = false;
  TvSubtitleStyle _tvSubs = const TvSubtitleStyle();
  int _tvStyleRevision = 0;

  Future<void> _loadTvSubtitleStyle() async {
    final revision = ++_tvStyleRevision;
    final style = await TvSubtitleStyle.load();
    if (mounted && revision == _tvStyleRevision)
      setState(() => _tvSubs = style);
  }

  void _updateTvSubtitleStyle({String? size, String? color, String? box}) {
    _tvStyleRevision++;
    final style = TvSubtitleStyle(
      size: size ?? _tvSubs.size,
      color: color ?? _tvSubs.color,
      box: box ?? _tvSubs.box,
    );
    setState(() => _tvSubs = style);
    unawaited(style.save());
  }

  double _subDelay = 0;
  bool _subtitlesDisabled = false;

  // online subtitle search (OpenSubtitles)
  bool _subsOnline = false;
  bool _subBusy = false;
  String _subLang = 'en';
  String? _subError;
  String? _appliedSubName; // label of an applied online or local subtitle
  SubtitleTrack? _appliedSubTrack;
  List<SubResult> _subResults = [];
  final TextEditingController _subQueryCtrl = TextEditingController();

  // hold-to-speed
  double _savedRate = 1.0;
  bool _holding = false;

  // mini position
  Offset? _miniPos;

  static final bool _isDesktop =
      !kIsWeb && (Platform.isMacOS || Platform.isWindows || Platform.isLinux);
  static final bool _isAndroid = !kIsWeb && Platform.isAndroid;

  PlayerItem get _item => pc.item;
  bool get _isLive => pc.isLive;
  bool get _hasNext => pc.hasNext;
  bool get _hasPrev => pc.hasPrev;

  @override
  void initState() {
    super.initState();
    pc.addListener(_onPc);
    sc.addListener(_onSplit);
    Pip.instance.init();
    Pip.instance.active.addListener(_onPip);
    ScreenBrightness.instance.application
        .then((b) => _curBri = b)
        .catchError((_) => _curBri = 0.5);
  }

  @override
  void dispose() {
    pc.removeListener(_onPc);
    sc.removeListener(_onSplit);
    _pcPlaySub?.cancel();
    _scPlaySub?.cancel();
    Pip.instance.active.removeListener(_onPip);
    _hideTimer?.cancel();
    _hudTimer?.cancel();
    _sleepTimer?.cancel();
    _restoreBrightness();
    if (!_isDesktop) {
      SystemChrome.setPreferredOrientations([]);
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    }
    _subQueryCtrl.dispose();
    _recoveryActionFocus.dispose();
    _transportFocus.dispose();
    _focus.dispose();
    _panelFocusScope.dispose();
    _playerFocusScope.dispose();
    super.dispose();
  }

  void _onPip() {
    if (mounted) setState(() {});
  }

  void _onSplit() {
    if (mounted) setState(() {});
  }

  // ---- split screen ----
  Player get _mainPlayer => _splitMainIsPc ? pc.player! : sc.player!;
  StreamSubscription<bool>? _pcPlaySub, _scPlaySub;

  /// Route audio to the big (main) slot, mute the other.
  void _applySplitAudio() {
    if (!sc.active) return;
    (_splitMainIsPc ? pc.player! : sc.player!).setVolume(_muted ? 0 : _curVol);
    (_splitMainIsPc ? sc.player! : pc.player!).setVolume(0);
  }

  /// Whichever stream is actually playing becomes the primary (big + audio):
  /// if the current main stalls/fails/pauses while the other is playing, swap.
  void _watchSplitPlay() {
    _pcPlaySub?.cancel();
    _scPlaySub?.cancel();
    _pcPlaySub = pc.player?.stream.playing.listen((_) => _autoPromote());
    _scPlaySub = sc.player?.stream.playing.listen((_) => _autoPromote());
  }

  void _autoPromote() {
    if (!sc.active || !mounted) return;
    final mainPlaying =
        (_splitMainIsPc ? pc.player! : sc.player!).state.playing;
    final otherPlaying =
        (_splitMainIsPc ? sc.player! : pc.player!).state.playing;
    if (!mainPlaying && otherPlaying) {
      setState(() => _splitMainIsPc = !_splitMainIsPc);
      _applySplitAudio();
    }
  }

  void _swapSplit() {
    setState(() => _splitMainIsPc = !_splitMainIsPc);
    _applySplitAudio();
    _scheduleHide();
  }

  /// Tap the small screen → it becomes the primary (big + audio) and plays.
  void _focusSmall() {
    final small = _splitMainIsPc ? sc.player! : pc.player!;
    setState(() {
      _splitMainIsPc = !_splitMainIsPc;
      _controls = true;
    });
    _applySplitAudio();
    if (!small.state.playing) small.play();
    _scheduleHide();
  }

  Future<void> _openSplitWith(PlayerItem it) async {
    _splitMainIsPc = true; // pc keeps audio; the new pick is the small one
    try {
      await sc.open(it);
      _applySplitAudio();
      _watchSplitPlay();
      setState(() {});
    } catch (_) {
      _flashHud('Unable to open the second stream', Icons.wifi_off_rounded);
    }
  }

  Future<void> _exitSplit() async {
    _pcPlaySub?.cancel();
    _scPlaySub?.cancel();
    _pcPlaySub = _scPlaySub = null;
    await sc.close();
    _splitMainIsPc = true;
    pc.player?.setVolume(_muted ? 0 : _curVol);
    if (mounted) setState(() {});
  }

  Future<void> _closeSplitPane({required bool primary}) async {
    if (!sc.active || _closingSplitPane) return;
    _closingSplitPane = true;
    final promoteSplitPlayer = splitCloseNeedsPromotion(
      persistentPlayerIsPrimary: _splitMainIsPc,
      closingPrimaryPane: primary,
    );
    try {
      if (!promoteSplitPlayer) {
        await _exitSplit();
        return;
      }

      // The surviving picture currently belongs to SplitController. Move its
      // item back to the persistent app player, which is the only controller
      // the normal single-player layout owns. Keep fullscreen intact during
      // the handoff and resume VOD from its current position.
      final survivor = sc.item;
      final resumeAt = sc.player?.state.position ?? Duration.zero;
      if (survivor == null) {
        await _exitSplit();
        return;
      }
      await _pcPlaySub?.cancel();
      await _scPlaySub?.cancel();
      _pcPlaySub = _scPlaySub = null;
      _promotingSplitItem = true;
      await sc.close();
      pc.stop(preserveReturnFocus: true);
      _splitMainIsPc = true;
      pc.open([survivor], 0, captureReturnFocus: false);
      pc.player?.setVolume(_muted ? 0 : _curVol);
      if (!survivor.isLive && resumeAt > Duration.zero) {
        unawaited(_resumePromotedSplitItem(survivor, resumeAt));
      }
    } finally {
      _promotingSplitItem = false;
      _closingSplitPane = false;
    }
  }

  Future<void> _resumePromotedSplitItem(
    PlayerItem expected,
    Duration position,
  ) async {
    final player = pc.player;
    if (player == null) return;
    try {
      await player.stream.duration
          .firstWhere((duration) => duration > Duration.zero)
          .timeout(const Duration(seconds: 8));
      if (!mounted || !pc.hasMedia || !identical(pc.item, expected)) return;
      await player.seek(position);
    } catch (_) {
      // If the provider does not expose a duration, normal playback still
      // continues from the beginning instead of losing the surviving pane.
    }
  }

  void _closeSplitPrimary() {
    unawaited(_closeSplitPane(primary: true));
  }

  void _closeSplitSecondary() {
    unawaited(_closeSplitPane(primary: false));
  }

  void _openSplitPicker() {
    _hideTimer?.cancel();
    setState(() {
      _controls = true;
      _panelKind = 'split';
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _panelFocusScope.requestFocus();
        _panelFocusScope.nextFocus();
      }
    });
  }

  void _openLiveHub() {
    if (!_isLive) return;
    _hideTimer?.cancel();
    setState(() {
      _controls = true;
      _panelKind = 'live-hub';
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _panelFocusScope.requestFocus();
        _panelFocusScope.nextFocus();
      }
    });
  }

  void _selectLiveHubItem(PlayerItem item, int? playlistIndex) {
    _closePanel();
    if (playlistIndex != null) {
      _go(playlistIndex);
      return;
    }
    final selectedKey = item.favRef?.key ?? item.url;
    final next = <PlayerItem>[
      item,
      for (final candidate in pc.items)
        if ((candidate.favRef?.key ?? candidate.url) != selectedKey) candidate,
    ];
    pc.open(next, 0);
    setState(() => _controls = true);
    _scheduleHide();
  }

  Widget _splitSmallBtn(
    IconData icon,
    String semanticLabel,
    VoidCallback onTap,
  ) => MouseRegion(
    cursor: SystemMouseCursors.click,
    child: RemoteTap(
      onTap: onTap,
      semanticLabel: semanticLabel,
      child: Container(
        padding: const EdgeInsets.all(7),
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: 0.55),
          shape: BoxShape.circle,
          border: Border.all(color: Colors.white24),
        ),
        child: Icon(icon, color: Colors.white, size: 20),
      ),
    ),
  );

  // Each libmpv surface is a persistent Video (never recreated) — only its rect
  // animates, so swapping the two is a smooth slide + resize.
  Widget _splitVideo(VideoController ctrl, Player p) => Stack(
    fit: StackFit.expand,
    children: [
      Video(
        controller: ctrl,
        controls: NoVideoControls,
        fit: BoxFit.contain,
        subtitleViewConfiguration: const SubtitleViewConfiguration(
          visible: false,
        ),
      ),
      _bufferingDot(p),
    ],
  );

  Widget _splitStack(double w, double h) {
    final bigW = w * 0.64;
    final smallW = w - bigW;
    const dur = Duration(milliseconds: 340);
    const curve = Curves.easeOutCubic;
    // Rects each PLAYER occupies (animate when the primary is swapped).
    final pcBig = _splitMainIsPc;
    final mainTitle = _splitMainIsPc ? _item.title : (sc.item?.title ?? '');
    final smallTitle = _splitMainIsPc ? (sc.item?.title ?? '') : _item.title;
    return MouseRegion(
      cursor: (_isDesktop && !_controls)
          ? SystemMouseCursors.none
          : MouseCursor.defer,
      onHover: _onHover,
      child: Stack(
        fit: StackFit.expand,
        children: [
          const ColoredBox(color: Colors.black),
          AnimatedPositioned(
            duration: dur,
            curve: curve,
            left: pcBig ? 0 : bigW,
            top: 0,
            width: pcBig ? bigW : smallW,
            height: h,
            child: _splitVideo(pc.controller!, pc.player!),
          ),
          AnimatedPositioned(
            duration: dur,
            curve: curve,
            left: pcBig ? bigW : 0,
            top: 0,
            width: pcBig ? smallW : bigW,
            height: h,
            child: _splitVideo(sc.controller!, sc.player!),
          ),
          Positioned(
            left: bigW - 1,
            top: 0,
            bottom: 0,
            width: 2,
            child: const ColoredBox(color: Colors.white24),
          ),
          // BIG (left) — tap toggles controls
          Positioned(
            left: 0,
            top: 0,
            width: bigW,
            height: h,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: _tap,
              child: const SizedBox.expand(),
            ),
          ),
          // SMALL (right) — tap to enlarge + play; title + muted + close
          Positioned(
            left: bigW,
            top: 0,
            width: smallW,
            height: h,
            child: _smallChrome(smallTitle),
          ),
          // MAIN controls, over the big-left region only
          Positioned(
            left: 0,
            top: 0,
            width: bigW,
            height: h,
            child: AnimatedOpacity(
              opacity: _controls ? 1 : 0,
              duration: const Duration(milliseconds: 220),
              child: IgnorePointer(
                ignoring: !_controls,
                child: _splitOverlay(mainTitle),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _smallChrome(String title) => RemoteTap(
    behavior: HitTestBehavior.opaque,
    onTap: _focusSmall, // tap the small screen → enlarge + play
    child: Stack(
      fit: StackFit.expand,
      children: [
        AnimatedOpacity(
          opacity: _controls ? 1 : 0,
          duration: const Duration(milliseconds: 220),
          child: IgnorePointer(
            ignoring: !_controls,
            child: Stack(
              fit: StackFit.expand,
              children: [
                const Center(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: Colors.black45,
                      shape: BoxShape.circle,
                    ),
                    child: Padding(
                      padding: EdgeInsets.all(11),
                      child: Icon(
                        Icons.open_in_full_rounded,
                        color: Colors.white,
                        size: 22,
                      ),
                    ),
                  ),
                ),
                Positioned(
                  top: 0,
                  left: 0,
                  right: 0,
                  child: Container(
                    padding: const EdgeInsets.fromLTRB(10, 6, 4, 8),
                    decoration: const BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [Color(0xCC000000), Colors.transparent],
                      ),
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 12.5,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                        const Icon(
                          Icons.volume_off_rounded,
                          color: Colors.white54,
                          size: 16,
                        ),
                        const SizedBox(width: 4),
                        _splitSmallBtn(
                          Icons.close_rounded,
                          'Close smaller pane',
                          _closeSplitSecondary,
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    ),
  );

  Widget _bufferingDot(Player p) => StreamBuilder<bool>(
    stream: p.stream.buffering,
    initialData: p.state.buffering,
    builder: (_, s) => (s.data ?? false)
        ? Center(
            child: CircularProgressIndicator(color: accent, strokeWidth: 2.4),
          )
        : const SizedBox.shrink(),
  );

  Widget _splitOverlay(String title) {
    return DefaultTextStyle.merge(
      style: const TextStyle(color: Colors.white),
      child: IconTheme.merge(
        data: const IconThemeData(color: Colors.white),
        child: Column(
          children: [
            Container(
              decoration: const BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [Color(0xCC000000), Colors.transparent],
                ),
              ),
              child: SafeArea(
                bottom: false,
                minimum: const EdgeInsets.fromLTRB(8, 8, 12, 8),
                child: Row(
                  children: [
                    IconButton(
                      onPressed: _minimize,
                      tooltip: 'Minimize player',
                      icon: const Icon(
                        Icons.keyboard_arrow_down_rounded,
                        color: Colors.white,
                        size: 30,
                      ),
                    ),
                    Expanded(
                      child: Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontWeight: FontWeight.w700),
                      ),
                    ),
                    IconButton(
                      onPressed: _closeSplitPrimary,
                      tooltip: 'Close larger pane',
                      icon: const Icon(
                        Icons.close_rounded,
                        color: Colors.white,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const Spacer(),
            StreamBuilder<bool>(
              stream: _mainPlayer.stream.playing,
              initialData: _mainPlayer.state.playing,
              builder: (_, s) {
                final playing = s.data ?? false;
                return MouseRegion(
                  cursor: SystemMouseCursors.click,
                  child: RemoteTap(
                    focusNode: _transportFocus,
                    semanticLabel: playing ? 'Pause' : 'Play',
                    onTap: () {
                      if (_splitMainIsPc) {
                        pc.togglePlayPause();
                      } else {
                        _mainPlayer.playOrPause();
                      }
                      _scheduleHide();
                    },
                    child: Container(
                      width: 72,
                      height: 72,
                      decoration: BoxDecoration(
                        color: accent,
                        shape: BoxShape.circle,
                        boxShadow: glow(accent, a: 0.5),
                      ),
                      child: Icon(
                        playing
                            ? Icons.pause_rounded
                            : Icons.play_arrow_rounded,
                        color: onAccent,
                        size: 40,
                      ),
                    ),
                  ),
                );
              },
            ),
            const Spacer(),
            Container(
              decoration: const BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.bottomCenter,
                  end: Alignment.topCenter,
                  colors: [Color(0xCC000000), Colors.transparent],
                ),
              ),
              child: SafeArea(
                top: false,
                minimum: const EdgeInsets.fromLTRB(12, 30, 12, 12),
                child: Row(
                  children: [
                    IconButton(
                      onPressed: () {
                        setState(() => _muted = !_muted);
                        _applySplitAudio();
                      },
                      icon: Icon(
                        _muted
                            ? Icons.volume_off_rounded
                            : Icons.volume_up_rounded,
                        color: Colors.white,
                      ),
                    ),
                    TextButton.icon(
                      onPressed: _swapSplit,
                      icon: const Icon(
                        Icons.swap_horiz_rounded,
                        color: Colors.white,
                      ),
                      label: const Text(
                        'Swap audio',
                        style: TextStyle(
                          color: Colors.white,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    const Spacer(),
                    IconButton(
                      onPressed: _toggleFullscreen,
                      icon: Icon(
                        _fullscreen
                            ? Icons.fullscreen_exit_rounded
                            : Icons.fullscreen_rounded,
                        color: Colors.white,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  void _onPc() {
    final has = pc.hasMedia;
    final recoveryFocusTarget = playerRecoveryFocusTargetFor(
      wasExhausted: _wasRetryExhausted,
      isExhausted: pc.retryExhausted,
      hasMedia: has,
      minimized: pc.minimized,
    );
    final itemUrl = has
        ? '${pc.item.url}\n${pc.item.progressKey ?? ''}\n${pc.item.title}'
        : null;
    // Only allow the OS to enter PiP when a video is actually loaded.
    Pip.instance.setAllowed(has && !DeviceProfile.isTelevision);
    if (has && itemUrl != _lastItemUrl) {
      if (DeviceProfile.isTelevision) unawaited(_loadTvSubtitleStyle());
      _resetForItem();
      _scheduleHide();
      // PlayerHost is mounted in the app overlay before media exists, so its
      // autofocus has already run. Claim remote focus whenever a new item opens
      // instead of leaving D-pad events on the page behind the video.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && pc.hasMedia && !pc.minimized) _focus.requestFocus();
      });
    } else if (!has &&
        playerShouldExitFullscreenOnMediaLoss(
          hadMedia: _hadMedia,
          promotingSplitItem: _promotingSplitItem,
        )) {
      _exitFullscreen();
      _restoreBrightness();
      if (sc.active) sc.close();
    }
    _lastItemUrl = itemUrl;
    _hadMedia = has;
    _wasRetryExhausted = pc.retryExhausted;
    if (mounted) setState(() {});
    if (recoveryFocusTarget != PlayerRecoveryFocusTarget.none) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !pc.hasMedia || pc.minimized) return;
        switch (recoveryFocusTarget) {
          case PlayerRecoveryFocusTarget.retryAction:
            final actionContext = _recoveryActionFocus.context;
            if (actionContext != null &&
                actionContext.mounted &&
                _recoveryActionFocus.canRequestFocus) {
              _recoveryActionFocus.requestFocus();
            }
          case PlayerRecoveryFocusTarget.player:
            _focus.requestFocus();
          case PlayerRecoveryFocusTarget.none:
            break;
        }
      });
    }
  }

  void _resetForItem() {
    _controls = true;
    _zoomScale = 1.0;
    _fit = BoxFit.contain;
    _rate = 1.0;
    _panelKind = null;
    _introDismissed = false;
    _subsOnline = false;
    _subBusy = false;
    _subError = null;
    _appliedSubName = null;
    _appliedSubTrack = null;
    _subtitlesDisabled = false;
    _subResults = [];
    _subQueryCtrl.text = _subCleanTitle(pc.item.title);
    pc.player?.setRate(1.0);
  }

  void _restoreBrightness() {
    if (!_brightnessChanged) return;
    _brightnessChanged = false;
    ScreenBrightness.instance.resetApplicationScreenBrightness().catchError(
      (_) {},
    );
  }

  void _exitFullscreen() {
    if (_isDesktop) {
      if (_fullscreen) windowManager.setFullScreen(false);
    } else {
      SystemChrome.setPreferredOrientations([]);
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    }
    _fullscreen = false;
  }

  void _minimize() {
    if (sc.active) _exitSplit();
    if (_fullscreen) _exitFullscreen();
    _panelKind = null;
    _restoreBrightness();
    pc.minimize();
    _focus.unfocus();
  }

  void _close() {
    if (sc.active) sc.close();
    _exitFullscreen();
    pc.stop(restoreFocus: true);
    _focus.unfocus();
  }

  bool _handleSystemBack() {
    if (!pc.hasMedia || pc.minimized) return false;
    switch (playerBackActionFor(panelOpen: _panelKind != null)) {
      case PlayerBackAction.closePanel:
        _closePanel();
      case PlayerBackAction.minimize:
        _minimize();
    }
    return true;
  }

  void _expand() {
    pc.expand();
    _controls = true;
    _scheduleHide();
    _focus.requestFocus();
  }

  void _enterControlFocus() {
    _hideTimer?.cancel();
    if (!_controls) setState(() => _controls = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || pc.minimized) return;
      if (_panelKind != null) {
        _panelFocusScope.requestFocus();
        _panelFocusScope.nextFocus();
      } else if (_transportFocus.context case final transportContext?
          when transportContext.mounted) {
        _transportFocus.requestFocus();
      } else {
        _playerFocusScope.nextFocus();
      }
    });
  }

  void _go(int i) {
    pc.go(i);
    setState(() => _controls = true);
    _scheduleHide();
  }

  void _scheduleHide() {
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(seconds: 4), () {
      if (mounted &&
          !pc.minimized &&
          playerControlsCanAutoHide(
            isTelevision: DeviceProfile.isTelevision,
            focusWithinPlayer: _playerFocusScope.hasFocus,
          ) &&
          _panelKind == null &&
          (pc.player?.state.playing ?? false)) {
        setState(() => _controls = false);
      }
    });
  }

  void _tap() {
    setState(() => _controls = !_controls);
    if (_controls) _scheduleHide();
  }

  void _seekBy(int secs) {
    final p = pc.player!.state.position + Duration(seconds: secs);
    pc.player!.seek(p < Duration.zero ? Duration.zero : p);
    _scheduleHide();
  }

  void _seekFromHeldKey(int direction, KeyEvent event) {
    final key = event.logicalKey;
    if (event is KeyDownEvent || _heldSeekKey != key) {
      _heldSeekKey = key;
      _heldSeekAnchor = pc.player!.state.position;
      _heldSeekRepeats = 0;
    } else if (event is KeyRepeatEvent) {
      _heldSeekRepeats++;
    }
    final distance = playerHeldSeekDistanceSeconds(_heldSeekRepeats);
    var target = _heldSeekAnchor.inSeconds + direction * distance;
    final duration = pc.player!.state.duration.inSeconds;
    if (duration > 0) target = target.clamp(0, duration);
    if (target < 0) target = 0;
    pc.player!.seek(Duration(seconds: target));
    _scheduleHide();
    _flashSeekHud(direction * distance);
  }

  Future<void> _toggleFullscreen() async {
    _fullscreen = !_fullscreen;
    if (_isDesktop) {
      await windowManager.setFullScreen(_fullscreen);
    } else if (_fullscreen) {
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    } else {
      await SystemChrome.setPreferredOrientations([]);
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    }
    if (mounted) setState(() {});
  }

  void _toggleMute() {
    _muted = !_muted;
    if (!_muted && _curVol == 0) _curVol = 100;
    pc.player!.setVolume(_muted ? 0 : _curVol);
    setState(() {});
  }

  void _adjustVolume(double delta) {
    final current = _muted ? _curVol : pc.player!.state.volume;
    _curVol = (current + delta).clamp(0.0, 100.0);
    _muted = _curVol == 0;
    pc.player!.setVolume(_curVol);
    _flashHud(
      '${_curVol.round()}%',
      _muted ? Icons.volume_off_rounded : Icons.volume_up_rounded,
      value: _curVol / 100,
    );
    _scheduleHide();
  }

  // ---- build ----
  @override
  Widget build(BuildContext context) {
    if (!pc.hasMedia || pc.controller == null) {
      return const IgnorePointer(child: SizedBox.expand());
    }
    // In PiP the OS shows the whole activity shrunk — force the video full-bleed
    // and drop all chrome so only the picture is visible.
    final pip = Pip.instance.active.value;
    final mini = pc.minimized && !pip;
    return FocusScope(
      node: _playerFocusScope,
      child: FocusTraversalGroup(
        policy: _remoteTraversalPolicy,
        child: Focus(
          focusNode: _focus,
          autofocus: true,
          onKeyEvent: _onKey,
          child: LayoutBuilder(
            builder: (context, con) {
              final w = con.maxWidth, h = con.maxHeight;
              final wide = w >= 900;
              final mw = wide ? 340.0 : 200.0,
                  mh = (wide ? 340.0 : 200.0) * 9 / 16;
              final margin = wide ? 24.0 : 12.0,
                  bottomGap = wide ? 24.0 : 108.0;
              _miniPos ??= Offset(w - mw - margin, h - mh - bottomGap);
              final mx = _miniPos!.dx.clamp(8.0, (w - mw - 8).clamp(8.0, w));
              final my = _miniPos!.dy.clamp(8.0, (h - mh - 8).clamp(8.0, h));

              // Split-screen: two videos side by side (big = audio + controls).
              if (sc.active && !mini && !pip) return _splitStack(w, h);

              return Stack(
                children: [
                  if (!mini)
                    const Positioned.fill(
                      child: ColoredBox(color: Colors.black),
                    ),
                  // The single persistent video — only its rect/shape animate.
                  AnimatedPositioned(
                    duration: const Duration(milliseconds: 280),
                    curve: Curves.easeOutCubic,
                    left: mini ? mx : 0,
                    top: mini ? my : 0,
                    width: mini ? mw : w,
                    height: mini ? mh : h,
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 280),
                      curve: Curves.easeOutCubic,
                      decoration: BoxDecoration(
                        color: Colors.black,
                        borderRadius: BorderRadius.circular(
                          lumenCorner(mini ? 14 : 0),
                        ),
                        border: mini ? Border.all(color: Colors.white24) : null,
                        boxShadow: mini
                            ? const [
                                BoxShadow(
                                  color: Colors.black54,
                                  blurRadius: 22,
                                  offset: Offset(0, 10),
                                ),
                              ]
                            : null,
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: Transform.scale(
                        scale: mini ? 1.0 : _zoomScale,
                        child: Video(
                          controller: pc.controller!,
                          controls: NoVideoControls,
                          fit: mini ? BoxFit.cover : _fit,
                          subtitleViewConfiguration: SubtitleViewConfiguration(
                            visible: playerSubtitleViewVisibleFor(
                              minimized: mini,
                              subtitlesDisabled: _subtitlesDisabled,
                            ),
                            style: TextStyle(
                              height: 1.4,
                              fontSize:
                                  32.0 *
                                  (DeviceProfile.isTelevision
                                      ? TvSubtitleStyle.sizes[_tvSubs.size]!
                                      : _subScale),
                              color: DeviceProfile.isTelevision
                                  ? TvSubtitleStyle.colors[_tvSubs.color]
                                  : Colors.white,
                              backgroundColor: DeviceProfile.isTelevision
                                  ? TvSubtitleStyle.backgrounds[_tvSubs.box]
                                  : _subBg
                                  ? Colors.black54
                                  : Colors.transparent,
                              fontWeight: FontWeight.w600,
                              shadows: const [
                                Shadow(color: Colors.black, blurRadius: 6),
                              ],
                            ),
                            padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
                          ),
                        ),
                      ),
                    ),
                  ),
                  if (mini)
                    _miniLayer(mx, my, mw, mh)
                  else if (!pip)
                    _fullLayer(),
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  // Desktop: any mouse movement reveals the controls, and the cursor is hidden
  // while they're hidden during playback (like a native video player).
  void _onHover(PointerHoverEvent e) {
    if (!_isDesktop) return;
    if (!_controls && mounted) setState(() => _controls = true);
    _scheduleHide();
  }

  Widget _fullLayer() {
    return Positioned.fill(
      child: Stack(
        fit: StackFit.expand,
        children: [
          MouseRegion(
            opaque: false,
            cursor: (_isDesktop && !_controls)
                ? SystemMouseCursors.none
                : MouseCursor.defer,
            onHover: _onHover,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: _tap,
              onDoubleTapDown: (d) => _doubleTapX = d.localPosition.dx,
              onDoubleTap: _onDoubleTap,
              onLongPressStart: _isLive ? null : (_) => _holdSpeedStart(),
              onLongPressEnd: _isLive ? null : (_) => _holdSpeedEnd(),
              onScaleStart: _onScaleStart,
              onScaleUpdate: _onScaleUpdate,
              onScaleEnd: _onScaleEnd,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  _hudOverlay(),
                  _overlay(),
                  // Terminal recovery stays above the complete bottom stack.
                  _recoveryOverlay(),
                  // Skip-intro / Up-next prompts (shown regardless of control chrome).
                  _autoOverlays(),
                ],
              ),
            ),
          ),
          if (_panelKind != null) _panel(),
        ],
      ),
    );
  }

  Widget _playbackStatusPill() => StreamBuilder<bool>(
    stream: pc.player!.stream.buffering,
    initialData: pc.player!.state.buffering,
    builder: (_, snapshot) {
      final presentation = playerTransientStatusFor(
        buffering: snapshot.data ?? false,
        reconnectStatus: pc.reconnectStatus,
        retryExhausted: pc.retryExhausted,
      );
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 4),
        child: Semantics(
          liveRegion: true,
          child: AnimatedSwitcher(
            duration: const Duration(milliseconds: 180),
            child: presentation != PlayerTransientStatus.none
                ? Center(
                    // Keep one key while visible so buffering -> connecting
                    // updates in place instead of cross-fading two labels.
                    key: const ValueKey('player-playback-status-pill'),
                    child: Container(
                      constraints: const BoxConstraints(maxWidth: 520),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 9,
                      ),
                      decoration: BoxDecoration(
                        color: const Color(0xE6101112),
                        borderRadius: BorderRadius.circular(lumenCorner(999)),
                        border: Border.all(color: Colors.white12),
                        boxShadow: const [
                          BoxShadow(color: Colors.black45, blurRadius: 18),
                        ],
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(
                              color: accent,
                              strokeWidth: 2.2,
                            ),
                          ),
                          const SizedBox(width: 9),
                          Flexible(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  presentation ==
                                          PlayerTransientStatus.connecting
                                      ? pc.reconnectStatus!
                                      : (_isLive
                                            ? 'Catching up to live'
                                            : 'Buffering'),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                                if (presentation ==
                                    PlayerTransientStatus.connecting) ...[
                                  const SizedBox(height: 2),
                                  Text(
                                    pc.reconnectAttempt > 0
                                        ? 'Restoring the stream automatically'
                                        : (_isLive
                                              ? 'Tuning the live feed'
                                              : 'Preparing playback'),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      color: Colors.white60,
                                      fontSize: 11,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                          if (presentation ==
                                  PlayerTransientStatus.connecting &&
                              pc.reconnectAttempt > 0) ...[
                            const SizedBox(width: 9),
                            IconButton(
                              tooltip: 'Stop automatic retry',
                              visualDensity: VisualDensity.compact,
                              style: IconButton.styleFrom(
                                foregroundColor: Colors.white70,
                                backgroundColor: Colors.white10,
                              ),
                              onPressed: pc.cancelRecovery,
                              icon: const Icon(Icons.stop_rounded, size: 18),
                            ),
                          ],
                        ],
                      ),
                    ),
                  )
                : const SizedBox.shrink(
                    key: ValueKey('player-buffering-hidden'),
                  ),
          ),
        ),
      );
    },
  );

  Widget _miniLayer(double mx, double my, double mw, double mh) {
    return Positioned(
      left: mx,
      top: my,
      width: mw,
      height: mh,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _expand,
        onPanUpdate: (d) => setState(() => _miniPos = Offset(mx, my) + d.delta),
        child: Stack(
          children: [
            const Positioned.fill(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      Colors.black26,
                      Colors.transparent,
                      Colors.black45,
                    ],
                    stops: [0, 0.45, 1],
                  ),
                ),
              ),
            ),
            Align(
              alignment: Alignment.center,
              child: StreamBuilder<bool>(
                stream: pc.player!.stream.playing,
                initialData: pc.player!.state.playing,
                builder: (_, s) => _miniBtn(
                  (s.data ?? false)
                      ? Icons.pause_rounded
                      : Icons.play_arrow_rounded,
                  pc.togglePlayPause,
                  28,
                ),
              ),
            ),
            Positioned(
              right: 2,
              top: 2,
              child: _miniBtn(Icons.close_rounded, _close, 18),
            ),
            Positioned(
              left: 2,
              top: 2,
              child: _miniBtn(Icons.open_in_full_rounded, _expand, 18),
            ),
          ],
        ),
      ),
    );
  }

  Widget _miniBtn(IconData icon, VoidCallback onTap, double size) =>
      MouseRegion(
        cursor: SystemMouseCursors.click,
        child: RemoteTap(
          onTap: onTap,
          child: Container(
            margin: const EdgeInsets.all(5),
            padding: const EdgeInsets.all(5),
            decoration: BoxDecoration(
              color: Colors.black.withValues(alpha: 0.5),
              shape: BoxShape.circle,
            ),
            child: Icon(icon, color: Colors.white, size: size),
          ),
        ),
      );

  KeyEventResult _onKey(FocusNode node, KeyEvent e) {
    if (e is KeyUpEvent && e.logicalKey == _heldSeekKey) {
      _heldSeekKey = null;
      _heldSeekAnchor = Duration.zero;
      _heldSeekRepeats = 0;
      return KeyEventResult.handled;
    }
    if (pc.minimized || (e is! KeyDownEvent && e is! KeyRepeatEvent)) {
      return KeyEventResult.ignored;
    }
    final k = e.logicalKey;
    final isBack =
        k == LogicalKeyboardKey.escape ||
        k == LogicalKeyboardKey.goBack ||
        k == LogicalKeyboardKey.browserBack;
    final isMediaPlayPause =
        k == LogicalKeyboardKey.mediaPlayPause ||
        k == LogicalKeyboardKey.mediaPlay ||
        k == LogicalKeyboardKey.mediaPause;
    final keyboardCommand = playerKeyboardCommandFor(
      k,
      isTelevision: DeviceProfile.isTelevision,
    );

    // Dedicated media keys are also global on desktop. Android TV remotes can
    // report their centre button as Play/Pause, so TV keeps the focused-control
    // activation behavior below instead.
    if (isMediaPlayPause && !DeviceProfile.isTelevision) {
      if (e is KeyRepeatEvent) return KeyEventResult.handled;
      if (k == LogicalKeyboardKey.mediaPlay) {
        pc.player!.play();
      } else if (k == LogicalKeyboardKey.mediaPause) {
        pc.player!.pause();
      } else {
        pc.togglePlayPause();
      }
      setState(() => _controls = true);
      _scheduleHide();
      return KeyEventResult.handled;
    }

    // Keyboard transport controls are global within the player. They must keep
    // working when a visible button, slider, or side panel owns primary focus.
    // Only seek and volume commands repeat while a key is held down.
    if (keyboardCommand != null) {
      final repeatable =
          keyboardCommand == PlayerKeyboardCommand.seekBackward ||
          keyboardCommand == PlayerKeyboardCommand.seekForward ||
          keyboardCommand == PlayerKeyboardCommand.volumeUp ||
          keyboardCommand == PlayerKeyboardCommand.volumeDown;
      if (e is KeyRepeatEvent && !repeatable) {
        return KeyEventResult.handled;
      }
      switch (keyboardCommand) {
        case PlayerKeyboardCommand.togglePlayPause:
          pc.togglePlayPause();
          setState(() => _controls = true);
          _scheduleHide();
        case PlayerKeyboardCommand.previousItem:
          if (_hasPrev) _go(pc.index - 1);
        case PlayerKeyboardCommand.nextItem:
          if (_hasNext) _go(pc.index + 1);
        case PlayerKeyboardCommand.seekBackward:
          if (!_isLive) {
            _seekFromHeldKey(-1, e);
          }
        case PlayerKeyboardCommand.seekForward:
          if (!_isLive) {
            _seekFromHeldKey(1, e);
          }
        case PlayerKeyboardCommand.volumeUp:
          _adjustVolume(5);
        case PlayerKeyboardCommand.volumeDown:
          _adjustVolume(-5);
        case PlayerKeyboardCommand.toggleMute:
          _toggleMute();
          _flashHud(
            _muted ? 'Muted' : '${_curVol.round()}%',
            _muted ? Icons.volume_off_rounded : Icons.volume_up_rounded,
            value: _muted ? 0 : _curVol / 100,
          );
        case PlayerKeyboardCommand.toggleFullscreen:
          _toggleFullscreen();
        case PlayerKeyboardCommand.openLiveHub:
          _openLiveHub();
        case PlayerKeyboardCommand.stop:
          _close();
      }
      return KeyEventResult.handled;
    }
    // Once a visible control owns focus, let Flutter's directional traversal
    // and ActivateIntent handle the D-pad. Back always returns to the prior
    // app screen in one press, except while a side panel is open (where it
    // closes that panel first).
    if (!_focus.hasPrimaryFocus) {
      if (isBack) {
        if (_panelKind != null) {
          _closePanel();
        } else {
          _minimize();
        }
        return KeyEventResult.handled;
      }
      if (isMediaPlayPause) {
        // Some inexpensive TV remotes report D-pad centre as Play/Pause. In
        // button-focus mode it must activate the highlighted button.
        final target = FocusManager.instance.primaryFocus?.context;
        if (target != null) {
          Actions.maybeInvoke<ActivateIntent>(target, const ActivateIntent());
          _scheduleHide();
          return KeyEventResult.handled;
        }
      }
      return KeyEventResult.ignored;
    }
    // TV remote / D-pad center, gamepad A, keyboard space/enter → show controls
    // first if hidden, otherwise play/pause (direct transport — the expected
    // TV video UX, no focus-hunting among tiny buttons).
    final isSelect =
        k == LogicalKeyboardKey.select ||
        k == LogicalKeyboardKey.enter ||
        k == LogicalKeyboardKey.numpadEnter ||
        k == LogicalKeyboardKey.accept ||
        k == LogicalKeyboardKey.execute ||
        k == LogicalKeyboardKey.gameButtonA;
    if (isSelect) {
      if (!_controls) {
        setState(() => _controls = true);
      } else {
        pc.togglePlayPause();
      }
      _scheduleHide();
    } else if (isMediaPlayPause) {
      pc.togglePlayPause();
      setState(() => _controls = true);
      _scheduleHide();
    } else if (k == LogicalKeyboardKey.mediaTrackNext ||
        k == LogicalKeyboardKey.channelUp) {
      if (_hasNext) _go(pc.index + 1);
    } else if (k == LogicalKeyboardKey.mediaTrackPrevious ||
        k == LogicalKeyboardKey.channelDown) {
      if (_hasPrev) _go(pc.index - 1);
    } else if (k == LogicalKeyboardKey.mediaFastForward ||
        k == LogicalKeyboardKey.mediaSkipForward) {
      if (!_isLive) {
        _seekFromHeldKey(1, e);
      } else if (_hasNext) {
        _go(pc.index + 1);
      }
    } else if (k == LogicalKeyboardKey.mediaRewind ||
        k == LogicalKeyboardKey.mediaSkipBackward) {
      if (!_isLive) {
        _seekFromHeldKey(-1, e);
      } else if (_hasPrev) {
        _go(pc.index - 1);
      }
    } else if (k == LogicalKeyboardKey.arrowUp ||
        k == LogicalKeyboardKey.arrowDown ||
        k == LogicalKeyboardKey.arrowLeft ||
        k == LogicalKeyboardKey.arrowRight) {
      // First direction enters the player focus group. Subsequent directions
      // are handled by Flutter's spatial traversal on the focused control.
      _enterControlFocus();
    } else if (isBack) {
      _minimize();
    } else {
      return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  // ---- gestures ----
  void _onDoubleTap() {
    final w = MediaQuery.of(context).size.width;
    if (_zoomScale > 1.05) {
      setState(() => _zoomScale = 1.0);
      _scheduleHide();
      return;
    }
    if (!_isLive && _doubleTapX < w * 0.35) {
      _seekBy(-10);
      _flashSeekHud(-10);
    } else if (!_isLive && _doubleTapX > w * 0.65) {
      _seekBy(10);
      _flashSeekHud(10);
    } else {
      pc.togglePlayPause();
      _scheduleHide();
    }
  }

  void _onScaleStart(ScaleStartDetails d) {
    _gMode = null;
    _gAccum = 0;
    _zoomStart = _zoomScale;
    _gStartPos = pc.player!.state.position;
    _curVol = pc.player!.state.volume;
  }

  void _onScaleUpdate(ScaleUpdateDetails d) {
    if (d.pointerCount >= 2) {
      setState(() => _zoomScale = (_zoomStart * d.scale).clamp(1.0, 4.0));
      return;
    }
    final w = MediaQuery.of(context).size.width;
    final dx = d.focalPointDelta.dx, dy = d.focalPointDelta.dy;
    _gMode ??= dx.abs() > dy.abs()
        ? (_isLive ? 'none' : 'seek')
        : (d.localFocalPoint.dx < w / 2 ? 'bri' : 'vol');

    switch (_gMode) {
      case 'seek':
        _gAccum += dx;
        final dur = pc.player!.state.duration.inSeconds;
        var target = (_gStartPos.inSeconds + (_gAccum * 0.25)).round();
        if (dur > 0) target = target.clamp(0, dur);
        if (target < 0) target = 0;
        _gSeekTarget = Duration(seconds: target);
        final delta = target - _gStartPos.inSeconds;
        _flashHud(
          '${delta >= 0 ? '+' : '−'}${_fmt(Duration(seconds: delta.abs()))}   ${_fmt(_gSeekTarget)}',
          delta >= 0 ? Icons.fast_forward_rounded : Icons.fast_rewind_rounded,
          persist: true,
        );
      case 'vol':
        _curVol = (_curVol - dy * 0.4).clamp(0.0, 100.0);
        pc.player!.setVolume(_curVol);
        _muted = _curVol == 0;
        _flashHud(
          '${_curVol.round()}%',
          _curVol == 0 ? Icons.volume_off_rounded : Icons.volume_up_rounded,
          value: _curVol / 100,
          persist: true,
        );
      case 'bri':
        _curBri = (_curBri - dy * 0.003).clamp(0.0, 1.0);
        _brightnessChanged = true;
        ScreenBrightness.instance
            .setApplicationScreenBrightness(_curBri)
            .catchError((_) {});
        _flashHud(
          '${(_curBri * 100).round()}%',
          Icons.brightness_6_rounded,
          value: _curBri,
          persist: true,
        );
    }
  }

  void _onScaleEnd(ScaleEndDetails d) {
    if (_gMode == 'seek') pc.player!.seek(_gSeekTarget);
    _gMode = null;
    _hideHud();
    _scheduleHide();
  }

  void _holdSpeedStart() {
    _holding = true;
    _savedRate = _rate;
    pc.player!.setRate(2.0);
    _flashHud('2× speed', Icons.fast_forward_rounded, persist: true);
  }

  void _holdSpeedEnd() {
    if (!_holding) return;
    _holding = false;
    pc.player!.setRate(_savedRate);
    _hideHud();
  }

  Future<void> _setSubDelay(double v) async {
    _subDelay = double.parse(v.toStringAsFixed(1));
    try {
      await (pc.player!.platform as dynamic)?.setProperty(
        'sub-delay',
        '$_subDelay',
      );
    } catch (_) {}
    setState(() {});
  }

  void _flashHud(
    String text,
    IconData icon, {
    double? value,
    bool persist = false,
    PlayerHudPlacement placement = PlayerHudPlacement.center,
  }) {
    _hudTimer?.cancel();
    setState(() {
      _hud = text;
      _hudIcon = icon;
      _hudValue = value;
      _hudPlacement = placement;
    });
    if (!persist)
      _hudTimer = Timer(
        const Duration(milliseconds: 650),
        () => mounted ? setState(() => _hud = null) : null,
      );
  }

  void _flashSeekHud(int seconds) => _flashHud(
    playerSeekHudLabelFor(seconds),
    seconds < 0 ? Icons.replay_10_rounded : Icons.forward_10_rounded,
    placement: playerSeekHudPlacementFor(
      isTelevision: DeviceProfile.isTelevision,
      seconds: seconds,
    ),
  );

  void _hideHud() {
    _hudTimer?.cancel();
    _hudTimer = Timer(
      const Duration(milliseconds: 450),
      () => mounted ? setState(() => _hud = null) : null,
    );
  }

  /// A low-profile terminal recovery dock. Transient connection and buffering
  /// messages use the shared top status lane instead.
  Widget _recoveryOverlay() {
    if (!pc.retryExhausted) {
      return const SizedBox.shrink();
    }

    final television = DeviceProfile.isTelevision;
    return SafeArea(
      minimum: const EdgeInsets.all(16),
      child: Align(
        alignment: Alignment.bottomCenter,
        child: AnimatedPadding(
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOutCubic,
          padding: EdgeInsets.only(
            bottom: playerRecoveryBottomInsetFor(
              controlsVisible: _controls,
              isLive: _isLive,
            ),
          ),
          child: Semantics(
            liveRegion: true,
            label: pc.playbackError ?? 'Stream unavailable',
            child: Container(
              constraints: BoxConstraints(maxWidth: television ? 760 : 520),
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
              decoration: BoxDecoration(
                color: const Color(0xE8121514),
                borderRadius: BorderRadius.circular(lumenCorner(18)),
                border: Border.all(color: Colors.white24),
                boxShadow: const [
                  BoxShadow(
                    color: Colors.black45,
                    blurRadius: 24,
                    offset: Offset(0, 10),
                  ),
                ],
              ),
              child: _unavailableState(),
            ),
          ),
        ),
      ),
    );
  }

  Widget _unavailableState() => LayoutBuilder(
    key: const ValueKey('stream-unavailable'),
    builder: (context, constraints) {
      final message = (pc.playbackError ?? '').isNotEmpty
          ? pc.playbackError!
          : (pc.failure?.suggestion ?? 'This source is not responding yet.');
      final copy = Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: constraints.maxWidth >= 560
            ? CrossAxisAlignment.start
            : CrossAxisAlignment.center,
        children: [
          Text(
            _isLive ? 'Live feed paused' : 'Playback paused',
            textAlign: constraints.maxWidth >= 560
                ? TextAlign.left
                : TextAlign.center,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 14.5,
              fontWeight: FontWeight.w800,
            ),
          ),
          const SizedBox(height: 3),
          Text(
            message,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            textAlign: constraints.maxWidth >= 560
                ? TextAlign.left
                : TextAlign.center,
            style: const TextStyle(
              color: Colors.white60,
              fontSize: 11.5,
              height: 1.3,
            ),
          ),
        ],
      );
      final actions = Wrap(
        alignment: WrapAlignment.center,
        spacing: 8,
        runSpacing: 8,
        children: [
          FilledButton.icon(
            autofocus: true,
            focusNode: _recoveryActionFocus,
            style: FilledButton.styleFrom(
              backgroundColor: accent,
              foregroundColor: onAccent,
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
            ),
            onPressed: () {
              pc.retryNow();
              setState(() {});
            },
            icon: const Icon(Icons.refresh_rounded, size: 17),
            label: const Text('Retry stream'),
          ),
          if (_isAndroid)
            IconButton(
              tooltip: 'Open Android compatibility player',
              style:
                  IconButton.styleFrom(
                    foregroundColor: Colors.white,
                    backgroundColor: Colors.white10,
                  ).copyWith(
                    side: lumenControlSide(
                      resting: const BorderSide(color: Colors.white24),
                      focused: accent,
                    ),
                  ),
              onPressed: () async {
                final opened = await AndroidCompatibilityPlayer.open(
                  url: pc.activeSourceUrl,
                  title: _item.title,
                  isLive: _item.isLive,
                  headers: {
                    'User-Agent': 'VLC/3.0.20 LibVLC/3.0.20',
                    'Accept': '*/*',
                    ..._item.httpHeaders,
                  },
                );
                if (!mounted) return;
                if (opened) {
                  _close();
                } else {
                  _flashHud(
                    'Android player is unavailable',
                    Icons.error_outline_rounded,
                  );
                }
              },
              icon: const Icon(Icons.android_rounded, size: 19),
            ),
          IconButton(
            tooltip: 'Playback information',
            style:
                IconButton.styleFrom(
                  foregroundColor: Colors.white,
                  backgroundColor: Colors.white10,
                ).copyWith(
                  side: lumenControlSide(
                    resting: const BorderSide(color: Colors.white24),
                    focused: accent,
                  ),
                ),
            onPressed: _openDiagnostics,
            icon: const Icon(Icons.info_outline_rounded, size: 19),
          ),
          if (_hasNext)
            IconButton(
              tooltip: 'Next channel',
              style:
                  IconButton.styleFrom(
                    foregroundColor: Colors.white,
                    backgroundColor: Colors.white10,
                  ).copyWith(
                    side: lumenControlSide(
                      resting: const BorderSide(color: Colors.white24),
                      focused: accent,
                    ),
                  ),
              onPressed: () => _go(pc.index + 1),
              icon: const Icon(Icons.skip_next_rounded, size: 20),
            ),
          TextButton(
            style: TextButton.styleFrom(foregroundColor: Colors.white70),
            onPressed: _minimize,
            child: const Text('Browse'),
          ),
        ],
      );
      final statusIcon = Container(
        width: 38,
        height: 38,
        decoration: BoxDecoration(
          color: accent.withValues(alpha: 0.13),
          shape: BoxShape.circle,
        ),
        child: Icon(Icons.sensors_off_rounded, color: accent, size: 20),
      );

      if (constraints.maxWidth < 560) {
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            statusIcon,
            const SizedBox(height: 9),
            copy,
            const SizedBox(height: 11),
            actions,
          ],
        );
      }
      return Row(
        children: [
          statusIcon,
          const SizedBox(width: 13),
          Expanded(child: copy),
          const SizedBox(width: 14),
          actions,
        ],
      );
    },
  );

  Widget _hudOverlay() {
    if (_hud == null) return const SizedBox.shrink();
    final alignment = switch (_hudPlacement) {
      PlayerHudPlacement.left => const Alignment(-0.72, 0),
      PlayerHudPlacement.center => Alignment.center,
      PlayerHudPlacement.right => const Alignment(0.72, 0),
    };
    return SafeArea(
      minimum: const EdgeInsets.symmetric(horizontal: 24),
      child: Align(
        alignment: alignment,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
          decoration: BoxDecoration(
            color: Colors.black.withValues(alpha: 0.6),
            borderRadius: BorderRadius.circular(lumenCorner(16)),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(_hudIcon, color: Colors.white, size: 30),
              const SizedBox(height: 8),
              Text(
                _hud!,
                style: const TextStyle(
                  color: Colors.white,
                  fontWeight: FontWeight.w700,
                ),
              ),
              if (_hudValue != null) ...[
                const SizedBox(height: 8),
                SizedBox(
                  width: 120,
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(lumenCorner(2)),
                    child: LinearProgressIndicator(
                      value: _hudValue,
                      minHeight: 4,
                      backgroundColor: Colors.white24,
                      valueColor: const AlwaysStoppedAnimation(Colors.white),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  void _setSleep(int minutes) {
    _sleepMin = minutes;
    _sleepTimer?.cancel();
    if (minutes > 0) {
      _sleepTimer = Timer(Duration(minutes: minutes), () {
        pc.pause();
        if (mounted) setState(() => _sleepMin = 0);
      });
    }
    setState(() {});
  }

  // ---- skip-intro / up-next overlays ----
  Widget _autoOverlays() {
    if (_isLive) return const SizedBox.shrink();
    final isEpisode = pc.item.progressKey?.startsWith('ep:') ?? false;
    return StreamBuilder<Duration>(
      stream: pc.player!.stream.position,
      builder: (_, snap) {
        final secs = (snap.data ?? Duration.zero).inSeconds;
        final total = pc.player!.state.duration.inSeconds;
        final remaining = total - secs;
        // Up-next countdown takes priority near the end.
        if (_hasNext &&
            pc.autoAdvance &&
            total > 0 &&
            remaining >= 0 &&
            remaining <= 20) {
          return _nextEpisodeCard(remaining);
        }
        // Skip intro for episodes, early in playback.
        if (isEpisode && !_introDismissed && secs >= 5 && secs < 80) {
          return _skipIntroPill();
        }
        return const SizedBox.shrink();
      },
    );
  }

  Widget _skipIntroPill() {
    return Positioned(
      right: 24,
      bottom: 100,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: RemoteTap(
          onTap: () {
            pc.player!.seek(const Duration(seconds: 90));
            setState(() => _introDismissed = true);
            _scheduleHide();
          },
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
            decoration: BoxDecoration(
              color: Colors.black.withValues(alpha: 0.65),
              borderRadius: BorderRadius.circular(lumenCorner(12)),
              border: Border.all(color: Colors.white24),
            ),
            child: const Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  'Skip to 1:30',
                  style: TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                SizedBox(width: 6),
                Icon(Icons.fast_forward_rounded, color: Colors.white, size: 18),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _nextEpisodeCard(int remaining) {
    final next = pc.items[pc.index + 1];
    return Positioned(
      right: 24,
      bottom: 100,
      child: Container(
        width: 300,
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: 0.82),
          borderRadius: BorderRadius.circular(lumenCorner(16)),
          border: Border.all(color: Colors.white24),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Up next in ${remaining}s',
              style: TextStyle(
                color: accent,
                fontWeight: FontWeight.w800,
                fontSize: 12.5,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              next.title,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: Colors.white,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                RemoteTap(
                  onTap: () => pc.go(pc.index + 1),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 18,
                      vertical: 9,
                    ),
                    decoration: BoxDecoration(
                      color: accent,
                      borderRadius: BorderRadius.circular(lumenCorner(20)),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.play_arrow_rounded,
                          color: onAccent,
                          size: 18,
                        ),
                        const SizedBox(width: 4),
                        Text(
                          'Play now',
                          style: TextStyle(
                            color: onAccent,
                            fontWeight: FontWeight.w800,
                            fontSize: 13,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                RemoteTap(
                  onTap: pc.cancelAutoAdvance,
                  child: const Text(
                    'Dismiss',
                    style: TextStyle(
                      color: Colors.white70,
                      fontWeight: FontWeight.w700,
                      fontSize: 13,
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  // ---- full controls ----
  Widget _overlay() {
    // The overlay is always over (dark) video, so force white text/icons
    // regardless of the app's light/dark theme; explicit colours still win.
    final showTransport = PlaybackPolicy.showTransport(
      reconnectStatus: pc.reconnectStatus,
      retryExhausted: pc.retryExhausted,
    );
    return DefaultTextStyle.merge(
      style: const TextStyle(color: Colors.white),
      child: IconTheme.merge(
        data: const IconThemeData(color: Colors.white),
        child: Column(
          children: [
            PlayerHeaderLane(
              controlsVisible: _controls,
              header: _topBar(),
              status: _panelKind == null
                  ? _playbackStatusPill()
                  : const SizedBox.shrink(),
            ),
            const Spacer(),
            // Keep transport in the same bottom control stack as the timeline.
            // A floating centre cluster collided with seek/volume feedback and
            // obscured the picture on desktop. The bottom bar lays the controls
            // out in a stable order: transport, progress, then utility actions.
            PlayerControlsVisibility(
              visible: _controls,
              child: _bottomBar(showTransport: showTransport),
            ),
          ],
        ),
      ),
    );
  }

  Widget _topBar() {
    return Container(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Color(0xCC000000), Colors.transparent],
        ),
      ),
      child: SafeArea(
        bottom: false,
        minimum: const EdgeInsets.only(left: 8, right: 16, top: 8, bottom: 8),
        child: Row(
          children: [
            IconButton(
              tooltip: 'Minimize player',
              onPressed: _minimize,
              icon: const Icon(
                Icons.keyboard_arrow_down_rounded,
                color: Colors.white,
                size: 30,
              ),
            ),
            if (_isLive)
              Container(
                margin: const EdgeInsets.only(right: 10),
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                decoration: BoxDecoration(
                  color: const Color(0xFFFF3B5C),
                  borderRadius: BorderRadius.circular(lumenCorner(8)),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.circle,
                      color: foregroundFor(const Color(0xFFFF3B5C)),
                      size: 7,
                    ),
                    const SizedBox(width: 5),
                    Text(
                      'LIVE',
                      style: TextStyle(
                        color: foregroundFor(const Color(0xFFFF3B5C)),
                        fontSize: 11,
                        fontWeight: FontWeight.w800,
                        letterSpacing: 0.5,
                      ),
                    ),
                  ],
                ),
              ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    _item.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.titleMedium?.copyWith(
                      color: Colors.white,
                      shadows: const [
                        Shadow(color: Colors.black, blurRadius: 8),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            if (_item.favRef != null && !DeviceProfile.isMobileApp)
              AnimatedBuilder(
                animation: Library.instance,
                builder: (_, __) {
                  final fav = Library.instance.isFav(_item.favRef!.key);
                  return IconButton(
                    onPressed: () => Library.instance.toggleFav(_item.favRef!),
                    icon: Icon(
                      fav
                          ? Icons.favorite_rounded
                          : Icons.favorite_border_rounded,
                      color: fav ? accent2 : Colors.white,
                    ),
                  );
                },
              ),
            IconButton(
              tooltip: 'Close player',
              onPressed: _close,
              icon: const Icon(Icons.close_rounded, color: Colors.white),
            ),
          ],
        ),
      ),
    );
  }

  Widget _transportControls() {
    if (DeviceProfile.isMobileApp) {
      return StreamBuilder<bool>(
        stream: pc.player!.stream.playing,
        initialData: pc.player!.state.playing,
        builder: (_, snapshot) => PlayerTransport(
          playing: snapshot.data ?? false,
          live: _isLive,
          playFocusNode: _transportFocus,
          onPlayPause: () {
            pc.togglePlayPause();
            _scheduleHide();
          },
          onRewind: () => _seekBy(-10),
          onForward: () => _seekBy(10),
          onPrevious: _hasPrev ? () => _go(pc.index - 1) : null,
          onNext: _hasNext ? () => _go(pc.index + 1) : null,
        ),
      );
    }
    final television = DeviceProfile.isTelevision;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.48),
        borderRadius: BorderRadius.circular(lumenCorner(999)),
        border: Border.all(color: Colors.white24),
        boxShadow: const [
          BoxShadow(
            color: Colors.black38,
            blurRadius: 20,
            offset: Offset(0, 8),
          ),
        ],
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          if (_isLive)
            _channelBtn(
              Icons.skip_previous_rounded,
              'Previous channel',
              _hasPrev ? () => _go(pc.index - 1) : null,
            )
          else
            _smallBtn(
              Icons.skip_previous_rounded,
              'Previous episode',
              _hasPrev ? () => _go(pc.index - 1) : null,
            ),
          if (!_isLive) ...[
            const SizedBox(width: 5),
            _roundBtn(
              Icons.replay_10_rounded,
              'Rewind 10 seconds',
              () => _seekBy(-10),
            ),
          ],
          const SizedBox(width: 9),
          StreamBuilder<bool>(
            stream: pc.player!.stream.playing,
            initialData: pc.player!.state.playing,
            builder: (_, s) {
              final playing = s.data ?? false;
              return MouseRegion(
                cursor: SystemMouseCursors.click,
                child: RemoteTap(
                  focusNode: _transportFocus,
                  semanticLabel: playing ? 'Pause' : 'Play',
                  onTap: () {
                    pc.togglePlayPause();
                    _scheduleHide();
                  },
                  child: Container(
                    width: television ? 54 : 58,
                    height: television ? 54 : 58,
                    decoration: BoxDecoration(
                      color: television
                          ? Colors.black.withValues(alpha: 0.72)
                          : accent,
                      shape: BoxShape.circle,
                      border: television
                          ? Border.all(color: accent, width: 2)
                          : null,
                      boxShadow: glow(accent, a: television ? 0.24 : 0.32),
                    ),
                    child: Icon(
                      playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                      color: television ? accent : onAccent,
                      size: television ? 30 : 32,
                    ),
                  ),
                ),
              );
            },
          ),
          if (!_isLive) ...[
            const SizedBox(width: 9),
            _roundBtn(
              Icons.forward_10_rounded,
              'Fast forward 10 seconds',
              () => _seekBy(10),
            ),
          ],
          const SizedBox(width: 5),
          if (_isLive)
            _channelBtn(
              Icons.skip_next_rounded,
              'Next channel',
              _hasNext ? () => _go(pc.index + 1) : null,
            )
          else
            _smallBtn(
              Icons.skip_next_rounded,
              'Next episode',
              _hasNext ? () => _go(pc.index + 1) : null,
            ),
        ],
      ),
    );
  }

  Widget _roundBtn(IconData icon, String semanticLabel, VoidCallback onTap) =>
      MouseRegion(
        cursor: SystemMouseCursors.click,
        child: RemoteTap(
          onTap: onTap,
          semanticLabel: semanticLabel,
          child: Container(
            width: 40,
            height: 40,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: Colors.white.withValues(alpha: 0.10),
              shape: BoxShape.circle,
            ),
            child: Icon(icon, color: Colors.white, size: 23),
          ),
        ),
      );

  Widget _channelBtn(
    IconData icon,
    String semanticLabel,
    VoidCallback? onTap,
  ) => MouseRegion(
    cursor: onTap == null ? MouseCursor.defer : SystemMouseCursors.click,
    child: RemoteTap(
      onTap: onTap,
      semanticLabel: semanticLabel,
      focusRadius: 999,
      child: Container(
        width: 50,
        height: 50,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: onTap == null ? 0.04 : 0.10),
          shape: BoxShape.circle,
          border: Border.all(
            color: onTap == null ? Colors.white10 : Colors.white24,
          ),
        ),
        child: Icon(
          icon,
          color: onTap == null ? Colors.white24 : Colors.white,
          size: 28,
        ),
      ),
    ),
  );

  Widget _smallBtn(IconData icon, String semanticLabel, VoidCallback? onTap) =>
      MouseRegion(
        cursor: onTap == null ? MouseCursor.defer : SystemMouseCursors.click,
        child: RemoteTap(
          onTap: onTap,
          semanticLabel: semanticLabel,
          child: SizedBox(
            width: 38,
            height: 38,
            child: Icon(
              icon,
              color: onTap == null ? Colors.white24 : Colors.white,
              size: 25,
            ),
          ),
        ),
      );

  Widget _bottomBar({bool showTransport = false}) {
    return Container(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.bottomCenter,
          end: Alignment.topCenter,
          colors: [Color(0xCC000000), Colors.transparent],
        ),
      ),
      child: SafeArea(
        top: false,
        minimum: const EdgeInsets.fromLTRB(12, 30, 12, 12),
        child: Column(
          children: [
            if (showTransport) ...[
              _transportControls(),
              const SizedBox(height: 8),
            ],
            if (!_isLive) _seekBar(),
            if (DeviceProfile.isMobileApp)
              PlayerActionBar(
                fullscreen: _fullscreen,
                onSubtitles: _pickSubtitles,
                onMore: _openSettings,
                onFullscreen: _toggleFullscreen,
                onChannels: _isLive ? _openLiveHub : null,
              )
            else
              LayoutBuilder(
                builder: (context, constraints) {
                  final compact = constraints.maxWidth < 520;
                  return Row(
                    children: [
                      _bottomIcon(
                        _muted
                            ? Icons.volume_off_rounded
                            : Icons.volume_up_rounded,
                        _toggleMute,
                        tooltip: _muted ? 'Unmute' : 'Mute',
                        compact: compact,
                      ),
                      _bottomIcon(
                        Icons.closed_caption_rounded,
                        _pickSubtitles,
                        tooltip: 'Subtitles',
                        compact: compact,
                      ),
                      if (activeClient != null && !compact)
                        _bottomIcon(
                          Icons.splitscreen_rounded,
                          _openSplitPicker,
                          tooltip: 'Split view',
                        ),
                      _bottomIcon(
                        Icons.tune_rounded,
                        _openSettings,
                        tooltip: 'Playback settings',
                        compact: compact,
                      ),
                      if (!compact)
                        _bottomIcon(
                          Icons.info_outline_rounded,
                          _openDiagnostics,
                          tooltip: 'Playback information',
                        ),
                      if (_isAndroid && !DeviceProfile.isTelevision && !compact)
                        _bottomIcon(
                          Icons.picture_in_picture_alt_rounded,
                          () => Pip.instance.enter(),
                          tooltip: 'Picture-in-picture',
                        ),
                      const Spacer(),
                      if (_isLive)
                        _bottomIcon(
                          Icons.view_sidebar_rounded,
                          _openLiveHub,
                          tooltip: 'Live control hub (G)',
                          compact: compact,
                        ),
                      if (_isLive)
                        Padding(
                          padding: EdgeInsets.only(right: compact ? 2 : 8),
                          child: const Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.circle,
                                color: Color(0xFFFF3B5C),
                                size: 9,
                              ),
                              SizedBox(width: 6),
                              Text(
                                'LIVE',
                                style: TextStyle(fontWeight: FontWeight.w700),
                              ),
                            ],
                          ),
                        ),
                      _bottomIcon(
                        _fullscreen
                            ? Icons.fullscreen_exit_rounded
                            : Icons.fullscreen_rounded,
                        _toggleFullscreen,
                        tooltip: _fullscreen
                            ? 'Exit full screen'
                            : 'Full screen',
                        compact: compact,
                      ),
                    ],
                  );
                },
              ),
          ],
        ),
      ),
    );
  }

  Widget _bottomIcon(
    IconData icon,
    VoidCallback onPressed, {
    String? tooltip,
    bool compact = false,
  }) => IconButton(
    tooltip: tooltip,
    onPressed: onPressed,
    padding: EdgeInsets.all(compact ? 7 : 8),
    constraints: BoxConstraints.tightFor(
      width: compact ? 40 : 48,
      height: compact ? 40 : 48,
    ),
    icon: Icon(icon, color: Colors.white, size: compact ? 24 : 26),
  );

  Widget _seekBar() {
    return StreamBuilder<Duration>(
      stream: pc.player!.stream.position,
      builder: (_, posSnap) {
        final pos = posSnap.data ?? Duration.zero;
        final dur = pc.player!.state.duration;
        final max = dur.inMilliseconds.toDouble();
        final val = max <= 0
            ? 0.0
            : pos.inMilliseconds.toDouble().clamp(0, max);
        return Row(
          children: [
            const SizedBox(width: 4),
            Text(
              _fmt(pos),
              style: const TextStyle(
                fontSize: 12,
                color: Colors.white70,
                fontFeatures: [FontFeature.tabularFigures()],
              ),
            ),
            Expanded(
              child: SliderTheme(
                data: SliderThemeData(
                  trackHeight: 3,
                  thumbColor: accent,
                  activeTrackColor: accent,
                  inactiveTrackColor: Colors.white24,
                  overlayShape: const RoundSliderOverlayShape(
                    overlayRadius: 14,
                  ),
                  thumbShape: const RoundSliderThumbShape(
                    enabledThumbRadius: 6,
                  ),
                ),
                child: Slider(
                  semanticFormatterCallback: (value) =>
                      '${_fmt(Duration(milliseconds: value.round()))} of ${_fmt(dur)}',
                  value: val.toDouble(),
                  max: max <= 0 ? 1 : max,
                  onChanged: max <= 0
                      ? null
                      : (v) =>
                            pc.player!.seek(Duration(milliseconds: v.round())),
                  onChangeEnd: (_) => _scheduleHide(),
                ),
              ),
            ),
            Text(
              _fmt(dur),
              style: const TextStyle(
                fontSize: 12,
                color: Colors.white70,
                fontFeatures: [FontFeature.tabularFigures()],
              ),
            ),
            const SizedBox(width: 4),
          ],
        );
      },
    );
  }

  String _fmt(Duration d) {
    final h = d.inHours, m = d.inMinutes % 60, s = d.inSeconds % 60;
    final mm = m.toString().padLeft(2, '0'), ss = s.toString().padLeft(2, '0');
    return h > 0 ? '$h:$mm:$ss' : '$m:$ss';
  }

  // ---- in-player panels (no Navigator available, so not bottom sheets) ----
  void _pickSubtitles() {
    _hideTimer?.cancel();
    // Seed the online search box with the (cleaned) current title.
    if (_subQueryCtrl.text.isEmpty)
      _subQueryCtrl.text = _subCleanTitle(pc.item.title);
    setState(() {
      _controls = true;
      _panelKind = 'subs';
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _panelFocusScope.requestFocus();
        _panelFocusScope.nextFocus();
      }
    });
  }

  // Strip year / quality / episode cruft so OpenSubtitles matches better.
  String _subCleanTitle(String s) {
    var t = s;
    t = t.replaceAll(RegExp(r'\((?:19|20)\d{2}\)'), '');
    t = t.replaceAll(
      RegExp(
        r'\b(?:4K|UHD|FHD|HD|SD|HQ|1080p|720p|2160p|HEVC|x26[45]|DV|HDR)\b',
        caseSensitive: false,
      ),
      '',
    );
    t = t.replaceAll(RegExp(r'[._]+'), ' ');
    t = t.replaceAll(RegExp(r'\(\s*\)|\[\s*\]'), '');
    t = t.replaceAll(RegExp(r'\s{2,}'), ' ').trim();
    return t.isEmpty ? s : t;
  }

  Future<void> _searchSubs() async {
    final q = _subQueryCtrl.text.trim();
    if (q.isEmpty || _subBusy) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _subBusy = true;
      _subError = null;
      _subResults = [];
    });
    try {
      final r = await OpenSubs.search(q, lang: _subLang);
      if (!mounted) return;
      setState(() {
        _subResults = r;
        _subBusy = false;
        if (r.isEmpty) _subError = 'No subtitles found.';
      });
    } catch (e) {
      if (mounted)
        setState(() {
          _subBusy = false;
          _subError = e is OpenSubtitlesException
              ? e.message
              : 'Search failed. Check your connection.';
        });
    }
  }

  Future<void> _applyOnlineSub(SubResult s) async {
    if (_subBusy) return;
    setState(() {
      _subBusy = true;
      _subError = null;
    });
    try {
      final srt = await OpenSubs.download(s);
      final track = SubtitleTrack.data(
        srt,
        title: s.name,
        language: s.iso.isEmpty ? null : s.iso,
      );
      await pc.player!.setSubtitleTrack(track);
      if (!mounted) return;
      setState(() {
        _appliedSubName = s.langName.isEmpty
            ? 'Online · ${s.name}'
            : 'Online · ${s.langName} · ${s.name}';
        _appliedSubTrack = track;
        _subtitlesDisabled = false;
        _subBusy = false;
      });
      _closePanel();
    } catch (e) {
      if (mounted)
        setState(() {
          _subBusy = false;
          _subError = e is OpenSubtitlesException
              ? e.message
              : 'Couldn’t load that subtitle. Try another.';
        });
    }
  }

  Future<void> _pickLocalSubtitle() async {
    if (_subBusy || !AndroidSubtitlePicker.isAvailable) return;
    setState(() {
      _subBusy = true;
      _subError = null;
    });
    try {
      final picked = await AndroidSubtitlePicker.pick();
      if (!mounted) return;
      if (picked == null) {
        setState(() => _subBusy = false);
        return;
      }
      final track = SubtitleTrack.data(picked.data, title: picked.name);
      await pc.player!.setSubtitleTrack(track);
      if (!mounted) return;
      setState(() {
        _appliedSubName = 'Local · ${picked.name}';
        _appliedSubTrack = track;
        _subtitlesDisabled = false;
        _subBusy = false;
      });
      _closePanel();
    } on PlatformException catch (error) {
      if (!mounted) return;
      setState(() {
        _subBusy = false;
        _subError = error.message ?? 'Couldn’t read that subtitle file.';
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _subBusy = false;
        _subError = 'Couldn’t load that subtitle file.';
      });
    }
  }

  void _openSettings() {
    _hideTimer?.cancel();
    setState(() {
      _controls = true;
      _panelKind = 'settings';
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _panelFocusScope.requestFocus();
        _panelFocusScope.nextFocus();
      }
    });
  }

  Future<void> _disableSubtitles({bool closePanel = false}) async {
    if (mounted) setState(() => _subtitlesDisabled = true);
    await pc.player?.setSubtitleTrack(SubtitleTrack.no());
    if (closePanel && mounted) _closePanel();
  }

  Future<void> _selectSubtitle(
    SubtitleTrack track, {
    bool closePanel = false,
  }) async {
    if (mounted) setState(() => _subtitlesDisabled = false);
    await pc.player?.setSubtitleTrack(track);
    if (closePanel && mounted) _closePanel();
  }

  void _openDiagnostics() {
    _hideTimer?.cancel();
    setState(() {
      _controls = true;
      _panelKind = 'diagnostics';
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _panelFocusScope.requestFocus();
        _panelFocusScope.nextFocus();
      }
    });
  }

  void _closePanel() {
    setState(() => _panelKind = null);
    _focus.requestFocus();
    _scheduleHide();
  }

  Widget _panel() => FocusScope(
    node: _panelFocusScope,
    child: PlayerSidePanel(
      onClose: _closePanel,
      child: DefaultTextStyle.merge(
        style: const TextStyle(color: Colors.white),
        child: IconTheme.merge(
          data: const IconThemeData(color: Colors.white),
          child: ListTileTheme(
            data: const ListTileThemeData(
              textColor: Colors.white,
              iconColor: Colors.white,
              contentPadding: EdgeInsets.symmetric(horizontal: 20),
            ),
            child: _panelKind == 'live-hub'
                ? LiveControlHub(
                    controller: pc,
                    client: activeClient,
                    onSelect: _selectLiveHubItem,
                    onClose: _closePanel,
                  )
                : _panelKind == 'split'
                ? (activeClient == null
                      ? const Center(child: Text('Not available.'))
                      : SplitPicker(
                          client: activeClient!,
                          onClose: _closePanel,
                          primaryUrl: _item.url,
                          secondaryUrl: sc.item?.url,
                          onPick: (it) {
                            _closePanel();
                            _openSplitWith(it);
                          },
                        ))
                : ScrollConfiguration(
                    behavior: ScrollConfiguration.of(
                      context,
                    ).copyWith(scrollbars: false),
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.only(bottom: 20),
                      child: _panelKind == 'subs'
                          ? _subsContent()
                          : _panelKind == 'diagnostics'
                          ? _diagnosticsContent()
                          : _settingsContent(),
                    ),
                  ),
          ),
        ),
      ),
    ),
  );

  Widget _subsContent() {
    final current = pc.player!.state.track.subtitle;
    final real = pc.player!.state.tracks.subtitle
        .where((t) => t.id != 'auto' && t.id != 'no')
        .toList();
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 10),
        const Padding(
          padding: EdgeInsets.fromLTRB(20, 8, 20, 4),
          child: Align(
            alignment: Alignment.centerLeft,
            child: Text(
              'Subtitles',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800),
            ),
          ),
        ),
        _subRow('Off', _subtitlesDisabled || current.id == 'no', () {
          unawaited(_disableSubtitles(closePanel: true));
        }),
        if (_appliedSubName != null && _appliedSubTrack != null)
          _subRow(
            _appliedSubName!,
            !_subtitlesDisabled && current.id == _appliedSubTrack!.id,
            () =>
                unawaited(_selectSubtitle(_appliedSubTrack!, closePanel: true)),
          ),
        ...real.map((t) {
          final label = [
            t.title,
            t.language,
          ].whereType<String>().where((e) => e.isNotEmpty).join(' · ');
          return _subRow(
            label.isEmpty ? 'Track ${t.id}' : label,
            !_subtitlesDisabled && current.id == t.id,
            () {
              unawaited(_selectSubtitle(t, closePanel: true));
            },
          );
        }),
        if (real.isEmpty && _appliedSubName == null)
          const Padding(
            padding: EdgeInsets.fromLTRB(20, 8, 20, 4),
            child: Text(
              'No subtitles in this stream.',
              style: TextStyle(color: Colors.white54),
            ),
          ),
        const Divider(
          color: Colors.white12,
          height: 24,
          indent: 20,
          endIndent: 20,
        ),
        if (AndroidSubtitlePicker.isAvailable)
          ListTile(
            onTap: _pickLocalSubtitle,
            leading: Icon(Icons.folder_open_rounded, color: accent),
            title: const Text(
              'Add subtitle file',
              style: TextStyle(fontWeight: FontWeight.w700),
            ),
            subtitle: const Text(
              'SRT, VTT, SSA, ASS or TTML · no sign-up needed',
              style: TextStyle(color: Colors.white54, fontSize: 12),
            ),
          ),
        if (OpenSubs.isConfigured)
          ListTile(
            onTap: () => setState(() => _subsOnline = !_subsOnline),
            leading: Icon(Icons.travel_explore_rounded, color: accent),
            title: const Text(
              'Search online',
              style: TextStyle(fontWeight: FontWeight.w700),
            ),
            trailing: Icon(
              _subsOnline
                  ? Icons.expand_less_rounded
                  : Icons.expand_more_rounded,
              color: Colors.white54,
            ),
          ),
        if (!OpenSubs.isConfigured)
          const Padding(
            padding: EdgeInsets.fromLTRB(20, 4, 20, 8),
            child: Text(
              'Online subtitle search is not available in this build.',
              style: TextStyle(color: Colors.white54, fontSize: 12),
            ),
          ),
        if (OpenSubs.isConfigured && _subsOnline) _subsOnlinePanel(),
        const SizedBox(height: 12),
      ],
    );
  }

  Widget _subsOnlinePanel() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 4, 16, 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // query field
          RemoteTextInput(
            child: TextField(
              controller: _subQueryCtrl,
              readOnly: DeviceProfile.isTelevision,
              enableInteractiveSelection: !DeviceProfile.isTelevision,
              style: const TextStyle(color: Colors.white, fontSize: 14),
              textInputAction: TextInputAction.search,
              onSubmitted: (_) => _searchSubs(),
              decoration: InputDecoration(
                isDense: true,
                hintText: 'Movie or show title…',
                hintStyle: const TextStyle(color: Colors.white38),
                filled: true,
                fillColor: Colors.white.withValues(alpha: 0.08),
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(lumenCorner(12)),
                  borderSide: BorderSide(color: Colors.white24),
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(lumenCorner(12)),
                  borderSide: BorderSide(
                    color: lumenShowsNavigationFocus ? accent : Colors.white24,
                    width: lumenShowsNavigationFocus
                        ? activeFocusStyle.ringWidth
                        : 1,
                  ),
                ),
                suffixIcon: IconButton(
                  icon: Icon(Icons.search_rounded, color: accent),
                  onPressed: _searchSubs,
                ),
              ),
            ),
          ),
          const SizedBox(height: 10),
          // language pills
          SizedBox(
            height: 32,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: OpenSubs.langs.length,
              separatorBuilder: (_, _) => const SizedBox(width: 6),
              itemBuilder: (_, i) {
                final (label, code) = OpenSubs.langs[i];
                final sel = code == _subLang;
                return RemoteTap(
                  onTap: () {
                    setState(() => _subLang = code);
                    _searchSubs();
                  },
                  child: Container(
                    alignment: Alignment.center,
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    decoration: BoxDecoration(
                      color: sel
                          ? accent
                          : Colors.white.withValues(alpha: 0.08),
                      borderRadius: BorderRadius.circular(lumenCorner(16)),
                      border: Border.all(color: sel ? accent : Colors.white24),
                    ),
                    child: Text(
                      label,
                      style: TextStyle(
                        color: sel ? onAccent : Colors.white,
                        fontSize: 12.5,
                        fontWeight: sel ? FontWeight.w800 : FontWeight.w600,
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
          const SizedBox(height: 12),
          if (_subBusy)
            Padding(
              padding: const EdgeInsets.all(12),
              child: Center(
                child: SizedBox(
                  width: 22,
                  height: 22,
                  child: CircularProgressIndicator(
                    color: accent,
                    strokeWidth: 2.4,
                  ),
                ),
              ),
            )
          else if (_subError != null)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 10),
              child: Text(
                _subError!,
                style: const TextStyle(color: Colors.white54, fontSize: 13),
              ),
            )
          else
            for (final s in _subResults.take(20))
              ListTile(
                dense: true,
                contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                onTap: () => _applyOnlineSub(s),
                leading: Icon(
                  Icons.download_rounded,
                  color: Colors.white54,
                  size: 20,
                ),
                title: Text(
                  s.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                subtitle: Text(
                  [
                    s.langName,
                    if (s.downloads > 0) '${_compact(s.downloads)} downloads',
                  ].where((e) => e.isNotEmpty).join(' · '),
                  style: const TextStyle(color: Colors.white38, fontSize: 11.5),
                ),
              ),
          Padding(
            padding: const EdgeInsets.only(top: 8, bottom: 4),
            child: Text(
              'Powered by OpenSubtitles',
              style: TextStyle(
                color: Colors.white.withValues(alpha: 0.28),
                fontSize: 10.5,
              ),
            ),
          ),
        ],
      ),
    );
  }

  String _compact(int n) =>
      n >= 1000 ? '${(n / 1000).toStringAsFixed(n >= 10000 ? 0 : 1)}k' : '$n';

  Widget _subRow(String label, bool sel, VoidCallback onTap) => ListTile(
    autofocus: label == 'Off',
    onTap: onTap,
    leading: Icon(
      sel ? Icons.check_circle_rounded : Icons.subtitles_outlined,
      color: sel ? accent : Colors.white54,
    ),
    title: Text(
      label,
      style: TextStyle(fontWeight: sel ? FontWeight.w700 : FontWeight.w500),
    ),
  );

  void _setVolume(double v) {
    _curVol = v.clamp(0.0, 100.0);
    _muted = _curVol == 0;
    pc.player!.setVolume(_curVol);
    setState(() {});
  }

  Widget _diagnosticsContent() => StreamBuilder<Duration>(
    stream: pc.player?.stream.position,
    builder: (_, _) {
      final events = pc.diagnosticEvents;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SizedBox(height: 12),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 4, 12, 4),
            child: Row(
              children: [
                const Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Playback information',
                        style: TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                      SizedBox(height: 3),
                      Text(
                        'Safe details—credentials are never shown.',
                        style: TextStyle(color: Colors.white54, fontSize: 11.5),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  autofocus: true,
                  onPressed: _closePanel,
                  icon: const Icon(Icons.close_rounded, color: Colors.white70),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
            child: Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.07),
                borderRadius: BorderRadius.circular(lumenCorner(16)),
                border: Border.all(color: Colors.white12),
              ),
              child: Row(
                children: [
                  Container(
                    width: 42,
                    height: 42,
                    decoration: BoxDecoration(
                      color: accent.withValues(alpha: 0.14),
                      shape: BoxShape.circle,
                    ),
                    child: Icon(
                      pc.retryExhausted
                          ? Icons.warning_amber_rounded
                          : Icons.monitor_heart_outlined,
                      color: accent,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          pc.playbackStateLabel,
                          style: const TextStyle(
                            fontWeight: FontWeight.w800,
                            fontSize: 16,
                          ),
                        ),
                        const SizedBox(height: 3),
                        Text(
                          pc.failure?.message ?? 'The stream is responding.',
                          style: const TextStyle(
                            color: Colors.white60,
                            fontSize: 12,
                            height: 1.3,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
          _diagnosticRow('Endpoint', pc.endpointLabel),
          _diagnosticRow('Format', pc.sourceFormat),
          _diagnosticRow('Source', '${pc.sourceNumber} of ${pc.sourceCount}'),
          _diagnosticRow(
            'Buffered',
            '${pc.bufferedAhead.inSeconds}s · '
                '${pc.bufferingPercentage.toStringAsFixed(0)}%',
          ),
          _diagnosticRow(
            'Recovery',
            '${pc.reconnectAttempt} of ${pc.retryLimit} attempts',
          ),
          if (pc.failure != null) ...[
            _diagnosticRow('Failure code', pc.failure!.code),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 8, 20, 4),
              child: Text(
                pc.failure!.suggestion,
                style: const TextStyle(
                  color: Colors.white60,
                  height: 1.4,
                  fontSize: 12.5,
                ),
              ),
            ),
          ],
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton.icon(
                  style: FilledButton.styleFrom(
                    backgroundColor: accent,
                    foregroundColor: onAccent,
                  ),
                  onPressed: pc.retryExhausted ? pc.retryNow : null,
                  icon: const Icon(Icons.refresh_rounded, size: 18),
                  label: const Text('Retry stream'),
                ),
                OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(foregroundColor: Colors.white)
                      .copyWith(
                        side: lumenControlSide(
                          resting: const BorderSide(color: Colors.white24),
                          focused: accent,
                        ),
                      ),
                  onPressed: () async {
                    await Clipboard.setData(
                      ClipboardData(text: pc.diagnosticSummary),
                    );
                    if (mounted) {
                      _flashHud(
                        'Playback details copied',
                        Icons.copy_all_rounded,
                      );
                    }
                  },
                  icon: const Icon(Icons.copy_all_rounded, size: 18),
                  label: const Text('Copy details'),
                ),
              ],
            ),
          ),
          if (events.isNotEmpty) ...[
            _settingLabel('Recent recovery activity'),
            for (final event in events)
              ListTile(
                dense: true,
                contentPadding: const EdgeInsets.symmetric(horizontal: 20),
                leading: Icon(Icons.circle, color: accent, size: 8),
                title: Text(
                  event.label,
                  style: const TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.w700,
                    fontSize: 13,
                  ),
                ),
                subtitle: Text(
                  event.detail,
                  style: const TextStyle(color: Colors.white54, fontSize: 11.5),
                ),
                trailing: Text(
                  _diagnosticTime(event.time),
                  style: const TextStyle(color: Colors.white38, fontSize: 10.5),
                ),
              ),
          ],
          const SizedBox(height: 20),
        ],
      );
    },
  );

  Widget _diagnosticRow(String label, String value) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 7),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 88,
          child: Text(
            label,
            style: const TextStyle(color: Colors.white54, fontSize: 12),
          ),
        ),
        Expanded(
          child: Text(
            value,
            textAlign: TextAlign.right,
            style: const TextStyle(
              color: Colors.white,
              fontWeight: FontWeight.w700,
              fontSize: 12.5,
            ),
          ),
        ),
      ],
    ),
  );

  String _diagnosticTime(DateTime value) =>
      '${value.hour.toString().padLeft(2, '0')}:'
      '${value.minute.toString().padLeft(2, '0')}:'
      '${value.second.toString().padLeft(2, '0')}';

  Widget _settingsContent() {
    final audio = pc.player!.state.tracks.audio
        .where((t) => t.id != 'auto' && t.id != 'no')
        .toList();
    final curAudio = pc.player!.state.track.audio;
    final subs = pc.player!.state.tracks.subtitle
        .where((t) => t.id != 'auto' && t.id != 'no')
        .toList();
    final curSub = pc.player!.state.track.subtitle;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 12),
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 4, 12, 4),
          child: Row(
            children: [
              const Text(
                'Playback',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800),
              ),
              const Spacer(),
              IconButton(
                autofocus: true,
                onPressed: _closePanel,
                icon: const Icon(Icons.close_rounded, color: Colors.white70),
              ),
            ],
          ),
        ),
        if (_item.favRef != null) ...[
          _settingLabel('My List'),
          AnimatedBuilder(
            animation: Library.instance,
            builder: (_, _) {
              final ref = _item.favRef!;
              final saved = Library.instance.isFav(ref.key);
              return ListTile(
                dense: true,
                onTap: () => Library.instance.toggleFav(ref),
                leading: Icon(
                  saved
                      ? Icons.favorite_rounded
                      : Icons.favorite_border_rounded,
                  color: saved ? accent : Colors.white70,
                ),
                title: Text(
                  saved ? 'Remove from My List' : 'Add to My List',
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
                subtitle: Text(
                  saved
                      ? 'This title is saved on this device.'
                      : 'Keep this title or channel close.',
                  style: const TextStyle(color: Colors.white54, fontSize: 12),
                ),
              );
            },
          ),
        ],
        if (DeviceProfile.isMobileApp) ...[
          if (activeClient != null)
            ListTile(
              leading: const Icon(Icons.splitscreen_rounded),
              title: const Text('Split view'),
              onTap: _openSplitPicker,
            ),
          if (_isAndroid)
            ListTile(
              leading: const Icon(Icons.picture_in_picture_alt_rounded),
              title: const Text('Picture-in-picture'),
              onTap: () {
                _closePanel();
                Pip.instance.enter();
              },
            ),
          ListTile(
            leading: const Icon(Icons.info_outline_rounded),
            title: const Text('Playback information'),
            onTap: _openDiagnostics,
          ),
        ],
        _settingLabel('Volume'),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Row(
            children: [
              MouseRegion(
                cursor: SystemMouseCursors.click,
                child: RemoteTap(
                  onTap: _toggleMute,
                  child: Padding(
                    padding: const EdgeInsets.all(8),
                    child: Icon(
                      _muted || _curVol == 0
                          ? Icons.volume_off_rounded
                          : Icons.volume_up_rounded,
                      color: Colors.white70,
                    ),
                  ),
                ),
              ),
              Expanded(
                child: SliderTheme(
                  data: SliderThemeData(
                    trackHeight: 3,
                    thumbColor: accent,
                    activeTrackColor: accent,
                    inactiveTrackColor: Colors.white24,
                    overlayShape: const RoundSliderOverlayShape(
                      overlayRadius: 14,
                    ),
                    thumbShape: const RoundSliderThumbShape(
                      enabledThumbRadius: 7,
                    ),
                  ),
                  child: Slider(
                    value: _muted ? 0 : _curVol,
                    max: 100,
                    onChanged: _setVolume,
                  ),
                ),
              ),
              SizedBox(
                width: 40,
                child: Text(
                  '${(_muted ? 0 : _curVol).round()}',
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: Colors.white54, fontSize: 12),
                ),
              ),
            ],
          ),
        ),
        _settingLabel('Video fit'),
        _chipRow([
          (
            'Fit',
            _fit == BoxFit.contain,
            () => setState(() => _fit = BoxFit.contain),
          ),
          (
            'Fill',
            _fit == BoxFit.cover,
            () => setState(() => _fit = BoxFit.cover),
          ),
          (
            'Stretch',
            _fit == BoxFit.fill,
            () => setState(() => _fit = BoxFit.fill),
          ),
        ]),
        if (!_isLive) ...[
          _settingLabel('Speed'),
          _chipRow([
            for (final r in const [0.5, 1.0, 1.25, 1.5, 2.0])
              (
                '${r}x',
                _rate == r,
                () {
                  pc.player!.setRate(r);
                  setState(() => _rate = r);
                },
              ),
          ]),
        ],
        _settingLabel('Sleep timer'),
        _chipRow([
          for (final mn in const [0, 15, 30, 45, 60])
            (mn == 0 ? 'Off' : '${mn}m', _sleepMin == mn, () => _setSleep(mn)),
        ]),
        _settingLabel('Audio'),
        if (audio.isEmpty)
          const Padding(
            padding: EdgeInsets.fromLTRB(20, 2, 20, 4),
            child: Text(
              'Only one audio track.',
              style: TextStyle(color: Colors.white54),
            ),
          )
        else
          ...audio.map((t) {
            final label = [
              t.title,
              t.language,
            ].whereType<String>().where((e) => e.isNotEmpty).join(' · ');
            return _trackRow(
              label.isEmpty ? 'Track ${t.id}' : label,
              curAudio.id == t.id,
              () {
                pc.player!.setAudioTrack(t);
                setState(() {});
              },
            );
          }),
        _settingLabel('Subtitles'),
        _trackRow('Off', _subtitlesDisabled || curSub.id == 'no', () {
          unawaited(_disableSubtitles());
        }),
        ...subs.map((t) {
          final label = [
            t.title,
            t.language,
          ].whereType<String>().where((e) => e.isNotEmpty).join(' · ');
          return _trackRow(
            label.isEmpty ? 'Track ${t.id}' : label,
            !_subtitlesDisabled && curSub.id == t.id,
            () {
              unawaited(_selectSubtitle(t));
            },
          );
        }),
        _settingLabel('Subtitle size'),
        if (DeviceProfile.isTelevision) ...[
          _chipRow([
            for (final size in TvSubtitleStyle.sizes.keys)
              (
                size,
                size == _tvSubs.size,
                () => _updateTvSubtitleStyle(size: size),
              ),
          ]),
          _settingLabel('Subtitle text color'),
          _chipRow([
            for (final color in TvSubtitleStyle.colors.keys)
              (
                color,
                color == _tvSubs.color,
                () => _updateTvSubtitleStyle(color: color),
              ),
          ]),
          _settingLabel('Subtitle background'),
          _chipRow([
            for (final box in TvSubtitleStyle.backgrounds.keys)
              (box, box == _tvSubs.box, () => _updateTvSubtitleStyle(box: box)),
          ]),
        ] else
          _chipRow([
            ('S', _subScale == 0.8, () => setState(() => _subScale = 0.8)),
            ('M', _subScale == 1.0, () => setState(() => _subScale = 1.0)),
            ('L', _subScale == 1.25, () => setState(() => _subScale = 1.25)),
            ('XL', _subScale == 1.6, () => setState(() => _subScale = 1.6)),
            (
              'Box ${_subBg ? 'on' : 'off'}',
              _subBg,
              () => setState(() => _subBg = !_subBg),
            ),
          ]),
        _settingLabel('Subtitle sync'),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Row(
            children: [
              _stepBtn(
                Icons.remove_rounded,
                () => _setSubDelay(_subDelay - 0.5),
              ),
              Expanded(
                child: Text(
                  _subDelay == 0
                      ? 'In sync'
                      : '${_subDelay > 0 ? '+' : ''}${_subDelay.toStringAsFixed(1)}s',
                  textAlign: TextAlign.center,
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
              ),
              _stepBtn(Icons.add_rounded, () => _setSubDelay(_subDelay + 0.5)),
            ],
          ),
        ),
        const SizedBox(height: 16),
      ],
    );
  }

  Widget _settingLabel(String s) => Padding(
    padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
    child: Text(
      s,
      style: const TextStyle(
        color: Colors.white54,
        fontWeight: FontWeight.w700,
        fontSize: 13,
      ),
    ),
  );

  Widget _chipRow(List<(String, bool, VoidCallback)> chips) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 16),
    child: Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        for (final (label, sel, onTap) in chips)
          MouseRegion(
            cursor: SystemMouseCursors.click,
            child: RemoteTap(
              onTap: onTap,
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 9,
                ),
                decoration: BoxDecoration(
                  color: sel ? accent : Colors.white.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(lumenCorner(12)),
                ),
                child: Text(
                  label,
                  style: TextStyle(
                    fontWeight: FontWeight.w700,
                    fontSize: 13,
                    color: sel ? onAccent : Colors.white70,
                  ),
                ),
              ),
            ),
          ),
      ],
    ),
  );

  Widget _stepBtn(IconData icon, VoidCallback onTap) => MouseRegion(
    cursor: SystemMouseCursors.click,
    child: RemoteTap(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.all(8),
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: 0.14),
          shape: BoxShape.circle,
        ),
        child: Icon(icon, color: accent, size: 22),
      ),
    ),
  );

  Widget _trackRow(String label, bool sel, VoidCallback onTap) => ListTile(
    onTap: onTap,
    dense: true,
    leading: Icon(
      sel ? Icons.check_circle_rounded : Icons.radio_button_unchecked_rounded,
      color: sel ? accent : Colors.white54,
    ),
    title: Text(
      label,
      style: TextStyle(fontWeight: sel ? FontWeight.w700 : FontWeight.w500),
    ),
  );
}
