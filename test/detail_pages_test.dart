import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lumen_tv/catalog_cache.dart';
import 'package:lumen_tv/catalog_organization.dart';
import 'package:lumen_tv/catalog_store.dart';
import 'package:lumen_tv/device_profile.dart';
import 'package:lumen_tv/home_config.dart';
import 'package:lumen_tv/models.dart';
import 'package:lumen_tv/playback.dart';
import 'package:lumen_tv/refresh.dart';
import 'package:lumen_tv/screens/home_screen.dart';
import 'package:lumen_tv/screens/movie_detail_screen.dart';
import 'package:lumen_tv/screens/search_screen.dart';
import 'package:lumen_tv/screens/shell.dart';
import 'package:lumen_tv/screens/series_detail_screen.dart';
import 'package:lumen_tv/theme.dart';
import 'package:lumen_tv/widgets.dart';
import 'package:lumen_tv/xtream.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _DetailClient extends XtreamClient {
  _DetailClient()
    : super(
        const XtreamCredentials(
          baseUrl: 'https://provider.example',
          username: 'viewer',
          password: 'test-only',
        ),
      );

  final movieInfo = Completer<VodInfo>();
  int movieInfoCalls = 0;
  int seriesInfoCalls = 0;

  @override
  Future<VodInfo> vodInfo(int id) {
    movieInfoCalls++;
    return movieInfo.future;
  }

  @override
  Future<SeriesInfo> seriesInfo(int id) async {
    seriesInfoCalls++;
    return SeriesInfo(
      cover: '',
      backdrop: '',
      plot: 'A patient story told across two seasons.',
      genre: 'Drama',
      rating: 8.4,
      releaseDate: '2025-01-10',
      episodes: {
        1: [
          Episode('101', 1, 'The Signal', 'mp4', 1, ''),
          Episode('102', 2, 'Afterglow', 'mp4', 1, ''),
        ],
        2: [Episode('201', 1, 'A New Frequency', 'mp4', 2, '')],
      },
    );
  }
}

class _CacheClient extends XtreamClient {
  _CacheClient()
    : super(
        const XtreamCredentials(
          baseUrl: 'https://provider.example',
          username: 'viewer',
          password: 'test-only',
        ),
      );

  final categories = Completer<List<Category>>();
  final streams = Completer<List<VodStream>>();
  int categoryCalls = 0;
  int streamCalls = 0;

  @override
  Future<List<Category>> vodCategories() {
    categoryCalls++;
    return categories.future;
  }

  @override
  Future<List<VodStream>> vodStreams(String? categoryId) {
    streamCalls++;
    return streams.future;
  }
}

class _HomeClient extends XtreamClient {
  _HomeClient()
    : super(
        const XtreamCredentials(
          baseUrl: 'https://provider.example',
          username: 'viewer',
          password: 'test-only',
        ),
      );

  int vodCategoryCalls = 0;
  int seriesCategoryCalls = 0;
  int liveCategoryCalls = 0;
  final List<String?> vodStreamCategories = [];
  final List<String?> seriesStreamCategories = [];

  @override
  Future<List<Category>> vodCategories() async {
    vodCategoryCalls++;
    return [Category('1', 'Premieres'), Category('2', 'Critics picks')];
  }

  @override
  Future<List<Category>> seriesCategories() async {
    seriesCategoryCalls++;
    return [Category('3', 'Drama')];
  }

  @override
  Future<List<Category>> liveCategories() async {
    liveCategoryCalls++;
    return [Category('4', 'News')];
  }

  @override
  Future<List<VodStream>> vodStreams(String? categoryId) async {
    vodStreamCategories.add(categoryId);
    return [
      VodStream(42, 'The Last Signal', '', categoryId ?? '', 'mp4', 7.6, ''),
    ];
  }

  @override
  Future<List<Series>> series(String? categoryId) async {
    seriesStreamCategories.add(categoryId);
    return [Series(88, 'A Good Drama', '', '', '', 8, '2026', '3')];
  }

  @override
  Future<List<LiveStream>> liveStreams(String? categoryId) async => const [];
}

class _LongSessionRefreshClient extends XtreamClient {
  _LongSessionRefreshClient()
    : super(
        const XtreamCredentials(
          baseUrl: 'https://long-session.example',
          username: 'viewer',
          password: 'test-only',
        ),
      );

  bool stall = false;
  final _stalledCategories = Completer<List<Category>>();
  final _stalledMovies = Completer<List<VodStream>>();

  @override
  Future<List<Category>> vodCategories() => stall
      ? _stalledCategories.future
      : Future.value([Category('movie', 'Movies')]);

  @override
  Future<List<VodStream>> vodStreams(String? categoryId) => stall
      ? _stalledMovies.future
      : Future.value([
          VodStream(
            901,
            'Long Session Movie',
            '',
            categoryId ?? 'movie',
            'mp4',
            8.1,
            '1720000000',
          ),
        ]);
}

class _StaggeredSearchClient extends XtreamClient {
  _StaggeredSearchClient()
    : super(
        const XtreamCredentials(
          baseUrl: 'https://staggered-search.example',
          username: 'viewer',
          password: 'test-only',
        ),
      );

  final seriesResults = Completer<List<Series>>();
  final liveResults = Completer<List<LiveStream>>();

  @override
  Future<List<Category>> vodCategories() async => [Category('movie', 'Movies')];

  @override
  Future<List<Category>> seriesCategories() async => const [];

  @override
  Future<List<Category>> liveCategories() async => const [];

  @override
  Future<List<VodStream>> vodStreams(String? categoryId) async => [
    VodStream(91, 'Signal Movie', '', '', 'mp4', 8.2, ''),
  ];

  @override
  Future<List<Series>> series(String? categoryId) => seriesResults.future;

  @override
  Future<List<LiveStream>> liveStreams(String? categoryId) =>
      liveResults.future;
}

class _PagedClient extends XtreamClient {
  _PagedClient()
    : super(
        const XtreamCredentials(
          baseUrl: 'https://paged-provider.example',
          username: 'large-library',
          password: 'test-only',
        ),
      );

  int vodCategoryCalls = 0;
  int vodStreamCalls = 0;

