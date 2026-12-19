#include "media_bridge.h"

#ifndef NOMINMAX
#define NOMINMAX
#endif

#include <Audioclient.h>
#include <Mmdeviceapi.h>
#include <Windows.h>
#include <endpointvolume.h>
#include <ksmedia.h>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstring>

#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.Foundation.Collections.h>
#include <winrt/Windows.Media.Control.h>
#include <winrt/Windows.Storage.Streams.h>

namespace {

using namespace winrt::Windows::Media::Control;
using namespace winrt::Windows::Storage::Streams;

std::string WideToUtf8(const std::wstring& wstr) {
  if (wstr.empty()) return {};
  int size_needed = WideCharToMultiByte(
      CP_UTF8, 0, wstr.data(), static_cast<int>(wstr.size()),
      nullptr, 0, nullptr, nullptr);
  if (size_needed <= 0) return {};
  std::string out(static_cast<size_t>(size_needed), '\0');
  WideCharToMultiByte(
      CP_UTF8, 0, wstr.data(), static_cast<int>(wstr.size()),
      out.data(), size_needed, nullptr, nullptr);
  return out;
}

std::string FriendlyAppName(const std::string& raw_id) {
  std::string lower = raw_id;
  std::transform(lower.begin(), lower.end(), lower.begin(),
                 [](unsigned char c) { return static_cast<char>(std::tolower(c)); });
  if (lower.find("spotify") != std::string::npos) return "Spotify";
  if (lower.find("brave") != std::string::npos) return "Brave";
  if (lower.find("chrome") != std::string::npos) return "Chrome";
  if (lower.find("msedge") != std::string::npos || lower.find("edge") != std::string::npos) return "Edge";
  if (lower.find("firefox") != std::string::npos) return "Firefox";
  if (lower.find("vlc") != std::string::npos) return "VLC";
  if (lower.find("applemusic") != std::string::npos) return "Apple Music";
  if (lower.find("zune") != std::string::npos || lower.find("mediaplayer") != std::string::npos) return "Media Player";
  if (lower.find("foobar") != std::string::npos) return "foobar2000";
  if (lower.find("potplayer") != std::string::npos) return "PotPlayer";
  if (lower.find("mpv") != std::string::npos) return "mpv";
  if (lower.find("tidal") != std::string::npos) return "TIDAL";

  auto bang = raw_id.find('!');
  std::string base = (bang != std::string::npos) ? raw_id.substr(0, bang) : raw_id;
  auto dot = base.rfind('.');
  if (dot != std::string::npos && dot + 1 < base.size()) {
    std::string ext = base.substr(dot + 1);
    if (ext == "exe" || ext == "EXE") {
      base = base.substr(0, dot);
    }
  }
  auto slash = base.rfind('\\');
  if (slash != std::string::npos && slash + 1 < base.size()) {
    base = base.substr(slash + 1);
  }
  if (base.size() > 20) base = base.substr(0, 20);
  return base.empty() ? "Media" : base;
}

std::vector<uint8_t> ReadThumbnailBytes(const IRandomAccessStreamReference& ref) {
  if (!ref) return {};
  try {
    auto stream = ref.OpenReadAsync().get();
    if (!stream) return {};
    uint64_t size64 = stream.Size();
    if (size64 == 0 || size64 > 4 * 1024 * 1024) return {};
    uint32_t size = static_cast<uint32_t>(size64);
    Buffer buffer(size);
    stream.ReadAsync(buffer, size, InputStreamOptions::None).get();
    uint32_t actual = buffer.Length();
    if (actual == 0) return {};
    std::vector<uint8_t> bytes(actual);
    auto reader = DataReader::FromBuffer(buffer);
    reader.ReadBytes(bytes);
    return bytes;
  } catch (...) {
    return {};
  }
}

constexpr std::array<float, 16> kBandFreqs = {
    55.0f, 80.0f, 115.0f, 165.0f, 235.0f, 335.0f, 480.0f, 680.0f,
    960.0f, 1360.0f, 1920.0f, 2720.0f, 3840.0f, 5440.0f, 7700.0f, 11000.0f
};

constexpr float kPi = 3.14159265358979323846f;

}  // namespace

MediaBridge::MediaBridge() = default;

