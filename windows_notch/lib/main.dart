import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:notch_shared/notch_protocol.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:screen_retriever/screen_retriever.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart';

import 'services/pc_media_service.dart';
import 'services/pc_transfer_service.dart';
import 'services/scrcpy_mirror_service.dart';
import 'services/win32_notch_helper.dart';

int _displayIndex = 0;

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();

  for (final a in args) {
    if (a.startsWith('--display=')) {
      _displayIndex = int.tryParse(a.substring(10)) ?? 0;
    }
  }

  // Single-instance check for Primary (display 0): if port 48902 is already in use,
  // another NotchDrop instance is already running -> exit cleanly!
  if (_displayIndex == 0) {
    try {
      final probe =
          await ServerSocket.bind(InternetAddress.anyIPv4, NotchPorts.windowsServer);
      await probe.close();
    } on SocketException {
      exit(0);
    }
  }

  final displays = await screenRetriever.getAllDisplays();
  if (_displayIndex < 0 || _displayIndex >= displays.length) {
    exit(0);
  }

  await windowManager.ensureInitialized();

  const initialSize = Size(210, 36);
  const windowOptions = WindowOptions(
    size: initialSize,
    center: false,
    backgroundColor: Colors.transparent,
    skipTaskbar: true,
    titleBarStyle: TitleBarStyle.hidden,
    alwaysOnTop: true,
  );

  await windowManager.waitUntilReadyToShow(windowOptions, () async {
    await windowManager.setAsFrameless();
    await windowManager.setHasShadow(false);
    await windowManager.setAlwaysOnTop(true);
    await windowManager.setSkipTaskbar(true);
    await windowManager.setResizable(false);
    await _positionTopCenter(initialSize);
    await windowManager.show();
    Win32NotchHelper.configureToolWindow();
  });

  runApp(const NotchDropPcApp());
}

const double _notchFlarePad = 18.0;
const double _notchBottomGlowPad = 18.0;

Future<void> _positionTopCenter(Size size) async {
  final displays = await screenRetriever.getAllDisplays();
  final display = _displayIndex < displays.length
      ? displays[_displayIndex]
      : await screenRetriever.getPrimaryDisplay();
  final origin = display.visiblePosition ?? Offset.zero;
  final bottomPad = size.height <= 42 ? 2.0 : _notchBottomGlowPad;
  final totalW = size.width + _notchFlarePad * 2;
  final totalH = size.height + bottomPad;
  final x = origin.dx + (display.size.width - totalW) / 2;
  final y = origin.dy;
  await windowManager.setBounds(
    Rect.fromLTWH(x, y, totalW, totalH),
    animate: false,
  );
}

class NotchDropPcApp extends StatelessWidget {
  const NotchDropPcApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark(useMaterial3: true),
      home: const DynamicNotchShell(),
    );
  }
}

enum _NotchMode { compact, expanded, qrPair, settings, liveAlert }

class DynamicNotchShell extends StatefulWidget {
  const DynamicNotchShell({super.key});

  @override
  State<DynamicNotchShell> createState() => _DynamicNotchShellState();
}

