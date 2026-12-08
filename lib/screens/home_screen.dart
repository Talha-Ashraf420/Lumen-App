import 'package:flutter/material.dart';
import 'package:flutter_animate/flutter_animate.dart';
import 'package:flutter/services.dart';
import 'dart:async';
import '../catalog_cache.dart';
import '../catalog_organization.dart';
import '../device_profile.dart';
import '../focus_return.dart';
import '../home_config.dart';
import '../library.dart';
import '../models.dart';
import '../playback.dart';
import '../refresh.dart';
import '../responsive.dart';
import '../theme.dart';
import '../tmdb.dart';
import '../widgets.dart';
import '../xtream.dart';
import 'movie_detail_screen.dart';
import 'search_screen.dart';
import 'series_detail_screen.dart';
import 'customize_home_screen.dart';

String _year(String s) => RegExp(r'(19|20)\d{2}').firstMatch(s)?.group(0) ?? '';

const _spotlightSize = 8;

/// When the combined feed is sparse, sample recent categories across sources
/// without scheduling a request for every category on Home.
List<Category> _spotlightBuckets(List<Category> categories) {
  final recentName = RegExp(
    r'\b(latest|new|recent|premieres?|arrivals?)\b',
    caseSensitive: false,
  );
  final ordered = [
    ...categories.where((c) => recentName.hasMatch(c.name)),
    ...categories.where((c) => !recentName.hasMatch(c.name)),
  ];
  final sources = <String>{};
  final prioritized = {
    for (final c in ordered)
      if (sources.add(c.sourceScope)) c,
    ...ordered,
  };
  return prioritized.take(3).toList();
}

/// Strip provider filename cruft from a title — year, quality tags, dots — so
/// the hero shows a clean name (e.g. "Soul (2020).(4K)" → "Soul").
String _clean(String s) {
  var t = s;
  t = t.replaceAll(RegExp(r'\((?:19|20)\d{2}\)'), ''); // (2020)
  t = t.replaceAll(
    RegExp(
      r'\b(?:4K|UHD|FHD|HD|SD|HQ|1080p|720p|2160p|HEVC|x26[45]|DV|HDR)\b',
      caseSensitive: false,
    ),
    '',
  );
  t = t.replaceAll(RegExp(r'[._]+'), ' '); // dots/underscores → space
  t = t.replaceAll(
    RegExp(r'\(\s*\)|\[\s*\]'),
    '',
  ); // empty brackets left behind
  t = t.replaceAll(RegExp(r'\s{2,}'), ' ').trim();
  t = t.replaceAll(RegExp(r'[-|·•:]\s*$'), '').trim(); // trailing separators
  return t.isEmpty ? s : t;
}

List<VodStream> homeSpotlightMovies(Iterable<VodStream> candidates) {
  final ids = <int>{};
  final titles = <(String, String)>{};
  return [
    for (final m in moviesRecentlyAdded(candidates))
      if (m.name.trim().isNotEmpty &&
          ids.add(m.streamId) &&
          titles.add((_clean(m.name).toLowerCase(), _year(m.name))))
        m,
  ].take(_spotlightSize).toList(growable: false);
}

class HomeScreen extends StatefulWidget {
  final XtreamClient client;
  final VoidCallback onBrowse;
  final FocusNode? entryFocusNode;

  /// Test seam for exercising refresh transitions without opening the
  /// persistent catalog database. Production callers always use the shared
  /// cached provider loader below.
  final Future<List<Category>> Function()? categoryLoader;

  const HomeScreen({
    super.key,
    required this.client,
    required this.onBrowse,
    this.entryFocusNode,
    this.categoryLoader,
  });
  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen>
    with AutomaticKeepAliveClientMixin {
  late Future<_HomeData> _future;
  _HomeData? _visibleData;
  int _loadGeneration = 0;
  int _shelfRefresh = 0;
  Timer? _catalogRevisionDebounce;
  final Map<String, FocusNode> _continueFocus = <String, FocusNode>{};
  final Map<String, FocusNode> _channelFocus = <String, FocusNode>{};

  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    _beginLoad();
    contentRefresh.addListener(_onRefresh);
    CatalogCache.instance.revision.addListener(_onCatalogRevision);
    CatalogOrganizationStore.instance.revision.addListener(
      _onHomeConfigChanged,
    );
    HomeConfig.instance.addListener(_onHomeConfigChanged);
  }

  @override
  void dispose() {
    _catalogRevisionDebounce?.cancel();
    contentRefresh.removeListener(_onRefresh);
    CatalogCache.instance.revision.removeListener(_onCatalogRevision);
    CatalogOrganizationStore.instance.revision.removeListener(
      _onHomeConfigChanged,
    );
    HomeConfig.instance.removeListener(_onHomeConfigChanged);
    for (final node in [..._continueFocus.values, ..._channelFocus.values]) {
      node.dispose();
    }
    super.dispose();
  }

  void _onCatalogRevision() {
    _catalogRevisionDebounce?.cancel();
    // One provider refresh may update categories and several item buckets in
    // quick succession. Coalesce those notifications into one quiet upgrade
    // instead of remounting Home repeatedly and flashing its artwork.
    _catalogRevisionDebounce = Timer(const Duration(milliseconds: 350), () {
      if (!mounted) return;
      setState(_beginLoad);
    });
  }

  void _onRefresh() {
    if (!mounted) return;
    // Keep the currently rendered catalogs in place while fresh data arrives.
    // Pull-to-refresh should feel like an in-place update, not a cold launch.
    setState(() {
      _shelfRefresh++;
      _beginLoad();
    });
  }

  void _onHomeConfigChanged() {
    if (mounted) setState(_beginLoad);
  }

  Future<void> _pullRefresh() async {
    refreshContent(); // clears caches + bumps the notifier (reloads _future)
    await _future;
  }

  Future<_HomeData> _loadHome() async {
    final categoryLoader = widget.categoryLoader;
    final selected = List<ShelfRef>.of(HomeConfig.instance.shelves);
    final client = widget.client;
    final cache = CatalogCache.instance;
    Future<List<Category>> retainOnFailure(
      Future<List<Category>> pending,
      String type,
    ) => pending.catchError((_) {
      if (type == 'movie') return _visibleData?.vodCats ?? <Category>[];
      return [
        for (final shelf in _visibleData?.shelves ?? const <ShelfRef>[])
          if (shelf.type == type) Category(shelf.id, shelf.name),
      ];
    });
    // Start only the selected catalog kinds together instead of adding their
    // provider latency one after another on a combined account.
    final categoryLists = await Future.wait<List<Category>>([
      retainOnFailure(
        categoryLoader != null
            ? categoryLoader()
            : client.supportsMovieCatalog
            ? cache.vod(client)
            : Future.value(<Category>[]),
        'movie',
      ),
      selected.any((s) => s.type == 'series')
          ? retainOnFailure(cache.series(client), 'series')
          : Future.value(<Category>[]),
      (!client.supportsMovieCatalog || selected.any((s) => s.type == 'live'))
          ? retainOnFailure(cache.live(client), 'live')
          : Future.value(<Category>[]),
    ]);
    final [rawVod, series, live] = categoryLists;
    final organization = await CatalogOrganizationStore.instance.load(
      client.creds,
    );
    final vod = rawVod
        .where((c) => !organization.isHidden('movie', c.id))
        .toList();
    final categories = {'movie': vod, 'series': series, 'live': live};
    final shelves = selected.isEmpty
        ? [
            for (final cat in (client.supportsMovieCatalog ? vod : live).take(
              2,
            ))
              ShelfRef(
                client.supportsMovieCatalog ? 'movie' : 'live',
                cat.id,
                cat.name,
              ),
          ]
        : [
            for (final shelf in selected)
              for (final cat in categories[shelf.type] ?? const <Category>[])
                if (cat.id == shelf.id) ShelfRef(shelf.type, cat.id, cat.name),
          ];
    return _HomeData(vod, shelves, isCustom: selected.isNotEmpty);
  }

