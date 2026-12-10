import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../catalog_cache.dart';
import '../catalog_organization.dart';
import '../device_profile.dart';
import '../epg.dart';
import '../epg_repository.dart';
import '../focus_return.dart';
import '../library.dart';
import '../refresh.dart';
import '../responsive.dart';
import '../models.dart';
import '../theme.dart';
import '../widgets.dart';
import '../xtream.dart';
import '../playback.dart';
import 'movie_detail_screen.dart';
import 'epg_guide_screen.dart';
import 'series_detail_screen.dart';

String _year(String s) => RegExp(r'(19|20)\d{2}').firstMatch(s)?.group(0) ?? '';

/// Movies and series open newest-first. Live TV has no meaningful provider
/// added timestamp, while mixed search keeps relevance/provider ordering.
String catalogDefaultSort(String section) =>
    section == 'movie' || section == 'series' ? 'recent' : 'default';

class _Res {
  final String name, image, subtitle;
  final String fallbackImage;
  final MediaRef? favoriteRef;
  final double rating;
  final bool live;
  final void Function(FocusNode) onTap;
  final int liveStreamId;
  final String sourceLabel;
  _Res(
    this.name,
    this.image,
    this.rating,
    this.subtitle,
    this.live,
    this.onTap, {
    this.fallbackImage = '',
    this.favoriteRef,
    this.liveStreamId = 0,
    this.sourceLabel = '',
  });
}

String _withSource(String detail, String source) => [
  if (detail.trim().isNotEmpty) detail.trim(),
  if (source.trim().isNotEmpty) source.trim(),
].join(' · ');

class SearchScreen extends StatefulWidget {
  final XtreamClient client;

  /// Stable shell-rail destination used when a TV user presses Left from the
  /// category column. Pushed catalog routes omit it and retain route-local
  /// traversal instead.
  final FocusNode? shellRailFocusNode;

  /// Stable command-bar destination above this page. Shell-hosted searches
  /// use it to leave the top search/sort control with remote Up.
  final FocusNode? shellTopFocusNode;

  /// When set ('movie' | 'series' | 'live'), the screen opens straight into
  /// that catalog (used by the desktop sidebar's Movies/Series/Live entries).
  final String? initialSection;

  /// True when the surrounding shell already renders this catalog's title in
  /// its command bar. Compact shells still let the page render its own title.
  final bool shellOwnsTitle;

  /// Optional category to preselect (used by Home's "See all").
  final String? initialCategory;
  final String? initialCategoryName;
  const SearchScreen({
    super.key,
    required this.client,
    this.shellRailFocusNode,
    this.shellTopFocusNode,
    this.initialSection,
    this.shellOwnsTitle = false,
    this.initialCategory,
    this.initialCategoryName,
  });
  @override
  State<SearchScreen> createState() => SearchScreenState();
}