class _DynamicNotchShellState extends State<DynamicNotchShell>
    with TrayListener, SingleTickerProviderStateMixin {
  final PcTransferService _service =
      PcTransferService(isFollower: _displayIndex > 0);
  final ScrcpyMirrorService _mirrorService = ScrcpyMirrorService();
  late final PcMediaService _mediaService;
  late final AnimationController _rimController;

  _NotchMode _mode = _NotchMode.compact;
  int _expandedTab = 0; // 0 = Now Playing (when active), 1 = Phone & Drop
  bool _lastCompactWasMedia = false;
  bool _isDraggingOver = false;
  bool _isHovering = false;
  bool _hiddenForFullscreen = false;
  bool _autoStart = false;
  String? _qrPayload;

  Timer? _mousePollTimer;
  Timer? _collapseTimer;
  int _outsideTicks = 0;
  final TextEditingController _replyController = TextEditingController();
  final FocusNode _replyFocusNode = FocusNode();
  double _monitorLeftPx = 0;
  double _monitorTopPx = 0;
  double _monitorWidthPx = 1920;
  double _monitorHeightPx = 1080;
  double _devicePixelRatio = 1.0;

  static const Size _compactSize = Size(245, 36);
  static const Size _compactMediaSize = Size(306, 36);
  static const Size _expandedSize = Size(480, 198);
  static const Size _qrSize = Size(310, 340);
  static const Size _settingsSize = Size(420, 265);
  static const Size _alertCompactSize = Size(460, 96);
  static const Size _alertMissedSize = Size(390, 72);
  static const Size _alertReplySize = Size(460, 144);
  bool _replyExpanded = false;
  PhoneAlert? _lastAlertRef;

  @override
  void initState() {
    super.initState();
    _mediaService = PcMediaService(
      isFollower: _displayIndex > 0,
      onFollowerAction: _service.sendFollowerAction,
      onSyncMetadataChanged: () {
        _service.broadcastSyncFrame({
          'type': 'media',
          'media': _mediaService.media.toSyncJson(),
          'volumeLevel': _mediaService.volumeLevel,
          'isMuted': _mediaService.isMuted,
        });
      },
      onSpectrumFrame: (bands, peak, active) {
        _service.broadcastSyncFrame({
          'type': 'media_spectrum',
          'bands': bands,
          'peak': peak,
          'isActive': active,
        });
      },
    );
    _service.onRemoteMediaSync = _mediaService.applyRemoteMediaState;
    _service.onRemoteSpectrumSync = _mediaService.applyRemoteSpectrum;
    _service.buildMediaSyncPayload = () => {
          'type': 'media',
          'media': _mediaService.media.toSyncJson(),
          'volumeLevel': _mediaService.volumeLevel,
          'isMuted': _mediaService.isMuted,
        };
    _service.onMasterMediaAction = (data) async {
      final act = data['action'] as String?;
      if (act == 'mediaControl') {
        final ma = data['mediaAction'] as String? ?? '';
        final pos = (data['positionMs'] as num?)?.toInt() ?? 0;
        if (ma == 'playPause') await _mediaService.playPause();
        if (ma == 'next') await _mediaService.nextTrack();
        if (ma == 'previous') await _mediaService.previousTrack();
        if (ma == 'seek') await _mediaService.seekTo(pos);
      } else if (act == 'setVolume') {
        await _mediaService.setVolume((data['level'] as num?)?.toDouble() ?? 1.0);
      } else if (act == 'toggleMute') {
        await _mediaService.toggleMute();
      }
    };
    _rimController = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 4),
    )..repeat();
    _initAll();
  }

  Future<void> _initAll() async {
    await _service.init();
    await _mediaService.init();
    _service.addListener(_onServiceChanged);
    _mediaService.addListener(_onMediaChanged);
    _mirrorService.addListener(_onMirrorChanged);

    final displays = await screenRetriever.getAllDisplays();
    final display = _displayIndex < displays.length
        ? displays[_displayIndex]
        : await screenRetriever.getPrimaryDisplay();
    final origin = display.visiblePosition ?? Offset.zero;
    _devicePixelRatio = (display.scaleFactor ?? 1.0).toDouble();
    _monitorLeftPx = origin.dx * _devicePixelRatio;
    _monitorTopPx = origin.dy * _devicePixelRatio;
    _monitorWidthPx = display.size.width * _devicePixelRatio;
    _monitorHeightPx = display.size.height * _devicePixelRatio;

    if (_displayIndex == 0) {
      await _initTray();
      _autoStart = await Win32NotchHelper.isAutoStartEnabled();
      _mirrorService.refreshAdbStatus();
      // Spawn follower notches on all secondary monitors (Monitor 2, 3, ...)
      for (var i = 1; i < displays.length; i++) {
        unawaited(Process.start(
          Platform.resolvedExecutable,
          ['--display=$i'],
          mode: ProcessStartMode.detached,
        ));
      }
    }
    _startDragZonePolling();
    if (mounted) setState(() {});
  }

  Future<void> _initTray() async {
    trayManager.addListener(this);
    try {
      const iconPath = 'windows/runner/resources/app_icon.ico';
      if (File(iconPath).existsSync()) {
        await trayManager.setIcon(iconPath);
      }
      await trayManager.setToolTip('Nova Drop — Local Hotspot AirDrop');
      await trayManager.setContextMenu(Menu(items: [
        MenuItem(key: 'show_qr', label: 'Pair Phone (Show QR)'),
        MenuItem(key: 'open_downloads', label: 'Open Downloads/Nova Drop'),
        MenuItem.separator(),
        MenuItem(key: 'quit', label: 'Quit Nova Drop'),
      ]));
    } catch (_) {}
  }

  @override
  void onTrayIconMouseDown() {
    if (_mode == _NotchMode.compact) {
      _setMode(_NotchMode.expanded);
    } else {
      _setMode(_NotchMode.compact);
    }
  }

  @override
  void onTrayIconRightMouseDown() => trayManager.popUpContextMenu();

  @override
  void onTrayMenuItemClick(MenuItem menuItem) {
    switch (menuItem.key) {
      case 'show_qr':
        _openQrMode();
        break;
      case 'open_downloads':
        Win32NotchHelper.openFile(_service.saveDirectory);
        break;
      case 'quit':
        _service.exitAll();
    }
  }

  void _onMediaChanged() {
    if (!mounted) return;
    final hasMedia = _mediaService.media.hasSession;
    if (_mode == _NotchMode.compact && hasMedia != _lastCompactWasMedia) {
      _lastCompactWasMedia = hasMedia;
      unawaited(_positionTopCenter(hasMedia ? _compactMediaSize : _compactSize));
    }
    setState(() {});
  }

  void _onMirrorChanged() {
    if (!mounted) return;
    if (_mirrorService.lastError != null && _mode == _NotchMode.compact) {
      _setMode(_NotchMode.expanded);
    }
    setState(() {});
  }

  Future<void> _togglePhoneMirror() async {
    final target = _service.activeTarget;
    final ip = target != null ? _service.onlineDeviceIps[target.deviceId] : null;
    await _mirrorService.toggleMirror(phoneHotspotIp: ip);
    if (_mirrorService.isMirroring && _mode == _NotchMode.expanded) {
      _isHovering = false;
      await _setMode(_NotchMode.compact);
    }
  }

  void _onServiceChanged() {
    if (!mounted) return;
    final target = _service.activeTarget;
    final ip = target != null ? _service.onlineDeviceIps[target.deviceId] : null;
    if (ip != null) {
      _mirrorService.prewarmWirelessAdb(ip);
    }
    if (_service.activeAlert != _lastAlertRef) {
      _lastAlertRef = _service.activeAlert;
      _replyExpanded = false;
      _replyController.clear();
    }
    if (_service.activeAlert != null && _service.currentTransfer == null) {
      if (_mode != _NotchMode.liveAlert) {
        _setMode(_NotchMode.liveAlert);
      } else {
        _positionTopCenter(_liveAlertSize(_service.activeAlert));
      }
    } else if (_service.activeAlert == null && _mode == _NotchMode.liveAlert) {
      _setMode(_NotchMode.compact);
    } else if (_service.currentTransfer != null && _mode == _NotchMode.compact) {
      _setMode(_NotchMode.expanded);
    } else if (_service.currentTransfer == null &&
        _mode == _NotchMode.expanded &&
        !_isHovering &&
        !_isDraggingOver &&
        _service.activeAlert == null) {
      _setMode(_NotchMode.compact);
    }
    setState(() {});
  }

  /// Polls mouse drag state so dragging ANY file near the top-center of the screen
  /// automatically pops open the Dynamic Notch before the cursor even hits 36px!
  void _startDragZonePolling() {
    _mousePollTimer = Timer.periodic(const Duration(milliseconds: 45), (_) async {
      if (!mounted) return;
      final cursor = Win32NotchHelper.getCursorPos();
      final isDragging = Win32NotchHelper.isLeftMouseDown();

      // Auto-hide when watching fullscreen video / gaming (unless dragging)
      if (!isDragging && _mode == _NotchMode.compact && !_isHovering) {
        final fs = Win32NotchHelper.isForegroundFullscreen(
          monitorRect: (
            left: _monitorLeftPx,
            top: _monitorTopPx,
            width: _monitorWidthPx,
            height: _monitorHeightPx,
          ),
        );
        if (fs != _hiddenForFullscreen) {
          _hiddenForFullscreen = fs;
          if (fs) {
            await windowManager.hide();
          } else {
            await windowManager.show();
            Win32NotchHelper.configureToolWindow();
          }
        }
      }

      if (_mode == _NotchMode.expanded && !isDragging) {
        if (!Win32NotchHelper.isCursorInsideWindow()) {
          _isHovering = false;
          _isDraggingOver = false;
          _outsideTicks++;
        } else {
          _outsideTicks = 0;
        }
      } else {
        _outsideTicks = 0;
      }

      if (cursor != null && isDragging) {
        final centerX = _monitorLeftPx + _monitorWidthPx / 2;
        final triggerHalfWidth = 175 * _devicePixelRatio;
        final triggerHeight = 40 * _devicePixelRatio;

        final inTopZone = cursor.y >= _monitorTopPx &&
            cursor.y <= _monitorTopPx + triggerHeight &&
            (cursor.x - centerX).abs() <= triggerHalfWidth;

        if (inTopZone && _mode == _NotchMode.compact) {
          if (_hiddenForFullscreen) {
            _hiddenForFullscreen = false;
            await windowManager.show();
            Win32NotchHelper.configureToolWindow();
          }
          _collapseTimer?.cancel();
          _outsideTicks = 0;
          await _setMode(_NotchMode.expanded);
        }
      } else if (!isDragging &&
          _mode == _NotchMode.expanded &&
          _outsideTicks >= 4 &&
          _service.currentTransfer == null &&
          _mirrorService.lastError == null) {
        _outsideTicks = 0;
        await _setMode(_NotchMode.compact);
      }
    });
  }

  Future<void> _setMode(_NotchMode next) async {
    if (_mode == next) return;
    if (next == _NotchMode.expanded && _mediaService.media.hasSession && !_isDraggingOver) {
      _expandedTab = 0;
    } else if (_isDraggingOver) {
      _expandedTab = 1;
    }
    setState(() => _mode = next);

    final alert = _service.activeAlert;
    final hasMedia = _mediaService.media.hasSession;
    _lastCompactWasMedia = hasMedia;
    final Size targetSize = switch (next) {
      _NotchMode.compact => hasMedia ? _compactMediaSize : _compactSize,
      _NotchMode.expanded => _expandedSize,
      _NotchMode.qrPair => _qrSize,
      _NotchMode.settings => _settingsSize,
      _NotchMode.liveAlert => _liveAlertSize(alert),
    };
    await _positionTopCenter(targetSize);
    Win32NotchHelper.configureToolWindow();
  }

  Future<void> _openQrMode() async {
    final payload = await _service.buildPairingQrPayload();
    if (!mounted) return;
    _qrPayload = payload;
    await windowManager.show();
    await _setMode(_NotchMode.qrPair);
  }

  Future<void> _pickSaveDirectory() async {
    // ignore: deprecated_member_use
    final dir = await FilePicker.getDirectoryPath(
      dialogTitle: 'Select Folder for Incoming Phone Files',
    );
    if (dir != null && dir.isNotEmpty) {
      await _service.setSaveDirectory(dir);
      if (mounted) setState(() {});
    }
  }

  Future<void> _pushClipboardToPhone() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text ?? '';
    if (text.trim().isEmpty) return;
    _service.pushClipboardToPhone(text);
  }

  Future<void> _pickAndSendFile() async {
    final files = await FilePicker.pickFiles();
    final paths = files.map((f) => f.path).whereType<String>().toList();
    if (paths.isNotEmpty) {
      await _service.sendPaths(paths);
    }
  }

  @override
  void dispose() {
    _rimController.dispose();
    _replyController.dispose();
    _replyFocusNode.dispose();
    _mousePollTimer?.cancel();
    _collapseTimer?.cancel();
    _service.removeListener(_onServiceChanged);
    _mediaService.removeListener(_onMediaChanged);
    _mirrorService.removeListener(_onMirrorChanged);
    _mediaService.dispose();
    _mirrorService.dispose();
    _service.dispose();
    trayManager.removeListener(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final hotspotOnline = _service.isAnyPhoneOnline;
    final adbName = _mirrorService.connectedAdbDeviceName;
    final online = hotspotOnline || adbName != null || _mirrorService.isMirroring;
    final target = _service.activeTarget;
    final onlineCount = _service.onlineDeviceIps.length;
    final rawPhoneName = onlineCount > 1
        ? '$onlineCount Phones Ready'
        : (hotspotOnline
            ? (target?.name ?? 'Phone Ready')
            : (adbName ?? target?.name ?? 'Hotspot Wait'));
    final displayPhoneName = _dedupeWords(rawPhoneName);
    final transfer = _service.currentTransfer;

    return Scaffold(
      backgroundColor: Colors.transparent,
      body: DropTarget(
          onDragEntered: (_) {
            _isDraggingOver = true;
            _collapseTimer?.cancel();
            if (_mode == _NotchMode.compact) {
              _setMode(_NotchMode.expanded);
            } else {
              setState(() {});
            }
          },
          onDragExited: (_) {
            _isDraggingOver = false;
            setState(() {});
          },
          onDragDone: (details) async {
            _isDraggingOver = false;
            final paths = details.files.map((f) => f.path).toList();
            if (paths.isNotEmpty) {
              await _service.sendPaths(paths);
            }
          },
          child: Align(
            alignment: Alignment.topCenter,
            child: Padding(
            padding: EdgeInsets.only(
              bottom: _mode == _NotchMode.compact ? 2.0 : _notchBottomGlowPad,
            ),
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: _notchFlarePad),
                  child: MouseRegion(
                    onEnter: (_) {
                      _isHovering = true;
                      _collapseTimer?.cancel();
                      _collapseTimer = null;
                      _mirrorService.refreshAdbStatus();
                      if (_mode == _NotchMode.compact) {
                        _setMode(_NotchMode.expanded);
                      }
                    },
                    onExit: (_) {
                      _isHovering = false;
                      if (_mode == _NotchMode.expanded &&
                          !_isDraggingOver &&
                          _service.currentTransfer == null) {
                        _collapseTimer = Timer(const Duration(milliseconds: 350), () {
                          if (!_isHovering && !_isDraggingOver && _service.currentTransfer == null) {
                            _setMode(_NotchMode.compact);
                          }
                        });
                      }
                    },
                    child: AnimatedBuilder(
                    animation: _rimController,
                    builder: (context, child) {
                      final liveAlert =
                          _mode == _NotchMode.liveAlert ? _service.activeAlert : null;
                      final media = _mediaService.media;
                      final mediaGlow = media.hasSession &&
                          liveAlert == null &&
                          !_isDraggingOver &&
                          transfer == null;
                      final accentColor = liveAlert != null
                          ? _alertVisuals(liveAlert).accent
                          : (_isDraggingOver
                              ? const Color(0xFF34D399)
                              : (transfer != null
                                  ? const Color(0xFF6B9BFF)
                                  : (mediaGlow
                                      ? media.accentColor
                                      : (online
                                          ? const Color(0xFF34D399)
                                          : const Color(0xFFFBBF24)))));
                      final rimIntensity = liveAlert != null ||
                              _isDraggingOver ||
                              transfer != null
                          ? 0.92
                          : (mediaGlow
                              ? (media.isPlaying
                                  ? (0.55 + _mediaService.peak * 0.40)
                                      .clamp(0.55, 0.95)
                                  : 0.42)
                              : 0.48);
                      return CustomPaint(
                        foregroundPainter: _NotchRimPainter(
                          progress: _rimController.value,
                          accentColor: accentColor,
                          cornerRadius: _mode == _NotchMode.compact ? 18.0 : 30.0,
                          intensity: rimIntensity,
                        ),
                        child: child,
                      );
                    },
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 220),
                      curve: Curves.easeOutCubic,
                      width: double.infinity,
                      height: double.infinity,
                      decoration: BoxDecoration(
                        gradient: const LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          stops: [0.0, 0.55, 1.0],
                          colors: [
                            Color(0xFF0D1F63),
                            Color(0xFF070F33),
                            Color(0xFF040818),
                          ],
                        ),
                        borderRadius: BorderRadius.only(
                          bottomLeft: Radius.circular(
                              _mode == _NotchMode.compact ? 18 : 30),
                          bottomRight: Radius.circular(
                              _mode == _NotchMode.compact ? 18 : 30),
                        ),
                        boxShadow: [
                          BoxShadow(
                            color: (_mode == _NotchMode.liveAlert &&
                                        _service.activeAlert != null
                                    ? _alertVisuals(_service.activeAlert!).accent
                                    : (_isDraggingOver
                                        ? const Color(0xFF34D399)
                                        : (_mediaService.media.hasSession &&
                                                transfer == null
                                            ? _mediaService.media.accentColor
                                            : const Color(0xFF6B9BFF))))
                                .withValues(
                                    alpha: _mode == _NotchMode.liveAlert &&
                                            _service.activeAlert != null
                                        ? (_alertVisuals(_service.activeAlert!)
                                                .isMissed
                                            ? 0.30
                                            : 0.38)
                                        : (_mediaService.media.hasSession &&
                                                _mediaService.media.isPlaying &&
                                                transfer == null
                                            ? (0.14 + _mediaService.peak * 0.22)
                                                .clamp(0.14, 0.36)
                                            : 0.12)),
                            blurRadius: _mode == _NotchMode.liveAlert ? 22 : 12,
                            spreadRadius: -4,
                            offset: const Offset(0, 6),
                          ),
                        ],
                      ),
                      child: switch (_mode) {
                        _NotchMode.compact =>
                          _buildCompactPill(online, displayPhoneName, transfer),
                        _NotchMode.expanded =>
                          _buildExpandedView(online, displayPhoneName, target, transfer),
                        _NotchMode.qrPair => _buildQrView(),
                        _NotchMode.settings => _buildSettingsView(),
                        _NotchMode.liveAlert => _buildLiveAlertView(),
                      },
                    ),
                  ),
                  ),
                ),
                Positioned(
                  top: 0,
                  left: 0,
                  width: _notchFlarePad,
                  height: _notchFlarePad,
                  child: CustomPaint(
                    painter: _ConcaveFlarePainter(
                      color: const Color(0xFF0D1F63),
                      isLeft: true,
                    ),
                  ),
                ),
                Positioned(
                  top: 0,
                  right: 0,
                  width: _notchFlarePad,
                  height: _notchFlarePad,
                  child: CustomPaint(
                    painter: _ConcaveFlarePainter(
                      color: const Color(0xFF0D1F63),
                      isLeft: false,
                    ),
                  ),
                ),
              ],
            ),
          ),
          ),
        ),
    );
  }

  static String _dedupeWords(String input) {
    final words = input.trim().split(RegExp(r'\s+'));
    final out = <String>[];
    for (final w in words) {
      if (out.isEmpty || out.last.toLowerCase() != w.toLowerCase()) {
        out.add(w);
      }
    }
    return out.join(' ');
  }

  Widget _buildCompactPill(bool online, String phoneName, TransferState? transfer) {
    final statusColor = online ? const Color(0xFF10B981) : const Color(0xFFF59E0B);
    final media = _mediaService.media;
    if (transfer == null && media.hasSession) {
      return GestureDetector(
        onTap: () => _setMode(_NotchMode.expanded),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Row(
            children: [
              // Album Art / Video Thumbnail
              Container(
                width: 22,
                height: 22,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(6),
                  color: media.accentColor.withValues(alpha: 0.22),
                  border: Border.all(
                    color: media.accentColor.withValues(alpha: 0.55),
                    width: 0.8,
                  ),
                ),
                clipBehavior: Clip.antiAlias,
                child: media.thumbnailBytes != null
                    ? Image.memory(
                        media.thumbnailBytes!,
                        fit: BoxFit.cover,
                        gaplessPlayback: true,
                      )
                    : Icon(
                        Icons.music_note_rounded,
                        size: 13,
                        color: media.accentColor,
                      ),
              ),
              const SizedBox(width: 8),
              // Track Title
              Expanded(
                child: Text(
                  media.title.isNotEmpty ? media.title : media.appName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    color: media.isPlaying
                        ? const Color(0xFFF8FAFC)
                        : Colors.white.withValues(alpha: 0.65),
                    letterSpacing: 0.15,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              // Live 7-bar WASAPI Beat Equalizer
              _SpectrumVisualizer(
                bands: _mediaService.bands,
                barCount: 7,
                height: 19,
                barWidth: 3.0,
                gap: 2.2,
                color: media.isPlaying
                    ? media.accentColor
                    : Colors.white.withValues(alpha: 0.35),
                isPlaying: media.isPlaying,
              ),
              const SizedBox(width: 7),
              // Subtle phone status dot
              Container(
                width: 6,
                height: 6,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: statusColor,
                ),
              ),
            ],
          ),
        ),
      );
    }

    return GestureDetector(
      onTap: () => _setMode(_NotchMode.expanded),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Expanded(
              child: Row(
                children: [
                  Container(
                    width: 14,
                    height: 14,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: statusColor.withValues(alpha: 0.18),
                    ),
                    child: Center(
                      child: Container(
                        width: 7,
                        height: 7,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: statusColor,
                          boxShadow: [
                            BoxShadow(
                              color: statusColor.withValues(alpha: 0.7),
                              blurRadius: 6,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Text(
                      transfer != null
                          ? '${(transfer.progress * 100).toStringAsFixed(0)}% • ${formatSpeed(transfer.speedBytesPerSec)}'
                          : (online ? 'Connected • $phoneName' : 'Hotspot Wait'),
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        fontFeatures: [FontFeature.tabularFigures()],
                        color: Color(0xFFF8FAFC),
                        letterSpacing: 0.2,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 6),
            InkWell(
              onTap: _togglePhoneMirror,
              borderRadius: BorderRadius.circular(10),
              child: Padding(
                padding: const EdgeInsets.all(3),
                child: Icon(
                  _mirrorService.isMirroring
                      ? Icons.cast_connected_rounded
                      : Icons.smartphone_rounded,
                  size: 15,
                  color: _mirrorService.isMirroring
                      ? const Color(0xFF10B981)
                      : (online
                          ? const Color(0xFF38BDF8)
                          : Colors.white.withValues(alpha: 0.6)),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildExpandedView(
      bool online, String phoneName, dynamic target, TransferState? transfer) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: online ? const Color(0xFF10B981) : const Color(0xFFF59E0B),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  online
                      ? 'Connected: $phoneName'
                      : (_service.pairedDevices.isEmpty
                          ? 'Pair your phone once to start'
                          : 'Searching Hotspot / Wi-Fi...'),
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: Colors.white,
                  ),
                ),
              ),
              _pillButton(Icons.upload_file_rounded, 'Send', _pickAndSendFile),
              const SizedBox(width: 4),
              if (_service.pairedDevices.isEmpty)
                _pillButton(Icons.qr_code_rounded, 'Pair', _openQrMode)
              else
                _pillButton(Icons.content_paste_go_rounded, 'Paste', _pushClipboardToPhone),
              const SizedBox(width: 4),
              _pillButton(
                _mirrorService.isMirroring
                    ? Icons.stop_screen_share_rounded
                    : Icons.smartphone_rounded,
                _mirrorService.isMirroring
                    ? 'Stop'
                    : (_mirrorService.isStarting ? '...' : 'Mirror'),
                _togglePhoneMirror,
              ),
              const SizedBox(width: 5),
              _pillButton(Icons.settings_rounded, '', () => _setMode(_NotchMode.settings)),
              const SizedBox(width: 4),
              _pillButton(Icons.power_settings_new_rounded, '', _service.exitAll),
              const SizedBox(width: 4),
              InkWell(
                onTap: () => _setMode(_NotchMode.compact),
                borderRadius: BorderRadius.circular(12),
                child: Padding(
                  padding: const EdgeInsets.all(4),
                  child: Icon(Icons.keyboard_arrow_up_rounded,
                      size: 18, color: Colors.white.withValues(alpha: 0.7)),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          if (_mediaService.media.hasSession &&
              transfer == null &&
              !_isDraggingOver &&
              _mirrorService.lastError == null) ...[
            Row(
              children: [
                _tabPill(
                  icon: Icons.graphic_eq_rounded,
                  label: 'Now Playing',
                  selected: _expandedTab == 0,
                  accent: _mediaService.media.accentColor,
                  onTap: () => setState(() => _expandedTab = 0),
                ),
                const SizedBox(width: 6),
                _tabPill(
                  icon: Icons.devices_rounded,
                  label: 'Phone & Drop',
                  selected: _expandedTab == 1,
                  accent: const Color(0xFF38BDF8),
                  onTap: () => setState(() => _expandedTab = 1),
                ),
                const Spacer(),
                Text(
                  _mediaService.media.appName,
                  style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w600,
                    color: Colors.white.withValues(alpha: 0.45),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
          ],
          if (_expandedTab == 1 || !_mediaService.media.hasSession) ...[
            if (_service.pairedDevices.length > 1) ...[
            SizedBox(
              height: 24,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: _service.pairedDevices.length,
                separatorBuilder: (_, _) => const SizedBox(width: 6),
                itemBuilder: (context, idx) {
                  final dev = _service.pairedDevices[idx];
                  final isSelected = _service.activeTarget?.deviceId == dev.deviceId;
                  final isOnline = _service.onlineDeviceIps.containsKey(dev.deviceId);
                  return GestureDetector(
                    onTap: () {
                      _service.selectTargetDevice(dev.deviceId);
                      setState(() {});
                    },
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
                      decoration: BoxDecoration(
                        color: isSelected
                            ? const Color(0xFF10B981).withValues(alpha: 0.2)
                            : Colors.white.withValues(alpha: 0.06),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(
                          color: isSelected
                              ? const Color(0xFF10B981)
                              : Colors.white.withValues(alpha: 0.12),
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            width: 6,
                            height: 6,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: isOnline ? const Color(0xFF10B981) : Colors.grey,
                            ),
                          ),
                          const SizedBox(width: 5),
                          Text(
                            dev.name,
                            style: const TextStyle(fontSize: 11, color: Colors.white),
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
            const SizedBox(height: 8),
          ],
          ],
          Expanded(
            child: transfer != null
                ? _buildTransferCard(transfer)
                : (_mirrorService.lastError != null
                    ? Container(
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        decoration: BoxDecoration(
                          color: Colors.amber.withValues(alpha: 0.12),
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(color: Colors.amber.withValues(alpha: 0.4)),
                        ),
                        child: Row(
                          children: [
                            const Icon(Icons.info_outline_rounded,
                                size: 16, color: Colors.amber),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                _mirrorService.lastError!,
                                style: const TextStyle(fontSize: 11, color: Colors.white),
                              ),
                            ),
                            IconButton(
                              icon: const Icon(Icons.close_rounded, size: 16),
                              onPressed: () {
                                _mirrorService.lastError = null;
                                setState(() {});
                              },
                            ),
                          ],
                        ),
                      )
                    : (_mediaService.media.hasSession &&
                            _expandedTab == 0 &&
                            !_isDraggingOver
                        ? _buildMediaExpandedCard()
                        : Container(
                            decoration: BoxDecoration(
                      color: _isDraggingOver
                          ? const Color(0xFF10B981).withValues(alpha: 0.14)
                          : Colors.white.withValues(alpha: 0.04),
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(
                        color: _isDraggingOver
                            ? const Color(0xFF10B981)
                            : Colors.white.withValues(alpha: 0.10),
                      ),
                    ),
                    child: Center(
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(
                            _isDraggingOver
                                ? Icons.file_download_done_rounded
                                : Icons.move_to_inbox_rounded,
                            size: 22,
                            color: _isDraggingOver
                                ? const Color(0xFF10B981)
                                : Colors.white.withValues(alpha: 0.7),
                          ),
                          const SizedBox(width: 10),
                          Text(
                            _isDraggingOver
                                ? 'Release to blast to ${target?.name ?? 'Phone'}!'
                                : 'Drop any file, image, setup, or folder here',
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w500,
                              color: Colors.white.withValues(alpha: 0.85),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ))),
          ),
        ],
      ),
    );
  }

  Widget _tabPill({
    required IconData icon,
    required String label,
    required bool selected,
    required Color accent,
    required VoidCallback onTap,
  }) {
    return GestureDetector(
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        decoration: BoxDecoration(
          color: selected
              ? accent.withValues(alpha: 0.22)
              : Colors.white.withValues(alpha: 0.05),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: selected
                ? accent.withValues(alpha: 0.65)
                : Colors.white.withValues(alpha: 0.10),
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon,
                size: 12,
                color: selected ? accent : Colors.white.withValues(alpha: 0.6)),
            const SizedBox(width: 5),
            Text(
              label,
              style: TextStyle(
                fontSize: 10.5,
                fontWeight: FontWeight.w600,
                color: selected
                    ? Colors.white
                    : Colors.white.withValues(alpha: 0.6),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildMediaExpandedCard() {
    final media = _mediaService.media;
    final dur = media.durationMs > 0 ? media.durationMs : 1;
    final pos = media.positionMs.clamp(0, dur);
    final progress = (pos / dur).clamp(0.0, 1.0);
    final accent = media.accentColor;

    return Container(
      padding: const EdgeInsets.fromLTRB(10, 8, 12, 8),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            accent.withValues(alpha: 0.16),
            Colors.white.withValues(alpha: 0.04),
          ],
        ),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: accent.withValues(alpha: 0.28)),
      ),
      child: Row(
        children: [
          // Album Art / Video Thumbnail
          Container(
            width: 72,
            height: 72,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(12),
              color: accent.withValues(alpha: 0.18),
              boxShadow: [
                BoxShadow(
                  color: accent.withValues(alpha: media.isPlaying ? 0.35 : 0.12),
                  blurRadius: 14,
                  offset: const Offset(0, 4),
                ),
              ],
            ),
            clipBehavior: Clip.antiAlias,
            child: media.thumbnailBytes != null
                ? Image.memory(
                    media.thumbnailBytes!,
                    fit: BoxFit.cover,
                    gaplessPlayback: true,
                  )
                : Icon(
                    Icons.music_note_rounded,
                    size: 28,
                    color: accent,
                  ),
          ),
          const SizedBox(width: 12),
          // Track info, timeline, and controls
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            media.title.isNotEmpty ? media.title : media.appName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w700,
                              color: Colors.white,
                            ),
                          ),
                          const SizedBox(height: 1),
                          Text(
                            media.artist.isNotEmpty
                                ? '${media.artist} • ${media.appName}'
                                : media.appName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 10.5,
                              color: Colors.white.withValues(alpha: 0.65),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    _SpectrumVisualizer(
                      bands: _mediaService.bands,
                      barCount: 14,
                      height: 28,
                      barWidth: 3.0,
                      gap: 2.2,
                      color: media.isPlaying
                          ? accent
                          : Colors.white.withValues(alpha: 0.3),
                      isPlaying: media.isPlaying,
                    ),
                  ],
                ),
                // Seek Bar + Timestamp
                Column(
                  children: [
                    LayoutBuilder(
                      builder: (context, constraints) {
                        return GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTapDown: media.canSeek && media.durationMs > 0
                              ? (d) {
                                  final frac = (d.localPosition.dx /
                                          constraints.maxWidth)
                                      .clamp(0.0, 1.0);
                                  _mediaService.seekTo(
                                      (frac * media.durationMs).round());
                                }
                              : null,
                          child: Padding(
                            padding: const EdgeInsets.symmetric(vertical: 4),
                            child: ClipRRect(
                              borderRadius: BorderRadius.circular(3),
                              child: LinearProgressIndicator(
                                value: media.durationMs > 0 ? progress : null,
                                minHeight: 4,
                                backgroundColor:
                                    Colors.white.withValues(alpha: 0.12),
                                valueColor: AlwaysStoppedAnimation<Color>(accent),
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          _formatDuration(media.positionMs),
                          style: TextStyle(
                            fontSize: 9.5,
                            fontFeatures: const [FontFeature.tabularFigures()],
                            color: Colors.white.withValues(alpha: 0.55),
                          ),
                        ),
                        Text(
                          media.durationMs > 0
                              ? _formatDuration(media.durationMs)
                              : 'LIVE',
                          style: TextStyle(
                            fontSize: 9.5,
                            fontFeatures: const [FontFeature.tabularFigures()],
                            color: Colors.white.withValues(alpha: 0.55),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
                // Playback + Volume Controls
                Row(
                  children: [
                    _mediaBtn(
                      Icons.skip_previous_rounded,
                      _mediaService.previousTrack,
                      enabled: true,
                    ),
                    const SizedBox(width: 6),
                    InkWell(
                      onTap: _mediaService.playPause,
                      borderRadius: BorderRadius.circular(12),
                      child: Container(
                        width: 34,
                        height: 25,
                        decoration: BoxDecoration(
                          color: accent.withValues(alpha: 0.92),
                          borderRadius: BorderRadius.circular(12),
                          boxShadow: [
                            BoxShadow(
                              color: accent.withValues(alpha: 0.5),
                              blurRadius: 10,
                            ),
                          ],
                        ),
                        child: Icon(
                          media.isPlaying
                              ? Icons.pause_rounded
                              : Icons.play_arrow_rounded,
                          size: 17,
                          color: const Color(0xFF040818),
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    _mediaBtn(
                      Icons.skip_next_rounded,
                      _mediaService.nextTrack,
                      enabled: true,
                    ),
                    const Spacer(),
                    InkWell(
                      onTap: _mediaService.toggleMute,
                      borderRadius: BorderRadius.circular(8),
                      child: Padding(
                        padding: const EdgeInsets.all(2),
                        child: Icon(
                          _mediaService.isMuted || _mediaService.volumeLevel == 0
                              ? Icons.volume_off_rounded
                              : (_mediaService.volumeLevel < 0.5
                                  ? Icons.volume_down_rounded
                                  : Icons.volume_up_rounded),
                          size: 14,
                          color: Colors.white.withValues(alpha: 0.78),
                        ),
                      ),
                    ),
                    SizedBox(
                      width: 78,
                      height: 18,
                      child: SliderTheme(
                        data: SliderThemeData(
                          trackHeight: 3,
                          thumbShape: const RoundSliderThumbShape(
                              enabledThumbRadius: 5),
                          overlayShape: SliderComponentShape.noOverlay,
                          activeTrackColor: accent,
                          inactiveTrackColor:
                              Colors.white.withValues(alpha: 0.16),
                          thumbColor: Colors.white,
                        ),
                        child: Slider(
                          value: _mediaService.isMuted
                              ? 0.0
                              : _mediaService.volumeLevel.clamp(0.0, 1.0),
                          onChanged: (v) => _mediaService.setVolume(v),
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _mediaBtn(IconData icon, VoidCallback onTap, {bool enabled = true}) {
    return InkWell(
      onTap: enabled ? onTap : null,
      borderRadius: BorderRadius.circular(8),
      child: Padding(
        padding: const EdgeInsets.all(3),
        child: Icon(
          icon,
          size: 17,
          color: enabled
              ? Colors.white.withValues(alpha: 0.9)
              : Colors.white.withValues(alpha: 0.25),
        ),
      ),
    );
  }

  static String _formatDuration(int ms) {
    if (ms <= 0) return '0:00';
    final totalSec = ms ~/ 1000;
    final h = totalSec ~/ 3600;
    final m = (totalSec % 3600) ~/ 60;
    final s = totalSec % 60;
    final ss = s.toString().padLeft(2, '0');
    if (h > 0) {
      return '$h:${m.toString().padLeft(2, '0')}:$ss';
    }
    return '$m:$ss';
  }

  Widget _buildTransferCard(TransferState t) {
    final isDone = t.status == TransferStatus.completed;
    final isFail = t.status == TransferStatus.failed;
    final dirLabel = t.direction == TransferDirection.outgoing ? 'Sending' : 'Receiving';

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.06),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: isFail
              ? Colors.redAccent.withValues(alpha: 0.6)
              : isDone
                  ? const Color(0xFF10B981).withValues(alpha: 0.6)
                  : Colors.white.withValues(alpha: 0.12),
        ),
      ),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                isFail
                    ? Icons.error_outline_rounded
                    : isDone
                        ? Icons.check_circle_rounded
                        : (t.direction == TransferDirection.outgoing
                            ? Icons.north_east_rounded
                            : Icons.south_west_rounded),
                size: 16,
                color: isFail
                    ? Colors.redAccent
                    : isDone
                        ? const Color(0xFF10B981)
                        : Colors.lightBlueAccent,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  isFail
                      ? (t.error ?? 'Failed')
                      : isDone
                          ? '${t.direction == TransferDirection.outgoing ? 'Sent' : 'Saved'}: ${t.fileName}'
                          : '$dirLabel: ${t.fileName}',
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                      fontSize: 12, fontWeight: FontWeight.w600, color: Colors.white),
                ),
              ),
              if (!isFail)
                Text(
                  isDone
                      ? formatSpeed(t.speedBytesPerSec)
                      : '${(t.progress * 100).toStringAsFixed(0)}% • ${formatSpeed(t.speedBytesPerSec)}',
                  style: const TextStyle(
                    fontSize: 11,
                    fontFeatures: [FontFeature.tabularFigures()],
                    color: Colors.white70,
                  ),
                ),
            ],
          ),
          const SizedBox(height: 8),
          if (!isDone && !isFail)
            ClipRRect(
              borderRadius: BorderRadius.circular(6),
              child: LinearProgressIndicator(
                value: t.totalBytes > 0 ? t.progress : null,
                minHeight: 5,
                backgroundColor: Colors.white.withValues(alpha: 0.1),
                valueColor: const AlwaysStoppedAnimation<Color>(Color(0xFF10B981)),
              ),
            )
          else if (isDone && t.savedPath != null)
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                _pillButton(Icons.open_in_new_rounded, 'Open',
                    () => Win32NotchHelper.openFile(t.savedPath!)),
                const SizedBox(width: 6),
                _pillButton(Icons.folder_open_rounded, 'Folder',
                    () => Win32NotchHelper.revealInExplorer(t.savedPath!)),
              ],
            ),
        ],
      ),
    );
  }

  Widget _buildQrView() {
    return Padding(
      padding: const EdgeInsets.all(14),
      child: Column(
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              const Text(
                'Scan with Nova Drop Android',
                style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
              ),
              _pillButton(Icons.close_rounded, 'Close', () => _setMode(_NotchMode.compact)),
            ],
          ),
          const SizedBox(height: 10),
          Expanded(
            child: Center(
              child: _qrPayload == null
                  ? const CircularProgressIndicator()
                  : Container(
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(14),
                      ),
                      child: QrImageView(
                        data: _qrPayload!,
                        version: QrVersions.auto,
                        size: 205,
                      ),
                    ),
            ),
          ),
          const SizedBox(height: 6),
          Text(
            'Connect to the phone hotspot first. This code works once.',
            style: TextStyle(fontSize: 11, color: Colors.white.withValues(alpha: 0.7)),
            textAlign: TextAlign.center,
          ),
        ],
      ),
    );
  }

  ({Color accent, bool isCall, bool isMissed, bool isOtp}) _alertVisuals(
      PhoneAlert alert) {
    final isCall = alert.type == PhoneAlertType.call;
    final t = alert.title.toLowerCase();
    final b = alert.body.toLowerCase();
    final a = (alert.appName ?? '').toLowerCase();
    final isMissed = !isCall &&
        (t.contains('missed call') ||
            b.contains('missed call') ||
            (a == 'phone' && t.contains('missed')));
    final isOtp = alert.otpCode != null;
    final accent = isCall
        ? const Color(0xFF34D399)
        : (isMissed
            ? const Color(0xFFFBBF24)
            : (isOtp ? const Color(0xFF38BDF8) : const Color(0xFF6B9BFF)));
    return (accent: accent, isCall: isCall, isMissed: isMissed, isOtp: isOtp);
  }

  Size _liveAlertSize(PhoneAlert? alert) {
    if (alert == null) return _alertCompactSize;
    if (_replyExpanded && alert.canReply && alert.notifId != null) {
      return _alertReplySize;
    }
    if (_alertVisuals(alert).isMissed) return _alertMissedSize;
    return _alertCompactSize;
  }

  String _avatarInitial(String title, String? fallback) {
    final src = title.replaceFirst('Incoming Call • ', '').trim();
    final match = RegExp(r'[A-Za-z0-9]').firstMatch(src);
    if (match != null) return match.group(0)!.toUpperCase();
    final fb = (fallback ?? 'N').trim();
    return fb.isNotEmpty ? fb[0].toUpperCase() : 'N';
  }

  Widget _buildCallWave(Color color) {
    return AnimatedBuilder(
      animation: _rimController,
      builder: (context, _) {
        final t = _rimController.value * math.pi * 8;
        return Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.center,
          children: List.generate(4, (i) {
            final wave = (math.sin(t - i * 0.9) + 1) / 2;
            final h = 4.0 + wave * 11.0;
            return Container(
              width: 3,
              height: h,
              margin: EdgeInsets.only(right: i < 3 ? 3 : 0),
              decoration: BoxDecoration(
                color: color,
                borderRadius: BorderRadius.circular(2),
              ),
            );
          }),
        );
      },
    );
  }

  Widget _buildLiveAlertView() {
    final alert = _service.activeAlert;
    if (alert == null) {
      return const SizedBox.shrink();
    }

    final v = _alertVisuals(alert);
    final accent = v.accent;
    final isCall = v.isCall;
    final isMissed = v.isMissed;
    final isOtp = v.isOtp;

    const inkColor = Color(0xFF0D1F63);
    const textColor = Color(0xFFF4F6FB);
    const mutedColor = Color(0xFF8A93A6);

    final displayTitle = isCall
        ? alert.title.replaceFirst('Incoming Call • ', '')
        : alert.title;
    final topLabel = isCall
        ? 'Incoming call'
        : (isMissed
            ? 'Missed call'
            : (isOtp
                ? 'OTP Copied'
                : (alert.appName?.isNotEmpty == true
                    ? alert.appName!
                    : 'Message')));
    final metaText = _dedupeWords(alert.deviceName) + (isCall ? '' : ' · now');
    final avatarSize = isMissed ? 38.0 : 48.0;

    return Stack(
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  // Avatar circle with pulsing ring for Incoming Call
                  SizedBox(
                    width: avatarSize,
                    height: avatarSize,
                    child: Stack(
                      alignment: Alignment.center,
                      clipBehavior: Clip.none,
                      children: [
                        if (isCall)
                          AnimatedBuilder(
                            animation: _rimController,
                            builder: (context, _) {
                              final p = (_rimController.value * 2.5) % 1.0;
                              final scale = 1.0 + p * 0.52;
                              final opacity = (1.0 - p) * 0.78;
                              return Transform.scale(
                                scale: scale,
                                child: Container(
                                  width: avatarSize + 4,
                                  height: avatarSize + 4,
                                  decoration: BoxDecoration(
                                    shape: BoxShape.circle,
                                    border: Border.all(
                                      color: accent.withValues(alpha: opacity),
                                      width: 2,
                                    ),
                                  ),
                                ),
                              );
                            },
                          ),
                        Container(
                          width: avatarSize,
                          height: avatarSize,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: accent,
                          ),
                          alignment: Alignment.center,
                          child: isMissed
                              ? const Icon(Icons.call_rounded,
                                  size: 19, color: inkColor)
                              : (isOtp
                                  ? const Icon(Icons.password_rounded,
                                      size: 21, color: inkColor)
                                  : Text(
                                      _avatarInitial(displayTitle, alert.appName),
                                      style: const TextStyle(
                                        fontSize: 17,
                                        fontWeight: FontWeight.w800,
                                        color: inkColor,
                                      ),
                                    )),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Padding(
                      padding: EdgeInsets.only(right: isCall ? 4 : 22),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Row(
                            children: [
                              Text(
                                topLabel,
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w600,
                                  color: accent,
                                ),
                              ),
                              if (isCall) ...[
                                const SizedBox(width: 6),
                                _buildCallWave(accent),
                              ],
                              const SizedBox(width: 6),
                              Expanded(
                                child: Text(
                                  metaText,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.w500,
                                    color: mutedColor,
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 2),
                          Text(
                            displayTitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: isMissed ? 15 : 16,
                              fontWeight: FontWeight.w800,
                              letterSpacing: -0.2,
                              color: textColor,
                            ),
                          ),
                          if (!isMissed &&
                              alert.body.isNotEmpty &&
                              alert.body != displayTitle) ...[
                            const SizedBox(height: 1),
                            Text(
                              alert.body,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 12.5,
                                fontFeatures: [FontFeature.tabularFigures()],
                                color: mutedColor,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  if (isCall) ...[
                    _circleActionBtn(
                      size: 40,
                      bg: const Color(0xFFFB5D6C),
                      fg: Colors.white,
                      icon: Icons.call_end_rounded,
                      onTap: _service.dismissAlert,
                    ),
                    const SizedBox(width: 8),
                    _circleActionBtn(
                      size: 40,
                      bg: accent,
                      fg: inkColor,
                      icon: Icons.call_rounded,
                      onTap: () {
                        _service.dismissAlert();
                        _togglePhoneMirror();
                      },
                    ),
                  ] else if (isMissed) ...[
                    _circleActionBtn(
                      size: 36,
                      bg: accent,
                      fg: inkColor,
                      icon: Icons.call_rounded,
                      onTap: () {
                        _service.dismissAlert();
                        _togglePhoneMirror();
                      },
                    ),
                  ] else if (alert.canReply &&
                      alert.notifId != null &&
                      !_replyExpanded) ...[
                    InkWell(
                      onTap: () {
                        _service.pauseAlertAutoHide();
                        setState(() => _replyExpanded = true);
                        _positionTopCenter(_alertReplySize);
                        Future.delayed(const Duration(milliseconds: 60), () {
                          if (mounted) _replyFocusNode.requestFocus();
                        });
                      },
                      borderRadius: BorderRadius.circular(18),
                      child: Container(
                        height: 36,
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        decoration: BoxDecoration(
                          color: accent,
                          borderRadius: BorderRadius.circular(18),
                        ),
                        alignment: Alignment.center,
                        child: const Text(
                          'Reply',
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                            color: inkColor,
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
              if (_replyExpanded &&
                  alert.canReply &&
                  alert.notifId != null) ...[
                const SizedBox(height: 10),
                SizedBox(
                  height: 34,
                  child: Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: _replyController,
                          focusNode: _replyFocusNode,
                          onTap: _service.pauseAlertAutoHide,
                          onChanged: (_) => _service.pauseAlertAutoHide(),
                          style: const TextStyle(fontSize: 12, color: textColor),
                          decoration: InputDecoration(
                            hintText: 'Reply to ${alert.appName ?? 'message'}...',
                            hintStyle: const TextStyle(
                                fontSize: 11.5, color: mutedColor),
                            filled: true,
                            fillColor: const Color(0xFF1B1F29),
                            contentPadding: const EdgeInsets.symmetric(
                                horizontal: 14, vertical: 0),
                            border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(999),
                              borderSide: BorderSide(
                                color: Colors.white.withValues(alpha: 0.10),
                              ),
                            ),
                            enabledBorder: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(999),
                              borderSide: BorderSide(
                                color: Colors.white.withValues(alpha: 0.10),
                              ),
                            ),
                            focusedBorder: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(999),
                              borderSide: BorderSide(
                                color: accent.withValues(alpha: 0.8),
                              ),
                            ),
                          ),
                          onSubmitted: (val) {
                            _service.sendNotificationReply(
                                alert.deviceId, alert.notifId!, val);
                            _replyController.clear();
                          },
                        ),
                      ),
                      const SizedBox(width: 6),
                      _circleActionBtn(
                        size: 34,
                        bg: accent,
                        fg: inkColor,
                        icon: Icons.arrow_upward_rounded,
                        onTap: () {
                          _service.sendNotificationReply(alert.deviceId,
                              alert.notifId!, _replyController.text);
                          _replyController.clear();
                        },
                      ),
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
        if (!isCall)
          Positioned(
            top: 8,
            right: 12,
            child: InkWell(
              onTap: _service.dismissAlert,
              borderRadius: BorderRadius.circular(999),
              child: Container(
                width: 22,
                height: 22,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: Colors.white.withValues(alpha: 0.06),
                ),
                child: const Icon(
                  Icons.close_rounded,
                  size: 13,
                  color: mutedColor,
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget _circleActionBtn({
    required double size,
    required Color bg,
    required Color fg,
    required IconData icon,
    required VoidCallback onTap,
  }) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(999),
      child: Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: bg,
        ),
        child: Icon(icon, size: 19, color: fg),
      ),
    );
  }

  Widget _buildSettingsView() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              const Text(
                'Nova Drop Settings',
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
              ),
              Row(
                children: [
                  _pillButton(Icons.qr_code_2_rounded, 'QR', _openQrMode),
                  const SizedBox(width: 6),
                  _pillButton(Icons.close_rounded, 'Back',
                      () => _setMode(_NotchMode.expanded)),
                ],
              ),
            ],
          ),
          const SizedBox(height: 12),
          const Text(
            'Incoming Files Save Location (Phone -> PC):',
            style: TextStyle(fontSize: 11, color: Colors.white70),
          ),
          const SizedBox(height: 6),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
              color: Colors.white.withValues(alpha: 0.06),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: Colors.white.withValues(alpha: 0.1)),
            ),
            child: Row(
              children: [
                const Icon(Icons.folder_rounded,
                    size: 16, color: Color(0xFF10B981)),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _service.saveDirectory,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 11.5, color: Colors.white),
                  ),
                ),
                const SizedBox(width: 8),
                _pillButton(Icons.edit_rounded, 'Change', _pickSaveDirectory),
              ],
            ),
          ),
          const SizedBox(height: 10),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              const Text(
                'Start automatically with Windows',
                style: TextStyle(fontSize: 11.5, color: Colors.white),
              ),
              SizedBox(
                height: 24,
                child: Switch(
                  value: _autoStart,
                  activeThumbColor: const Color(0xFF10B981),
                  onChanged: (val) async {
                    await Win32NotchHelper.setAutoStartEnabled(val);
                    if (mounted) setState(() => _autoStart = val);
                  },
                ),
              ),
            ],
          ),
          const Spacer(),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              _pillButton(Icons.folder_open_rounded, 'Open Folder',
                  () => Win32NotchHelper.openFile(_service.saveDirectory)),
              _pillButton(Icons.power_settings_new_rounded, 'Quit Nova Drop',
                  _service.exitAll),
            ],
          ),
        ],
      ),
    );
  }

  Widget _pillButton(IconData icon, String label, VoidCallback onTap) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: Container(
        padding: EdgeInsets.symmetric(
          horizontal: label.isEmpty ? 6 : 8,
          vertical: 4,
        ),
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: 0.1),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 13, color: Colors.white),
            if (label.isNotEmpty) ...[
              const SizedBox(width: 4),
              Text(label, style: const TextStyle(fontSize: 11, color: Colors.white)),
            ],
          ],
        ),
      ),
    );
  }
}

