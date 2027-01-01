import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:notch_shared/notch_protocol.dart';
import 'package:notch_shared/notch_security.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

class ReceivedItem {
  final String fileName;
  final String path;
  final int sizeBytes;
  final DateTime timestamp;

  ReceivedItem({
    required this.fileName,
    required this.path,
    required this.sizeBytes,
    required this.timestamp,
  });

  Map<String, dynamic> toJson() => {
        'fileName': fileName,
        'path': path,
        'sizeBytes': sizeBytes,
        'timestamp': timestamp.toIso8601String(),
      };

  factory ReceivedItem.fromJson(Map<String, dynamic> json) => ReceivedItem(
        fileName: json['fileName'] as String,
        path: json['path'] as String,
        sizeBytes: (json['sizeBytes'] as num).toInt(),
        timestamp: DateTime.parse(json['timestamp'] as String),
      );
}

class AndroidTransferService extends ChangeNotifier {
  static const _prefDeviceId = 'notch_android_device_id';
  static const _prefPairedLaptops = 'notch_android_paired_laptops';
  static const _prefRecentItems = 'notch_android_recent_items';

  late String deviceId;
  String deviceName = 'Android Phone';
  late String saveDirectory;

  late final NotchGate _gate = NotchGate(selfId: () => deviceId, keysFor: _keysFor);
  final Map<WebSocket, NotchChannel> _channels = {};

  final List<PairedDevice> pairedLaptops = [];
  final List<ReceivedItem> recentItems = [];
  final Map<String, WebSocket> _laptopSockets = {};
  final Map<String, String> onlineLaptopIps = {}; // laptopId -> ip
  final Map<String, File> _pendingPullFiles = {};

  TransferState? currentTransfer;
  HttpServer? _httpServer;
  RawDatagramSocket? _udpSocket;
  final FlutterLocalNotificationsPlugin _notifications =
      FlutterLocalNotificationsPlugin();

  bool _initialized = false;

  bool get isLaptopConnected => onlineLaptopIps.isNotEmpty;

  PairedDevice? get activeLaptop {
    if (pairedLaptops.isEmpty) return null;
    for (final d in pairedLaptops) {
      if (onlineLaptopIps.containsKey(d.deviceId)) return d;
    }
    return pairedLaptops.first;
  }

  Future<void> init() async {
    if (_initialized) return;
    _initialized = true;

    final prefs = await SharedPreferences.getInstance();
    deviceId = prefs.getString(_prefDeviceId) ?? const Uuid().v4();
    await prefs.setString(_prefDeviceId, deviceId);

    try {
      final info = await DeviceInfoPlugin().androidInfo;
      final brand = info.brand.trim();
      final model = info.model.trim();
      deviceName = model.toLowerCase().startsWith(brand.toLowerCase())
          ? model
          : '$brand $model'.trim();
    } catch (_) {}

    await _resolveSaveDirectory();
    await _initNotifications();

    final rawLaptops = prefs.getString(_prefPairedLaptops);
    if (rawLaptops != null) {
      try {
        final list = jsonDecode(rawLaptops) as List<dynamic>;
        for (final item in list) {
          final d = PairedDevice.fromJson(item as Map<String, dynamic>);
          // Older versions gave every laptop the same public key. Those must pair again.
          if (isPairKey(d.pairToken)) pairedLaptops.add(d);
        }
      } catch (_) {}
    }
    await _shareKeysWithNative();

    final rawRecent = prefs.getString(_prefRecentItems);
    if (rawRecent != null) {
      try {
        final list = jsonDecode(rawRecent) as List<dynamic>;
        for (final item in list) {
          recentItems.add(ReceivedItem.fromJson(item as Map<String, dynamic>));
        }
      } catch (_) {}
    }

    await _startServer();
    await _startUdpResponder();
    _startNativeEventListener();
    notifyListeners();
  }

