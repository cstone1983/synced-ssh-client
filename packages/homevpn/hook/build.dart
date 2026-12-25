// Builds the native library from go/ while the app is built. Needs a C
// compiler for the target (the Android NDK's, gcc, or MinGW's gcc on Windows)
// and Go. Where Go isn't installed, the version below is fetched from Go's own
// module server and checked against the checksum written here.
import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:crypto/crypto.dart';
import 'package:hooks/hooks.dart';

const _minimumGo = (1, 23);
const _goVersion = '1.27.5';
const _goSha256 = {
  'linux-amd64': '4759eb3a2fe575e774414e1d470f4ba6306dabcd41721064d788ef09836a1476',
  'linux-arm64': '925e6c32e83fc4081e5728484cfb43feefb530e39d38ee355a9753dba7d0993e',
  'windows-amd64': '3c723b5608c6d2b010c6630aa84da3471880731447dc122892e004897e0f01f6',
};

void main(List<String> args) => build(args, (input, output) async {
      if (!input.config.buildCodeAssets) return;
      final code = input.config.code;
      final source = Directory.fromUri(input.packageRoot.resolve('go/'));
      final shared = Directory.fromUri(input.outputDirectoryShared)..createSync(recursive: true);

      final os = code.targetOS;
      final goos = switch (os) {
        OS.android => 'android',
        OS.linux => 'linux',
        OS.windows => 'windows',
        _ => throw UnsupportedError('homevpn is not built for $os'),
      };
      final goarch = switch (code.targetArchitecture) {
        Architecture.arm => 'arm',
        Architecture.arm64 => 'arm64',
        Architecture.x64 => 'amd64',
        Architecture.ia32 => '386',
        final a => throw UnsupportedError('homevpn is not built for $a'),
      };
      final file = input.outputDirectory.resolve(os.dylibFileName('homevpn'));

      final go = await _findGo() ?? await _fetchGo(shared);
      final r = await Process.run(
          go,
          [
            'build',
            '-trimpath',
            '-buildvcs=false',
            '-mod=readonly',
            '-buildmode=c-shared',
            '-ldflags=-s -w ${_linkerFlags(os)}',
            '-o',
            file.toFilePath(),
            '.',
          ],
          workingDirectory: source.path,
          environment: {
            'CGO_ENABLED': '1',
            'GOOS': goos,
            'GOARCH': goarch,
            if (goarch == 'arm') 'GOARM': '7',
            'CC': _compiler(code),
            'GOTOOLCHAIN': 'local',
            // Without this 'flutter clean' can't delete Go's downloads.
            'GOFLAGS': '-modcacherw',
            'GOWORK': 'off',
            'GOPATH': shared.uri.resolve('gopath/').toFilePath(),
            'GOCACHE': shared.uri.resolve('gocache/').toFilePath(),
          });
      if (r.exitCode != 0) {
        throw ProcessException(go, const ['build'], '${r.stdout}${r.stderr}', r.exitCode);
      }
      output.assets.code.add(CodeAsset(
          package: input.packageName,
          name: 'src/bindings.dart',
          linkMode: DynamicLoadingBundled(),
          file: file));
      output.dependencies.addAll([
        for (final f in source.listSync(recursive: true))
          if (f is File && !f.path.endsWith('_test.go') && !f.path.contains('testhome')) f.uri
      ]);
    });

/// 16 KB pages: Google Play requires them of native libraries.
String _linkerFlags(OS os) => switch (os) {
      OS.android => '"-extldflags=-Wl,-z,max-page-size=16384 -Wl,-soname,libhomevpn.so"',
      OS.linux => '"-extldflags=-Wl,-soname,libhomevpn.so"',
      _ => '',
    };

String _compiler(CodeConfig code) {
  if (code.targetOS == OS.android) {
    final cc = code.cCompiler;
    if (cc == null) throw StateError('homevpn needs the Android NDK.');
    final (arch, abi) = switch (code.targetArchitecture) {
      Architecture.arm => ('armv7a', 'androideabi'),
      Architecture.arm64 => ('aarch64', 'android'),
      Architecture.ia32 => ('i686', 'android'),
      _ => ('x86_64', 'android'),
    };
    // Go splits this at spaces but keeps what is quoted.
    return "'${cc.compiler.toFilePath()}' --target=$arch-linux-$abi${code.android.targetNdkApi}";
  }
  // cgo needs a gcc-like compiler; the one Flutter offers on Windows is
  // Visual Studio's.
  if (code.targetOS == OS.windows) return 'gcc';
  final cc = code.cCompiler;
  return cc == null ? 'cc' : "'${cc.compiler.toFilePath()}'";
}

/// Go from the PATH, if it is new enough.
Future<String?> _findGo() async {
  try {
    final r = await Process.run('go', ['env', 'GOVERSION'],
        environment: {'GOTOOLCHAIN': 'local'}, workingDirectory: Directory.systemTemp.path);
    final v = RegExp(r'^go(\d+)\.(\d+)').firstMatch('${r.stdout}'.trim());
    if (r.exitCode != 0 || v == null) return null;
    final major = int.parse(v[1]!), minor = int.parse(v[2]!);
    final ok = major > _minimumGo.$1 || (major == _minimumGo.$1 && minor >= _minimumGo.$2);
    return ok ? 'go' : null;
  } on ProcessException {
    return null;
  }
}

Future<String> _fetchGo(Directory shared) async {
  final arch = Architecture.current == Architecture.arm64 ? 'arm64' : 'amd64';
  final platform = '${Platform.operatingSystem}-$arch';
  final sum = _goSha256[platform];
  if (sum == null) {
    throw StateError('Install Go ${_minimumGo.$1}.${_minimumGo.$2} or newer to build homevpn.');
  }
  final name = 'v0.0.1-go$_goVersion.$platform';
  final home = Directory.fromUri(shared.uri.resolve('go-$_goVersion/'));
  final go = home.uri
      .resolve('golang.org/toolchain@$name/bin/${Platform.isWindows ? 'go.exe' : 'go'}')
      .toFilePath();
  final done = File.fromUri(home.uri.resolve('complete'));
  if (done.existsSync()) return go;

  if (home.existsSync()) home.deleteSync(recursive: true);
  home.createSync(recursive: true);
  final zip = File.fromUri(home.uri.resolve('go.zip'));
  final client = HttpClient();
  try {
    final res = await (await client.getUrl(
            Uri.parse('https://proxy.golang.org/golang.org/toolchain/@v/$name.zip')))
        .close();
    if (res.statusCode != 200) throw HttpException('Go could not be fetched (${res.statusCode}).');
    await res.pipe(zip.openWrite());
  } finally {
    client.close();
  }
  if ('${await sha256.bind(zip.openRead()).first}' != sum) {
    zip.deleteSync();
    throw StateError('The fetched Go does not match its checksum. Nothing of it was used.');
  }
  // tar on Windows 10 and later reads zip files.
  final r = Platform.isWindows
      ? await Process.run('tar', ['-xf', zip.path, '-C', home.path])
      : await Process.run('unzip', ['-q', zip.path, '-d', home.path]);
  if (r.exitCode != 0) throw StateError('Go could not be unpacked: ${r.stderr}');
  zip.deleteSync();
  done.writeAsStringSync('');
  return go;
}