  Future<List<VodStream>> _loadSpotlight(
    XtreamClient client,
    List<Category> categories,
  ) async {
    if (categories.isEmpty || !client.supportsMovieCatalog) return [];
    final allowed = categories.map((c) => c.id).toSet();
    final cache = CatalogCache.instance;
    final latest = await cache.recentHomeMovies(client, limit: 64);
    final picks = homeSpotlightMovies(
      latest.where((item) => allowed.contains(item.categoryId)),
    );
    if (picks.length == _spotlightSize ||
        !mounted ||
        !identical(widget.client, client)) {
      return picks;
    }
    final pages = await Future.wait([
      for (final category in _spotlightBuckets(categories))
        cache.vodPage(
          client,
          categoryId: category.id,
          limit: 16,
          sort: 'recent',
        ),
    ]);
    return homeSpotlightMovies([
      ...picks,
      for (final page in pages)
        ...page.items.where(
          (item) =>
              item.categoryId.isEmpty || allowed.contains(item.categoryId),
        ),
    ]);
  }

  void _beginLoad() {
    final generation = ++_loadGeneration;
    _future = _loadHome().then((data) {
      if (mounted && generation == _loadGeneration) {
        data.spotlight = _loadSpotlight(widget.client, data.vodCats);
        _visibleData = data;
      }
      return data;
    });
  }

  Future<void> _push(Widget w) async {
    await pushWithFocusReturn(context, w);
  }

  FocusNode _continueNode(String key) => _continueFocus.putIfAbsent(
    key,
    () => FocusNode(debugLabel: 'Continue watching $key'),
  );

  FocusNode _channelNode(String key) => _channelFocus.putIfAbsent(
    key,
    () => FocusNode(debugLabel: 'Recent channel $key'),
  );

  void _openProgress(Progress progress) {
    PlaybackController.instance.open([
      PlayerItem(
        progress.url,
        progress.title,
        progressKey: progress.key,
        poster: progress.poster,
        ext: progress.ext,
      ),
    ], 0);
  }

  void _openRecentChannel(MediaRef channel) {
    PlaybackController.instance.open([
      PlayerItem(
        channel.url,
        channel.name,
        isLive: true,
        poster: channel.image,
        httpHeaders: widget.client.streamHeaders(channel.id),
        favRef: channel,
      ),
    ], 0);
  }