MediaBridge::~MediaBridge() {
  Stop();
}

void MediaBridge::Start() {
  if (running_.exchange(true)) return;
  smtc_thread_ = std::thread(&MediaBridge::SmtcLoop, this);
  wasapi_thread_ = std::thread(&MediaBridge::WasapiLoop, this);
}

void MediaBridge::Stop() {
  if (!running_.exchange(false)) return;
  if (smtc_thread_.joinable()) smtc_thread_.join();
  if (wasapi_thread_.joinable()) wasapi_thread_.join();
}

MediaSnapshot MediaBridge::GetMediaSnapshot() {
  std::lock_guard<std::mutex> lock(media_mutex_);
  return media_snapshot_;
}

AudioSpectrumSnapshot MediaBridge::GetAudioSpectrum() {
  std::lock_guard<std::mutex> lock(spectrum_mutex_);
  return spectrum_snapshot_;
}

void MediaBridge::SmtcLoop() {
  winrt::init_apartment(winrt::apartment_type::multi_threaded);
  GlobalSystemMediaTransportControlsSessionManager manager{nullptr};

  while (running_.load()) {
    try {
      if (!manager) {
        manager = GlobalSystemMediaTransportControlsSessionManager::RequestAsync().get();
      }
      if (manager) {
        auto session = manager.GetCurrentSession();
        if (!session) {
          auto sessions = manager.GetSessions();
          for (uint32_t i = 0; i < sessions.Size(); ++i) {
            auto candidate = sessions.GetAt(i);
            auto info = candidate.GetPlaybackInfo();
            if (info.PlaybackStatus() == GlobalSystemMediaTransportControlsSessionPlaybackStatus::Playing) {
              session = candidate;
              break;
            }
            if (!session) session = candidate;
          }
        }

        if (!session) {
          std::lock_guard<std::mutex> lock(media_mutex_);
          media_snapshot_ = MediaSnapshot{};
        } else {
          MediaSnapshot snap;
          snap.has_session = true;
          snap.app_name = FriendlyAppName(WideToUtf8(std::wstring(session.SourceAppUserModelId())));

          auto playback = session.GetPlaybackInfo();
          snap.is_playing =
              playback.PlaybackStatus() == GlobalSystemMediaTransportControlsSessionPlaybackStatus::Playing;
          auto controls = playback.Controls();
          snap.can_play_pause = controls.IsPlayPauseToggleEnabled() || controls.IsPlayEnabled() || controls.IsPauseEnabled();
          snap.can_next = controls.IsNextEnabled();
          snap.can_previous = controls.IsPreviousEnabled();
          snap.can_seek = controls.IsPlaybackPositionEnabled();

          auto timeline = session.GetTimelineProperties();
          int64_t start_ms = std::chrono::duration_cast<std::chrono::milliseconds>(timeline.StartTime()).count();
          int64_t end_ms = std::chrono::duration_cast<std::chrono::milliseconds>(timeline.EndTime()).count();
          int64_t pos_ms = std::chrono::duration_cast<std::chrono::milliseconds>(timeline.Position()).count();
          int64_t dur_ms = std::max<int64_t>(0, end_ms - start_ms);
          int64_t rel_pos = std::max<int64_t>(0, pos_ms - start_ms);

          if (snap.is_playing && dur_ms > 0) {
            auto now_wt = winrt::clock::now();
            auto last_wt = timeline.LastUpdatedTime();
            auto delta = std::chrono::duration_cast<std::chrono::milliseconds>(now_wt - last_wt).count();
            if (delta > 0 && delta < 3600000) {
              rel_pos = std::min(dur_ms, rel_pos + delta);
            }
          }
          snap.position_ms = rel_pos;
          snap.duration_ms = dur_ms;

          auto props = session.TryGetMediaPropertiesAsync().get();
          if (props) {
            snap.title = WideToUtf8(std::wstring(props.Title()));
            snap.artist = WideToUtf8(std::wstring(props.Artist()));
            snap.album_title = WideToUtf8(std::wstring(props.AlbumTitle()));
            snap.track_key = snap.app_name + "|" + snap.title + "|" + snap.artist;

            bool need_thumb = false;
            {
              std::lock_guard<std::mutex> lock(media_mutex_);
              if (snap.track_key != cached_thumb_key_) {
                thumb_refresh_ticks_ = 0;
                need_thumb = true;
              } else {
                thumb_refresh_ticks_++;
                // Browsers (Brave/Chrome) initially expose the browser icon before
                // the YouTube/media thumbnail finishes downloading; re-check during
                // the first ~4s and periodically after.
                if (cached_thumb_bytes_.empty() ||
                    thumb_refresh_ticks_ <= 12 ||
                    (thumb_refresh_ticks_ % 10 == 0)) {
                  need_thumb = true;
                } else {
                  snap.thumbnail = cached_thumb_bytes_;
                }
              }
            }
            if (need_thumb) {
              auto bytes = ReadThumbnailBytes(props.Thumbnail());
              std::lock_guard<std::mutex> lock(media_mutex_);
              bool is_new_track = (snap.track_key != cached_thumb_key_);
              cached_thumb_key_ = snap.track_key;
              if (!bytes.empty()) {
                cached_thumb_bytes_ = std::move(bytes);
              } else if (is_new_track) {
                cached_thumb_bytes_.clear();
              }
              snap.thumbnail = cached_thumb_bytes_;
            }
          }

          if (snap.title.empty() && snap.artist.empty()) {
            snap.has_session = false;
          }

          std::lock_guard<std::mutex> lock(media_mutex_);
          media_snapshot_ = std::move(snap);
        }
      }
    } catch (...) {
      manager = nullptr;
    }

    for (int i = 0; i < 7 && running_.load(); ++i) {
      std::this_thread::sleep_for(std::chrono::milliseconds(50));
    }
  }
  winrt::uninit_apartment();
}

