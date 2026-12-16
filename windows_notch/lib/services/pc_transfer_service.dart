import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:flutter/foundation.dart';
import 'package:notch_shared/notch_protocol.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import 'win32_notch_helper.dart';

/// Manages offline Hotspot/LAN discovery, pairing, high-speed file streaming,
/// and firewall-proof WebSocket reverse-pull for Phone -> Laptop transfers.
class PcTransferService extends ChangeNotifier {
  static const _prefDeviceId = 'notch_pc_device_id';
  static const _prefPairToken = 'notch_pc_pair_token';
  static const _prefPairedDevices = 'notch_pc_paired_devices';
  static const _prefSaveDir = 'notch_pc_save_dir';

  late String deviceId;
  late String deviceName;
  late String pairToken;
  late String saveDirectory;

  final List<PairedDevice> pairedDevices = [];
  final Map<String, String> onlineDeviceIps = {}; // deviceId -> ip
  String? activeTargetDeviceId;

  TransferState? currentTransfer;
  HttpServer? _httpServer;
  RawDatagramSocket? _udpSocket;
  WebSocket? _phoneWs;
  String? _connectedWsIp;

  Timer? _discoveryTimer;
  Timer? _clearTransferTimer;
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

    await _startHttpServer();
    await _startUdpDiscovery();
    _startDiscoveryLoop();
    notifyListeners();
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
    _ensurePhoneWebSocket(ip, dev.pairToken);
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
      _ensurePhoneWebSocket(ip, peer.pairToken);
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
  }

  Future<void> _probePhones() async {
    // 1. Always probe Default Gateways (Android Hotspot AP IP is the Gateway!)
    final candidates = <String>{};
    final gateways = await Win32NotchHelper.getDefaultGatewayIps();
    candidates.addAll(gateways);

    // 2. Also probe last known IPs of paired devices
    for (final d in pairedDevices) {
      if (d.lastKnownIp != null) candidates.add(d.lastKnownIp!);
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

    // 4. Probe each candidate directly via HTTP /ping
    final seenOnline = <String, String>{};
    for (final ip in candidates) {
      try {
        final client = HttpClient()..connectionTimeout = const Duration(milliseconds: 800);
        final req = await client.getUrl(Uri.parse('http://$ip:${NotchPorts.androidServer}/ping'));
        final res = await req.close().timeout(const Duration(milliseconds: 900));
        if (res.statusCode == 200) {
          final body = await utf8.decoder.bind(res).join();
          final json = jsonDecode(body) as Map<String, dynamic>;
          if (json['app'] == 'notchdrop' && json['platform'] == 'android') {
            final phoneId = json['deviceId'] as String?;
            final phoneName = (json['name'] as String?) ?? 'Android Phone';
            if (phoneId != null) {
              _registerDiscoveredPhone(phoneId, phoneName, ip, notify: false);
              seenOnline[phoneId] = ip;
            }
          }
        }
        client.close();
      } catch (_) {}
    }

    // Update online map if changed
    if (!mapEquals(onlineDeviceIps, seenOnline)) {
      onlineDeviceIps
        ..clear()
        ..addAll(seenOnline);
      notifyListeners();
    }
  }

  /// Maintains an outbound WebSocket to the Android phone so even if Windows
  /// Firewall blocks incoming ports, Phone -> Laptop transfers pull outbound!
  Future<void> _ensurePhoneWebSocket(String phoneIp, String token) async {
    if (_phoneWs != null && _connectedWsIp == phoneIp) return;
    try {
      _phoneWs?.close();
    } catch (_) {}

    _connectedWsIp = phoneIp;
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
      _phoneWs = await WebSocket.connect(wsUrl.toString())
          .timeout(const Duration(seconds: 3));

      _phoneWs!.listen(
        (message) async {
          try {
            final data = jsonDecode(message as String) as Map<String, dynamic>;
            if (data['type'] == 'pull_request') {
              await _pullFromPhone(
                phoneIp: phoneIp,
                token: token,
                transferId: data['transferId'] as String,
                fileName: data['fileName'] as String,
                totalBytes: (data['fileSize'] as num?)?.toInt() ?? 0,
                peerName: (data['peerName'] as String?) ?? 'Android Phone',
              );
            }
          } catch (e) {
            debugPrint('WS message error: $e');
          }
        },
        onDone: () {
          _phoneWs = null;
          _connectedWsIp = null;
        },
        onError: (_) {
          _phoneWs = null;
          _connectedWsIp = null;
        },
      );
    } catch (_) {
      _phoneWs = null;
      _connectedWsIp = null;
    }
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
    _clearTransferTimer?.cancel();
    _httpServer?.close(force: true);
    _udpSocket?.close();
    _phoneWs?.close();
    super.dispose();
  }
}
