import 'dart:convert';
import 'dart:io';

import 'package:sshsync_core/sshsync_core.dart';
import 'package:test/test.dart';

// Made-up keys: 32 bytes of one letter.
String key(String letter) => base64.encode(utf8.encode(letter * 32));

void main() {
  late SodiumCrypto crypto;
  setUpAll(() async => crypto = await SodiumCrypto.load());

  Future<Store> newStore() async {
    final v = Vault(crypto);
    await v.create('p', params: KdfParams.fast);
    return Store.memory(v);
  }

  VpnConfig sample() => VpnConfig(
      name: 'Home',
      endpoint: 'home.example.com:51820',
      serverKey: key('s'),
      publicKey: key('u'),
      privateKey: key('p'),
      presharedKey: key('q'),
      addresses: const ['192.0.2.2/32'],
      dns: const ['192.0.2.1'],
      domains: const ['lan.example.com'],
      networks: const ['198.51.100.0/24']);

  test('ranges', () {
    bool within(String r, String a) => IpRange.tryParse(r)!.contains(InternetAddress(a));
    expect(within('10.0.0.0/8', '10.255.1.2'), isTrue);
    expect(within('10.0.0.0/8', '11.0.0.1'), isFalse);
    expect(within('10.20.30.0/23', '10.20.31.200'), isTrue);
    expect(within('10.20.30.0/23', '10.20.32.1'), isFalse);
    expect(within('192.0.2.7', '192.0.2.7'), isTrue);
    expect(within('192.0.2.7', '192.0.2.6'), isFalse);
    expect(within('fd00::/8', 'fd12::1'), isTrue);
    expect(within('0.0.0.0/0', '::1'), isFalse);
    for (final bad in ['', 'x', '1.2.3.4/33', '1.2.3.4/-1', '1.2.3.4/8/8', '1.2.3/8']) {
      expect(IpRange.tryParse(bad), isNull, reason: bad);
    }
  });

  test('endpoints', () {
    expect(VpnConfig.splitEndpoint('home.example.com:51820'), (host: 'home.example.com', port: 51820));
    expect(VpnConfig.splitEndpoint(' 192.0.2.1:1 '), (host: '192.0.2.1', port: 1));
    expect(VpnConfig.splitEndpoint('[2001:db8::1]:51820'), (host: '2001:db8::1', port: 51820));
    for (final bad in ['', 'home', 'home:', ':1', 'home:0', 'home:70000', '2001:db8::1:51820', 'a b:1', '[home]:1', 'http://x:1']) {
      expect(VpnConfig.splitEndpoint(bad), isNull, reason: bad);
    }
  });

  group('reading a WireGuard configuration', () {
    test('as a router writes it', () {
      final c = VpnConfig.parse('''
\uFEFF[Interface]
# Phone
PrivateKey = ${key('p')}
Address = 192.0.2.2/32, 2001:db8::2/128
DNS = 192.0.2.1, lan.Example.com
MTU = 1380
PostUp = rm -rf /

[Peer]
publickey=${key('s')}
PresharedKey = ${key('q')}
AllowedIPs = 192.0.2.0/24, 198.51.100.0/24
Endpoint = home.example.com:51820 # home
PersistentKeepalive = 15
''');
      expect(c.privateKey, key('p'));
      expect(c.presharedKey, key('q'));
      expect(c.serverKey, key('s'));
      expect(c.addresses, ['192.0.2.2/32', '2001:db8::2/128']);
      expect(c.dns, ['192.0.2.1']);
      expect(c.domains, ['lan.example.com']);
      expect(c.networks, ['192.0.2.0/24', '198.51.100.0/24']);
      expect(c.endpoint, 'home.example.com:51820');
      expect((c.mtu, c.keepalive), (1380, 15));
    });

    test('"everything" becomes the usual home ranges', () {
      final c = VpnConfig.parse('[Peer]\nPublicKey=${key('s')}\nAllowedIPs = 0.0.0.0/0, ::/0, 203.0.113.0/24');
      expect(c.networks, ['203.0.113.0/24', ...VpnConfig.privateRanges]);
      expect(c.covers(InternetAddress('1.1.1.1')), isFalse);
    });

    test('without a private key: the answer to a key made here', () {
      final c = VpnConfig.parse('[Interface]\nAddress=192.0.2.2\n[Peer]\nPublicKey=${key('s')}');
      expect(c.privateKey, isNull);
      expect(c.keepalive, VpnConfig.defaultKeepalive);
    });

    test('what is wrong is said without repeating it', () {
      final secret = key('p');
      for (final bad in [
        'hello',
        '[Interface]\nPrivateKey=$secret',
        '[Peer]\nAllowedIPs=0.0.0.0/0',
        '[Interface]\nPrivateKey=${secret}x\n[Peer]\nPublicKey=${key('s')}',
        '[Peer]\nPublicKey=${key('s')}\nEndpoint=nowhere',
        '[Peer]\nPublicKey=${key('s')}\nAllowedIPs=$secret',
        '[Interface]\nAddress=$secret\n[Peer]\nPublicKey=${key('s')}',
        '[Peer]\nPublicKey=${key('s')}\n[Peer]\nPublicKey=${key('t')}',
      ]) {
        expect(() => VpnConfig.parse(bad),
            throwsA(isA<FormatException>().having((e) => '$e', 'text', isNot(contains(secret.substring(0, 12))))),
            reason: bad);
      }
    });
  });

  group('in the vault', () {
    test('comes back as saved, and its keys only while unlocked', () async {
      final s = await newStore();
      final id = s.saveVpn(sample());
      final c = s.vpn(id)!;
      expect(c.toFields(s.vault, before: c), sample().toFields(s.vault, before: sample()));
      expect((c.privateKey, c.presharedKey), (key('p'), key('q')));
      s.vault.lock();
      expect(s.vpn(id)!.privateKey, isNull);
      expect(s.vpn(id)!.name, 'Home');
    });

    test('no key is on disk in the clear, nor in what an older app would store', () async {
      final s = await newStore();
      final id = s.saveVpn(sample());
      final row = '${s.db.select('SELECT * FROM records').single.values}';
      // An app without this record type writes every synced field as it is.
      final synced = s.syncRow(id)!.state.encode();
      for (final secret in [key('p'), key('q')]) {
        expect(row, isNot(contains(secret)));
        expect(synced, isNot(contains(secret)));
      }
    });

    test('an edit that leaves the keys alone does not seal them again', () async {
      final s = await newStore();
      final id = s.saveVpn(sample());
      final before = s.syncRow(id)!.state;
      s.saveVpn(s.vpn(id)!.copyWith(name: 'Other'));
      final after = s.syncRow(id)!.state;
      expect(after.clocks['sealed'], before.clocks['sealed']);
      expect(after.clocks['name'], isNot(before.clocks['name']));
      expect(s.vpn(id)!.privateKey, key('p'));
      s.saveVpn(s.vpn(id)!.copyWith(privateKey: key('n')));
      expect(s.vpn(id)!.privateKey, key('n'));
    });

    test('an app that rewrites the record without knowing it keeps the key', () async {
      final a = await newStore();
      final id = a.saveVpn(sample());
      final synced = a.syncRow(id)!.state;
      // What an older app has in its table, sent back after it was merged.
      final old = RecState.decode(id, synced.encode());
      a.mergeRemote(old, serverSeq: 7);
      expect(a.vpn(id)!.privateKey, key('p'));
      expect(a.conflicts, isEmpty);
    });

    test('a setup restored under a new id still opens', () async {
      final s = await newStore();
      final id = s.saveVpn(sample());
      final copy = s.put(RecordType.vpn, s.get(id)!.fields);
      expect(s.vpn(copy)!.privateKey, key('p'));
    });

    test('backups bring the keys into another vault', () async {
      final a = await newStore(), b = await newStore();
      final id = a.saveVpn(sample());
      final host = a.put(RecordType.host, {'nickname': 'x'});
      final file = await Backup.export(a, 'backup', params: KdfParams.fast);
      expect(await Backup.import(b, file, 'backup'), 2);
      expect((b.vpn(id)!.privateKey, b.vpn(id)!.presharedKey), (key('p'), key('q')));
      expect(b.get(host)!.str('nickname'), 'x');
      // Back into the first one: nothing changed, so nothing conflicts.
      await Backup.import(a, file, 'backup');
      expect(a.vpn(id)!.privateKey, key('p'));
      expect(a.list(RecordType.conflict), isEmpty);
    });

    test('says what is missing', () {
      expect(sample().missing, isNull);
      expect(const VpnConfig().missing, isNotNull);
      expect(VpnConfig(publicKey: key('u')).missing, "the router's public key");
      expect(VpnConfig(publicKey: key('u'), serverKey: key('s'), endpoint: 'a.b:1').missing, "this device's address in the VPN");
    });

    test('names at home', () {
      final c = sample();
      for (final yes in ['lan.example.com', 'nas.LAN.example.com', 'nas.lan.example.com.']) {
        expect(c.coversName(yes), isTrue, reason: yes);
      }
      for (final no in ['example.com', 'evil-lan.example.com', 'lan.example.com.evil.test']) {
        expect(c.coversName(no), isFalse, reason: no);
      }
    });
  });
}

extension on Store {
  List<Rec> get conflicts => list(RecordType.conflict);
}
