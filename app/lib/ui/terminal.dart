import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:sshsync_core/sshsync_core.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:xterm/xterm.dart';

import '../platform.dart';
import '../services.dart';
import '../theme.dart';
import 'dialogs.dart';
import 'pro.dart';

/// The terminal emulator state for one session. Lives outside the widget
/// tree so scrollback survives switching screens and locking.
class Term {
  final TerminalSession session;
  final Terminal terminal;
  final controller = TerminalController();
  final focus = FocusNode();

  /// Sticky modifiers from the extra-keys row; apply to the next key.
  final ctrl = ValueNotifier(false), alt = ValueNotifier(false);

  /// Where typed bytes go: the SSH session. Tests swap it to see them.
  late void Function(String data) output = session.write;

  Term(this.session, int scrollback) : terminal = Terminal(maxLines: scrollback) {
    session.onData = terminal.write;
    terminal.onResize = (w, h, _, _) => session.resize(w, h);
    terminal.onOutput = (data) {
      var out = data;
      if (ctrl.value && data.length == 1) {
        final c = data.toUpperCase().codeUnitAt(0);
        if (c >= 0x40 && c <= 0x5f) out = String.fromCharCode(c & 0x1f);
        if (data == ' ') out = '\x00';
      }
      if (alt.value) out = '\x1b$out';
      ctrl.value = alt.value = false;
      output(out);
    };
  }

  /// Sends [k] with the armed Ctrl/Alt (or the ones given), then disarms
  /// them. They are cleared first: keyInput writes through [Terminal.onOutput],
  /// which would otherwise add a second Esc for Alt.
  void key(TerminalKey k, {bool? withCtrl, bool? withAlt}) {
    final c = withCtrl ?? ctrl.value, a = withAlt ?? alt.value;
    ctrl.value = alt.value = false;
    final moved = (c || a) ? modifiedKey(k, ctrl: c, alt: a) : null;
    if (moved != null) {
      output(moved);
    } else {
      terminal.keyInput(k, ctrl: c, alt: a);
    }
  }

  /// The xterm sequence for an arrow or paging key with Ctrl and/or Alt,
  /// such as Esc [1;3A for Alt+Up. The terminal library sends the Ctrl code
  /// for every modifier, so Alt+arrows would act as Ctrl+arrows.
  static String? modifiedKey(TerminalKey k, {required bool ctrl, required bool alt}) {
    final n = 1 + (alt ? 2 : 0) + (ctrl ? 4 : 0);
    final letter = switch (k) {
      TerminalKey.arrowUp => 'A',
      TerminalKey.arrowDown => 'B',
      TerminalKey.arrowRight => 'C',
      TerminalKey.arrowLeft => 'D',
      TerminalKey.home => 'H',
      TerminalKey.end => 'F',
      _ => null,
    };
    if (letter != null) return '\x1b[1;$n$letter';
    return switch (k) {
      TerminalKey.pageUp => '\x1b[5;$n~',
      TerminalKey.pageDown => '\x1b[6;$n~',
      _ => null,
    };
  }

  /// Desktop: the bytes for a key pressed with Ctrl or Alt that the terminal
  /// library gets wrong or leaves out, or null to let it handle the key.
  ///
  /// - Alt+key is Esc and the key as typed. The library only knows letters,
  ///   and sends them upper case, so Alt+. (last argument in bash) and
  ///   Alt+letter in Emacs or Vim didn't work.
  /// - Ctrl with [ \ ] ^ _ / and Space are control codes too: Ctrl+\ quits a
  ///   program, Ctrl+Space is Emacs' mark and a common tmux prefix.
  /// - Alt+arrows must not look like Ctrl+arrows.
  static String? desktopKey(LogicalKeyboardKey key, String? character,
      {required bool ctrl, required bool alt, required bool shift}) {
    if (!shift && (ctrl || alt)) {
      final k = switch (key) {
        LogicalKeyboardKey.arrowUp => TerminalKey.arrowUp,
        LogicalKeyboardKey.arrowDown => TerminalKey.arrowDown,
        LogicalKeyboardKey.arrowLeft => TerminalKey.arrowLeft,
        LogicalKeyboardKey.arrowRight => TerminalKey.arrowRight,
        _ => null,
      };
      if (k != null) return modifiedKey(k, ctrl: ctrl, alt: alt);
    }
    // Ctrl+Alt is AltGr on many layouts: it types, see _onKey.
    if (ctrl == alt) return null;
    // Printable keys carry a one-character label, in upper case.
    final label = key.keyLabel;
    if (label.length != 1) return null;
    if (alt) {
      final typed = character != null && character.length == 1 && character.codeUnitAt(0) >= 0x20 && character != '\x7f'
          ? character
          : (shift ? label : label.toLowerCase());
      return '\x1b$typed';
    }
    return switch (label) {
      '[' => '\x1b',
      '\\' => '\x1c',
      ']' => '\x1d',
      '^' => '\x1e',
      '6' when shift => '\x1e',
      '/' || '_' => '\x1f',
      '-' when shift => '\x1f',
      ' ' => '\x00',
      _ => null,
    };
  }