class _ConcaveFlarePainter extends CustomPainter {
  final Color color;
  final bool isLeft;

  _ConcaveFlarePainter({required this.color, required this.isLeft});

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.fill
      ..isAntiAlias = true;
    final r = Radius.circular(size.width);
    final path = isLeft
        ? (Path()
          ..moveTo(0, 0)
          ..lineTo(size.width, 0)
          ..lineTo(size.width, size.height)
          ..arcToPoint(const Offset(0, 0), radius: r, clockwise: false)
          ..close())
        : (Path()
          ..moveTo(0, 0)
          ..lineTo(size.width, 0)
          ..arcToPoint(Offset(0, size.height), radius: r, clockwise: false)
          ..close());
    canvas.drawPath(path, paint);

    // Continue the hairline border smoothly along the outer concave arc
    final arcPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.0
      ..isAntiAlias = true
      ..color = Colors.white.withValues(alpha: 0.08);
    final arcPath = isLeft
        ? (Path()
          ..moveTo(size.width - 0.75, size.height)
          ..arcToPoint(const Offset(0, 0.75), radius: r, clockwise: false))
        : (Path()
          ..moveTo(0.75, size.height)
          ..arcToPoint(Offset(size.width, 0.75), radius: r, clockwise: true));
    canvas.drawPath(arcPath, arcPaint);
  }

  @override
  bool shouldRepaint(covariant _ConcaveFlarePainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.isLeft != isLeft;
}

