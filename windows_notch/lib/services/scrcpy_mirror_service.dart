import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'win32_notch_helper.dart';

/// Manages launching and closing scrcpy phone screen mirroring from the Nova Drop Notch.
/// Uses ProcessStartMode.detached on Windows so Dart does NOT pass SW_HIDE to SDL3!
class ScrcpyMirrorService extends ChangeNotifier {
  bool _isMirroring = false;
  bool isStarting = false;
  String? lastError;
  String? _lastPrewarmedIp;
  bool _isRefreshingAdb = false;
  DateTime _lastRefreshAt = DateTime.fromMillisecondsSinceEpoch(0);
  String? connectedAdbDeviceName;
  Timer? _watchTimer;
  Timer? _keyTimer;
  String? _activeAdbPath;
  String? _activeSerial;
  int _screenW = 1080;
  int _screenH = 2400;
  DateTime _lastSwipeAt = DateTime.fromMillisecondsSinceEpoch(0);

  bool get isMirroring => _isMirroring;

  Future<String?> _findRealScrcpyExe() async {
    final localAppData = Platform.environment['LOCALAPPDATA'] ?? '';

    final pkgDir = Directory(p.join(localAppData, 'Microsoft', 'WinGet', 'Packages'));
    if (pkgDir.existsSync()) {
      for (final entity in pkgDir.listSync()) {
        if (entity is Directory && entity.path.toLowerCase().contains('scrcpy')) {
          for (final f in entity.listSync(recursive: true)) {
            if (f is File && p.basename(f.path).toLowerCase() == 'scrcpy.exe') {
              return f.path;
            }
          }
        }
      }
    }

    for (final candidate in [
      r'C:\scrcpy\scrcpy.exe',
      p.join(localAppData, 'Microsoft', 'WinGet', 'Links', 'scrcpy.exe'),
    ]) {
      if (File(candidate).existsSync()) return candidate;
    }

    try {
      final res = await Process.run('where', ['scrcpy.exe']);
      if (res.exitCode == 0) {
        final first = (res.stdout as String).trim().split('\n').first.trim();
        if (first.isNotEmpty && File(first).existsSync()) return first;
      }
    } catch (_) {}
    return null;
  }

  Future<String?> _findAdbExe(String scrcpyPath) async {
    final localAppData = Platform.environment['LOCALAPPDATA'] ?? '';
    for (final candidate in [
      p.join(p.dirname(scrcpyPath), 'adb.exe'),
      r'C:\Android\Sdk\platform-tools\adb.exe',
      p.join(localAppData, 'Android', 'Sdk', 'platform-tools', 'adb.exe'),
    ]) {
      if (File(candidate).existsSync()) return candidate;
    }
    try {
      final res = await Process.run('where', ['adb.exe']);
      if (res.exitCode == 0) {
        final first = (res.stdout as String).trim().split('\n').first.trim();
        if (first.isNotEmpty && File(first).existsSync()) return first;
      }
    } catch (_) {}
    return null;
  }

  /// Silently checks connected ADB devices (for Notch pill name) & prewarms wireless ADB.
  Future<void> refreshAdbStatus({String? phoneIp}) async {
    if (_isRefreshingAdb) return;
    final now = DateTime.now();
    final ipChanged = phoneIp != null && phoneIp != _lastPrewarmedIp;
    if (!ipChanged && now.difference(_lastRefreshAt).inSeconds < 12) return;
    _isRefreshingAdb = true;
    _lastRefreshAt = now;
    try {
      final scrcpyPath = await _findRealScrcpyExe();
      final adbPath = await _findAdbExe(scrcpyPath ?? '');
      if (adbPath == null) return;

      final devRes = await Process.run(adbPath, ['devices', '-l'])
          .timeout(const Duration(seconds: 3));
      final lines = (devRes.stdout as String).split('\n').skip(1);
      String? foundModel;
      for (final line in lines) {
        final t = line.trim();
        if (t.isEmpty) continue;
        final serial = t.split(RegExp(r'\s+')).first;
        if (t.contains('offline')) {
          await Process.run(adbPath, ['disconnect', serial])
              .timeout(const Duration(seconds: 2));
        } else if (t.contains(' device ')) {
          final modelMatch = RegExp(r'model:(\S+)').firstMatch(t);
          foundModel = modelMatch?.group(1)?.replaceAll('_', ' ') ?? serial;
          if (!serial.contains(':')) {
            await Process.run(adbPath, ['-s', serial, 'tcpip', '5555'])
                .timeout(const Duration(seconds: 3));
          }
          break;
        }
      }
      if (foundModel != connectedAdbDeviceName) {
        connectedAdbDeviceName = foundModel;
        notifyListeners();
      }
      if (ipChanged) {
        _lastPrewarmedIp = phoneIp;
        await Process.run(adbPath, ['connect', '$phoneIp:5555'])
            .timeout(const Duration(seconds: 2));
      }
    } catch (_) {
    } finally {
      _isRefreshingAdb = false;
    }
  }

