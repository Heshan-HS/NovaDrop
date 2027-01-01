import 'dart:io';
import 'package:path/path.dart' as p;

/// Fixed ports for zero-config offline Hotspot & LAN operation.
class NotchPorts {
  static const int androidServer = 48900;
  static const int udpDiscovery = 48901;
  static const int windowsServer = 48902;

  /// Android's own listener for alerts, which also runs while the app is closed.
  static const int androidNative = 48903;
}

/// Shared HTTP headers (lowercase for dart:io HttpHeaders compatibility).
class NotchHeaders {
  static const String nonce = 'x-notch-nonce';
  static const String signature = 'x-notch-signature';
  static const String localSecret = 'x-notch-local';
  static const String deviceId = 'x-notch-device-id';
  static const String deviceName = 'x-notch-device-name';
  static const String fileName = 'x-notch-file-name';
  static const String fileSize = 'x-notch-file-size';
  static const String transferId = 'x-notch-transfer-id';
}

enum TransferDirection { outgoing, incoming }

enum TransferStatus { transferring, completed, failed }

class PairedDevice {
  final String deviceId;
  final String name;
  final String pairToken;
  final String platform; // 'android' | 'windows'
  String? lastKnownIp;
  int? lastKnownPort;

  PairedDevice({
    required this.deviceId,
    required this.name,
    required this.pairToken,
    required this.platform,
    this.lastKnownIp,
    this.lastKnownPort,
  });

  Map<String, dynamic> toJson() => {
        'deviceId': deviceId,
        'name': name,
        'pairToken': pairToken,
        'platform': platform,
        'lastKnownIp': lastKnownIp,
        'lastKnownPort': lastKnownPort,
      };

  factory PairedDevice.fromJson(Map<String, dynamic> json) => PairedDevice(
        deviceId: json['deviceId'] as String,
        name: json['name'] as String,
        pairToken: json['pairToken'] as String,
        platform: (json['platform'] as String?) ?? 'android',
        lastKnownIp: json['lastKnownIp'] as String?,
        lastKnownPort: json['lastKnownPort'] as int?,
      );
}

class TransferState {
  final String id;
  final String fileName;
  final int totalBytes;
  final int transferredBytes;
  final double speedBytesPerSec;
  final TransferDirection direction;
  final TransferStatus status;
  final String? savedPath;
  final String? error;
  final String peerName;

  const TransferState({
    required this.id,
    required this.fileName,
    required this.totalBytes,
    required this.transferredBytes,
    required this.speedBytesPerSec,
    required this.direction,
    required this.status,
    required this.peerName,
    this.savedPath,
    this.error,
  });

  double get progress =>
      totalBytes > 0 ? (transferredBytes / totalBytes).clamp(0.0, 1.0) : 0.0;

  TransferState copyWith({
    int? transferredBytes,
    double? speedBytesPerSec,
    TransferStatus? status,
    String? savedPath,
    String? error,
  }) =>
      TransferState(
        id: id,
        fileName: fileName,
        totalBytes: totalBytes,
        transferredBytes: transferredBytes ?? this.transferredBytes,
        speedBytesPerSec: speedBytesPerSec ?? this.speedBytesPerSec,
        direction: direction,
        status: status ?? this.status,
        peerName: peerName,
        savedPath: savedPath ?? this.savedPath,
        error: error ?? this.error,
      );
}

String formatBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  if (bytes < 1024 * 1024 * 1024) {
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
  return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
}

String formatSpeed(double bytesPerSec) {
  if (bytesPerSec <= 0) return '0 MB/s';
  if (bytesPerSec < 1024 * 1024) {
    return '${(bytesPerSec / 1024).toStringAsFixed(0)} KB/s';
  }
  return '${(bytesPerSec / (1024 * 1024)).toStringAsFixed(1)} MB/s';
}

/// Prevents path traversal and strips Windows-illegal filename characters.
String sanitizeFileName(String rawName) {
  final base = p.basename(rawName).trim();
  final cleaned = base.replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1F]'), '_');
  if (cleaned.isEmpty || cleaned == '.' || cleaned == '..') {
    return 'notchdrop_file_${DateTime.now().millisecondsSinceEpoch}';
  }
  return cleaned;
}

/// Returns a non-colliding file path inside [dirPath], e.g., `photo (1).jpg`.
Future<String> uniqueSavePath(String dirPath, String rawFileName) async {
  final dir = Directory(dirPath);
  if (!await dir.exists()) {
    await dir.create(recursive: true);
  }
  final safeName = sanitizeFileName(rawFileName);
  final ext = p.extension(safeName);
  final stem = p.basenameWithoutExtension(safeName);

  var candidate = p.join(dirPath, safeName);
  var counter = 1;
  while (await File(candidate).exists()) {
    candidate = p.join(dirPath, '$stem ($counter)$ext');
    counter++;
  }
  return candidate;
}
