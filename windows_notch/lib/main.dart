import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:notch_shared/notch_protocol.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:screen_retriever/screen_retriever.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart';

import 'services/pc_transfer_service.dart';
import 'services/scrcpy_mirror_service.dart';
import 'services/win32_notch_helper.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Single-instance check: if port 48902 is already in use, another NotchDrop
  // instance is already running -> exit cleanly instead of stacking 2 notches!
  try {
    final probe = await ServerSocket.bind(InternetAddress.anyIPv4, NotchPorts.windowsServer);
    await probe.close();
  } on SocketException {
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

Future<void> _positionTopCenter(Size size) async {
  final display = await screenRetriever.getPrimaryDisplay();
  final x = (display.size.width - size.width) / 2;
  await windowManager.setBounds(
    Rect.fromLTWH(x, 0, size.width, size.height),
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

enum _NotchMode { compact, expanded, qrPair, settings }

class DynamicNotchShell extends StatefulWidget {
  const DynamicNotchShell({super.key});

  @override
  State<DynamicNotchShell> createState() => _DynamicNotchShellState();
}

class _DynamicNotchShellState extends State<DynamicNotchShell>
    with TrayListener, SingleTickerProviderStateMixin {
  final PcTransferService _service = PcTransferService();
  final ScrcpyMirrorService _mirrorService = ScrcpyMirrorService();
  late final AnimationController _rimController;

  _NotchMode _mode = _NotchMode.compact;
  bool _isDraggingOver = false;
  bool _isHovering = false;
  bool _hiddenForFullscreen = false;
  bool _autoStart = false;
  String? _qrPayload;

  Timer? _mousePollTimer;
  Timer? _collapseTimer;
  int _outsideTicks = 0;
  double _screenWidthPx = 1920;
  double _devicePixelRatio = 1.0;

  static const Size _compactSize = Size(255, 36);
  static const Size _expandedSize = Size(460, 178);
  static const Size _qrSize = Size(310, 340);
  static const Size _settingsSize = Size(420, 265);

  @override
  void initState() {
    super.initState();
    _rimController = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 4),
    )..repeat();
    _initAll();
  }

  Future<void> _initAll() async {
    await _service.init();
    _service.addListener(_onServiceChanged);
    _mirrorService.addListener(_onMirrorChanged);

    final display = await screenRetriever.getPrimaryDisplay();
    _devicePixelRatio = (display.scaleFactor ?? 1.0).toDouble();
    _screenWidthPx = display.size.width * _devicePixelRatio;

    await _initTray();
    _autoStart = await Win32NotchHelper.isAutoStartEnabled();
    _mirrorService.refreshAdbStatus();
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
        exit(0);
    }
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
    if (_service.currentTransfer != null && _mode == _NotchMode.compact) {
      _setMode(_NotchMode.expanded);
    } else if (_service.currentTransfer == null &&
        _mode == _NotchMode.expanded &&
        !_isHovering &&
        !_isDraggingOver) {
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
        final fs = Win32NotchHelper.isForegroundFullscreen();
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
        final centerX = _screenWidthPx / 2;
        final triggerHalfWidth = 260 * _devicePixelRatio;
        final triggerHeight = 110 * _devicePixelRatio;

        final inTopZone = cursor.y <= triggerHeight &&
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
    setState(() => _mode = next);

    final Size targetSize = switch (next) {
      _NotchMode.compact => _compactSize,
      _NotchMode.expanded => _expandedSize,
      _NotchMode.qrPair => _qrSize,
      _NotchMode.settings => _settingsSize,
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
    _mousePollTimer?.cancel();
    _collapseTimer?.cancel();
    _service.removeListener(_onServiceChanged);
    _mirrorService.removeListener(_onMirrorChanged);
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
    final rawPhoneName = hotspotOnline
        ? (target?.name ?? 'Phone Ready')
        : (adbName ?? target?.name ?? 'Hotspot Wait');
    final displayPhoneName = _dedupeWords(rawPhoneName);
    final transfer = _service.currentTransfer;

    return Scaffold(
      backgroundColor: Colors.transparent,
      body: MouseRegion(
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
        child: DropTarget(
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
            child: AnimatedBuilder(
              animation: _rimController,
              builder: (context, child) {
                final accentColor = _isDraggingOver
                    ? const Color(0xFF10B981)
                    : (transfer != null
                        ? const Color(0xFF38BDF8)
                        : (online
                            ? const Color(0xFF38BDF8)
                            : const Color(0xFFF59E0B)));
                return CustomPaint(
                  foregroundPainter: _NotchRimPainter(
                    progress: _rimController.value,
                    accentColor: accentColor,
                    intensity: _isDraggingOver || transfer != null ? 1.0 : 0.55,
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
                    colors: [
                      Color(0xFA06080D),
                      Color(0xF50D121E),
                    ],
                  ),
                  borderRadius: const BorderRadius.only(
                    bottomLeft: Radius.circular(22),
                    bottomRight: Radius.circular(22),
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: (_isDraggingOver
                              ? const Color(0xFF10B981)
                              : const Color(0xFF38BDF8))
                          .withValues(alpha: _isDraggingOver ? 0.22 : 0.08),
                      blurRadius: 12,
                      spreadRadius: -2,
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
                },
              ),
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
                      : 'Searching Hotspot / Wi-Fi...',
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: Colors.white,
                  ),
                ),
              ),
              _pillButton(Icons.upload_file_rounded, 'Send', _pickAndSendFile),
              const SizedBox(width: 5),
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
              _pillButton(Icons.power_settings_new_rounded, '', () => exit(0)),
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
          const SizedBox(height: 10),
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
                      _service.activeTargetDeviceId = dev.deviceId;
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
                  )),
          ),
        ],
      ),
    );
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
            'Connect Laptop to Phone Hotspot first, then scan.',
            style: TextStyle(fontSize: 11, color: Colors.white.withValues(alpha: 0.7)),
            textAlign: TextAlign.center,
          ),
        ],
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
                  () => exit(0)),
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

class _NotchRimPainter extends CustomPainter {
  final double progress;
  final Color accentColor;
  final double intensity;

  _NotchRimPainter({
    required this.progress,
    required this.accentColor,
    required this.intensity,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final rrect = RRect.fromRectAndCorners(
      rect.deflate(0.75),
      bottomLeft: const Radius.circular(22),
      bottomRight: const Radius.circular(22),
    );

    // Subtle hairline base border
    final basePaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.0
      ..color = Colors.white.withValues(alpha: 0.10);
    canvas.drawRRect(rrect, basePaint);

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

    canvas.drawRRect(rrect, sweepPaint);
  }

  @override
  bool shouldRepaint(covariant _NotchRimPainter oldDelegate) {
    return oldDelegate.progress != progress ||
        oldDelegate.accentColor != accentColor ||
        oldDelegate.intensity != intensity;
  }
}
