// The phone keys row and paste, checked against the bytes they send.
// No server is contacted: the session is never connected and the
// terminal's output is captured instead of written to SSH.
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshsync/main.dart';
import 'package:sshsync/services.dart';
import 'package:sshsync/ui/dialogs.dart';
import 'package:sshsync/ui/terminal.dart';
import 'package:sshsync_core/sshsync_core.dart';

const _spec = ConnectSpec(label: 'test', host: 'example.invalid', username: 'me');

void main() {
  late Directory dir;
  late TerminalSession session;
  late Term term;
  late List<String> sent;
  String? clipboard;

  setUpAll(() async {
    dir = Directory.systemTemp.createTempSync('sshsync_keys_');
    final app = await App.start(DialogPrompts(navKey), directory: dir.path);
    await app.createVault('correct horse battery staple');
  });
  tearDownAll(() => dir.deleteSync(recursive: true));

  setUp(() {
    touchLayoutOverride = true;
    session = App.i.sessions.open(_spec, connect: false);
    session.state = SessionState.connected;
    term = Terms.of(session);
    sent = [];
    term.output = sent.add;
    clipboard = null;
  });
  tearDown(() {
    App.i.sessions.closeAll();
    touchLayoutOverride = null;
  });

  Future<void> show(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1080, 2340);
    tester.view.devicePixelRatio = 2.625;
    addTearDown(tester.view.reset);
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.getData') return clipboard == null ? null : {'text': clipboard};
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navKey,
        home: Scaffold(body: TerminalPane(session)),
      ),
    );
    await tester.pump();
  }

  Finder cap(String semantics) => find.bySemanticsLabel(semantics);

  group('keys row', () {
    testWidgets('Paste comes first and the arrows stay outside the scrolling part', (tester) async {
      await show(tester);
      String name(Widget w) => (w as KeyCap).semantics ?? w.label;
      final list = tester.widget<ListView>(find.byType(ListView));
      final scrolling = (list.childrenDelegate as SliverChildListDelegate).children.map(name).toList();
      expect(scrolling.first, 'Paste');
      expect(scrolling, containsAll(['Esc', 'Ctrl', 'Alt', 'Tab', 'Control C', 'PgUp', 'PgDn']));
      expect(scrolling, isNot(contains('Up')));
      final shown = tester.widgetList<KeyCap>(find.byType(KeyCap)).map(name).toList();
      expect(shown.sublist(shown.length - 4), ['Left', 'Up', 'Down', 'Right']);
    });

    testWidgets('Alt then an arrow sends one Esc, not two', (tester) async {
      await show(tester);
      await tester.tap(cap('Alt'));
      await tester.pump();
      expect(term.alt.value, isTrue);
      await tester.tap(cap('Up'));
      await tester.pump();
      expect(sent.join(), '\x1b[1;3A');
      expect(term.alt.value, isFalse);
    });

    testWidgets('Ctrl then a typed letter sends the control code', (tester) async {
      await show(tester);
      await tester.tap(cap('Ctrl'));
      await tester.pump();
      term.terminal.textInput('r');
      expect(sent, ['\x12']);
      expect(term.ctrl.value, isFalse);
    });

    testWidgets('^C sends an interrupt', (tester) async {
      await show(tester);
      await tester.dragUntilVisible(cap('Control C'), find.byType(ListView), const Offset(-80, 0));
      await tester.pumpAndSettle();
      await tester.tap(cap('Control C'));
      await tester.pump();
      expect(sent, ['\x03']);
    });

    testWidgets('holding an arrow repeats it, with the modifier armed at the press', (tester) async {
      await show(tester);
      await tester.tap(cap('Ctrl'));
      await tester.pump();
      final gesture = await tester.startGesture(tester.getCenter(cap('Left')));
      await tester.pump(const Duration(milliseconds: 150));
      expect(sent, ['\x1b[1;5D']);
      await tester.pump(KeyCap.repeatDelay);
      await tester.pump(KeyCap.repeatEvery * 3);
      await gesture.up();
      final count = sent.length;
      expect(count, greaterThanOrEqualTo(3));
      expect(sent.toSet(), {'\x1b[1;5D'});
      await tester.pump(const Duration(seconds: 1));
      expect(sent.length, count, reason: 'stops when let go');
    });

    testWidgets('a quick tap on an arrow sends it once', (tester) async {
      await show(tester);
      await tester.tap(cap('Down'));
      await tester.pump(const Duration(seconds: 1));
      expect(sent, ['\x1b[B']);
    });
  });

  group('paste', () {
    testWidgets('one line goes in without its trailing newline', (tester) async {
      await show(tester);
      clipboard = 'ls -la\n';
      await tester.tap(cap('Paste'));
      await tester.pumpAndSettle();
      expect(sent.join(), 'ls -la');
      expect(find.byType(AlertDialog), findsNothing);
    });

    testWidgets('hidden control characters are removed and the user is told', (tester) async {
      await show(tester);
      clipboard = 'echo hi\x1b[201~; rm -rf ~\x07';
      await tester.tap(cap('Paste'));
      await tester.pump();
      expect(sent.join(), 'echo hi; rm -rf ~');
      expect(find.textContaining('hidden character'), findsOneWidget);
      await tester.pumpAndSettle(const Duration(seconds: 5));
    });

    testWidgets('several lines ask first, and Cancel sends nothing', (tester) async {
      await show(tester);
      clipboard = 'cd /tmp\nls\nrm x\nexit\n';
      await tester.tap(cap('Paste'));
      await tester.pumpAndSettle();
      expect(find.text('Paste 4 lines?'), findsOneWidget);
      expect(find.text('…and 1 more'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(sent, isEmpty);
    });

    testWidgets('Paste sends the lines with Enter between them', (tester) async {
      await show(tester);
      clipboard = 'cd /tmp\r\nls\n';
      await tester.tap(cap('Paste'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Paste'));
      await tester.pumpAndSettle();
      expect(sent.join(), 'cd /tmp\rls');
    });

    testWidgets('As one line joins them with spaces', (tester) async {
      await show(tester);
      clipboard = 'docker run \\\n  -p 80:80 \\\n  nginx\n';
      await tester.tap(cap('Paste'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('As one line'));
      await tester.pumpAndSettle();
      expect(sent.join(), 'docker run -p 80:80 nginx');
    });

    testWidgets('bracketed paste wraps the text once, with the end marker removed from inside', (tester) async {
      await show(tester);
      term.terminal.write('\x1b[?2004h');
      clipboard = 'echo a\x1b[201~b';
      await tester.tap(cap('Paste'));
      await tester.pumpAndSettle();
      await tester.pumpAndSettle(const Duration(seconds: 5));
      expect(sent.join(), '\x1b[200~echo ab\x1b[201~');
    });
  });

  testWidgets('a long press on the terminal opens Paste, Copy and Select all', (tester) async {
    await show(tester);
    final at = tester.getCenter(find.byType(TerminalPane)) - const Offset(0, 200);
    final gesture = await tester.startGesture(at, kind: PointerDeviceKind.touch);
    await tester.pump(const Duration(milliseconds: 700));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(find.text('Paste'), findsWidgets);
    expect(find.text('Select all'), findsOneWidget);
    clipboard = 'uptime';
    await tester.tap(find.widgetWithText(PopupMenuItem<String>, 'Paste'));
    await tester.pumpAndSettle();
    expect(sent.join(), 'uptime');
  });
}
