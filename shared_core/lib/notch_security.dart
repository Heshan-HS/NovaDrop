import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:pointycastle/export.dart';

import 'notch_protocol.dart';

/// How a phone and a PC trust each other.
///
/// 1. The PC makes a new random key for each QR code. The phone reads it with its
///    camera, so the key never travels over the network.
/// 2. Before every request the caller says hello with a fresh number. The other side
///    answers with its own fresh number and a proof that it has the same key.
/// 3. The caller signs its request with both numbers. A signature works once.
/// 4. Notifications, codes, calls, clipboard text and replies are also encrypted.
///
/// File contents are not encrypted. NovaCrypto.kt holds the same rules for Android's
/// native side. The fixed values in windows_notch/test/notch_security_test.dart suit both.
const int notchProtocolVersion = 2;

final Random _random = Random.secure();
final RegExp _keyShape = RegExp(r'^[A-Za-z0-9_-]{43}$');
final RegExp _idShape = RegExp(r'^[A-Za-z0-9_.-]{1,80}$');
final RegExp _nonceShape = RegExp(r'^[A-Za-z0-9_-]{22}$');

String _randomText(int bytes) => base64Url
    .encode(List<int>.generate(bytes, (_) => _random.nextInt(256)))
    .replaceAll('=', '');

String newPairKey() => _randomText(32);
String newNonce() => _randomText(16);
String newTransferId() => _randomText(16);
bool isPairKey(Object? v) => v is String && _keyShape.hasMatch(v);
bool isDeviceId(Object? v) => v is String && _idShape.hasMatch(v);
bool isNonce(Object? v) => v is String && _nonceShape.hasMatch(v);

Uint8List _mac(String key, List<String> parts) {
  final h = HMac(SHA256Digest(), 64)
    ..init(KeyParameter(base64Url.decode(base64Url.normalize(key))));
  return h.process(Uint8List.fromList(utf8.encode(parts.join('\n'))));
}

/// Compares without telling, through timing, how much was right.
bool sameText(String a, String b) {
  if (a.length != b.length) return false;
  var diff = 0;
  for (var i = 0; i < a.length; i++) {
    diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
  }
  return diff == 0;
}

/// One hello between two paired devices. It is used for one request or one socket.
class NotchSession {
  final String key;
  final String clientNonce;
  final String serverNonce;
  NotchSession(this.key, this.clientNonce, this.serverNonce);

  String proof(String serverId, String clientId) => base64Url
      .encode(_mac(key, ['nova2', 'server', clientNonce, serverNonce, serverId, clientId]));

  /// [extra] holds every header the other side will act on, so none can be changed.
  String sign(String method, String path, String clientId, List<String> extra) =>
      base64Url.encode(_mac(key,
          ['nova2', 'client', clientNonce, serverNonce, method, path, clientId, ...extra]));

  GCMBlockCipher _cipher(bool encrypt, String direction, int counter) {
    final iv = Uint8List(12);
    ByteData.view(iv.buffer).setUint32(8, counter);
    return GCMBlockCipher(AESEngine())
      ..init(
        encrypt,
        AEADParameters(
          KeyParameter(_mac(key, ['nova2', 'seal', direction, clientNonce, serverNonce])),
          128,
          iv,
          Uint8List(0),
        ),
      );
  }

  /// [counter] must never repeat in one direction of one session.
  String seal(String direction, int counter, String text) => base64Encode(
      _cipher(true, direction, counter).process(Uint8List.fromList(utf8.encode(text))));

  /// Throws when the text was changed, came twice or was made with another key.
  String open(String direction, int counter, String sealed) =>
      utf8.decode(_cipher(false, direction, counter).process(base64Decode(sealed)));
}

const String toServer = 'c2s';
const String toClient = 's2c';

/// An encrypted WebSocket conversation. Messages must arrive in order, each one once.
class NotchChannel {
  final NotchSession session;
  final bool isServer;
  int _sent = 0;
  int _got = 0;
  NotchChannel(this.session, {required this.isServer});

  String wrap(Map<String, dynamic> message) =>
      session.seal(isServer ? toClient : toServer, _sent++, jsonEncode(message));

  Map<String, dynamic> unwrap(Object? raw) => jsonDecode(
          session.open(isServer ? toServer : toClient, _got++, raw as String))
      as Map<String, dynamic>;
}

/// The answering side. It remembers each hello for a short time and lets it be used once.
class NotchGate {
  final String Function() selfId;

