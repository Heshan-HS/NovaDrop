import 'dart:async';
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

class MediaSessionState {
  final bool hasSession;
  final String title;
  final String artist;
  final String albumTitle;
  final String appName;
  final String trackKey;
  final bool isPlaying;
  final int positionMs;
  final int durationMs;
  final bool canPlayPause;
  final bool canNext;
  final bool canPrevious;
  final bool canSeek;
  final Uint8List? thumbnailBytes;
  final Color accentColor;

  const MediaSessionState({
    this.hasSession = false,
    this.title = '',
    this.artist = '',
    this.albumTitle = '',
    this.appName = '',
    this.trackKey = '',
    this.isPlaying = false,
    this.positionMs = 0,
    this.durationMs = 0,
    this.canPlayPause = false,
    this.canNext = false,
    this.canPrevious = false,
    this.canSeek = false,
    this.thumbnailBytes,
    this.accentColor = const Color(0xFF38BDF8),
  });

  MediaSessionState copyWith({
    Color? accentColor,
    Uint8List? thumbnailBytes,
    int? positionMs,
  }) {
    return MediaSessionState(
      hasSession: hasSession,
      title: title,
      artist: artist,
      albumTitle: albumTitle,
      appName: appName,
      trackKey: trackKey,
      isPlaying: isPlaying,
      positionMs: positionMs ?? this.positionMs,
      durationMs: durationMs,
      canPlayPause: canPlayPause,
      canNext: canNext,
      canPrevious: canPrevious,
      canSeek: canSeek,
      thumbnailBytes: thumbnailBytes ?? this.thumbnailBytes,
      accentColor: accentColor ?? this.accentColor,
    );
  }

  Map<String, dynamic> toSyncJson({bool includeThumbnail = true}) => {
        'hasSession': hasSession,
        'title': title,
        'artist': artist,
        'albumTitle': albumTitle,
        'appName': appName,
        'trackKey': trackKey,
        'isPlaying': isPlaying,
        'positionMs': positionMs,
        'durationMs': durationMs,
        'canPlayPause': canPlayPause,
        'canNext': canNext,
        'canPrevious': canPrevious,
        'canSeek': canSeek,
        'accentColor': accentColor.toARGB32(),
        if (includeThumbnail && thumbnailBytes != null)
          'thumbnailB64': base64Encode(thumbnailBytes!),
      };

  static MediaSessionState fromSyncJson(
    Map<String, dynamic> map, {
    Uint8List? cachedThumb,
  }) {
    final b64 = map['thumbnailB64'] as String?;
    final thumb = b64 != null && b64.isNotEmpty ? base64Decode(b64) : cachedThumb;
    return MediaSessionState(
      hasSession: (map['hasSession'] as bool?) ?? false,
      title: (map['title'] as String?) ?? '',
      artist: (map['artist'] as String?) ?? '',
      albumTitle: (map['albumTitle'] as String?) ?? '',
      appName: (map['appName'] as String?) ?? '',
      trackKey: (map['trackKey'] as String?) ?? '',
      isPlaying: (map['isPlaying'] as bool?) ?? false,
      positionMs: (map['positionMs'] as num?)?.toInt() ?? 0,
      durationMs: (map['durationMs'] as num?)?.toInt() ?? 0,
      canPlayPause: (map['canPlayPause'] as bool?) ?? false,
      canNext: (map['canNext'] as bool?) ?? false,
      canPrevious: (map['canPrevious'] as bool?) ?? false,
      canSeek: (map['canSeek'] as bool?) ?? false,
      thumbnailBytes: thumb,
      accentColor: Color((map['accentColor'] as num?)?.toInt() ?? 0xFF38BDF8),
    );
  }
}

class PcMediaService extends ChangeNotifier {
  static const MethodChannel _channel = MethodChannel('nova_drop/media');

  final bool isFollower;
  final Future<void> Function(Map<String, dynamic> action)? onFollowerAction;
  final void Function()? onSyncMetadataChanged;
  final void Function(List<double> bands, double peak, bool active)?
      onSpectrumFrame;

  PcMediaService({
    required this.isFollower,
    this.onFollowerAction,
    this.onSyncMetadataChanged,
    this.onSpectrumFrame,
  });

  MediaSessionState _media = const MediaSessionState();
  MediaSessionState get media => _media;

  List<double> _bands = List<double>.filled(16, 0.0);
  List<double> get bands => _bands;

  double _peak = 0.0;
  double get peak => _peak;

  bool _isAudioActive = false;
  bool get isAudioActive => _isAudioActive;

  double _volumeLevel = 1.0;
  double get volumeLevel => _volumeLevel;

  bool _isMuted = false;
  bool get isMuted => _isMuted;