bool MediaBridge::ControlMedia(const std::string& action, int64_t position_ms) {
  std::thread([action, position_ms]() {
    try {
      winrt::init_apartment(winrt::apartment_type::multi_threaded);
      auto manager = GlobalSystemMediaTransportControlsSessionManager::RequestAsync().get();
      if (manager) {
        auto session = manager.GetCurrentSession();
        if (!session) {
          auto sessions = manager.GetSessions();
          if (sessions.Size() > 0) session = sessions.GetAt(0);
        }
        if (session) {
          if (action == "playPause") {
            bool ok = session.TryTogglePlayPauseAsync().get();
            if (!ok) {
              auto status = session.GetPlaybackInfo().PlaybackStatus();
              if (status == GlobalSystemMediaTransportControlsSessionPlaybackStatus::Playing) {
                session.TryPauseAsync().get();
              } else {
                session.TryPlayAsync().get();
              }
            }
          } else if (action == "next") {
            if (!session.TrySkipNextAsync().get()) {
              keybd_event(VK_MEDIA_NEXT_TRACK, 0, 0, 0);
              keybd_event(VK_MEDIA_NEXT_TRACK, 0, KEYEVENTF_KEYUP, 0);
            }
          } else if (action == "previous") {
            if (!session.TrySkipPreviousAsync().get()) {
              keybd_event(VK_MEDIA_PREV_TRACK, 0, 0, 0);
              keybd_event(VK_MEDIA_PREV_TRACK, 0, KEYEVENTF_KEYUP, 0);
            }
          } else if (action == "seek") {
            auto timeline = session.GetTimelineProperties();
            int64_t start_ticks = timeline.StartTime().count();
            int64_t target_ticks = start_ticks + position_ms * 10000LL;
            session.TryChangePlaybackPositionAsync(target_ticks).get();
          }
        }
      }
      winrt::uninit_apartment();
    } catch (...) {
    }
  }).detach();
  return true;
}