  Future<void> prewarmWirelessAdb(String phoneIp) =>
      refreshAdbStatus(phoneIp: phoneIp);

  Future<void> toggleMirror({String? phoneHotspotIp}) async {
    if (_isMirroring) {
      await stopMirror();
      return;
    }
    await startMirror(phoneHotspotIp: phoneHotspotIp);
  }

  Future<void> startMirror({String? phoneHotspotIp}) async {
    if (_isMirroring || isStarting) return;
    isStarting = true;
    lastError = null;
    notifyListeners();

    try {
      final scrcpyPath = await _findRealScrcpyExe();
      if (scrcpyPath == null) {
        lastError = 'scrcpy not found. Install via: winget install Genymobile.scrcpy';
        return;
      }

      final adbPath = await _findAdbExe(scrcpyPath);
      String? targetSerial;

      if (adbPath != null) {
        await Process.run(adbPath, ['start-server']);
        final devRes = await Process.run(adbPath, ['devices']);
        final lines = (devRes.stdout as String).split('\n');
        final connected = <String>[];
        bool hasUnauthorized = false;

        for (final line in lines.skip(1)) {
          final trimmed = line.trim();
          if (trimmed.isEmpty) continue;
          final serial = trimmed.split(RegExp(r'\s+')).first;
          if (trimmed.contains('unauthorized')) {
            hasUnauthorized = true;
          } else if (trimmed.contains('offline')) {
            await Process.run(adbPath, ['disconnect', serial]);
          } else if (trimmed.endsWith('\tdevice') || trimmed.endsWith(' device')) {
            connected.add(serial);
          }
        }

        if (hasUnauthorized && connected.isEmpty) {
          lastError = 'Tap "Allow USB Debugging" on your phone screen, then try again.';
          return;
        }

        final usb = connected.where((s) => !s.contains(':')).toList();
        if (usb.isNotEmpty) {
          targetSerial = usb.first;
        } else {
          final candidateIps = <String>{
            ...await Win32NotchHelper.getDefaultGatewayIps(),
            if (phoneHotspotIp != null && phoneHotspotIp.isNotEmpty) phoneHotspotIp,
          };
          for (final ip in candidateIps) {
            try {
              final conn = await Process.run(adbPath, ['connect', '$ip:5555'])
                  .timeout(const Duration(seconds: 2));
              final out = (conn.stdout as String).toLowerCase();
              if (out.contains('connected') || out.contains('already connected')) {
                targetSerial = '$ip:5555';
                break;
              }
            } catch (_) {}
          }
          if (targetSerial == null && connected.isNotEmpty) {
            targetSerial = connected.first;
          }
        }

        if (targetSerial == null) {
          lastError =
              'No phone detected by ADB. Set USB to "File Transfer", enable USB Debugging, & tap Allow.';
          return;
        }
      }

      // Kill any stale hidden scrcpy process before starting a visible one
      await Process.run('taskkill', ['/F', '/IM', 'scrcpy.exe']);

      await _fetchPhoneScreenSize(adbPath, targetSerial);
      final work = Win32NotchHelper.getWorkArea();
      final topMargin = (work.height * 0.035).round();
      final bottomMargin = (work.height * 0.035).round();
      final rightMargin = (work.width * 0.015).round();
      final winH = (work.height - topMargin - bottomMargin).clamp(480, 2000);
      final aspect = _screenH > 0 ? (_screenW / _screenH) : 0.45;
      final winW = (winH * aspect).round();
      final winX = work.left + work.width - winW - rightMargin;
      final winY = work.top + topMargin;

      bool isKirinOrHuawei = false;
      if (adbPath != null && targetSerial != null) {
        try {
          final prop = await Process.run(adbPath, [
            '-s',
            targetSerial,
            'shell',
            'getprop ro.board.platform; getprop ro.product.manufacturer',
          ]).timeout(const Duration(seconds: 2));
          final pOut = (prop.stdout as String).toLowerCase();
          if (pOut.contains('kirin') || pOut.contains('huawei')) {
            isKirinOrHuawei = true;
          }
        } catch (_) {}
      }

      final args = <String>[
        if (targetSerial != null) ...['-s', targetSerial],
        '--window-title=NovaDropMirror',
        '--window-x=$winX',
        '--window-y=$winY',
        '--window-height=$winH',
        if (isKirinOrHuawei) ...[
          '--video-codec=h264',
          '--video-encoder=c2.android.avc.encoder',
          '--max-size=800',
          '--max-fps=30',
          '--video-bit-rate=2M',
        ] else ...[
          '--max-size=1024',
          '--video-bit-rate=4M',
        ],
        '--no-audio',
        '--stay-awake',
      ];

      // Generate a self-contained VBS launcher with explicit CurrentDirectory & full scrcpy.exe path.
      // Launches scrcpy with ZERO CMD window and 100% visible NovaDropMirror SDL3 window!
      final scrcpyDir = p.dirname(scrcpyPath);
      final plainArgs = args.join(' ');
      final vbsContent =
          'Set sh = CreateObject("WScript.Shell")\r\n'
          'sh.CurrentDirectory = "$scrcpyDir"\r\n'
          'sh.Run Chr(34) & "$scrcpyPath" & Chr(34) & " $plainArgs", 0, False\r\n';
      final tempDir = Directory.systemTemp;
      final vbsFile = File(p.join(tempDir.path, 'novadrop_mirror.vbs'));
      await vbsFile.writeAsString(vbsContent);

      const wscriptPath = r'C:\Windows\System32\wscript.exe';
      await Process.run(wscriptPath, [vbsFile.path]);

      _isMirroring = true;
      _activeAdbPath = adbPath;
      _activeSerial = targetSerial;
      unawaited(_fetchPhoneScreenSize(adbPath, targetSerial));
      _startProcessWatcher();
      _startKeyboardSwipeWatcher();
    } catch (e) {
      lastError = 'Mirror error: $e';
      _isMirroring = false;
    } finally {
      isStarting = false;
      notifyListeners();
    }
  }