  Future<void> _showContinueActions(Progress progress) async {
    final action = await showDialog<_ContinueAction>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(
          progress.title,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
        contentPadding: const EdgeInsets.fromLTRB(18, 12, 18, 18),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            _HistoryDialogOption(
              autofocus: true,
              icon: Icons.play_arrow_rounded,
              label: 'Resume',
              onTap: () => Navigator.pop(dialogContext, _ContinueAction.resume),
            ),
            _HistoryDialogOption(
              icon: Icons.replay_rounded,
              label: 'Start from beginning',
              onTap: () =>
                  Navigator.pop(dialogContext, _ContinueAction.restart),
            ),
            _HistoryDialogOption(
              icon: Icons.check_circle_outline_rounded,
              label: 'Mark as watched',
              onTap: () =>
                  Navigator.pop(dialogContext, _ContinueAction.watched),
            ),
            _HistoryDialogOption(
              icon: Icons.remove_circle_outline_rounded,
              label: 'Remove from row',
              onTap: () => Navigator.pop(dialogContext, _ContinueAction.remove),
            ),
          ],
        ),
      ),
    );
    if (!mounted || action == null) return;
    switch (action) {
      case _ContinueAction.resume:
        _openProgress(progress);
      case _ContinueAction.restart:
        Library.instance.clearProgress(progress.key);
        _openProgress(progress);
      case _ContinueAction.watched:
        Library.instance.markWatched(progress.key);
      case _ContinueAction.remove:
        Library.instance.clearProgress(progress.key);
    }
  }

  Future<void> _showChannelActions(MediaRef channel) async {
    final remove = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(channel.name, maxLines: 2, overflow: TextOverflow.ellipsis),
        contentPadding: const EdgeInsets.fromLTRB(18, 12, 18, 18),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            _HistoryDialogOption(
              autofocus: true,
              icon: Icons.play_arrow_rounded,
              label: 'Watch live',
              onTap: () => Navigator.pop(dialogContext, false),
            ),
            _HistoryDialogOption(
              icon: Icons.remove_circle_outline_rounded,
              label: 'Remove from recent channels',
              onTap: () => Navigator.pop(dialogContext, true),
            ),
          ],
        ),
      ),
    );
    if (!mounted || remove == null) return;
    if (remove) {
      Library.instance.removeRecent(channel.key);
    } else {
      _openRecentChannel(channel);
    }
  }

  Widget _historyRows() {
    final continuing = Library.instance.continueWatching();
    final channels = Library.instance.recent
        .where((item) => item.isLive && item.url.isNotEmpty)
        .take(16)
        .toList();
    if (continuing.isEmpty && channels.isEmpty) {
      return const SizedBox.shrink();
    }
    final cardWidth = DeviceProfile.isTelevision ? 310.0 : 260.0;
    final cardHeight = DeviceProfile.isTelevision ? 112.0 : 96.0;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (continuing.isNotEmpty) ...[
          const Padding(
            padding: EdgeInsets.only(top: 24),
            child: SectionHeader(title: 'Continue watching'),
          ),
          SizedBox(
            height: cardHeight + 16,
            child: HorizontalShelfViewport(
              key: const ValueKey('home-continue-watching-viewport'),
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                clipBehavior: Clip.none,
                padding: EdgeInsets.symmetric(
                  horizontal: pageGutter(context),
                  vertical: 8,
                ),
                itemCount: continuing.length,
                separatorBuilder: (_, _) =>
                    SizedBox(width: DeviceProfile.isTelevision ? 16 : 14),
                itemBuilder: (_, i) => _ContinueWatchingCard(
                  key: ValueKey(continuing[i].key),
                  progress: continuing[i],
                  index: i,
                  width: cardWidth,
                  height: cardHeight,
                  focusNode: _continueNode(continuing[i].key),
                  onTap: () => _openProgress(continuing[i]),
                  onLongPress: () => _showContinueActions(continuing[i]),
                ),
              ),
            ),
          ),
        ],
        if (channels.isNotEmpty) ...[
          const Padding(
            padding: EdgeInsets.only(top: 24),
            child: SectionHeader(title: 'Recent channels'),
          ),
          SizedBox(
            height: cardHeight + 16,
            child: HorizontalShelfViewport(
              key: const ValueKey('home-recent-channels-viewport'),
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                clipBehavior: Clip.none,
                padding: EdgeInsets.symmetric(
                  horizontal: pageGutter(context),
                  vertical: 8,
                ),
                itemCount: channels.length,
                separatorBuilder: (_, _) =>
                    SizedBox(width: DeviceProfile.isTelevision ? 16 : 14),
                itemBuilder: (_, i) => _RecentChannelCard(
                  key: ValueKey(channels[i].key),
                  item: channels[i],
                  index: i,
                  width: cardWidth,
                  height: cardHeight,
                  focusNode: _channelNode(channels[i].key),
                  onTap: () => _openRecentChannel(channels[i]),
                  onLongPress: () => _showChannelActions(channels[i]),
                ),
              ),
            ),
          ),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    Theme.of(
      context,
    ); // Rebuild palette-backed cached Home content on mode changes.
    return FutureBuilder<_HomeData>(
      future: _future,
      initialData: _visibleData,
      builder: (context, snap) {
        if (!snap.hasData) {
          return BrandedLoading();
        }
        if (snap.hasError && _visibleData == null) {
          return Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Text(
                '${snap.error ?? "Couldn't load."}',
                textAlign: TextAlign.center,
                style: TextStyle(color: dangerInk),
              ),
            ),
          );
        }
        final d = snap.data!;
        final c = widget.client;
        final hero = _SpotlightHero(
          key: ValueKey((c, Object.hashAll(d.vodCats.map((cat) => cat.id)))),
          client: c,
          future: d.spotlight,
          onOpen: (m) => _push(MovieDetailScreen(client: c, movie: m)),
          entryFocusNode: widget.entryFocusNode,
        );
        final lastPlayed = AnimatedBuilder(
          animation: Library.instance,
          builder: (_, __) => _historyRows(),
        );
        final selectedKeys = HomeConfig.instance.shelves
            .map((shelf) => shelf.key)
            .toSet();
        final shelves = HomeConfig.instance.isCustom
            ? d.shelves
                  .where((shelf) => selectedKeys.contains(shelf.key))
                  .toList(growable: false)
            : d.isCustom
            ? const <ShelfRef>[]
            : d.shelves;

        final browseMovies = Align(
          alignment: AlignmentDirectional.centerEnd,
          child: Padding(
            padding: pageInsets(context, top: 0, bottom: 0),
            child: TextButton.icon(
              onPressed: () => _push(
                SearchScreen(
                  client: c,
                  initialSection: 'movie',
                  initialCategory: 'all',
                ),
              ),
              icon: const Icon(Icons.movie_outlined),
              label: const Text('Browse all movies'),
            ),
          ),
        );
        final featured = Column(
          children: [
            hero,
            if (c.supportsMovieCatalog && d.vodCats.isNotEmpty) browseMovies,
          ],
        );

        Widget shelfAt(int index) => _HomeShelf(
          key: ValueKey('home-shelf:${shelves[index].key}'),
          client: c,
          shelf: shelves[index],
          refresh: _shelfRefresh,
          onOpen: _push,
        );

        if (isWide(context)) {
          return RefreshIndicator(
            onRefresh: _pullRefresh,
            color: accentInk,
            child: CustomScrollView(
              slivers: [
                SliverToBoxAdapter(child: featured),
                SliverToBoxAdapter(child: lastPlayed),
                SliverToBoxAdapter(child: _homeStudio(shelves.length)),
                SliverList.builder(
                  itemCount: shelves.length,
                  itemBuilder: (_, index) => shelfAt(index),
                ),
                const SliverToBoxAdapter(child: SizedBox(height: 80)),
              ],
            ),
          );
        }

        return RefreshIndicator(
          onRefresh: _pullRefresh,
          color: accentInk,
          child: ListView.builder(
            padding: EdgeInsets.only(bottom: pageScrollBottom(context)),
            itemCount: 5 + shelves.length,
            itemBuilder: (_, index) => switch (index) {
              0 => _searchBar(),
              1 => const SizedBox(height: 10),
              2 => featured,
              3 => lastPlayed,
              4 => _homeStudio(shelves.length),
              _ => shelfAt(index - 5),
            },
          ),
        );
      },
    );
  }

  Widget _homeStudio(int shelfCount) => Padding(
    padding: pageInsets(context, bottom: 14),
    child: Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Your Home', style: kTitle()),
              const SizedBox(height: 3),
              Text(
                HomeConfig.instance.isCustom
                    ? '$shelfCount collections in your order'
                    : 'A starting mix — make it yours',
                style: TextStyle(color: subtle, fontSize: 12),
              ),
            ],
          ),
        ),
        RemoteTap(
          onTap: () => _push(CustomizeHomeScreen(client: widget.client)),
          focusRadius: 12,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 10),
            decoration: BoxDecoration(
              color: surfaceHi,
              borderRadius: BorderRadius.circular(lumenCorner(12)),
              border: Border.all(color: line),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.tune_rounded, color: accentInk, size: 18),
                const SizedBox(width: 6),
                Text(
                  'Customize',
                  style: TextStyle(
                    color: textHi,
                    fontWeight: FontWeight.w500,
                    fontSize: 12,
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    ),
  );

  Widget _searchBar() {
    return Padding(
      // The shell owns the persistent account control in the top-right corner.
      // Reserve its footprint so the search affordance never sits underneath.
      padding: EdgeInsets.fromLTRB(
        pageGutter(context),
        12,
        pageGutter(context) + 60,
        8,
      ),
      child: SearchField(
        hint: 'Movies, series, channels…',
        readOnly: true,
        onTap: widget.onBrowse,
        trailing: Container(
          padding: const EdgeInsets.all(8),
          decoration: BoxDecoration(
            color: surface,
            borderRadius: BorderRadius.circular(lumenCorner(11)),
          ),
          child: Icon(Icons.tune_rounded, color: muted, size: 18),
        ),
      ),
    );
  }
}

class _HomeData {
  Future<List<VodStream>> spotlight = Future.value(const []);
  final List<Category> vodCats;
  final List<ShelfRef> shelves;
  final bool isCustom;
  _HomeData(this.vodCats, this.shelves, {this.isCustom = false});
}

/// A shelf starts loading only when the vertical list builds it near the
/// viewport. The catalog index returns a small page rather than decoding a
/// provider's entire category just to paint a Home row.
class _HomeShelf extends StatefulWidget {
  const _HomeShelf({
    super.key,
    required this.client,
    required this.shelf,
    required this.refresh,
    required this.onOpen,
  });