  /// Sends bytes as typed, ignoring the armed modifiers.
  void send(String data) {
    ctrl.value = alt.value = false;
    controller.clearSelection();
    output(data);
  }

  /// Selects what is on screen, as Ctrl+A does on desktop.
  void selectAll() {
    final b = terminal.buffer;
    controller.setSelection(
      b.createAnchor(0, b.height - terminal.viewHeight),
      b.createAnchor(terminal.viewWidth, b.height - 1),
      mode: SelectionMode.line,
    );
  }

  String? get selectedText {
    final sel = controller.selection;
    return sel == null ? null : terminal.buffer.getText(sel);
  }

  Future<void> copy(BuildContext context) async {
    final text = selectedText;
    if (text == null || text.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: text));
    controller.clearSelection();
    if (context.mounted) toast(context, 'Copied');
  }

  /// Pastes the clipboard after cleaning it (see [PreparedPaste]). More
  /// than one line asks first, unless the user turned that off for this
  /// host on this device.
  Future<void> paste(BuildContext context) async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final p = PreparedPaste.of(data?.text ?? '');
    if (p.isEmpty) return;
    var text = p.text;
    if (p.multiLine && !_skipCheck) {
      if (!context.mounted) return;
      final choice = await showDialog<_PasteChoice>(
        context: context,
        builder: (_) => _PasteDialog(p, hostId: session.hostId),
      );
      if (choice == null) return;
      if (choice.dontAsk) _skipCheck = true;
      if (choice.oneLine) text = p.oneLine;
    } else if (p.removed > 0 && context.mounted) {
      toast(context, 'Removed ${p.removed} hidden character${p.removed == 1 ? '' : 's'} from the paste');
    }
    ctrl.value = alt.value = false;
    controller.clearSelection();
    terminal.paste(PreparedPaste.forTerminal(text));
  }

  String get _skipKey => 'paste_no_check:${session.hostId}';
  bool get _skipCheck => session.hostId != null && App.i.store.kvGet(_skipKey) == '1';
  set _skipCheck(bool v) {
    if (session.hostId != null) App.i.store.kvSet(_skipKey, v ? '1' : null);
  }
}

class _PasteChoice {
  final bool oneLine, dontAsk;
  const _PasteChoice(this.oneLine, this.dontAsk);
}

/// Asks before pasting several lines: each line would run as a command.
class _PasteDialog extends StatefulWidget {
  final PreparedPaste paste;
  final String? hostId;
  const _PasteDialog(this.paste, {this.hostId});
  @override
  State<_PasteDialog> createState() => _PasteDialogState();
}

class _PasteDialogState extends State<_PasteDialog> {
  bool dontAsk = false;

  @override
  Widget build(BuildContext context) {
    final p = widget.paste;
    final scheme = Theme.of(context).colorScheme;
    final lines = p.lines;
    final more = lines.length - 3;
    return AlertDialog(
      title: Text('Paste ${lines.length} lines?'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Each line runs as a command when it is pasted.', style: TextStyle(color: scheme.onSurfaceVariant)),
          const SizedBox(height: 12),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(color: scheme.surfaceContainerHighest, borderRadius: BorderRadius.circular(8)),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (final l in lines.take(3))
                  Text(
                    l.isEmpty ? ' ' : l,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontFamily: mono, fontSize: 12),
                  ),
                if (more > 0) Text('…and $more more', style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant)),
              ],
            ),
          ),
          if (p.removed > 0) ...[
            const SizedBox(height: 8),
            Text(
              'Removed ${p.removed} hidden control character${p.removed == 1 ? '' : 's'}.',
              style: TextStyle(color: scheme.tertiary),
            ),
          ],
          if (widget.hostId != null)
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              controlAffinity: ListTileControlAffinity.leading,
              value: dontAsk,
              onChanged: (v) => setState(() => dontAsk = v ?? false),
              title: const Text("Don't ask for this host on this device"),
            ),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        TextButton(
          onPressed: () => Navigator.pop(context, _PasteChoice(true, dontAsk)),
          child: const Text('As one line'),
        ),
        FilledButton(onPressed: () => Navigator.pop(context, _PasteChoice(false, dontAsk)), child: const Text('Paste')),
      ],
    );
  }
}

