/*
 * Copyright Krafter SAS <developer@krafter.io>
 * MIT License (see LICENSE file).
 */

import 'package:appflowy_editor/appflowy_editor.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/gestures.dart'
    show PointerDeviceKind, kLongPressTimeout;
// ignore: deprecated_member_use
import 'package:flutter/material.dart' as material show Divider;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_fastedgy/flutter_fastedgy.dart' show t;
import 'package:flutter_fastedgy/ui.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/ui_setup.dart';

void main() {
  setUp(setUpUiTestServices);
  tearDown(() {
    resetUiTestServices();
    forceShowBlockAction = false;
  });

  Future<void> onPlatform(
    TargetPlatform platform,
    Future<void> Function() body,
  ) async {
    debugDefaultTargetPlatformOverride = platform;

    try {
      await body();
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  }

  Future<EditorState> pumpPage(
    WidgetTester tester, {
    DocumentLayout? mounted,
    Widget? header,
    String markdown = 'Un\n\nDeux\n\nTrois',
  }) async {
    final state = EditorState(document: markdownToDocument(markdown));
    addTearDown(state.dispose);

    final editor = DocumentEditor(editorState: state, header: header);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: mounted == null
              ? editor
              : ComponentTheme<DocumentLayout>(data: mounted, child: editor),
        ),
      ),
    );
    await tester.pump();

    return state;
  }

  Future<void> caretOn(
    WidgetTester tester,
    EditorState state,
    int block,
  ) async {
    state.selection = Selection.collapsed(Position(path: [block]));
    await tester.pumpAndSettle();
  }

  Finder handles(FastEdgyGlyph glyph) =>
      find.byIcon(FastEdgyIcons.material[glyph]);

  double topOfSecondBlock(WidgetTester tester) =>
      tester.getTopLeft(find.text('Deux', findRichText: true)).dy;

  group('la gouttière et les autres éditeurs', () {
    // A block reads its margin off its builder at the moment that margin draws
    // — the first hover, long after the build — and the package hands out one
    // builder instance for every editor on the screen. A message rendered under
    // the page had left an empty margin on the shared instance, so the block
    // jumped left by the width of the gutter the moment it was hovered.
    testWidgets('survit à un document rendu sous la page', (tester) async {
      await onPlatform(TargetPlatform.macOS, () async {
        final page = EditorState(document: markdownToDocument('* Un item'));
        addTearDown(page.dispose);
        final message = EditorState(document: markdownToDocument('* Une puce'));
        addTearDown(message.dispose);

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: DocumentEditor(
                editorState: page,
                footer: RichTextViewer(
                  editorState: message,
                  features: defaultRichTextFeatures,
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        final item = find.text('Un item', findRichText: true);
        final resting = tester.getTopLeft(item).dx;

        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer(location: Offset.zero);
        addTearDown(mouse.removePointer);

        await mouse.moveTo(tester.getCenter(item));
        await tester.pumpAndSettle();

        expect(tester.getTopLeft(item).dx, resting);
        // The gutter it hangs in, rather than a margin that was never there:
        // both readings would agree just as well on a page that had lost it
        // before the first frame.
        expect(resting, greaterThan(DocumentLayout.standard.gutter));
      });
    });
  });

  group('la gouttière au doigt', () {
    // The editor only shows a block's gutter while it is hovered, and a finger
    // hovers nothing: without this the gutter would never be there at all.
    testWidgets('l\'éditeur lève le verrou du survol', (tester) async {
      await onPlatform(TargetPlatform.iOS, () async {
        await pumpPage(tester);

        expect(forceShowBlockAction, isTrue);
      });
    });

    testWidgets('elle ne se montre que sur le bloc qu\'on écrit', (
      tester,
    ) async {
      await onPlatform(TargetPlatform.iOS, () async {
        final state = await pumpPage(tester);

        expect(handles(FastEdgyGlyph.gripRow), findsNothing);

        await caretOn(tester, state, 1);
        expect(handles(FastEdgyGlyph.gripRow), findsOneWidget);

        await caretOn(tester, state, 2);
        expect(handles(FastEdgyGlyph.gripRow), findsOneWidget);

        state.selection = null;
        await tester.pumpAndSettle();
        expect(handles(FastEdgyGlyph.gripRow), findsNothing);
      });
    });

    testWidgets('une poignée, pas deux boutons dans la marge', (tester) async {
      await onPlatform(TargetPlatform.iOS, () async {
        final state = await pumpPage(tester);
        await caretOn(tester, state, 0);

        expect(handles(FastEdgyGlyph.add), findsNothing);
        expect(handles(FastEdgyGlyph.gripRow), findsOneWidget);
      });
    });

    testWidgets('elle ne coûte pas plus de place qu\'au pointeur', (
      tester,
    ) async {
      late double pointer;

      await onPlatform(TargetPlatform.macOS, () async {
        await pumpPage(tester);
        pointer = topOfSecondBlock(tester);
      });

      await onPlatform(TargetPlatform.iOS, () async {
        final state = await pumpPage(tester);
        await caretOn(tester, state, 0);

        expect(topOfSecondBlock(tester), pointer);
      });
    });

    testWidgets('la tenir déplace vraiment le bloc', (tester) async {
      await onPlatform(TargetPlatform.iOS, () async {
        final state = await pumpPage(tester);
        await caretOn(tester, state, 0);

        final handle = tester.getCenter(handles(FastEdgyGlyph.gripRow));
        // Under the middle of the third block, which is what puts the block
        // after it rather than before: aiming at the line itself is the exact
        // boundary between the two.
        final third =
            tester.getCenter(find.text('Trois', findRichText: true)) +
            const Offset(0, 6);

        final gesture = await tester.startGesture(handle);
        await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
        await gesture.moveTo(third);
        await tester.pump();
        await gesture.up();
        await tester.pumpAndSettle();

        expect(
          state.document.root.children.map((node) => node.delta?.toPlainText()),
          ['Deux', 'Trois', 'Un'],
        );
      });
    });

    testWidgets('la toucher ouvre son menu', (tester) async {
      await onPlatform(TargetPlatform.iOS, () async {
        final state = await pumpPage(tester);
        await caretOn(tester, state, 0);

        expect(find.byType(LongPressDraggable<Node>), findsOneWidget);
        expect(find.byType(Draggable<Node>), findsNothing);

        await tester.tap(handles(FastEdgyGlyph.gripRow));
        await tester.pumpAndSettle();

        expect(find.text(t('Insert a paragraph below')), findsWidgets);
      });
    });

    testWidgets('le menu insère bien le paragraphe', (tester) async {
      await onPlatform(TargetPlatform.iOS, () async {
        final state = await pumpPage(tester);
        await caretOn(tester, state, 0);

        await tester.tap(handles(FastEdgyGlyph.gripRow));
        await tester.pumpAndSettle();
        await tester.tap(find.text(t('Insert a paragraph below')).last);
        await tester.pumpAndSettle();

        expect(state.document.root.children, hasLength(4));
        expect(state.getNodeAtPath([1])?.delta?.toPlainText(), isEmpty);
      });
    });
  });

  group('la colonne que la gouttière occupe', () {
    testWidgets('la page suit la mise en page montée par l\'application', (
      tester,
    ) async {
      await onPlatform(TargetPlatform.iOS, () async {
        final phone = DocumentLayout.standard.copyWith(horizontalPadding: 24);
        final state = await pumpPage(
          tester,
          mounted: phone,
          header: const SizedBox(width: double.infinity, child: Text('Titre')),
        );
        await caretOn(tester, state, 0);

        final text = tester.getTopLeft(find.text('Un', findRichText: true)).dx;

        expect(text, tester.getTopLeft(find.text('Titre')).dx);
        expect(
          tester.getTopLeft(handles(FastEdgyGlyph.gripRow)).dx,
          lessThan(text),
        );
      });
    });
  });

  group('la gouttière au pointeur', () {
    testWidgets('les deux boutons restent dans la marge', (tester) async {
      await onPlatform(TargetPlatform.macOS, () async {
        await pumpPage(tester);

        expect(forceShowBlockAction, isFalse);
        expect(handles(FastEdgyGlyph.add), findsNWidgets(3));
        expect(handles(FastEdgyGlyph.gripRow), findsNWidgets(3));
      });
    });

    testWidgets('une marge étroite donne la poignée seule, sans déborder', (
      tester,
    ) async {
      await onPlatform(TargetPlatform.macOS, () async {
        await pumpPage(
          tester,
          mounted: DocumentLayout.standard.copyWith(horizontalPadding: 24),
        );

        expect(tester.takeException(), isNull);
        expect(handles(FastEdgyGlyph.add), findsNothing);
        expect(handles(FastEdgyGlyph.gripRow), findsNWidgets(3));
        expect(find.byType(Draggable<Node>), findsNWidgets(3));
      });
    });

    testWidgets('un tableau se dessine sous le pointeur qui le traîne', (
      tester,
    ) async {
      await onPlatform(TargetPlatform.macOS, () async {
        final state = await pumpPage(
          tester,
          markdown: '| a | b |\n| --- | --- |\n| 1 | 2 |\n\nFin',
        );
        await caretOn(tester, state, 0);

        final handle = tester.getCenter(find.byType(Draggable<Node>).first);
        final gesture = await tester.createGesture(
          kind: PointerDeviceKind.mouse,
        );
        await gesture.addPointer(location: handle - const Offset(0, 20));
        await gesture.moveTo(handle);
        await tester.pump();
        await gesture.down(handle);
        await tester.pump();
        await gesture.moveBy(const Offset(0, 10));
        await tester.pump();
        await gesture.moveBy(const Offset(0, 40));
        await tester.pump();
        expect(tester.takeException(), isNull);
        await gesture.up();
        await tester.pumpAndSettle();
      });
    });

    testWidgets('la poignée part au premier mouvement', (tester) async {
      await onPlatform(TargetPlatform.macOS, () async {
        await pumpPage(tester);

        expect(find.byType(Draggable<Node>), findsNWidgets(3));
        expect(find.byType(LongPressDraggable<Node>), findsNothing);
      });
    });
  });

  group('where the handles hang', () {
    testWidgets('level with the line each block opens with', (tester) async {
      await onPlatform(TargetPlatform.macOS, () async {
        final state = EditorState(
          document: markdownToDocument('Para\n\n# Titre\n\n- Puce'),
        );
        addTearDown(state.dispose);

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(body: DocumentEditor(editorState: state)),
          ),
        );
        await tester.pumpAndSettle();

        // Whatever a block puts above that line — the air a heading holds, the
        // padding of a list item — is already in where the line ended up.
        for (final (index, text) in ['Para', 'Titre', 'Puce'].indexed) {
          final line = tester.getRect(find.text(text, findRichText: true));
          final handle = tester.getRect(
            handles(FastEdgyGlyph.gripRow).at(index),
          );

          expect(handle.center.dy, closeTo(line.center.dy, 0.5), reason: text);
        }
      });
    });
  });

  group('a rule under the handles', () {
    testWidgets('keeps the air the theme gives it even', (tester) async {
      await onPlatform(TargetPlatform.macOS, () async {
        final state = EditorState(
          document: Document.blank()
            ..insert(
              [0],
              [paragraphNode(delta: Delta()..insert('Un')), dividerNode()],
            ),
        );
        addTearDown(state.dispose);

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(body: DocumentEditor(editorState: state)),
          ),
        );
        await tester.pump();

        // The handles stand in a row beside the block, so the taller of the two
        // decides how much room the line hangs in.
        final row = tester.getRect(find.byType(DividerBlockComponentWidget));
        final rule = tester.getRect(find.byType(material.Divider));

        expect(rule.top - row.top, RichTextTheme.fallback.dividerPadding.top);
        expect(row.bottom - rule.bottom, rule.top - row.top);
      });
    });
  });
}
