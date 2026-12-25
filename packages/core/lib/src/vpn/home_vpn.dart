import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';

import '../store/store.dart';
import 'config.dart';

/// Whether a connection goes through the VPN.
enum VpnUse {
  /// When the machine is on the user's network and this device isn't.
  auto,
  always,
  never;

  static VpnUse parse(String? v) =>
      values.where((u) => u.name == v).firstOrNull ?? auto;
}

enum VpnTrouble {
  /// Turned off on this device, or not set up completely.
  off,

  /// Stopped, and stays so until the user turns it on again.
  paused,

  /// The other end of the VPN doesn't answer.
  noAnswer,

  /// The VPN works; the machine behind it is the problem.
  machine,
}

/// Why something couldn't be reached through the VPN. [message] can be shown.
class VpnFailure implements Exception {
  final VpnTrouble trouble;
  final String message;
  const VpnFailure(this.trouble, this.message);
  @override
  String toString() => message;
}

/// What a running tunnel reports. Null durations mean never.
class TunnelStatus {
  final Duration? handshake;

  /// Since something was sent that got no answer.
  final Duration? silent;

  /// Since the last connection ended; zero while there is one.
  final Duration idle;
  final int open;

  /// It stopped by itself, because another device seems to use its key.
  final bool taken;
  const TunnelStatus(
      {this.handshake,
      this.silent,
      this.idle = Duration.zero,
      this.open = 0,
      this.taken = false});
}

/// A connection that failed inside a tunnel, with the native part's word
/// for why.
class TunnelDialException implements Exception {
  final String why;
  const TunnelDialException(this.why);
  @override
  String toString() => 'TunnelDialException($why)';
}

/// The WireGuard part. In package homevpn, which needs a native library;
/// tests here have their own.
abstract class TunnelEngine {
  /// [endpoint] is an address and port, not a name. Throws if the settings
  /// are refused.
  Future<Tunnel> start(VpnConfig config, String endpoint, {required bool shared});

  /// A new key pair, or the public key of [privateKey].
  ({String privateKey, String publicKey}) keys([String? privateKey]);
}

abstract class Tunnel {
  /// Throws [TunnelDialException].
  Future<Socket> dial(String host, int port);
  TunnelStatus get status;
  void setEndpoint(String endpoint);
  void setShared(bool shared, int keepalive);
  void stop();
}

/// An open connection to a machine's port.
class Dialed {
  final Socket socket;
  final bool viaVpn;

  /// Reached directly at an address on the user's own network, from a
  /// network that uses the same addresses. Usually that is home, but a hotel
  /// may number its network the same way, so this could be another machine.
  final bool unsure;
  const Dialed(this.socket, {this.viaVpn = false, this.unsure = false});
}

typedef Dial = Future<Dialed> Function(String host, int port,
    {VpnUse use, bool avoidDirect});

/// The VPN to the user's own network, for this app's connections only.
///
/// While it is on, it comes up when a connection needs it and goes down a
/// minute after the last one ended. On the user's own network it stays down.
/// Whether it is on, and with which setup, belongs to this device; the
/// setups themselves are in the vault.
class HomeVpn {
  final Store store;
  final TunnelEngine engine;

  /// Called when something the user can see has changed.
  void Function()? onChange;

  /// What this device is called on the user's other devices.
  String Function() deviceName;

  /// Whether SSH sessions still need the VPN while the vault is locked.
  bool Function() inUse;

  final Future<List<InternetAddress>> Function() ownAddresses;
  final Future<List<InternetAddress>> Function(String host) lookup;
  final Future<Socket> Function(String host, int port, Duration timeout) connect;
  final Duration checkEvery, idleAfter, nearbyWithin, silentAfter;

  HomeVpn(this.store, this.engine,
      {this.deviceName = _noName,
      this.inUse = _no,
      this.ownAddresses = _interfaces,
      this.lookup = InternetAddress.lookup,
      this.connect = _connect,
      this.checkEvery = const Duration(seconds: 3),
      this.idleAfter = const Duration(minutes: 1),
      this.nearbyWithin = const Duration(seconds: 3),
      this.silentAfter = const Duration(seconds: 30)}) {
    _sub = store.changes.listen((_) => _storeChanged());
  }

  static String _noName() => '';
  static bool _no() => false;
  static Future<Socket> _connect(String host, int port, Duration timeout) =>
      Socket.connect(host, port, timeout: timeout);
  static Future<List<InternetAddress>> _interfaces() async => [
        for (final i in await NetworkInterface.list()) ...i.addresses
      ];

  StreamSubscription<void>? _sub;
  Tunnel? _tunnel;
  Future<Tunnel>? _starting;
  VpnConfig? _running;

