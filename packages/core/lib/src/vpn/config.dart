import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../crypto/crypto.dart';
import '../store/schema.dart';
import '../store/store.dart';
import '../vault/vault.dart';

/// A range of addresses, such as 192.0.2.0/24.
class IpRange {
  final InternetAddress base;
  final int bits;
  const IpRange._(this.base, this.bits);

  /// Also takes a single address. Null if [text] is neither.
  static IpRange? tryParse(String text) {
    final parts = text.trim().split('/');
    if (parts.length > 2) return null;
    final a = InternetAddress.tryParse(parts[0].trim());
    if (a == null) return null;
    final max = a.rawAddress.length * 8;
    final bits = parts.length == 1 ? max : int.tryParse(parts[1].trim());
    if (bits == null || bits < 0 || bits > max) return null;
    return IpRange._(a, bits);
  }

  bool get isEverything => bits == 0;

  bool contains(InternetAddress a) {
    final x = base.rawAddress, y = a.rawAddress;
    if (x.length != y.length) return false;
    for (var i = 0, left = bits; left > 0; i++, left -= 8) {
      final mask = left >= 8 ? 0xff : (0xff << (8 - left)) & 0xff;
      if ((x[i] & mask) != (y[i] & mask)) return false;
    }
    return true;
  }

  @override
  String toString() => '${base.address}/$bits';
}

/// A device that has used a VPN setup.
typedef VpnUser = ({String device, String name, int at});

/// One end of a WireGuard connection to the user's network, as kept in the
/// vault. A setup is meant for one device, because the other end knows only
/// one place per key. Two devices may share one, but not at the same time.
///
/// The record's private key and preshared key are sealed with the vault's
/// local key inside the field `sealed`. The usual way, a secret field of its
/// own, would not do: an app from before this record type existed would sync
/// the record like any other and write the key to its database in the clear.
class VpnConfig {
  final String id;
  final String name;

  /// host:port of the other end. The host is often a name, because home
  /// addresses change.
  final String endpoint;

  /// The other end's public key.
  final String serverKey;

  /// This end's public key, which the other end has to know.
  final String publicKey;

  /// This end's address inside the VPN.
  final List<String> addresses;
  final List<String> dns;

  /// Names under these domains are looked up and reached through the VPN.
  final List<String> domains;

  /// What is behind the VPN. Everything else goes the usual way.
  final List<String> networks;
  final int mtu;
  final int keepalive;

  /// Null while the vault is locked.
  final String? privateKey;
  final String? presharedKey;

  final List<VpnUser> users;

  const VpnConfig({
    this.id = '',
    this.name = '',
    this.endpoint = '',
    this.serverKey = '',
    this.publicKey = '',
    this.addresses = const [],
    this.dns = const [],
    this.domains = const [],
    this.networks = const [],
    this.mtu = 0,
    this.keepalive = defaultKeepalive,
    this.privateKey,
    this.presharedKey,
    this.users = const [],
  });

  static const defaultKeepalive = 25;

  /// The usual home network ranges, for a setup that says "everything".
  /// Traffic to the internet at large has no business in this tunnel.
  static const privateRanges = ['10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16'];

  static const _usedBy = 'used_';

  /// Devices other than [device] that use this setup too.
  List<VpnUser> usersBeside(String device) =>
      [for (final u in users) if (u.device != device) u];

  /// What still has to be filled in before it can connect, in the user's
  /// words. Null when nothing is.
  String? get missing {
    if (publicKey.isEmpty) return 'a key for this device';
    if (serverKey.isEmpty) return "the router's public key";
    if (endpoint.isEmpty) return "the router's address";
    if (addresses.isEmpty) return "this device's address in the VPN";
    if (networks.isEmpty) return 'the networks behind it';
    return null;
  }

  List<IpRange> get ranges => networks.map(IpRange.tryParse).nonNulls.toList();

  bool covers(InternetAddress a) => ranges.any((r) => r.contains(a));

  /// A name that only the user's own DNS knows, going by [domains].
  bool coversName(String host) {
    final h = host.toLowerCase().replaceAll(RegExp(r'\.$'), '');
    return domains.any((d) => h == d || h.endsWith('.$d'));
  }

  ({String host, int port})? get endpointParts => splitEndpoint(endpoint);

  // ---- vault record ----