  Future<void> _fetchPhoneScreenSize(String? adbPath, String? serial) async {
    if (adbPath == null) return;
    try {
      final args = <String>[
        if (serial != null) ...['-s', serial],
        'shell',
        'wm',
        'size',
      ];
      final res = await Process.run(adbPath, args);
      final m = RegExp(r'(\d+)x(\d+)').firstMatch(res.stdout as String);
      if (m != null) {
        _screenW = int.parse(m.group(1)!);
        _screenH = int.parse(m.group(2)!);
      }
    } catch (_) {}
  }

  /// When NovaDropMirror is focused, Up/Down Arrows (or PageUp/PageDown) send
  /// real touch swipe gestures to Android so TikTok/Reels/Shorts skip smoothly!
  void _startKeyboardSwipeWatcher() {
    _keyTimer?.cancel();
    _keyTimer = Timer.periodic(const Duration(milliseconds: 60), (_) {
      if (!_isMirroring || _activeAdbPath == null) return;
      if (!Win32NotchHelper.isForegroundTitleContains('NovaDropMirror')) return;

      final now = DateTime.now();
      if (now.difference(_lastSwipeAt).inMilliseconds < 380) return;

      // VK_DOWN = 0x28, VK_NEXT (PageDown) = 0x22 -> Swipe Up (Next Video)
      // VK_UP   = 0x26, VK_PRIOR (PageUp)  = 0x21 -> Swipe Down (Previous Video)
      final nextVideo =
          Win32NotchHelper.isKeyPressed(0x28) || Win32NotchHelper.isKeyPressed(0x22);
      final prevVideo =
          Win32NotchHelper.isKeyPressed(0x26) || Win32NotchHelper.isKeyPressed(0x21);

      if (nextVideo) {
        _lastSwipeAt = now;
        _sendSwipe(up: true);
      } else if (prevVideo) {
        _lastSwipeAt = now;
        _sendSwipe(up: false);
      }
    });
  }

  void _sendSwipe({required bool up}) {
    final adb = _activeAdbPath;
    if (adb == null) return;
    final x = (_screenW * 0.5).round();
    final yBottom = (_screenH * 0.74).round();
    final yTop = (_screenH * 0.24).round();
    final args = <String>[
      if (_activeSerial != null) ...['-s', _activeSerial!],
      'shell',
      'input',
      'swipe',
      '$x',
      '${up ? yBottom : yTop}',
      '$x',
      '${up ? yTop : yBottom}',
      '180',
    ];
    Process.run(adb, args);
  }

  void _startProcessWatcher() {
    _watchTimer?.cancel();
    _watchTimer = Timer.periodic(const Duration(seconds: 2), (_) async {
      try {
        final res = await Process.run(
            'tasklist', ['/FI', 'IMAGENAME eq scrcpy.exe', '/NH']);
        final alive = (res.stdout as String).toLowerCase().contains('scrcpy.exe');
        if (!alive && _isMirroring) {
          _isMirroring = false;
          _watchTimer?.cancel();
          _keyTimer?.cancel();
          notifyListeners();
        }
      } catch (_) {}
    });
  }

  Future<void> stopMirror() async {
    _watchTimer?.cancel();
    _keyTimer?.cancel();
    try {
      await Process.run('taskkill', ['/F', '/IM', 'scrcpy.exe']);
    } catch (_) {}
    _isMirroring = false;
    notifyListeners();
  }

  @override
  void dispose() {
    _watchTimer?.cancel();
    _keyTimer?.cancel();
    Process.run('taskkill', ['/F', '/IM', 'scrcpy.exe']);
    super.dispose();
  }
}