  void _startNativeEventListener() {
    _nativeEventSub?.cancel();
    _nativeEventSub = _eventChannel.receiveBroadcastStream().listen((raw) {
      if (raw is! Map) return;
      final event = Map<String, dynamic>.from(raw);
      if (event['type'] == 'battery') {
        lastBatteryLevel = (event['level'] as num?)?.toInt();
        lastBatteryCharging = (event['charging'] as bool?) ?? false;
      }
      event['deviceId'] = deviceId;
      event['deviceName'] = deviceName;
      _broadcastToLaptops(event);
    }, onError: (_) {});
  }

  void _broadcastToLaptops(Map<String, dynamic> payload) {
    for (final ws in _laptopSockets.values) {
      _tell(ws, payload);
    }
  }

  bool _tell(WebSocket ws, Map<String, dynamic> message) {
    final channel = _channels[ws];
    if (channel == null) return false;
    try {
      ws.add(channel.wrap(message));
      return true;
    } catch (_) {
      return false;
    }
  }

  Iterable<String> _keysFor(String laptopId) => [
        for (final d in pairedLaptops)
          if (d.deviceId == laptopId) d.pairToken,
      ];

  /// Gives the same keys to the native side, which sends alerts while this app is closed.
  Future<void> _shareKeysWithNative() async {
    try {
      await _mediaChannel.invokeMethod('setLaptops', {
        'deviceId': deviceId,
        'deviceName': deviceName,
        'keys': {for (final d in pairedLaptops) d.deviceId: d.pairToken},
      });
    } catch (_) {}
  }

  Future<void> _rememberLaptopIp(String laptopId, String ip) async {
    try {
      await _mediaChannel
          .invokeMethod('saveLaptopTarget', {'laptopId': laptopId, 'laptopIp': ip});
    } catch (_) {}
  }

  Future<void> _refuse(HttpRequest req) async {
    req.response.statusCode = HttpStatus.forbidden;
    await req.response.close();
  }

  Future<bool> isNotificationAccessEnabled() async {
    try {
      return await _mediaChannel.invokeMethod<bool>('isNotificationAccessEnabled') ??
          false;
    } catch (_) {
      return false;
    }
  }

  Future<void> openNotificationAccessSettings() async {
    try {
      await _mediaChannel.invokeMethod('openNotificationAccessSettings');
    } catch (_) {}
  }

  void sendClipboardToLaptop(String text) {
    if (text.trim().isEmpty) return;
    _broadcastToLaptops({
      'type': 'clipboard_push',
      'deviceId': deviceId,
      'deviceName': deviceName,
      'text': text,
    });
  }

  Future<void> _resolveSaveDirectory() async {
    const publicDownloads = '/storage/emulated/0/Download/Nova Drop';
    try {
      final dir = Directory(publicDownloads);
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      // Test write access
      final probe = File(p.join(publicDownloads, '.probe'));
      await probe.writeAsString('ok');
      await probe.delete();
      saveDirectory = publicDownloads;
      return;
    } catch (_) {}

    final ext = await getExternalStorageDirectory();
    saveDirectory = p.join(ext?.path ?? '/data/user/0', 'Nova Drop');
    await Directory(saveDirectory).create(recursive: true);
  }

  Future<void> _initNotifications() async {
    const androidInit = AndroidInitializationSettings('@mipmap/ic_launcher');
    await _notifications.initialize(
      settings: const InitializationSettings(android: androidInit),
    );
  }

  Future<void> _showReceivedNotification(String fileName, int sizeBytes) async {
    const androidDetails = AndroidNotificationDetails(
      'notchdrop_transfers',
      'File Transfers',
      channelDescription: 'Notifications for files dropped from your Windows laptop',
      importance: Importance.high,
      priority: Priority.high,
    );
    await _notifications.show(
      id: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      title: 'Received from Laptop',
      body: '$fileName (${formatBytes(sizeBytes)}) saved to Nova Drop',
      notificationDetails: const NotificationDetails(android: androidDetails),
    );
  }