class _NotchRimPainter extends CustomPainter {
  final double progress;
  final Color accentColor;
  final double cornerRadius;
  final double intensity;

  _NotchRimPainter({
    required this.progress,
    required this.accentColor,
    required this.cornerRadius,
    required this.intensity,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final r = cornerRadius;
    final startY = math.min(_notchFlarePad, size.height - r - 1.0);
    final path = Path()
      ..moveTo(0.75, startY)
      ..lineTo(0.75, size.height - r - 0.75)
      ..arcToPoint(
        Offset(r + 0.75, size.height - 0.75),
        radius: Radius.circular(r),
        clockwise: false,
      )
      ..lineTo(size.width - r - 0.75, size.height - 0.75)
      ..arcToPoint(
        Offset(size.width - 0.75, size.height - r - 0.75),
        radius: Radius.circular(r),
        clockwise: false,
      )
      ..lineTo(size.width - 0.75, startY);

    // Subtle hairline base border along the U-shaped notch edge
    final basePaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.0
      ..color = Colors.white.withValues(alpha: 0.08);
    canvas.drawPath(path, basePaint);

    // Animated sweeping Apple-style specular rim light around the notch
    final angle = progress * 2 * math.pi;
    final sweepPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5
      ..shader = SweepGradient(
        center: Alignment.center,
        transform: GradientRotation(angle),
        colors: [
          Colors.transparent,
          accentColor.withValues(alpha: 0.15 * intensity),
          accentColor.withValues(alpha: 0.85 * intensity),
          Colors.white.withValues(alpha: 0.90 * intensity),
          accentColor.withValues(alpha: 0.45 * intensity),
          Colors.transparent,
        ],
        stops: const [0.0, 0.72, 0.84, 0.90, 0.96, 1.0],
      ).createShader(rect);

    canvas.drawPath(path, sweepPaint);
  }

  @override
  bool shouldRepaint(covariant _NotchRimPainter oldDelegate) {
    return oldDelegate.progress != progress ||
        oldDelegate.accentColor != accentColor ||
        oldDelegate.intensity != intensity;
  }
}

class _SpectrumVisualizer extends StatelessWidget {
  final List<double> bands;
  final int barCount;
  final double height;
  final double barWidth;
  final double gap;
  final Color color;
  final bool isPlaying;