  static VpnConfig fromRecord(Rec r, Vault vault) {
    var secrets = const <String, dynamic>{};
    final sealed = r.str('sealed');
    if (vault.isUnlocked && sealed.isNotEmpty) {
      try {
        secrets = _open((e) => vault.openLocal(_context, e), sealed);
      } on Exception {
        // Shows as a setup without a key, which can be given a new one.
      }
    }
    List<String> texts(String f) =>
        [for (final v in (r.fields[f] as List?) ?? const []) '$v'];
    return VpnConfig(
      id: r.id,
      name: r.str('name'),
      endpoint: r.str('endpoint'),
      serverKey: r.str('server_key'),
      publicKey: r.str('public_key'),
      addresses: texts('addresses'),
      dns: texts('dns'),
      domains: texts('domains'),
      networks: texts('networks'),
      mtu: r.integer('mtu'),
      keepalive: r.integer('keepalive', defaultKeepalive),
      privateKey: secrets['private_key'] as String?,
      presharedKey: secrets['preshared_key'] as String?,
      users: [
        for (final e in r.fields.entries)
          if (e.key.startsWith(_usedBy) && e.value is Map)
            (
              device: e.key.substring(_usedBy.length),
              name: '${(e.value as Map)['name'] ?? ''}',
              at: ((e.value as Map)['at'] as num?)?.toInt() ?? 0
            )
      ]..sort((a, b) => b.at.compareTo(a.at)),
    );
  }

  /// The record's fields, without who uses it. The vault must be unlocked.
  /// [before] is the setup as saved: keys that didn't change aren't sealed
  /// again, since that would look like a change to the other devices.
  Map<String, dynamic> toFields(Vault vault, {VpnConfig? before}) => {
        'name': name,
        'endpoint': endpoint,
        'server_key': serverKey,
        'public_key': publicKey,
        'addresses': addresses,
        'dns': dns,
        'domains': domains,
        'networks': networks,
        'mtu': mtu,
        'keepalive': keepalive,
        if (before == null ||
            before.privateKey != privateKey ||
            before.presharedKey != presharedKey)
          'sealed': _seal((p) => vault.sealLocal(_context, p), {
            'private_key': ?privateKey,
            'preshared_key': ?presharedKey,
          }),
      };

  static String usedField(String device) => '$_usedBy$device';

  // Not the record's id: a setup brought back from a conflict note is a new
  // record.
  static const _context = 'vpn-keys';
  static const _backupContext = 'sshsync/v1/backup-vpn-keys';

  static String _seal(List<int> Function(Uint8List) seal, Map<String, dynamic> v) =>
      base64.encode(seal(utf8.encode(jsonEncode(v))));

  static Map<String, dynamic> _open(
          List<int> Function(Uint8List) open, String sealed) =>
      jsonDecode(utf8.decode(open(base64.decode(sealed)))) as Map<String, dynamic>;

  /// A backup has a key of its own and may be restored into another vault,
  /// so the keys go into it sealed with [fileKey].
  static Map<String, dynamic> forBackup(
          Map<String, dynamic> fields, Vault vault, Uint8List fileKey) =>
      _reseal(
          fields,
          (e) => vault.openLocal(_context, e),
          (p) => sealEnvelope(vault.crypto, fileKey, p, _backupContext));

  static Map<String, dynamic> fromBackup(
          Map<String, dynamic> fields, Vault vault, Uint8List fileKey) =>
      _reseal(
          fields,
          (e) => openEnvelope(vault.crypto, fileKey, e, _backupContext),
          (p) => vault.sealLocal(_context, p));

  static Map<String, dynamic> _reseal(
      Map<String, dynamic> fields,
      Uint8List Function(Uint8List) open,
      Uint8List Function(Uint8List) seal) {
    final sealed = fields['sealed'];
    if (sealed is! String) return fields;
    try {
      return {...fields, 'sealed': _seal(seal, _open(open, sealed))};
    } on Exception {
      return {...fields, 'sealed': null};
    }
  }

  VpnConfig copyWith({
    String? id,
    String? name,
    String? endpoint,
    String? serverKey,
    String? publicKey,
    List<String>? addresses,
    List<String>? dns,
    List<String>? domains,
    List<String>? networks,
    int? mtu,
    int? keepalive,
    String? privateKey,
    String? presharedKey,
    List<VpnUser>? users,
  }) =>
      VpnConfig(
        id: id ?? this.id,
        name: name ?? this.name,
        endpoint: endpoint ?? this.endpoint,
        serverKey: serverKey ?? this.serverKey,
        publicKey: publicKey ?? this.publicKey,
        addresses: addresses ?? this.addresses,
        dns: dns ?? this.dns,
        domains: domains ?? this.domains,
        networks: networks ?? this.networks,
        mtu: mtu ?? this.mtu,
        keepalive: keepalive ?? this.keepalive,
        privateKey: privateKey ?? this.privateKey,
        presharedKey: presharedKey ?? this.presharedKey,
        users: users ?? this.users,
      );

  // ---- WireGuard's own file format ----