  @override
  Future<List<Category>> vodCategories() async {
    vodCategoryCalls++;
    return [Category('large', 'Large library')];
  }

  @override
  Future<List<VodStream>> vodStreams(String? categoryId) async {
    vodStreamCalls++;
    return List.generate(
      60,
      (index) => VodStream(
        index + 1,
        'Movie ${(index + 1).toString().padLeft(2, '0')} (2026)',
        '',
        categoryId ?? 'large',
        'mp4',
        8,
        '${1000 + index}',
      ),
    );
  }
}

class _ManyCategoriesClient extends _PagedClient {
  @override
  Future<List<Category>> vodCategories() async =>
      List.generate(14, (index) => Category('$index', 'Library $index'));
}

class _PagedLiveClient extends XtreamClient {
  _PagedLiveClient()
    : super(
        const XtreamCredentials(
          baseUrl: 'https://paged-live.example',
          username: 'large-library',
          password: 'test-only',
        ),
      );

  bool reorder = false;

  @override
  Future<List<Category>> liveCategories() async => [
    Category('channels', 'Many channels'),
  ];

  @override
  Future<List<LiveStream>> liveStreams(String? categoryId) async =>
      List.generate(120, (index) {
        final id = (index + (reorder ? 5 : 0)) % 120 + 1;
        return LiveStream(
          id,
          'Channel ${id.toString().padLeft(3, '0')}',
          '',
          'channels',
        );
      });
}

class _FilteredLiveClient extends XtreamClient {
  _FilteredLiveClient() : super(XtreamCredentials.demoProfile);

  @override
  Future<List<Category>> liveCategories() async => [
    Category('a', 'Hidden group'),
    Category('b', 'Visible group'),
  ];

  @override
  Future<List<LiveStream>> liveStreams(String? categoryId) async =>
      List.generate(
        100,
        (i) => LiveStream(i + 1, 'Station ${1000 + i}', '', i < 96 ? 'a' : 'b'),
      );
}

class _MultiCategoryPagedClient extends XtreamClient {
  _MultiCategoryPagedClient()
    : super(
        const XtreamCredentials(
          baseUrl: 'https://multi-category.example',
          username: 'large-library',
          password: 'test-only',
        ),
      );

  @override
  Future<List<Category>> vodCategories() async => [
    Category('one', 'First library'),
    Category('two', 'Second library'),
  ];

  @override
  Future<List<VodStream>> vodStreams(String? categoryId) async {
    final category = categoryId ?? 'one';
    return List.generate(
      60,
      (index) => VodStream(
        index + (category == 'one' ? 1 : 1001),
        '${category == 'one' ? 'First' : 'Second'} Movie '
            '${(index + 1).toString().padLeft(2, '0')} (2026)',
        '',
        category,
        'mp4',
        8,
        '${1000 + index}',
      ),
    );
  }
}

class _CategoryOnlyClient extends XtreamClient {
  _CategoryOnlyClient()
    : super(
        const XtreamCredentials(
          baseUrl: 'https://category-only.example',
          username: 'searcher',
          password: 'test-only',
        ),
      );

  final requestedCategories = <String?>[];

  @override
  Future<List<Category>> vodCategories() async => [
    Category('one', 'First'),
    Category('two', 'Second'),
  ];

  @override
  Future<List<VodStream>> vodStreams(String? categoryId) async {
    requestedCategories.add(categoryId);
    if (categoryId == null) return const [];
    return [
      VodStream(
        categoryId == 'one' ? 1 : 2,
        categoryId == 'one' ? 'First Film' : 'Second Film',
        '',
        categoryId,
        'mp4',
        8,
        '',
      ),
    ];
  }
}

class _YearClient extends _CategoryOnlyClient {
  @override
  Future<List<VodStream>> vodStreams(String? categoryId) async => [
    VodStream(
      categoryId == 'one' ? 1 : 2,
      categoryId == 'one' ? 'Old Film (1998)' : 'New Film (2025)',
      '',
      categoryId ?? '',
      'mp4',
      8,
      categoryId == 'one' ? '200' : '100',
    ),
  ];
}

