# Nova Drop

Private, offline-first **Windows Dynamic Notch + Android Hotspot AirDrop & Screen Mirror** ecosystem.

## Repository Structure

```text
notchdrop/
├── shared_core/        # Shared LAN/Hotspot discovery & transfer protocol (notch_shared)
├── windows_notch/      # Windows Dynamic Island Notch + scrcpy wireless/USB mirror
├── android_app/        # Android background receiver, MediaScanner, Share Sheet & sender
└── windows_installer/  # Inno Setup 6 script (NotchDropSetup.iss)
```

## Key Features

- **100% Offline Mobile Hotspot & LAN Discovery:** Auto-discovers Android Hotspot Gateway (`192.168.x.1` / `10.x.x.1`) + UDP `:48901` — works even with VPNs enabled.
- **Firewall-Proof Bi-Directional Transfer:** Direct HTTP streaming (`:48900` / `:48902`) with automatic WebSocket reverse-pull fallback.
- **Dynamic Island Notch (Windows):** Always-on-top obsidian glass pill with animated specular rim glow, auto-expand on drag-to-top, fullscreen auto-hide, custom save location, and Windows auto-startup.
- **Phone Screen Mirror (`scrcpy`):** One-click USB/Wireless mirroring docked on the right edge (`--no-audio` keeps audio on phone), plus `Up/Down` & `PageUp/PageDown` keyboard swipe gestures for TikTok/Reels.
- **Android 10–15+ Support:** Background Foreground Service, Share Sheet integration (`Share → Nova Drop`), `.apk` install support (`REQUEST_INSTALL_PACKAGES`), and automatic Gallery MediaScanner (`Pictures/Nova Drop`, `Movies/Nova Drop`, `Download/Nova Drop`).

## Building from Source

### Windows App & Installer
```powershell
cd windows_notch
flutter pub get
flutter build windows --release
& "$env:LOCALAPPDATA\Programs\Inno Setup 6\ISCC.exe" "..\windows_installer\NotchDropSetup.iss"
```

### Android APK
```powershell
cd android_app
flutter pub get
flutter build apk --release
```
