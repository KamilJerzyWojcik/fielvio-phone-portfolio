// Native application-audio device. Physical recording is never enabled.
#ifndef CAPTIONVOX_INPUT_ADM_H_
#define CAPTIONVOX_INPUT_ADM_H_
#include <atomic>
#include <chrono>
#include <fstream>
#include <thread>
#include <vector>
#include <cstring>
#include <algorithm>
#include <cmath>
#include "json/json.h"
#include "api/audio/audio_device.h"
#include "api/audio/audio_device_defines.h"
#include "api/scoped_refptr.h"

namespace cv {
inline int64_t MonoNs() {
  return std::chrono::duration_cast<std::chrono::nanoseconds>(
      std::chrono::steady_clock::now().time_since_epoch()).count();
}
// Only this adapter owns input pacing and the terminal output gate.
// Native ADM handles OUTPUT only. No recording method is forwarded to it.
class ApplicationADM : public webrtc::AudioDeviceModule, public webrtc::AudioTransport {
 public:
  ApplicationADM(webrtc::scoped_refptr<webrtc::AudioDeviceModule> output,
                 size_t capacity, double max_age)
      : output_(std::move(output)), ring_(capacity), times_(capacity), max_age_ns_(max_age * 1e9) {}
  ~ApplicationADM() override { Terminate(); }
  void Begin() { enabled_.store(true); }
  void MuteNow() { stopped_.store(true, std::memory_order_release); }
  void SetGain(float gain) { gain_.store(std::clamp(gain, 0.0f, 1.0f)); }
  bool Append(const float* data, size_t count);
  Json::Value Snapshot() const;
  int32_t ActiveAudioLayer(AudioLayer* layer) const override { return output_->ActiveAudioLayer(layer); }
  int32_t RegisterAudioCallback(webrtc::AudioTransport* callback) override {
    transport_.store(callback); return output_->RegisterAudioCallback(this);
  }
  int32_t Init() override { return output_->Init(); }
  int32_t Terminate() override {
    MuteNow(); StopRecording(); return output_->Terminate();
  }
  bool Initialized() const override { return output_->Initialized(); }
  int16_t PlayoutDevices() override { return output_->PlayoutDevices(); }
  int16_t RecordingDevices() override { return 1; }
  int32_t PlayoutDeviceName(uint16_t i, char* name, char* guid) override { return output_->PlayoutDeviceName(i, name, guid); }
  int32_t RecordingDeviceName(uint16_t i, char* name, char* guid) override {
    if (i != 0) return -1;
    std::strcpy(name, "CaptionVox application audio; no microphone");
    if (guid) std::strcpy(guid, "captionvox-virtual-input");
    return 0;
  }
  int32_t SetPlayoutDevice(uint16_t i) override { return output_->SetPlayoutDevice(i); }
  int32_t SetPlayoutDevice(WindowsDeviceType t) override { return output_->SetPlayoutDevice(t); }
  int32_t SetRecordingDevice(uint16_t i) override { return i == 0 ? 0 : -1; }
  int32_t SetRecordingDevice(WindowsDeviceType) override { return 0; }
  int32_t PlayoutIsAvailable(bool* v) override { return output_->PlayoutIsAvailable(v); }
  int32_t InitPlayout() override { return output_->InitPlayout(); }
  bool PlayoutIsInitialized() const override { return output_->PlayoutIsInitialized(); }
  int32_t RecordingIsAvailable(bool* v) override { *v = true; return 0; }
  int32_t InitRecording() override { record_init_ = true; return 0; }
  bool RecordingIsInitialized() const override { return record_init_; }
  int32_t StartPlayout() override { return output_->StartPlayout(); }
  int32_t StopPlayout() override { return output_->StopPlayout(); }
  bool Playing() const override { return output_->Playing(); }
  int32_t StartRecording() override;
  int32_t StopRecording() override {
    recording_.store(false);
    if (input_thread_.joinable()) input_thread_.join();
    record_init_ = false; return 0;
  }
  bool Recording() const override { return recording_.load(); }
  int32_t InitSpeaker() override { return output_->InitSpeaker(); }
  bool SpeakerIsInitialized() const override { return output_->SpeakerIsInitialized(); }
  int32_t InitMicrophone() override { return 0; }
  bool MicrophoneIsInitialized() const override { return true; }
  int32_t SpeakerVolumeIsAvailable(bool* v) override { *v = true; return 0; }
  int32_t SetSpeakerVolume(uint32_t v) override { SetGain(v / 255.0f); return 0; }
  int32_t SpeakerVolume(uint32_t* v) const override { *v = gain_.load() * 255; return 0; }
  int32_t MaxSpeakerVolume(uint32_t* v) const override { *v = 255; return 0; }
  int32_t MinSpeakerVolume(uint32_t* v) const override { *v = 0; return 0; }
  int32_t MicrophoneVolumeIsAvailable(bool* v) override { *v = false; return 0; }
  int32_t SetMicrophoneVolume(uint32_t) override { return 0; }
  int32_t MicrophoneVolume(uint32_t* v) const override { *v = 0; return 0; }
  int32_t MaxMicrophoneVolume(uint32_t* v) const override { *v = 0; return 0; }
  int32_t MinMicrophoneVolume(uint32_t* v) const override { *v = 0; return 0; }
  int32_t SpeakerMuteIsAvailable(bool* v) override { *v = false; return 0; }
  int32_t SetSpeakerMute(bool) override { return -1; }
  int32_t SpeakerMute(bool* v) const override { *v = stopped_.load(); return 0; }
  int32_t MicrophoneMuteIsAvailable(bool* v) override { *v = false; return 0; }
  int32_t SetMicrophoneMute(bool) override { return -1; }
  int32_t MicrophoneMute(bool* v) const override { *v = false; return 0; }
  int32_t StereoPlayoutIsAvailable(bool* v) const override { return output_->StereoPlayoutIsAvailable(v); }
  int32_t SetStereoPlayout(bool v) override { return output_->SetStereoPlayout(v); }
  int32_t StereoPlayout(bool* v) const override { return output_->StereoPlayout(v); }
  int32_t StereoRecordingIsAvailable(bool* v) const override { *v = false; return 0; }
  int32_t SetStereoRecording(bool v) override { return v ? -1 : 0; }
  int32_t StereoRecording(bool* v) const override { *v = false; return 0; }
  int32_t PlayoutDelay(uint16_t* v) const override { return output_->PlayoutDelay(v); }
  bool BuiltInAECIsAvailable() const override { return false; }
  bool BuiltInAGCIsAvailable() const override { return false; }
  bool BuiltInNSIsAvailable() const override { return false; }
  int32_t EnableBuiltInAEC(bool v) override { return v ? -1 : 0; }
  int32_t EnableBuiltInAGC(bool v) override { return v ? -1 : 0; }
  int32_t EnableBuiltInNS(bool v) override { return v ? -1 : 0; }
  std::optional<Stats> GetStats() const override { return output_->GetStats(); }
  int32_t RecordedDataIsAvailable(const void*, size_t, size_t, size_t,
      uint32_t, uint32_t, int32_t, uint32_t, bool, uint32_t&) override { return -1; }
  int32_t NeedMorePlayData(size_t frames, size_t bytes, size_t channels,
      uint32_t rate, void* audio, size_t& out, int64_t* elapsed, int64_t* ntp) override;
  void PullRenderData(int bits, int rate, size_t channels, size_t frames,
      void* audio, int64_t* elapsed, int64_t* ntp) override;
 private:
  void Gate(void* data, size_t frames, size_t channels, uint32_t rate);
  webrtc::scoped_refptr<webrtc::AudioDeviceModule> output_;
  std::atomic<webrtc::AudioTransport*> transport_{nullptr};
  std::vector<int16_t> ring_;
  std::vector<int64_t> times_;
  const int64_t max_age_ns_;
  std::atomic<uint64_t> read_{0}, write_{0}, sent_{0}, pts_{0}, padding_{0}, late_ticks_{0};
  std::atomic<int64_t> origin_{-1}, last_voice_ns_{0};
  std::atomic<bool> recording_{false}, enabled_{false}, stopped_{false}, stale_{false};
  bool record_init_ = false;
  std::atomic<float> gain_{0.0f};
  std::thread input_thread_;
};
}  // namespace cv
#endif