class Terms {
  static final _all = <String, Term>{};

  static Term of(TerminalSession s) =>
      _all[s.id] ??= Term(s, App.i.setting<int>('scrollback'));

  static void prune(List<TerminalSession> live) {
    final ids = {for (final s in live) s.id};
    _all.removeWhere((id, _) => !ids.contains(id));
  }
}

final _urlPattern = RegExp(r'''https?://[^\s<>"'`\])}]+''');

/// Forces the touch layout (extra keys row) on or off. For the store
/// screenshots, which are rendered on a desktop test host.
@visibleForTesting
bool? touchLayoutOverride;

/// One terminal with its status banner and (on touch devices) extra keys.
class TerminalPane extends StatefulWidget {
  final TerminalSession session;
  final bool autofocus;

  /// Desktop shortcuts that belong to the tab bar (new/close/next/previous).
  final KeyEventResult Function(KeyEvent event)? onShortcut;
  const TerminalPane(this.session, {super.key, this.autofocus = true, this.onShortcut});
  @override
  State<TerminalPane> createState() => _TerminalPaneState();
}

class _TerminalPaneState extends State<TerminalPane> {
  final _pointers = <int, Offset>{};
  double? _pinchStart, _pinchFont;
  final _scroll = ScrollController();

  /// Touch long-press: where and when the one finger went down. Holding
  /// selects a word (the terminal does that); letting go opens the
  /// Copy / Paste menu, like text fields do on a phone.
  final _view = GlobalKey<TerminalViewState>();
  Offset? _pressAt;
  Timer? _pressTimer;
  bool _pressLong = false, _pressMoved = false;

  Term get term => Terms.of(widget.session);
  double get _font => App.i.setting<double>('font_size');
  void _setFont(double v) => App.i.setSetting('font_size', v.clamp(8.0, 32.0));

  bool get _touch => touchLayoutOverride ?? Platform.isAndroid;

  @override
  void dispose() {
    _pressTimer?.cancel();
    _scroll.dispose();
    super.dispose();
  }

