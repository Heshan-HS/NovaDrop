import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:notch_shared/notch_protocol.dart';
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
          pairedLaptops.add(PairedDevice.fromJson(item as Map<String, dynamic>));
        }
      } catch (_) {}
    }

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
    final encoded = jsonEncode(payload);
    for (final ws in _laptopSockets.values) {
      try {
        ws.add(encoded);
      } catch (_) {}
    }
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
        final reportedLaptopIp = req.headers.value('x-laptop-ip') ??
            req.connectionInfo?.remoteAddress.address ??
            '';
        final cleanIp = reportedLaptopIp.replaceFirst('::ffff:', '');
        if (cleanIp.isNotEmpty && !cleanIp.startsWith('127.')) {
          try {
            await _mediaChannel.invokeMethod('saveLaptopTarget', {
              'laptopIp': cleanIp,
              'deviceId': deviceId,
              'deviceName': deviceName,
            });
          } catch (_) {}
        }
        req.response
          ..statusCode = HttpStatus.ok
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({
            'app': 'notchdrop',
            'platform': 'android',
            'deviceId': deviceId,
            'name': deviceName,
          }))
          ..close();
        return;
      }

      if (req.method == 'GET' && req.uri.path == '/events') {
        final token = req.headers.value(NotchHeaders.pairToken);
        if (!_isAuthorizedToken(token, null)) {
          req.response
            ..statusCode = HttpStatus.forbidden
            ..close();
          return;
        }
        final since = int.tryParse(req.uri.queryParameters['since'] ?? '0') ?? 0;
        List<dynamic> events = [];
        try {
          events = await _mediaChannel.invokeMethod<List<dynamic>>(
                'getEventsSince',
                {'since': since},
              ) ??
              [];
        } catch (_) {}
        req.response
          ..statusCode = HttpStatus.ok
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({'events': events}))
          ..close();
        return;
      }

      if (req.uri.path == '/ws' && WebSocketTransformer.isUpgradeRequest(req)) {
        final token = req.uri.queryParameters['token'];
        final laptopId = req.uri.queryParameters['deviceId'];
        final laptopName = req.uri.queryParameters['name'] ?? 'Windows Laptop';
        final laptopPort = int.tryParse(req.uri.queryParameters['port'] ?? '') ??
            NotchPorts.windowsServer;
        final reportedIp = req.uri.queryParameters['ip'];
        final remoteIp = (reportedIp != null && reportedIp.isNotEmpty)
            ? reportedIp
            : (req.connectionInfo?.remoteAddress.address ?? '');

        if (!_isAuthorizedToken(token, laptopId)) {
          req.response
            ..statusCode = HttpStatus.forbidden
            ..close();
          return;
        }

        final ws = await WebSocketTransformer.upgrade(req);
        if (laptopId != null) {
          _laptopSockets[laptopId] = ws;
          final rawSocketIp = req.connectionInfo?.remoteAddress.address ?? '';
          final socketIp = rawSocketIp.replaceFirst('::ffff:', '');
          final cleanRemoteIp = remoteIp.replaceFirst('::ffff:', '');
          final targetPushIp = socketIp.isNotEmpty ? socketIp : cleanRemoteIp;
          onlineLaptopIps[laptopId] = targetPushIp;
          try {
            await _mediaChannel.invokeMethod('saveLaptopTarget', {
              'laptopIp': targetPushIp,
              'deviceId': deviceId,
              'deviceName': deviceName,
            });
          } catch (_) {}
          final idx = pairedLaptops.indexWhere((d) => d.deviceId == laptopId);
          if (idx >= 0) {
            pairedLaptops[idx].lastKnownIp = remoteIp;
            pairedLaptops[idx].lastKnownPort = laptopPort;
          } else {
            pairedLaptops.add(PairedDevice(
              deviceId: laptopId,
              name: laptopName,
              pairToken: token!,
              platform: 'windows',
              lastKnownIp: remoteIp,
              lastKnownPort: laptopPort,
            ));
            await _saveLaptops();
          }
          notifyListeners();

          if (lastBatteryLevel != null) {
            ws.add(jsonEncode({
              'type': 'battery',
              'deviceId': deviceId,
              'deviceName': deviceName,
              'level': lastBatteryLevel,
              'charging': lastBatteryCharging,
            }));
          }

          ws.listen(
            (msg) async {
              try {
                final data = jsonDecode(msg as String) as Map<String, dynamic>;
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
            onDone: () {
              _laptopSockets.remove(laptopId);
              onlineLaptopIps.remove(laptopId);
              notifyListeners();
            },
            onError: (_) {
              _laptopSockets.remove(laptopId);
              onlineLaptopIps.remove(laptopId);
              notifyListeners();
            },
          );
        }
        return;
      }

      if (req.method == 'GET' && req.uri.path.startsWith('/pull/')) {
        final token = req.headers.value(NotchHeaders.pairToken);
        if (!_isAuthorizedToken(token, null)) {
          req.response
            ..statusCode = HttpStatus.forbidden
            ..close();
          return;
        }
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
        final token = req.headers.value(NotchHeaders.pairToken);
        final senderId = req.headers.value(NotchHeaders.deviceId);
        if (!_isAuthorizedToken(token, senderId)) {
          req.response
            ..statusCode = HttpStatus.forbidden
            ..write('Unauthorized')
            ..close();
          return;
        }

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

  bool _isAuthorizedToken(String? token, String? deviceId) {
    if (token == null || token.isEmpty) return false;
    if (token == NotchPorts.lanKey) return true;
    for (final d in pairedLaptops) {
      if ((deviceId == null || d.deviceId == deviceId) && d.pairToken == token) {
        return true;
      }
    }
    return false;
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
              final laptopName = (msg['name'] as String?) ?? 'Windows Laptop';
              final laptopPort = (msg['port'] as num?)?.toInt() ?? NotchPorts.windowsServer;
              if (laptopId != null) {
                final ip = dg.address.address;
                _autoRegisterLaptop(laptopId, laptopName, ip, laptopPort);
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

  void _autoRegisterLaptop(
    String laptopId,
    String laptopName,
    String ip,
    int port,
  ) {
    final idx = pairedLaptops.indexWhere((d) => d.deviceId == laptopId);
    if (idx >= 0) {
      pairedLaptops[idx].lastKnownIp = ip;
      pairedLaptops[idx].lastKnownPort = port;
    } else {
      pairedLaptops.add(PairedDevice(
        deviceId: laptopId,
        name: laptopName,
        pairToken: NotchPorts.lanKey,
        platform: 'windows',
        lastKnownIp: ip,
        lastKnownPort: port,
      ));
      _saveLaptops();
    }
    onlineLaptopIps[laptopId] = ip;
    notifyListeners();
  }

  /// Pairs this Android phone with the Windows Laptop using the scanned QR JSON.
  Future<String?> pairFromQrJson(String rawJson) async {
    try {
      final data = jsonDecode(rawJson) as Map<String, dynamic>;
      if (data['app'] != 'notchdrop') return 'Invalid NotchDrop QR code.';

      final laptopId = data['deviceId'] as String;
      final laptopName = (data['name'] as String?) ?? 'Windows Laptop';
      final token = data['token'] as String;
      final port = (data['port'] as num?)?.toInt() ?? NotchPorts.windowsServer;
      final ips = (data['ips'] as List<dynamic>).cast<String>();

      String? workingIp;
      for (final ip in ips) {
        try {
          final client = HttpClient()..connectionTimeout = const Duration(seconds: 2);
          final req = await client.postUrl(Uri.parse('http://$ip:$port/pair'));
          req.headers.contentType = ContentType.json;
          req.write(jsonEncode({
            'deviceId': deviceId,
            'name': deviceName,
            'token': token,
          }));
          final res = await req.close().timeout(const Duration(seconds: 2));
          if (res.statusCode == 200) {
            workingIp = ip;
            client.close();
            break;
          }
          client.close();
        } catch (_) {}
      }

      // Even if Windows Firewall blocks :48902 during /pair, save pairing locally
      // so Laptop's outbound Gateway probe (:48900) connects automatically!
      final peer = PairedDevice(
        deviceId: laptopId,
        name: laptopName,
        pairToken: token,
        platform: 'windows',
        lastKnownIp: workingIp ?? (ips.isNotEmpty ? ips.first : null),
        lastKnownPort: port,
      );
      final idx = pairedLaptops.indexWhere((d) => d.deviceId == laptopId);
      if (idx >= 0) {
        pairedLaptops[idx] = peer;
      } else {
        pairedLaptops.add(peer);
      }
      if (workingIp != null) {
        onlineLaptopIps[laptopId] = workingIp;
      }
      await _saveLaptops();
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
        final req = await client.postUrl(
          Uri.parse('http://$targetIp:$targetPort/upload'),
        );
        req.contentLength = totalBytes;
        req.headers.set(NotchHeaders.pairToken, target.pairToken);
        req.headers.set(NotchHeaders.deviceId, deviceId);
        req.headers.set(NotchHeaders.deviceName, Uri.encodeComponent(deviceName));
        req.headers.set(NotchHeaders.fileName, Uri.encodeComponent(fileName));
        req.headers.set(NotchHeaders.fileSize, totalBytes.toString());
        req.headers.set(NotchHeaders.transferId, transferId);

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
      ws.add(jsonEncode({
        'type': 'pull_request',
        'transferId': transferId,
        'fileName': fileName,
        'fileSize': totalBytes,
        'peerName': deviceName,
      }));
      currentTransfer = currentTransfer?.copyWith(
        status: TransferStatus.completed,
        transferredBytes: totalBytes,
      );
      notifyListeners();
    } else {
      _setError('Laptop not connected. Turn on Hotspot & open NotchDrop on PC.');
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
