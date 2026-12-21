// The terminal with a real keyboard, checked against the bytes it sends.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshsync/main.dart';
import 'package:sshsync/platform.dart';
import 'package:sshsync/services.dart';
import 'package:sshsync/ui/dialogs.dart';
import 'package:sshsync/ui/shell.dart';
import 'package:sshsync/ui/terminal.dart';
import 'package:sshsync_core/sshsync_core.dart';

const _spec = ConnectSpec(label: 'one', host: 'example.invalid', username: 'me');
const _spec2 = ConnectSpec(label: 'two', host: 'example.invalid', username: 'me');

void main() {
  late Directory dir;
  late TerminalSession session;
  late Term term;
  late List<String> sent;
  String? clipboard;

  setUpAll(() async {
    dir = Directory.systemTemp.createTempSync('sshsync_desktop_');
    final app = await App.start(DialogPrompts(navKey), directory: dir.path);
    await app.createVault('correct horse battery staple');
  });
  tearDownAll(() => dir.deleteSync(recursive: true));

  setUp(() {
    touchLayoutOverride = false;
    session = App.i.sessions.open(_spec, connect: false)..state = SessionState.connected;
    currentSession.value = session.id;
    term = Terms.of(session);
    sent = [];
    term.output = sent.add;
    clipboard = null;
  });
  tearDown(() {
    App.i.sessions.closeAll();
    App.i.setSetting('font_size', 14.0);
    touchLayoutOverride = null;
  });

  Future<void> show(WidgetTester tester, {Widget? home, Widget? app}) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.getData') return clipboard == null ? null : {'text': clipboard};
      if (call.method == 'Clipboard.setData') clipboard = (call.arguments as Map)['text'] as String?;
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await tester.pumpWidget(app ?? MaterialApp(navigatorKey: navKey, home: home ?? Scaffold(body: TerminalPane(session))));
    await tester.pump();
    term.focus.requestFocus();
    await tester.pump();
    expect(term.focus.hasFocus, isTrue);
    sent.clear();
  }

  Future<void> press(WidgetTester tester, LogicalKeyboardKey key,
      {bool ctrl = false, bool alt = false, bool shift = false, String? character}) async {
    if (ctrl) await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    if (alt) await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    if (shift) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyDownEvent(key, character: character);
    await tester.sendKeyUpEvent(key);
    if (shift) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    if (alt) await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    if (ctrl) await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
  }

  testWidgets('Ctrl combinations reach the shell', (tester) async {
    await show(tester);
    await press(tester, LogicalKeyboardKey.keyC, ctrl: true);
    await press(tester, LogicalKeyboardKey.keyA, ctrl: true);
    await press(tester, LogicalKeyboardKey.backslash, ctrl: true);
    await press(tester, LogicalKeyboardKey.bracketLeft, ctrl: true);
    await press(tester, LogicalKeyboardKey.space, ctrl: true);
    expect(sent, ['\x03', '\x01', '\x1c', '\x1b', '\x00']);
  });

  testWidgets('Alt sends Esc and the key as typed', (tester) async {
    await show(tester);
    await press(tester, LogicalKeyboardKey.period, alt: true, character: '.');
    await press(tester, LogicalKeyboardKey.keyB, alt: true);
    await press(tester, LogicalKeyboardKey.arrowLeft, alt: true);
    await press(tester, LogicalKeyboardKey.arrowLeft, ctrl: true);
    expect(sent, ['\x1b.', '\x1bb', '\x1b[1;3D', '\x1b[1;5D']);
  });

  testWidgets('AltGr types its character', (tester) async {
    await show(tester);
    await press(tester, LogicalKeyboardKey.keyQ, ctrl: true, alt: true, character: '@');
    expect(sent, ['@']);
  });

  testWidgets('A dead key waits for its letter', (tester) async {
    await show(tester);
    // US-International: ' then e. Windows announces the dead key first.
    Native.deadKeyPressed();
    await press(tester, LogicalKeyboardKey.quoteSingle, character: "'");
    await press(tester, LogicalKeyboardKey.keyE, character: 'é');
    await press(tester, LogicalKeyboardKey.quoteSingle, character: "'");
    expect(sent, ['é', "'"]);
  });

  testWidgets('Alt+F4 is left to Windows', (tester) async {
    await show(tester);
    await press(tester, LogicalKeyboardKey.f4, alt: true);
    expect(sent, isEmpty);
  });

  testWidgets('Ctrl+C copies a selection once, then interrupts', (tester) async {
    await show(tester);
    term.terminal.write('hello there');
    term.selectAll();
    await tester.pump();
    await press(tester, LogicalKeyboardKey.keyC, ctrl: true);
    await tester.pump();
    expect(clipboard, contains('hello there'));
    expect(sent, isEmpty);
    await press(tester, LogicalKeyboardKey.keyC, ctrl: true);
    expect(sent, ['\x03']);
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('Ctrl+V and Shift+Insert paste with the checks', (tester) async {
    await show(tester);
    clipboard = 'uptime\n';
    await press(tester, LogicalKeyboardKey.keyV, ctrl: true);
    await tester.pump();
    await press(tester, LogicalKeyboardKey.insert, shift: true);
    await tester.pump();
    expect(sent, ['uptime', 'uptime']);
    sent.clear();
    clipboard = 'one\ntwo\n';
    await press(tester, LogicalKeyboardKey.keyV, ctrl: true);
    await tester.pumpAndSettle();
    expect(find.text('Paste 2 lines?'), findsOneWidget);
    expect(sent, isEmpty);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
  });

  testWidgets('Shift+PgUp looks back through the output', (tester) async {
    await show(tester);
    for (var i = 0; i < 300; i++) {
      term.terminal.write('line $i\r\n');
    }
    await tester.pump();
    ScrollPosition pos() => tester.state<ScrollableState>(find.descendant(of: find.byType(TerminalPane), matching: find.byType(Scrollable)).first).position;
    final bottom = pos().pixels;
    expect(bottom, greaterThan(0));
    await press(tester, LogicalKeyboardKey.pageUp, shift: true);
    expect(pos().pixels, lessThan(bottom));
    await press(tester, LogicalKeyboardKey.home, shift: true);
    expect(pos().pixels, 0);
    await press(tester, LogicalKeyboardKey.end, shift: true);
    expect(pos().pixels, pos().maxScrollExtent);
    expect(sent, isEmpty);
  });

  testWidgets('Ctrl with plus, minus and 0 changes the font size', (tester) async {
    await show(tester);
    await press(tester, LogicalKeyboardKey.equal, ctrl: true);
    await press(tester, LogicalKeyboardKey.numpadAdd, ctrl: true);
    expect(App.i.setting<double>('font_size'), 16);
    await press(tester, LogicalKeyboardKey.minus, ctrl: true);
    expect(App.i.setting<double>('font_size'), 15);
    await press(tester, LogicalKeyboardKey.digit0, ctrl: true);
    expect(App.i.setting<double>('font_size'), 14);
    expect(sent, isEmpty);
  });

  testWidgets('session shortcuts work from the quick connect box and from a terminal', (tester) async {
    final two = App.i.sessions.open(_spec2, connect: false)..state = SessionState.connected;
    Terms.of(two).output = (_) {};
    currentSession.value = session.id;
    await show(tester, home: const AppShell());
    await press(tester, LogicalKeyboardKey.tab, ctrl: true);
    await tester.pump();
    expect(currentSession.value, two.id);
    expect(Terms.of(two).focus.hasFocus, isTrue);

    await press(tester, LogicalKeyboardKey.keyT, ctrl: true, shift: true);
    await tester.pump();
    expect(terminalHasFocus, isFalse);
    await press(tester, LogicalKeyboardKey.tab, ctrl: true);
    await tester.pump();
    expect(currentSession.value, session.id);
    expect(term.focus.hasFocus, isTrue);

    await press(tester, LogicalKeyboardKey.keyW, ctrl: true, shift: true);
    await tester.pumpAndSettle();
    expect(find.text('Close session?'), findsOneWidget);
    await tester.tap(find.text('Disconnect'));
    await tester.pumpAndSettle();
    expect(App.i.sessions.sessions, [two]);
  });

  testWidgets('closing the window asks while a session is open', (tester) async {
    await show(tester, app: const SshSyncApp());
    final answer = tester.binding.handleRequestAppExit();
    await tester.pumpAndSettle();
    expect(find.text('Close SSH Sync?'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect((await answer).name, 'cancel');
    expect(App.i.sessions.sessions, hasLength(1));

    final again = tester.binding.handleRequestAppExit();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    expect((await again).name, 'exit');
    expect(App.i.sessions.sessions, isEmpty);
    expect(App.i.store.kvGet('open_sessions'), '0');
  });
}