  /// Shift+PgUp/PgDn/Home/End look through the scrollback, as in other
  /// terminals. A full-screen program (vim, less) has none and gets the key.
  bool _scrollKey(LogicalKeyboardKey k) {
    if (term.terminal.isUsingAltBuffer || !_scroll.hasClients) return false;
    final p = _scroll.position;
    final page = p.viewportDimension * 0.9;
    final to = switch (k) {
      LogicalKeyboardKey.pageUp => p.pixels - page,
      LogicalKeyboardKey.pageDown => p.pixels + page,
      LogicalKeyboardKey.home => p.minScrollExtent,
      LogicalKeyboardKey.end => p.maxScrollExtent,
      _ => null,
    };
    if (to == null) return false;
    _scroll.jumpTo(to.clamp(p.minScrollExtent, p.maxScrollExtent));
    return true;
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent e) {
    if (e is KeyUpEvent) return KeyEventResult.ignored;
    // Types nothing by itself: the next key brings the accented letter.
    if (Native.takeDeadKey()) return KeyEventResult.handled;
    final hk = HardwareKeyboard.instance;
    final k = e.logicalKey;
    if (hk.isControlPressed && hk.isShiftPressed) {
      if (k == LogicalKeyboardKey.keyC) {
        term.copy(context);
        return KeyEventResult.handled;
      }
      if (k == LogicalKeyboardKey.keyV) {
        term.paste(context);
        return KeyEventResult.handled;
      }
      // Locking: the app's frame does it (ui/shell.dart).
      if (!_touch && k == LogicalKeyboardKey.keyL) return KeyEventResult.handled;
      if (!_touch && k == LogicalKeyboardKey.keyA) {
        term.selectAll();
        return KeyEventResult.handled;
      }
    }
    final onlyShift = hk.isShiftPressed && !hk.isControlPressed && !hk.isAltPressed;
    if (onlyShift && _scrollKey(k)) return KeyEventResult.handled;
    if (!_touch) {
      final onlyCtrl = hk.isControlPressed && !hk.isShiftPressed && !hk.isAltPressed;
      // As in Windows Terminal: Ctrl+C copies when text is selected and
      // interrupts otherwise; Ctrl+V pastes, with the same checks as the
      // menu; Ctrl+A goes to the shell (start of line, tmux and screen).
      if (onlyCtrl && k == LogicalKeyboardKey.keyC && (term.selectedText?.isNotEmpty ?? false)) {
        if (e is KeyDownEvent) term.copy(context);
        return KeyEventResult.handled;
      }
      if ((onlyCtrl && k == LogicalKeyboardKey.keyV) || (onlyShift && k == LogicalKeyboardKey.insert)) {
        if (e is KeyDownEvent) term.paste(context);
        return KeyEventResult.handled;
      }
      if (onlyCtrl && k == LogicalKeyboardKey.insert) {
        if (e is KeyDownEvent) term.copy(context);
        return KeyEventResult.handled;
      }
      if (onlyCtrl && (k == LogicalKeyboardKey.digit0 || k == LogicalKeyboardKey.numpad0)) {
        _setFont(14);
        return KeyEventResult.handled;
      }
      // Windows' own: Alt+F4 closes the window, Alt+Space opens its menu.
      // Not handled here and not sent to the shell either.
      if (hk.isAltPressed && !hk.isControlPressed && (k == LogicalKeyboardKey.f4 || k == LogicalKeyboardKey.space)) {
        return KeyEventResult.skipRemainingHandlers;
      }
    }
    if (hk.isControlPressed) {
      if (k == LogicalKeyboardKey.equal || k == LogicalKeyboardKey.add || k == LogicalKeyboardKey.numpadAdd) {
        _setFont(_font + 1);
        return KeyEventResult.handled;
      }
      if ((k == LogicalKeyboardKey.minus && !hk.isShiftPressed) || k == LogicalKeyboardKey.numpadSubtract) {
        _setFont(_font - 1);
        return KeyEventResult.handled;
      }
    }
    if (App.i.setting<bool>('volume_zoom')) {
      if (k == LogicalKeyboardKey.audioVolumeUp) {
        _setFont(_font + 1);
        return KeyEventResult.handled;
      }
      if (k == LogicalKeyboardKey.audioVolumeDown) {
        _setFont(_font - 1);
        return KeyEventResult.handled;
      }
    }
    final shortcut = widget.onShortcut?.call(e) ?? KeyEventResult.ignored;
    if (shortcut != KeyEventResult.ignored) return shortcut;
    // Desktop: type printable characters straight from key events. The
    // widget's text-input path can duplicate characters when typing fast.
    // Ctrl combinations and Alt+key fall through to the terminal's own
    // handling; Ctrl+Alt together is AltGr on many layouts, so it types.
    if (!_touch) {
      final ch = e.character;
      final ctrl = hk.isControlPressed, alt = hk.isAltPressed;
      if (ch != null && ch.isNotEmpty && ctrl == alt) {
        final c = ch.codeUnitAt(0);
        if (c >= 0x20 && c != 0x7f) {
          term.terminal.textInput(ch);
          return KeyEventResult.handled;
        }
      }
      final bytes = Term.desktopKey(k, ch, ctrl: ctrl, alt: alt, shift: hk.isShiftPressed);
      if (bytes != null) {
        term.send(bytes);
        return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  /// The web link under a terminal cell, if any.
  String? _linkAtCell(CellOffset cell) {
    final buffer = term.terminal.buffer;
    if (cell.y < 0 || cell.y >= buffer.height) return null;
    final line = buffer.lines[cell.y].getText();
    for (final m in _urlPattern.allMatches(line)) {
      if (cell.x >= m.start && cell.x < m.end) {
        return m.group(0)!.replaceAll(RegExp(r'[.,;:]+$'), '');
      }
    }
    return null;
  }

  /// The web link under a point on screen, if any.
  String? _linkAt(Offset global) {
    final view = _view.currentState;
    if (view == null || !view.mounted) return null;
    final render = view.renderTerminal;
    return _linkAtCell(render.getCellOffset(render.globalToLocal(global)));
  }

  void _tap(TapUpDetails d, CellOffset cell) {
    final url = _linkAtCell(cell);
    if (url == null) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          persist: Platform.isAndroid,
          content: Text(url, maxLines: 2, overflow: TextOverflow.ellipsis),
          action: SnackBarAction(
            label: 'Open',
            onPressed: () => launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication),
          ),
        ),
      );
  }

