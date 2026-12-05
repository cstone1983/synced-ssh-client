// Helpers for the emulator deep-dive test: driving the UI like a person,
// reading the terminal, talking to the control server on the CI runner,
// screenshots and the step report.
//
// The test runs the real app on an Android emulator. The CI runner, which
// the emulator reaches at 10.0.2.2, runs throwaway servers: see
// tests/emulator/start_servers.sh.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sshsync/main.dart' show navKey;
import 'package:sshsync/services.dart';
import 'package:sshsync/ui/terminal.dart';
import 'package:sshsync_core/sshsync_core.dart';
import 'package:xterm/xterm.dart';

/// The CI runner as the emulator sees it.
const runner = String.fromEnvironment('RUNNER_HOST', defaultValue: '10.0.2.2');
const sshPort = 2222;
const sshUser = 'tester';
const sshPassword = 'Tester-Pass-123';
const syncUrl = 'https://$runner:8443';
const syncPin = String.fromEnvironment('SYNC_PIN');
const controlUrl = 'http://$runner:9100';

late WidgetTester T;

// ---------------------------------------------------------------- report

class StepResult {
  final String name;
  final String area;
  String status = 'running';
  String? error;
  String? note;
  int ms = 0;
  final shots = <String>[];
  StepResult(this.name, this.area);
  Map<String, dynamic> toJson() => {
        'name': name,
        'area': area,
        'status': status,
        'ms': ms,
        if (error != null) 'error': error,
        if (note != null) 'note': note,
        'shots': shots,
      };
}

class Report {
  static final steps = <StepResult>[];
  static final notes = <String>[];
  static StepResult? current;
  static Directory? dir;
  static String suite = 'main';
  static int _shot = 0;

  static Future<void> init(String name) async {
    suite = name;
    final base = (await getExternalStorageDirectory()) ?? await getApplicationDocumentsDirectory();
    dir = Directory('${base.path}/deepdive/$suite');
    if (dir!.existsSync()) dir!.deleteSync(recursive: true);
    Directory('${dir!.path}/shots').createSync(recursive: true);
    // ignore: avoid_print
    print('REPORT_DIR=${dir!.path}');
  }

  /// Saves the report here and sends it to the control server on the
  /// runner, so it survives whatever happens to the app afterwards.
  static void write() {
    final d = dir;
    final json = const JsonEncoder.withIndent('  ').convert({
      'suite': suite,
      'steps': [for (final s in steps) s.toJson()],
      'notes': notes,
      'ui_errors': uiErrors,
    });
    if (d != null) File('${d.path}/report.json').writeAsStringSync(json);
    upload('report.json', utf8.encode(json));
  }

  static final uiErrors = <String>[];

  static Future<void> _queue = Future.value();

  /// Sends a file to the runner. One at a time, in order, so the last
  /// report written is the last one stored.
  static Future<void> upload(String name, List<int> bytes) => _queue = _queue.then((_) async {
        try {
          final rq = await _http.postUrl(Uri.parse('$controlUrl/upload/$suite/$name'));
          rq.contentLength = bytes.length;
          rq.add(bytes);
          await (await rq.close()).drain<void>().timeout(const Duration(seconds: 30));
        } catch (_) {}
      });

  /// Waits until everything sent so far has arrived.
  static Future<void> flush() => _queue;

  static String nextShotName(String name) {
    _shot++;
    final safe = name.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), '-').replaceAll(RegExp(r'^-|-$'), '');
    return '${_shot.toString().padLeft(3, '0')}-$safe.png';
  }
}

/// A finding worth reading that is not a pass or fail (a timing, say).
void note(String s) {
  Report.notes.add('${Report.current?.name ?? '-'}: $s');
  Report.current?.note = [if (Report.current?.note != null) Report.current!.note!, s].join(' | ');
  // ignore: avoid_print
  print('NOTE: $s');
  Report.write();
}

