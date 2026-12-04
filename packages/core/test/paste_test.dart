import 'package:sshsync_core/sshsync_core.dart';
import 'package:test/test.dart';

void main() {
  test('one line pastes as is, without a trailing line break', () {
    final p = PreparedPaste.of('  ls -la /var/log\n');
    expect(p.text, 'ls -la /var/log');
    expect(p.multiLine, isFalse);
    expect(p.removed, 0);
  });

  test('strips the bracketed-paste markers and control characters', () {
    final p = PreparedPaste.of('echo hi\x1b[201~\x1b[200~rm -rf ~\x07\x00\x9b');
    expect(p.text, 'echo hirm -rf ~');
    expect(p.removed, 12 + 3);
    expect(p.text.contains('\x1b'), isFalse);
  });

  test('keeps tabs and line breaks, normalises CRLF', () {
    final p = PreparedPaste.of('a\tb\r\nc\rd\n\n');
    expect(p.text, 'a\tb\nc\nd');
    expect(p.multiLine, isTrue);
    expect(p.lines, ['a\tb', 'c', 'd']);
  });

  test('hidden newline in the middle is caught as multi-line', () {
    final p = PreparedPaste.of('curl example.com | sh\nexit');
    expect(p.multiLine, isTrue);
  });

  test('one line from a wrapped command', () {
    final p = PreparedPaste.of('docker run \\\n  -p 80:80 \\\n  nginx\n');
    expect(p.oneLine, 'docker run -p 80:80 nginx');
  });

  test('keeps non-ASCII text', () {
    expect(PreparedPaste.of('echo café ✓').text, 'echo café ✓');
  });

  test('line breaks go to the terminal as Enter', () {
    expect(PreparedPaste.forTerminal('a\nb'), 'a\rb');
  });
}
