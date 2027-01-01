import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:notch_shared/notch_protocol.dart';
import 'package:notch_shared/notch_security.dart';

// Made with Python's hmac and cryptography packages, not with this code.
const _key = 'AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8';
const _cn = 'ZGVmZ2hpamtsbW5vcHFycw';
const _sn = 'yMnKy8zNzs_Q0dLT1NXW1w';

void main() {
  final fixed = NotchSession(_key, _cn, _sn);

  test('matches values made by another program', () {
    expect(fixed.proof('phone-1', 'pc-1'), 'r2RKnRpY--1mn4TcfSe9IgFdoZFGBPEe9UvJVtTYq_g=');
    expect(fixed.sign('GET', '/events?since=7', 'pc-1', const []),
        'oBdXrFLwsdPr6xzP56u-wnGTYMTg7GKaiUIka6j_KOc=');
    expect(fixed.sign('POST', '/upload', 'pc-1', const ['a%20b.jpg', '12', 'id1', 'PC']),
        'w2k811zZvzEQ5u-VtNu9Wj2WBGF8XknmtE1VkMpWlqw=');
    const sealed = 'LI2dri4go0HBEVyHfJfdHK196WXBJlgHrX2EpP9oqWmo8jGq6+XPhoAe';
    expect(fixed.seal(toClient, 3, 'OTP 482913 සිංහල'), sealed);
    expect(fixed.open(toClient, 3, sealed), 'OTP 482913 සිංහල');
  });

  test('keys are new every time and have the right shape', () {
    final keys = {for (var i = 0; i < 200; i++) newPairKey()};
    expect(keys.length, 200);
    expect(keys.every(isPairKey), isTrue);
    expect(isPairKey('notchdrop-private-lan-2026'), isFalse);
  });

  group('gate', () {
    final key = newPairKey();
    NotchGate gate({Duration life = const Duration(seconds: 30)}) => NotchGate(
        selfId: () => 'pc', keysFor: (id) => id == 'phone' ? [key] : const [], life: life);

    test('a signed request passes once and never again', () {
      final g = gate(), cn = newNonce();
      final sn = g.hello('phone', cn)!['sn'] as String;
      final sig = NotchSession(key, cn, sn).sign('POST', '/event', 'phone', const []);
      bool go() =>
          g.check('POST', '/event', from: 'phone', serverNonce: sn, signature: sig) != null;
      expect(go(), isTrue);
      expect(go(), isFalse);
    });

    test('a changed path, file name, sender or key is refused', () {
      void refused(String path, List<String> extra, String from, String signingKey) {
        final g = gate(), cn = newNonce();
        final sn = g.hello('phone', cn)!['sn'] as String;
        final sig = NotchSession(signingKey, cn, sn).sign('POST', '/upload', 'phone', const ['a.jpg']);
        expect(
            g.check('POST', path, from: from, serverNonce: sn, signature: sig, extra: extra), isNull);
      }

      refused('/pair', const ['a.jpg'], 'phone', key);
      refused('/upload', const ['evil.exe'], 'phone', key);
      refused('/upload', const ['a.jpg'], 'other', key);
      refused('/upload', const ['a.jpg'], 'phone', newPairKey());
    });

    test('strangers and late requests are refused', () async {
      expect(gate().hello('stranger', newNonce()), isNull);
      expect(gate().hello('phone', 'short'), isNull);
      final g = gate(life: const Duration(milliseconds: 20)), cn = newNonce();
      final sn = g.hello('phone', cn)!['sn'] as String;
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(
          g.check('GET', '/x',
              from: 'phone',
              serverNonce: sn,
              signature: NotchSession(key, cn, sn).sign('GET', '/x', 'phone', const [])),
          isNull);
    });
  });

  test('a channel refuses repeated, changed and reflected messages', () {
    (NotchChannel, NotchChannel) pair() =>
        (NotchChannel(fixed, isServer: false), NotchChannel(fixed, isServer: true));
    final (a, b) = pair();
    final one = a.wrap({'n': 1}), two = a.wrap({'n': 2});
    expect(b.unwrap(one), {'n': 1});
    expect(b.unwrap(two), {'n': 2});
    expect(() => b.unwrap(two), throwsA(anything));
    final (c, d) = pair();
    final m = c.wrap({'n': 1});
    final bytes = base64Decode(m);
    bytes[0] ^= 1;
    expect(() => d.unwrap(base64Encode(bytes)), throwsA(anything));
    final (e, _) = pair();
    expect(() => e.unwrap(m), throwsA(anything));
  });

  test('the caller notices a device that only pretends to be the phone', () async {
    final key = newPairKey();
    final server = await HttpServer.bind('127.0.0.1', 0);
    server.listen((r) {
      r.response.write(jsonEncode({
        'v': 2,
        'id': 'phone',
        'sn': newNonce(),
        'proofs': [NotchSession(newPairKey(), newNonce(), newNonce()).proof('phone', 'pc')],
      }));
      r.response.close();
    });
    final client = HttpClient();
    expect(
        await sayHello(client,
            host: '127.0.0.1', port: server.port, selfId: 'pc', peerId: 'phone', keys: [key]),
        isNull);
    client.close();
    await server.close(force: true);
  });

  test('no shared key is left in the protocol', () {
    expect(NotchPorts.androidServer, 48900);
    expect(File('../shared_core/lib/notch_protocol.dart').readAsStringSync(), isNot(contains('lanKey')));
  });
}
