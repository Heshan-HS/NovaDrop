import 'dart:ffi';
import 'dart:io';
import 'package:ffi/ffi.dart';
import 'package:win32/win32.dart';

class Win32NotchHelper {
  static const int _vkLButton = 0x01;
  static HWND? _notchHwnd;

  /// Marks the active Flutter window as a ToolWindow so it never shows in
  /// Alt+Tab or the Taskbar, and keeps it topmost.
  static void configureToolWindow() {
    final active = GetActiveWindow();
    if (!active.isNull) {
      _notchHwnd = active;
    }
    final hwnd = _notchHwnd;
    if (hwnd == null || hwnd.isNull) return;

    final exStyle = GetWindowLongPtr(hwnd, GWL_EXSTYLE).value;
    final newStyle =
        (exStyle | WS_EX_TOOLWINDOW | WS_EX_TOPMOST) & ~WS_EX_APPWINDOW;
    SetWindowLongPtr(hwnd, GWL_EXSTYLE, newStyle);

    SetWindowPos(
      hwnd,
      HWND_TOPMOST,
      0,
      0,
      0,
      0,
      SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE,
    );
  }

  /// Returns true if the primary mouse button is currently held down (dragging).
  static bool isLeftMouseDown() {
    return (GetAsyncKeyState(_vkLButton) & 0x8000) != 0;
  }

  /// Returns current physical cursor position (x, y) in screen coordinates.
  static ({int x, int y})? getCursorPos() {
    final point = calloc<POINT>();
    try {
      if (GetCursorPos(point).value) {
        return (x: point.ref.x, y: point.ref.y);
      }
      return null;
    } finally {
      calloc.free(point);
    }
  }

  /// Returns true if the physical cursor is currently inside our Notch window's
  /// exact physical screen rectangle (works even when another app is focused!).
  static bool isCursorInsideWindow() {
    final hwnd = _notchHwnd;
    if (hwnd == null || hwnd.isNull) return false;
    final pt = calloc<POINT>();
    final rect = calloc<RECT>();
    try {
      if (!GetCursorPos(pt).value || !GetWindowRect(hwnd, rect).value) {
        return false;
      }
      return pt.ref.x >= rect.ref.left &&
          pt.ref.x <= rect.ref.right &&
          pt.ref.y >= rect.ref.top &&
          pt.ref.y <= rect.ref.bottom;
    } finally {
      calloc.free(pt);
      calloc.free(rect);
    }
  }

  /// Returns the primary monitor work area (excluding Taskbar) in physical pixels.
  static ({int left, int top, int width, int height}) getWorkArea() {
    final rect = calloc<RECT>();
    try {
      if (SystemParametersInfo(
              SPI_GETWORKAREA, 0, rect, const SYSTEM_PARAMETERS_INFO_UPDATE_FLAGS(0))
          .value) {
        return (
          left: rect.ref.left,
          top: rect.ref.top,
          width: rect.ref.right - rect.ref.left,
          height: rect.ref.bottom - rect.ref.top,
        );
      }
    } catch (_) {} finally {
      calloc.free(rect);
    }
    final w = GetSystemMetrics(SM_CXSCREEN);
    final h = GetSystemMetrics(SM_CYSCREEN);
    return (left: 0, top: 0, width: w, height: h - 48);
  }

  /// Returns true if the foreground window title contains [titleSubstr].
  static bool isForegroundTitleContains(String titleSubstr) {
    final fg = GetForegroundWindow();
    if (fg.isNull) return false;
    final buf = wsalloc(256);
    try {
      final len = GetWindowText(fg, buf, 256).value;
      if (len <= 0) return false;
      return buf.toDartString(length: len).contains(titleSubstr);
    } catch (_) {
      return false;
    } finally {
      free(buf);
    }
  }

