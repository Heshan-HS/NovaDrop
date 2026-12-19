#include "flutter_window.h"

#include <optional>

#include "flutter/generated_plugin_registrant.h"

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());

  media_bridge_ = std::make_unique<MediaBridge>();
  media_channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      flutter_controller_->engine()->messenger(), "nova_drop/media",
      &flutter::StandardMethodCodec::GetInstance());
  media_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
        const auto& method = call.method_name();
        if (method == "start") {
          if (media_bridge_) media_bridge_->Start();
          result->Success(flutter::EncodableValue(true));
        } else if (method == "getMediaState") {
          auto snap = media_bridge_->GetMediaSnapshot();
          flutter::EncodableMap map;
          map[flutter::EncodableValue("hasSession")] = flutter::EncodableValue(snap.has_session);
          map[flutter::EncodableValue("title")] = flutter::EncodableValue(snap.title);
          map[flutter::EncodableValue("artist")] = flutter::EncodableValue(snap.artist);
          map[flutter::EncodableValue("albumTitle")] = flutter::EncodableValue(snap.album_title);
          map[flutter::EncodableValue("appName")] = flutter::EncodableValue(snap.app_name);
          map[flutter::EncodableValue("trackKey")] = flutter::EncodableValue(snap.track_key);
          map[flutter::EncodableValue("isPlaying")] = flutter::EncodableValue(snap.is_playing);
          map[flutter::EncodableValue("positionMs")] = flutter::EncodableValue(snap.position_ms);
          map[flutter::EncodableValue("durationMs")] = flutter::EncodableValue(snap.duration_ms);
          map[flutter::EncodableValue("canPlayPause")] = flutter::EncodableValue(snap.can_play_pause);
          map[flutter::EncodableValue("canNext")] = flutter::EncodableValue(snap.can_next);
          map[flutter::EncodableValue("canPrevious")] = flutter::EncodableValue(snap.can_previous);
          map[flutter::EncodableValue("canSeek")] = flutter::EncodableValue(snap.can_seek);
          if (!snap.thumbnail.empty()) {
            map[flutter::EncodableValue("thumbnail")] = flutter::EncodableValue(snap.thumbnail);
          }
          result->Success(flutter::EncodableValue(map));
        } else if (method == "getAudioSpectrum") {
          auto spec = media_bridge_->GetAudioSpectrum();
          flutter::EncodableList bands;
          bands.reserve(16);
          for (float b : spec.bands) {
            bands.push_back(flutter::EncodableValue(static_cast<double>(b)));
          }
          flutter::EncodableMap map;
          map[flutter::EncodableValue("peak")] = flutter::EncodableValue(static_cast<double>(spec.peak));
          map[flutter::EncodableValue("isActive")] = flutter::EncodableValue(spec.is_active);
          map[flutter::EncodableValue("bands")] = flutter::EncodableValue(bands);
          result->Success(flutter::EncodableValue(map));
        } else if (method == "mediaControl") {
          std::string action;
          int64_t pos_ms = 0;
          if (const auto* args = std::get_if<flutter::EncodableMap>(call.arguments())) {
            auto it_act = args->find(flutter::EncodableValue("action"));
            if (it_act != args->end()) {
              if (const auto* s = std::get_if<std::string>(&it_act->second)) action = *s;
            }
            auto it_pos = args->find(flutter::EncodableValue("positionMs"));
            if (it_pos != args->end()) {
              if (const auto* p = std::get_if<int64_t>(&it_pos->second)) {
                pos_ms = *p;
              } else if (const auto* p32 = std::get_if<int32_t>(&it_pos->second)) {
                pos_ms = *p32;
              }
            }
          }
          bool ok = media_bridge_->ControlMedia(action, pos_ms);
          result->Success(flutter::EncodableValue(ok));
        } else if (method == "getVolume") {
          auto v = media_bridge_->GetVolume();
          flutter::EncodableMap map;
          map[flutter::EncodableValue("level")] = flutter::EncodableValue(static_cast<double>(v.level));
          map[flutter::EncodableValue("muted")] = flutter::EncodableValue(v.muted);
          result->Success(flutter::EncodableValue(map));
        } else if (method == "setVolume") {
          double lvl = 1.0;
          if (const auto* args = std::get_if<flutter::EncodableMap>(call.arguments())) {
            auto it = args->find(flutter::EncodableValue("level"));
            if (it != args->end()) {
              if (const auto* d = std::get_if<double>(&it->second)) lvl = *d;
            }
          }
          result->Success(flutter::EncodableValue(media_bridge_->SetVolume(static_cast<float>(lvl))));
        } else if (method == "toggleMute") {
          result->Success(flutter::EncodableValue(media_bridge_->ToggleMute()));
        } else {
          result->NotImplemented();
        }
      });

  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  if (media_bridge_) {
    media_bridge_->Stop();
    media_bridge_ = nullptr;
  }
  media_channel_ = nullptr;
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
