import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:notch_shared/notch_protocol.dart';
import 'package:notch_shared/notch_security.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import 'win32_notch_helper.dart';

enum PhoneAlertType { notification, call, battery, clipboard }

class PhoneAlert {
  final PhoneAlertType type;
  final String deviceId;
  final String deviceName;
  final String title;
  final String body;
  final String? appName;
  final String? notifId;
  final bool canReply;
  final String? otpCode;
  final DateTime timestamp;

  PhoneAlert({
    required this.type,
    required this.deviceId,
    required this.deviceName,
    required this.title,
    required this.body,
    this.appName,
    this.notifId,
    this.canReply = false,
    this.otpCode,
    DateTime? timestamp,
  }) : timestamp = timestamp ?? DateTime.now();
}

/// Manages offline Hotspot/LAN discovery, pairing, high-speed file streaming,
/// multi-phone WebSockets, live notifications/calls/OTP, and reverse-pull.
class PcTransferService extends ChangeNotifier {
  static const _prefDeviceId = 'notch_pc_device_id';
  static const _prefLocalSecret = 'notch_pc_local_secret';
  static const _prefPairedDevices = 'notch_pc_paired_devices';
  static const _prefSaveDir = 'notch_pc_save_dir';

  final bool isFollower;
  PcTransferService({this.isFollower = false});

  void Function(Map<String, dynamic> data)? onRemoteMediaSync;
  void Function(Map<String, dynamic> data)? onRemoteSpectrumSync;
  Future<void> Function(Map<String, dynamic> action)? onMasterMediaAction;
  Map<String, dynamic>? Function()? buildMediaSyncPayload;

  late String deviceId;
  late String deviceName;
  late String saveDirectory;

  /// The key in the QR code on screen. It works for one phone and for ten minutes.
  ({String key, DateTime until})? _offer;

  /// Lets the notches on the other monitors talk to this one, and nobody else.
  String _localSecret = '';
  late final NotchGate _gate = NotchGate(selfId: () => deviceId, keysFor: _keysFor);

  final List<PairedDevice> pairedDevices = [];
  final Map<String, String> onlineDeviceIps = {}; // deviceId -> ip
  String? activeTargetDeviceId;

  TransferState? currentTransfer;
  PhoneAlert? activeAlert;
  HttpServer? _httpServer;
  RawDatagramSocket? _udpSocket;
  final Map<String, WebSocket> _phoneSockets = {};
  final Map<String, String> _phoneSocketIps = {};
  final List<WebSocket> _uiSyncSockets = [];
  bool _followerStopped = false;
  final Map<String, ({int level, bool charging})> deviceBatteries = {};
  final Set<String> _recentEventKeys = {};
  final Map<String, int> _lastEventSeq = {};

  Timer? _discoveryTimer;
  Timer? _eventPollTimer;
  Timer? _clearTransferTimer;
  Timer? _clearAlertTimer;
  int _probeCycle = 0;
  bool _initialized = false;

  bool get isAnyPhoneOnline => onlineDeviceIps.isNotEmpty;

  PairedDevice? get activeTarget {
    if (pairedDevices.isEmpty) return null;
    // If explicitly selected device is currently online, use it
    if (activeTargetDeviceId != null &&
        onlineDeviceIps.containsKey(activeTargetDeviceId)) {
      for (final d in pairedDevices) {
        if (d.deviceId == activeTargetDeviceId) return d;
      }
    }
    // Otherwise ALWAYS prefer whichever phone is currently online
    for (final d in pairedDevices) {
      if (onlineDeviceIps.containsKey(d.deviceId)) return d;
    }
    if (activeTargetDeviceId != null) {
      for (final d in pairedDevices) {
        if (d.deviceId == activeTargetDeviceId) return d;
      }
    }
    return pairedDevices.first;
  }

  Future<void> init() async {
    if (_initialized) return;
    _initialized = true;

    final prefs = await SharedPreferences.getInstance();
    deviceId = prefs.getString(_prefDeviceId) ?? const Uuid().v4();
    deviceName = Platform.localHostname;
    // Only the main notch writes settings. A second writer would put old values back.
    if (!isFollower) {
      await prefs.setString(_prefDeviceId, deviceId);
      _localSecret = newPairKey();
      await prefs.setString(_prefLocalSecret, _localSecret);
      await prefs.remove('notch_pc_pair_token');
    }

    final downloads = await getDownloadsDirectory();
    final defaultSave = p.join(
      downloads?.path ?? p.join(Platform.environment['USERPROFILE'] ?? 'C:\\', 'Downloads'),
      'Nova Drop',
    );
    saveDirectory = prefs.getString(_prefSaveDir) ?? defaultSave;
    await Directory(saveDirectory).create(recursive: true);

    final rawDevices = prefs.getString(_prefPairedDevices);
    if (rawDevices != null) {
      try {
        final list = jsonDecode(rawDevices) as List<dynamic>;
        for (final item in list) {
          final d = PairedDevice.fromJson(item as Map<String, dynamic>);
          // Older versions gave every phone the same public key. Those must pair again.
          if (isPairKey(d.pairToken)) pairedDevices.add(d);
        }
      } catch (_) {}
    }

    if (isFollower) {
      _connectFollowerSync();
      notifyListeners();
      return;
    }

    await _startHttpServer();
    await _startUdpDiscovery();
    _startDiscoveryLoop();
    notifyListeners();
  }

  @override
  void notifyListeners() {
    super.notifyListeners();
    if (!isFollower) {
      _broadcastUiSync();
    }
  }