  /// Returns true if a specific virtual key (e.g., VK_UP=0x26, VK_DOWN=0x28) is pressed.
  static bool isKeyPressed(int vkCode) {
    return (GetAsyncKeyState(vkCode) & 0x8000) != 0;
  }

  /// Returns true when a real app (e.g. YouTube fullscreen or a game) is fullscreen.
  /// Explicitly ignores the Windows Desktop (Progman / WorkerW) and Taskbar!
  static bool isForegroundFullscreen({
    ({double left, double top, double width, double height})? monitorRect,
  }) {
    final fg = GetForegroundWindow();
    if (fg.isNull) return false;
    if (_notchHwnd != null && fg == _notchHwnd) return false;

    final classBuf = wsalloc(256);
    final rect = calloc<RECT>();
    try {
      final len = GetClassName(fg, classBuf, 256).value;
      if (len > 0) {
        final cls = classBuf.toDartString(length: len);
        if (cls == 'Progman' ||
            cls == 'WorkerW' ||
            cls == 'Shell_TrayWnd' ||
            cls == 'Shell_SecondaryTrayWnd') {
          return false;
        }
      }
      if (!GetWindowRect(fg, rect).value) return false;
      if (monitorRect != null) {
        return rect.ref.left <= monitorRect.left + 2 &&
            rect.ref.top <= monitorRect.top + 2 &&
            rect.ref.right >= monitorRect.left + monitorRect.width - 2 &&
            rect.ref.bottom >= monitorRect.top + monitorRect.height - 2;
      }
      final screenW = GetSystemMetrics(SM_CXSCREEN);
      final screenH = GetSystemMetrics(SM_CYSCREEN);
      return rect.ref.left <= 0 &&
          rect.ref.top <= 0 &&
          rect.ref.right >= screenW &&
          rect.ref.bottom >= screenH;
    } catch (_) {
      return false;
    } finally {
      free(classBuf);
      calloc.free(rect);
    }
  }

  /// Opens Windows Explorer with [filePath] selected.
  static Future<void> revealInExplorer(String filePath) async {
    try {
      await Process.start('explorer.exe', ['/select,', filePath]);
    } catch (_) {}
  }

  /// Opens a file or folder with its default Windows application.
  static Future<void> openFile(String filePath) async {
    try {
      await Process.start('cmd.exe', ['/c', 'start', '', filePath]);
    } catch (_) {}
  }

  static const _runKey =
      r'HKCU\Software\Microsoft\Windows\CurrentVersion\Run';

  /// Checks whether NotchDrop is registered to start automatically with Windows.
  static Future<bool> isAutoStartEnabled() async {
    try {
      final res = await Process.run(
          'reg', ['query', _runKey, '/v', 'NovaDrop']);
      return res.exitCode == 0;
    } catch (_) {
      return false;
    }
  }

  /// Registers or unregisters NotchDrop in Windows Startup (`HKCU\...\Run`).
  static Future<void> setAutoStartEnabled(bool enabled) async {
    try {
      if (enabled) {
        final exePath = Platform.resolvedExecutable;
        await Process.run('reg', [
          'add',
          _runKey,
          '/v',
          'NovaDrop',
          '/t',
          'REG_SZ',
          '/d',
          '"$exePath"',
          '/f',
        ]);
      } else {
        await Process.run(
            'reg', ['delete', _runKey, '/v', 'NovaDrop', '/f']);
      }
    } catch (_) {}
  }