  Timer? _metaTimer;
  Timer? _spectrumTimer;
  String _lastColorKey = '';
  int _lastThumbSig = 0;
  Color _cachedAccent = const Color(0xFF38BDF8);
  int _idleTicks = 0;
  bool _disposed = false;

  Future<void> init() async {
    if (isFollower) return;
    try {
      await _channel.invokeMethod('start');
    } catch (_) {}
    await _pollMetadata();
    _metaTimer = Timer.periodic(const Duration(milliseconds: 420), (_) {
      unawaited(_pollMetadata());
    });
    _scheduleSpectrumTick(36);
  }

  void _scheduleSpectrumTick(int ms) {
    _spectrumTimer?.cancel();
    if (_disposed) return;
    _spectrumTimer = Timer(Duration(milliseconds: ms), () async {
      await _pollSpectrum();
      final fast = _media.isPlaying || _isAudioActive;
      if (!fast) {
        _idleTicks++;
      } else {
        _idleTicks = 0;
      }
      _scheduleSpectrumTick(_idleTicks > 20 ? 220 : 34);
    });
  }

  Future<void> _pollMetadata() async {
    if (_disposed || isFollower) return;
    try {
      final raw = await _channel.invokeMapMethod<String, dynamic>('getMediaState');
      final vol = await _channel.invokeMapMethod<String, dynamic>('getVolume');
      var changed = false;

      if (vol != null) {
        final lvl = (vol['level'] as num?)?.toDouble() ?? _volumeLevel;
        final mut = (vol['muted'] as bool?) ?? _isMuted;
        if ((lvl - _volumeLevel).abs() > 0.01 || mut != _isMuted) {
          _volumeLevel = lvl;
          _isMuted = mut;
          changed = true;
        }
      }

      if (raw != null) {
        final hasSession = (raw['hasSession'] as bool?) ?? false;
        final trackKey = (raw['trackKey'] as String?) ?? '';
        final thumb = raw['thumbnail'] as Uint8List?;
        final thumbSig = _thumbSignature(thumb);
        final thumbChanged = thumbSig != _lastThumbSig;
        if (hasSession && (trackKey != _lastColorKey || thumbChanged)) {
          _lastColorKey = trackKey;
          _lastThumbSig = thumbSig;
          if (thumb != null && thumb.isNotEmpty) {
            unawaited(_extractAccent(trackKey, thumb));
          } else {
            _cachedAccent = const Color(0xFF38BDF8);
          }
        } else if (!hasSession) {
          _lastColorKey = '';
          _lastThumbSig = 0;
          _cachedAccent = const Color(0xFF38BDF8);
        }

        final next = MediaSessionState(
          hasSession: hasSession,
          title: (raw['title'] as String?) ?? '',
          artist: (raw['artist'] as String?) ?? '',
          albumTitle: (raw['albumTitle'] as String?) ?? '',
          appName: (raw['appName'] as String?) ?? '',
          trackKey: trackKey,
          isPlaying: (raw['isPlaying'] as bool?) ?? false,
          positionMs: (raw['positionMs'] as num?)?.toInt() ?? 0,
          durationMs: (raw['durationMs'] as num?)?.toInt() ?? 0,
          canPlayPause: (raw['canPlayPause'] as bool?) ?? false,
          canNext: (raw['canNext'] as bool?) ?? false,
          canPrevious: (raw['canPrevious'] as bool?) ?? false,
          canSeek: (raw['canSeek'] as bool?) ?? false,
          thumbnailBytes: thumb,
          accentColor: _cachedAccent,
        );

        final metaChanged = next.hasSession != _media.hasSession ||
            next.trackKey != _media.trackKey ||
            thumbChanged ||
            next.isPlaying != _media.isPlaying ||
            (next.positionMs - _media.positionMs).abs() >= 900 ||
            next.durationMs != _media.durationMs;

        _media = next;
        if (metaChanged || changed) {
          notifyListeners();
          onSyncMetadataChanged?.call();
        } else {
          notifyListeners();
        }
      }
    } catch (_) {}
  }

  Future<void> _pollSpectrum() async {
    if (_disposed || isFollower) return;
    try {
      final raw = await _channel.invokeMapMethod<String, dynamic>('getAudioSpectrum');
      if (raw == null) return;
      final peak = (raw['peak'] as num?)?.toDouble() ?? 0.0;
      final active = (raw['isActive'] as bool?) ?? false;
      final list = (raw['bands'] as List<dynamic>? ?? const [])
          .map((e) => (e as num).toDouble())
          .toList();
      if (list.length == 16) {
        final wasActive = _isAudioActive;
        _bands = list;
        _peak = peak;
        _isAudioActive = active;
        if (active || wasActive) {
          notifyListeners();
          onSpectrumFrame?.call(list, peak, active);
        }
      }
    } catch (_) {}
  }

