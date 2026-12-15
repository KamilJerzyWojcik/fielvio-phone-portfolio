#include "application_adm.h"
#include "api/array_view.h"
#include <array>
namespace cv {
bool ApplicationADM::Append(const float* data,size_t count) {
  if (!enabled_.load() || stale_.load() || !count) return false;
  const auto write=write_.load(std::memory_order_relaxed), read=read_.load(std::memory_order_acquire);
  if (count > ring_.size() || write-read+count > ring_.size()) return false;
  webrtc::ArrayView<const float> input(data,count);
  for (size_t i=0;i<count;++i) if (!std::isfinite(input[i])) return false;
  const auto now=MonoNs();
  for (size_t i=0;i<count;++i) {
    ring_[(write+i)%ring_.size()]=static_cast<int16_t>(std::clamp(std::round(input[i]*32768.0),-32768.0,32767.0));
    times_[(write+i)%ring_.size()]=now;
  }
  write_.store(write+count,std::memory_order_release); return true;
}
Json::Value ApplicationADM::Snapshot() const {
  Json::Value v;
  const auto read=read_.load(), write=write_.load();
  v["acceptedInputSamples"]=Json::UInt64(write); v["sentInputSamples"]=Json::UInt64(sent_.load());
  v["pending_input_samples"]=Json::UInt64(write>=read?write-read:0);
  v["media_origin_pts"]=origin_.load()<0?Json::Value():Json::Value(Json::Int64(origin_.load()));
  v["media_pts_samples"]=Json::UInt64(pts_.load()); v["input_sample_rate"]=24000;
  v["synthetic_padding_samples"]=Json::UInt64(padding_.load());
  v["late_pacer_frames"]=Json::UInt64(late_ticks_.load()); v["input_stale"]=stale_.load();
  v["last_voice_ns"]=Json::Int64(last_voice_ns_.load()); v["monotonic_ns"]=Json::Int64(MonoNs());
  v["output_muted"]=stopped_.load(); return v;
}
int32_t ApplicationADM::StartRecording() {
  if (recording_.exchange(true)) return 0;
  input_thread_ = std::thread([this] {
    auto next = std::chrono::steady_clock::now();
    while (recording_.load()) {
      std::array<int16_t,240> samples = {};
      auto read = read_.load(std::memory_order_relaxed);
      auto write = write_.load(std::memory_order_acquire);
      size_t take = enabled_.load() ? std::min(uint64_t(240), write - read) : 0;
      if (take && MonoNs() - times_[read % ring_.size()] >= max_age_ns_) {
        stale_.store(true); take = 0;
      }
      if (take) {
        if (origin_.load() < 0) origin_.store(pts_.load());
        for (size_t i=0;i<take;++i) samples[i]=ring_[(read+i)%ring_.size()];
        sent_.fetch_add(take); read_.store(read+take,std::memory_order_release);
      }
      padding_.fetch_add(240-take); pts_.fetch_add(240);
      if (auto* transport = transport_.load()) {
        uint32_t level = 0;
        transport->RecordedDataIsAvailable(samples.data(), 240, 2, 1, 24000,
                                           0, 0, 0, false, level);
      }
      next += std::chrono::milliseconds(10);
      auto now = std::chrono::steady_clock::now();
      if (now > next + std::chrono::milliseconds(20)) {
        late_ticks_.fetch_add(1);
        next = now;  // Do not burst input faster than real time after a stall.
      }
      std::this_thread::sleep_until(next);
    }
  });
  return 0;
}
void ApplicationADM::Gate(void* data, size_t frames, size_t channels, uint32_t rate) {
  const auto count = frames * channels;
  webrtc::ArrayView<int16_t> pcm(static_cast<int16_t*>(data), count);
  for (size_t i=0;i<count;++i) if (std::abs(int(pcm[i])) >= 200) { last_voice_ns_.store(MonoNs()); break; }
  const bool muted = stopped_.load(std::memory_order_acquire);
  const float gain = gain_.load();
  if (muted) std::fill(pcm.begin(), pcm.end(), int16_t(0));
  else if (gain != 1.0f) for (size_t i=0;i<count;++i) pcm[i] = static_cast<int16_t>(pcm[i] * gain);

}
int32_t ApplicationADM::NeedMorePlayData(size_t frames, size_t bytes, size_t channels,
    uint32_t rate, void* audio, size_t& out, int64_t* elapsed, int64_t* ntp) {
  auto* transport = transport_.load();
  if (!transport || bytes != channels * sizeof(int16_t)) {
    std::memset(audio, 0, frames * bytes); out=frames*channels; return 0;
  }
  const auto rc = transport->NeedMorePlayData(frames, bytes, channels, rate, audio, out, elapsed, ntp);
  // AudioTransport returns total interleaved samples, not frames per channel.
  if (channels == 0 || out > frames * channels || out % channels != 0) {
    std::memset(audio, 0, frames * bytes);
    out = frames * channels;
    return -1;
  }
  Gate(audio, out / channels, channels, rate);
  return rc;
}
void ApplicationADM::PullRenderData(int bits, int rate, size_t channels, size_t frames,
    void* audio, int64_t* elapsed, int64_t* ntp) {
  auto* transport = transport_.load();
  if (!transport || bits != 16) { std::memset(audio,0,frames*channels*(bits/8));return; }
  transport->PullRenderData(bits, rate, channels, frames, audio, elapsed, ntp);
  Gate(audio, frames, channels, rate);
}
}  // namespace cv