VolumeSnapshot MediaBridge::GetVolume() {
  VolumeSnapshot out;
  HRESULT hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
  bool did_init = SUCCEEDED(hr);

  IMMDeviceEnumerator* enumerator = nullptr;
  IMMDevice* device = nullptr;
  IAudioEndpointVolume* ep_vol = nullptr;

  if (SUCCEEDED(CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL,
                                 __uuidof(IMMDeviceEnumerator),
                                 reinterpret_cast<void**>(&enumerator)))) {
    if (SUCCEEDED(enumerator->GetDefaultAudioEndpoint(eRender, eConsole, &device))) {
      if (SUCCEEDED(device->Activate(__uuidof(IAudioEndpointVolume), CLSCTX_ALL, nullptr,
                                     reinterpret_cast<void**>(&ep_vol)))) {
        float lvl = 1.0f;
        BOOL muted = FALSE;
        if (SUCCEEDED(ep_vol->GetMasterVolumeLevelScalar(&lvl))) out.level = lvl;
        if (SUCCEEDED(ep_vol->GetMute(&muted))) out.muted = (muted != FALSE);
        ep_vol->Release();
      }
      device->Release();
    }
    enumerator->Release();
  }
  if (did_init) CoUninitialize();
  return out;
}

bool MediaBridge::SetVolume(float level) {
  level = std::clamp(level, 0.0f, 1.0f);
  HRESULT hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
  bool did_init = SUCCEEDED(hr);
  bool ok = false;

  IMMDeviceEnumerator* enumerator = nullptr;
  IMMDevice* device = nullptr;
  IAudioEndpointVolume* ep_vol = nullptr;

  if (SUCCEEDED(CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL,
                                 __uuidof(IMMDeviceEnumerator),
                                 reinterpret_cast<void**>(&enumerator)))) {
    if (SUCCEEDED(enumerator->GetDefaultAudioEndpoint(eRender, eConsole, &device))) {
      if (SUCCEEDED(device->Activate(__uuidof(IAudioEndpointVolume), CLSCTX_ALL, nullptr,
                                     reinterpret_cast<void**>(&ep_vol)))) {
        ok = SUCCEEDED(ep_vol->SetMasterVolumeLevelScalar(level, nullptr));
        if (level > 0.001f) {
          ep_vol->SetMute(FALSE, nullptr);
        }
        ep_vol->Release();
      }
      device->Release();
    }
    enumerator->Release();
  }
  if (did_init) CoUninitialize();
  return ok;
}

bool MediaBridge::ToggleMute() {
  HRESULT hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
  bool did_init = SUCCEEDED(hr);
  bool ok = false;

  IMMDeviceEnumerator* enumerator = nullptr;
  IMMDevice* device = nullptr;
  IAudioEndpointVolume* ep_vol = nullptr;

  if (SUCCEEDED(CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL,
                                 __uuidof(IMMDeviceEnumerator),
                                 reinterpret_cast<void**>(&enumerator)))) {
    if (SUCCEEDED(enumerator->GetDefaultAudioEndpoint(eRender, eConsole, &device))) {
      if (SUCCEEDED(device->Activate(__uuidof(IAudioEndpointVolume), CLSCTX_ALL, nullptr,
                                     reinterpret_cast<void**>(&ep_vol)))) {
        BOOL muted = FALSE;
        if (SUCCEEDED(ep_vol->GetMute(&muted))) {
          ok = SUCCEEDED(ep_vol->SetMute(muted ? FALSE : TRUE, nullptr));
        }
        ep_vol->Release();
      }
      device->Release();
    }
    enumerator->Release();
  }
  if (did_init) CoUninitialize();
  return ok;
}

