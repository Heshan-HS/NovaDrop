#ifndef RUNNER_MEDIA_BRIDGE_H_
#define RUNNER_MEDIA_BRIDGE_H_

#include <array>
#include <atomic>
#include <cstdint>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

struct MediaSnapshot {
  bool has_session = false;
  std::string title;
  std::string artist;
  std::string album_title;
  std::string app_name;
  std::string track_key;
  bool is_playing = false;
  int64_t position_ms = 0;
  int64_t duration_ms = 0;
  bool can_play_pause = false;
  bool can_next = false;
  bool can_previous = false;
  bool can_seek = false;
  std::vector<uint8_t> thumbnail;
};

struct AudioSpectrumSnapshot {
  float peak = 0.0f;
  bool is_active = false;
  std::array<float, 16> bands{};
};

struct VolumeSnapshot {
  float level = 1.0f;
  bool muted = false;
};

class MediaBridge {
 public:
  MediaBridge();
  ~MediaBridge();

  void Start();
  void Stop();

  MediaSnapshot GetMediaSnapshot();
  AudioSpectrumSnapshot GetAudioSpectrum();
  bool ControlMedia(const std::string& action, int64_t position_ms);
  VolumeSnapshot GetVolume();
  bool SetVolume(float level);
  bool ToggleMute();

 private:
  void SmtcLoop();
  void WasapiLoop();

  std::atomic<bool> running_{false};
  std::thread smtc_thread_;
  std::thread wasapi_thread_;

  std::mutex media_mutex_;
  MediaSnapshot media_snapshot_;
  std::string cached_thumb_key_;
  std::vector<uint8_t> cached_thumb_bytes_;
  int thumb_refresh_ticks_ = 0;

  std::mutex spectrum_mutex_;
  AudioSpectrumSnapshot spectrum_snapshot_;
};

#endif  // RUNNER_MEDIA_BRIDGE_H_