  Map<String, dynamic> _buildSyncSnapshot() => {
        'type': 'state',
        'onlineDeviceIps': onlineDeviceIps,
        'activeTargetDeviceId': activeTargetDeviceId,
        'saveDirectory': saveDirectory,
        'pairedDevices': pairedDevices.map((d) => {...d.toJson(), 'pairToken': ''}).toList(),
        'activeAlert': activeAlert == null
            ? null
            : {
                'type': activeAlert!.type.name,
                'deviceId': activeAlert!.deviceId,
                'deviceName': activeAlert!.deviceName,
                'appName': activeAlert!.appName,
                'title': activeAlert!.title,
                'body': activeAlert!.body,
                'notifId': activeAlert!.notifId,
                'canReply': activeAlert!.canReply,
                'otpCode': activeAlert!.otpCode,
              },
        'currentTransfer': currentTransfer == null
            ? null
            : {
                'id': currentTransfer!.id,
                'fileName': currentTransfer!.fileName,
                'totalBytes': currentTransfer!.totalBytes,
                'transferredBytes': currentTransfer!.transferredBytes,
                'speedBytesPerSec': currentTransfer!.speedBytesPerSec,
                'direction': currentTransfer!.direction.name,
                'status': currentTransfer!.status.name,
                'peerName': currentTransfer!.peerName,
                'savedPath': currentTransfer!.savedPath,
                'error': currentTransfer!.error,
              },
      };

  void broadcastSyncFrame(Map<String, dynamic> payload) {
    if (isFollower || _uiSyncSockets.isEmpty) return;
    final msg = jsonEncode(payload);
    final dead = <WebSocket>[];
    for (final ws in _uiSyncSockets) {
      try {
        ws.add(msg);
      } catch (_) {
        dead.add(ws);
      }
    }
    for (final ws in dead) {
      _uiSyncSockets.remove(ws);
    }
  }

  void _broadcastUiSync() {
    if (_uiSyncSockets.isEmpty) return;
    broadcastSyncFrame(_buildSyncSnapshot());
  }

  Future<void> _connectFollowerSync() async {
    while (!_followerStopped) {
      try {
        await _readLocalSecret();
        final ws = await WebSocket.connect(
          'ws://127.0.0.1:${NotchPorts.windowsServer}/notch-sync',
          headers: {NotchHeaders.localSecret: _localSecret},
        ).timeout(const Duration(seconds: 2));
        await for (final raw in ws) {
          final data = jsonDecode(raw as String) as Map<String, dynamic>;
          final type = data['type'] as String?;
          if (type == 'exit') {
            _followerStopped = true;
            exit(0);
          } else if (type == 'state') {
            _applySyncSnapshot(data);
          } else if (type == 'media') {
            onRemoteMediaSync?.call(data);
          } else if (type == 'media_spectrum') {
            onRemoteSpectrumSync?.call(data);
          }
        }
      } catch (_) {}
      if (!_followerStopped) {
        await Future.delayed(const Duration(milliseconds: 1200));
      }
    }
  }

  void _applySyncSnapshot(Map<String, dynamic> data) {
    onlineDeviceIps
      ..clear()
      ..addAll(Map<String, String>.from(
          (data['onlineDeviceIps'] as Map?) ?? const {}));
    activeTargetDeviceId = data['activeTargetDeviceId'] as String?;
    final dir = data['saveDirectory'] as String?;
    if (dir != null) saveDirectory = dir;

    pairedDevices.clear();
    for (final item in (data['pairedDevices'] as List<dynamic>? ?? const [])) {
      pairedDevices.add(PairedDevice.fromJson(item as Map<String, dynamic>));
    }

    final a = data['activeAlert'] as Map<String, dynamic>?;
    activeAlert = a == null
        ? null
        : PhoneAlert(
            type: PhoneAlertType.values.firstWhere(
              (e) => e.name == a['type'],
              orElse: () => PhoneAlertType.notification,
            ),
            deviceId: a['deviceId'] as String,
            deviceName: a['deviceName'] as String,
            appName: a['appName'] as String?,
            title: a['title'] as String,
            body: a['body'] as String,
            notifId: a['notifId'] as String?,
            canReply: (a['canReply'] as bool?) ?? false,
            otpCode: a['otpCode'] as String?,
          );

    final t = data['currentTransfer'] as Map<String, dynamic>?;
    currentTransfer = t == null
        ? null
        : TransferState(
            id: t['id'] as String,
            fileName: t['fileName'] as String,
            totalBytes: (t['totalBytes'] as num).toInt(),
            transferredBytes: (t['transferredBytes'] as num).toInt(),
            speedBytesPerSec: (t['speedBytesPerSec'] as num).toDouble(),
            direction: TransferDirection.values.firstWhere(
              (e) => e.name == t['direction'],
              orElse: () => TransferDirection.incoming,
            ),
            status: TransferStatus.values.firstWhere(
              (e) => e.name == t['status'],
              orElse: () => TransferStatus.transferring,
            ),
            peerName: t['peerName'] as String,
            savedPath: t['savedPath'] as String?,
            error: t['error'] as String?,
          );
    super.notifyListeners();
  }