  static int _thumbSignature(Uint8List? bytes) {
    if (bytes == null || bytes.isEmpty) return 0;
    final len = bytes.length;
    return len ^
        (bytes[0] << 8) ^
        (bytes[len >> 1] << 16) ^
        (bytes[len - 1] << 24);
  }

  Future<void> _extractAccent(String key, Uint8List bytes) async {
    try {
      final completer = Completer<ui.Image>();
      ui.decodeImageFromList(bytes, completer.complete);
      final img = await completer.future.timeout(const Duration(seconds: 2));
      final data = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
      img.dispose();
      if (data == null || key != _lastColorKey) return;

      final pixels = data.buffer.asUint8List();
      double bestScore = -1;
      int bestR = 56, bestG = 189, bestB = 248;
      // Sample every 12th pixel for fast O(1) color extraction
      for (var i = 0; i + 3 < pixels.length; i += 48) {
        final r = pixels[i];
        final g = pixels[i + 1];
        final b = pixels[i + 2];
        final a = pixels[i + 3];
        if (a < 180) continue;
        final hsl = HSLColor.fromColor(Color.fromARGB(255, r, g, b));
        if (hsl.lightness < 0.22 || hsl.lightness > 0.85) continue;
        final score = hsl.saturation * 2.0 + (0.5 - (hsl.lightness - 0.55).abs());
        if (score > bestScore) {
          bestScore = score;
          bestR = r;
          bestG = g;
          bestB = b;
        }
      }
      if (bestScore > 0.25 && key == _lastColorKey) {
        _cachedAccent = Color.fromARGB(255, bestR, bestG, bestB);
        _media = _media.copyWith(accentColor: _cachedAccent);
        notifyListeners();
        onSyncMetadataChanged?.call();
      }
    } catch (_) {}
  }

  Future<void> playPause() => _control('playPause');
  Future<void> nextTrack() => _control('next');
  Future<void> previousTrack() => _control('previous');
  Future<void> seekTo(int positionMs) =>
      _control('seek', positionMs: positionMs);

  Future<void> _control(String action, {int positionMs = 0}) async {
    if (isFollower) {
      await onFollowerAction?.call({
        'action': 'mediaControl',
        'mediaAction': action,
        'positionMs': positionMs,
      });
      return;
    }
    try {
      await _channel.invokeMethod('mediaControl', {
        'action': action,
        'positionMs': positionMs,
      });
      await Future.delayed(const Duration(milliseconds: 120));
      await _pollMetadata();
    } catch (_) {}
  }

  Future<void> setVolume(double level) async {
    final clamped = level.clamp(0.0, 1.0);
    _volumeLevel = clamped;
    if (clamped > 0.01) _isMuted = false;
    notifyListeners();
    if (isFollower) {
      await onFollowerAction?.call({'action': 'setVolume', 'level': clamped});
      return;
    }
    try {
      await _channel.invokeMethod('setVolume', {'level': clamped});
      onSyncMetadataChanged?.call();
    } catch (_) {}
  }

  Future<void> toggleMute() async {
    _isMuted = !_isMuted;
    notifyListeners();
    if (isFollower) {
      await onFollowerAction?.call({'action': 'toggleMute'});
      return;
    }
    try {
      await _channel.invokeMethod('toggleMute');
      await _pollMetadata();
    } catch (_) {}
  }

  void applyRemoteMediaState(Map<String, dynamic> data) {
    if (!isFollower) return;
    final m = data['media'] as Map<String, dynamic>?;
    if (m != null) {
      final cached = (_media.trackKey == (m['trackKey'] as String?))
          ? _media.thumbnailBytes
          : null;
      _media = MediaSessionState.fromSyncJson(m, cachedThumb: cached);
    }
    if (data.containsKey('volumeLevel')) {
      _volumeLevel = (data['volumeLevel'] as num).toDouble();
    }
    if (data.containsKey('isMuted')) {
      _isMuted = (data['isMuted'] as bool?) ?? false;
    }
    notifyListeners();
  }

  void applyRemoteSpectrum(Map<String, dynamic> data) {
    if (!isFollower) return;
    final list = (data['bands'] as List<dynamic>? ?? const [])
        .map((e) => (e as num).toDouble())
        .toList();
    if (list.length == 16) {
      _bands = list;
      _peak = (data['peak'] as num?)?.toDouble() ?? 0.0;
      _isAudioActive = (data['isActive'] as bool?) ?? false;
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _metaTimer?.cancel();
    _spectrumTimer?.cancel();
    super.dispose();
  }
}
