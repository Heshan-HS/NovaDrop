import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:notch_shared/notch_protocol.dart';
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
  static const _prefPairToken = 'notch_pc_pair_token';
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
  late String pairToken;
  late String saveDirectory;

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
    await prefs.setString(_prefDeviceId, deviceId);

    deviceName = Platform.localHostname;
    pairToken = prefs.getString(_prefPairToken) ??
        const Uuid().v4().replaceAll('-', '').substring(0, 24);
    await prefs.setString(_prefPairToken, pairToken);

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
          pairedDevices.add(PairedDevice.fromJson(item as Map<String, dynamic>));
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
        'pairedDevices': pairedDevices.map((d) => d.toJson()).toList(),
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
        final ws = await WebSocket.connect(
          'ws://127.0.0.1:${NotchPorts.windowsServer}/notch-sync',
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

  Future<void> sendFollowerAction(Map<String, dynamic> payload) =>
      _sendFollowerAction(payload);

  Future<void> _sendFollowerAction(Map<String, dynamic> payload) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 2);
    try {
      final req = await client.postUrl(
        Uri.parse('http://127.0.0.1:${NotchPorts.windowsServer}/notch-action'),
      );
      req.headers.contentType = ContentType.json;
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

  /// Generates JSON payload for the Pairing QR Code shown inside the Notch.
  Future<String> buildPairingQrPayload() async {
    final ips = await Win32NotchHelper.getLocalIpv4Addresses();
    return jsonEncode({
      'app': 'notchdrop',
      'v': 1,
      'deviceId': deviceId,
      'name': deviceName,
      'token': pairToken,
      'ips': ips,
      'port': NotchPorts.windowsServer,
    });
  }

  Future<void> setSaveDirectory(String newDir) async {
    await Directory(newDir).create(recursive: true);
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
      if (req.uri.path == '/notch-sync' &&
          (req.connectionInfo?.remoteAddress.isLoopback ?? false)) {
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

      if (req.method == 'POST' &&
          req.uri.path == '/notch-action' &&
          (req.connectionInfo?.remoteAddress.isLoopback ?? false)) {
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
            'platform': 'windows',
            'deviceId': deviceId,
            'name': deviceName,
          }))
          ..close();
        return;
      }

      if (req.method == 'POST' && req.uri.path == '/pair') {
        final body = await utf8.decoder.bind(req).join();
        final data = jsonDecode(body) as Map<String, dynamic>;
        final token = data['token'] as String?;
        if (token != pairToken) {
          req.response
            ..statusCode = HttpStatus.forbidden
            ..write('Invalid pair token')
            ..close();
          return;
        }
        final remoteIp = req.connectionInfo?.remoteAddress.address;
        final peer = PairedDevice(
          deviceId: data['deviceId'] as String,
          name: (data['name'] as String?) ?? 'Android Phone',
          pairToken: token!,
          platform: 'android',
          lastKnownIp: remoteIp,
          lastKnownPort: NotchPorts.androidServer,
        );
        await _upsertPairedDevice(peer, remoteIp);
        req.response
          ..statusCode = HttpStatus.ok
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({
            'status': 'paired',
            'deviceId': deviceId,
            'name': deviceName,
          }))
          ..close();
        return;
      }

      if (req.method == 'POST' && req.uri.path == '/event') {
        final token = req.headers.value(NotchHeaders.pairToken);
        if (!_isAuthorized(token, null)) {
          req.response
            ..statusCode = HttpStatus.forbidden
            ..close();
          return;
        }
        final body = await utf8.decoder.bind(req).join();
        final data = jsonDecode(body) as Map<String, dynamic>;
        final phoneId = (data['deviceId'] as String?) ?? 'android';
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
        final token = req.headers.value(NotchHeaders.pairToken);
        final senderId = req.headers.value(NotchHeaders.deviceId);
        if (!_isAuthorized(token, senderId)) {
          req.response
            ..statusCode = HttpStatus.forbidden
            ..write('Unauthorized')
            ..close();
          return;
        }

        final encodedName = req.headers.value(NotchHeaders.fileName) ?? 'received_file';
        final fileName = Uri.decodeComponent(encodedName);
        final totalBytes = int.tryParse(req.headers.value(NotchHeaders.fileSize) ?? '0') ?? 0;
        final transferId = req.headers.value(NotchHeaders.transferId) ?? const Uuid().v4();
        final peerName = req.headers.value(NotchHeaders.deviceName) ?? 'Android Phone';

        await _receiveStreamToDisk(
          stream: req,
          transferId: transferId,
          fileName: fileName,
          totalBytes: totalBytes,
          peerName: Uri.decodeComponent(peerName),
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

  bool _isAuthorized(String? token, String? senderId) {
    if (token == null || token.isEmpty) return false;
    if (token == NotchPorts.lanKey || token == pairToken) return true;
    for (final d in pairedDevices) {
      if ((senderId == null || d.deviceId == senderId) && d.pairToken == token) {
        return true;
      }
    }
    return false;
  }

  void _registerDiscoveredPhone(
    String phoneId,
    String phoneName,
    String ip, {
    bool notify = true,
  }) {
    final idx = pairedDevices.indexWhere((d) => d.deviceId == phoneId);
    late PairedDevice dev;
    if (idx >= 0) {
      dev = pairedDevices[idx];
      dev.lastKnownIp = ip;
    } else {
      dev = PairedDevice(
        deviceId: phoneId,
        name: phoneName,
        pairToken: NotchPorts.lanKey,
        platform: 'android',
        lastKnownIp: ip,
        lastKnownPort: NotchPorts.androidServer,
      );
      pairedDevices.add(dev);
      activeTargetDeviceId ??= phoneId;
      _savePairedDevices();
    }
    onlineDeviceIps[phoneId] = ip;
    _ensurePhoneWebSocket(phoneId, ip, dev.pairToken);
    if (notify) notifyListeners();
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
      _ensurePhoneWebSocket(peer.deviceId, ip, peer.pairToken);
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
                _registerDiscoveredPhone(id, name, ip);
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
      for (final port in [48903, NotchPorts.androidServer]) {
        final client = HttpClient()..connectionTimeout = const Duration(milliseconds: 800);
        try {
          final req = await client.getUrl(
            Uri.parse('http://$ip:$port/events?since=$since'),
          );
          req.headers.set(NotchHeaders.pairToken, NotchPorts.lanKey);
          final res = await req.close().timeout(const Duration(milliseconds: 900));
          if (res.statusCode == 200) {
            final body = await utf8.decoder.bind(res).join();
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
            break; // succeeded on this port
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
        _registerDiscoveredPhone(result.id, result.name, ip, notify: false);
        seenOnline[result.id] = ip;
      }
    }));

    for (var i = 0; i < sweepIps.length; i += 42) {
      final batch = sweepIps.sublist(i, (i + 42).clamp(0, sweepIps.length));
      await Future.wait(batch.map((ip) async {
        final result = await _pingPhone(ip, timeoutMs: 350);
        if (result != null) {
          _registerDiscoveredPhone(result.id, result.name, ip, notify: false);
          seenOnline[result.id] = ip;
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
    final localIps = await Win32NotchHelper.getLocalIpv4Addresses();
    for (final port in [NotchPorts.androidServer, 48903]) {
      final client = HttpClient()
        ..connectionTimeout = Duration(milliseconds: timeoutMs);
      try {
        final req = await client.getUrl(Uri.parse('http://$ip:$port/ping'));
        if (localIps.isNotEmpty) {
          req.headers.set('x-laptop-ip', localIps.first);
        }
        final res = await req
            .close()
            .timeout(Duration(milliseconds: timeoutMs + 150));
        if (res.statusCode == 200) {
          final body = await utf8.decoder.bind(res).join();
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
  Future<void> _ensurePhoneWebSocket(
      String phoneId, String phoneIp, String token) async {
    if (_phoneSockets.containsKey(phoneId) && _phoneSocketIps[phoneId] == phoneIp) {
      return;
    }
    try {
      await _phoneSockets[phoneId]?.close();
    } catch (_) {}

    _phoneSocketIps[phoneId] = phoneIp;
    try {
      final localIps = await Win32NotchHelper.getLocalIpv4Addresses();
      final wsUrl = Uri.parse(
        'ws://$phoneIp:${NotchPorts.androidServer}/ws'
        '?token=${Uri.encodeComponent(token)}'
        '&deviceId=${Uri.encodeComponent(deviceId)}'
        '&name=${Uri.encodeComponent(deviceName)}'
        '&port=${NotchPorts.windowsServer}'
        '&ip=${Uri.encodeComponent(localIps.isNotEmpty ? localIps.first : '')}',
      );
      final ws = await WebSocket.connect(wsUrl.toString())
          .timeout(const Duration(seconds: 3));
      _phoneSockets[phoneId] = ws;

      ws.listen(
        (message) async {
          try {
            final data = jsonDecode(message as String) as Map<String, dynamic>;
            final type = data['type'] as String?;
            if (type == 'pull_request') {
              await _pullFromPhone(
                phoneIp: phoneIp,
                token: token,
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
        onDone: () {
          _phoneSockets.remove(phoneId);
          _phoneSocketIps.remove(phoneId);
        },
        onError: (_) {
          _phoneSockets.remove(phoneId);
          _phoneSocketIps.remove(phoneId);
        },
      );
    } catch (_) {
      _phoneSockets.remove(phoneId);
      _phoneSocketIps.remove(phoneId);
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
    ws.add(jsonEncode({
      'type': 'reply_notification',
      'notifId': notifId,
      'text': replyText.trim(),
    }));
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
    ws.add(jsonEncode({
      'type': 'clipboard_push',
      'text': text,
    }));
    return true;
  }

  Future<void> _pullFromPhone({
    required String phoneIp,
    required String token,
    required String transferId,
    required String fileName,
    required int totalBytes,
    required String peerName,
  }) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    try {
      final req = await client.getUrl(
        Uri.parse('http://$phoneIp:${NotchPorts.androidServer}/pull/$transferId'),
      );
      req.headers.set(NotchHeaders.pairToken, token);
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
      final req = await client.postUrl(
        Uri.parse('http://$targetIp:${NotchPorts.androidServer}/upload'),
      );
      req.contentLength = totalBytes;
      req.headers.set(NotchHeaders.pairToken, target.pairToken);
      req.headers.set(NotchHeaders.deviceId, deviceId);
      req.headers.set(NotchHeaders.deviceName, Uri.encodeComponent(deviceName));
      req.headers.set(NotchHeaders.fileName, Uri.encodeComponent(fileName));
      req.headers.set(NotchHeaders.fileSize, totalBytes.toString());
      req.headers.set(NotchHeaders.transferId, transferId);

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