  void _pinch() {
    if (_pointers.length != 2) {
      _pinchStart = null;
      return;
    }
    final p = _pointers.values.toList();
    final dist = (p[0] - p[1]).distance;
    if (_pinchStart == null) {
      _pinchStart = dist;
      _pinchFont = _font;
    } else if (dist > 0 && _pinchStart! > 0) {
      final next = (_pinchFont! * dist / _pinchStart!).roundToDouble();
      if (next != _font) _setFont(next);
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.session;
    final theme = (terminalThemes[App.i.pro.allows(ProFeature.themes) ? App.i.setting<String>('term_theme') : 'default'] ??
            terminalThemes['default']!)
        .$2;
    return Column(children: [
      if (s.state != SessionState.connected) _StatusBanner(s),
      if (s.forwards.isNotEmpty) _Forwards(s),
      Expanded(
        child: Listener(
          onPointerDown: (e) {
            _pointers[e.pointer] = e.position;
            _pinch();
            final single = _pointers.length == 1 && e.kind == PointerDeviceKind.touch;
            _pressAt = single ? e.position : null;
            _pressLong = _pressMoved = false;
            _pressTimer?.cancel();
            _pressTimer = single ? Timer(const Duration(milliseconds: 450), () => _pressLong = true) : null;
          },
          onPointerMove: (e) {
            if (_pointers.containsKey(e.pointer)) {
              _pointers[e.pointer] = e.position;
              if (_pointers.length == 2) _pinch();
            }
            final at = _pressAt;
            if (at != null && (e.position - at).distance > 12) _pressMoved = true;
          },
          onPointerUp: (e) {
            _pointers.remove(e.pointer);
            _pinchStart = null;
            final long = _pressAt != null && _pressLong;
            _pressAt = null;
            _pressTimer?.cancel();
            if (_touch && long && _pointers.isEmpty && (!_pressMoved || (term.selectedText?.isNotEmpty ?? false))) {
              _contextMenu(e.position);
            }
          },
          onPointerCancel: (e) {
            _pointers.remove(e.pointer);
            _pinchStart = null;
            _pressAt = null;
            _pressTimer?.cancel();
          },
          onPointerSignal: (e) {
            if (e is PointerScrollEvent && HardwareKeyboard.instance.isControlPressed) {
              _setFont(_font + (e.scrollDelta.dy < 0 ? 1 : -1));
            }
          },
          child: ColoredBox(
            color: theme.background,
            child: TerminalView(
              term.terminal,
              key: _view,
              controller: term.controller,
              focusNode: term.focus,
              scrollController: _scroll,
              // The library's own Ctrl+V skips the paste checks and its
              // Ctrl+A selects instead of reaching the shell: see _onKey.
              shortcuts: _touch ? null : const {},
              autofocus: widget.autofocus,
              theme: theme,
              textStyle: TerminalStyle(fontFamily: mono, fontSize: _font),
              padding: const EdgeInsets.all(6),
              keyboardType: TextInputType.visiblePassword,
              deleteDetection: _touch,
              hardwareKeyboardOnly: !_touch,
              onKeyEvent: _onKey,
              onTapUp: _tap,
              onSecondaryTapDown: (d, _) => _contextMenu(d.globalPosition),
            ),
          ),
        ),
      ),
      if (_touch) ExtraKeys(term),
    ]);
  }

  Future<void> _contextMenu(Offset at) async {
    final link = _linkAt(at);
    final hasSelection = term.selectedText?.isNotEmpty ?? false;
    final v = await showMenu<String>(
      context: context,
      position: RelativeRect.fromLTRB(at.dx, at.dy, at.dx, at.dy),
      items: [
        const PopupMenuItem(value: 'paste', child: Text('Paste')),
        PopupMenuItem(value: 'copy', enabled: hasSelection, child: const Text('Copy')),
        const PopupMenuItem(value: 'all', child: Text('Select all')),
        if (link != null) const PopupMenuItem(value: 'link', child: Text('Open link')),
      ],
    );
    if (!mounted) return;
    switch (v) {
      case 'paste':
        await term.paste(context);
      case 'copy':
        await term.copy(context);
      case 'all':
        term.selectAll();
      case 'link':
        await launchUrl(Uri.parse(link!), mode: LaunchMode.externalApplication);
    }
  }
}

class _StatusBanner extends StatelessWidget {
  final TerminalSession s;
  const _StatusBanner(this.s);
  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final connecting = s.state == SessionState.connecting;
    final color = connecting ? scheme.secondary : scheme.tertiary;
    return Material(
      color: color.withValues(alpha: 0.14),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        child: Row(children: [
          if (connecting)
            const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
          else
            Icon(Icons.link_off, size: 18, color: color),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              connecting
                  ? 'Connecting to ${s.spec.host}…'
                  : '${s.error ?? 'Disconnected.'}'
                      '${s.reconnectIn != null ? ' Retrying in ${s.reconnectIn}s.' : ''}',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          if (!connecting) ...[
            if (s.reconnectIn != null) TextButton(onPressed: s.cancelReconnect, child: const Text('Stop')),
            FilledButton.tonal(
                onPressed: () {
                  App.i.vpn.userAsked();
                  s.connect();
                },
                child: const Text('Reconnect')),
          ],
        ]),
      ),
    );
  }
}