  /// Reads a WireGuard configuration, the file or QR code that routers and
  /// VPN servers hand out. One without a private key is fine: that is how
  /// the router's details come back when the key was made here.
  ///
  /// Throws a [FormatException] that can be shown and never repeats what the
  /// text said, since that may be a key.
  static VpnConfig parse(String text) {
    var section = '';
    var peers = 0;
    final own = <String, List<String>>{}, far = <String, List<String>>{};
    for (var line in const LineSplitter().convert(text.replaceAll('\uFEFF', ''))) {
      final hash = line.indexOf('#');
      if (hash >= 0) line = line.substring(0, hash);
      line = line.trim();
      if (line.isEmpty || line.startsWith(';')) continue;
      if (line.startsWith('[')) {
        section = line.toLowerCase();
        if (section == '[peer]') peers++;
        continue;
      }
      final eq = line.indexOf('=');
      if (eq < 0) continue;
      final key = line.substring(0, eq).trim().toLowerCase();
      final value = line.substring(eq + 1).trim();
      final into = section == '[interface]' ? own : section == '[peer]' ? far : null;
      if (value.isNotEmpty) into?.putIfAbsent(key, () => []).add(value);
    }
    if (peers == 0) {
      throw const FormatException('That is not a WireGuard configuration.');
    }
    if (peers > 1) {
      throw const FormatException(
          'That configuration connects to more than one place. Use one with a single [Peer].');
    }
    List<String> items(Map<String, List<String>> m, String k) => [
          for (final v in m[k] ?? const <String>[])
            for (final part in v.split(','))
              if (part.trim().isNotEmpty) part.trim()
        ];
    String? key(Map<String, List<String>> m, String k, String what) {
      final v = m[k]?.last;
      if (v == null) return null;
      if (!isKey(v)) throw FormatException('The $what in it is not valid.');
      return v;
    }

    final serverKey = key(far, 'publickey', 'public key');
    if (serverKey == null) {
      throw const FormatException('The public key of the other end is missing.');
    }
    final endpoint = far['endpoint']?.last ?? '';
    if (endpoint.isNotEmpty && splitEndpoint(endpoint) == null) {
      throw const FormatException('The endpoint in it is not valid.');
    }
    final addresses = items(own, 'address');
    if (addresses.any((a) => IpRange.tryParse(a) == null)) {
      throw const FormatException('The address in it is not valid.');
    }
    final allowed = items(far, 'allowedips').map(IpRange.tryParse).toList();
    if (allowed.contains(null)) {
      throw const FormatException('The allowed addresses in it are not valid.');
    }
    final dns = <String>[], domains = <String>[];
    for (final d in items(own, 'dns')) {
      if (InternetAddress.tryParse(d) != null) {
        dns.add(d);
      } else if (isDomain(d)) {
        domains.add(d.toLowerCase());
      }
    }
    return VpnConfig(
      endpoint: endpoint,
      serverKey: serverKey,
      addresses: addresses,
      dns: dns,
      domains: domains,
      networks: {
        for (final r in allowed.nonNulls)
          if (!r.isEverything) '$r',
        if (allowed.any((r) => r!.isEverything)) ...privateRanges,
      }.toList(),
      mtu: _within(own['mtu']?.last, 576, 1500) ?? 0,
      keepalive: _within(far['persistentkeepalive']?.last, 0, 65535) ?? defaultKeepalive,
      privateKey: key(own, 'privatekey', 'private key'),
      presharedKey: key(far, 'presharedkey', 'preshared key'),
    );
  }

  static int? _within(String? v, int min, int max) {
    final n = int.tryParse(v ?? '');
    return n == null || n < min || n > max ? null : n;
  }

  /// A WireGuard key: 32 bytes in base64.
  static bool isKey(String v) {
    try {
      return base64.decode(v.trim()).length == 32;
    } on FormatException {
      return false;
    }
  }

  static bool isDomain(String v) => RegExp(
          r'^(?=.{1,253}$)[a-z0-9_]([a-z0-9_-]{0,62})?(\.[a-z0-9_]([a-z0-9_-]{0,62})?)*$',
          caseSensitive: false)
      .hasMatch(v);

  /// host:port, or [address]:port for IPv6.
  static ({String host, int port})? splitEndpoint(String v) {
    final m = RegExp(r'^(?:\[([0-9a-fA-F:.]+)\]|([^\s:\[\]]+)):(\d{1,5})$').firstMatch(v.trim());
    if (m == null) return null;
    final port = int.parse(m[3]!), host = m[1] ?? m[2]!;
    if (port < 1 || port > 65535) return null;
    if (m[1] != null
        ? InternetAddress.tryParse(host)?.type != InternetAddressType.IPv6
        : InternetAddress.tryParse(host) == null && !isDomain(host)) {
      return null;
    }
    return (host: host, port: port);
  }
}

extension VpnRecords on Store {
  /// Every saved VPN setup, by name.
  List<VpnConfig> get vpns => [
        for (final r in list(RecordType.vpn)) VpnConfig.fromRecord(r, vault)
      ]..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));

  VpnConfig? vpn(String? id) {
    final r = get(id);
    return r == null || r.type != RecordType.vpn ? null : VpnConfig.fromRecord(r, vault);
  }

  /// Saves a new or changed setup and returns its id.
  String saveVpn(VpnConfig c) {
    final before = c.id.isEmpty ? null : vpn(c.id);
    return put(RecordType.vpn, c.toFields(vault, before: before),
        id: before == null ? null : c.id);
  }
}