  final XtreamClient client;
  final ShelfRef shelf;
  final int refresh;
  final Future<void> Function(Widget) onOpen;

  @override
  State<_HomeShelf> createState() => _HomeShelfState();
}

class _HomeShelfState extends State<_HomeShelf> {
  late Future<List<Object>> _future;
  CatalogRequest? _request;
  List<Object>? _visible;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant _HomeShelf oldWidget) {
    super.didUpdateWidget(oldWidget);
    final changedShelf =
        !identical(oldWidget.client, widget.client) ||
        oldWidget.shelf.key != widget.shelf.key;
    if (changedShelf || oldWidget.refresh != widget.refresh) {
      if (changedShelf) _visible = null;
      _load();
    }
  }

  @override
  void dispose() {
    _request?.cancel();
    super.dispose();
  }

  void _load() {
    _request?.cancel();
    final request = CatalogRequest();
    _request = request;
    final cache = CatalogCache.instance;
    final client = widget.client;
    final id = widget.shelf.id;
    _future = (() async {
      final List<Object> items = switch (widget.shelf.type) {
        'series' => (await cache.seriesPage(
          client,
          categoryId: id,
          limit: 12,
          request: request,
        )).items,
        'live' => (await cache.livePage(
          client,
          categoryId: id,
          limit: 12,
          request: request,
        )).items,
        _ => (await cache.vodPage(
          client,
          categoryId: id,
          limit: 12,
          sort: 'recent',
          request: request,
        )).items,
      };
      if (mounted && identical(_request, request)) _visible = items;
      return items;
    })();
  }

  void _open(Object item) {
    if (item is VodStream) {
      widget.onOpen(MovieDetailScreen(client: widget.client, movie: item));
    } else if (item is Series) {
      widget.onOpen(
        SeriesDetailScreen(
          client: widget.client,
          seriesId: item.seriesId,
          title: item.name,
          preview: item,
        ),
      );
    } else if (item is LiveStream) {
      final url = widget.client.streamUrl('live', item.streamId, ext: 'ts');
      PlaybackController.instance.open([
        PlayerItem(
          url,
          item.name,
          isLive: true,
          poster: item.effectiveIcon,
          httpHeaders: widget.client.streamHeaders(item.streamId),
          favRef: MediaRef(
            kind: 'live',
            id: item.streamId,
            name: item.name,
            image: item.effectiveIcon,
            url: url,
            cat: item.categoryId,
          ),
        ),
      ], 0);
    }
  }

  @override
  Widget build(BuildContext context) {
    final live = widget.shelf.type == 'live';
    return Padding(
      padding: const EdgeInsets.only(top: 12, bottom: 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SectionHeader(title: widget.shelf.name),
          FutureBuilder<List<Object>>(
            future: _future,
            initialData: _visible,
            builder: (context, snapshot) {
              final items = snapshot.data ?? _visible ?? const <Object>[];
              if (items.isEmpty) {
                return Padding(
                  padding: pageInsets(context, top: 0, bottom: 0),
                  child: Text(
                    snapshot.hasError
                        ? 'Could not load this collection. Refresh to retry.'
                        : snapshot.connectionState == ConnectionState.done
                        ? 'Nothing in this collection yet.'
                        : 'Loading collection…',
                    style: TextStyle(color: subtle, fontSize: 12),
                  ),
                );
              }
              return SizedBox(
                height: posterShelfHeight(live: live) + 20,
                child: HorizontalShelfViewport(
                  child: ListView.separated(
                    scrollDirection: Axis.horizontal,
                    clipBehavior: Clip.none,
                    padding: EdgeInsets.symmetric(
                      horizontal: pageGutter(context),
                      vertical: 8,
                    ),
                    itemCount: items.length,
                    separatorBuilder: (_, _) => const SizedBox(width: 14),
                    itemBuilder: (_, index) {
                      final item = items[index];
                      return SizedBox(
                        width: kPosterW,
                        child: item is LiveStream
                            ? ChannelCard(
                                name: item.name,
                                logo: item.effectiveIcon,
                                backupLogo: item.fallbackIcon,
                                sourceLabel: item.sourceLabel,
                                onTap: () => _open(item),
                                index: index,
                              )
                            : PosterCard(
                                name: item is VodStream
                                    ? item.name
                                    : (item as Series).name,
                                image: item is VodStream
                                    ? item.icon
                                    : (item as Series).cover,
                                rating: item is VodStream
                                    ? item.rating
                                    : (item as Series).rating,
                                subtitle: item is VodStream
                                    ? _year(item.name)
                                    : _year((item as Series).releaseDate),
                                onTap: () => _open(item),
                                index: index,
                              ),
                      );
                    },
                  ),
                ),
              );
            },
          ),
        ],
      ),
    );
  }
}

/// Immersive desktop hero: full-bleed backdrop, big title, actions, and a
/// poster rail along the bottom that swaps the spotlight (auto-advances).
class _SpotlightHero extends StatefulWidget {
  final XtreamClient client;
  final Future<List<VodStream>> future;
  final void Function(VodStream) onOpen;
  final FocusNode? entryFocusNode;
  const _SpotlightHero({
    super.key,
    required this.client,
    required this.future,
    required this.onOpen,
    this.entryFocusNode,
  });
  @override
  State<_SpotlightHero> createState() => _SpotlightHeroState();
}

class _SpotlightHeroState extends State<_SpotlightHero> {
  List<VodStream> _items = [];
  int _index = 0;
  bool _loaded = false;
  Timer? _timer;
  final Map<int, TmdbInfo?> _meta = {};
  final List<FocusNode> _railFocusNodes = List.generate(
    _spotlightSize,
    (index) => FocusNode(debugLabel: 'Home spotlight tile $index'),
  );
  int _request = 0;

  @override
  void initState() {
    super.initState();
    _load(widget.future);
  }

