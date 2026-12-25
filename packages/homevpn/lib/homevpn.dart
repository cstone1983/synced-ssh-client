import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:sshsync_core/sshsync_core.dart';

import 'src/bindings.dart';

/// WireGuard from the native library in `go/`, built by `hook/build.dart`.
class NativeTunnelEngine implements TunnelEngine {
  const NativeTunnelEngine();

  @override
  Future<Tunnel> start(VpnConfig c, String endpoint, {required bool shared}) async {
    final r = _call((a) => homevpnStart(_text(a, jsonEncode(settings(c, endpoint, shared: shared)))));
    return NativeTunnel._(r['id'] as int, r['port'] as int, r['token'] as String);
  }

  /// What the native part is told. The DNS servers have to be inside the
  /// tunnel's networks, or their answers would be dropped.
  static Map<String, dynamic> settings(VpnConfig c, String endpoint, {required bool shared}) => {
        'private_key': c.privateKey,
        'public_key': c.serverKey,
        'preshared_key': c.presharedKey ?? '',
        'endpoint': endpoint,
        'addresses': c.addresses,
        'dns': c.dns,
        'networks': [
          for (final r in c.ranges) '$r',
          for (final d in c.dns) '${IpRange.tryParse(d)!}',
        ],
        'mtu': c.mtu,
        'keepalive': c.keepalive,
        'shared': shared,
      };

  @override
  ({String privateKey, String publicKey}) keys([String? privateKey]) {
    final r = _call((a) => homevpnKeys(_text(a, privateKey ?? '')));
    return (privateKey: r['private_key'] as String, publicKey: r['public_key'] as String);
  }
}

/// Memory for a text that may hold a key: wiped before it is given back.
Pointer<Char> _text(Arena arena, String s) {
  final bytes = utf8.encode(s);
  final p = arena.using(
      calloc<Uint8>(bytes.length + 1), (p) {
        p.asTypedList(bytes.length + 1).fillRange(0, bytes.length + 1, 0);
        calloc.free(p);
      });
  p.asTypedList(bytes.length).setAll(0, bytes);
  zero(bytes);
  return p.cast();
}

Map<String, dynamic> _call(Pointer<Char> Function(Arena arena) f) {
  final p = using(f);
  final Map<String, dynamic> r;
  try {
    r = jsonDecode(p.cast<Utf8>().toDartString()) as Map<String, dynamic>;
  } finally {
    homevpnFree(p);
  }
  final error = r['error'];
  if (error != null) throw TunnelDialException('$error');
  return r;
}

class NativeTunnel implements Tunnel {
  final int _id, _port;
  final String _token;
  bool _stopped = false;
  NativeTunnel._(this._id, this._port, this._token);

  /// Through the library's own door on this device: a local connection that
  /// it passes on into the tunnel. See `serve` in go/tunnel.go.
  @override
  Future<Socket> dial(String host, int port) async {
    final Socket s;
    try {
      s = await Socket.connect(InternetAddress.loopbackIPv4, _port,
          timeout: const Duration(seconds: 5));
    } on SocketException {
      throw const TunnelDialException('closed');
    }
    try {
      s.setOption(SocketOption.tcpNoDelay, true);
      // Only has to differ from this app's other connections: the token is
      // what keeps others out.
      final ticket = '${_tickets++}'.padLeft(16, '0');
      final target = utf8.encode(host.contains(':') ? '[$host]:$port' : '$host:$port');
      s.add([...ascii.encode('$_token$ticket'), target.length >> 8, target.length & 0xff, ...target]);
      await s.flush();
      final asked = Stopwatch()..start();
      while (true) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        if (_stopped) throw const TunnelDialException('closed');
        if (_call((a) => homevpnResult(_id, _text(a, ticket)))['open'] == true) return s;
        if (asked.elapsed > const Duration(seconds: 30)) throw const TunnelDialException('timeout');
      }
    } on SocketException {
      s.destroy();
      throw const TunnelDialException('closed');
    } on TunnelDialException {
      s.destroy();
      rethrow;
    }
  }

  static int _tickets = 1;

  @override
  TunnelStatus get status {
    if (_stopped) return const TunnelStatus();
    final Map<String, dynamic> r;
    try {
      r = _call((_) => homevpnStatus(_id));
    } on TunnelDialException {
      return const TunnelStatus();
    }
    Duration? ago(String k) =>
        (r[k] as int) < 0 ? null : Duration(milliseconds: r[k] as int);
    return TunnelStatus(
        handshake: ago('handshake'),
        silent: ago('silent'),
        idle: ago('idle')!,
        open: r['open'] as int,
        taken: r['taken'] as bool);
  }

  @override
  void setEndpoint(String endpoint) {
    if (_stopped) return;
    try {
      _call((a) => homevpnEndpoint(_id, _text(a, endpoint)));
    } on TunnelDialException {
      // It stopped by itself; the next look at its status says so.
    }
  }

  @override
  void setShared(bool shared, int keepalive) {
    if (!_stopped) homevpnShared(_id, shared ? 1 : 0, keepalive);
  }

  @override
  void stop() {
    if (_stopped) return;
    _stopped = true;
    homevpnStop(_id);
  }
}