void main() {
  test('movie and series catalogs default to recently added', () {
    expect(catalogDefaultSort('movie'), 'recent');
    expect(catalogDefaultSort('series'), 'recent');
    expect(catalogDefaultSort('live'), 'default');
    expect(catalogDefaultSort('all'), 'default');
  });

  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    activePalette = darkPalette;
    // SQLite persistence has focused CatalogStore tests. Widget tests run on a
    // fake clock that is incompatible with sqflite's transaction lock timer.
    await CatalogStore.instance.disableForWidgetTests();
    CatalogCache.instance.clear();
    CatalogOrganizationStore.instance.clearMemory();
    await HomeConfig.instance.activate(null);
  });

  Future<void> pumpAt(
    WidgetTester tester,
    Widget child,
    Size size, {
    Palette? palette,
  }) async {
    final resolvedPalette = palette ?? darkPalette;
    activePalette = resolvedPalette;
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpWidget(
      MaterialApp(theme: buildTheme(resolvedPalette), home: child),
    );
    await tester.pump();
  }

  Future<void> disposeUi(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 1));
  }

  Future<void> waitFor(
    WidgetTester tester,
    bool Function() condition, {
    Duration timeout = const Duration(seconds: 2),
  }) async {
    final stopwatch = Stopwatch()..start();
    while (!condition() && stopwatch.elapsed < timeout) {
      // SQLite FFI completes on the real event loop; advancing only Flutter's
      // fake frame clock can otherwise assert before the cached read returns.
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }
    expect(condition(), isTrue, reason: 'Timed out waiting for async catalog');
  }

  testWidgets('movie detail is useful before provider metadata arrives', (
    tester,
  ) async {
    final client = _DetailClient();
    final movie = VodStream(
      42,
      'The Last Signal (2025)(4K)',
      '',
      '7',
      'mp4',
      7.6,
      '1720000000',
    );

    await pumpAt(
      tester,
      MovieDetailScreen(client: client, movie: movie),
      const Size(390, 844),
    );
    expect(find.text('FEATURE PRESENTATION'), findsOneWidget);
    expect(find.text('The Last Signal'), findsOneWidget);
    expect(find.textContaining('(4K)'), findsNothing);
    expect(find.text('Play film'), findsOneWidget);
    expect(
      tester.getSize(find.byKey(const ValueKey('movie-detail-back'))),
      const Size(46, 46),
    );
    expect(client.movieInfoCalls, 1);
    expect(tester.takeException(), isNull);

    client.movieInfo.complete(
      VodInfo(
        plot: 'A film that follows a signal beyond the edge of the map.',
        cast: 'One, Two',
        director: 'A. Director',
        genre: 'Science fiction',
        releaseDate: '2025-02-03',
        rating: 8.1,
        duration: '1h 54m',
        image: '',
        backdrop: '',
        containerExtension: 'mp4',
      ),
    );
    await tester.pump();

    expect(find.text('THE STORY'), findsOneWidget);
    expect(find.text('THE CREDITS'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await disposeUi(tester);
  });

  testWidgets('movie detail loading state stays readable in light mode', (
    tester,
  ) async {
    final client = _DetailClient();
    final movie = VodStream(
      43,
      'A Patient Story (2026)',
      '',
      '7',
      'mp4',
      7.2,
      '1720000000',
    );

    await pumpAt(
      tester,
      MovieDetailScreen(client: client, movie: movie),
      const Size(1280, 800),
      palette: lightPalette,
    );

    expect(find.byType(DetailMetadataSkeleton), findsOneWidget);
    expect(find.byType(DetailBackdropPlaceholder), findsWidgets);
    final playLabel = tester.widget<Text>(find.text('Play film'));
    expect(playLabel.style?.color, onAccent);

    const synopsis =
        'A clear synopsis remains readable while the artwork finishes loading.';
    client.movieInfo.complete(
      VodInfo(
        plot: synopsis,
        cast: '',
        director: '',
        genre: '',
        releaseDate: '',
        rating: 0,
        duration: '',
        image: '',
        backdrop: '',
        containerExtension: 'mp4',
      ),
    );
    await tester.pump();

    final synopsisCopies = tester.widgetList<Text>(find.text(synopsis));
    expect(synopsisCopies.any((text) => text.style?.color == muted), isTrue);
    expect(contrastRatio(muted, bg), greaterThanOrEqualTo(4.5));
    expect(tester.takeException(), isNull);
    await disposeUi(tester);
  });

  testWidgets('series detail becomes a TV season archive', (tester) async {
    final client = _DetailClient();
    await pumpAt(
      tester,
      SeriesDetailScreen(
        client: client,
        seriesId: 91,
        title: 'Signal House',
        preview: Series(
          91,
          'Signal House',
          '',
          'An unusual house broadcasts every night.',
          'Drama',
          8.2,
          '2025',
          '3',
        ),
      ),
      const Size(1280, 900),
    );
    await tester.pump();

    expect(find.text('SEASON ARCHIVE'), findsOneWidget);
    expect(find.text('CHOOSE A CHAPTER'), findsOneWidget);
    expect(find.text('EPISODE 01'), findsWidgets);
    expect(find.text('Play next'), findsOneWidget);
    expect(
      tester.getSize(find.byKey(const ValueKey('series-detail-back'))),
      const Size(46, 46),
    );
    expect(client.seriesInfoCalls, 1);
    expect(tester.takeException(), isNull);
    await disposeUi(tester);
  });

  testWidgets('TV episode actions form a complete horizontal focus route', (
    tester,
  ) async {
    final client = _DetailClient();
    var playCalls = 0;
    var downloadCalls = 0;
    int? openedIndex;
    await pumpAt(
      tester,
      SeriesDetailScreen(
        client: client,
        seriesId: 91,
        title: 'Signal House',
        episodeOpener: (items, index) {
          playCalls++;
          openedIndex = index;
        },
        episodeDownloader: (episode, info) => downloadCalls++,
      ),
      const Size(1280, 900),
    );
    await tester.pump(const Duration(milliseconds: 400));

    FocusNode node(String label) => FocusManager.instance.rootScope.descendants
        .firstWhere((candidate) => candidate.debugLabel == label);

    node('Episode 1 play').requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(playCalls, 1);
    expect(openedIndex, 0);
    expect(downloadCalls, 0);

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(
      FocusManager.instance.primaryFocus?.debugLabel,
      'Episode 1 download',
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(playCalls, 1);
    expect(downloadCalls, 1);

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'Episode 2 play');

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pump();
    expect(
      FocusManager.instance.primaryFocus?.debugLabel,
      'Episode 1 download',
    );
    expect(tester.takeException(), isNull);
    await disposeUi(tester);
  });

  testWidgets('series episodes render on a phone without layout failures', (
    tester,
  ) async {
    final client = _DetailClient();
    List<PlayerItem>? openedItems;
    int? openedIndex;
    await pumpAt(
      tester,
      SeriesDetailScreen(
        client: client,
        seriesId: 91,
        title: 'Signal House',
        episodeOpener: (items, index) {
          openedItems = items;
          openedIndex = index;
        },
      ),
      const Size(390, 844),
    );
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.text('CHOOSE A CHAPTER'), findsOneWidget);
    expect(find.text('EPISODE 01'), findsWidgets);
    expect(find.text('The Signal'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.ensureVisible(find.text('The Signal'));
    await tester.pump();
    await tester.tap(find.text('The Signal'));
    await tester.pump();

    expect(openedIndex, 0);
    expect(openedItems, hasLength(2));
    expect(openedItems!.first.title, 'Signal House · The Signal');
    expect(
      openedItems!.first.url,
      endsWith('/series/viewer/test-only/101.mp4'),
    );
    expect(tester.takeException(), isNull);
    await disposeUi(tester);
  });

  test('catalog cache deduplicates in-flight categories and streams', () async {
    final client = _CacheClient();

    final firstCategories = CatalogCache.instance.vod(client);
    final secondCategories = CatalogCache.instance.vod(client);
    expect(identical(firstCategories, secondCategories), isTrue);
    client.categories.complete([Category('7', 'Cinema')]);
    expect(await firstCategories, hasLength(1));
    expect(await secondCategories, hasLength(1));
    expect(client.categoryCalls, 1);

    final firstStreams = CatalogCache.instance.vodStreams(client, '7');
    final secondStreams = CatalogCache.instance.vodStreams(client, '7');
    expect(identical(firstStreams, secondStreams), isTrue);
    client.streams.complete([
      VodStream(42, 'The Last Signal', '', '7', 'mp4', 7.6, ''),
    ]);
    expect(await firstStreams, hasLength(1));
    expect(await secondStreams, hasLength(1));
    expect(client.streamCalls, 1);
  });

  test(
    'global search imports providers that only expose category catalogs',
    () async {
      final client = _CategoryOnlyClient();
      addTearDown(client.close);

      final page = await CatalogCache.instance.vodPage(client, query: 'second');

      expect(page.items.single.name, 'Second Film');
      expect(client.requestedCategories, containsAll(['one', 'two']));
      expect(client.requestedCategories, isNot(contains(null)));
    },
  );

  testWidgets('Home loads a bounded spotlight and visible collections', (
    tester,
  ) async {
    final client = _HomeClient();
    await pumpAt(
      tester,
      HomeScreen(client: client, onBrowse: () {}),
      const Size(390, 844),
    );
    await waitFor(tester, () => client.vodCategoryCalls == 1);

    expect(client.vodCategoryCalls, 1);
    await waitFor(tester, () => client.vodStreamCategories.isNotEmpty);
    await waitFor(tester, () => client.vodStreamCategories.contains(null));
    expect(client.vodStreamCategories.toSet(), contains('1'));
    expect(
      client.vodStreamCategories.toSet().difference({null, '1', '2'}),
      isEmpty,
    );
    expect(find.byType(HomeScreen), findsOneWidget);
    expect(find.text('Customize'), findsOneWidget);
    expect(find.text('Recently added'), findsNothing);
    expect(find.text('Browse all movies'), findsOneWidget);
    expect(tester.takeException(), isNull);

    expect(client.seriesCategoryCalls, 0);
    expect(client.liveCategoryCalls, 0);
    await tester.tap(find.text('Customize'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('Build your own front row'), findsOneWidget);
    await disposeUi(tester);
  });

  testWidgets('Home renders only the viewer-selected category kind', (
    tester,
  ) async {
    final client = _HomeClient();
    await HomeConfig.instance.activate(client.creds);
    HomeConfig.instance.toggle(const ShelfRef('series', '3', 'Drama'));
    await pumpAt(
      tester,
      HomeScreen(client: client, onBrowse: () {}),
      const Size(390, 844),
    );
    await waitFor(tester, () => client.seriesCategoryCalls == 1);
    await tester.scrollUntilVisible(
      find.text('Drama'),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pump();

    expect(find.text('Drama'), findsOneWidget);
    expect(client.seriesStreamCategories, contains('3'));
    expect(client.liveCategoryCalls, 0);
    expect(
      client.vodStreamCategories.toSet().difference({null, '1', '2'}),
      isEmpty,
    );
    expect(tester.takeException(), isNull);
    await disposeUi(tester);
  });

  testWidgets('Movies browse loads one category instead of the whole catalog', (
    tester,
  ) async {
    final client = _HomeClient();
    addTearDown(client.close);

    await pumpAt(
      tester,
      SearchScreen(client: client, initialSection: 'movie'),
      const Size(1280, 800),
    );
    await waitFor(tester, () => client.vodCategoryCalls == 1);
    await waitFor(tester, () => client.vodStreamCategories.contains('1'));
    await waitFor(
      tester,
      () => find.text('The Last Signal').evaluate().isNotEmpty,
    );

    expect(client.vodCategoryCalls, 1);
    expect(client.seriesCategoryCalls, 0);
    expect(client.liveCategoryCalls, 0);
    expect(client.vodStreamCategories, contains('1'));
    expect(client.vodStreamCategories, isNot(contains(null)));
    expect(find.text('The Last Signal'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await disposeUi(tester);
  });

  testWidgets(
    'resume refresh keeps the last good catalog visible while provider stalls',
    (tester) async {
      final client = _LongSessionRefreshClient();
      addTearDown(client.close);

      await pumpAt(
        tester,
        SearchScreen(client: client, initialSection: 'movie'),
        const Size(1280, 800),
      );
      await waitFor(
        tester,
        () => find.text('Long Session Movie').evaluate().isNotEmpty,
      );

      client.stall = true;
      refreshContent();
      await tester.pump();
      await tester.pump(const Duration(seconds: 2));

      expect(find.text('Long Session Movie'), findsOneWidget);
      expect(find.byType(GridLoading), findsNothing);
      expect(tester.takeException(), isNull);

      await disposeUi(tester);
    },
  );

  testWidgets('catalog D-pad reaches Sort and returns to the content grid', (
    tester,
  ) async {
    DeviceProfile.isTelevision = true;
    addTearDown(() => DeviceProfile.isTelevision = false);
    final client = _HomeClient();
    final searchKey = GlobalKey<SearchScreenState>();
    final railFocus = FocusNode(debugLabel: 'Movies shell rail');
    final topFocus = FocusNode(debugLabel: 'Catalog command search');
    addTearDown(client.close);
    addTearDown(railFocus.dispose);
    addTearDown(topFocus.dispose);

    await pumpAt(
      tester,
      Column(
        children: [
          RemoteTap(
            focusNode: topFocus,
            onTap: () {},
            child: const SizedBox(width: 300, height: 52),
          ),
          Expanded(
            child: Row(
              children: [
                RemoteTap(
                  focusNode: railFocus,
                  onTap: () {},
                  child: const SizedBox(width: 72, height: 72),
                ),
                Expanded(
                  child: SearchScreen(
                    key: searchKey,
                    client: client,
                    initialSection: 'movie',
                    shellRailFocusNode: railFocus,
                    shellTopFocusNode: topFocus,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
      const Size(1280, 800),
    );
    await waitFor(
      tester,
      () => find.text('The Last Signal').evaluate().isNotEmpty,
    );

    searchKey.currentState!.focusCatalogEntry();
    await tester.pump();
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'movie category 1');
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'movie category 2');
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pump();

    final categoryFinder = find.ancestor(
      of: find.text('Premieres'),
      matching: find.byType(FocusableActionDetector),
    );
    final category = tester.widget<FocusableActionDetector>(
      categoryFinder.first,
    );
    category.focusNode!.requestFocus();
    await tester.pump();

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    final tileFinder = find.ancestor(
      of: find.text('The Last Signal'),
      matching: find.byType(FocusableActionDetector),
    );
    final tile = tester.widget<FocusableActionDetector>(tileFinder.first);
    expect(tile.focusNode!.hasFocus, isTrue);

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pump();
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'Catalog sort');

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pump();
    await tester.pump();
    expect(
      FocusManager.instance.primaryFocus?.debugLabel,
      'Catalog command search',
    );
    tile.focusNode!.requestFocus();
    await tester.pump();

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pump();
    expect(category.focusNode!.hasFocus, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(tile.focusNode!.hasFocus, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pump();
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'Catalog sort');

    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pumpAndSettle();
    expect(find.text('A–Z'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    expect(tile.focusNode!.hasFocus, isTrue);

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pump();
    expect(category.focusNode!.hasFocus, isTrue);

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pump();
    expect(railFocus.hasFocus, isTrue);
    expect(tester.takeException(), isNull);

    await disposeUi(tester);
  });

  testWidgets('catalog focus crosses columns and scrolls back upward', (
    tester,
  ) async {
    final client = _PagedClient();
    addTearDown(client.close);
    await pumpAt(
      tester,
      FocusTraversalGroup(
        policy: RemoteFocusTraversalPolicy(),
        child: SearchScreen(client: client, initialSection: 'movie'),
      ),
      const Size(1280, 800),
    );
    await waitFor(
      tester,
      () => find.text('Movie 60 (2026)').evaluate().isNotEmpty,
    );

    final category = tester.widget<FocusableActionDetector>(
      find
          .ancestor(
            of: find.text('Large library'),
            matching: find.byType(FocusableActionDetector),
          )
          .first,
    );
    category.focusNode!.requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'Catalog tile 0');

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'Catalog tile 1');
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'Catalog tile 2');
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pump();
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'Catalog tile 1');

    final grid = tester.widget<GridView>(find.byType(GridView));
    for (var i = 0; i < 6; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      expect(
        FocusManager.instance.primaryFocus?.debugLabel,
        startsWith('Catalog tile '),
      );
    }
    final lowerOffset = grid.controller!.offset;
    expect(lowerOffset, greaterThan(0));

    for (var i = 0; i < 4; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pumpAndSettle();
    }
    expect(grid.controller!.offset, lessThan(lowerOffset));
    expect(tester.takeException(), isNull);
    await disposeUi(tester);
  });

  testWidgets(
    'returning from a clicked movie restores that scrolled grid tile',
    (tester) async {
      final client = _PagedClient();
      addTearDown(client.close);
      await pumpAt(
        tester,
        SearchScreen(client: client, initialSection: 'movie'),
        const Size(1280, 800),
      );
      await waitFor(
        tester,
        () => find.byType(PosterCard).evaluate().isNotEmpty,
      );
      final grid = tester.widget<GridView>(find.byType(GridView)).controller!;
      grid.jumpTo(700);
      await tester.pumpAndSettle();
      final viewport = tester.getRect(find.byType(GridView));
      final target = find.byWidgetPredicate((widget) {
        if (widget is! PosterCard) return false;
        final box = widget.focusNode?.context?.findRenderObject() as RenderBox?;
        if (box == null || !box.hasSize) return false;
        final rect = box.localToGlobal(Offset.zero) & box.size;
        return rect.top >= viewport.top && rect.bottom <= viewport.bottom;
      }).first;
      final tile = tester.widget<PosterCard>(target).focusNode!;
      final offset = grid.offset;
      await tester.tap(target);
      await tester.pumpAndSettle();
      expect(find.byType(MovieDetailScreen), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(tile.hasFocus, isTrue);
      expect(grid.offset, closeTo(offset, 1));
      await disposeUi(tester);
    },
  );

  testWidgets(
    'reopening a previously scrolled category restores visible grid focus',
    (tester) async {
      DeviceProfile.isTelevision = true;
      addTearDown(() => DeviceProfile.isTelevision = false);
      final client = _MultiCategoryPagedClient();
      final key = GlobalKey<SearchScreenState>();
      addTearDown(client.close);

      await pumpAt(
        tester,
        FocusTraversalGroup(
          policy: RemoteFocusTraversalPolicy(),
          child: SearchScreen(
            key: key,
            client: client,
            initialSection: 'movie',
          ),
        ),
        const Size(1280, 800),
      );
      await waitFor(
        tester,
        () => find.text('First Movie 60 (2026)').evaluate().isNotEmpty,
      );

      key.currentState!.focusCatalogEntry();
      await tester.pump();
      expect(
        FocusManager.instance.primaryFocus?.debugLabel,
        'movie category one',
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();

      for (var i = 0; i < 7; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pumpAndSettle();
      }
      final grid = tester.widget<GridView>(find.byType(GridView));
      expect(grid.controller!.offset, greaterThan(0));
      final previousTile = FocusManager.instance.primaryFocus;
      expect(previousTile?.debugLabel, isNot('Catalog tile 0'));

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pumpAndSettle();
      expect(
        FocusManager.instance.primaryFocus?.debugLabel,
        'movie category one',
      );

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump(const Duration(milliseconds: 240));
      await waitFor(
        tester,
        () => find.text('Second Movie 60 (2026)').evaluate().isNotEmpty,
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump(const Duration(milliseconds: 240));
      await tester.pumpAndSettle();
      expect(
        FocusManager.instance.primaryFocus?.debugLabel,
        'movie category one',
      );

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pumpAndSettle();
      expect(
        FocusManager.instance.primaryFocus?.debugLabel,
        startsWith('Catalog tile '),
      );

      final focusedContext = FocusManager.instance.primaryFocus!.context!;
      expect(FocusManager.instance.primaryFocus, same(previousTile));
      final focusedBox = focusedContext.findRenderObject()! as RenderBox;
      final gridBox = tester.renderObject<RenderBox>(find.byType(GridView));
      final focusedRect =
          focusedBox.localToGlobal(Offset.zero) & focusedBox.size;
      final gridRect = gridBox.localToGlobal(Offset.zero) & gridBox.size;
      expect(gridRect.contains(focusedRect.center), isTrue);

      await disposeUi(tester);
    },
  );

  testWidgets(
    'TV category browsing bounds retained pages and remains focusable',
    (tester) async {
      DeviceProfile.isTelevision = true;
      addTearDown(() => DeviceProfile.isTelevision = false);
      final client = _ManyCategoriesClient();
      final key = GlobalKey<SearchScreenState>();
      addTearDown(client.close);
      await pumpAt(
        tester,
        SearchScreen(key: key, client: client, initialSection: 'movie'),
        const Size(1280, 800),
      );
      await waitFor(
        tester,
        () => key.currentState?.debugLoadedResultCount == 48,
      );
      key.currentState!.focusCatalogEntry();
      await tester.pump();
      // Visit more categories than the memory budget using real remote events.
      for (var i = 1; i < 14; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pump(const Duration(milliseconds: 260));
        await tester.pump();
        expect(key.currentState!.debugLoadedResultCount, greaterThan(0));
        expect(
          key.currentState!.debugRetainedCategoryCount,
          lessThanOrEqualTo(6),
        );
        expect(
          key.currentState!.debugRetainedResultCount,
          lessThanOrEqualTo(6 * 96),
        );
      }
      // A burst of repeat presses must still leave an attached grid focus target.
      for (var i = 0; i < 10; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
        await tester.pump(const Duration(milliseconds: 15));
      }
      await tester.pump(const Duration(milliseconds: 260));
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pumpAndSettle();
      expect(
        FocusManager.instance.primaryFocus?.debugLabel,
        startsWith('Catalog tile '),
      );
      expect(client.vodStreamCalls, greaterThan(6));
      expect(tester.takeException(), isNull);
      await disposeUi(tester);
    },
  );

  testWidgets(
    'merged categories page through every item instead of keeping the full grid',
    (tester) async {
      final client = _MultiCategoryPagedClient();
      final key = GlobalKey<SearchScreenState>();
      addTearDown(client.close);
      final organization = CatalogOrganization()
        ..merge('movie', ['one', 'two'], 'Both libraries');
      await CatalogOrganizationStore.instance.save(client.creds, organization);
      await pumpAt(
        tester,
        SearchScreen(key: key, client: client, initialSection: 'movie'),
        const Size(1280, 800),
      );
      await waitFor(
        tester,
        () => key.currentState?.debugLoadedResultCount == 48,
      );
      for (
        var attempt = 0;
        attempt < 12 && key.currentState!.debugLoadedResultCount < 120;
        attempt++
      ) {
        await tester.fling(find.byType(GridView), const Offset(0, -1200), 2500);
        await tester.pump(const Duration(milliseconds: 100));
      }
      await waitFor(
        tester,
        () => key.currentState!.debugLoadedResultCount == 120,
      );
      expect(tester.takeException(), isNull);
      await disposeUi(tester);
    },
  );

  testWidgets('a merged group reloads when its only visible member changes', (
    tester,
  ) async {
    final client = _CategoryOnlyClient();
    addTearDown(client.close);
    final organization = CatalogOrganization()
      ..merge('movie', ['one', 'two'], 'My group')
      ..setHidden('movie', 'one', true);
    await CatalogOrganizationStore.instance.save(client.creds, organization);
    await pumpAt(
      tester,
      SearchScreen(client: client, initialSection: 'movie'),
      const Size(1280, 800),
    );
    await waitFor(tester, () => find.text('Second Film').evaluate().isNotEmpty);
    expect(
      client.requestedCategories,
      isNot(contains(startsWith('lumen-merge::'))),
    );

    organization
      ..setHidden('movie', 'two', true)
      ..setHidden('movie', 'one', false);
    await CatalogOrganizationStore.instance.save(client.creds, organization);
    await waitFor(tester, () => find.text('First Film').evaluate().isNotEmpty);
    expect(find.text('Second Film'), findsNothing);
    await disposeUi(tester);
  });

  testWidgets('Newest sorts merged movies by the year in their titles', (
    tester,
  ) async {
    final client = _YearClient();
    addTearDown(client.close);
    await CatalogOrganizationStore.instance.save(
      client.creds,
      CatalogOrganization()..merge('movie', ['one', 'two'], 'My group'),
    );
    await pumpAt(
      tester,
      SearchScreen(client: client, initialSection: 'movie'),
      const Size(1280, 800),
    );
    String firstTitle() =>
        tester.widget<PosterCard>(find.byType(PosterCard).first).name;
    await waitFor(tester, () => find.byType(PosterCard).evaluate().length == 2);
    expect(firstTitle(), 'Old Film (1998)');
    await tester.tap(find.text('Recently added'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Newest'));
    await tester.pumpAndSettle();
    expect(firstTitle(), 'New Film (2025)');
    await disposeUi(tester);
  });

  testWidgets('opening a specific category survives slow provider metadata', (
    tester,
  ) async {
    final client = _CacheClient();
    addTearDown(client.close);
    await pumpAt(
      tester,
      SearchScreen(
        client: client,
        initialSection: 'movie',
        initialCategory: 'two',
      ),
      const Size(1280, 800),
    );
    client.categories.complete([
      Category('one', 'First'),
      Category('two', 'Second'),
    ]);
    client.streams.complete([VodStream(1, 'Visible', '', 'two', 'mp4', 8, '')]);
    await waitFor(tester, () => find.text('Visible').evaluate().isNotEmpty);
    expect(
      tester.widget<GridView>(find.byType(GridView)).key.toString(),
      contains(':two:'),
    );
    await disposeUi(tester);
  });

  testWidgets('All channels finds visible stations beyond hidden pages', (
    tester,
  ) async {
    final client = _FilteredLiveClient();
    addTearDown(client.close);
    await CatalogOrganizationStore.instance.save(
      client.creds,
      CatalogOrganization()..setHidden('live', 'a', true),
    );
    await pumpAt(
      tester,
      SearchScreen(
        client: client,
        initialSection: 'live',
        initialCategory: 'all',
      ),
      const Size(1280, 800),
    );
    await waitFor(
      tester,
      () => find.text('Station 1096').evaluate().isNotEmpty,
    );
    expect(find.text('Station 1000'), findsNothing);
    expect(find.text('Nothing here.'), findsNothing);
    await disposeUi(tester);
  });

  testWidgets('TV keeps the focused channel on resume and after tab switches', (
    tester,
  ) async {
    DeviceProfile.isTelevision = true;
    addTearDown(() => DeviceProfile.isTelevision = false);
    final client = _FilteredLiveClient();
    addTearDown(client.close);
    await pumpAt(
      tester,
      HomeShell(client: client, onLogout: () async {}, onSwitch: (_) {}),
      const Size(1280, 800),
    );
    Future<void> openTab(String name) async {
      await tester.tap(find.byTooltip(name));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
    }

    await openTab('Live');
    await waitFor(tester, () => find.byType(ChannelCard).evaluate().isNotEmpty);
    final catalog = tester.state<SearchScreenState>(find.byType(SearchScreen));
    catalog.focusCatalogEntry();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    for (var i = 0; i < 14; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
    }
    final channel = FocusManager.instance.primaryFocus!;
    final grid = tester.widget<GridView>(find.byType(GridView)).controller!;
    final offset = grid.offset;
    expect(offset, greaterThan(0));
    expect(
      int.parse(channel.debugLabel!.split(' ').last),
      greaterThanOrEqualTo(48),
    );
    final before = contentRefresh.value;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    // The shell measures real time while Android's native player is in front.
    await tester.runAsync(
      () => Future<void>.delayed(catalogResumeRefreshGrace),
    );
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(contentRefresh.value, greaterThan(before));
    expect(FocusManager.instance.primaryFocus, same(channel));
    expect(grid.offset, closeTo(offset, 1));

    for (final tab in ['Movies', 'Series', 'Live']) {
      await openTab(tab);
    }
    catalog.focusCatalogEntry();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    expect(FocusManager.instance.primaryFocus, same(channel));
    expect(find.byType(ChannelCard), findsWidgets);
    expect(tester.takeException(), isNull);
    await disposeUi(tester);
  });

  testWidgets('Movies browse appends a second page near the grid end', (
    tester,
  ) async {
    final client = _PagedClient();
    final key = GlobalKey<SearchScreenState>();
    addTearDown(client.close);

    await pumpAt(
      tester,
      SearchScreen(key: key, client: client, initialSection: 'movie'),
      const Size(1280, 800),
    );
    await waitFor(tester, () => key.currentState?.debugLoadedResultCount == 48);

    expect(client.vodCategoryCalls, 1);
    expect(client.vodStreamCalls, 1);

    for (
      var attempt = 0;
      attempt < 6 && key.currentState?.debugLoadedResultCount == 48;
      attempt++
    ) {
      await tester.fling(find.byType(GridView), const Offset(0, -1200), 2500);
      await tester.pump(const Duration(milliseconds: 100));
    }
    await waitFor(tester, () => key.currentState?.debugLoadedResultCount == 60);

    expect(client.vodStreamCalls, 1);
    expect(tester.takeException(), isNull);
    await disposeUi(tester);
  });

  testWidgets(
    'Live keeps loaded rows and remote focus after catalog revisions',
    (tester) async {
      DeviceProfile.isTelevision = true;
      addTearDown(() => DeviceProfile.isTelevision = false);
      final client = _PagedLiveClient();
      final key = GlobalKey<SearchScreenState>();
      addTearDown(client.close);

      await pumpAt(
        tester,
        SearchScreen(key: key, client: client, initialSection: 'live'),
        const Size(1280, 800),
      );
      await waitFor(
        tester,
        () => key.currentState?.debugLoadedResultCount == 48,
      );

      for (
        var attempt = 0;
        attempt < 6 && key.currentState!.debugLoadedResultCount == 48;
        attempt++
      ) {
        await tester.fling(find.byType(GridView), const Offset(0, -1200), 2500);
        await tester.pump(const Duration(milliseconds: 100));
      }
      await waitFor(
        tester,
        () => key.currentState!.debugLoadedResultCount > 48,
      );
      final loadedBeforeRevision = key.currentState!.debugLoadedResultCount;

      // Late logo/category upgrades must not replace a scrolled catalog with
      // its first page or strand the TV remote on a disposed tile.
      CatalogCache.instance.revision.value++;
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(key.currentState!.debugLoadedResultCount, loadedBeforeRevision);

      key.currentState!.focusCatalogEntry();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pumpAndSettle();
      expect(
        FocusManager.instance.primaryFocus?.debugLabel,
        startsWith('Catalog tile '),
      );
      for (var step = 0; step < 8; step++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pump(const Duration(milliseconds: 20));
      }
      await tester.pumpAndSettle();
      expect(
        FocusManager.instance.primaryFocus?.debugLabel,
        startsWith('Catalog tile '),
      );
      expect(key.currentState!.debugLoadedResultCount, loadedBeforeRevision);

      // Returning from long-running native playback triggers a full refresh.
      // Keep the focused tile even when it is beyond the first page.
      int focusedIndex() => int.parse(
        FocusManager.instance.primaryFocus!.debugLabel!.split(' ').last,
      );
      while (focusedIndex() < 48) {
        final previous = focusedIndex();
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pumpAndSettle();
        expect(focusedIndex(), greaterThan(previous));
      }
      final focus = FocusManager.instance.primaryFocus!;
      final grid = tester.widget<GridView>(find.byType(GridView)).controller!;
      final offset = grid.offset;
      final loadedBeforeRefresh = key.currentState!.debugLoadedResultCount;
      refreshContent();
      for (var frame = 0; frame < 10; frame++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(key.currentState!.debugLoadedResultCount, loadedBeforeRefresh);
      expect(FocusManager.instance.primaryFocus, same(focus));
      expect(grid.offset, closeTo(offset, 1));
      String focusedChannel() => tester
          .widgetList<ChannelCard>(find.byType(ChannelCard))
          .singleWhere((card) => card.focusNode?.hasPrimaryFocus ?? false)
          .name;
      final channel = focusedChannel();
      client.reorder = true;
      refreshContent();
      await tester.pumpAndSettle();
      expect(focusedChannel(), channel);

      expect(tester.takeException(), isNull);
      await disposeUi(tester);
    },
  );

  testWidgets('Search section chips use readable content on accent fills', (
    tester,
  ) async {
    final client = _HomeClient();
    addTearDown(client.close);

    await pumpAt(tester, SearchScreen(client: client), const Size(1280, 800));

    final selectedAllLabel = tester.widget<Text>(find.text('All'));
    expect(selectedAllLabel.style?.color, onAccent);
    expect(
      contrastRatio(selectedAllLabel.style!.color!, accent),
      greaterThanOrEqualTo(4.5),
    );
    expect(tester.takeException(), isNull);

    await disposeUi(tester);
  });

  testWidgets('Search D-pad leaves the keyboard and reaches media tiles', (
    tester,
  ) async {
    final client = _HomeClient();
    final key = GlobalKey<SearchScreenState>();
    final railFocus = FocusNode(debugLabel: 'Search shell rail');
    DeviceProfile.isTelevision = true;
    addTearDown(() => DeviceProfile.isTelevision = false);
    addTearDown(client.close);
    addTearDown(railFocus.dispose);

    await pumpAt(
      tester,
      Row(
        children: [
          RemoteTap(
            focusNode: railFocus,
            onTap: () {},
            child: const SizedBox(width: 72, height: 72),
          ),
          Expanded(
            child: SearchScreen(
              key: key,
              client: client,
              shellRailFocusNode: railFocus,
            ),
          ),
        ],
      ),
      const Size(1280, 800),
    );

    key.currentState!.focusSearch();
    await tester.pump();
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'Search library');

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    expect(
      FocusManager.instance.primaryFocus?.debugLabel,
      'Search section all',
    );

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(
      FocusManager.instance.primaryFocus?.debugLabel,
      'Search section movie',
    );
    await waitFor(
      tester,
      () => find.text('The Last Signal').evaluate().isNotEmpty,
    );

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await waitFor(
      tester,
      () => FocusManager.instance.primaryFocus?.debugLabel == 'Catalog tile 0',
    );

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pump();
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'Search category');
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pump();
    expect(
      FocusManager.instance.primaryFocus?.debugLabel,
      'Search section movie',
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pump();
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'Search shell rail');
    expect(tester.takeException(), isNull);
    await disposeUi(tester);
  });

  testWidgets('Search opens and reopens the TV keyboard with the remote', (
    tester,
  ) async {
    final client = _HomeClient();
    final key = GlobalKey<SearchScreenState>();
    DeviceProfile.isTelevision = true;
    addTearDown(() => DeviceProfile.isTelevision = false);
    addTearDown(client.close);
    const nativeChannel = MethodChannel('lumen/tv_text_input');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          nativeChannel,
          (_) async => throw MissingPluginException(),
        );
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(nativeChannel, null),
    );

    await pumpAt(
      tester,
      SearchScreen(key: key, client: client),
      const Size(1280, 800),
    );

    key.currentState!.focusSearch();
    await tester.pump();
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'Search library');
    expect(tester.testTextInput.isVisible, isFalse);

    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pumpAndSettle();
    expect(find.text('TYPE WITH YOUR REMOTE'), findsOneWidget);
    await tester.tap(find.text('s'));
    await tester.pump();
    final field = tester.widget<TextField>(find.byType(TextField));
    expect(field.controller!.text, 's');
    await tester.pump(const Duration(milliseconds: 330));
    await waitFor(
      tester,
      () => find.text('The Last Signal').evaluate().isNotEmpty,
    );
    await tester.tap(find.text('DONE'));
    await tester.pumpAndSettle();
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'Search library');

    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pumpAndSettle();
    expect(find.text('TYPE WITH YOUR REMOTE'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await disposeUi(tester);
  });

  testWidgets('global Search results have deterministic shelf focus', (
    tester,
  ) async {
    final client = _HomeClient();
    final key = GlobalKey<SearchScreenState>();
    DeviceProfile.isTelevision = true;
    addTearDown(() => DeviceProfile.isTelevision = false);
    addTearDown(client.close);

    await pumpAt(
      tester,
      SearchScreen(key: key, client: client),
      const Size(1280, 800),
    );
    final field = tester.widget<TextField>(find.byType(TextField));
    field.controller!.text = 'Signal';
    field.onChanged?.call('Signal');
    await tester.pump(const Duration(milliseconds: 330));
    await waitFor(
      tester,
      () => find.text('The Last Signal').evaluate().isNotEmpty,
    );

    key.currentState!.focusSearch();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await waitFor(
      tester,
      () =>
          FocusManager.instance.primaryFocus?.debugLabel ==
          'Search movie result 0',
    );
    expect(tester.takeException(), isNull);
    await disposeUi(tester);
  });

  testWidgets('global Search marks unfinished media groups as loading', (
    tester,
  ) async {
    final client = _StaggeredSearchClient();
    addTearDown(client.close);

    await pumpAt(tester, SearchScreen(client: client), const Size(1280, 800));
    final field = tester.widget<TextField>(find.byType(TextField));
    field.controller!.text = 'Signal';
    field.onChanged?.call('Signal');
    await tester.pump(const Duration(milliseconds: 330));
    await waitFor(
      tester,
      () => find.text('Signal Movie').evaluate().isNotEmpty,
    );

    expect(find.text('Series'), findsAtLeastNWidgets(1));
    expect(find.text('Channels'), findsAtLeastNWidgets(1));
    expect(find.text('Loading'), findsNWidgets(2));

    client.seriesResults.complete(const []);
    client.liveResults.complete(const []);
    await tester.pumpAndSettle();

    expect(find.text('Loading'), findsNothing);
    expect(find.text('Signal Movie'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await disposeUi(tester);
  });
}