  /// The setup in use when the vault locked, for sessions that stay open.
  VpnConfig? _kept;

  /// When each other device last marked the setup, as of our start.
  Map<String, int> _marks = const {};
  DateTime? _startedAt, _askedAgain;
  Timer? _check;
  bool _wasShared = false;
  bool _connected = false;

  void _changed() => onChange?.call();

  // ---- the switch ----

  bool get on => store.kvGet('vpn_on') == '1';

  /// Why the VPN stopped by itself, to show until it is turned on again.
  String? get paused => _paused;
  String? _paused;

  /// Why it could not connect the last time it was needed. It stays on and
  /// tries again with the next connection. Null once one works.
  String? get failed => on && _paused == null && !connecting ? _failed : null;
  String? _failed;

  bool get up => _tunnel != null;

  /// The other end has answered since the tunnel came up.
  bool get connected => up && _connected;
  bool get connecting => _starting != null || (up && !_connected);

  /// The setup this device uses, or would use when turned on: the one picked,
  /// otherwise one that no other device uses, otherwise the only one.
  /// Null when there is none, and without keys while the vault is locked.
  VpnConfig? get chosen {
    final picked = store.vpn(store.kvGet('vpn_id'));
    if (picked != null) return picked;
    final all = store.vpns.where((c) => c.missing == null).toList();
    final me = store.deviceId;
    return all.where((c) => c.users.any((u) => u.device == me)).firstOrNull ??
        all.where((c) => c.users.isEmpty).firstOrNull ??
        (all.length == 1 ? all.single : null);
  }

  /// Turns it on, or on again after it stopped. Returns what is still
  /// missing, in words, or null.
  String? turnOn([String? id]) {
    if (id != null) store.kvSet('vpn_id', id);
    final c = chosen;
    if (c == null) return 'a setup';
    if (c.missing != null) return c.missing;
    store.kvSet('vpn_id', c.id);
    store.kvSet('vpn_on', '1');
    if (_running != null && _running!.id != c.id) _stop();
    _paused = _failed = null;
    _markUsed(c);
    _changed();
    return null;
  }

  void turnOff() {
    store.kvSet('vpn_on', null);
    _paused = _failed = null;
    _stop();
    _changed();
  }

  /// The user asked for a connection, so a VPN that another device had taken
  /// over may take it back.
  void userAsked() {
    if (_paused == null) return;
    _paused = null;
    _changed();
  }

  /// This device no longer uses [id].
  void forget(String id) {
    if (store.kvGet('vpn_id') == id) {
      turnOff();
      store.kvSet('vpn_id', null);
    }
    final f = VpnConfig.usedField(store.deviceId);
    if (store.get(id)?.fields[f] != null) store.update(id, {f: null});
  }

  /// Tells the user's other devices that this one uses the setup, which is
  /// how they know to share it. Only a shared one is marked again each time.
  void _markUsed(VpnConfig c) {
    if (!store.vault.isUnlocked) return;
    final me = store.deviceId;
    if (c.users.any((u) => u.device == me) && c.usersBeside(me).isEmpty) return;
    store.update(c.id, {
      VpnConfig.usedField(me): {
        'name': deviceName(),
        'at': DateTime.now().millisecondsSinceEpoch,
      }
    });
  }

  // ---- connections ----

  /// The setup to connect with. Null when the VPN is off or can't be used.
  VpnConfig? get _usable {
    if (!on) return null;
    if (!store.vault.isUnlocked) return _kept;
    final c = chosen;
    return c == null || c.missing != null || c.privateKey == null ? null : c;
  }

  /// Opens a connection to [host], through the VPN if it is for a machine on
  /// the user's own network and this device is somewhere else. Throws a
  /// [VpnFailure], or what [Socket.connect] throws.
  ///
  /// [avoidDirect]: the machine reached directly turned out to be another one.
  Future<Dialed> dial(String host, int port,
      {VpnUse use = VpnUse.auto, bool avoidDirect = false}) async {
    final c = use == VpnUse.never ? null : _usable;
    if (c == null) {
      if (use == VpnUse.always) {
        throw const VpnFailure(VpnTrouble.off,
            'This host is set to always use the home VPN, which is off on this device. Turn it on in Settings.');
      }
      return Dialed(await _direct(host, port));
    }
    if (use == VpnUse.auto && !await _isHome(c, host)) {
      return Dialed(await _direct(host, port));
    }
    Object? before;
    StackTrace? trace;
    if (use == VpnUse.auto && !avoidDirect && await nearby(c)) {
      try {
        final direct = await connect(host, port, nearbyWithin);
        // At home, where it is not needed.
        if (_failed != null) {
          _failed = null;
          _changed();
        }
        return Dialed(direct, unsure: true);
      } catch (e, st) {
        before = e;
        trace = st;
      }
    }
    try {
      return Dialed(await _throughVpn(c, host, port), viaVpn: true);
    } on VpnFailure catch (e) {
      // At home the VPN may not work at all, and then the machine being off
      // is the news.
      if (before != null && e.trouble == VpnTrouble.noAnswer) {
        Error.throwWithStackTrace(before, trace!);
      }
      if (e.trouble == VpnTrouble.noAnswer && on) {
        _failed = e.message;
        _changed();
      }
      rethrow;
    }
  }