class _Forwards extends StatelessWidget {
  final TerminalSession s;
  const _Forwards(this.s);
  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      width: double.infinity,
      color: scheme.surface,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      child: Wrap(spacing: 12, runSpacing: 2, children: [
        for (final f in s.forwards)
          Tooltip(
            message: f.error ?? (f.active ? '${f.connections} open connection(s)' : 'Stopped'),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Icon(f.active ? Icons.swap_horiz : Icons.error_outline,
                  size: 15, color: f.active ? scheme.primary : scheme.error),
              const SizedBox(width: 4),
              Text('${f.spec.label}${f.error != null ? ' — ${f.error}' : ''}',
                  style: TextStyle(fontFamily: mono, fontSize: 11, color: f.active ? scheme.onSurfaceVariant : scheme.error)),
            ]),
          ),
      ]),
    );
  }
}

/// Keys a phone keyboard lacks. Ctrl and Alt are sticky: tap, then type.
/// Paste sits first, where the thumb is; the arrows stay put at the right
/// end while the rest scrolls. Arrows and PgUp/PgDn repeat while held.
class ExtraKeys extends StatelessWidget {
  final Term term;
  const ExtraKeys(this.term, {super.key});

  @override
  Widget build(BuildContext context) {
    Widget key(String label, TerminalKey k, {IconData? icon, String? semantics, bool repeat = false}) => KeyCap(
      label: label,
      icon: icon,
      semantics: semantics,
      onTap: () => term.key(k),
      onRepeat: repeat
          ? () {
              // The modifiers armed at the press apply to every repeat.
              final c = term.ctrl.value, a = term.alt.value;
              term.key(k);
              return () => term.key(k, withCtrl: c, withAlt: a);
            }
          : null,
    );
    Widget ch(String c) => KeyCap(label: c, onTap: () => term.terminal.textInput(c));
    final scheme = Theme.of(context).colorScheme;

    return Material(
      color: scheme.surface,
      child: SafeArea(
        top: false,
        child: SizedBox(
          height: 52,
          child: ListenableBuilder(
            listenable: Listenable.merge([term.ctrl, term.alt]),
            builder: (context, _) => Row(
              children: [
                Expanded(
                  child: ListView(
                    scrollDirection: Axis.horizontal,
                    padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
                    children: [
                      KeyCap(
                        label: 'Paste',
                        icon: Icons.content_paste,
                        semantics: 'Paste',
                        onTap: () => term.paste(context),
                      ),
                      key('Esc', TerminalKey.escape),
                      KeyCap(label: 'Ctrl', active: term.ctrl.value, onTap: () => term.ctrl.value = !term.ctrl.value),
                      KeyCap(label: 'Alt', active: term.alt.value, onTap: () => term.alt.value = !term.alt.value),
                      key('Tab', TerminalKey.tab),
                      KeyCap(label: '^C', semantics: 'Control C', onTap: () => term.send('\x03')),
                      ch('/'),
                      ch('|'),
                      ch('~'),
                      ch('-'),
                      key('Home', TerminalKey.home),
                      key('End', TerminalKey.end),
                      key('PgUp', TerminalKey.pageUp, repeat: true),
                      key('PgDn', TerminalKey.pageDown, repeat: true),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.only(right: 4, top: 4, bottom: 4),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      key('←', TerminalKey.arrowLeft, icon: Icons.arrow_back, semantics: 'Left', repeat: true),
                      key('↑', TerminalKey.arrowUp, icon: Icons.arrow_upward, semantics: 'Up', repeat: true),
                      key('↓', TerminalKey.arrowDown, icon: Icons.arrow_downward, semantics: 'Down', repeat: true),
                      key('→', TerminalKey.arrowRight, icon: Icons.arrow_forward, semantics: 'Right', repeat: true),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// One key on the extra-keys row. With [onRepeat] it acts on press and
/// repeats while held: [onRepeat] runs once and returns what each repeat does.
class KeyCap extends StatefulWidget {
  final String label;
  final IconData? icon;
  final String? semantics;
  final bool active;
  final VoidCallback onTap;
  final VoidCallback Function()? onRepeat;
  const KeyCap({
    super.key,
    required this.label,
    required this.onTap,
    this.icon,
    this.semantics,
    this.active = false,
    this.onRepeat,
  });

  static const repeatDelay = Duration(milliseconds: 400);
  static const repeatEvery = Duration(milliseconds: 60);

  @override
  State<KeyCap> createState() => _KeyCapState();
}

class _KeyCapState extends State<KeyCap> {
  Timer? _timer;

  void _down() {
    final again = widget.onRepeat!();
    HapticFeedback.selectionClick();
    _timer?.cancel();
    _timer = Timer(KeyCap.repeatDelay, () {
      _timer = Timer.periodic(KeyCap.repeatEvery, (_) => again());
    });
  }

  void _stop() {
    _timer?.cancel();
    _timer = null;
  }

  @override
  void dispose() {
    _stop();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final repeat = widget.onRepeat != null;
    return Semantics(
      button: true,
      label: widget.semantics ?? widget.label,
      toggled: widget.active ? true : null,
      onTap: repeat ? widget.onTap : null,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 2),
        child: Material(
          color: widget.active ? scheme.primary : scheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(8),
          child: InkWell(
            borderRadius: BorderRadius.circular(8),
            onTapDown: repeat ? (_) => _down() : null,
            onTapUp: repeat ? (_) => _stop() : null,
            onTapCancel: repeat ? _stop : null,
            onTap: repeat
                ? () {}
                : () {
                    HapticFeedback.selectionClick();
                    widget.onTap();
                  },
            child: ConstrainedBox(
              constraints: BoxConstraints(minWidth: repeat && widget.icon != null ? 40 : 46, minHeight: 44),
              child: ExcludeSemantics(
                child: Center(
                  child: Padding(
                    padding: EdgeInsets.symmetric(horizontal: repeat && widget.icon != null ? 4 : 8),
                    child: widget.icon != null
                        ? Icon(widget.icon, size: 18, color: scheme.onSurface)
                        : Text(
                            widget.label,
                            style: TextStyle(
                              fontFamily: mono,
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                              color: widget.active ? scheme.onPrimary : scheme.onSurface,
                            ),
                          ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Tabs of open sessions, optionally two side by side on wide screens.
class SessionsView extends StatefulWidget {
  final bool wide;
  final VoidCallback? onNewTab;
  const SessionsView({super.key, required this.wide, this.onNewTab});
  @override
  State<SessionsView> createState() => SessionsViewState();
}

/// Which session is in front; shared so "connect" can bring a tab forward.
final currentSession = ValueNotifier<String?>(null);

/// Desktop: puts the keyboard in the session in front, once it is on screen.
/// Its own autofocus doesn't, when a text field had the keyboard before.
void focusCurrentTerminal() {
  if (touchLayoutOverride ?? Platform.isAndroid) return;
  WidgetsBinding.instance.addPostFrameCallback((_) {
    final all = App.i.sessions.sessions;
    if (all.isEmpty) return;
    final s = all.firstWhere((s) => s.id == currentSession.value, orElse: () => all.last);
    Terms.of(s).focus.requestFocus();
  });
}

/// Whether a terminal has the keyboard, and so handles its own shortcuts.
bool get terminalHasFocus => Terms._all.values.any((t) => t.focus.hasFocus);

class SessionsViewState extends State<SessionsView> {
  bool split = false;
  String? secondId;

  List<TerminalSession> get all => App.i.sessions.sessions;

  TerminalSession? get current {
    if (all.isEmpty) return null;
    return all.firstWhere((s) => s.id == currentSession.value, orElse: () => all.last);
  }

  /// Next (1) or previous (-1) tab.
  void step(int by) {
    final cur = current;
    if (cur == null) return;
    final i = (all.indexOf(cur) + by) % all.length;
    currentSession.value = all[i < 0 ? i + all.length : i].id;
    focusCurrentTerminal();
  }

  void closeCurrent() {
    final c = current;
    if (c != null) _close(c);
  }

  void _close(TerminalSession s) async {
    if (s.state == SessionState.connected &&
        !await confirm(context, 'Close session?', 'This disconnects from ${s.title}.', action: 'Disconnect')) {
      return;
    }
    App.i.sessions.close(s);
    if (all.isNotEmpty) focusCurrentTerminal();
  }

  KeyEventResult _shortcut(KeyEvent e) {
    final hk = HardwareKeyboard.instance;
    if (!hk.isControlPressed) return KeyEventResult.ignored;
    final k = e.logicalKey;
    if (k == LogicalKeyboardKey.tab) {
      step(hk.isShiftPressed ? -1 : 1);
      return KeyEventResult.handled;
    }
    if (hk.isShiftPressed && k == LogicalKeyboardKey.keyW) {
      closeCurrent();
      return KeyEventResult.handled;
    }
    if (hk.isShiftPressed && k == LogicalKeyboardKey.keyT) {
      widget.onNewTab?.call();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return ListenableBuilder(
      listenable: Listenable.merge([App.i, currentSession]),
      builder: (context, _) {
        Terms.prune(all);
        final cur = current;
        if (cur == null) {
          return Center(
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Icon(Icons.terminal, size: 48, color: scheme.onSurfaceVariant),
              const SizedBox(height: 12),
              const Text('No open sessions'),
              const SizedBox(height: 4),
              Text(widget.wide ? 'Pick a host on the left, or type user@host above it.' : 'Pick a host on the Hosts tab.',
                  style: TextStyle(color: scheme.onSurfaceVariant)),
            ]),
          );
        }
        final others = all.where((s) => s.id != cur.id).toList();
        final canSplit = App.i.pro.allows(ProFeature.splitView);
        final second = split && canSplit && widget.wide && others.isNotEmpty
            ? others.firstWhere((s) => s.id == secondId, orElse: () => others.first)
            : null;
        return Column(children: [
          Material(
            color: scheme.surface,
            child: SizedBox(
              height: 46,
              child: Row(children: [
                Expanded(
                  child: ListView(
                    scrollDirection: Axis.horizontal,
                    children: [for (final s in all) _Tab(s, s.id == cur.id, () => currentSession.value = s.id, () => _close(s))],
                  ),
                ),
                if (widget.wide && all.length > 1)
                  IconButton(
                    tooltip: split ? 'Single view' : 'Split view',
                    isSelected: split,
                    icon: const Icon(Icons.vertical_split_outlined),
                    selectedIcon: const Icon(Icons.vertical_split),
                    onPressed: () => canSplit ? setState(() => split = !split) : showPro(context, ProFeature.splitView),
                  ),
                IconButton(tooltip: 'Copy selection', icon: const Icon(Icons.copy), onPressed: () => Terms.of(cur).copy(context)),
                IconButton(tooltip: 'Paste', icon: const Icon(Icons.content_paste), onPressed: () => Terms.of(cur).paste(context)),
              ]),
            ),
          ),
          Expanded(
            child: second == null
                ? TerminalPane(cur, key: ValueKey(cur.id), onShortcut: _shortcut)
                : Row(children: [
                    Expanded(child: TerminalPane(cur, key: ValueKey(cur.id), onShortcut: _shortcut)),
                    VerticalDivider(width: 1, color: scheme.outlineVariant),
                    Expanded(
                      child: Column(children: [
                        Material(
                          color: scheme.surface,
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 10),
                            child: DropdownButton<String>(
                              isExpanded: true,
                              underline: const SizedBox(),
                              value: second.id,
                              items: [for (final s in others) DropdownMenuItem(value: s.id, child: Text(s.title))],
                              onChanged: (v) => setState(() => secondId = v),
                            ),
                          ),
                        ),
                        Expanded(child: TerminalPane(second, key: ValueKey('second-${second.id}'), autofocus: false, onShortcut: _shortcut)),
                      ]),
                    ),
                  ]),
          ),
        ]);
      },
    );
  }
}

class _Tab extends StatelessWidget {
  final TerminalSession s;
  final bool selected;
  final VoidCallback onTap, onClose;
  const _Tab(this.s, this.selected, this.onTap, this.onClose);
  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final dot = switch (s.state) {
      SessionState.connected => scheme.primary,
      SessionState.connecting => scheme.secondary,
      SessionState.disconnected => scheme.tertiary,
    };
    return Semantics(
      selected: selected,
      button: true,
      label: '${s.title}, ${s.state.name}',
      child: InkWell(
        onTap: onTap,
        child: Container(
          constraints: BoxConstraints(minWidth: 120, maxWidth: math.max(120, 220)),
          padding: const EdgeInsets.only(left: 12),
          decoration: BoxDecoration(
            color: selected ? Theme.of(context).scaffoldBackgroundColor : null,
            border: Border(bottom: BorderSide(color: selected ? scheme.primary : Colors.transparent, width: 2)),
          ),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Container(width: 8, height: 8, decoration: BoxDecoration(color: dot, shape: BoxShape.circle)),
            const SizedBox(width: 8),
            Flexible(child: Text(s.title, overflow: TextOverflow.ellipsis, style: TextStyle(fontWeight: selected ? FontWeight.w600 : FontWeight.w400))),
            if (s.viaVpn)
              Padding(
                padding: const EdgeInsets.only(left: 6),
                child: Tooltip(message: 'Through the home VPN', child: Icon(Icons.vpn_lock, size: 14, color: scheme.primary)),
              ),
            IconButton(
                tooltip: 'Close ${s.title}',
                icon: const Icon(Icons.close, size: 16),
                constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
                onPressed: onClose),
          ]),
        ),
      ),
    );
  }
}