void MediaBridge::WasapiLoop() {
  CoInitializeEx(nullptr, COINIT_MULTITHREADED);
  std::array<float, 16> smooth_bands{};
  float smooth_peak = 0.0f;
  float agc_scale = 2.8f;

  constexpr int kWindowSize = 512;
  std::array<float, kWindowSize> ring{};
  int ring_pos = 0;

  while (running_.load()) {
    IMMDeviceEnumerator* enumerator = nullptr;
    IMMDevice* device = nullptr;
    IAudioClient* audio_client = nullptr;
    IAudioCaptureClient* capture_client = nullptr;
    WAVEFORMATEX* pwfx = nullptr;
    std::wstring active_dev_id;

    HRESULT hr = CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL,
                                  __uuidof(IMMDeviceEnumerator),
                                  reinterpret_cast<void**>(&enumerator));
    if (SUCCEEDED(hr) && enumerator) {
      hr = enumerator->GetDefaultAudioEndpoint(eRender, eMultimedia, &device);
      if (FAILED(hr)) {
        hr = enumerator->GetDefaultAudioEndpoint(eRender, eConsole, &device);
      }
    }
    if (SUCCEEDED(hr) && device) {
      LPWSTR raw_id = nullptr;
      if (SUCCEEDED(device->GetId(&raw_id)) && raw_id) {
        active_dev_id = raw_id;
        CoTaskMemFree(raw_id);
      }
      hr = device->Activate(__uuidof(IAudioClient), CLSCTX_ALL, nullptr,
                            reinterpret_cast<void**>(&audio_client));
    }
    if (SUCCEEDED(hr) && audio_client) {
      hr = audio_client->GetMixFormat(&pwfx);
    }
    if (SUCCEEDED(hr) && pwfx) {
      hr = audio_client->Initialize(
          AUDCLNT_SHAREMODE_SHARED,
          AUDCLNT_STREAMFLAGS_LOOPBACK,
          400000, 0, pwfx, nullptr);
    }
    if (SUCCEEDED(hr)) {
      hr = audio_client->GetService(__uuidof(IAudioCaptureClient),
                                    reinterpret_cast<void**>(&capture_client));
    }
    if (SUCCEEDED(hr) && capture_client) {
      hr = audio_client->Start();
    }

    if (SUCCEEDED(hr) && capture_client && pwfx) {
      bool is_float = (pwfx->wFormatTag == WAVE_FORMAT_IEEE_FLOAT);
      bool is_pcm16 = (pwfx->wFormatTag == WAVE_FORMAT_PCM && pwfx->wBitsPerSample == 16);
      if (pwfx->wFormatTag == WAVE_FORMAT_EXTENSIBLE &&
          pwfx->cbSize >= sizeof(WAVEFORMATEXTENSIBLE) - sizeof(WAVEFORMATEX)) {
        auto* ext = reinterpret_cast<WAVEFORMATEXTENSIBLE*>(pwfx);
        if (IsEqualGUID(ext->SubFormat, KSDATAFORMAT_SUBTYPE_IEEE_FLOAT)) {
          is_float = true;
        } else if (IsEqualGUID(ext->SubFormat, KSDATAFORMAT_SUBTYPE_PCM) &&
                   pwfx->wBitsPerSample == 16) {
          is_pcm16 = true;
        }
      }
      int channels = std::max<int>(1, pwfx->nChannels);
      float sample_rate = static_cast<float>(pwfx->nSamplesPerSec > 0 ? pwfx->nSamplesPerSec : 48000);
      int dev_check_ticks = 0;

      while (running_.load()) {
        std::this_thread::sleep_for(std::chrono::milliseconds(24));

        // Periodically verify the default audio output device hasn't changed
        // (e.g. Speakers <-> Headphones <-> Bluetooth).
        if (++dev_check_ticks >= 40 && enumerator) {
          dev_check_ticks = 0;
          IMMDevice* cur_dev = nullptr;
          if (SUCCEEDED(enumerator->GetDefaultAudioEndpoint(eRender, eMultimedia, &cur_dev)) && cur_dev) {
            LPWSTR cur_id = nullptr;
            bool changed = false;
            if (SUCCEEDED(cur_dev->GetId(&cur_id)) && cur_id) {
              changed = (active_dev_id != cur_id);
              CoTaskMemFree(cur_id);
            }
            cur_dev->Release();
            if (changed) break;
          }
        }

        UINT32 packet_len = 0;
        hr = capture_client->GetNextPacketSize(&packet_len);
        if (FAILED(hr)) break;

        float block_peak = 0.0f;
        bool got_audio = false;

        while (packet_len > 0 && running_.load()) {
          BYTE* data = nullptr;
          UINT32 num_frames = 0;
          DWORD flags = 0;
          hr = capture_client->GetBuffer(&data, &num_frames, &flags, nullptr, nullptr);
          if (FAILED(hr)) break;

          if (!(flags & AUDCLNT_BUFFERFLAGS_SILENT) && data != nullptr && (is_float || is_pcm16)) {
            if (is_float) {
              const float* fdata = reinterpret_cast<const float*>(data);
              for (UINT32 i = 0; i < num_frames; ++i) {
                float mono = 0.0f;
                for (int c = 0; c < channels; ++c) {
                  mono += fdata[i * channels + c];
                }
                mono /= static_cast<float>(channels);
                block_peak = std::max(block_peak, std::fabs(mono));
                ring[static_cast<size_t>(ring_pos)] = mono;
                ring_pos = (ring_pos + 1) % kWindowSize;
              }
            } else {
              const int16_t* idata = reinterpret_cast<const int16_t*>(data);
              for (UINT32 i = 0; i < num_frames; ++i) {
                float mono = 0.0f;
                for (int c = 0; c < channels; ++c) {
                  mono += static_cast<float>(idata[i * channels + c]) / 32768.0f;
                }
                mono /= static_cast<float>(channels);
                block_peak = std::max(block_peak, std::fabs(mono));
                ring[static_cast<size_t>(ring_pos)] = mono;
                ring_pos = (ring_pos + 1) % kWindowSize;
              }
            }
            got_audio = true;
          } else {
            for (UINT32 i = 0; i < num_frames; ++i) {
              ring[static_cast<size_t>(ring_pos)] = 0.0f;
              ring_pos = (ring_pos + 1) % kWindowSize;
            }
          }

          capture_client->ReleaseBuffer(num_frames);
          hr = capture_client->GetNextPacketSize(&packet_len);
          if (FAILED(hr)) break;
        }

        if (FAILED(hr)) break;

        if (!got_audio) {
          smooth_peak *= 0.80f;
          for (auto& b : smooth_bands) b *= 0.78f;
        } else {
          if (block_peak > 0.0005f) {
            float target_agc = std::clamp(0.75f / block_peak, 1.5f, 26.0f);
            agc_scale = agc_scale * 0.90f + target_agc * 0.10f;
          }
          smooth_peak = std::max(block_peak * agc_scale, smooth_peak * 0.82f);
          smooth_peak = std::clamp(smooth_peak, 0.0f, 1.0f);

          std::array<float, kWindowSize> ordered{};
          for (int i = 0; i < kWindowSize; ++i) {
            float hann = 0.5f * (1.0f - std::cos(2.0f * kPi * static_cast<float>(i) / static_cast<float>(kWindowSize - 1)));
            ordered[static_cast<size_t>(i)] = ring[static_cast<size_t>((ring_pos + i) % kWindowSize)] * hann;
          }

          for (size_t b = 0; b < 16; ++b) {
            float omega = 2.0f * kPi * kBandFreqs[b] / sample_rate;
            float coeff = 2.0f * std::cos(omega);
            float q0 = 0.0f, q1 = 0.0f, q2 = 0.0f;
            for (int i = 0; i < kWindowSize; ++i) {
              q0 = coeff * q1 - q2 + ordered[static_cast<size_t>(i)];
              q2 = q1;
              q1 = q0;
            }
            float mag_sq = std::max(0.0f, q1 * q1 + q2 * q2 - q1 * q2 * coeff);
            float mag = std::sqrt(mag_sq) / static_cast<float>(kWindowSize * 0.25f);
            // Perceptual high-frequency boost + log compression so all 16 bands dance clearly
            float tilt = 1.0f + static_cast<float>(b) * 0.34f;
            float scaled = mag * agc_scale * tilt * 3.2f;
            float val = std::clamp(std::log1p(scaled) / 1.45f, 0.0f, 1.0f);
            if (val > smooth_bands[b]) {
              smooth_bands[b] = smooth_bands[b] * 0.30f + val * 0.70f;
            } else {
              smooth_bands[b] = smooth_bands[b] * 0.72f + val * 0.28f;
            }
          }
        }

        {
          std::lock_guard<std::mutex> lock(spectrum_mutex_);
          spectrum_snapshot_.peak = smooth_peak;
          spectrum_snapshot_.is_active = smooth_peak > 0.002f;
          spectrum_snapshot_.bands = smooth_bands;
        }
      }
      audio_client->Stop();
    }

    if (pwfx) CoTaskMemFree(pwfx);
    if (capture_client) capture_client->Release();
    if (audio_client) audio_client->Release();
    if (device) device->Release();
    if (enumerator) enumerator->Release();

    if (running_.load()) {
      std::this_thread::sleep_for(std::chrono::milliseconds(500));
    }
  }

  CoUninitialize();
}