  Future<void> _readLocalSecret() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    _localSecret = prefs.getString(_prefLocalSecret) ?? '';
  }

  /// True only for this app's own notches. Web pages and other programs on this PC
  /// can reach 127.0.0.1 too, but they do not have the secret.
  bool _isOwnNotch(HttpRequest req) =>
      (req.connectionInfo?.remoteAddress.isLoopback ?? false) &&
      req.headers.value('origin') == null &&
      _localSecret.isNotEmpty &&
      sameText(req.headers.value(NotchHeaders.localSecret) ?? '', _localSecret);

  Future<void> sendFollowerAction(Map<String, dynamic> payload) =>
      _sendFollowerAction(payload);

  Future<void> _sendFollowerAction(Map<String, dynamic> payload) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 2);
    try {
      final req = await client.postUrl(
        Uri.parse('http://127.0.0.1:${NotchPorts.windowsServer}/notch-action'),
      );
      req.headers.contentType = ContentType.json;
      req.headers.set(NotchHeaders.localSecret, _localSecret);
      req.write(jsonEncode(payload));
      await req.close();
    } catch (_) {
    } finally {
      client.close(force: true);
    }
  }

  void selectTargetDevice(String id) {
    if (isFollower) {
      _sendFollowerAction({'action': 'setTarget', 'deviceId': id});
      return;
    }
    activeTargetDeviceId = id;
    notifyListeners();
  }

  void exitAll() {
    if (isFollower) {
      _sendFollowerAction({'action': 'exitAll'});
      return;
    }
    for (final ws in _uiSyncSockets) {
      try {
        ws.add(jsonEncode({'type': 'exit'}));
      } catch (_) {}
    }
    Future.delayed(const Duration(milliseconds: 120), () => exit(0));
  }

  Future<void> _savePairedDevices() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _prefPairedDevices,
      jsonEncode(pairedDevices.map((e) => e.toJson()).toList()),
    );
  }

  /// The text of the QR code. Each call makes a new key, and the older code stops working.
  Future<String> buildPairingQrPayload() async {
    if (isFollower) {
      final client = HttpClient()..connectionTimeout = const Duration(seconds: 2);
      try {
        final req = await client.getUrl(
          Uri.parse('http://127.0.0.1:${NotchPorts.windowsServer}/notch-qr'),
        );
        req.headers.set(NotchHeaders.localSecret, _localSecret);
        final res = await req.close();
        if (res.statusCode != 200) throw const HttpException('No pairing code');
        return await readShort(res);
      } finally {
        client.close(force: true);
      }
    }
    final offer = (key: newPairKey(), until: DateTime.now().add(const Duration(minutes: 10)));
    _offer = offer;
    return jsonEncode({
      'app': 'notchdrop',
      'v': notchProtocolVersion,
      'deviceId': deviceId,
      'name': deviceName,
      'key': offer.key,
      'ips': await Win32NotchHelper.getLocalIpv4Addresses(),
      'port': NotchPorts.windowsServer,
    });
  }

  String? get _offeredKey {
    final o = _offer;
    return o != null && o.until.isAfter(DateTime.now()) ? o.key : null;
  }

  Iterable<String> _keysFor(String phoneId) => [
        for (final d in pairedDevices)
          if (d.deviceId == phoneId) d.pairToken,
        ?_offeredKey,
      ];

  /// Called when a phone has proved that it read the QR code on this screen.
  Future<void> _finishPairing(String phoneId, String name, String key, String ip) async {
    if (key != _offeredKey) return;
    _offer = null;
    final old = _phoneSockets.remove(phoneId);
    _phoneSocketIps.remove(phoneId);
    unawaited(old?.close());
    await _upsertPairedDevice(
      PairedDevice(
        deviceId: phoneId,
        name: name,
        pairToken: key,
        platform: 'android',
        lastKnownIp: ip,
        lastKnownPort: NotchPorts.androidServer,
      ),
      ip,
    );
  }

  Future<void> setSaveDirectory(String newDir) async {
    await Directory(newDir).create(recursive: true);
    if (isFollower) {
      await _sendFollowerAction({'action': 'setSaveDirectory', 'path': newDir});
      return;
    }
    saveDirectory = newDir;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefSaveDir, newDir);
    notifyListeners();
  }

  /// Starts local HTTP server on :48902 for direct Phone -> Laptop transfers and QR pairing.
  Future<void> _startHttpServer() async {
    try {
      _httpServer = await HttpServer.bind(
        InternetAddress.anyIPv4,
        NotchPorts.windowsServer,
        shared: false,
      );
      _httpServer!.listen(_handleHttpRequest);
    } catch (e) {
      debugPrint('Windows HTTP server bind error: $e');
    }
  }

  Future<void> _handleHttpRequest(HttpRequest req) async {
    try {
      if (req.uri.path == '/notch-sync' && _isOwnNotch(req)) {
        final ws = await WebSocketTransformer.upgrade(req);
        _uiSyncSockets.add(ws);
        ws.add(jsonEncode(_buildSyncSnapshot()));
        final mediaPayload = buildMediaSyncPayload?.call();
        if (mediaPayload != null) {
          ws.add(jsonEncode(mediaPayload));
        }
        ws.listen(null,
            onDone: () => _uiSyncSockets.remove(ws),
            onError: (_) => _uiSyncSockets.remove(ws));
        return;
      }

      if (req.method == 'GET' && req.uri.path == '/notch-qr' && _isOwnNotch(req)) {
        req.response.write(await buildPairingQrPayload());
        await req.response.close();
        return;
      }

      if (req.method == 'POST' && req.uri.path == '/notch-action' && _isOwnNotch(req)) {
        final body = await utf8.decoder.bind(req).join();
        final data = jsonDecode(body) as Map<String, dynamic>;
        final action = data['action'] as String?;
        if (action == 'dismissAlert') {
          dismissAlert();
        } else if (action == 'pauseAutoHide') {
          pauseAlertAutoHide();
        } else if (action == 'pushClipboard') {
          pushClipboardToPhone((data['text'] as String?) ?? '');
        } else if (action == 'reply') {
          sendNotificationReply(
            data['deviceId'] as String,
            data['notifId'] as String,
            (data['text'] as String?) ?? '',
          );
        } else if (action == 'setTarget') {
          selectTargetDevice(data['deviceId'] as String);
        } else if (action == 'setSaveDirectory') {
          await setSaveDirectory(data['path'] as String);
        } else if (action == 'sendPaths') {
          final paths = List<String>.from(data['paths'] as List? ?? const []);
          unawaited(sendPaths(paths));
        } else if (action == 'mediaControl' ||
            action == 'setVolume' ||
            action == 'toggleMute') {
          await onMasterMediaAction?.call(data);
        } else if (action == 'exitAll') {
          exitAll();
        }
        req.response
          ..statusCode = HttpStatus.ok
          ..close();
        return;
      }

      if (req.method == 'GET' && req.uri.path == '/ping') {
        req.response
          ..statusCode = HttpStatus.ok
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({
            'app': 'notchdrop',
            'v': notchProtocolVersion,
            'platform': 'windows',
            'deviceId': deviceId,
            'name': deviceName,
          }))
          ..close();
        return;
      }

      if (req.method == 'GET' && req.uri.path == '/hello') {
        final answer =
            _gate.hello(req.uri.queryParameters['from'], req.uri.queryParameters['cn']);
        req.response.statusCode = answer == null ? HttpStatus.forbidden : HttpStatus.ok;
        if (answer != null) req.response.write(jsonEncode(answer));
        await req.response.close();
        return;
      }

      final phoneIp =
          (req.connectionInfo?.remoteAddress.address ?? '').replaceFirst('::ffff:', '');

      if (req.method == 'POST' && req.uri.path == '/pair') {
        final session = _gate.checkRequest(req, signed: const [NotchHeaders.deviceName]);
        if (session == null) return _refuse(req);
        await _finishPairing(
          req.headers.value(NotchHeaders.deviceId)!,
          _readName(req, 'Android Phone'),
          session.key,
          phoneIp,
        );
        req.response.write(jsonEncode({'status': 'paired'}));
        await req.response.close();
        return;
      }

      if (req.method == 'POST' && req.uri.path == '/event') {
        final session = _gate.checkRequest(req);
        final phoneId = req.headers.value(NotchHeaders.deviceId);
        if (session == null || phoneId == null) return _refuse(req);
        final data = jsonDecode(session.open(toServer, 0, await readShort(req)))
            as Map<String, dynamic>;
        final type = data['type'] as String?;
        if (type == 'notification') {
          await _handleIncomingNotification(phoneId, data);
        } else if (type == 'call') {
          _handleIncomingCall(phoneId, data);
        } else if (type == 'battery') {
          _handleBatteryEvent(phoneId, data);
        } else if (type == 'clipboard_push') {
          await _handleClipboardPush(phoneId, data);
        }
        req.response
          ..statusCode = HttpStatus.ok
          ..write('OK')
          ..close();
        return;
      }

      if (req.method == 'POST' && req.uri.path == '/upload') {
        if (_gate.checkRequest(req, signed: uploadSigned) == null) return _refuse(req);

        final encodedName = req.headers.value(NotchHeaders.fileName) ?? 'received_file';
        final fileName = Uri.decodeComponent(encodedName);
        final totalBytes = int.tryParse(req.headers.value(NotchHeaders.fileSize) ?? '0') ?? 0;
        final transferId = req.headers.value(NotchHeaders.transferId) ?? const Uuid().v4();

        await _receiveStreamToDisk(
          stream: req,
          transferId: transferId,
          fileName: fileName,
          totalBytes: totalBytes,
          peerName: _readName(req, 'Android Phone'),
        );

        req.response
          ..statusCode = HttpStatus.ok
          ..write('OK')
          ..close();
        return;
      }

      req.response
        ..statusCode = HttpStatus.notFound
        ..close();
    } catch (e) {
      try {
        req.response
          ..statusCode = HttpStatus.internalServerError
          ..write(e.toString())
          ..close();
      } catch (_) {}
    }
  }

  Future<void> _refuse(HttpRequest req) async {
    req.response.statusCode = HttpStatus.forbidden;
    await req.response.close();
  }

  String _readName(HttpRequest req, String fallback) {
    try {
      final name = Uri.decodeComponent(req.headers.value(NotchHeaders.deviceName) ?? '');
      return name.isEmpty ? fallback : name;
    } catch (_) {
      return fallback;
    }
  }

  Future<NotchSession?> _helloToPhone(HttpClient client, String phoneId, String ip,
          {int port = NotchPorts.androidServer}) =>
      sayHello(client,
          host: ip, port: port, selfId: deviceId, peerId: phoneId, keys: _keysFor(phoneId));

  final Set<String> _checking = {};

  /// Anybody can answer a ping with a phone's name. A phone counts as online only
  /// after it has proved that it holds the key.
  Future<bool> _checkPhone(
    String phoneId,
    String phoneName,
    String ip, {
    bool notify = true,
  }) async {
    if (!isDeviceId(phoneId) || _keysFor(phoneId).isEmpty) return false;
    if (_phoneSockets.containsKey(phoneId) &&
        _phoneSocketIps[phoneId] == ip &&
        _offeredKey == null) {
      return true;
    }
    if (!_checking.add('$phoneId@$ip')) return onlineDeviceIps[phoneId] == ip;
    final client = HttpClient()..connectionTimeout = const Duration(milliseconds: 1200);
    try {
      final session = await _helloToPhone(client, phoneId, ip) ??
          await _helloToPhone(client, phoneId, ip, port: NotchPorts.androidNative);
      if (session == null) return false;
      if (session.key == _offeredKey) {
        await _finishPairing(phoneId, phoneName, session.key, ip);
        return true;
      }
      for (final d in pairedDevices) {
        if (d.deviceId == phoneId) d.lastKnownIp = ip;
      }
      onlineDeviceIps[phoneId] = ip;
      unawaited(_ensurePhoneWebSocket(phoneId, ip));
      if (notify) notifyListeners();
      return true;
    } finally {
      _checking.remove('$phoneId@$ip');
      client.close(force: true);
    }
  }

  Future<void> _upsertPairedDevice(PairedDevice peer, String? ip) async {
    final idx = pairedDevices.indexWhere((d) => d.deviceId == peer.deviceId);
    if (idx >= 0) {
      pairedDevices[idx] = peer;
    } else {
      pairedDevices.add(peer);
    }
    if (ip != null) {
      onlineDeviceIps[peer.deviceId] = ip;
      activeTargetDeviceId ??= peer.deviceId;
      unawaited(_ensurePhoneWebSocket(peer.deviceId, ip));
    }
    await _savePairedDevices();
    notifyListeners();
  }

  Future<void> _startUdpDiscovery() async {
    try {
      _udpSocket = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        NotchPorts.udpDiscovery,
        reuseAddress: true,
      );
      _udpSocket!.broadcastEnabled = true;
      _udpSocket!.listen((event) {
        if (event == RawSocketEvent.read) {
          final dg = _udpSocket!.receive();
          if (dg == null) return;
          try {
            final msg = jsonDecode(utf8.decode(dg.data)) as Map<String, dynamic>;
            if (msg['app'] == 'notchdrop' && msg['platform'] == 'android') {
              final id = msg['deviceId'] as String?;
              final name = (msg['name'] as String?) ?? 'Android Phone';
              if (id != null) {
                final ip = dg.address.address;
                unawaited(_checkPhone(id, name, ip));
              }
            }
          } catch (_) {}
        }
      });
    } catch (e) {
      debugPrint('UDP discovery bind warning: $e');
    }
  }

  void _startDiscoveryLoop() {
    _probePhones();
    _discoveryTimer = Timer.periodic(const Duration(seconds: 3), (_) {
      _probePhones();
    });
    _eventPollTimer = Timer.periodic(const Duration(milliseconds: 1500), (_) {
      _pollOnlinePhoneEvents();
    });
  }

  Future<void> _pollOnlinePhoneEvents() async {
    if (onlineDeviceIps.isEmpty) return;
    final snapshot = Map<String, String>.from(onlineDeviceIps);
    for (final entry in snapshot.entries) {
      final phoneId = entry.key;
      final ip = entry.value;
      final since = _lastEventSeq[phoneId] ?? 0;
      {
        final client = HttpClient()..connectionTimeout = const Duration(milliseconds: 800);
        try {
          final session = await _helloToPhone(client, phoneId, ip, port: NotchPorts.androidNative);
          if (session == null) continue;
          final req = await client.getUrl(
            Uri.parse('http://$ip:${NotchPorts.androidNative}/events?since=$since'),
          );
          signRequest(req, session, deviceId);
          final res = await req.close().timeout(const Duration(milliseconds: 900));
          if (res.statusCode == 200) {
            final body = session.open(toClient, 0, await readShort(res));
            final json = jsonDecode(body) as Map<String, dynamic>;
            final list = (json['events'] as List<dynamic>?) ?? [];
            for (final raw in list) {
              final data = Map<String, dynamic>.from(raw as Map);
              final seq = (data['seq'] as num?)?.toInt() ?? 0;
              if (seq > (_lastEventSeq[phoneId] ?? 0)) {
                _lastEventSeq[phoneId] = seq;
              }
              if (since == 0) {
                final ts = (data['timestamp'] as num?)?.toInt() ?? 0;
                final ageMs = DateTime.now().millisecondsSinceEpoch - ts;
                if (ts == 0 || ageMs > 15000) continue;
              }
              final type = data['type'] as String?;
              if (type == 'notification') {
                await _handleIncomingNotification(phoneId, data);
              } else if (type == 'call') {
                _handleIncomingCall(phoneId, data);
              } else if (type == 'battery') {
                _handleBatteryEvent(phoneId, data);
              }
            }
          }
        } catch (_) {
        } finally {
          client.close(force: true);
        }
      }
    }
  }

  Future<void> _probePhones() async {
    _probeCycle++;
    // 1. Always probe Default Gateways (Hotspot AP IP) + last known IPs
    final candidates = <String>{};
    final gateways = await Win32NotchHelper.getDefaultGatewayIps();
    candidates.addAll(gateways);

    for (final d in pairedDevices) {
      if (d.lastKnownIp != null) candidates.add(d.lastKnownIp!);
    }

    // 2. Also sweep local /24 subnet on cycle 1 or every 3rd cycle to catch
    //    secondary phones (e.g. Infinix on Huawei Hotspot) even if UDP is blocked!
    if (_probeCycle == 1 || _probeCycle % 3 == 0) {
      final localIps = await Win32NotchHelper.getLocalIpv4Addresses();
      for (final local in localIps) {
        final parts = local.split('.');
        if (parts.length == 4 &&
            (local.startsWith('192.168.') || local.startsWith('10.'))) {
          final prefix = '${parts[0]}.${parts[1]}.${parts[2]}';
          for (var i = 1; i <= 254; i++) {
            final ip = '$prefix.$i';
            if (ip != local) candidates.add(ip);
          }
          break; // sweep primary Wi-Fi subnet
        }
      }
    }

    // 3. Send UDP broadcast fallback
    if (_udpSocket != null) {
      final payload = utf8.encode(jsonEncode({
        'app': 'notchdrop',
        'platform': 'windows',
        'deviceId': deviceId,
        'name': deviceName,
        'port': NotchPorts.windowsServer,
      }));
      try {
        _udpSocket!.send(payload, InternetAddress('255.255.255.255'), NotchPorts.udpDiscovery);
      } catch (_) {}
    }

    // 4. Probe known paired devices + gateways with generous 1500ms timeout
    //    (phones in Wi-Fi power-save take 500-900ms to wake!), and fast-sweep
    //    unknown subnet IPs at 350ms.
    final priorityIps = <String>{
      ...gateways,
      ...onlineDeviceIps.values,
      for (final d in pairedDevices)
        if (d.lastKnownIp != null) d.lastKnownIp!,
    };
    final sweepIps = candidates.where((ip) => !priorityIps.contains(ip)).toList();

    final seenOnline = <String, String>{};
    await Future.wait(priorityIps.map((ip) async {
      final result = await _pingPhone(ip, timeoutMs: 1500);
      if (result != null) {
        if (await _checkPhone(result.id, result.name, ip, notify: false)) {
          seenOnline[result.id] = ip;
        }
      }
    }));

    for (var i = 0; i < sweepIps.length; i += 42) {
      final batch = sweepIps.sublist(i, (i + 42).clamp(0, sweepIps.length));
      await Future.wait(batch.map((ip) async {
        final result = await _pingPhone(ip, timeoutMs: 350);
        if (result != null) {
          if (await _checkPhone(result.id, result.name, ip, notify: false)) {
            seenOnline[result.id] = ip;
          }
        }
      }));
    }

    // Preserve currently connected WebSocket phones if they didn't answer in this sweep
    for (final entry in _phoneSocketIps.entries) {
      seenOnline.putIfAbsent(entry.key, () => entry.value);
    }

    if (!mapEquals(onlineDeviceIps, seenOnline)) {
      onlineDeviceIps
        ..clear()
        ..addAll(seenOnline);
      notifyListeners();
    }
  }

  Future<({String id, String name})?> _pingPhone(String ip,
      {int timeoutMs = 450}) async {
    for (final port in [NotchPorts.androidServer, NotchPorts.androidNative]) {
      final client = HttpClient()
        ..connectionTimeout = Duration(milliseconds: timeoutMs);
      try {
        final req = await client.getUrl(Uri.parse('http://$ip:$port/ping'));
        final res = await req
            .close()
            .timeout(Duration(milliseconds: timeoutMs + 150));
        if (res.statusCode == 200) {
          final body = await readShort(res, limit: 8192);
          final json = jsonDecode(body) as Map<String, dynamic>;
          if (json['app'] == 'notchdrop' && json['platform'] == 'android') {
            final phoneId = json['deviceId'] as String?;
            final phoneName = (json['name'] as String?) ?? 'Android Phone';
            if (phoneId != null) return (id: phoneId, name: phoneName);
          }
        }
      } catch (_) {
      } finally {
        client.close(force: true);
      }
    }
    return null;
  }

  /// Maintains outbound WebSockets to ALL online Android phones so notifications,
  /// calls, OTPs, quick replies, and reverse-pull file transfers work seamlessly.
  final Map<WebSocket, NotchChannel> _channels = {};

  bool _tell(WebSocket ws, Map<String, dynamic> message) {
    final channel = _channels[ws];
    if (channel == null) return false;
    ws.add(channel.wrap(message));
    return true;
  }

  Future<void> _ensurePhoneWebSocket(String phoneId, String phoneIp) async {
    if (_phoneSockets.containsKey(phoneId) && _phoneSocketIps[phoneId] == phoneIp) {
      return;
    }
    try {
      await _phoneSockets[phoneId]?.close();
    } catch (_) {}

    _phoneSocketIps[phoneId] = phoneIp;
    final client = HttpClient()..connectionTimeout = const Duration(milliseconds: 1500);
    try {
      final session = await _helloToPhone(client, phoneId, phoneIp);
      if (session == null) throw const HttpException('Not the paired phone');
      const path = '/ws?port=${NotchPorts.windowsServer}';
      final ws = await WebSocket.connect(
        'ws://$phoneIp:${NotchPorts.androidServer}$path',
        headers: {
          NotchHeaders.deviceId: deviceId,
          NotchHeaders.nonce: session.serverNonce,
          NotchHeaders.signature: session.sign('GET', path, deviceId, const []),
        },
      ).timeout(const Duration(seconds: 3));
      final channel = NotchChannel(session, isServer: false);
      _phoneSockets[phoneId] = ws;
      _channels[ws] = channel;
      void forget() {
        _channels.remove(ws);
        // A newer socket to the same phone stays.
        if (!identical(_phoneSockets[phoneId], ws)) return;
        _phoneSockets.remove(phoneId);
        _phoneSocketIps.remove(phoneId);
      }

      ws.listen(
        (message) async {
          final Map<String, dynamic> data;
          try {
            data = channel.unwrap(message);
          } catch (_) {
            // Changed, repeated or foreign: this conversation cannot be trusted any more.
            await ws.close();
            return;
          }
          try {
            final type = data['type'] as String?;
            if (type == 'pull_request') {
              await _pullFromPhone(
                phoneId: phoneId,
                phoneIp: phoneIp,
                transferId: data['transferId'] as String,
                fileName: data['fileName'] as String,
                totalBytes: (data['fileSize'] as num?)?.toInt() ?? 0,
                peerName: (data['peerName'] as String?) ?? 'Android Phone',
              );
            } else if (type == 'notification') {
              await _handleIncomingNotification(phoneId, data);
            } else if (type == 'call') {
              _handleIncomingCall(phoneId, data);
            } else if (type == 'battery') {
              _handleBatteryEvent(phoneId, data);
            } else if (type == 'clipboard_push') {
              await _handleClipboardPush(phoneId, data);
            }
          } catch (e) {
            debugPrint('WS message error: $e');
          }
        },
        onDone: forget,
        onError: (_) => forget(),
      );
    } catch (_) {
      _phoneSockets.remove(phoneId);
      _phoneSocketIps.remove(phoneId);
    } finally {
      client.close();
    }
  }

  Future<void> _handleIncomingNotification(
      String phoneId, Map<String, dynamic> data) async {
    final notifId = data['notifId'] as String?;
    final ts = data['timestamp']?.toString() ?? '';
    final dedupeKey = 'n_${notifId ?? data['title']}_$ts';
    if (_recentEventKeys.contains(dedupeKey)) return;
    _recentEventKeys.add(dedupeKey);
    if (_recentEventKeys.length > 80) _recentEventKeys.clear();

    final otp = data['otp'] as String?;
    if (otp != null && otp.isNotEmpty) {
      await Clipboard.setData(ClipboardData(text: otp));
    }
    if (activeAlert?.type == PhoneAlertType.call) return;
    final appName = (data['appName'] as String?) ?? 'Notification';
    final title = (data['title'] as String?) ?? appName;
    final body = (data['text'] as String?) ?? '';
    _showAlert(
      PhoneAlert(
        type: PhoneAlertType.notification,
        deviceId: phoneId,
        deviceName: (data['deviceName'] as String?) ?? 'Phone',
        appName: appName,
        title: otp != null ? 'OTP Copied: $otp' : title,
        body: otp != null ? '$appName • $body' : body,
        notifId: data['notifId'] as String?,
        canReply: (data['canReply'] as bool?) ?? false,
        otpCode: otp,
      ),
      duration: Duration(seconds: (data['canReply'] == true) ? 14 : 8),
    );
  }

  void _handleIncomingCall(String phoneId, Map<String, dynamic> data) {
    final state = data['state'] as String?;
    if (state == 'ringing') {
      final caller = (data['caller'] as String?) ?? 'Incoming Call';
      final number = (data['number'] as String?) ?? '';
      _showAlert(
        PhoneAlert(
          type: PhoneAlertType.call,
          deviceId: phoneId,
          deviceName: (data['deviceName'] as String?) ?? 'Phone',
          title: 'Incoming Call • $caller',
          body: number.isNotEmpty && number != caller ? number : 'Ringing on your phone',
        ),
        duration: null,
      );
    } else if (activeAlert?.type == PhoneAlertType.call &&
        activeAlert?.deviceId == phoneId) {
      dismissAlert();
    }
  }

  void _handleBatteryEvent(String phoneId, Map<String, dynamic> data) {
    final level = (data['level'] as num?)?.toInt();
    final charging = (data['charging'] as bool?) ?? false;
    if (level == null) return;
    final prev = deviceBatteries[phoneId];
    deviceBatteries[phoneId] = (level: level, charging: charging);

    // Notify on 100% charged or <=15% low battery transitions
    if (charging && level == 100 && prev?.level != 100) {
      _showAlert(
        PhoneAlert(
          type: PhoneAlertType.battery,
          deviceId: phoneId,
          deviceName: (data['deviceName'] as String?) ?? 'Phone',
          title: '${data['deviceName'] ?? 'Phone'} Battery 100%',
          body: 'Fully charged — safe to unplug.',
        ),
        duration: const Duration(seconds: 7),
      );
    } else if (!charging && level <= 15 && (prev == null || prev.level > 15)) {
      _showAlert(
        PhoneAlert(
          type: PhoneAlertType.battery,
          deviceId: phoneId,
          deviceName: (data['deviceName'] as String?) ?? 'Phone',
          title: '${data['deviceName'] ?? 'Phone'} Low Battery ($level%)',
          body: 'Plug in charger soon.',
        ),
        duration: const Duration(seconds: 7),
      );
    } else {
      notifyListeners();
    }
  }

  Future<void> _handleClipboardPush(
      String phoneId, Map<String, dynamic> data) async {
    final text = data['text'] as String?;
    if (text == null || text.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: text));
    _showAlert(
      PhoneAlert(
        type: PhoneAlertType.clipboard,
        deviceId: phoneId,
        deviceName: (data['deviceName'] as String?) ?? 'Phone',
        title: 'Clipboard from ${data['deviceName'] ?? 'Phone'}',
        body: text,
      ),
      duration: const Duration(seconds: 5),
    );
  }

  void _showAlert(PhoneAlert alert, {Duration? duration = const Duration(seconds: 8)}) {
    _clearAlertTimer?.cancel();
    activeAlert = alert;
    notifyListeners();
    if (duration != null) {
      _clearAlertTimer = Timer(duration, () {
        activeAlert = null;
        notifyListeners();
      });
    }
  }

  void pauseAlertAutoHide() {
    if (isFollower) {
      _sendFollowerAction({'action': 'pauseAutoHide'});
      return;
    }
    _clearAlertTimer?.cancel();
  }

  void dismissAlert() {
    if (isFollower) {
      _sendFollowerAction({'action': 'dismissAlert'});
      return;
    }
    _clearAlertTimer?.cancel();
    activeAlert = null;
    notifyListeners();
  }

  bool sendNotificationReply(String phoneId, String notifId, String replyText) {
    if (isFollower) {
      if (replyText.trim().isEmpty) return false;
      _sendFollowerAction({
        'action': 'reply',
        'deviceId': phoneId,
        'notifId': notifId,
        'text': replyText.trim(),
      });
      return true;
    }
    final ws = _phoneSockets[phoneId];
    if (ws == null || replyText.trim().isEmpty) return false;
    if (!_tell(ws, {
      'type': 'reply_notification',
      'notifId': notifId,
      'text': replyText.trim(),
    })) {
      return false;
    }
    dismissAlert();
    return true;
  }

  bool pushClipboardToPhone(String text) {
    if (isFollower) {
      if (text.trim().isEmpty) return false;
      _sendFollowerAction({'action': 'pushClipboard', 'text': text});
      return true;
    }
    final target = activeTarget;
    final ws = target != null
        ? _phoneSockets[target.deviceId]
        : (_phoneSockets.values.isNotEmpty ? _phoneSockets.values.first : null);
    if (ws == null || text.trim().isEmpty) return false;
    return _tell(ws, {'type': 'clipboard_push', 'text': text});
  }

  Future<void> _pullFromPhone({
    required String phoneId,
    required String phoneIp,
    required String transferId,
    required String fileName,
    required int totalBytes,
    required String peerName,
  }) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    try {
      final session = await _helloToPhone(client, phoneId, phoneIp);
      if (session == null) return;
      final req = await client.getUrl(
        Uri.parse('http://$phoneIp:${NotchPorts.androidServer}/pull/$transferId'),
      );
      signRequest(req, session, deviceId);
      final res = await req.close();
      if (res.statusCode == 200) {
        await _receiveStreamToDisk(
          stream: res,
          transferId: transferId,
          fileName: fileName,
          totalBytes: totalBytes,
          peerName: peerName,
        );
      }
    } finally {
      client.close();
    }
  }

  Future<void> _receiveStreamToDisk({
    required Stream<List<int>> stream,
    required String transferId,
    required String fileName,
    required int totalBytes,
    required String peerName,
  }) async {
    _clearTransferTimer?.cancel();
    final targetPath = await uniqueSavePath(saveDirectory, fileName);
    final file = File(targetPath);
    final sink = file.openWrite();

    int received = 0;
    final sw = Stopwatch()..start();
    var lastNotifyMs = 0;

    currentTransfer = TransferState(
      id: transferId,
      fileName: p.basename(targetPath),
      totalBytes: totalBytes,
      transferredBytes: 0,
      speedBytesPerSec: 0,
      direction: TransferDirection.incoming,
      status: TransferStatus.transferring,
      peerName: peerName,
    );
    notifyListeners();

    try {
      await for (final chunk in stream) {
        sink.add(chunk);
        received += chunk.length;
        final elapsedMs = sw.elapsedMilliseconds;
        if (elapsedMs - lastNotifyMs >= 100) {
          lastNotifyMs = elapsedMs;
          final speed = elapsedMs > 0 ? (received / (elapsedMs / 1000.0)) : 0.0;
          currentTransfer = currentTransfer?.copyWith(
            transferredBytes: received,
            speedBytesPerSec: speed,
          );
          notifyListeners();
        }
      }
      await sink.flush();
      await sink.close();

      final totalSec = (sw.elapsedMilliseconds / 1000.0).clamp(0.01, 999999.0);
      currentTransfer = currentTransfer?.copyWith(
        transferredBytes: received,
        speedBytesPerSec: received / totalSec,
        status: TransferStatus.completed,
        savedPath: targetPath,
      );
      notifyListeners();
      _scheduleClearTransfer(const Duration(seconds: 7));
    } catch (e) {
      await sink.close();
      currentTransfer = currentTransfer?.copyWith(
        status: TransferStatus.failed,
        error: e.toString(),
      );
      notifyListeners();
      _scheduleClearTransfer(const Duration(seconds: 5));
    }
  }

  /// Sends dropped files or directories to the active (or specified) Android phone.
  Future<void> sendPaths(List<String> paths, {PairedDevice? targetOverride}) async {
    if (isFollower) {
      await _sendFollowerAction({'action': 'sendPaths', 'paths': paths});
      return;
    }
    final target = targetOverride ?? activeTarget;
    if (target == null) {
      _setErrorState('No phone paired. Click Pair QR first.');
      return;
    }

    final targetIp = onlineDeviceIps[target.deviceId] ?? target.lastKnownIp;
    if (targetIp == null) {
      _setErrorState('${target.name} not found on Hotspot/Wi-Fi.');
      return;
    }

    for (final rawPath in paths) {
      final type = FileSystemEntity.typeSync(rawPath);
      if (type == FileSystemEntityType.directory) {
        // Pack directory in STORE mode (uncompressed = 0% CPU, max speed)
        final dirName = p.basename(rawPath);
        final tempDir = await getTemporaryDirectory();
        final zipPath = p.join(tempDir.path, '${dirName}_${DateTime.now().millisecondsSinceEpoch}.zip');
        final encoder = ZipFileEncoder();
        encoder.create(zipPath, level: ZipFileEncoder.store);
        await encoder.addDirectory(Directory(rawPath));
        encoder.close();
        try {
          await _streamFileToPhone(File(zipPath), target, targetIp, displayName: '$dirName.zip');
        } finally {
          try {
            await File(zipPath).delete();
          } catch (_) {}
        }
      } else if (type == FileSystemEntityType.file) {
        await _streamFileToPhone(File(rawPath), target, targetIp);
      }
    }
  }

  Future<void> _streamFileToPhone(
    File file,
    PairedDevice target,
    String targetIp, {
    String? displayName,
  }) async {
    _clearTransferTimer?.cancel();
    final fileName = displayName ?? p.basename(file.path);
    final totalBytes = await file.length();
    final transferId = const Uuid().v4();

    currentTransfer = TransferState(
      id: transferId,
      fileName: fileName,
      totalBytes: totalBytes,
      transferredBytes: 0,
      speedBytesPerSec: 0,
      direction: TransferDirection.outgoing,
      status: TransferStatus.transferring,
      peerName: target.name,
    );
    notifyListeners();

    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    final sw = Stopwatch()..start();
    var sent = 0;
    var lastNotifyMs = 0;

    try {
      final session = await _helloToPhone(client, target.deviceId, targetIp);
      if (session == null) {
        throw const HttpException('Could not confirm the phone. Open Nova Drop on it, '
            'or scan the QR code again.');
      }
      final req = await client.postUrl(
        Uri.parse('http://$targetIp:${NotchPorts.androidServer}/upload'),
      );
      req.contentLength = totalBytes;
      req.headers.set(NotchHeaders.deviceName, Uri.encodeComponent(deviceName));
      req.headers.set(NotchHeaders.fileName, Uri.encodeComponent(fileName));
      req.headers.set(NotchHeaders.fileSize, totalBytes.toString());
      req.headers.set(NotchHeaders.transferId, transferId);
      signRequest(req, session, deviceId, signed: uploadSigned);

      await for (final chunk in file.openRead()) {
        req.add(chunk);
        sent += chunk.length;
        final elapsedMs = sw.elapsedMilliseconds;
        if (elapsedMs - lastNotifyMs >= 100) {
          lastNotifyMs = elapsedMs;
          final speed = elapsedMs > 0 ? (sent / (elapsedMs / 1000.0)) : 0.0;
          currentTransfer = currentTransfer?.copyWith(
            transferredBytes: sent,
            speedBytesPerSec: speed,
          );
          notifyListeners();
        }
      }

      final res = await req.close();
      await res.drain<void>();

      if (res.statusCode == 200) {
        final totalSec = (sw.elapsedMilliseconds / 1000.0).clamp(0.01, 999999.0);
        currentTransfer = currentTransfer?.copyWith(
          transferredBytes: totalBytes,
          speedBytesPerSec: totalBytes / totalSec,
          status: TransferStatus.completed,
        );
        notifyListeners();
        _scheduleClearTransfer(const Duration(seconds: 4));
      } else {
        throw HttpException('Phone returned status ${res.statusCode}');
      }
    } catch (e) {
      currentTransfer = currentTransfer?.copyWith(
        status: TransferStatus.failed,
        error: e.toString(),
      );
      notifyListeners();
      _scheduleClearTransfer(const Duration(seconds: 5));
    } finally {
      client.close();
    }
  }

  void _setErrorState(String message) {
    _clearTransferTimer?.cancel();
    currentTransfer = TransferState(
      id: 'err',
      fileName: 'Transfer Notice',
      totalBytes: 0,
      transferredBytes: 0,
      speedBytesPerSec: 0,
      direction: TransferDirection.outgoing,
      status: TransferStatus.failed,
      peerName: '',
      error: message,
    );
    notifyListeners();
    _scheduleClearTransfer(const Duration(seconds: 4));
  }

  void _scheduleClearTransfer(Duration delay) {
    _clearTransferTimer?.cancel();
    _clearTransferTimer = Timer(delay, () {
      currentTransfer = null;
      notifyListeners();
    });
  }

  void clearCurrentTransfer() {
    _clearTransferTimer?.cancel();
    currentTransfer = null;
    notifyListeners();
  }

  @override
  void dispose() {
    _discoveryTimer?.cancel();
    _eventPollTimer?.cancel();
    _clearTransferTimer?.cancel();
    _clearAlertTimer?.cancel();
    _httpServer?.close(force: true);
    _udpSocket?.close();
    for (final ws in _phoneSockets.values) {
      ws.close();
    }
    super.dispose();
  }
}