  Future<Socket> _direct(String host, int port) =>
      connect(host, port, const Duration(seconds: 15));

  /// For syncing, which runs by itself: as [dial], but it doesn't take a
  /// setup that another device shares unless the VPN is already up here.
  Future<Socket> dialQuietly(String host, int port) async {
    final c = _usable;
    if (c != null &&
        !up &&
        c.usersBeside(store.deviceId).isNotEmpty &&
        await _isHome(c, host) &&
        !await nearby(c)) {
      throw const VpnFailure(VpnTrouble.off,
          'Away from home. Syncs when the home VPN is next in use.');
    }
    return (await dial(host, port)).socket;
  }

  /// Whether [host] is on the user's own network.
  Future<bool> _isHome(VpnConfig c, String host) async {
    final literal = InternetAddress.tryParse(host);
    if (literal != null) return c.covers(literal);
    if (c.coversName(host)) return true;
    try {
      return (await lookup(host).timeout(const Duration(seconds: 5))).any(c.covers);
    } catch (_) {
      // Nobody out here knows the name. The DNS at home may.
      return c.dns.isNotEmpty;
    }
  }

  /// Whether this device seems to be on the user's own network, going by its
  /// addresses.
  Future<bool> nearby(VpnConfig c) async {
    try {
      return (await ownAddresses()).any((a) => !a.isLoopback && c.covers(a));
    } catch (_) {
      return false;
    }
  }

  Future<Socket> _throughVpn(VpnConfig c, String host, int port) async {
    final stopped = _paused;
    if (stopped != null) throw VpnFailure(VpnTrouble.paused, stopped);
    final t = await _up(c);
    try {
      final s = await t.dial(host, port);
      if (identical(t, _tunnel) && (!_connected || _failed != null)) {
        _connected = true;
        _failed = null;
        _changed();
      }
      return s;
    } on TunnelDialException catch (e) {
      _look();
      final now = _paused;
      if (now != null) throw VpnFailure(VpnTrouble.paused, now);
      switch (e.why) {
        case 'no_answer':
          // Start over next time: the home address may have changed.
          if (identical(t, _tunnel) && t.status.open == 0) _stop();
          _changed();
          throw const VpnFailure(VpnTrouble.noAnswer,
              'The home VPN does not answer. Your home network may be offline, or its router does not know this device yet.');
        case 'name':
          throw VpnFailure(VpnTrouble.machine, 'Your home network does not know the name $host.');
        case 'refused':
          throw VpnFailure(VpnTrouble.machine, '$host is up, but nothing answers on port $port.');
        case 'timeout':
          throw VpnFailure(VpnTrouble.machine, 'The home VPN works, but $host does not answer.');
        default:
          throw VpnFailure(VpnTrouble.machine, 'Could not reach $host:$port through the home VPN.');
      }
    }
  }

  // ---- the tunnel ----

  Future<Tunnel> _up(VpnConfig c) {
    final t = _tunnel;
    if (t != null && _running?.id == c.id) return Future.value(t);
    return _starting ??= _start(c).whenComplete(() {
      _starting = null;
      _changed();
    });
  }

  Future<Tunnel> _start(VpnConfig c) async {
    _stop();
    _failed = null;
    _changed();
    final String endpoint;
    try {
      endpoint = await _resolve(c);
    } catch (_) {
      throw VpnFailure(VpnTrouble.noAnswer,
          'Could not find the address of ${c.endpointParts?.host ?? 'your home network'}. Is this device online?');
    }
    _wasShared = c.usersBeside(store.deviceId).isNotEmpty;
    final Tunnel t;
    try {
      t = await engine.start(c, endpoint, shared: _wasShared);
    } catch (_) {
      _failed = 'The home VPN could not start. Check its setup in Settings.';
      throw VpnFailure(VpnTrouble.off, _failed!);
    }
    // Turned off, or another setup picked, while it started.
    if (_usable?.id != c.id) {
      t.stop();
      throw const VpnFailure(VpnTrouble.off, 'The home VPN was turned off.');
    }
    _tunnel = t;
    _running = c;
    _connected = false;
    _startedAt = DateTime.now();
    _askedAgain = null;
    _marks = {for (final u in c.users) u.device: u.at};
    _check = Timer.periodic(checkEvery, (_) => _look());
    _markUsed(c);
    return t;
  }

