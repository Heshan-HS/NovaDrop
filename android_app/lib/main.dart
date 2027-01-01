import 'dart:async';
import 'dart:io';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:notch_shared/notch_protocol.dart';
import 'package:open_filex/open_filex.dart';
import 'package:path/path.dart' as p;
import 'package:permission_handler/permission_handler.dart';
import 'package:receive_sharing_intent/receive_sharing_intent.dart';

import 'services/android_transfer_service.dart';

@pragma('vm:entry-point')
void startCallback() {
  FlutterForegroundTask.setTaskHandler(_KeepAliveTaskHandler());
}

class _KeepAliveTaskHandler extends TaskHandler {
  @override
  Future<void> onStart(DateTime timestamp, TaskStarter starter) async {}

  @override
  void onRepeatEvent(DateTime timestamp) {}

  @override
  Future<void> onDestroy(DateTime timestamp, bool isTimeout) async {}
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  FlutterForegroundTask.initCommunicationPort();
  runApp(const NotchDropAndroidApp());
}

class NotchDropAndroidApp extends StatelessWidget {
  const NotchDropAndroidApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'Nova Drop',
      theme: ThemeData.dark(useMaterial3: true).copyWith(
        scaffoldBackgroundColor: const Color(0xFF0A0A0D),
        colorScheme: const ColorScheme.dark(
          primary: Color(0xFF10B981),
          surface: Color(0xFF141418),
        ),
      ),
      home: const HomeScreen(),
    );
  }
}

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> with WidgetsBindingObserver {
  final AndroidTransferService _service = AndroidTransferService();
  StreamSubscription<List<SharedMediaFile>>? _shareSub;
  bool _bgServiceRunning = false;
  bool _notifAccessEnabled = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _bootstrap();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _refreshNotifAccess();
    }
  }

  Future<void> _refreshNotifAccess() async {
    final enabled = await _service.isNotificationAccessEnabled();
    if (mounted) setState(() => _notifAccessEnabled = enabled);
  }

  Future<void> _bootstrap() async {
    await _requestPermissions();
    await _service.init();
    _service.addListener(_onServiceChanged);
    await _startForegroundKeepAlive();
    _initShareIntentListener();
    await _refreshNotifAccess();
    if (mounted) setState(() {});
  }

  Future<void> _requestPermissions() async {
    await [
      Permission.notification,
      Permission.camera,
      Permission.storage,
      Permission.phone,
      Permission.contacts,
    ].request();

    if (Platform.isAndroid) {
      final bat = await Permission.ignoreBatteryOptimizations.status;
      if (!bat.isGranted) {
        await Permission.ignoreBatteryOptimizations.request();
      }
      final info = await DeviceInfoPlugin().androidInfo;
      if (info.version.sdkInt >= 30) {
        final manage = await Permission.manageExternalStorage.status;
        if (!manage.isGranted) {
          await Permission.manageExternalStorage.request();
        }
      }
    }
  }

  Future<void> _startForegroundKeepAlive() async {
    FlutterForegroundTask.init(
      androidNotificationOptions: AndroidNotificationOptions(
        channelId: 'notchdrop_bg',
        channelName: 'Nova Drop Receiver',
        channelDescription: 'Keeps local Hotspot file receiver active',
        channelImportance: NotificationChannelImportance.LOW,
        priority: NotificationPriority.LOW,
      ),
      iosNotificationOptions: const IOSNotificationOptions(),
      foregroundTaskOptions: ForegroundTaskOptions(
        eventAction: ForegroundTaskEventAction.repeat(15000),
        allowWakeLock: true,
        allowWifiLock: true,
      ),
    );

    if (!await FlutterForegroundTask.isRunningService) {
      await FlutterForegroundTask.startService(
        serviceId: 489,
        notificationTitle: 'Nova Drop Active',
        notificationText: 'Ready to receive files from your Windows Laptop',
        callback: startCallback,
      );
    }
    _bgServiceRunning = await FlutterForegroundTask.isRunningService;
  }

  void _initShareIntentListener() {
    _shareSub = ReceiveSharingIntent.instance.getMediaStream().listen((files) {
      _handleSharedFiles(files);
    });
    ReceiveSharingIntent.instance.getInitialMedia().then((files) {
      if (files.isNotEmpty) {
        _handleSharedFiles(files);
        ReceiveSharingIntent.instance.reset();
      }
    });
  }

  Future<void> _handleSharedFiles(List<SharedMediaFile> files) async {
    final paths = files.map((f) => f.path).where((p) => p.isNotEmpty).toList();
    if (paths.isNotEmpty) {
      await _service.sendFilesToLaptop(paths);
    }
  }

  void _onServiceChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _pickAndSend() async {
    final files = await FilePicker.pickFiles();
    final paths = files.map((f) => f.path).whereType<String>().toList();
    if (paths.isNotEmpty) {
      await _service.sendFilesToLaptop(paths);
    }
  }

  Future<void> _openReceivedFile(ReceivedItem item) async {
    final file = File(item.path);
    if (!await file.exists()) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('File not found: ${item.fileName}')),
      );
      return;
    }

    final ext = p.extension(item.fileName).toLowerCase();
    String? mimeType;
    if (ext == '.apk') {
      final installStatus = await Permission.requestInstallPackages.status;
      if (!installStatus.isGranted) {
        final req = await Permission.requestInstallPackages.request();
        if (!req.isGranted) {
          if (!mounted) return;
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('Please allow "Install unknown apps" for Nova Drop, then tap again.'),
            ),
          );
          return;
        }
      }
      mimeType = 'application/vnd.android.package-archive';
    } else if (ext == '.pdf') {
      mimeType = 'application/pdf';
    } else if (ext == '.zip') {
      mimeType = 'application/zip';
    }

    final result = await OpenFilex.open(item.path, type: mimeType);
    if (result.type != ResultType.done && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Could not open ${item.fileName}: ${result.message}')),
      );
    }
  }

  IconData _iconForFile(String fileName) {
    final ext = p.extension(fileName).toLowerCase();
    if (ext == '.apk') return Icons.android_rounded;
    if ({'.jpg', '.jpeg', '.png', '.webp', '.gif', '.heic'}.contains(ext)) {
      return Icons.image_rounded;
    }
    if ({'.mp4', '.mov', '.mkv', '.webm', '.avi'}.contains(ext)) {
      return Icons.videocam_rounded;
    }
    if (ext == '.pdf') return Icons.picture_as_pdf_rounded;
    if ({'.zip', '.rar', '.7z', '.tar'}.contains(ext)) {
      return Icons.folder_zip_rounded;
    }
    return Icons.insert_drive_file_rounded;
  }

  Future<void> _openQrScanner() async {
    final scanned = await Navigator.of(context).push<String>(
      MaterialPageRoute(builder: (_) => const QrScanScreen()),
    );
    if (scanned == null) return;
    final error = await _service.pairFromQrJson(scanned);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(error ?? 'Laptop Paired! Turn on Hotspot & connect PC.'),
        backgroundColor: error == null ? const Color(0xFF10B981) : Colors.redAccent,
      ),
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _shareSub?.cancel();
    _service.removeListener(_onServiceChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final connected = _service.isLaptopConnected;
    final laptop = _service.activeLaptop;
    final t = _service.currentTransfer;

    return Scaffold(
      appBar: AppBar(
        backgroundColor: const Color(0xFF0A0A0D),
        title: const Text(
          'Nova Drop',
          style: TextStyle(fontWeight: FontWeight.w700, fontSize: 18),
        ),
        actions: [
          IconButton(
            onPressed: _openQrScanner,
            icon: const Icon(Icons.qr_code_scanner_rounded),
            tooltip: 'Pair Laptop QR',
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          // Connection Status Card
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: const Color(0xFF141418),
              borderRadius: BorderRadius.circular(18),
              border: Border.all(
                color: connected
                    ? const Color(0xFF10B981).withValues(alpha: 0.5)
                    : Colors.white.withValues(alpha: 0.1),
              ),
            ),
            child: Row(
              children: [
                Container(
                  width: 12,
                  height: 12,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: connected ? const Color(0xFF10B981) : const Color(0xFFF59E0B),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        connected
                            ? 'Connected: ${laptop?.name ?? 'Laptop'}'
                            : (_service.pairedLaptops.isEmpty
                                ? 'Pair your laptop once to start'
                                : 'Searching for Laptop...'),
                        style: const TextStyle(
                            fontSize: 15, fontWeight: FontWeight.w600),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        connected
                            ? 'Hotspot LAN Ready • Background: ${_bgServiceRunning ? "ON" : "OFF"}'
                            : (_service.pairedLaptops.isEmpty
                                ? 'Open the laptop notch, press Pair, then tap the scan button above'
                                : 'Turn on Hotspot & open Nova Drop on Laptop (auto-connects)'),
                        style: TextStyle(
                          fontSize: 12,
                          color: Colors.white.withValues(alpha: 0.65),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),

          // Primary Actions
          Row(
            children: [
              Expanded(
                child: FilledButton.icon(
                  onPressed: _pickAndSend,
                  style: FilledButton.styleFrom(
                    backgroundColor: const Color(0xFF10B981),
                    foregroundColor: Colors.black,
                    padding: const EdgeInsets.symmetric(vertical: 14),
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14)),
                  ),
                  icon: const Icon(Icons.upload_rounded),
                  label: const Text('Send to Laptop',
                      style: TextStyle(fontWeight: FontWeight.w700)),
                ),
              ),
              const SizedBox(width: 10),
              OutlinedButton.icon(
                onPressed: () async {
                  final data = await Clipboard.getData(Clipboard.kTextPlain);
                  final text = data?.text ?? '';
                  if (text.trim().isEmpty) {
                    if (!context.mounted) return;
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(content: Text('Clipboard is empty')),
                    );
                    return;
                  }
                  _service.sendClipboardToLaptop(text);
                  if (!context.mounted) return;
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text('Clipboard sent to Laptop!'),
                      backgroundColor: Color(0xFF10B981),
                    ),
                  );
                },
                style: OutlinedButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(14)),
                ),
                icon: const Icon(Icons.content_paste_go_rounded),
                label: const Text('Paste PC'),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            decoration: BoxDecoration(
              color: const Color(0xFF141418),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(
                color: _notifAccessEnabled
                    ? const Color(0xFF10B981).withValues(alpha: 0.4)
                    : Colors.amber.withValues(alpha: 0.4),
              ),
            ),
            child: Row(
              children: [
                Icon(
                  _notifAccessEnabled
                      ? Icons.notifications_active_rounded
                      : Icons.notifications_off_rounded,
                  size: 18,
                  color: _notifAccessEnabled
                      ? const Color(0xFF10B981)
                      : Colors.amber,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        'PC Notch Alerts & WhatsApp Reply',
                        style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                      ),
                      Text(
                        _notifAccessEnabled
                            ? 'Active (No Dev Options needed)'
                            : 'Tap Enable to mirror WhatsApp, Calls & OTPs',
                        style: TextStyle(
                          fontSize: 11,
                          color: Colors.white.withValues(alpha: 0.6),
                        ),
                      ),
                    ],
                  ),
                ),
                TextButton(
                  onPressed: _service.openNotificationAccessSettings,
                  child: Text(_notifAccessEnabled ? 'Settings' : 'Enable'),
                ),
              ],
            ),
          ),

          if (t != null) ...[
            const SizedBox(height: 14),
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: const Color(0xFF141418),
                borderRadius: BorderRadius.circular(16),
                border: Border.all(color: Colors.white.withValues(alpha: 0.12)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Expanded(
                        child: Text(
                          t.status == TransferStatus.failed
                              ? (t.error ?? 'Failed')
                              : '${t.direction == TransferDirection.outgoing ? 'Sending' : 'Receiving'}: ${t.fileName}',
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontWeight: FontWeight.w600),
                        ),
                      ),
                      Text(
                        formatSpeed(t.speedBytesPerSec),
                        style: const TextStyle(fontSize: 12, color: Colors.white70),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  LinearProgressIndicator(
                    value: t.status == TransferStatus.completed
                        ? 1.0
                        : (t.totalBytes > 0 ? t.progress : null),
                    minHeight: 6,
                    borderRadius: BorderRadius.circular(6),
                  ),
                ],
              ),
            ),
          ],

          const SizedBox(height: 20),
          Text(
            'Received Files (Downloads/Nova Drop)',
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: Colors.white.withValues(alpha: 0.75),
            ),
          ),
          const SizedBox(height: 8),
          if (_service.recentItems.isEmpty)
            Container(
              padding: const EdgeInsets.all(24),
              decoration: BoxDecoration(
                color: const Color(0xFF141418),
                borderRadius: BorderRadius.circular(16),
              ),
              child: Text(
                'Drag any image, file, or setup onto your Laptop Notch and it will appear here instantly.',
                textAlign: TextAlign.center,
                style: TextStyle(color: Colors.white.withValues(alpha: 0.5)),
              ),
            )
          else
            ..._service.recentItems.map(
              (item) => Card(
                color: const Color(0xFF141418),
                margin: const EdgeInsets.only(bottom: 8),
                child: ListTile(
                  leading: Icon(_iconForFile(item.fileName),
                      color: const Color(0xFF10B981)),
                  title: Text(item.fileName, overflow: TextOverflow.ellipsis),
                  subtitle: Text(formatBytes(item.sizeBytes)),
                  trailing: IconButton(
                    icon: const Icon(Icons.open_in_new_rounded, size: 20),
                    onPressed: () => _openReceivedFile(item),
                  ),
                  onTap: () => _openReceivedFile(item),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class QrScanScreen extends StatefulWidget {
  const QrScanScreen({super.key});

  @override
  State<QrScanScreen> createState() => _QrScanScreenState();
}

class _QrScanScreenState extends State<QrScanScreen> {
  bool _handled = false;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Scan Laptop Notch QR')),
      body: MobileScanner(
        onDetect: (capture) {
          if (_handled) return;
          for (final barcode in capture.barcodes) {
            final value = barcode.rawValue;
            if (value != null && value.contains('notchdrop')) {
              _handled = true;
              Navigator.of(context).pop(value);
              break;
            }
          }
        },
      ),
    );
  }
}