  Future<void> _startServer() async {
    try {
      _httpServer = await HttpServer.bind(
        InternetAddress.anyIPv4,
        NotchPorts.androidServer,
        shared: true,
      );
      _httpServer!.listen(_handleRequest);
    } catch (e) {
      debugPrint('Android HTTP server error: $e');
    }
  }

  Future<void> _handleRequest(HttpRequest req) async {
    try {
      if (req.method == 'GET' && req.uri.path == '/ping') {
        req.response
          ..statusCode = HttpStatus.ok
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({
            'app': 'notchdrop',
            'v': notchProtocolVersion,
            'platform': 'android',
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

      if (req.uri.path == '/ws' && WebSocketTransformer.isUpgradeRequest(req)) {
        final session = _gate.checkRequest(req);
        final laptopId = req.headers.value(NotchHeaders.deviceId);
        if (session == null) return _refuse(req);
        final laptopPort = int.tryParse(req.uri.queryParameters['port'] ?? '') ??
            NotchPorts.windowsServer;
        final remoteIp =
            (req.connectionInfo?.remoteAddress.address ?? '').replaceFirst('::ffff:', '');

        final ws = await WebSocketTransformer.upgrade(req);
        if (laptopId != null) {
          final channel = NotchChannel(session, isServer: true);
          _channels[ws] = channel;
          _laptopSockets[laptopId] = ws;
          onlineLaptopIps[laptopId] = remoteIp;
          unawaited(_rememberLaptopIp(laptopId, remoteIp));
          for (final d in pairedLaptops) {
            if (d.deviceId != laptopId) continue;
            d.lastKnownIp = remoteIp;
            d.lastKnownPort = laptopPort;
          }
          void forget() {
            _channels.remove(ws);
            // A newer socket from the same laptop stays.
            if (!identical(_laptopSockets[laptopId], ws)) return;
            _laptopSockets.remove(laptopId);
            onlineLaptopIps.remove(laptopId);
            notifyListeners();
          }

          notifyListeners();

          if (lastBatteryLevel != null) {
            _tell(ws, {
              'type': 'battery',
              'deviceId': deviceId,
              'deviceName': deviceName,
              'level': lastBatteryLevel,
              'charging': lastBatteryCharging,
            });
          }

          ws.listen(
            (msg) async {
              final Map<String, dynamic> data;
              try {
                data = channel.unwrap(msg);
              } catch (_) {
                // Changed, repeated or foreign: this conversation cannot be trusted any more.
                await ws.close();
                return;
              }
              try {
                if (data['type'] == 'reply_notification') {
                  final notifId = data['notifId'] as String?;
                  final text = data['text'] as String?;
                  if (notifId != null && text != null && text.isNotEmpty) {
                    await _mediaChannel.invokeMethod('replyToNotification', {
                      'notifId': notifId,
                      'text': text,
                    });
                  }
                } else if (data['type'] == 'clipboard_push') {
                  final text = data['text'] as String?;
                  if (text != null && text.isNotEmpty) {
                    await Clipboard.setData(ClipboardData(text: text));
                  }
                }
              } catch (_) {}
            },
            onDone: forget,
            onError: (_) => forget(),
          );
        }
        return;
      }

      if (req.method == 'GET' && req.uri.path.startsWith('/pull/')) {
        if (_gate.checkRequest(req) == null) return _refuse(req);
        final transferId = req.uri.path.replaceFirst('/pull/', '');
        final file = _pendingPullFiles.remove(transferId);
        if (file == null || !await file.exists()) {
          req.response
            ..statusCode = HttpStatus.notFound
            ..close();
          return;
        }
        req.response.statusCode = HttpStatus.ok;
        req.response.contentLength = await file.length();
        await req.response.addStream(file.openRead());
        await req.response.close();
        return;
      }

      if (req.method == 'POST' && req.uri.path == '/upload') {
        if (_gate.checkRequest(req, signed: uploadSigned) == null) return _refuse(req);

        final fileName =
            Uri.decodeComponent(req.headers.value(NotchHeaders.fileName) ?? 'file');
        final totalBytes =
            int.tryParse(req.headers.value(NotchHeaders.fileSize) ?? '0') ?? 0;
        final transferId =
            req.headers.value(NotchHeaders.transferId) ?? const Uuid().v4();
        final peerName =
            Uri.decodeComponent(req.headers.value(NotchHeaders.deviceName) ?? 'Laptop');

        await _receiveStreamToDisk(
          stream: req,
          transferId: transferId,
          fileName: fileName,
          totalBytes: totalBytes,
          peerName: peerName,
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

  static const _mediaChannel = MethodChannel('notchdrop/media');
  static const _eventChannel = EventChannel('notchdrop/events');
  static const _imageExts = {'.jpg', '.jpeg', '.png', '.webp', '.gif', '.heic', '.bmp'};
  static const _videoExts = {'.mp4', '.mov', '.mkv', '.webm', '.avi', '.3gp'};
  StreamSubscription<dynamic>? _nativeEventSub;
  int? lastBatteryLevel;
  bool lastBatteryCharging = false;

  Future<String> _resolveTargetDirForFile(String fileName) async {
    final ext = p.extension(fileName).toLowerCase();
    String subDir = '/storage/emulated/0/Download/Nova Drop';
    if (_imageExts.contains(ext)) {
      subDir = '/storage/emulated/0/Pictures/Nova Drop';
    } else if (_videoExts.contains(ext)) {
      subDir = '/storage/emulated/0/Movies/Nova Drop';
    }

    try {
      final dir = Directory(subDir);
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      final probe = File(p.join(subDir, '.probe'));
      await probe.writeAsString('ok');
      await probe.delete();
      return subDir;
    } catch (_) {
      return saveDirectory;
    }
  }

  Future<void> _scanMediaFile(String path) async {
    try {
      await _mediaChannel.invokeMethod('scanFile', {'path': path});
    } catch (_) {}
  }

  Future<void> _receiveStreamToDisk({
    required Stream<List<int>> stream,
    required String transferId,
    required String fileName,
    required int totalBytes,
    required String peerName,
  }) async {
    await _resolveSaveDirectory();
    final destDir = await _resolveTargetDirForFile(fileName);
    final targetPath = await uniqueSavePath(destDir, fileName);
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

      recentItems.insert(
        0,
        ReceivedItem(
          fileName: p.basename(targetPath),
          path: targetPath,
          sizeBytes: received,
          timestamp: DateTime.now(),
        ),
      );
      if (recentItems.length > 30) {
        recentItems.removeRange(30, recentItems.length);
      }
      await _saveRecentItems();
      await _scanMediaFile(targetPath);
      await _showReceivedNotification(p.basename(targetPath), received);
      notifyListeners();
    } catch (e) {
      await sink.close();
      currentTransfer = currentTransfer?.copyWith(
        status: TransferStatus.failed,
        error: e.toString(),
      );
      notifyListeners();
    }
  }

  Future<void> _startUdpResponder() async {
    try {
      _udpSocket = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        NotchPorts.udpDiscovery,
        reuseAddress: true,
      );
      _udpSocket!.listen((event) {
        if (event == RawSocketEvent.read) {
          final dg = _udpSocket!.receive();
          if (dg == null) return;
          try {
            final msg = jsonDecode(utf8.decode(dg.data)) as Map<String, dynamic>;
            if (msg['app'] == 'notchdrop' && msg['platform'] == 'windows') {
              final laptopId = msg['deviceId'] as String?;
              final laptopPort = (msg['port'] as num?)?.toInt() ?? NotchPorts.windowsServer;
              if (laptopId != null) {
                final ip = dg.address.address;
                unawaited(_checkLaptop(laptopId, ip, laptopPort));
              }
              final reply = utf8.encode(jsonEncode({
                'app': 'notchdrop',
                'platform': 'android',
                'deviceId': deviceId,
                'name': deviceName,
                'port': NotchPorts.androidServer,
              }));
              _udpSocket!.send(reply, dg.address, NotchPorts.udpDiscovery);
            }
          } catch (_) {}
        }
      });
    } catch (_) {}
  }

  final Set<String> _checking = {};

  /// Anybody can announce a laptop's name on the network. It counts as online only after
  /// it has proved that it holds the key.
  Future<void> _checkLaptop(String laptopId, String ip, int port) async {
    if (!isDeviceId(laptopId) || _keysFor(laptopId).isEmpty) return;
    if (onlineLaptopIps[laptopId] == ip || !_checking.add(laptopId)) return;
    final client = HttpClient()..connectionTimeout = const Duration(milliseconds: 1200);
    try {
      if (await _helloToLaptop(client, laptopId, ip, port) == null) return;
      for (final d in pairedLaptops) {
        if (d.deviceId != laptopId) continue;
        d.lastKnownIp = ip;
        d.lastKnownPort = port;
      }
      onlineLaptopIps[laptopId] = ip;
      unawaited(_rememberLaptopIp(laptopId, ip));
      notifyListeners();
    } finally {
      _checking.remove(laptopId);
      client.close(force: true);
    }
  }

  Future<NotchSession?> _helloToLaptop(
          HttpClient client, String laptopId, String ip, int port) =>
      sayHello(client,
          host: ip, port: port, selfId: deviceId, peerId: laptopId, keys: _keysFor(laptopId));

  /// Pairs this Android phone with the Windows Laptop using the scanned QR JSON.
  Future<String?> pairFromQrJson(String rawJson) async {
    try {
      final data = jsonDecode(rawJson) as Map<String, dynamic>;
      if (data['app'] != 'notchdrop') return 'This is not a Nova Drop QR code.';
      if (data['v'] != notchProtocolVersion) {
        return 'Nova Drop on the laptop is another version. Update both apps, then scan again.';
      }

      final laptopId = data['deviceId'] as String;
      final laptopName = (data['name'] as String?) ?? 'Windows Laptop';
      final key = data['key'];
      if (!isPairKey(key) || !isDeviceId(laptopId)) return 'This QR code is damaged.';
      final port = (data['port'] as num?)?.toInt() ?? NotchPorts.windowsServer;
      final ips = (data['ips'] as List<dynamic>).cast<String>();

      // Keep the key first: if Windows Firewall blocks the phone, the laptop comes to
      // the phone by itself and proves the same key there.
      final peer = PairedDevice(
        deviceId: laptopId,
        name: laptopName,
        pairToken: key as String,
        platform: 'windows',
        lastKnownIp: ips.isNotEmpty ? ips.first : null,
        lastKnownPort: port,
      );
      pairedLaptops.removeWhere((d) => d.deviceId == laptopId);
      pairedLaptops.add(peer);
      onlineLaptopIps.remove(laptopId);
      unawaited(_laptopSockets.remove(laptopId)?.close());
      await _saveLaptops();
      await _shareKeysWithNative();

      String? workingIp;
      for (final ip in ips) {
        final client = HttpClient()..connectionTimeout = const Duration(seconds: 2);
        try {
          final session = await _helloToLaptop(client, laptopId, ip, port);
          if (session == null) continue;
          final req = await client.postUrl(Uri.parse('http://$ip:$port/pair'));
          req.headers.set(NotchHeaders.deviceName, Uri.encodeComponent(deviceName));
          signRequest(req, session, deviceId, signed: const [NotchHeaders.deviceName]);
          final res = await req.close().timeout(const Duration(seconds: 2));
          if (res.statusCode == 200) {
            workingIp = ip;
            break;
          }
        } catch (_) {
        } finally {
          client.close(force: true);
        }
      }
      if (workingIp != null) {
        onlineLaptopIps[laptopId] = workingIp;
        peer.lastKnownIp = workingIp;
        unawaited(_rememberLaptopIp(laptopId, workingIp));
        await _saveLaptops();
      }
      notifyListeners();
      return null; // success
    } catch (e) {
      return 'Pairing failed: $e';
    }
  }

  /// Sends one or more files from Android Phone -> Windows Laptop Notch.
  Future<void> sendFilesToLaptop(List<String> paths) async {
    final target = activeLaptop;
    if (target == null) {
      _setError('No laptop paired. Scan Laptop Notch QR first.');
      return;
    }

    for (final path in paths) {
      final file = File(path);
      if (!await file.exists()) continue;
      await _sendSingleFileToLaptop(file, target);
    }
  }

  Future<void> _sendSingleFileToLaptop(File file, PairedDevice target) async {
    final fileName = p.basename(file.path);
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

    final targetIp = onlineLaptopIps[target.deviceId] ?? target.lastKnownIp;
    final targetPort = target.lastKnownPort ?? NotchPorts.windowsServer;

    // 1. Try direct HTTP POST to Laptop :48902 (short timeout for VPN/Firewall fallback)
    if (targetIp != null && targetIp.isNotEmpty) {
      try {
        final client = HttpClient()..connectionTimeout = const Duration(milliseconds: 1200);
        final session = await _helloToLaptop(client, target.deviceId, targetIp, targetPort);
        if (session == null) throw const HttpException('No direct way to the laptop');
        final req = await client.postUrl(
          Uri.parse('http://$targetIp:$targetPort/upload'),
        );
        req.contentLength = totalBytes;
        req.headers.set(NotchHeaders.deviceName, Uri.encodeComponent(deviceName));
        req.headers.set(NotchHeaders.fileName, Uri.encodeComponent(fileName));
        req.headers.set(NotchHeaders.fileSize, totalBytes.toString());
        req.headers.set(NotchHeaders.transferId, transferId);
        signRequest(req, session, deviceId, signed: uploadSigned);

        final sw = Stopwatch()..start();
        var sent = 0;
        var lastNotifyMs = 0;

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
        client.close();

        if (res.statusCode == 200) {
          final totalSec = (sw.elapsedMilliseconds / 1000.0).clamp(0.01, 999999.0);
          currentTransfer = currentTransfer?.copyWith(
            transferredBytes: totalBytes,
            speedBytesPerSec: totalBytes / totalSec,
            status: TransferStatus.completed,
          );
          notifyListeners();
          return;
        }
      } catch (_) {
        // Direct push blocked by Windows Firewall -> fallback to WebSocket Pull!
      }
    }

    // 2. Firewall-proof Fallback: Ask Laptop to pull outbound via open WebSocket
    final ws = _laptopSockets[target.deviceId];
    if (ws != null) {
      _pendingPullFiles[transferId] = file;
      _tell(ws, {
        'type': 'pull_request',
        'transferId': transferId,
        'fileName': fileName,
        'fileSize': totalBytes,
        'peerName': deviceName,
      });
      currentTransfer = currentTransfer?.copyWith(
        status: TransferStatus.completed,
        transferredBytes: totalBytes,
      );
      notifyListeners();
    } else {
      _setError('Laptop not connected. Turn on Hotspot & open Nova Drop on PC.');
    }
  }

  void _setError(String msg) {
    currentTransfer = TransferState(
      id: 'err',
      fileName: 'Notice',
      totalBytes: 0,
      transferredBytes: 0,
      speedBytesPerSec: 0,
      direction: TransferDirection.outgoing,
      status: TransferStatus.failed,
      peerName: '',
      error: msg,
    );
    notifyListeners();
  }

  Future<void> _saveLaptops() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _prefPairedLaptops,
      jsonEncode(pairedLaptops.map((e) => e.toJson()).toList()),
    );
  }

  Future<void> _saveRecentItems() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _prefRecentItems,
      jsonEncode(recentItems.map((e) => e.toJson()).toList()),
    );
  }
}