  /// The keys that [peerId] may use: none when it is not paired.
  final Iterable<String> Function(String peerId) keysFor;
  final Duration life;
  final Map<String, ({String from, String cn, DateTime until})> _waiting = {};

  NotchGate({
    required this.selfId,
    required this.keysFor,
    this.life = const Duration(seconds: 30),
  });

  Map<String, dynamic>? hello(String? from, String? clientNonce) {
    if (!isDeviceId(from) || !isNonce(clientNonce)) return null;
    final keys = keysFor(from!).toList();
    if (keys.isEmpty) return null;
    final now = DateTime.now();
    _waiting.removeWhere((_, w) => w.until.isBefore(now));
    while (_waiting.length >= 1000) {
      _waiting.remove(_waiting.keys.first);
    }
    final sn = newNonce();
    _waiting[sn] = (from: from, cn: clientNonce!, until: now.add(life));
    return {
      'v': notchProtocolVersion,
      'id': selfId(),
      'sn': sn,
      'proofs': [for (final k in keys) NotchSession(k, clientNonce, sn).proof(selfId(), from)],
    };
  }

  /// Returns the session when the request was signed by [from], and never twice.
  NotchSession? check(String method, String path,
      {required String? from,
      required String? serverNonce,
      required String? signature,
      List<String> extra = const []}) {
    if (from == null || serverNonce == null || signature == null) return null;
    final w = _waiting.remove(serverNonce);
    if (w == null || w.from != from || w.until.isBefore(DateTime.now())) return null;
    for (final k in keysFor(from)) {
      final s = NotchSession(k, w.cn, serverNonce);
      if (sameText(s.sign(method, path, from, extra), signature)) return s;
    }
    return null;
  }

  NotchSession? checkRequest(HttpRequest req, {List<String> signed = const []}) => check(
        req.method,
        req.uri.toString(),
        from: req.headers.value(NotchHeaders.deviceId),
        serverNonce: req.headers.value(NotchHeaders.nonce),
        signature: req.headers.value(NotchHeaders.signature),
        extra: [for (final h in signed) req.headers.value(h) ?? ''],
      );
}

/// Reads a short answer and refuses one that does not end.
Future<String> readShort(Stream<List<int>> body, {int limit = 1 << 20}) async {
  final out = BytesBuilder(copy: false);
  await for (final part in body) {
    out.add(part);
    if (out.length > limit) throw const FormatException('Message is too long');
  }
  return utf8.decode(out.takeBytes());
}

/// Says hello to a paired device. Null means it could not prove that it is [peerId].
Future<NotchSession?> sayHello(
  HttpClient client, {
  required String host,
  required int port,
  required String selfId,
  required String peerId,
  required Iterable<String> keys,
  Duration timeout = const Duration(milliseconds: 1500),
}) async {
  try {
    final cn = newNonce();
    Future<NotchSession?> ask() async {
      final req = await client.getUrl(Uri(
          scheme: 'http',
          host: host,
          port: port,
          path: '/hello',
          queryParameters: {'from': selfId, 'cn': cn}));
      req.followRedirects = false;
      final res = await req.close();
      final body = await readShort(res, limit: 8192);
      if (res.statusCode != 200) return null;
      final json = jsonDecode(body) as Map<String, dynamic>;
      final sn = json['sn'], proofs = json['proofs'];
      if (json['id'] != peerId || !isNonce(sn) || proofs is! List) return null;
      for (final k in keys) {
        final s = NotchSession(k, cn, sn as String);
        final mine = s.proof(peerId, selfId);
        if (proofs.any((p) => p is String && sameText(p, mine))) return s;
      }
      return null;
    }

    return await ask().timeout(timeout);
  } catch (_) {
    return null;
  }
}

/// Signs a request. Set the headers named in [signed] before calling this.
void signRequest(HttpClientRequest req, NotchSession s, String selfId,
    {List<String> signed = const []}) {
  final path = req.uri.hasQuery ? '${req.uri.path}?${req.uri.query}' : req.uri.path;
  req.followRedirects = false;
  req.headers.set(NotchHeaders.deviceId, selfId);
  req.headers.set(NotchHeaders.nonce, s.serverNonce);
  req.headers.set(
      NotchHeaders.signature,
      s.sign(req.method, path, selfId,
          [for (final h in signed) req.headers.value(h) ?? '']));
}

/// The headers a file transfer depends on. Both sides sign them in this order.
const List<String> uploadSigned = [
  NotchHeaders.fileName,
  NotchHeaders.fileSize,
  NotchHeaders.transferId,
  NotchHeaders.deviceName,
];
