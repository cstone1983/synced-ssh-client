/// Makes clipboard text safe to paste into a shell.
///
/// Text copied from a web page can hide characters that a terminal acts
/// on: a line break runs a command at once, and the bracketed-paste end
/// marker (`ESC [201~`) lets the rest of the text escape the shell's paste
/// protection. [PreparedPaste.of] removes those characters and tells the
/// app whether to ask before pasting.
library;

class PreparedPaste {
  /// The cleaned text, with `\n` between lines and no line break at the end.
  final String text;

  /// How many hidden control characters were removed.
  final int removed;

  const PreparedPaste._(this.text, this.removed);

  static final _pasteMarkers = RegExp('\x1b\\[20[01]~');

  factory PreparedPaste.of(String raw) {
    var removed = 0;
    var s = raw.replaceAllMapped(_pasteMarkers, (m) {
      removed += m[0]!.length;
      return '';
    });
    s = s.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
    final out = StringBuffer();
    for (final rune in s.runes) {
      final keep = rune == 0x09 ||
          rune == 0x0a ||
          (rune >= 0x20 && rune != 0x7f && (rune < 0x80 || rune > 0x9f));
      if (keep) {
        out.writeCharCode(rune);
      } else {
        removed++;
      }
    }
    // A line break at the end would run the last line straight away.
    var text = out.toString().replaceFirst(RegExp(r'\s+$'), '');
    if (!text.contains('\n')) text = text.trimLeft();
    return PreparedPaste._(text, removed);
  }

  bool get isEmpty => text.isEmpty;

  /// More than one line: the app asks before pasting.
  bool get multiLine => text.contains('\n');

  List<String> get lines => text.split('\n');

  /// All lines joined with spaces, for a command a web page wrapped.
  /// A trailing backslash (shell line continuation) is dropped.
  String get oneLine => [
        for (final l in lines)
          if (l.trim().isNotEmpty) l.trim().replaceFirst(RegExp(r'\s*\\$'), '')
      ].where((l) => l.isNotEmpty).join(' ');

  /// What to send to the terminal: line breaks as Enter (CR), as a real
  /// terminal sends them.
  static String forTerminal(String text) => text.replaceAll('\n', '\r');
}
