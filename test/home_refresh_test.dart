import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lumen_tv/catalog_cache.dart';
import 'package:lumen_tv/library.dart';
import 'package:lumen_tv/models.dart';
import 'package:lumen_tv/refresh.dart';
import 'package:lumen_tv/screens/home_screen.dart';
import 'package:lumen_tv/screens/search_screen.dart';
import 'package:lumen_tv/theme.dart';
import 'package:lumen_tv/widgets.dart';
import 'package:lumen_tv/xtream.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _RefreshClient extends XtreamClient {
  _RefreshClient()
    : super(
        const XtreamCredentials(
          baseUrl: 'https://refresh-regression.example',
          username: 'viewer',
          password: 'secret',
        ),
      );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    activePalette = darkPalette;
    CatalogCache.instance.clear();
    Library.instance.recent.clear();
    Library.instance.progress.clear();
    Library.instance.watched.clear();
  });

  test('spotlight ranks across categories and keeps films without artwork', () {
    VodStream movie(int id, String title, String category, String added) =>
        VodStream(id, title, '', category, 'mp4', 0, added);
    final picks = homeSpotlightMovies([
      movie(10, 'Replay (2022)', 'english', '100'),
      movie(11, 'Newest film', 'other', '400'),
      movie(12, 'Replay (2022) 4K', 'uhd', '200'),
      movie(13, 'Replay (1990)', 'classic', ''),
      movie(11, 'Newest film', 'latest', '400'),
    ]);
    expect(picks.map((m) => m.streamId), [11, 12, 13]);
  });

  testWidgets(
    'Browse all movies opens the full catalog sorted by recently added',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 900);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      final client = XtreamClient(XtreamCredentials.demoProfile);
      addTearDown(client.close);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(darkPalette),
          home: Scaffold(
            body: HomeScreen(client: client, onBrowse: () {}),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      final browse = find.text('Browse all movies');
      await tester.ensureVisible(browse);
      await tester.pumpAndSettle();
      await tester.tap(browse);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      final catalog = tester.widget<SearchScreen>(find.byType(SearchScreen));
      expect(catalog.initialSection, 'movie');
      expect(catalog.initialCategory, 'all');
      expect(find.text('Recently added'), findsWidgets);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('spotlight stops rotating off-screen and resumes when visible', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 900);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final scroll = ScrollController();
    final client = XtreamClient(XtreamCredentials.demoProfile);
    addTearDown(scroll.dispose);
    addTearDown(client.close);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(darkPalette),
        home: Scaffold(
          body: SingleChildScrollView(
            controller: scroll,
            child: Column(
              children: [
                SizedBox(
                  height: 900,
                  child: HomeScreen(client: client, onBrowse: () {}),
                ),
                const SizedBox(height: 1500),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    final counter = find.textContaining(RegExp(r'^\d{2} / \d{2}$'));
    String position() => tester.widget<Text>(counter).data!;
    final initial = position();
    await tester.pump(const Duration(seconds: 8));
    expect(position(), isNot(initial));
    final visible = position();
    scroll.jumpTo(1000);
    await tester.pump();
    await tester.pump(const Duration(seconds: 16));
    expect(position(), visible);
    scroll.jumpTo(0);
    await tester.pump();
    await tester.pump(const Duration(seconds: 8));
    expect(position(), isNot(visible));
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('Home keeps visible content mounted during a slow refresh', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final client = _RefreshClient();
    Completer<List<Category>>? nextCategories;
    Future<List<Category>> loadCategories() =>
        nextCategories?.future ?? Future.value(<Category>[]);

    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(darkPalette),
        home: HomeScreen(
          client: client,
          onBrowse: () {},
          categoryLoader: loadCategories,
        ),
      ),
    );
    await tester.pump();
    for (var i = 0; i < 20; i++) {
      if (find.byType(BrandedLoading).evaluate().isEmpty) break;
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.byType(HomeScreen), findsOneWidget);
    expect(find.byType(BrandedLoading), findsNothing);

    nextCategories = Completer<List<Category>>();
    refreshContent();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.byType(HomeScreen), findsOneWidget);
    expect(find.byType(BrandedLoading), findsNothing);

    nextCategories.complete(<Category>[]);
    await tester.pump(const Duration(milliseconds: 500));
  });

  testWidgets('Home exposes a recently played live channel separately', (
    tester,
  ) async {
    Library.instance.addRecent(
      const MediaRef(
        kind: 'live',
        id: 7,
        name: 'Evening News',
        image: '',
        url: 'https://stream.example/live.ts',
      ),
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(darkPalette),
        home: HomeScreen(
          client: _RefreshClient(),
          onBrowse: () {},
          categoryLoader: () async => <Category>[],
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Recent channels'), findsOneWidget);
    expect(find.text('Evening News'), findsOneWidget);
    expect(find.text('Watch live'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('home-recent-channels-viewport')),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('home-recent-channels-viewport')),
        matching: find.byWidgetPredicate(
          (widget) => widget is ClipRect && widget.child is ShaderMask,
        ),
      ),
      findsOneWidget,
    );
  });

  testWidgets('Home separates resumable VOD from recent live channels', (
    tester,
  ) async {
    Library.instance.progress['movie:42'] = Progress(
      key: 'movie:42',
      title: 'A Half Watched Film',
      poster: '',
      url: 'https://stream.example/movie.mp4',
      ext: 'mp4',
      position: 1200,
      duration: 3600,
      updatedAt: DateTime.now().millisecondsSinceEpoch,
    );
    Library.instance.recent.add(
      const MediaRef(
        kind: 'live',
        id: 9,
        name: 'Live Sports',
        url: 'https://stream.example/live.ts',
      ),
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(darkPalette),
        home: HomeScreen(
          client: _RefreshClient(),
          onBrowse: () {},
          categoryLoader: () async => <Category>[],
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Continue watching'), findsOneWidget);
    expect(find.text('A Half Watched Film'), findsOneWidget);
    expect(find.text('Film · 40m left'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(find.text('Recent channels'), findsOneWidget);
    expect(find.text('Live Sports'), findsOneWidget);
  });
}
