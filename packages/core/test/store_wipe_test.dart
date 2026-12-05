import 'dart:convert';
import 'dart:io';

import 'package:sshsync_core/sshsync_core.dart';
import 'package:test/test.dart';

void main() {
  test('wipe leaves no trace of deleted records in the database files', () async {
    final c = await SodiumCrypto.load();
    final v = Vault(c);
    await v.create('p', params: KdfParams.fast);
    final dir = Directory.systemTemp.createTempSync('sshsync_wipe_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final path = '${dir.path}/sshsync.db';
    final store = Store.open(path, v);
    const marker = 'very-distinctive-hostname.example';
    for (var i = 0; i < 200; i++) {
      store.put(RecordType.host, {'nickname': 'h$i', 'hostname': '$i.$marker'});
    }

    bool found() => dir.listSync().whereType<File>().any((f) {
          final bytes = f.readAsBytesSync();
          return latin1.decode(bytes, allowInvalid: true).contains(marker);
        });
    expect(found(), isTrue);

    store.wipe();
    expect(store.list(RecordType.host), isEmpty);
    expect(found(), isFalse);
    store.db.close();
  });
}
