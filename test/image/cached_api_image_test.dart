/*
 * Copyright Krafter SAS <developer@krafter.io>
 * MIT License (see LICENSE file).
 */

import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:material_ui/material_ui.dart' hide ImageCache;
import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_fastedgy/flutter_fastedgy.dart';

final _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk'
  'YPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==',
);

class _ScriptedAdapter implements HttpClientAdapter {
  bool offline = false;
  final List<String> calls = [];
  final List<String> renditions = [];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    calls.add('${options.method} ${options.path}');
    renditions.add(
      '${options.queryParameters['w']}x${options.queryParameters['h']}',
    );

    if (offline) {
      throw DioException(
        requestOptions: options,
        type: DioExceptionType.connectionError,
        error: 'offline',
      );
    }

    return ResponseBody.fromBytes(
      _png,
      200,
      headers: {
        Headers.contentTypeHeader: ['image/png'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

class _AppPlaceholders extends ImagePlaceholders {
  @override
  Widget error(BuildContext context, {double? width, double? height}) =>
      const Text('app error', textDirection: TextDirection.ltr);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _ScriptedAdapter adapter;
  late DriftLocalImageStore imageStore;

  setUpAll(() {
    dotenv.loadFromString(envString: 'API_BASE_URL=http://localhost');
    initializeContainer();

    if (!hasService<Bus>()) {
      container.registerSingleton<Bus>(Bus());
    }
  });

  setUp(() async {
    OfflineDatabase.allowMultipleInstances();
    adapter = _ScriptedAdapter();

    final dio = Dio(BaseOptions(baseUrl: 'http://localhost'));
    dio.httpClientAdapter = adapter;
    final fetcher = Fetcher.create(
      dio: dio,
      bus: getService<Bus>(),
      enableAuth: false,
      enableTimezone: false,
      enableRefreshToken: false,
      enableConnectionRetry: false,
      enableLogging: false,
      enableErrorTransform: false,
    );

    imageStore = DriftLocalImageStore(
      databaseOpener: () => OfflineDatabase(NativeDatabase.memory()),
    );
    await imageStore.open();

    container.registerSingleton<ImageCache>(ImageCache(getService<Bus>()));
    container.registerSingleton<StorageDownloader>(
      StorageDownloader(fetcher, prefix: ''),
    );
    container.registerSingleton<LocalImageStore>(imageStore);
  });

  tearDown(() async {
    container.unregister<ImageCache>();
    container.unregister<StorageDownloader>();
    container.unregister<LocalImageStore>();
    await imageStore.close();
  });

  /// Mounts the widget and settles it with plain pumps.
  ///
  /// No [WidgetTester.runAsync] here: the widget starts its load from a
  /// post-frame callback, which runAsync keeps from ever firing.
  Future<void> pumpImage(
    WidgetTester tester, {
    required String path,
    Widget? placeholder,
    bool withErrorBuilder = true,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 24,
            height: 24,
            child: CachedApiImage(
              path: path,
              width: 24,
              height: 24,
              mode: ImageMode.cover,
              format: 'webp',
              placeholder: placeholder,
              errorBuilder: withErrorBuilder
                  ? (context, error, stackTrace) =>
                        const Text('failed', textDirection: TextDirection.ltr)
                  : null,
            ),
          ),
        ),
      ),
    );

    for (var round = 0; round < 30; round++) {
      await tester.pump(const Duration(milliseconds: 10));
    }
  }

  group('CachedApiImage', () {
    testWidgets('renders a downloaded image', (tester) async {
      await pumpImage(tester, path: 'avatars/a.png');

      expect(find.text('failed'), findsNothing);
      expect(adapter.calls, ['GET /storage/download/avatars/a.png']);
      expect(find.byType(Image), findsOneWidget);
    });

    testWidgets('an image sized by its container fills it', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 200,
                height: 100,
                child: CachedApiImage(
                  path: 'banners/a.png',
                  mode: ImageMode.cover,
                ),
              ),
            ),
          ),
        ),
      );

      for (var round = 0; round < 30; round++) {
        await tester.pump(const Duration(milliseconds: 10));
      }

      expect(tester.getSize(find.byType(Image)), const Size(200, 100));
    });

    testWidgets('serves the mirrored bytes when the server is unreachable', (
      tester,
    ) async {
      // What the image mirror stored: the variant the model declares, not the
      // rendition this widget asks for.
      await imageStore.putVariant(
        'avatars/a.png',
        '256x256|cover|webp',
        _png,
        width: 256,
        height: 256,
      );

      adapter.offline = true;
      await pumpImage(tester, path: 'avatars/a.png');

      // The widget used to go straight to the downloader and show its error
      // builder, leaving mirrored images unusable offline.
      expect(find.text('failed'), findsNothing);
      expect(find.byType(Image), findsOneWidget);
    });

    testWidgets('shows the error builder with nothing mirrored', (
      tester,
    ) async {
      adapter.offline = true;
      await pumpImage(tester, path: 'avatars/missing.png');

      expect(find.text('failed'), findsOneWidget);
    });

    testWidgets('a lazy image downloads once it nears the viewport', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: ListView.builder(
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                itemCount: 5,
                itemExtent: 900,
                itemBuilder: (context, index) => CachedApiImage(
                  path: 'recipes/$index.png',
                  mode: ImageMode.cover,
                  format: 'webp',
                ),
              ),
            ),
          ),
        ),
      );

      for (var round = 0; round < 30; round++) {
        await tester.pump(const Duration(milliseconds: 10));
      }

      expect(adapter.calls, ['GET /storage/download/recipes/0.png']);

      await tester.drag(
        find.byType(SingleChildScrollView),
        const Offset(0, -900),
      );

      for (var round = 0; round < 30; round++) {
        await tester.pump(const Duration(milliseconds: 10));
      }

      expect(adapter.calls, [
        'GET /storage/download/recipes/0.png',
        'GET /storage/download/recipes/1.png',
      ]);
    });

    testWidgets('a lazy image downloads as the drawer holding it slides in', (
      tester,
    ) async {
      final scaffold = GlobalKey<ScaffoldState>();

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            key: scaffold,
            drawer: Drawer(
              width: 320,
              child: SizedBox(
                height: 88,
                child: ListView.separated(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: 18),
                  itemCount: 4,
                  separatorBuilder: (context, index) =>
                      const SizedBox(width: 4),
                  itemBuilder: (context, index) => SizedBox(
                    width: 60,
                    child: CachedApiImage(
                      path: 'avatars/$index.png',
                      width: 56,
                      height: 56,
                    ),
                  ),
                ),
              ),
            ),
            body: const SizedBox.expand(),
          ),
        ),
      );

      scaffold.currentState!.openDrawer();

      for (var round = 0; round < 60; round++) {
        await tester.pump(const Duration(milliseconds: 16));
      }

      expect(adapter.calls, contains('GET /storage/download/avatars/0.png'));
    });

    testWidgets('a lazy image far from the screen shows the bytes in memory', (
      tester,
    ) async {
      Widget page(double offset) => MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: Column(
              children: [
                SizedBox(height: offset),
                const CachedApiImage(
                  path: 'avatars/a.png',
                  width: 56,
                  height: 56,
                ),
              ],
            ),
          ),
        ),
      );

      await tester.pumpWidget(page(0));

      for (var round = 0; round < 30; round++) {
        await tester.pump(const Duration(milliseconds: 10));
      }

      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(page(3000));
      await tester.pump();

      expect(adapter.calls, ['GET /storage/download/avatars/a.png']);
      expect(find.byType(Image), findsOneWidget);
    });

    testWidgets(
      'a lazy image moved to another scrollable watches the new one',
      (tester) async {
        final imageKey = GlobalKey();
        var moved = false;
        late StateSetter setLayout;

        Widget scroller(String name) => SingleChildScrollView(
          key: ValueKey(name),
          child: Column(
            children: [
              const SizedBox(height: 3000),
              CachedApiImage(
                key: imageKey,
                path: 'recipes/far.png',
                width: 24,
                height: 24,
                mode: ImageMode.cover,
                format: 'webp',
              ),
            ],
          ),
        );

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: StatefulBuilder(
                builder: (context, setState) {
                  setLayout = setState;
                  return scroller(moved ? 'second' : 'first');
                },
              ),
            ),
          ),
        );
        await tester.pump();

        setLayout(() => moved = true);
        await tester.pump();
        await tester.pump();

        expect(tester.takeException(), isNull);
        expect(adapter.calls, isEmpty);

        await tester.drag(
          find.byKey(const ValueKey('second')),
          const Offset(0, -3000),
        );

        for (var round = 0; round < 30; round++) {
          await tester.pump(const Duration(milliseconds: 10));
        }

        expect(adapter.calls, ['GET /storage/download/recipes/far.png']);
      },
    );

    testWidgets('draws the error the app registered', (tester) async {
      container.registerSingleton<ImagePlaceholders>(_AppPlaceholders());
      addTearDown(container.unregister<ImagePlaceholders>);

      adapter.offline = true;
      await pumpImage(
        tester,
        path: 'avatars/missing.png',
        withErrorBuilder: false,
      );

      expect(find.text('app error'), findsOneWidget);
    });

    testWidgets('downloads one rendition across a resize animation', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 3.0;
      addTearDown(tester.view.resetDevicePixelRatio);

      // A widget sized by its parent is measured again at every frame: without
      // rounding, the sizes below are eleven renditions to download and eleven
      // variants for the server to encode from the original file.
      for (var side = 80.0; side >= 74.0; side -= 0.6) {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Center(
                child: SizedBox(
                  width: side,
                  height: side,
                  child: const CachedApiImage(
                    path: 'recipes/a.png',
                    mode: ImageMode.cover,
                    format: 'webp',
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 16));
      }

      for (var round = 0; round < 30; round++) {
        await tester.pump(const Duration(milliseconds: 10));
      }

      expect(adapter.renditions, ['256x256']);
    });

    testWidgets(
      'renders a file awaiting its upload without asking the server',
      (tester) async {
        await imageStore.putVariant('local://0001-0000', 'origin', _png);

        await pumpImage(tester, path: 'local://0001-0000');

        expect(find.text('failed'), findsNothing);
        expect(adapter.calls, isEmpty);
        expect(find.byType(Image), findsOneWidget);
      },
    );
  });
}