  @override
  void didUpdateWidget(covariant _SpotlightHero oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.future != widget.future) _load(widget.future);
  }

  void _load(Future<List<VodStream>> future) {
    final request = ++_request;
    future
        .then((l) {
          if (!mounted || request != _request) return;
          // A transient empty provider response must not blank a hero that is
          // already on screen. The next refresh can replace it once reliable
          // content arrives.
          if (l.isEmpty && _items.isNotEmpty) return;
          setState(() {
            _items = l;
            if (_index >= l.length) _index = 0;
            _loaded = true;
          });
          if (l.isNotEmpty) {
            // Enrich only what is visible. The next item loads when selected rather
            // than issuing two TMDB requests for every hero card at startup.
            _fetchMeta(l[_index]);
            _timer ??= Timer.periodic(
              const Duration(seconds: 8),
              (_) => _advance(),
            );
          }
        })
        .catchError((_) {
          if (mounted && request == _request && _items.isEmpty) {
            setState(() => _loaded = true);
          }
        });
  }

  @override
  void dispose() {
    _timer?.cancel();
    for (final node in _railFocusNodes) {
      node.dispose();
    }
    super.dispose();
  }

  KeyEventResult _handleRailKey(int index, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    if (key != LogicalKeyboardKey.arrowLeft &&
        key != LogicalKeyboardKey.arrowRight) {
      return KeyEventResult.ignored;
    }

    final target = index + (key == LogicalKeyboardKey.arrowLeft ? -1 : 1);
    // Left from the first tile deliberately bubbles to HomeShell, which moves
    // focus to the navigation rail. Keep focus put at the rightmost edge.
    if (target < 0) return KeyEventResult.ignored;
    if (target >= _items.length) return KeyEventResult.handled;

    final targetNode = _railFocusNodes[target];
    final targetContext = targetNode.context;
    if (targetContext == null || !targetContext.mounted) {
      // Let the app's traversal policy reveal a lazily built tile first.
      return KeyEventResult.ignored;
    }
    targetNode.requestFocus();
    return KeyEventResult.handled;
  }

  void _advance() {
    // IndexedStack preserves Home while another tab is open. TickerMode is
    // disabled there. Also avoid artwork/metadata work when the user has
    // scrolled past the hero, opened another route, or started full playback.
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    final playback = PlaybackController.instance;
    if (MediaQuery.disableAnimationsOf(context) ||
        !TickerMode.getNotifier(context).value ||
        _items.length < 2 ||
        (lifecycle != null && lifecycle != AppLifecycleState.resumed) ||
        ModalRoute.of(context)?.isCurrent == false ||
        (playback.hasMedia && !playback.minimized)) {
      return;
    }
    final renderObject = context.findRenderObject();
    if (renderObject is! RenderBox ||
        !renderObject.attached ||
        !renderObject.hasSize) {
      return;
    }
    final rect = renderObject.localToGlobal(Offset.zero) & renderObject.size;
    if (!rect.overlaps(Offset.zero & MediaQuery.sizeOf(context))) return;
    _select((_index + 1) % _items.length);
  }

  void _select(int i) {
    setState(() => _index = i);
    _fetchMeta(_items[i]);
  }

  void _fetchMeta(VodStream m) {
    if (_meta.containsKey(m.streamId)) return;
    _meta[m.streamId] = null;
    if (widget.client.creds.isDemo) return;
    Tmdb.movie(m.name).then((t) {
      if (mounted) setState(() => _meta[m.streamId] = t);
    });
  }

  MediaRef _ref(VodStream m) => MediaRef(
    kind: 'movie',
    id: m.streamId,
    name: m.name,
    image: m.icon,
    cat: m.categoryId,
  );

  void _play(VodStream m) {
    final ext = m.containerExtension.isEmpty ? 'mp4' : m.containerExtension;
    final url = widget.client.streamUrl('movie', m.streamId, ext: ext);
    PlaybackController.instance.open([
      PlayerItem(
        url,
        m.name,
        progressKey: 'movie:${m.streamId}',
        poster: m.icon,
        ext: ext,
        favRef: _ref(m),
      ),
    ], 0);
  }

  Widget _chip(Widget child) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
    decoration: BoxDecoration(
      color: surfaceHi,
      borderRadius: BorderRadius.circular(lumenCorner(10)),
      border: Border.all(color: line),
    ),
    child: child,
  );

  // Phone hero: poster on top, centred title / meta / actions, rail below.
  Widget _narrowHero(
    VodStream m,
    String poster,
    double rating,
    String year,
    String genre,
    String overview,
  ) {
    return Padding(
      padding: pageInsets(context, top: 6, bottom: 4),
      child: Column(
        children: [
          AnimatedSwitcher(
            duration: lumenMotionDuration(
              context,
              const Duration(milliseconds: 350),
            ),
            transitionBuilder: (c, a) => FadeTransition(
              opacity: a,
              child: ScaleTransition(
                scale: Tween(begin: 0.97, end: 1.0).animate(a),
                child: c,
              ),
            ),
            child: Container(
              key: ValueKey('ncard$poster'),
              width: 152,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(lumenCorner(18)),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.5),
                    blurRadius: 34,
                    offset: const Offset(0, 16),
                  ),
                ],
              ),
              child: AspectRatio(
                aspectRatio: 2 / 3,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(lumenCorner(18)),
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      ColoredBox(color: surfaceHi),
                      if (poster.isNotEmpty)
                        MediaImage(
                          source: poster,
                          fit: BoxFit.cover,
                          memCacheWidth:
                              (180 * MediaQuery.devicePixelRatioOf(context))
                                  .round()
                                  .clamp(320, 560),
                        ),
                      DecoratedBox(
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(lumenCorner(18)),
                          border: Border.all(
                            color: Colors.white.withValues(alpha: 0.12),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(height: 16),
          Text(
            'RECENTLY ADDED',
            style: TextStyle(
              color: accentInk,
              fontSize: 11,
              fontWeight: FontWeight.w600,
              letterSpacing: 2.5,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            _clean(m.name),
            textAlign: TextAlign.center,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: kPageTitle().copyWith(fontSize: 30),
          ),
          const SizedBox(height: 12),
          Wrap(
            alignment: WrapAlignment.center,
            spacing: 8,
            runSpacing: 8,
            children: [
              if (rating > 0)
                _chip(
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.star_rounded, color: gold, size: 14),
                      const SizedBox(width: 4),
                      Text(
                        rating.toStringAsFixed(1),
                        style: TextStyle(
                          color: gold,
                          fontWeight: FontWeight.w600,
                          fontSize: 12.5,
                        ),
                      ),
                    ],
                  ),
                ),
              if (year.isNotEmpty)
                _chip(
                  Text(
                    year,
                    style: TextStyle(
                      color: textHi,
                      fontWeight: FontWeight.w500,
                      fontSize: 12.5,
                    ),
                  ),
                ),
              if (genre.isNotEmpty)
                _chip(
                  Text(genre, style: TextStyle(color: muted, fontSize: 12.5)),
                ),
              if (m.sourceLabel.isNotEmpty)
                _chip(
                  Text(
                    m.sourceLabel,
                    style: TextStyle(color: accentInk, fontSize: 12.5),
                  ),
                ),
            ],
          ),
          if (overview.isNotEmpty) ...[
            const SizedBox(height: 12),
            Text(
              overview,
              textAlign: TextAlign.center,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: kBody(),
            ),
          ],
          const SizedBox(height: 16),
          Wrap(
            alignment: WrapAlignment.center,
            crossAxisAlignment: WrapCrossAlignment.center,
            runSpacing: 10,
            children: [
              PillButton(
                icon: Icons.play_arrow_rounded,
                label: 'Play',
                onTap: () => _play(m),
                focusNode: widget.entryFocusNode,
              ),
              const SizedBox(width: 10),
              HoverScale(
                child: RemoteTap(
                  onTap: () => widget.onOpen(m),
                  semanticLabel: 'Details',
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 20,
                      vertical: 14,
                    ),
                    decoration: BoxDecoration(
                      color: surfaceHi,
                      borderRadius: BorderRadius.circular(lumenCorner(30)),
                      border: Border.all(color: line),
                    ),
                    child: Icon(
                      Icons.info_outline_rounded,
                      color: textHi,
                      size: 22,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              AnimatedBuilder(
                animation: Library.instance,
                builder: (_, __) {
                  final fav = Library.instance.isFav(_ref(m).key);
                  return RemoteTap(
                    semanticLabel: fav
                        ? 'Remove from My List'
                        : 'Add to My List',
                    onTap: () => Library.instance.toggleFav(_ref(m)),
                    child: Container(
                      padding: const EdgeInsets.all(14),
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: surfaceHi,
                        border: Border.all(color: line),
                      ),
                      child: Icon(
                        fav
                            ? Icons.favorite_rounded
                            : Icons.favorite_border_rounded,
                        color: fav ? accent : textHi,
                        size: 22,
                      ),
                    ),
                  );
                },
              ),
            ],
          ),
          const SizedBox(height: 18),
          SizedBox(
            height: 96,
            child: HorizontalShelfViewport(
              key: const ValueKey('home-spotlight-compact-viewport'),
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                clipBehavior: Clip.none,
                // The hero already owns the page gutter; keep only focus-ring
                // clearance here rather than doubling the outside margin.
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
                itemCount: _items.length,
                separatorBuilder: (_, _) => const SizedBox(width: 12),
                itemBuilder: (_, i) {
                  final it = _items[i];
                  final p = _meta[it.streamId]?.poster;
                  final img = (p != null && p.isNotEmpty) ? p : it.icon;
                  return _RailThumb(
                    image: img,
                    label: _clean(it.name),
                    number: i + 1,
                    selected: i == _index,
                    focusNode: _railFocusNodes[i],
                    onKeyEvent: (event) => _handleRailKey(i, event),
                    onTap: () => _select(i),
                  );
                },
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // Loaded but nothing to feature → collapse so the shelves show at the top.
    if (_loaded && _items.isEmpty) return const SizedBox.shrink();
    // Still loading → a bounded placeholder (never an infinite full-screen spin).
    if (_items.isEmpty) {
      return SizedBox(
        height: 360,
        child: Center(
          child: CircularProgressIndicator(color: accentInk, strokeWidth: 2),
        ),
      );
    }
    final m = _items[_index];
    final t = _meta[m.streamId];
    // Prefer a cinematic 16:9 backdrop when metadata is available. Provider
    // posters remain a reliable fallback while metadata is still loading.
    final poster = (t?.poster.isNotEmpty == true) ? t!.poster : m.icon;
    final heroArt = (t?.backdrop.isNotEmpty == true) ? t!.backdrop : poster;
    final rating = (t?.rating ?? 0) > 0 ? t!.rating : m.rating;
    final year = _year(m.name);
    final genre = t?.genres ?? '';
    final overview = t?.overview ?? '';

    if (!isWide(context))
      return _narrowHero(m, poster, rating, year, genre, overview);

    final h = DeviceProfile.isTelevision
        ? (MediaQuery.sizeOf(context).height * 0.64).clamp(455.0, 520.0)
        : (MediaQuery.sizeOf(context).height * 0.63).clamp(500.0, 610.0);
    return Padding(
      padding: pageInsets(context, top: 6, bottom: 0),
      child: SizedBox(
        height: h,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(lumenCorner(22)),
          child: Stack(
            fit: StackFit.expand,
            children: [
              ColoredBox(color: surface),
              if (heroArt.isNotEmpty)
                Positioned.fill(
                  child: AnimatedSwitcher(
                    duration: lumenMotionDuration(
                      context,
                      const Duration(milliseconds: 450),
                    ),
                    child: MediaImage(
                      key: ValueKey('focus$heroArt'),
                      source: heroArt,
                      fit: BoxFit.cover,
                      alignment: Alignment.center,
                      memCacheWidth:
                          (760 * MediaQuery.devicePixelRatioOf(context))
                              .round()
                              .clamp(900, 1800),
                      error: ColoredBox(color: surfaceHi),
                    ),
                  ),
                ),
              DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.centerLeft,
                    end: Alignment.centerRight,
                    stops: const [0, 0.34, 0.68, 1],
                    colors: [
                      surface.withValues(alpha: 0.98),
                      surface.withValues(alpha: 0.86),
                      surface.withValues(alpha: 0.35),
                      surface.withValues(alpha: 0.08),
                    ],
                  ),
                ),
              ),
              DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    stops: const [0.50, 1],
                    colors: [
                      Colors.transparent,
                      Colors.black.withValues(alpha: 0.72),
                    ],
                  ),
                ),
              ),
              Positioned(
                left: 42,
                top: 34,
                width: 570,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Container(width: 28, height: 2, color: accent),
                        const SizedBox(width: 10),
                        Text(
                          'RECENTLY ADDED',
                          style: kSection(color: accentInk),
                        ),
                        const SizedBox(width: 12),
                        Text(
                          '${(_index + 1).toString().padLeft(2, '0')} / ${_items.length.toString().padLeft(2, '0')}',
                          style: TextStyle(
                            color: subtle,
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            letterSpacing: 1.2,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 16),
                    Text(
                          _clean(m.name),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: kHero(),
                        )
                        .animate(key: ValueKey('t${m.streamId}'))
                        .fadeIn(duration: lumenMotionDuration(context, 400.ms))
                        .slideY(
                          duration: lumenMotionDuration(context, 400.ms),
                          begin: MediaQuery.disableAnimationsOf(context)
                              ? 0
                              : 0.08,
                          end: 0,
                        ),
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 16,
                      runSpacing: 8,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        if (rating > 0)
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.star_rounded, color: gold, size: 15),
                              const SizedBox(width: 5),
                              Text(
                                rating.toStringAsFixed(1),
                                style: TextStyle(
                                  color: textHi,
                                  fontWeight: FontWeight.w500,
                                  fontSize: 13,
                                ),
                              ),
                            ],
                          ),
                        if (year.isNotEmpty)
                          Text(
                            year,
                            style: TextStyle(
                              color: muted,
                              fontWeight: FontWeight.w600,
                              fontSize: 13,
                            ),
                          ),
                        if (genre.isNotEmpty)
                          Text(
                            genre,
                            style: TextStyle(color: muted, fontSize: 13),
                          ),
                        if (m.sourceLabel.isNotEmpty)
                          Text(
                            m.sourceLabel,
                            style: TextStyle(
                              color: accentInk,
                              fontWeight: FontWeight.w500,
                              fontSize: 13,
                            ),
                          ),
                      ],
                    ),
                    if (overview.isNotEmpty) ...[
                      const SizedBox(height: 12),
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 500),
                        child: Text(
                          overview,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: kBody(),
                        ),
                      ),
                    ],
                    const SizedBox(height: 18),
                    Row(
                      children: [
                        PillButton(
                          icon: Icons.play_arrow_rounded,
                          label: 'Watch now',
                          onTap: () => _play(m),
                          focusNode: widget.entryFocusNode,
                        ),
                        const SizedBox(width: 10),
                        PillButton(
                          icon: Icons.arrow_outward_rounded,
                          label: 'Details',
                          filled: false,
                          onTap: () => widget.onOpen(m),
                        ),
                        const SizedBox(width: 10),
                        AnimatedBuilder(
                          animation: Library.instance,
                          builder: (_, __) {
                            final fav = Library.instance.isFav(_ref(m).key);
                            return FocusableTap(
                              onTap: () => Library.instance.toggleFav(_ref(m)),
                              builder: (_, active) => AnimatedContainer(
                                duration: const Duration(milliseconds: 160),
                                width: 47,
                                height: 47,
                                decoration: BoxDecoration(
                                  color: active ? surfaceHi : surface,
                                  borderRadius: BorderRadius.circular(
                                    lumenCorner(14),
                                  ),
                                  border: Border.all(
                                    color: active ? accent : line,
                                  ),
                                ),
                                child: Icon(
                                  fav
                                      ? Icons.favorite_rounded
                                      : Icons.favorite_border_rounded,
                                  color: fav ? accent : textHi,
                                  size: 20,
                                ),
                              ),
                            );
                          },
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              Positioned(
                left: 42,
                right: 28,
                bottom: 20,
                height: DeviceProfile.isTelevision ? 108 : 78,
                child: HorizontalShelfViewport(
                  key: const ValueKey('home-spotlight-wide-viewport'),
                  child: ListView.separated(
                    scrollDirection: Axis.horizontal,
                    clipBehavior: Clip.none,
                    padding: EdgeInsets.symmetric(
                      horizontal: DeviceProfile.isTelevision ? 22 : 18,
                      vertical: DeviceProfile.isTelevision ? 7 : 5,
                    ),
                    itemCount: _items.length,
                    separatorBuilder: (_, _) =>
                        SizedBox(width: DeviceProfile.isTelevision ? 12 : 10),
                    itemBuilder: (_, i) {
                      final it = _items[i];
                      final p = _meta[it.streamId]?.poster;
                      final img = (p != null && p.isNotEmpty) ? p : it.icon;
                      return _RailThumb(
                        image: img,
                        label: _clean(it.name),
                        number: i + 1,
                        selected: i == _index,
                        width: DeviceProfile.isTelevision ? 158 : 122,
                        focusNode: _railFocusNodes[i],
                        onKeyEvent: (event) => _handleRailKey(i, event),
                        onFocus: () => _select(i),
                        onTap: () => widget.onOpen(it),
                      );
                    },
                  ),
                ),
              ),
              Positioned.fill(
                child: IgnorePointer(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      border: Border.all(color: line),
                      borderRadius: BorderRadius.circular(lumenCorner(22)),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// A single poster in the hero's "Featured" rail — sharp TMDB poster, dimmed
/// when inactive, accent-ringed + glowing + scaled-up when active or hovered.
class _RailThumb extends StatelessWidget {
  final String image;
  final String label;
  final int number;
  final bool selected;
  final double width;
  final FocusNode? focusNode;
  final KeyEventResult Function(KeyEvent event)? onKeyEvent;
  final VoidCallback? onFocus;
  final VoidCallback onTap;
  const _RailThumb({
    required this.image,
    this.label = '',
    required this.number,
    required this.selected,
    this.width = 112,
    this.focusNode,
    this.onKeyEvent,
    this.onFocus,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return FocusableTap(
      focusNode: focusNode,
      onKeyEvent: onKeyEvent == null ? null : (_, event) => onKeyEvent!(event),
      onFocusChange: (focused) {
        if (focused) onFocus?.call();
      },
      onTap: onTap,
      builder: (context, active) {
        return AnimatedScale(
          // FocusableTap owns the app-wide, user-selected scale treatment.
          scale: 1,
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeOut,
          alignment: Alignment.bottomCenter,
          child: AnimatedOpacity(
            opacity: selected ? 1 : (active ? 0.92 : 0.58),
            duration: const Duration(milliseconds: 200),
            child: SizedBox(
              width: width,
              child: Container(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(lumenCorner(10)),
                  border: Border.all(
                    color: selected ? accent : line,
                    width: selected ? 2 : 1,
                  ),
                  boxShadow: selected
                      ? [
                          BoxShadow(
                            color: accent.withValues(alpha: 0.5),
                            blurRadius: 24,
                            spreadRadius: -2,
                            offset: const Offset(0, 8),
                          ),
                        ]
                      : [
                          BoxShadow(
                            color: Colors.black.withValues(alpha: 0.45),
                            blurRadius: 12,
                            offset: const Offset(0, 5),
                          ),
                        ],
                ),
                clipBehavior: Clip.antiAlias,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    image.isNotEmpty
                        ? MediaImage(
                            source: image,
                            fit: BoxFit.cover,
                            alignment: Alignment.topCenter,
                            memCacheWidth:
                                (220 * MediaQuery.devicePixelRatioOf(context))
                                    .round()
                                    .clamp(320, 640),
                            error: ColoredBox(color: surfaceHi),
                          )
                        : ColoredBox(color: surfaceHi),
                    DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.bottomCenter,
                          end: Alignment.topCenter,
                          colors: [
                            Colors.black.withValues(alpha: 0.72),
                            Colors.transparent,
                          ],
                        ),
                      ),
                    ),
                    Positioned(
                      left: 8,
                      top: 7,
                      child: Text(
                        number.toString().padLeft(2, '0'),
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 10,
                          fontWeight: FontWeight.w600,
                          letterSpacing: 1,
                        ),
                      ),
                    ),
                    if (label.isNotEmpty)
                      Positioned(
                        left: 9,
                        right: 9,
                        bottom: 7,
                        child: Text(
                          label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

enum _ContinueAction { resume, restart, watched, remove }

class _HistoryDialogOption extends StatelessWidget {
  const _HistoryDialogOption({
    required this.icon,
    required this.label,
    required this.onTap,
    this.autofocus = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool autofocus;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: FocusableTap(
        autofocus: autofocus,
        onTap: onTap,
        builder: (_, active) => AnimatedContainer(
          duration: lumenMotionFast,
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
          decoration: BoxDecoration(
            color: active ? surfaceRaised : surfaceHi,
            borderRadius: BorderRadius.circular(lumenCorner(13)),
            border: Border.all(color: active ? accentInk : line),
          ),
          child: Row(
            children: [
              Icon(icon, size: 20, color: active ? accentInk : muted),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  label,
                  style: TextStyle(
                    color: textHi,
                    fontWeight: FontWeight.w500,
                    fontSize: 14,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

String _remainingLabel(Progress progress) {
  final remaining = (progress.duration - progress.position)
      .clamp(0, progress.duration)
      .toInt();
  final duration = Duration(seconds: remaining);
  if (duration.inHours > 0) {
    final minutes = duration.inMinutes.remainder(60);
    return '${duration.inHours}h ${minutes == 0 ? '' : '${minutes}m '}left'
        .replaceAll('  ', ' ');
  }
  return '${duration.inMinutes.clamp(1, 999)}m left';
}

/// A true resume card backed by durable VOD playback position.
class _ContinueWatchingCard extends StatelessWidget {
  const _ContinueWatchingCard({
    super.key,
    required this.progress,
    required this.index,
    required this.width,
    required this.height,
    required this.focusNode,
    required this.onTap,
    required this.onLongPress,
  });

  final Progress progress;
  final int index;
  final double width;
  final double height;
  final FocusNode focusNode;
  final VoidCallback onTap;
  final VoidCallback onLongPress;

  @override
  Widget build(BuildContext context) {
    final episode = progress.key.startsWith('ep:');
    return SizedBox(
      width: width,
      height: height,
      child:
          FocusableTap(
                focusNode: focusNode,
                onTap: onTap,
                onLongPress: onLongPress,
                builder: (context, active) => AnimatedContainer(
                  duration: lumenMotionFast,
                  decoration: BoxDecoration(
                    color: active ? surfaceHi : surface,
                    borderRadius: BorderRadius.circular(lumenCorner(16)),
                    border: Border.all(color: active ? accent : line),
                    boxShadow: active
                        ? glow(accent, blur: 18, y: 7, a: .28)
                        : null,
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: Stack(
                    children: [
                      Row(
                        children: [
                          SizedBox(
                            width: height * 1.05,
                            height: height,
                            child: progress.poster.isNotEmpty
                                ? MediaImage(
                                    source: progress.poster,
                                    fit: BoxFit.cover,
                                    memCacheWidth:
                                        (height *
                                                1.5 *
                                                MediaQuery.devicePixelRatioOf(
                                                  context,
                                                ))
                                            .round()
                                            .clamp(240, 600),
                                  )
                                : ColoredBox(
                                    color: surfaceHi,
                                    child: Icon(
                                      episode
                                          ? Icons.video_library_rounded
                                          : Icons.movie_rounded,
                                      color: muted,
                                      size: 30,
                                    ),
                                  ),
                          ),
                          Expanded(
                            child: Padding(
                              padding: const EdgeInsets.fromLTRB(13, 9, 10, 10),
                              child: Column(
                                mainAxisAlignment: MainAxisAlignment.center,
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    children: [
                                      Expanded(
                                        child: Text(
                                          progress.title,
                                          maxLines: 2,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            color: textHi,
                                            fontSize: DeviceProfile.isTelevision
                                                ? 14
                                                : 13,
                                            fontWeight: FontWeight.w600,
                                            height: 1.15,
                                          ),
                                        ),
                                      ),
                                      Icon(
                                        Icons.more_horiz_rounded,
                                        size: 18,
                                        color: active ? accentInk : muted,
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 7),
                                  Text(
                                    '${episode ? 'Episode' : 'Film'} · ${_remainingLabel(progress)}',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      color: active ? accentInk : muted,
                                      fontSize: 11.5,
                                      fontWeight: FontWeight.w500,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ],
                      ),
                      Positioned(
                        left: 0,
                        right: 0,
                        bottom: 0,
                        height: 4,
                        child: LinearProgressIndicator(
                          value: progress.fraction,
                          color: accent,
                          backgroundColor: line,
                        ),
                      ),
                    ],
                  ),
                ),
              )
              .animate()
              .fadeIn(
                duration: lumenMotionDuration(context, 320.ms),
                delay: lumenMotionDuration(
                  context,
                  (index.clamp(0, 12) * 30).ms,
                ),
              )
              .slideY(
                duration: lumenMotionDuration(context, 320.ms),
                begin: MediaQuery.disableAnimationsOf(context) ? 0 : 0.1,
                end: 0,
                curve: Curves.easeOutCubic,
              ),
    );
  }
}

/// A separate live-history card; channels never enter Continue Watching.
class _RecentChannelCard extends StatelessWidget {
  final MediaRef item;
  final int index;
  final double width;
  final double height;
  final FocusNode focusNode;
  final VoidCallback onTap;
  final VoidCallback onLongPress;
  const _RecentChannelCard({
    super.key,
    required this.item,
    required this.index,
    this.width = 280,
    this.height = 104,
    required this.focusNode,
    required this.onTap,
    required this.onLongPress,
  });

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: width,
      height: height,
      child:
          FocusableTap(
                focusNode: focusNode,
                onTap: onTap,
                onLongPress: onLongPress,
                builder: (context, active) => AnimatedContainer(
                  duration: lumenMotionFast,
                  decoration: BoxDecoration(
                    color: active ? surfaceHi : surface,
                    borderRadius: BorderRadius.circular(lumenCorner(16)),
                    border: Border.all(color: active ? accent : line),
                    boxShadow: active
                        ? glow(accent, blur: 18, y: 7, a: .28)
                        : null,
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: Row(
                    children: [
                      SizedBox(
                        width: height * 1.05,
                        height: height,
                        child: Stack(
                          fit: StackFit.expand,
                          children: [
                            ColoredBox(color: surfaceHi),
                            if (item.image.isNotEmpty)
                              Padding(
                                padding: const EdgeInsets.all(14),
                                child: MediaImage(
                                  source: item.image,
                                  fit: BoxFit.contain,
                                  memCacheWidth:
                                      (height *
                                              1.5 *
                                              MediaQuery.devicePixelRatioOf(
                                                context,
                                              ))
                                          .round()
                                          .clamp(240, 600),
                                ),
                              ),
                            Positioned(
                              left: 8,
                              top: 8,
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6,
                                  vertical: 3,
                                ),
                                decoration: BoxDecoration(
                                  color: const Color(0xFFFF3B41),
                                  borderRadius: BorderRadius.circular(
                                    lumenCorner(6),
                                  ),
                                ),
                                child: const Text(
                                  'LIVE',
                                  style: TextStyle(
                                    color: Colors.white,
                                    fontSize: 9,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      Expanded(
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 13),
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                item.name,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: textHi,
                                  fontSize: DeviceProfile.isTelevision
                                      ? 14
                                      : 13,
                                  fontWeight: FontWeight.w600,
                                  height: 1.15,
                                ),
                              ),
                              const SizedBox(height: 7),
                              Row(
                                children: [
                                  Icon(
                                    Icons.play_circle_fill_rounded,
                                    size: 17,
                                    color: active ? accent : muted,
                                  ),
                                  const SizedBox(width: 6),
                                  Expanded(
                                    child: Text(
                                      'Watch live',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        color: active ? accent : muted,
                                        fontSize: 11.5,
                                        fontWeight: FontWeight.w500,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              )
              .animate()
              .fadeIn(
                duration: lumenMotionDuration(context, 320.ms),
                delay: lumenMotionDuration(
                  context,
                  (index.clamp(0, 12) * 30).ms,
                ),
              )
              .slideY(
                duration: lumenMotionDuration(context, 320.ms),
                begin: MediaQuery.disableAnimationsOf(context) ? 0 : 0.1,
                end: 0,
                curve: Curves.easeOutCubic,
              ),
    );
  }
}