  Future<String> _resolve(VpnConfig c) async {
    final e = c.endpointParts!;
    var a = InternetAddress.tryParse(e.host);
    if (a == null) {
      final all = await lookup(e.host).timeout(const Duration(seconds: 10));
      a = all.where((x) => x.type == InternetAddressType.IPv4).firstOrNull ?? all.first;
    }
    return a.type == InternetAddressType.IPv6
        ? '[${a.address}]:${e.port}'
        : '${a.address}:${e.port}';
  }

  void _stop() {
    _check?.cancel();
    _check = null;
    _tunnel?.stop();
    _tunnel = null;
    _running = null;
    _connected = false;
  }

  void _pause(String why) {
    _stop();
    _paused = why;
    _changed();
  }

  /// For tests of the screens.
  void pauseForTests(String why) => _pause(why);

  /// Looks after the running tunnel.
  void _look() {
    final t = _tunnel, c = _running;
    if (t == null || c == null) return;
    final s = t.status;
    if (s.taken) {
      _pause('The home VPN stopped answering. Another device may be using the same setup: only one can at a time. '
          'Turn it on again to use it here.');
      return;
    }
    if (s.open == 0 && s.idle >= idleAfter) {
      _stop();
      _changed();
      return;
    }
    if (!_connected && s.handshake != null) {
      _connected = true;
      _changed();
    }
    // The home address may have changed while a session was open.
    final silent = s.silent;
    final asked = _askedAgain;
    if (silent != null &&
        silent >= silentAfter &&
        (asked == null || DateTime.now().difference(asked) >= silentAfter)) {
      _askedAgain = DateTime.now();
      unawaited(_resolve(c).then((e) {
        if (identical(t, _tunnel)) t.setEndpoint(e);
      }).catchError((_) {}));
    }
  }

  void _storeChanged() {
    final t = _tunnel, c = _running;
    if (t == null || c == null || !store.vault.isUnlocked) return;
    final now = store.vpn(c.id);
    if (now == null) {
      store.kvSet('vpn_id', null);
      _pause('The setup that the home VPN used was deleted.');
      return;
    }
    final others = now.usersBeside(store.deviceId);
    final started = _startedAt!.millisecondsSinceEpoch;
    // The second half is for a device whose clock runs ahead of this one's.
    final newer = others.where((u) => u.at > started && u.at != _marks[u.device]).firstOrNull;
    if (newer != null) {
      _pause('The home VPN is now in use on ${newer.name.isEmpty ? 'another device' : newer.name}. '
          'Turn it on again to use it here.');
      return;
    }
    if (others.isNotEmpty != _wasShared) {
      _wasShared = others.isNotEmpty;
      t.setShared(_wasShared, now.keepalive);
    }
    // Edited: what is open carries on, the next connection uses the change.
    if (!_same(c, now) && t.status.open == 0) _stop();
  }

  static bool _same(VpnConfig a, VpnConfig b) =>
      a.privateKey == b.privateKey &&
      a.presharedKey == b.presharedKey &&
      a.serverKey == b.serverKey &&
      a.endpoint == b.endpoint &&
      a.mtu == b.mtu &&
      a.keepalive == b.keepalive &&
      '${a.addresses}${a.dns}${a.networks}' == '${b.addresses}${b.dns}${b.networks}';

  /// To call just before the vault locks. Sessions stay open then, and one
  /// that reconnects still needs the VPN, so the setup stays in memory for
  /// as long as any session is open.
  void beforeLock() => _kept = inUse() ? _usable : null;

  /// To call when a session has ended. Forgets what was kept for them.
  void letGo() {
    if (store.vault.isUnlocked || inUse()) return;
    _kept = null;
    if (_tunnel == null) return;
    _stop();
    _changed();
  }

  void dispose() {
    _sub?.cancel();
    _stop();
  }
}

/// A plain socket as the SSH library wants it.
class SocketForSsh implements SSHSocket {
  final Socket socket;
  SocketForSsh(this.socket);
  @override
  Stream<Uint8List> get stream => socket;
  @override
  StreamSink<List<int>> get sink => socket;
  @override
  Future<void> get done => socket.done;
  @override
  Future<void> close() async => await socket.close();
  @override
  void destroy() => socket.destroy();
  @override
  Future<void> flush() async => await socket.flush();
}
