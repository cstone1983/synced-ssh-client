import 'dart:io';

/// A host on the sync server's waiting list: a name, an address, a username
/// and perhaps the name of a saved login, that someone with access to the server put there. It is not part
/// of the vault and not encrypted, so nothing in it is trusted: it is only
/// ever shown, and saved when the user says so.
class SuggestedHost {
  final String id, name, hostname, username;

  /// What the user calls the saved login to go with it; empty if none was
  /// given. Only a name: which login that is, if any, is found on this device
  /// and never told to the server.
  final String login;
  final int port, createdAt;
  const SuggestedHost(
      {required this.id,
      required this.name,
      required this.hostname,
      required this.port,
      required this.username,
      this.login = '',
      required this.createdAt});

  /// The most the app shows, whatever the server sends.
  static const maxShown = 50;

  static final _id = RegExp(r'^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$');
  static final _host =
      RegExp(r'^[A-Za-z0-9]([A-Za-z0-9._-]{0,251}[A-Za-z0-9])?$');
  static final _user = RegExp(r'^[A-Za-z0-9_][A-Za-z0-9._+$\\-]{0,63}$');

  /// Control characters, and invisible or direction-changing ones that could
  /// make a name read as something else.
  static final _hidden = RegExp(
      r'[\p{Cc}\p{Cf}\p{Co}\p{Cs}\u2028\u2029]',
      unicode: true);

  /// Null for anything that isn't exactly a plain host: the server checks
  /// the same things, so what fails here did not come from a sound one.
  static SuggestedHost? tryParse(Object? json) {
    if (json is! Map) return null;
    final id = json['id'], name = json['name'], hostname = json['hostname'];
    final port = json['port'], username = json['username'] ?? '';
    final login = json['login'] ?? '', createdAt = json['created_at'];
    if (id is! String || !_id.hasMatch(id)) return null;
    if (name is! String ||
        name.trim().isEmpty ||
        name.length > 128 ||
        _hidden.hasMatch(name)) {
      return null;
    }
    if (hostname is! String ||
        !(_host.hasMatch(hostname) || _isIpv6(hostname))) {
      return null;
    }
    if (port is! int || port < 1 || port > 65535) return null;
    if (username is! String ||
        (username.isNotEmpty && !_user.hasMatch(username))) {
      return null;
    }
    if (login is! String || login.length > 128 || _hidden.hasMatch(login)) {
      return null;
    }
    return SuggestedHost(
        id: id,
        name: name.trim(),
        hostname: hostname,
        port: port,
        username: username,
        login: login.trim(),
        createdAt: createdAt is int ? createdAt : 0);
  }

  static bool _isIpv6(String s) =>
      s.contains(':') &&
      !s.contains('%') &&
      InternetAddress.tryParse(s)?.type == InternetAddressType.IPv6;

  String get address => addressAs(username);

  /// Everything a connection signing in as [user] would use, the port always
  /// included.
  String addressAs(String user) => '${user.isEmpty ? '' : '$user@'}'
      '${hostname.contains(':') ? '[$hostname]' : hostname}:$port';

  @override
  String toString() => 'SuggestedHost($name, $address)';
}
