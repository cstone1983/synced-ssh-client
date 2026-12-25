/// The functions of go/main.go. Text they return is freed with [homevpnFree].
@DefaultAsset('package:homevpn/src/bindings.dart')
library;

import 'dart:ffi';

@Native<Pointer<Char> Function(Pointer<Char>)>(symbol: 'homevpn_start')
external Pointer<Char> homevpnStart(Pointer<Char> config);

@Native<Pointer<Char> Function(LongLong)>(symbol: 'homevpn_status')
external Pointer<Char> homevpnStatus(int id);

@Native<Pointer<Char> Function(LongLong, Pointer<Char>)>(symbol: 'homevpn_result')
external Pointer<Char> homevpnResult(int id, Pointer<Char> ticket);

@Native<Pointer<Char> Function(LongLong, Pointer<Char>)>(symbol: 'homevpn_endpoint')
external Pointer<Char> homevpnEndpoint(int id, Pointer<Char> endpoint);

@Native<Void Function(LongLong, Int, Int)>(symbol: 'homevpn_shared')
external void homevpnShared(int id, int shared, int keepalive);

@Native<Void Function(LongLong)>(symbol: 'homevpn_stop')
external void homevpnStop(int id);

@Native<Pointer<Char> Function(Pointer<Char>)>(symbol: 'homevpn_keys')
external Pointer<Char> homevpnKeys(Pointer<Char> private);

@Native<Void Function(Pointer<Char>)>(symbol: 'homevpn_free')
external void homevpnFree(Pointer<Char> p);