class SearchScreenState extends State<SearchScreen>
    with AutomaticKeepAliveClientMixin {
  final _ctrl = TextEditingController();
  final _searchFocus = FocusNode(debugLabel: 'Search library');
  final List<FocusNode> _sectionFocus = List.generate(
    4,
    (index) => FocusNode(
      debugLabel:
          'Search section ${const ['all', 'movie', 'series', 'live'][index]}',
    ),
  );
  final _categoryButtonFocus = FocusNode(debugLabel: 'Search category');
  final _categoryMenuKey = GlobalKey<PopupMenuButtonState<String>>();
  final _sortFocus = FocusNode(debugLabel: 'Catalog sort');
  final _sourceFocus = FocusNode(debugLabel: 'Catalog service filter');
  final _guideFocus = FocusNode(debugLabel: 'Open TV guide');
  final _sortMenuKey = GlobalKey<PopupMenuButtonState<String>>();
  final _sourceMenuKey = GlobalKey<PopupMenuButtonState<String>>();
  final _gridScroll = ScrollController();
  final _categoryScroll = ScrollController();
  final _categoryScope = FocusScopeNode(debugLabel: 'Catalog categories');
  final _gridScope = FocusScopeNode(debugLabel: 'Catalog content grid');
  final List<FocusNode> _gridFocus = <FocusNode>[];
  final Map<String, FocusNode> _categoryFocus = <String, FocusNode>{};
  final Map<String, List<FocusNode>> _searchResultFocus =
      <String, List<FocusNode>>{};
  final Map<String, int> _searchResultCounts = <String, int>{};
  final Map<String, ScrollController> _searchShelfScroll =
      <String, ScrollController>{};
  List<String> _visibleSearchGroups = const [];
  (int, int)? _pendingSearchFocus;
  int _searchFocusRequestSerial = 0;
  Timer? _categorySelectionTimer;
  int _categoryFocusSerial = 0;
  Timer? _queryTimer;
  int _lastGridIndex = 0;
  final _gridBookmarks = <(String, String, String, String, String), int>{};
  (String, String, String, String, String) get _gridLocation =>
      (_section, _cat, _sourceScope, _sort, _q.trim());
  int _visibleGridItems = 0;
  (String, String, String, String, String)? _renderedGridLocation;
  bool _initialCategoryChosen = false;
  int? _pendingGridFocus;
  int _gridFocusRequestSerial = 0;
  bool _gridFocusResumeScheduled = false;
  int _gridColumns = 1;
  double _gridRowExtent = 180;
  String _q = '';
  late String _section =
      widget.initialSection ?? 'all'; // all | movie | series | live
  late String _cat = widget.initialCategory ?? 'all';
  late String _sort = catalogDefaultSort(widget.initialSection ?? 'all');
  String _sourceScope = 'all';

  // Streams cached per category id ('all' = whole catalog). Many providers
  // return nothing for the no-category "list all" call, so we fetch per
  // category (like Home does) and aggregate for the 'all' view.
  final Map<String, List<VodStream>> _movieByCat = {};
  final Map<String, List<Series>> _seriesByCat = {};
  final Map<String, List<LiveStream>> _liveByCat = {};
  final Set<String> _inFlight = {};
  CatalogRequest _catalogRequest = CatalogRequest();
  final List<(String, String)> _recentPages = [];
  final Map<String, bool> _hasMore = {};
  final Map<String, String> _cacheSignatures = {};
  final Set<String> _stalePages = {};
  int _categoryLoadGeneration = 0;
  int _resultGeneration = 0;
  static const _pageSize = 48;
  static const _retainedPages = 6;
  static const _inactivePageItems = _pageSize * 2;

  int get debugRetainedResultCount => [
    ..._movieByCat.values,
    ..._seriesByCat.values,
    ..._liveByCat.values,
  ].fold(0, (total, items) => total + items.length);
  int get debugRetainedCategoryCount => _recentPages.length;

  List<Category> _movieCats = [], _seriesCats = [], _liveCats = [];
  List<Category> _rawMovieCats = [], _rawSeriesCats = [], _rawLiveCats = [];
  CatalogOrganization _organization = CatalogOrganization();
  bool _movieCatsReady = false;
  bool _seriesCatsReady = false;
  bool _liveCatsReady = false;
  late final EpgRepository _epg;

  @override
  bool get wantKeepAlive => true;

  int get debugLoadedResultCount => switch (_section) {
    'movie' => _movieByCat[_cat]?.length ?? 0,
    'series' => _seriesByCat[_cat]?.length ?? 0,
    'live' => _liveByCat[_cat]?.length ?? 0,
    _ =>
      (_movieByCat['all']?.length ?? 0) +
          (_seriesByCat['all']?.length ?? 0) +
          (_liveByCat['all']?.length ?? 0),
  };

  @override
  void initState() {
    super.initState();
    _epg = EpgRepository(client: widget.client)..addListener(_onEpgChanged);
    _searchFocus.onKeyEvent = _moveSearchFieldFocus;
    _categoryButtonFocus
      ..onKeyEvent = _moveCategoryButtonFocus
      ..addListener(_onSortFocusChanged);
    _sortFocus
      ..onKeyEvent = _moveSortFocus
      ..addListener(_onSortFocusChanged);
    _sourceFocus
      ..onKeyEvent = _moveSourceFocus
      ..addListener(_onSortFocusChanged);
    _guideFocus.onKeyEvent = _moveGuideFocus;
    _loadCats();
    contentRefresh.addListener(_onRefresh);
    CatalogCache.instance.revision.addListener(_onCatalogRevision);
    CatalogOrganizationStore.instance.revision.addListener(
      _onOrganizationRevision,
    );
    _loadOrganization();
  }

  Future<void> _loadOrganization() async {
    final organization = await CatalogOrganizationStore.instance.load(
      widget.client.creds,
    );
    if (!mounted) return;
    setState(() {
      _organization = organization;
      _applyOrganization();
    });
  }

  void _loadCats() {
    final c = widget.client;
    final wanted = widget.initialSection;
    final generation = ++_categoryLoadGeneration;
    void store(String section, List<Category> categories) {
      if (generation != _categoryLoadGeneration) return;
      _storeCategories(section, categories);
    }

    if (wanted == null || wanted == 'movie') {
      CatalogCache.instance
          .vod(c, priority: true)
          .then((categories) => store('movie', categories));
    }
    if (wanted == null || wanted == 'series') {
      CatalogCache.instance
          .series(c, priority: true)
          .then((categories) => store('series', categories));
    }
    if (wanted == null || wanted == 'live') {
      CatalogCache.instance
          .live(c, priority: true)
          .then((categories) => store('live', categories));
    }
  }

  void _storeCategories(String section, List<Category> categories) {
    if (!mounted) return;
    setState(() {
      switch (section) {
        case 'movie':
          _rawMovieCats = categories;
          _movieCatsReady = true;
        case 'series':
          _rawSeriesCats = categories;
          _seriesCatsReady = true;
        case 'live':
          _rawLiveCats = categories;
          _liveCatsReady = true;
      }
      _applyOrganization();
      // Dedicated browse pages open on a focused category instead of issuing
      // an expensive whole-catalog request. “All categories” remains selectable.
      if (_browse &&
          _section == section &&
          widget.initialCategory == null &&
          !_initialCategoryChosen &&
          _cat == 'all' &&
          _curCats.isNotEmpty) {
        _cat = _curCats.first.id;
        _initialCategoryChosen = true;
      }
    });
  }

  void _applyOrganization() {
    _movieCats = _organization.apply(
      'movie',
      _rawMovieCats,
      sourceScope: _sourceScope,
    );
    _seriesCats = _organization.apply(
      'series',
      _rawSeriesCats,
      sourceScope: _sourceScope,
    );
    _liveCats = _organization.apply(
      'live',
      _rawLiveCats,
      sourceScope: _sourceScope,
    );
    if (_curCatsReady &&
        _cat != 'all' &&
        !_curCats.any((category) => category.id == _cat)) {
      _cat = _browse && _curCats.isNotEmpty ? _curCats.first.id : 'all';
      _lastGridIndex = 0;
    }
  }

  void _onOrganizationRevision() => _loadOrganization();

  void _onRefresh() {
    if (!mounted) return;
    setState(() {
      _invalidateResultsKeepingVisible();
    });
    _loadCats();
  }

  @override
  void dispose() {
    _catalogRequest.cancel();
    contentRefresh.removeListener(_onRefresh);
    CatalogCache.instance.revision.removeListener(_onCatalogRevision);
    CatalogOrganizationStore.instance.revision.removeListener(
      _onOrganizationRevision,
    );
    _ctrl.dispose();
    _searchFocus.dispose();
    for (final node in _sectionFocus) {
      node.dispose();
    }
    _categoryButtonFocus
      ..removeListener(_onSortFocusChanged)
      ..dispose();
    _sortFocus
      ..removeListener(_onSortFocusChanged)
      ..dispose();
    _sourceFocus
      ..removeListener(_onSortFocusChanged)
      ..dispose();
    _guideFocus.dispose();
    _epg
      ..removeListener(_onEpgChanged)
      ..dispose();
    _gridScroll.dispose();
    _categoryScroll.dispose();
    _categoryScope.dispose();
    _gridScope.dispose();
    _categorySelectionTimer?.cancel();
    _queryTimer?.cancel();
    for (final node in _gridFocus) {
      node.dispose();
    }
    for (final node in _categoryFocus.values) {
      node.dispose();
    }
    for (final nodes in _searchResultFocus.values) {
      for (final node in nodes) {
        node.dispose();
      }
    }
    for (final controller in _searchShelfScroll.values) {
      controller.dispose();
    }
    super.dispose();
  }

  String _categoryFocusKey(String id) => '$_section:$id';

  FocusNode _categoryFocusNode(String id) => _categoryFocus.putIfAbsent(
    _categoryFocusKey(id),
    () => FocusNode(debugLabel: '$_section category $id'),
  );

  void _onSortFocusChanged() {
    if (mounted) setState(() {});
  }

  void _onEpgChanged() {
    if (mounted) setState(() {});
  }

  void _requestVisibleCategoryFocus() {
    final categories = <(String, String)>[
      ('all', 'All categories'),
      for (final c in _curCats) (c.id, c.name),
    ];
    final index = categories.indexWhere((category) => category.$1 == _cat);
    _requestCategoryFocus(categories, index < 0 ? 0 : index);
  }

  void _requestCategoryFocus(
    List<(String, String)> categories,
    int requestedIndex,
  ) {
    if (categories.isEmpty) return;
    _pendingGridFocus = null;
    _gridFocusRequestSerial++;
    _categorySelectionTimer?.cancel();
    final serial = ++_categoryFocusSerial;
    final index = requestedIndex.clamp(0, categories.length - 1).toInt();
    final node = _categoryFocusNode(categories[index].$1);

    void attempt(int remainingFrames) {
      if (!mounted || serial != _categoryFocusSerial) return;
      final nodeContext = node.context;
      if (nodeContext != null && nodeContext.mounted && node.canRequestFocus) {
        // Re-enter through the category scope when focus comes from the
        // sibling shell rail. A direct request can leave the rail primary on
        // Android TV even though the category paints as selected.
        _categoryScope.requestFocus(node);
        final targetContext = nodeContext;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || !node.hasFocus || !targetContext.mounted) return;
          Scrollable.ensureVisible(
            targetContext,
            alignment: .35,
            duration: DeviceProfile.isTelevision
                ? Duration.zero
                : const Duration(milliseconds: 140),
          );
        });
        return;
      }
      // Category rows below the viewport are not mounted yet. Reveal the row
      // before retrying so a TV remote never gets stuck at the visible edge.
      if (_categoryScroll.hasClients &&
          _categoryScroll.position.hasContentDimensions) {
        const approximateRowExtent = 52.0;
        final desired = (index * approximateRowExtent).clamp(
          _categoryScroll.position.minScrollExtent,
          _categoryScroll.position.maxScrollExtent,
        );
        _categoryScroll.jumpTo(desired.toDouble());
      }
      if (remainingFrames > 0) {
        WidgetsBinding.instance.addPostFrameCallback(
          (_) => attempt(remainingFrames - 1),
        );
        WidgetsBinding.instance.ensureVisualUpdate();
      }
    }

    attempt(10);
  }

  int get _sectionFocusIndex => switch (_section) {
    'movie' => 1,
    'series' => 2,
    'live' => 3,
    _ => 0,
  };

  bool _isDirectionalKeyEvent(KeyEvent event) =>
      event is KeyDownEvent || event is KeyRepeatEvent;

  void _requestShellTopFocus() {
    final top = widget.shellTopFocusNode;
    if (top == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final topContext = top.context;
      if (!mounted ||
          topContext == null ||
          !topContext.mounted ||
          !top.canRequestFocus) {
        return;
      }
      top.requestFocus();
    });
    // A hardware D-pad event may not schedule another frame. The deferred
    // cross-scope handoff must run without waiting for unrelated UI activity.
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  KeyEventResult _moveSearchFieldFocus(FocusNode _, KeyEvent event) {
    if (!_isDirectionalKeyEvent(event)) return KeyEventResult.ignored;
    if (event.logicalKey == LogicalKeyboardKey.select ||
        event.logicalKey == LogicalKeyboardKey.gameButtonA) {
      _showSearchKeyboard();
      // Let RemoteTextInput receive the same activation on a television so it
      // can open Lumen's D-pad keyboard. Claiming it here previously left the
      // search field focused with no usable keyboard.
      return KeyEventResult.ignored;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowDown) {
      _sectionFocus[_sectionFocusIndex].requestFocus();
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowUp) {
      _requestShellTopFocus();
      return KeyEventResult.handled;
    }
    // Left and Right remain text-cursor commands while editing.
    return KeyEventResult.ignored;
  }

  KeyEventResult _moveSectionFocus(int index, KeyEvent event) {
    if (!_isDirectionalKeyEvent(event)) return KeyEventResult.ignored;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.arrowUp) {
      _searchFocus.requestFocus();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowDown) {
      return _focusResultsFromControls();
    }
    if (key == LogicalKeyboardKey.arrowLeft) {
      if (index > 0) {
        _sectionFocus[index - 1].requestFocus();
      } else {
        widget.shellRailFocusNode?.requestFocus();
      }
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowRight) {
      if (index + 1 < _sectionFocus.length) {
        _sectionFocus[index + 1].requestFocus();
      } else if (_hasMultipleSources) {
        _sourceFocus.requestFocus();
      } else if (_section != 'all') {
        _categoryButtonFocus.requestFocus();
      }
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  KeyEventResult _moveCategoryButtonFocus(FocusNode _, KeyEvent event) {
    if (!_isDirectionalKeyEvent(event)) return KeyEventResult.ignored;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.arrowUp) {
      _searchFocus.requestFocus();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowLeft) {
      _sectionFocus[_sectionFocusIndex].requestFocus();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowRight) {
      (_hasMultipleSources ? _sourceFocus : _sortFocus).requestFocus();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowDown) {
      return _focusResultsFromControls();
    }
    return KeyEventResult.ignored;
  }

  KeyEventResult _moveSourceFocus(FocusNode _, KeyEvent event) {
    if (!_isDirectionalKeyEvent(event)) return KeyEventResult.ignored;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.arrowLeft) {
      if (_browse && isWide(context)) {
        _requestVisibleCategoryFocus();
      } else if (_section != 'all') {
        _categoryButtonFocus.requestFocus();
      } else {
        _sectionFocus[_sectionFocusIndex].requestFocus();
      }
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowRight) {
      _sortFocus.requestFocus();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowDown) {
      return _focusResultsFromControls();
    }
    if (key == LogicalKeyboardKey.arrowUp) {
      _browse ? _requestShellTopFocus() : _searchFocus.requestFocus();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  KeyEventResult _focusResultsFromControls() {
    if (_section != 'all') {
      _requestGridFocus(_lastGridIndex);
      return KeyEventResult.handled;
    }
    if (_q.trim().isEmpty) return KeyEventResult.handled;
    _requestSearchResultFocus(0, 0);
    return KeyEventResult.handled;
  }

  KeyEventResult _moveSortFocus(FocusNode _, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowDown) {
      _requestGridFocus(_lastGridIndex);
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowLeft) {
      if (_hasMultipleSources) {
        _sourceFocus.requestFocus();
      } else if (_browse) {
        _requestVisibleCategoryFocus();
      } else {
        _categoryButtonFocus.requestFocus();
      }
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowUp) {
      if (_browse) {
        // Sort and the command bar live in sibling focus scopes. Defer their
        // handoff until this key dispatch completes; changing the primary
        // scope synchronously can crash or promote rootScope on Android TV.
        _requestShellTopFocus();
      } else {
        _searchFocus.requestFocus();
      }
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowRight) {
      if (_browse && _section == 'live' && _epgEnabled) {
        _guideFocus.requestFocus();
      }
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  KeyEventResult _moveGuideFocus(FocusNode _, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowLeft) {
      _sortFocus.requestFocus();
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowDown) {
      _requestGridFocus(_lastGridIndex);
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowUp) {
      _requestShellTopFocus();
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowRight) {
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void _ensureSearchResultFocusNodes(String group, int count) {
    final nodes = _searchResultFocus.putIfAbsent(group, () => <FocusNode>[]);
    _searchResultCounts[group] = count;
    while (nodes.length < count) {
      nodes.add(FocusNode(debugLabel: 'Search $group result ${nodes.length}'));
    }
    _searchShelfScroll.putIfAbsent(group, ScrollController.new);
  }

  void _requestSearchResultFocus(int requestedGroup, int requestedIndex) {
    final serial = ++_searchFocusRequestSerial;
    if (_visibleSearchGroups.isEmpty) {
      _pendingSearchFocus = (requestedGroup, requestedIndex);
      return;
    }
    final groupIndex = requestedGroup
        .clamp(0, _visibleSearchGroups.length - 1)
        .toInt();
    final group = _visibleSearchGroups[groupIndex];
    final nodes = _searchResultFocus[group] ?? const <FocusNode>[];
    final count = _searchResultCounts[group] ?? 0;
    if (nodes.isEmpty || count == 0) {
      _pendingSearchFocus = (groupIndex, requestedIndex);
      return;
    }
    final index = requestedIndex.clamp(0, count - 1).toInt();
    _pendingSearchFocus = (groupIndex, index);

    void attempt(int remainingFrames) {
      if (!mounted || serial != _searchFocusRequestSerial) return;
      final node = nodes[index];
      final nodeContext = node.context;
      if (nodeContext != null && nodeContext.mounted && node.canRequestFocus) {
        _pendingSearchFocus = null;
        node.requestFocus();
        return;
      }
      final controller = _searchShelfScroll[group];
      if (controller?.hasClients ?? false) {
        final desired = (index * (kPosterW + 14) - kPosterW).clamp(
          controller!.position.minScrollExtent,
          controller.position.maxScrollExtent,
        );
        controller.jumpTo(desired.toDouble());
      }
      if (remainingFrames > 0) {
        WidgetsBinding.instance.addPostFrameCallback(
          (_) => attempt(remainingFrames - 1),
        );
        WidgetsBinding.instance.ensureVisualUpdate();
      }
    }

    attempt(8);
  }

  void _resumePendingSearchFocus() {
    final pending = _pendingSearchFocus;
    if (pending == null || _visibleSearchGroups.isEmpty) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _pendingSearchFocus == pending) {
        _requestSearchResultFocus(pending.$1, pending.$2);
      }
    });
  }

  KeyEventResult _moveSearchResultFocus(
    String group,
    int index,
    KeyEvent event,
  ) {
    if (!_isDirectionalKeyEvent(event)) return KeyEventResult.ignored;
    final groupIndex = _visibleSearchGroups.indexOf(group);
    if (groupIndex < 0) return KeyEventResult.handled;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.arrowLeft) {
      if (index > 0) {
        _requestSearchResultFocus(groupIndex, index - 1);
      } else {
        widget.shellRailFocusNode?.requestFocus();
      }
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowRight) {
      final count = _searchResultCounts[group] ?? 0;
      if (index + 1 < count) {
        _requestSearchResultFocus(groupIndex, index + 1);
      }
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowUp) {
      if (groupIndex == 0) {
        _sectionFocus[_sectionFocusIndex].requestFocus();
      } else {
        _requestSearchResultFocus(groupIndex - 1, index);
      }
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowDown) {
      if (groupIndex + 1 < _visibleSearchGroups.length) {
        _requestSearchResultFocus(groupIndex + 1, index);
      }
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void _selectCategory(String id, {bool restoreCategoryFocus = true}) {
    _categorySelectionTimer?.cancel();
    if (_cat == id) return;
    final node = _categoryFocusNode(id);
    _gridBookmarks.remove(_gridLocation);
    _gridBookmarks[_gridLocation] = _lastGridIndex;
    if (_gridBookmarks.length > 64) {
      _gridBookmarks.remove(_gridBookmarks.keys.first);
    }
    _pendingGridFocus = null;
    _gridFocusRequestSerial++;
    // Preserve nearby pages, but abandon work for the category just left.
    setState(() {
      _cat = id;
      _lastGridIndex = _gridBookmarks[_gridLocation] ?? 0;
      _cancelResultRequests();
      if (_recentPages.remove((_section, id))) _recentPages.add((_section, id));
      _trimInactivePages();
    });
    if (!restoreCategoryFocus || node.hasFocus) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final nodeContext = node.context;
      if (mounted &&
          _cat == id &&
          !_gridScope.hasFocus &&
          nodeContext != null &&
          nodeContext.mounted &&
          node.canRequestFocus) {
        _categoryScope.requestFocus(node);
      }
    });
  }

  void _selectCategoryAfterFocusSettles(String id) {
    _categorySelectionTimer?.cancel();
    final node = _categoryFocusNode(id);
    final delay = DeviceProfile.isTelevision
        ? const Duration(milliseconds: 220)
        : const Duration(milliseconds: 70);
    _categorySelectionTimer = Timer(delay, () {
      if (!mounted || !node.hasFocus) return;
      _selectCategory(id);
    });
  }

  KeyEventResult _moveCategoryFocus(
    List<(String, String)> categories,
    int index,
    KeyEvent event,
  ) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowLeft) {
      _categorySelectionTimer?.cancel();
      final railNode = widget.shellRailFocusNode;
      if (railNode != null && railNode.canRequestFocus) {
        railNode.requestFocus();
        return KeyEventResult.handled;
      }
      return FocusManager.instance.primaryFocus?.focusInDirection(
                TraversalDirection.left,
              ) ==
              true
          ? KeyEventResult.handled
          : KeyEventResult.ignored;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowRight) {
      final id = categories[index].$1;
      if (_cat != id) {
        _selectCategory(id, restoreCategoryFocus: false);
      }
      _requestGridFocus(_lastGridIndex);
      return KeyEventResult.handled;
    }
    final delta = event.logicalKey == LogicalKeyboardKey.arrowUp
        ? -1
        : event.logicalKey == LogicalKeyboardKey.arrowDown
        ? 1
        : 0;
    if (delta == 0) return KeyEventResult.ignored;
    final target = index + delta;
    // Vertical movement is contained inside the category zone. Letting an edge
    // event fall through makes the geometry policy choose a content tile.
    if (target < 0) {
      _sortFocus.requestFocus();
      return KeyEventResult.handled;
    }
    if (target >= categories.length) return KeyEventResult.handled;
    _requestCategoryFocus(categories, target);
    return KeyEventResult.handled;
  }

  void _ensureGridFocusNodes(int count) {
    while (_gridFocus.length < count) {
      _gridFocus.add(
        FocusNode(debugLabel: 'Catalog tile ${_gridFocus.length}'),
      );
    }
  }

  void _resumePendingGridFocus() {
    if (_pendingGridFocus == null || _gridFocusResumeScheduled) return;
    _gridFocusResumeScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _gridFocusResumeScheduled = false;
      final target = _pendingGridFocus;
      if (mounted && target != null) _requestGridFocus(target);
    });
  }

  void _requestGridFocus(int requestedIndex) {
    _categoryFocusSerial++;
    final requestSerial = ++_gridFocusRequestSerial;
    if (_renderedGridLocation != _gridLocation ||
        _gridFocus.isEmpty ||
        (_browse && !_has(_section, _cat))) {
      _pendingGridFocus = requestedIndex;
      return;
    }
    if (_visibleGridItems == 0) return;
    if (requestedIndex >= _visibleGridItems &&
        (_hasMore[_pageKey(_section, _cat)] ?? false)) {
      _pendingGridFocus = requestedIndex;
      _loadNext(_section, _cat);
      return;
    }
    final target = requestedIndex.clamp(0, _visibleGridItems - 1).toInt();
    _pendingGridFocus = target;

    void attempt(int remainingFrames) {
      if (!mounted || requestSerial != _gridFocusRequestSerial) return;
      final node = _gridFocus[target];
      final nodeContext = node.context;
      if (nodeContext != null && nodeContext.mounted && node.canRequestFocus) {
        _pendingGridFocus = null;
        // Re-enter through the grid scope. A tile kept alive outside the
        // viewport can remain attached after switching categories, and a
        // direct request may leave the category scope primary on Android TV.
        _gridScope.requestFocus(node);
        // Android TV does not automatically reveal focus inside lazy grids.
        // Keep the newly focused row visible in both directions, especially
        // when walking back upward from the bottom of a long catalog.
        final targetContext = nodeContext;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || !node.hasFocus || !targetContext.mounted) return;
          Scrollable.ensureVisible(
            targetContext,
            alignment: 0.18,
            duration: const Duration(milliseconds: 120),
            curve: Curves.easeOutCubic,
          );
        });
        return;
      }
      if (_gridScroll.hasClients && _gridScroll.position.hasContentDimensions) {
        final row = target ~/ _gridColumns;
        final desired = (row * _gridRowExtent - _gridRowExtent).clamp(
          _gridScroll.position.minScrollExtent,
          _gridScroll.position.maxScrollExtent,
        );
        if ((_gridScroll.offset - desired).abs() > 1) {
          _gridScroll.jumpTo(desired);
        }
      }
      if (remainingFrames > 0) {
        WidgetsBinding.instance.addPostFrameCallback(
          (_) => attempt(remainingFrames - 1),
        );
        WidgetsBinding.instance.ensureVisualUpdate();
      }
    }

    attempt(10);
  }

  KeyEventResult _moveGridFocus(
    int index,
    KeyEvent event, {
    required int itemCount,
    required int columns,
    required double rowExtent,
  }) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    final column = index % columns;
    int? target;
    if (key == LogicalKeyboardKey.arrowRight) {
      // Stay inside the grid at a row edge rather than allowing Flutter to
      // jump to an unrelated sidebar/header control.
      if (column == columns - 1) {
        return KeyEventResult.handled;
      }
      target = index + 1;
    } else if (key == LogicalKeyboardKey.arrowLeft) {
      if (column == 0) {
        if (_browse) {
          _requestVisibleCategoryFocus();
        } else {
          _categoryButtonFocus.requestFocus();
        }
        return KeyEventResult.handled;
      }
      target = index - 1;
    } else if (key == LogicalKeyboardKey.arrowDown) {
      target = index + columns;
    } else if (key == LogicalKeyboardKey.arrowUp) {
      // Sort is the only deliberate exit above the first content row. This
      // avoids the old diagonal category jump while keeping the top-right
      // catalog action reachable from every column.
      if (index < columns) {
        _sortFocus.requestFocus();
        return KeyEventResult.handled;
      }
      target = index - columns;
    } else {
      return KeyEventResult.ignored;
    }

    if (target >= itemCount && !(_hasMore[_pageKey(_section, _cat)] ?? false)) {
      return KeyEventResult.handled;
    }
    _gridColumns = columns;
    _gridRowExtent = rowExtent;
    _requestGridFocus(target);
    return KeyEventResult.handled;
  }

  void _onCatalogRevision() {
    if (!mounted) return;
    // Provider refreshes and late logo enrichment can emit many revisions
    // while the remote is moving through a long grid. Replacing the current
    // result with page one on every revision discards loaded rows, invalidates
    // their focus targets, and can leave the remote scrolling into an empty
    // area. Keep a usable page stable until an explicit refresh. An empty
    // page may retry as soon as fresh catalog data becomes available.
    // Never invalidate an in-flight page: its completion would be rejected by
    // the generation guard and the grid could remain on skeletons indefinitely
    // during a burst of channel-logo/catalog updates.
    if (_inFlight.isNotEmpty) return;
    if (_browse && _has(_section, _cat) && debugLoadedResultCount > 0) return;
    setState(_invalidateResultsKeepingVisible);
    _loadCats();
  }

  void focusSearch() {
    _showSearchKeyboard();
  }

  /// Stable shell entry for the dedicated Movies, Series and Live pages.
  /// Enter through the selected category. It is a stable target while results
  /// load and makes the expected TV path explicit: Up/Down browses categories,
  /// Right enters the movie, series or channel grid.
  void focusCatalogEntry() {
    // Compact browse pages use a dropdown, not mounted category rows. Enter
    // that real control so the old Search keyboard/rail focus cannot survive
    // a tab switch and be restored when its category popup closes.
    if (!isWide(context)) {
      _categoryButtonFocus.requestFocus();
      return;
    }
    _requestVisibleCategoryFocus();
  }

  void _showSearchKeyboard() {
    _searchFocus.requestFocus();
    // TV fields are read-only to the vendor IME and open Lumen's D-pad
    // keyboard only when the user presses OK. Merely entering Search must not
    // let a broken full-screen TV keyboard steal navigation focus.
  }

  String _resultSignature(String section, String cat) {
    final signature = '${_q.trim()}\u0000$_sort';
    if (!cat.startsWith('lumen-merge::')) return signature;
    final members = _categoryFor(section, cat)?.effectiveMemberIds;
    return '$signature\u0000${members?.join('\u0000') ?? ''}';
  }

  bool _has(String section, String cat) {
    final pageKey = _pageKey(section, cat);
    final contains = switch (section) {
      'movie' => _movieByCat.containsKey(cat),
      'series' => _seriesByCat.containsKey(cat),
      _ => _liveByCat.containsKey(cat),
    };
    return contains &&
        !_stalePages.contains(pageKey) &&
        _cacheSignatures[pageKey] == _resultSignature(section, cat);
  }

  bool _canShowStale(String section, String cat) {
    final pageKey = _pageKey(section, cat);
    if (!_stalePages.contains(pageKey) ||
        _cacheSignatures[pageKey] != _resultSignature(section, cat)) {
      return false;
    }
    return switch (section) {
      'movie' => _movieByCat[cat]?.isNotEmpty ?? false,
      'series' => _seriesByCat[cat]?.isNotEmpty ?? false,
      _ => _liveByCat[cat]?.isNotEmpty ?? false,
    };
  }

  String _pageKey(String section, String cat) => '$section:$cat';

  void _invalidateResultsKeepingVisible() {
    _cancelResultRequests();
    _stalePages
      ..clear()
      ..addAll(_cacheSignatures.keys);
    _hasMore.clear();
  }

  void _cancelResultRequests() {
    _catalogRequest.cancel();
    _catalogRequest = CatalogRequest();
    _resultGeneration++;
    _inFlight.clear();
  }

  bool _isVisiblePage(String section, String cat) =>
      (_section == 'all' && cat == 'all') ||
      (_section == section && _cat == cat);

  void _trimInactivePages() {
    void trim<T>(String section, Map<String, List<T>> pages) {
      for (final cat in pages.keys.toList()) {
        if (_isVisiblePage(section, cat)) continue;
        if (pages[cat]!.length > _inactivePageItems) {
          pages[cat] = pages[cat]!.take(_inactivePageItems).toList();
          _hasMore[_pageKey(section, cat)] = true;
        }
      }
    }

    trim('movie', _movieByCat);
    trim('series', _seriesByCat);
    trim('live', _liveByCat);
    while (_recentPages.length > _retainedPages) {
      final index = _recentPages.indexWhere(
        (page) => !_isVisiblePage(page.$1, page.$2),
      );
      if (index < 0) break;
      final (section, cat) = _recentPages.removeAt(index);
      switch (section) {
        case 'movie':
          _movieByCat.remove(cat);
        case 'series':
          _seriesByCat.remove(cat);
        default:
          _liveByCat.remove(cat);
      }
      final key = _pageKey(section, cat);
      _hasMore.remove(key);
      _cacheSignatures.remove(key);
      _stalePages.remove(key);
    }
  }

  void _changeResults(VoidCallback change) {
    setState(() {
      change();
      // Keep category/section pages in memory and invalidate only in-flight
      // work. Each page is tagged with its query/sort signature, so stale data
      // is never displayed but revisiting an unchanged tab is instant.
      _cancelResultRequests();
    });
  }

  void _selectSection(String section) {
    if (_section == section) return;
    setState(() {
      _section = section;
      _cat = 'all';
      _sort = catalogDefaultSort(section);
      _lastGridIndex = 0;
      _cancelResultRequests();
      _trimInactivePages();
    });
  }

  void _onQueryChanged(String value) {
    _queryTimer?.cancel();
    final delay = DeviceProfile.isTelevision
        ? const Duration(milliseconds: 320)
        : const Duration(milliseconds: 220);
    _queryTimer = Timer(delay, () {
      if (mounted && value != _q) _changeResults(() => _q = value);
    });
  }

  void _onQuerySubmitted(String value) {
    _queryTimer?.cancel();
    if (value != _q) _changeResults(() => _q = value);
  }

  /// Ensure the first page for (section, category) is loaded. Safe from build.
  void _ensure(String section, String cat) {
    if (_has(section, cat)) return;
    _loadNext(section, cat);
  }

  void _loadNext(String section, String cat) {
    final pageKey = _pageKey(section, cat);
    final signature = _resultSignature(section, cat);
    if (_has(section, cat) && !(_hasMore[pageKey] ?? false)) return;
    final generation = _resultGeneration;
    final requestKey = '$generation:$pageKey';
    if (_inFlight.contains(requestKey)) return;
    _inFlight.add(requestKey);
    final loadedCount = switch (section) {
      'movie' => _movieByCat[cat]?.length ?? 0,
      'series' => _seriesByCat[cat]?.length ?? 0,
      _ => _liveByCat[cat]?.length ?? 0,
    };
    final offset = _has(section, cat) ? loadedCount : 0;
    // A resume refresh replaces the loaded prefix. Shrinking it to page one
    // would unmount the focused tile while returning from native playback.
    final limit = _canShowStale(section, cat)
        ? math.max(_pageSize, loadedCount)
        : _pageSize;

    Future<void> finish(Future<void> Function() run) => run()
        .catchError(
          (_) => _storePage(
            section,
            cat,
            const [],
            false,
            generation,
            offset,
            signature,
          ),
        )
        .whenComplete(() => _inFlight.remove(requestKey));

    final category = _categoryFor(section, cat);
    final memberIds = category?.effectiveMemberIds ?? const <String>[];
    if (memberIds.length > 1) {
      finish(
        () => _loadMergedCategory(section, memberIds).then(
          (values) => _storePage(
            section,
            cat,
            values.skip(offset).take(limit).toList(),
            offset + limit < values.length,
            generation,
            offset,
            signature,
          ),
        ),
      );
      return;
    }

    final categoryId = cat == 'all' ? null : (memberIds.firstOrNull ?? cat);
    switch (section) {
      case 'movie':
        finish(
          () => CatalogCache.instance
              .vodPage(
                widget.client,
                categoryId: categoryId,
                offset: offset,
                limit: limit,
                query: _q.trim(),
                sort: _sort,
                request: _catalogRequest,
              )
              .then(
                (page) => _storePage(
                  section,
                  cat,
                  page.items,
                  page.hasMore,
                  generation,
                  offset,
                  signature,
                ),
              ),
        );
      case 'series':
        finish(
          () => CatalogCache.instance
              .seriesPage(
                widget.client,
                categoryId: categoryId,
                offset: offset,
                limit: limit,
                query: _q.trim(),
                sort: _sort,
                request: _catalogRequest,
              )
              .then(
                (page) => _storePage(
                  section,
                  cat,
                  page.items,
                  page.hasMore,
                  generation,
                  offset,
                  signature,
                ),
              ),
        );
      default:
        finish(
          () => CatalogCache.instance
              .livePage(
                widget.client,
                categoryId: categoryId,
                offset: offset,
                limit: limit,
                query: _q.trim(),
                sort: _sort,
                request: _catalogRequest,
              )
              .then(
                (page) => _storePage(
                  section,
                  cat,
                  page.items,
                  page.hasMore,
                  generation,
                  offset,
                  signature,
                ),
              ),
        );
    }
  }

  Category? _categoryFor(String section, String id) {
    if (id == 'all') return null;
    final categories = switch (section) {
      'movie' => _movieCats,
      'series' => _seriesCats,
      _ => _liveCats,
    };
    for (final category in categories) {
      if (category.id == id) return category;
    }
    return null;
  }

  Future<List<dynamic>> _loadMergedCategory(
    String section,
    List<String> categoryIds,
  ) async {
    final query = _q.trim().toLowerCase();
    final sort = _sort;
    final batches = switch (section) {
      'movie' => await Future.wait(
        categoryIds.map(
          (id) => CatalogCache.instance.vodStreams(
            widget.client,
            id,
            priority: true,
          ),
        ),
      ),
      'series' => await Future.wait(
        categoryIds.map(
          (id) => CatalogCache.instance.seriesItems(
            widget.client,
            id,
            priority: true,
          ),
        ),
      ),
      _ => await Future.wait(
        categoryIds.map(
          (id) => CatalogCache.instance.liveStreams(
            widget.client,
            id,
            priority: true,
          ),
        ),
      ),
    };
    // Filter lazily: flattening first retains another complete provider list
    // while allocating the matches. Preserve every match and the global sort.
    final values = batches
        .expand((batch) => batch)
        .where((value) {
          if (query.isEmpty) return true;
          final name = switch (value) {
            VodStream item => item.name,
            Series item => item.name,
            LiveStream item => item.name,
            _ => '$value',
          };
          return name.toLowerCase().contains(query);
        })
        .toList(growable: true);
    int compareName(dynamic a, dynamic b) {
      String name(dynamic value) => switch (value) {
        VodStream item => item.name,
        Series item => item.name,
        LiveStream item => item.name,
        _ => '$value',
      };
      return name(a).toLowerCase().compareTo(name(b).toLowerCase());
    }

    switch (sort) {
      case 'az':
        values.sort(compareName);
      case 'za':
        values.sort((a, b) => compareName(b, a));
      case 'rating':
        values.sort((a, b) {
          double rating(dynamic value) => switch (value) {
            VodStream item => item.rating,
            Series item => item.rating,
            _ => 0,
          };
          return rating(b).compareTo(rating(a));
        });
      case 'recent':
      case 'year':
        values.sort((a, b) {
          int date(dynamic value) => switch (value) {
            VodStream item =>
              sort == 'year'
                  ? int.tryParse(_year(item.name)) ?? 0
                  : mediaAddedValue(item.added),
            Series item =>
              int.tryParse(
                    _year(
                      item.releaseDate.isEmpty ? item.name : item.releaseDate,
                    ),
                  ) ??
                  0,
            _ => 0,
          };
          return date(b).compareTo(date(a));
        });
    }
    return values;
  }

  void _storePage(
    String section,
    String cat,
    List<dynamic> values,
    bool hasMore,
    int generation,
    int offset,
    String signature,
  ) {
    if (!mounted || generation != _resultGeneration) return;
    // A provider refresh can reorder a page while the native player is open.
    // The focus node identifies a grid slot, so follow the actual media ID.
    int? restoredIndex;
    if (offset == 0 &&
        values.isNotEmpty &&
        section == _section &&
        cat == _cat &&
        _gridScope.hasFocus &&
        _canShowStale(section, cat)) {
      final previous = switch (section) {
        'movie' => _movieByCat[cat]!,
        'series' => _seriesByCat[cat]!,
        _ => _liveByCat[cat]!,
      };
      final visible = previous.where(_isVisibleItem).toList();
      if (_lastGridIndex < visible.length) {
        final focusedId = _mediaIdentity(visible[_lastGridIndex]);
        final index = values
            .cast<Object>()
            .where(_isVisibleItem)
            .toList()
            .indexWhere((item) => _mediaIdentity(item) == focusedId);
        if (index >= 0 && index != _lastGridIndex) restoredIndex = index;
      }
    }
    setState(() {
      final pageKey = _pageKey(section, cat);
      // A refresh may coincide with a brief provider/API outage or a database
      // read failure. An empty refresh must not replace a catalog that was
      // already usable; keep it visible and allow the next refresh to retry.
      final keepPrevious =
          offset == 0 && values.isEmpty && _canShowStale(section, cat);
      switch (section) {
        case 'movie':
          if (!keepPrevious) {
            _movieByCat[cat] = [
              if (offset > 0) ...?_movieByCat[cat],
              ...values.cast<VodStream>(),
            ];
          }
        case 'series':
          if (!keepPrevious) {
            _seriesByCat[cat] = [
              if (offset > 0) ...?_seriesByCat[cat],
              ...values.cast<Series>(),
            ];
          }
        default:
          if (!keepPrevious) {
            _liveByCat[cat] = [
              if (offset > 0) ...?_liveByCat[cat],
              ...values.cast<LiveStream>(),
            ];
          }
      }
      _hasMore[pageKey] = keepPrevious ? false : hasMore;
      _cacheSignatures[pageKey] = signature;
      _stalePages.remove(pageKey);
      _recentPages.remove((section, cat));
      _recentPages.add((section, cat));
      _trimInactivePages();
    });
    if (restoredIndex != null) {
      _pendingGridFocus = restoredIndex;
      _resumePendingGridFocus();
    }
    if (section == 'live' && _epgEnabled) {
      final visible = _liveByCat[cat] ?? const <LiveStream>[];
      unawaited(_epg.primeVisible(visible.take(16)));
    }
  }

  // builders → result items
  _Res _movie(VodStream m) => _Res(
    m.name,
    m.icon,
    m.rating,
    _withSource(_year(m.name), m.sourceLabel),
    false,
    (node) => _push(
      MovieDetailScreen(client: widget.client, movie: m),
      launcher: node,
    ),
  );
  _Res _ser(Series s) => _Res(
    s.name,
    s.cover,
    s.rating,
    _withSource(
      _year(s.releaseDate.isEmpty ? s.name : s.releaseDate),
      s.sourceLabel,
    ),
    false,
    (node) => _push(
      SeriesDetailScreen(
        client: widget.client,
        seriesId: s.seriesId,
        title: s.name,
        preview: s,
      ),
      launcher: node,
    ),
  );
  MediaRef _liveRef(LiveStream s) {
    final url = widget.client.streamUrl('live', s.streamId, ext: 'ts');
    return MediaRef(
      kind: 'live',
      id: s.streamId,
      name: s.name,
      image: s.effectiveIcon,
      url: url,
      cat: s.categoryId,
    );
  }

  PlayerItem _liveItem(LiveStream s) {
    final ref = _liveRef(s);
    return PlayerItem(
      ref.url,
      s.name,
      isLive: true,
      poster: s.effectiveIcon,
      httpHeaders: widget.client.streamHeaders(s.streamId),
      favRef: ref,
    );
  }

  double? _epgProgress(EpgProgramme? programme) {
    if (programme == null || programme.duration.inMilliseconds <= 0) {
      return null;
    }
    final elapsed = DateTime.now()
        .toUtc()
        .difference(programme.startUtc)
        .inMilliseconds;
    return (elapsed / programme.duration.inMilliseconds).clamp(0.0, 1.0);
  }

  void _openGuide() {
    if (!_epgEnabled) return;
    final channels = (_liveByCat[_cat] ?? const <LiveStream>[])
        .where(_isVisibleItem)
        .toList(growable: false);
    if (channels.isEmpty) return;
    _push(
      EpgGuideScreen(
        client: widget.client,
        repository: _epg,
        channels: List.unmodifiable(channels),
        title: _catLabel == 'All categories' ? 'TV Guide' : _catLabel,
      ),
    );
  }

  Future<void> _push(Widget w, {FocusNode? launcher}) async {
    _categorySelectionTimer?.cancel();
    await pushWithFocusReturn(context, w, launcher: launcher);
  }

  List<Category> get _curCats => switch (_section) {
    'movie' => _movieCats,
    'series' => _seriesCats,
    'live' => _liveCats,
    _ => const [],
  };

  List<Category> get _rawCurCats => switch (_section) {
    'movie' => _rawMovieCats,
    'series' => _rawSeriesCats,
    'live' => _rawLiveCats,
    _ => [..._rawMovieCats, ..._rawSeriesCats, ..._rawLiveCats],
  };

  List<(String, String)> get _sources {
    final sources = <String, String>{};
    for (final category in _rawCurCats) {
      if (category.sourceScope.isEmpty) continue;
      sources[category.sourceScope] = category.sourceLabel.isEmpty
          ? 'IPTV service'
          : category.sourceLabel;
    }
    return sources.entries.map((entry) => (entry.key, entry.value)).toList()
      ..sort((a, b) => a.$2.toLowerCase().compareTo(b.$2.toLowerCase()));
  }

  bool get _hasMultipleSources => _sources.length > 1;

  bool _matchesSource(Object item) {
    if (_sourceScope == 'all') return true;
    return switch (item) {
      VodStream value => value.sourceScope == _sourceScope,
      Series value => value.sourceScope == _sourceScope,
      LiveStream value => value.sourceScope == _sourceScope,
      _ => true,
    };
  }

  (String, int) _mediaIdentity(Object item) => switch (item) {
    VodStream v => (v.sourceScope, v.streamId),
    Series v => (v.sourceScope, v.seriesId),
    LiveStream v => (v.sourceScope, v.streamId),
    _ => throw StateError('Unknown catalog item'),
  };

  bool _isVisibleItem(Object item) {
    if (!_matchesSource(item)) return false;
    final (section, categoryId) = switch (item) {
      VodStream value => ('movie', value.categoryId),
      Series value => ('series', value.categoryId),
      LiveStream value => ('live', value.categoryId),
      _ => ('', ''),
    };
    return section.isEmpty || !_organization.isHidden(section, categoryId);
  }

  void _selectSource(String value) {
    if (_sourceScope == value) return;
    setState(() {
      _sourceScope = value;
      _cat = 'all';
      _lastGridIndex = 0;
      _applyOrganization();
      if (_browse && _curCats.isNotEmpty) _cat = _curCats.first.id;
    });
  }

  bool get _curCatsReady => switch (_section) {
    'movie' => _movieCatsReady,
    'series' => _seriesCatsReady,
    'live' => _liveCatsReady,
    _ => true,
  };

  String get _catLabel {
    if (_cat == 'all') return 'All categories';
    return _curCats
        .firstWhere(
          (c) => c.id == _cat,
          orElse: () => Category('all', 'All categories'),
        )
        .name;
  }

  // Dedicated browse mode (Movies / Series / Live sidebar entries): a titled
  // catalog page — no search bar or section chips, just category + sort + grid.
  bool get _browse => widget.initialSection != null;
  bool get _epgEnabled => !DeviceProfile.isMobileApp;

  String get _sectionTitle => switch (_section) {
    'movie' => 'Movies',
    'series' => 'Series',
    'live' => 'Live TV',
    _ => 'Browse',
  };

  @override
  Widget build(BuildContext context) {
    super.build(context);
    Theme.of(context); // Refresh cached catalog surfaces after a theme switch.
    // Self-contained Scaffold so it renders correctly whether it's a shell tab
    // or pushed as a route (e.g. Home's "See all") — otherwise text loses its
    // theme (red/yellow unstyled rendering) with no Material ancestor.
    final canBack = Navigator.of(context).canPop();
    final wide = isWide(context);
    final body = _browse
        ? Column(
            children: [
              const SizedBox(height: 10),
              _browseHeader(canBack),
              const SizedBox(height: 12),
              if (wide)
                Expanded(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _catSidebar(),
                      Expanded(child: _body()),
                    ],
                  ),
                )
              else ...[
                Padding(
                  padding: pageInsets(context, top: 0, bottom: 0),
                  child: _catButton(),
                ),
                const SizedBox(height: 8),
                Expanded(child: _body()),
              ],
            ],
          )
        : Column(
            children: [
              const SizedBox(height: 24),
              _searchControls(),
              const SizedBox(height: 8),
              Expanded(child: _body()),
            ],
          );
    return Scaffold(
      backgroundColor: canBack ? bg : Colors.transparent,
      body: SafeArea(top: canBack, bottom: false, child: body),
    );
  }

  Widget _browseHeader(bool canBack) {
    // The desktop/TV shell already owns the page title. Compact layouts do
    // not render that command bar, while pushed category routes need their
    // own back/title context, so only those surfaces render a catalog title.
    final showTitle = canBack || !widget.shellOwnsTitle || !isWide(context);
    return Padding(
      padding: pageInsets(context, top: 14, bottom: 0),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          if (canBack)
            Padding(
              padding: const EdgeInsets.only(right: 2),
              child: IconButton(
                autofocus: true,
                onPressed: () => Navigator.of(context).maybePop(),
                icon: Icon(Icons.arrow_back_rounded, color: textHi),
              ),
            ),
          Expanded(
            child: showTitle
                ? Text(
                    widget.initialCategoryName ?? _sectionTitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: kPageTitle(),
                  )
                : const SizedBox.shrink(),
          ),
          const SizedBox(width: 12),
          if (_hasMultipleSources) ...[
            _sourceButton(compactLabel: !isWide(context)),
            const SizedBox(width: 8),
          ],
          _sortButton(),
          if (_section == 'live' && _epgEnabled) ...[
            const SizedBox(width: 8),
            OutlinedButton.icon(
              focusNode: _guideFocus,
              onPressed: (_liveByCat[_cat]?.isNotEmpty ?? false)
                  ? _openGuide
                  : null,
              icon: const Icon(Icons.calendar_view_week_rounded, size: 18),
              label: const Text('Guide'),
            ),
          ],
        ],
      ),
    );
  }

  // ---- pieces ----
  Widget _searchField() => SearchField(
    hint: 'Search movies, series, channels…',
    controller: _ctrl,
    focusNode: _searchFocus,
    onChanged: _onQueryChanged,
    onSubmitted: _onQuerySubmitted,
    trailing: _q.isNotEmpty
        ? RemoteTap(
            semanticLabel: 'Clear search',
            focusRadius: 18,
            onTap: () => _changeResults(() {
              _queryTimer?.cancel();
              _q = '';
              _ctrl.clear();
              _searchFocus.requestFocus();
            }),
            child: Padding(
              padding: const EdgeInsets.all(8),
              child: Icon(Icons.close_rounded, color: subtle, size: 20),
            ),
          )
        : null,
  );

  Widget _searchControls() {
    return LayoutBuilder(
      builder: (context, constraints) {
        final filters = _section != 'all';
        final roomy = constraints.maxWidth >= 1180;
        final medium = constraints.maxWidth >= 720;

        if (roomy) {
          return Padding(
            padding: pageInsets(context, top: 0, bottom: 0),
            child: Row(
              children: [
                Expanded(child: _searchField()),
                const SizedBox(width: 14),
                SizedBox(width: 332, child: _sectionChips()),
                if (filters) ...[
                  const SizedBox(width: 12),
                  SizedBox(width: 220, child: _catButton()),
                  if (_hasMultipleSources) ...[
                    const SizedBox(width: 8),
                    _sourceButton(compactLabel: true),
                  ],
                  const SizedBox(width: 8),
                  _sortButton(),
                ] else if (_hasMultipleSources) ...[
                  const SizedBox(width: 8),
                  _sourceButton(compactLabel: true),
                ],
              ],
            ),
          );
        }

        return Padding(
          padding: pageInsets(context, top: 0, bottom: 0),
          child: Column(
            children: [
              _searchField(),
              const SizedBox(height: 10),
              if (medium)
                Row(
                  children: [
                    Expanded(child: _sectionChips()),
                    if (filters) ...[
                      const SizedBox(width: 10),
                      SizedBox(width: 220, child: _catButton()),
                      if (_hasMultipleSources) ...[
                        const SizedBox(width: 8),
                        _sourceButton(compactLabel: true),
                      ],
                      const SizedBox(width: 8),
                      _sortButton(),
                    ] else if (_hasMultipleSources) ...[
                      const SizedBox(width: 8),
                      _sourceButton(compactLabel: true),
                    ],
                  ],
                )
              else ...[
                _sectionChips(),
                if (!filters && _hasMultipleSources) ...[
                  const SizedBox(height: 10),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: _sourceButton(),
                  ),
                ],
                if (filters) ...[
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Expanded(child: _catButton()),
                      if (_hasMultipleSources) ...[
                        const SizedBox(width: 8),
                        _sourceButton(compactLabel: true),
                      ],
                      const SizedBox(width: 8),
                      _sortButton(),
                    ],
                  ),
                ],
              ],
            ],
          ),
        );
      },
    );
  }

  Widget _sectionChips() {
    const items = [
      (id: 'all', label: 'All'),
      (id: 'movie', label: 'Movies'),
      (id: 'series', label: 'Series'),
      (id: 'live', label: 'Live'),
    ];
    return SizedBox(
      height: 36,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: EdgeInsets.zero,
        shrinkWrap: true,
        itemCount: items.length,
        separatorBuilder: (_, __) => const SizedBox(width: 8),
        itemBuilder: (_, i) {
          final sel = _section == items[i].id;
          return RemoteTap(
            focusNode: _sectionFocus[i],
            onKeyEvent: (_, event) => _moveSectionFocus(i, event),
            onFocusChange: (focused) {
              if (focused && !sel) {
                _selectSection(items[i].id);
              }
            },
            onTap: () => _selectSection(items[i].id),
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 200),
              alignment: Alignment.center,
              padding: const EdgeInsets.symmetric(horizontal: 18),
              decoration: BoxDecoration(
                color: sel ? accent : surfaceHi.withValues(alpha: 0.5),
                borderRadius: BorderRadius.circular(lumenCorner(13)),
                border: Border.all(color: sel ? Colors.transparent : line),
              ),
              child: Text(
                items[i].label,
                style: TextStyle(
                  fontWeight: FontWeight.w500,
                  fontSize: 13,
                  color: sel ? onAccent : muted,
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  static const _sortLabels = {
    'default': 'Default',
    'az': 'A–Z',
    'za': 'Z–A',
    'rating': 'Top rated',
    'recent': 'Recently added',
    'year': 'Newest',
  };

  Widget _sourceButton({bool compactLabel = false}) {
    String? selected;
    for (final source in _sources) {
      if (source.$1 == _sourceScope) {
        selected = source.$2;
        break;
      }
    }
    return FocusableActionDetector(
      focusNode: _sourceFocus,
      shortcuts: const <ShortcutActivator, Intent>{
        SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.numpadEnter): ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.select): ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.gameButtonA): ActivateIntent(),
      },
      actions: <Type, Action<Intent>>{
        ActivateIntent: CallbackAction<ActivateIntent>(
          onInvoke: (_) {
            _sourceMenuKey.currentState?.showButtonMenu();
            return null;
          },
        ),
      },
      child: ExcludeFocus(
        child: PopupMenuButton<String>(
          key: _sourceMenuKey,
          tooltip: 'Filter by service',
          color: surface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(lumenCorner(16)),
            side: BorderSide(color: line),
          ),
          onSelected: _selectSource,
          itemBuilder: (_) => [
            _sourceItem('all', 'All services'),
            for (final source in _sources) _sourceItem(source.$1, source.$2),
          ],
          child: AnimatedScale(
            scale: (lumenShowsNavigationFocus && _sourceFocus.hasFocus)
                ? activeFocusStyle.scale
                : 1,
            duration: const Duration(milliseconds: 130),
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 130),
              padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 11),
              decoration: BoxDecoration(
                color: (lumenShowsNavigationFocus && _sourceFocus.hasFocus)
                    ? accent.withValues(alpha: .22)
                    : surfaceHi.withValues(alpha: .6),
                borderRadius: BorderRadius.circular(lumenCorner(13)),
                border: Border.all(
                  color: (lumenShowsNavigationFocus && _sourceFocus.hasFocus)
                      ? accentInk
                      : line,
                  width: (lumenShowsNavigationFocus && _sourceFocus.hasFocus)
                      ? activeFocusStyle.ringWidth
                      : 1,
                ),
                boxShadow: (lumenShowsNavigationFocus && _sourceFocus.hasFocus)
                    ? lumenFocusShadows(accentInk)
                    : null,
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.dns_outlined, size: 18, color: accentInk),
                  if (!compactLabel) ...[
                    const SizedBox(width: 6),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 140),
                      child: Text(
                        selected ?? 'All services',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontWeight: FontWeight.w500,
                          fontSize: 13,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  PopupMenuItem<String> _sourceItem(String value, String label) =>
      PopupMenuItem(
        value: value,
        child: Row(
          children: [
            Icon(
              _sourceScope == value ? Icons.check_rounded : Icons.dns_outlined,
              color: _sourceScope == value ? accentInk : muted,
              size: 18,
            ),
            const SizedBox(width: 10),
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: textHi,
                  fontWeight: _sourceScope == value
                      ? FontWeight.w600
                      : FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
      );

  // Sort → an anchored dropdown menu (not a bottom sheet).
  Widget _sortButton() {
    final entries = _sortLabels.entries
        .where(
          (e) =>
              !(_section == 'live' &&
                  (e.key == 'rating' || e.key == 'recent' || e.key == 'year')),
        )
        .toList();
    return FocusableActionDetector(
      focusNode: _sortFocus,
      shortcuts: const <ShortcutActivator, Intent>{
        SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.numpadEnter): ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.select): ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.accept): ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.execute): ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.gameButtonA): ActivateIntent(),
      },
      actions: <Type, Action<Intent>>{
        ActivateIntent: CallbackAction<ActivateIntent>(
          onInvoke: (_) {
            _sortMenuKey.currentState?.showButtonMenu();
            return null;
          },
        ),
      },
      child: ExcludeFocus(
        child: PopupMenuButton<String>(
          key: _sortMenuKey,
          tooltip: 'Sort',
          color: surface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(lumenCorner(16)),
            side: BorderSide(color: line),
          ),
          onSelected: (v) => _changeResults(() => _sort = v),
          itemBuilder: (_) => [
            for (final e in entries)
              PopupMenuItem(
                value: e.key,
                child: Row(
                  children: [
                    Icon(
                      _sort == e.key ? Icons.check_rounded : Icons.sort_rounded,
                      color: _sort == e.key ? accentInk : muted,
                      size: 18,
                    ),
                    const SizedBox(width: 10),
                    Text(
                      e.value,
                      style: TextStyle(
                        fontWeight: _sort == e.key
                            ? FontWeight.w600
                            : FontWeight.w600,
                        color: textHi,
                      ),
                    ),
                  ],
                ),
              ),
          ],
          child: AnimatedScale(
            scale: (lumenShowsNavigationFocus && _sortFocus.hasFocus)
                ? activeFocusStyle.scale
                : 1,
            duration: const Duration(milliseconds: 130),
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 130),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
              decoration: BoxDecoration(
                color: (lumenShowsNavigationFocus && _sortFocus.hasFocus)
                    ? accent.withValues(alpha: .22)
                    : surfaceHi.withValues(alpha: 0.6),
                borderRadius: BorderRadius.circular(lumenCorner(13)),
                border: Border.all(
                  color: (lumenShowsNavigationFocus && _sortFocus.hasFocus)
                      ? accentInk
                      : line,
                  width: (lumenShowsNavigationFocus && _sortFocus.hasFocus)
                      ? activeFocusStyle.ringWidth
                      : 1,
                ),
                boxShadow: (lumenShowsNavigationFocus && _sortFocus.hasFocus)
                    ? lumenFocusShadows(accentInk)
                    : null,
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.swap_vert_rounded,
                    size: 18,
                    color: _sort == 'default' ? muted : accentInk,
                  ),
                  const SizedBox(width: 6),
                  Text(
                    !isWide(context) || _sort == 'default'
                        ? 'Sort'
                        : _sortLabels[_sort]!,
                    style: TextStyle(
                      fontWeight: FontWeight.w500,
                      fontSize: 13,
                      color: _sort == 'default' ? textHi : accentInk,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  // Category → anchored dropdown (used on mobile / search mode). No bottom sheet.
  Widget _catButton() {
    return FocusableActionDetector(
      focusNode: _categoryButtonFocus,
      shortcuts: const <ShortcutActivator, Intent>{
        SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.numpadEnter): ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.select): ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.accept): ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.execute): ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.gameButtonA): ActivateIntent(),
      },
      actions: <Type, Action<Intent>>{
        ActivateIntent: CallbackAction<ActivateIntent>(
          onInvoke: (_) {
            _categoryMenuKey.currentState?.showButtonMenu();
            return null;
          },
        ),
      },
      child: ExcludeFocus(
        child: PopupMenuButton<String>(
          key: _categoryMenuKey,
          tooltip: 'Category',
          color: surface,
          constraints: const BoxConstraints(minWidth: 260, maxHeight: 460),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(lumenCorner(16)),
            side: BorderSide(color: line),
          ),
          onSelected: (v) => _selectCategory(v, restoreCategoryFocus: false),
          itemBuilder: (_) => [
            _catItem('all', 'All categories'),
            for (final c in _curCats) _catItem(c.id, c.name),
          ],
          child: AnimatedScale(
            scale: (lumenShowsNavigationFocus && _categoryButtonFocus.hasFocus)
                ? activeFocusStyle.scale
                : 1,
            duration: const Duration(milliseconds: 130),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              decoration: BoxDecoration(
                color:
                    (lumenShowsNavigationFocus && _categoryButtonFocus.hasFocus)
                    ? accent.withValues(alpha: .22)
                    : surfaceHi.withValues(alpha: 0.6),
                borderRadius: BorderRadius.circular(lumenCorner(13)),
                border: Border.all(
                  color:
                      (lumenShowsNavigationFocus &&
                          _categoryButtonFocus.hasFocus)
                      ? accentInk
                      : line,
                  width:
                      (lumenShowsNavigationFocus &&
                          _categoryButtonFocus.hasFocus)
                      ? activeFocusStyle.ringWidth
                      : 1,
                ),
                boxShadow:
                    (lumenShowsNavigationFocus && _categoryButtonFocus.hasFocus)
                    ? lumenFocusShadows(accentInk)
                    : null,
              ),
              child: Row(
                children: [
                  Icon(Icons.category_rounded, size: 18, color: accentInk),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      _catLabel,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontWeight: FontWeight.w500,
                        fontSize: 13,
                      ),
                    ),
                  ),
                  Icon(Icons.expand_more_rounded, color: muted, size: 20),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  PopupMenuItem<String> _catItem(String id, String name) {
    final sel = _cat == id;
    return PopupMenuItem(
      value: id,
      child: Row(
        children: [
          if (sel)
            Icon(Icons.check_rounded, color: accentInk, size: 18)
          else
            const SizedBox(width: 18),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontWeight: sel ? FontWeight.w600 : FontWeight.w600,
                color: sel ? textHi : muted,
              ),
            ),
          ),
        ],
      ),
    );
  }

  // Desktop browse: a persistent category list beside the grid (no sheet).
  Widget _catSidebar() {
    final cats = <(String, String)>[
      ('all', 'All categories'),
      for (final c in _curCats) (c.id, c.name),
    ];
    return FocusScope(
      node: _categoryScope,
      child: FocusTraversalGroup(
        policy: WidgetOrderTraversalPolicy(),
        child: Container(
          width: 240,
          decoration: BoxDecoration(
            border: Border(right: BorderSide(color: line)),
          ),
          child: ListView.builder(
            controller: _categoryScroll,
            key: PageStorageKey(
              'categories:${widget.client.catalogScope}:$_section:$_sourceScope',
            ),
            padding: const EdgeInsets.fromLTRB(12, 2, 12, 24),
            itemCount: cats.length + 1,
            itemBuilder: (context, index) {
              if (index == 0) {
                return Padding(
                  padding: const EdgeInsets.fromLTRB(12, 6, 12, 10),
                  child: Text('CATEGORIES', style: kSection()),
                );
              }
              final categoryIndex = index - 1;
              return _catTile(
                cats[categoryIndex].$1,
                cats[categoryIndex].$2,
                onKeyEvent: (_, event) =>
                    _moveCategoryFocus(cats, categoryIndex, event),
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _catTile(
    String id,
    String name, {
    FocusOnKeyEventCallback? onKeyEvent,
  }) {
    final sel = _cat == id;
    return FocusableTap(
      focusNode: _categoryFocusNode(id),
      onKeyEvent: onKeyEvent,
      onFocusChange: (focused) {
        if (focused && !sel) _selectCategoryAfterFocusSettles(id);
      },
      onTap: () => _selectCategory(id),
      builder: (context, active) => AnimatedContainer(
        duration: const Duration(milliseconds: 140),
        margin: const EdgeInsets.symmetric(vertical: 2),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
        decoration: BoxDecoration(
          color: sel
              ? accent.withValues(alpha: 0.16)
              : (active
                    ? surfaceHi.withValues(alpha: 0.7)
                    : Colors.transparent),
          borderRadius: BorderRadius.circular(lumenCorner(12)),
        ),
        child: Row(
          children: [
            AnimatedContainer(
              duration: const Duration(milliseconds: 140),
              width: 3,
              height: sel ? 16 : 0,
              decoration: BoxDecoration(
                color: accentInk,
                borderRadius: BorderRadius.circular(lumenCorner(2)),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontWeight: sel ? FontWeight.w600 : FontWeight.w600,
                  fontSize: 14,
                  color: sel ? textHi : muted,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _body() {
    final q = _q.trim();

    if (_section == 'all') {
      if (q.isEmpty) {
        _visibleSearchGroups = const [];
        return _prompt();
      }
      // Each media type queries only its first matching page. Providers that
      // lack a whole-catalog endpoint are imported into SQLite once, then all
      // subsequent searches stay local and paged.
      // Movie search gets the provider queue first. A number of panels have a
      // very slow whole-catalog endpoint; starting all three media types at
      // once lets those requests occupy every network slot and delays the
      // title the user is waiting for. Secondary types begin as soon as the
      // first movie page settles and do not block its rendering.
      _ensure('movie', 'all');
      final movies = _has('movie', 'all') || _canShowStale('movie', 'all')
          ? _movieByCat['all']
          : null;
      if (movies != null) {
        _ensure('series', 'all');
        _ensure('live', 'all');
      }
      final series = _has('series', 'all') || _canShowStale('series', 'all')
          ? _seriesByCat['all']
          : null;
      final live = _has('live', 'all') || _canShowStale('live', 'all')
          ? _liveByCat['all']
          : null;
      final loading = movies == null || series == null || live == null;
      final mr = (movies ?? [])
          .where(_isVisibleItem)
          .take(18)
          .map(_movie)
          .toList();
      final sr = (series ?? [])
          .where(_isVisibleItem)
          .take(18)
          .map(_ser)
          .toList();
      final liveResults = (live ?? []).where(_isVisibleItem).take(18).toList();
      final livePlaylist = liveResults.map(_liveItem).toList();
      final lr = liveResults
          .asMap()
          .entries
          .map(
            (entry) => _Res(
              entry.value.name,
              entry.value.effectiveIcon,
              0,
              '',
              true,
              (_) => PlaybackController.instance.open(livePlaylist, entry.key),
              fallbackImage: entry.value.fallbackIcon,
              favoriteRef: _liveRef(entry.value),
              liveStreamId: entry.value.streamId,
            ),
          )
          .toList();
      if (!loading && mr.isEmpty && sr.isEmpty && lr.isEmpty) {
        _visibleSearchGroups = const [];
        return _empty('No results for “$_q”.');
      }
      final groups = <({String id, String title, List<_Res> items})>[
        if (mr.isNotEmpty) (id: 'movie', title: 'Movies', items: mr),
        if (sr.isNotEmpty) (id: 'series', title: 'Series', items: sr),
        if (lr.isNotEmpty) (id: 'live', title: 'Channels', items: lr),
      ];
      _visibleSearchGroups = [for (final group in groups) group.id];
      for (final group in groups) {
        _ensureSearchResultFocusNodes(group.id, group.items.length);
      }
      _resumePendingSearchFocus();
      return ListView(
        padding: EdgeInsets.only(top: 12, bottom: pageScrollBottom(context)),
        children: [
          if (movies == null)
            _loadingSearchGroup('Movies', live: false)
          else if (mr.isNotEmpty)
            _group('movie', 'Movies', mr),
          if (series == null)
            _loadingSearchGroup('Series', live: false)
          else if (sr.isNotEmpty)
            _group('series', 'Series', sr),
          if (live == null)
            _loadingSearchGroup('Channels', live: true)
          else if (lr.isNotEmpty)
            _group('live', 'Channels', lr),
        ],
      );
    }

    // specific section — fetch the selected category directly
    _visibleSearchGroups = const [];
    final live = _section == 'live';
    if (_browse && !_curCatsReady) return GridLoading(channel: live);
    final catId = _cat;
    _ensure(_section, catId);
    final loaded = _has(_section, catId);
    final showingStale = _canShowStale(_section, catId);
    final pageKey = _pageKey(_section, catId);
    final chans = live
        ? (_liveByCat[catId] ?? const <LiveStream>[])
              .where(_isVisibleItem)
              .toList(growable: false)
        : const <LiveStream>[];
    List<_Res> items;
    if (_section == 'movie') {
      items = (_movieByCat[catId] ?? const [])
          .where(_isVisibleItem)
          .map(_movie)
          .toList();
    } else if (_section == 'series') {
      items = (_seriesByCat[catId] ?? const [])
          .where(_isVisibleItem)
          .map(_ser)
          .toList();
    } else {
      // build a shared channel playlist so the player can zap next/previous
      final pl = chans.map(_liveItem).toList();
      items = chans
          .asMap()
          .entries
          .map(
            (e) => _Res(
              e.value.name,
              e.value.effectiveIcon,
              0,
              '',
              true,
              (_) => PlaybackController.instance.open(pl, e.key),
              fallbackImage: e.value.fallbackIcon,
              favoriteRef: _liveRef(e.value),
              liveStreamId: e.value.streamId,
              sourceLabel: e.value.sourceLabel,
            ),
          )
          .toList();
    }

    if (!loaded && !showingStale) return GridLoading(channel: live);
    final more = _hasMore[pageKey] ?? false;
    if (items.isEmpty && more) {
      // A page can consist entirely of hidden categories or another source.
      // With no tiles there is no scroll event to request the next page.
      _loadNext(_section, catId);
      return GridLoading(channel: live);
    }
    if (items.isEmpty) {
      return _empty(q.isEmpty ? 'Nothing here.' : 'No results for “$_q”.');
    }

    final showEpg = live && _epgEnabled;
    return LayoutBuilder(
      builder: (context, constraints) {
        final columns = gridColumns(
          constraints.maxWidth,
          tile: live ? 150 : 136,
        );
        final tileWidth =
            (constraints.maxWidth -
                2 * pageGutter(context) -
                ((columns - 1) * 13)) /
            columns;
        final rowExtent = tileWidth / (live ? 0.70 : 0.66) + 20;
        _gridColumns = columns;
        _gridRowExtent = rowExtent;
        _visibleGridItems = items.length;
        _renderedGridLocation = _gridLocation;
        _ensureGridFocusNodes(items.length);
        _resumePendingGridFocus();
        return NotificationListener<ScrollNotification>(
          onNotification: (notification) {
            if (more && notification.metrics.extentAfter < 900) {
              _loadNext(_section, catId);
            }
            if (showEpg && notification.metrics.axis == Axis.vertical) {
              final firstRow = (notification.metrics.pixels / rowExtent)
                  .floor()
                  .clamp(0, math.max(0, (chans.length / columns).ceil() - 1));
              final visibleRows =
                  (notification.metrics.viewportDimension / rowExtent).ceil() +
                  2;
              final start = (firstRow * columns - 4)
                  .clamp(0, chans.length)
                  .toInt();
              final end = ((firstRow + visibleRows) * columns + 4)
                  .clamp(start, chans.length)
                  .toInt();
              unawaited(_epg.primeVisible(chans.sublist(start, end)));
            }
            return false;
          },
          child: FocusScope(
            node: _gridScope,
            child: FocusTraversalGroup(
              policy: WidgetOrderTraversalPolicy(),
              child: GridView.builder(
                controller: _gridScroll,
                key: PageStorageKey(
                  'catalog:${widget.client.catalogScope}:'
                  '$_section:$_sourceScope:$catId:$_sort:$q',
                ),
                padding: pageInsets(
                  context,
                  top: 12,
                  bottom: pageScrollBottom(context),
                ),
                gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: columns,
                  // A channel tile is square artwork plus its label. At three
                  // columns on a phone, .82 left less room than the label's
                  // actual line box and produced a repeating 1.5px overflow.
                  childAspectRatio: live ? 0.70 : 0.66,
                  crossAxisSpacing: 13,
                  mainAxisSpacing: 20,
                ),
                itemCount: items.length + (more ? 1 : 0),
                itemBuilder: (_, i) {
                  if (i == items.length) {
                    return Center(
                      child: SizedBox(
                        width: 28,
                        height: 28,
                        child: CircularProgressIndicator(
                          strokeWidth: 2.5,
                          color: accentInk,
                        ),
                      ),
                    );
                  }
                  return live
                      ? ChannelCard(
                          focusNode: _gridFocus[i],
                          onFocusChange: (focused) {
                            if (focused) {
                              _lastGridIndex = i;
                              if (showEpg) {
                                unawaited(_epg.primeChannel(chans[i]));
                              }
                            }
                          },
                          onKeyEvent: (_, event) => _moveGridFocus(
                            i,
                            event,
                            itemCount: items.length,
                            columns: columns,
                            rowExtent: rowExtent,
                          ),
                          name: items[i].name,
                          logo: items[i].image,
                          backupLogo: items[i].fallbackImage,
                          favoriteRef: items[i].favoriteRef,
                          sourceLabel: items[i].sourceLabel,
                          nowTitle: showEpg
                              ? _epg.nowNextFor(chans[i].streamId).now?.title ??
                                    ''
                              : '',
                          nextTitle: showEpg
                              ? _epg
                                        .nowNextFor(chans[i].streamId)
                                        .next
                                        ?.title ??
                                    ''
                              : '',
                          programmeProgress: showEpg
                              ? _epgProgress(
                                  _epg.nowNextFor(chans[i].streamId).now,
                                )
                              : null,
                          index: i,
                          onTap: () => items[i].onTap(_gridFocus[i]),
                        )
                      : PosterCard(
                          focusNode: _gridFocus[i],
                          onFocusChange: (focused) {
                            if (focused) _lastGridIndex = i;
                          },
                          onKeyEvent: (_, event) => _moveGridFocus(
                            i,
                            event,
                            itemCount: items.length,
                            columns: columns,
                            rowExtent: rowExtent,
                          ),
                          name: items[i].name,
                          image: items[i].image,
                          rating: items[i].rating,
                          subtitle: items[i].subtitle,
                          index: i,
                          onTap: () => items[i].onTap(_gridFocus[i]),
                        );
                },
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _group(String id, String title, List<_Res> items) {
    final focusNodes = _searchResultFocus[id]!;
    final showEpg = _epgEnabled;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: pageInsets(context, top: 18, bottom: 12),
          child: Text(
            '$title  ·  ${items.length}',
            style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
          ),
        ),
        SizedBox(
          height: posterShelfHeight(live: items.first.live),
          child: ListView.separated(
            controller: _searchShelfScroll[id],
            scrollDirection: Axis.horizontal,
            padding: pageInsets(context, top: 0, bottom: 0),
            itemCount: items.length,
            separatorBuilder: (_, __) => const SizedBox(width: 14),
            itemBuilder: (_, i) => SizedBox(
              width: kPosterW,
              child: items[i].live
                  ? ChannelCard(
                      focusNode: focusNodes[i],
                      onKeyEvent: (_, event) =>
                          _moveSearchResultFocus(id, i, event),
                      name: items[i].name,
                      logo: items[i].image,
                      backupLogo: items[i].fallbackImage,
                      favoriteRef: items[i].favoriteRef,
                      sourceLabel: items[i].sourceLabel,
                      nowTitle: showEpg
                          ? _epg.nowNextFor(items[i].liveStreamId).now?.title ??
                                ''
                          : '',
                      nextTitle: showEpg
                          ? _epg
                                    .nowNextFor(items[i].liveStreamId)
                                    .next
                                    ?.title ??
                                ''
                          : '',
                      programmeProgress: showEpg
                          ? _epgProgress(
                              _epg.nowNextFor(items[i].liveStreamId).now,
                            )
                          : null,
                      index: i,
                      onTap: () => items[i].onTap(focusNodes[i]),
                    )
                  : PosterCard(
                      focusNode: focusNodes[i],
                      onKeyEvent: (_, event) =>
                          _moveSearchResultFocus(id, i, event),
                      name: items[i].name,
                      image: items[i].image,
                      rating: items[i].rating,
                      subtitle: items[i].subtitle,
                      index: i,
                      onTap: () => items[i].onTap(focusNodes[i]),
                    ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _loadingSearchGroup(String title, {required bool live}) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Padding(
        padding: pageInsets(context, top: 18, bottom: 12),
        child: Row(
          children: [
            Text(
              title,
              style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
            ),
            const SizedBox(width: 10),
            SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(
                strokeWidth: 2.2,
                color: accentInk,
              ),
            ),
            const SizedBox(width: 7),
            Text(
              'Loading',
              style: TextStyle(
                color: muted,
                fontSize: 13,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
      SizedBox(
        height: posterShelfHeight(live: live),
        child: const Align(
          alignment: Alignment.topLeft,
          child: Padding(
            padding: EdgeInsets.fromLTRB(18, 16, 0, 0),
            child: SizedBox.shrink(),
          ),
        ),
      ),
    ],
  );

  Widget _prompt() => Center(
    child: Text(
      'Type a movie, series, or channel name',
      textAlign: TextAlign.center,
      style: TextStyle(color: subtle, fontSize: 14),
    ),
  );

  Widget _empty(String msg) => Center(
    child: Text(msg, style: TextStyle(color: subtle)),
  );
}