/// Runs one step. A failing step is recorded with a screenshot and the
/// test goes on, so one problem doesn't hide the others. Steps that
/// [needs] a failed step are skipped.
Future<bool> step(String area, String name, Future<void> Function() body,
    {List<String> needs = const [], Duration timeout = const Duration(minutes: 3)}) async {
  final r = StepResult(name, area);
  Report.steps.add(r);
  Report.current = r;
  final missing = [
    for (final n in needs)
      if (Report.steps.where((s) => s.name == n && s.status == 'pass').isEmpty) n
  ];
  if (missing.isNotEmpty) {
    r.status = 'skip';
    r.error = 'Skipped: needs ${missing.join(', ')}';
    Report.write();
    // ignore: avoid_print
    print('SKIP  [$area] $name (${r.error})');
    return false;
  }
  // ignore: avoid_print
  print('START [$area] $name');
  final sw = Stopwatch()..start();
  final gen = ++_stepGen;
  Future<void>? running;
  try {
    running = runZoned(body, zoneValues: {#deepDiveStep: gen});
    await running!.timeout(timeout);
    r.status = 'pass';
  } catch (e, st) {
    if (e is TimeoutException && running != null) {
      // The body goes on in the background: make its next pump throw, and
      // wait for it to get there, so two steps never drive the app at once.
      _stepGen++;
      await running.then((_) {}, onError: (_) {}).timeout(const Duration(seconds: 30), onTimeout: () {});
    }
    r.status = 'fail';
    final lines = st.toString().split('\n').where((l) => l.contains('integration_test/')).take(4).join('\n');
    r.error = '$e\n$lines'.trim();
    // What Android has in front: a system dialog over the app changes
    // everything (no clipboard, no focus).
    try {
      final w = await focusedWindow().timeout(const Duration(seconds: 20));
      if (w.isNotEmpty) r.error = '${r.error}\nAndroid focus: ${w.replaceAll(RegExp(r'\s+'), ' ')}';
    } catch (_) {}
    try {
      await shot('FAIL $name');
    } catch (_) {}
    await recover();
  }
  r.ms = sw.elapsedMilliseconds;
  // ignore: avoid_print
  print('${r.status.toUpperCase().padRight(5)} [$area] $name (${r.ms} ms)${r.error != null ? '\n  ${r.error!.replaceAll('\n', '\n  ')}' : ''}');
  Report.write();
  return r.status == 'pass';
}

/// Back to a clean screen after a failure: close dialogs and pages.
Future<void> recover() async {
  try {
    T.binding.focusManager.primaryFocus?.unfocus();
    navKey.currentState?.popUntil((r) => r.isFirst);
    await settle(600);
  } catch (_) {}
}

class Check implements Exception {
  final String message;
  Check(this.message);
  @override
  String toString() => message;
}

void check(bool ok, String message) {
  if (!ok) throw Check(message);
}

// ---------------------------------------------------------------- screenshots

/// Saves what Flutter is drawing, at half resolution. Works on screens that
/// block system screenshots (the app sets FLAG_SECURE on vault screens).
Future<void> shot(String name) async {
  await pump(const Duration(milliseconds: 50));
  final file = Report.nextShotName(name);
  try {
    final rv = T.binding.renderViews.first;
    // ignore: invalid_use_of_protected_member
    final layer = rv.debugLayer! as OffsetLayer;
    final size = rv.flutterView.physicalSize;
    final ui.Image img = await layer.toImage(Offset.zero & size, pixelRatio: 0.5);
    final png = await img.toByteData(format: ui.ImageByteFormat.png);
    img.dispose();
    final bytes = png!.buffer.asUint8List();
    File('${Report.dir!.path}/shots/$file').writeAsBytesSync(bytes);
    Report.upload(file, bytes);
    Report.current?.shots.add(file);
  } catch (e) {
    // ignore: avoid_print
    print('screenshot $name failed: $e');
  }
}

// ---------------------------------------------------------------- UI driving

int _stepGen = 0;

/// The step this code runs in was abandoned after its time ran out.
class Abandoned implements Exception {
  @override
  String toString() => 'step abandoned after its time limit';
}

/// One frame, as T.pump, but safe to call when the app is in the
/// background (no frames come then, and T.pump would wait for ever) and
/// stopping a step that ran out of time.
Future<void> pump([Duration? d]) async {
  final g = Zone.current[#deepDiveStep];
  if (g != null && g != _stepGen) throw Abandoned();
  final s = WidgetsBinding.instance.lifecycleState;
  if (s == AppLifecycleState.paused || s == AppLifecycleState.hidden || s == AppLifecycleState.detached) {
    await Future<void>.delayed(d ?? const Duration(milliseconds: 100));
    return;
  }
  await T.pump(d);
}

Future<void> settle([int ms = 400]) async {
  final end = DateTime.now().add(Duration(milliseconds: ms));
  do {
    await pump(const Duration(milliseconds: 50));
  } while (DateTime.now().isBefore(end));
}

Future<void> waitFor(Finder f, {Duration timeout = const Duration(seconds: 20), String? what}) async {
  final end = DateTime.now().add(timeout);
  String? lastSnack;
  while (f.evaluate().isEmpty) {
    lastSnack = snack() ?? lastSnack;
    if (DateTime.now().isAfter(end)) {
      throw Check('Did not see ${what ?? f.describeMatch(Plurality.one)} within ${timeout.inSeconds} s. ${onScreen()}${_snackNote(lastSnack)}');
    }
    await pump(const Duration(milliseconds: 100));
  }
  await pump();
}

String _snackNote(String? s) => s == null ? '' : '. Message shown meanwhile: "$s"';

/// What the screen says, for failure messages: the top route's texts.
String onScreen() {
  final seen = <String>[];
  for (final e in find.byType(Text).hitTestable().evaluate()) {
    final w = e.widget as Text;
    final t = (w.data ?? w.textSpan?.toPlainText() ?? '').replaceAll('\n', ' ').trim();
    if (t.isNotEmpty && !seen.contains(t)) seen.add(t);
    if (seen.length >= 30) break;
  }
  return 'On screen: ${seen.isEmpty ? '(no text)' : seen.map((t) => '"$t"').join(', ')}';
}

Future<void> waitGone(Finder f, {Duration timeout = const Duration(seconds: 20), String? what}) async {
  final end = DateTime.now().add(timeout);
  String? lastSnack;
  while (f.evaluate().isNotEmpty) {
    lastSnack = snack() ?? lastSnack;
    if (DateTime.now().isAfter(end)) {
      throw Check('${what ?? f.describeMatch(Plurality.one)} was still there after ${timeout.inSeconds} s. ${onScreen()}${_snackNote(lastSnack)}');
    }
    await pump(const Duration(milliseconds: 100));
  }
}

Future<void> waitUntil(bool Function() ok, String what, {Duration timeout = const Duration(seconds: 20)}) async {
  final end = DateTime.now().add(timeout);
  while (!ok()) {
    if (DateTime.now().isAfter(end)) throw Check('Timed out after ${timeout.inSeconds} s waiting for: $what. ${onScreen()}');
    await pump(const Duration(milliseconds: 100));
  }
}

Finder text(String s) => find.text(s);
Finder textHas(Pattern p) => find.textContaining(p);
Finder button(String label) => find.ancestor(of: find.text(label), matching: find.byWidgetPredicate((w) => w is ButtonStyleButton || w is InkWell || w is ListTile)).first;
Finder field(String label) => find.ancestor(of: find.text(label), matching: find.byType(TextField)).first;
Finder tip(String tooltip) => find.byTooltip(tooltip);

Future<void> tap(Finder f, {int settleMs = 400}) async {
  await waitFor(f);
  try {
    await T.ensureVisible(f.first);
    await pump();
  } catch (_) {}
  // Something can sit on top for a moment (a message sliding away, a page
  // still animating in): wait until a tap would actually land on it.
  String? blocker;
  final end = DateTime.now().add(const Duration(seconds: 6));
  while ((blocker = _tapBlocker(f.first)) != null && DateTime.now().isBefore(end)) {
    await pump(const Duration(milliseconds: 100));
  }
  if (blocker != null) note('a tap on ${f.describeMatch(Plurality.one)} landed on $blocker instead');
  await T.tap(f.first, warnIfMissed: false);
  await settle(settleMs);
}

/// Null when a tap at the widget's centre reaches it, else what is on top.
String? _tapBlocker(Finder f) {
  try {
    final e = f.evaluate().first;
    final ro = e.renderObject;
    if (ro is! RenderBox || !ro.attached) return null;
    final centre = ro.localToGlobal(ro.size.center(Offset.zero));
    final result = HitTestResult();
    T.binding.hitTestInView(result, centre, T.view.viewId);
    if (result.path.any((h) => h.target == ro)) return null;
    final top = result.path.isEmpty ? null : result.path.first.target;
    return top == null ? 'nothing' : '${top.runtimeType} (${(top is RenderObject ? top.debugCreator : null) ?? ''})'.replaceAll(RegExp(r'\s+'), ' ');
  } catch (_) {
    return null;
  }
}

Future<void> tapText(String s) => tap(find.text(s));

Future<void> enter(Finder f, String value) async {
  await waitFor(f);
  try {
    await T.ensureVisible(f.first);
  } catch (_) {}
  await T.tap(f.first, warnIfMissed: false);
  await pump();
  await T.enterText(f.first, value);
  await settle(200);
}

Future<void> enterField(String label, String value) => enter(field(label), value);

/// The text of the snack bar on screen, if any.
String? snack() {
  final f = find.descendant(of: find.byType(SnackBar), matching: find.byType(Text));
  if (f.evaluate().isEmpty) return null;
  return f.evaluate().map((e) => (e.widget as Text).data ?? '').join(' ');
}

Future<String> waitSnack(Pattern p, {Duration timeout = const Duration(seconds: 20)}) async {
  await waitUntil(() => snack()?.contains(p) ?? false, 'a message containing "$p" (last seen: ${snack()})', timeout: timeout);
  return snack()!;
}

Future<void> clearSnacks() async {
  final ctx = navKey.currentContext;
  if (ctx != null) ScaffoldMessenger.maybeOf(ctx)?.clearSnackBars();
  // The shell has its own messenger below the navigator.
  for (final e in find.byType(Scaffold).evaluate()) {
    ScaffoldMessenger.maybeOf(e)?.clearSnackBars();
  }
  await settle(300);
}

Future<void> nav(String tab) async {
  final f = find.descendant(of: find.byType(NavigationBar), matching: find.text(tab));
  await tap(f);
}

Future<void> back() async {
  final b = find.byType(BackButton);
  if (b.evaluate().isNotEmpty) {
    await tap(b);
  } else {
    await T.pageBack();
    await settle();
  }
}

// ---------------------------------------------------------------- terminal

App get app => App.i;

TerminalSession? get current {
  final all = app.sessions.sessions;
  if (all.isEmpty) return null;
  return all.firstWhere((s) => s.id == currentSession.value, orElse: () => all.last);
}

Term term(TerminalSession s) => Terms.of(s);
String screen(TerminalSession s) => Terms.of(s).terminal.buffer.getText();

Future<void> waitConnected(TerminalSession s, {Duration timeout = const Duration(seconds: 40)}) =>
    waitUntil(() => s.state == SessionState.connected, '${s.title} to connect (state ${s.state.name}, error ${s.error})',
        timeout: timeout);

/// Types into the terminal the way the on-screen keyboard does.
Future<void> type(TerminalSession s, String text) async {
  Terms.of(s).terminal.textInput(text);
  await pump(const Duration(milliseconds: 50));
}

Future<void> enterKey(TerminalSession s) async {
  Terms.of(s).terminal.keyInput(TerminalKey.enter);
  await pump(const Duration(milliseconds: 50));
}

Future<void> typeLine(TerminalSession s, String line) async {
  await type(s, line);
  await enterKey(s);
}

Future<void> waitScreen(TerminalSession s, Pattern p, {Duration timeout = const Duration(seconds: 20), String? what}) =>
    waitUntil(() => screen(s).contains(p), what ?? '"$p" in the ${s.title} terminal. Screen ends with:\n${_tail(screen(s))}',
        timeout: timeout);

String _tail(String s, [int lines = 12]) {
  final l = s.trimRight().split('\n');
  return l.skip(l.length > lines ? l.length - lines : 0).join('\n');
}

String tail(TerminalSession s, [int lines = 12]) => _tail(screen(s), lines);

int _cmd = 100;

/// Runs a shell command and returns what it printed. Markers use shell
/// arithmetic so the typed command line never matches them.
Future<String> run(TerminalSession s, String cmd, {Duration timeout = const Duration(seconds: 20)}) async {
  final n = _cmd++;
  await typeLine(s, 'echo "@B\$(($n+0))@"; $cmd; echo "@E\$(($n+0))@"');
  final end = '@E$n@';
  await waitUntil(() => screen(s).contains(end), 'output of `$cmd`. Screen ends with:\n${tail(s)}', timeout: timeout);
  final all = screen(s);
  final b = all.lastIndexOf('@B$n@');
  final e = all.lastIndexOf(end);
  if (b < 0 || e < b) return '';
  return all.substring(b + '@B$n@'.length, e).trim();
}

int count(String hay, String needle) => needle.isEmpty ? 0 : hay.split(needle).length - 1;

// ---------------------------------------------------------------- control server

final _http = HttpClient()..connectionTimeout = const Duration(seconds: 10);

Future<Map<String, dynamic>> control(String path, {String? body, String method = 'GET', Map<String, String>? headers}) async {
  final rq = await _http.openUrl(method, Uri.parse('$controlUrl$path'));
  headers?.forEach(rq.headers.set);
  // Python's http.server reads a body only by its Content-Length (not
  // chunked), so always send one.
  final bytes = utf8.encode(body ?? '');
  rq.contentLength = bytes.length;
  rq.add(bytes);
  final rs = await rq.close().timeout(const Duration(seconds: 90));
  final text = await rs.transform(utf8.decoder).join();
  if (rs.statusCode >= 300) throw Check('control $path answered ${rs.statusCode}: $text');
  try {
    return jsonDecode(text) as Map<String, dynamic>;
  } catch (_) {
    return {'text': text};
  }
}

/// Runs a shell command on one of the test servers (as root unless [user]).
Future<String> onServer(String cmd, {String container = 'sshd-test', String user = 'root'}) async {
  final r = await control('/exec/$container', method: 'POST', body: cmd, headers: {'X-User': user});
  return '${r['out']}';
}

Future<String> controlText(String path) async => '${(await control(path))['text']}';

// ---------------------------------------------------------------- the phone itself

/// Runs adb on the runner against this emulator: what a person does with
/// the phone rather than in the app (Home, recents, rotation, a keyboard).
Future<String> adb(List<String> args) async {
  final r = await control('/adb', method: 'POST', body: jsonEncode(args));
  return '${r['out']}${r['err']}';
}

Future<String> adbShell(String cmd) => adb(['shell', cmd]);

/// A system screenshot (shows system dialogs, notifications, other apps).
Future<void> sysShot(String name) async {
  final file = Report.nextShotName('sys $name');
  try {
    await control('/screencap/${Report.suite}/$file', method: 'POST', body: '');
    Report.current?.shots.add(file);
  } catch (e) {
    // ignore: avoid_print
    print('system screenshot $name failed: $e');
  }
}

/// Taps the system UI element showing [text] (a permission dialog's Allow).
Future<bool> sysTap(String text) async => (await control('/ui/tap', method: 'POST', body: text))['tapped'] == true;

/// Texts and descriptions uiautomator sees on screen.
Future<List<String>> sysTexts() async {
  final r = await control('/ui/nodes');
  return [
    for (final n in (r['nodes'] as List).cast<Map>())
      if ('${n['text']}'.isNotEmpty || '${n['desc']}'.isNotEmpty) '${n['text']}'.isNotEmpty ? '${n['text']}' : '${n['desc']}'
  ];
}

/// Which window has focus, as the system sees it.
Future<String> focusedWindow() async {
  final out = await adbShell('dumpsys window | grep -E "mCurrentFocus|mFocusedApp"');
  return out.trim();
}

/// Waits real time without pumping frames: for when the app is in the
/// background and Flutter draws nothing.
Future<void> sleep(int ms) => Future<void>.delayed(Duration(milliseconds: ms));

// ---------------------------------------------------------------- rate limits

final _enrolls = <DateTime>[];

/// The sync server allows 5 enrollments a minute from one address, and the
/// emulator and the second "device" share one. Waits so a real limit isn't
/// mistaken for a bug.
Future<void> enrollSlot() async {
  final now = DateTime.now();
  _enrolls.removeWhere((t) => now.difference(t) > const Duration(seconds: 62));
  if (_enrolls.length >= 4) {
    final wait = const Duration(seconds: 63) - now.difference(_enrolls.first);
    note('waiting ${wait.inSeconds} s for the server\'s enrollment limit');
    final end = DateTime.now().add(wait);
    while (DateTime.now().isBefore(end)) {
      await pump(const Duration(milliseconds: 200));
    }
    _enrolls.removeWhere((t) => DateTime.now().difference(t) > const Duration(seconds: 62));
  }
  _enrolls.add(DateTime.now());
}

// ---------------------------------------------------------------- setup

FlutterExceptionHandler? _oldOnError;

/// Records UI errors (overflows, exceptions in build) as findings instead of
/// failing the whole run on the first one, and keeps the soft keyboard out
/// of the way (text is entered as the keyboard would send it).
void beginRun() {
  _oldOnError = FlutterError.onError;
  FlutterError.onError = (d) {
    final text = d.exceptionAsString().split('\n').first;
    final msg = '${Report.current?.name ?? '-'}: $text';
    if (!Report.uiErrors.contains(msg)) Report.uiErrors.add(msg);
    // ignore: avoid_print
    print('UI ERROR: $msg');
  };
  if (!T.testTextInput.isRegistered) T.testTextInput.register();
}

void endRun() {
  FlutterError.onError = _oldOnError;
  if (T.testTextInput.isRegistered) T.testTextInput.unregister();
  Report.current = null;
  Report.write();
}