  /// VPN-safe discovery of Android Hotspot Phone / LAN Gateway IPs.
  /// Even when a VPN (TUN/TAP) overrides `0.0.0.0`, this inspects `ipconfig`
  /// physical Wi-Fi gateways AND derives `.1` from every `192.168.x.y` adapter!
  static Future<List<String>> getDefaultGatewayIps() async {
    final gateways = <String>{};

    // 1. Parse `ipconfig` Default Gateway lines (ignores empty / IPv6 / 0.0.0.0)
    try {
      final result = await Process.run('ipconfig', []);
      if (result.exitCode == 0) {
        final lines = (result.stdout as String).split('\n');
        final ipv4Regex = RegExp(r'\b(\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3})\b');
        for (final line in lines) {
          if (line.toLowerCase().contains('default gateway')) {
            final m = ipv4Regex.firstMatch(line);
            if (m != null) {
              final ip = m.group(1)!;
              if (_isPrivateLanIp(ip)) gateways.add(ip);
            }
          }
        }
      }
    } catch (_) {}

    // 2. Derive `<subnet>.1` from every local 192.168.x.y / 172.20.x.y interface
    //    (Android & iOS Hotspots almost always assign the phone `.1` on that subnet!)
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      for (final iface in interfaces) {
        final lowerName = iface.name.toLowerCase();
        if (lowerName.contains('wintun') ||
            lowerName.contains('tap') ||
            lowerName.contains('vpn') ||
            lowerName.contains('tun')) {
          continue;
        }
        for (final addr in iface.addresses) {
          final ip = addr.address;
          if (_isPrivateLanIp(ip)) {
            final parts = ip.split('.');
            if (parts.length == 4) {
              gateways.add('${parts[0]}.${parts[1]}.${parts[2]}.1');
            }
          }
        }
      }
    } catch (_) {}

    return gateways.toList();
  }

  static bool _isPrivateLanIp(String ip) {
    if (ip.startsWith('192.168.')) return true;
    if (ip.startsWith('172.')) {
      final second = int.tryParse(ip.split('.')[1]) ?? 0;
      if (second >= 16 && second <= 31 && second != 19) return true; // skip common 172.19.x sing-box/xray tun
    }
    if (ip.startsWith('10.') && !ip.startsWith('10.0.0.')) return true;
    return false;
  }

  /// Returns physical LAN IPv4 addresses of this Windows PC (excluding VPN TUNs).
  static Future<List<String>> getLocalIpv4Addresses() async {
    final ips = <String>[];
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      for (final iface in interfaces) {
        final lowerName = iface.name.toLowerCase();
        if (lowerName.contains('wintun') ||
            lowerName.contains('tap') ||
            lowerName.contains('vpn') ||
            lowerName.contains('tun')) {
          continue;
        }
        for (final addr in iface.addresses) {
          final ip = addr.address;
          if (!ip.startsWith('169.254.') &&
              !ip.startsWith('127.') &&
              !ip.startsWith('198.18.')) {
            ips.add(ip);
          }
        }
      }
    } catch (_) {}
    return ips;
  }

  /// Launches a console-subsystem GUI app (like scrcpy.exe) with ZERO CMD/Terminal
  /// window using Win32 CREATE_NO_WINDOW, while keeping its SDL3/GUI window visible.
  static bool launchNoConsoleGui(
    String exePath,
    List<String> args, {
    String? workingDirectory,
  }) {
    final quotedArgs = args.map((a) => '"${a.replaceAll('"', '\\"')}"').join(' ');
    final cmdLine = '"$exePath" $quotedArgs'.toNativeUtf16();
    final workDir = workingDirectory?.toNativeUtf16();
    final si = calloc<STARTUPINFO>();
    final pi = calloc<PROCESS_INFORMATION>();
    try {
      si.ref.cb = sizeOf<STARTUPINFO>();
      final ok = CreateProcess(
        null,
        PWSTR(cmdLine),
        null,
        null,
        false,
        CREATE_NO_WINDOW,
        null,
        workDir != null ? PCWSTR(workDir) : null,
        si,
        pi,
      );
      if (ok.value) {
        CloseHandle(pi.ref.hProcess);
        CloseHandle(pi.ref.hThread);
        return true;
      }
      return false;
    } finally {
      calloc.free(cmdLine);
      if (workDir != null) calloc.free(workDir);
      calloc.free(si);
      calloc.free(pi);
    }
  }
}