  const _SpectrumVisualizer({
    required this.bands,
    required this.barCount,
    required this.height,
    required this.barWidth,
    required this.gap,
    required this.color,
    required this.isPlaying,
  });

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: height,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.center,
        children: List.generate(barCount, (i) {
          final srcIdx = ((i * bands.length) / barCount).floor().clamp(0, bands.length - 1);
          final raw = bands.isNotEmpty ? bands[srcIdx] : 0.0;
          final level = isPlaying ? (0.20 + raw * 0.80).clamp(0.20, 1.0) : 0.18;
          final barH = (height * level).clamp(3.5, height);
          return Padding(
            padding: EdgeInsets.only(right: i == barCount - 1 ? 0 : gap),
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 50),
              width: barWidth,
              height: barH,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(barWidth),
                boxShadow: isPlaying && raw > 0.25
                    ? [
                        BoxShadow(
                          color: color.withValues(alpha: 0.55),
                          blurRadius: 5,
                        ),
                      ]
                    : null,
                gradient: LinearGradient(
                  begin: Alignment.bottomCenter,
                  end: Alignment.topCenter,
                  colors: [
                    color.withValues(alpha: 0.85),
                    Color.lerp(color, Colors.white, 0.45)!,
                  ],
                ),
              ),
            ),
          );
        }),
      ),
    );
  }
}
