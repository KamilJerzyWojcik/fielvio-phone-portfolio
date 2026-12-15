#pragma once
#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <cstdint>
#include <functional>
#include <thread>

namespace cv {
// A headless peer must continuously pull decoded audio to advance WebRTC's
// jitter buffer. PCM never enters the JSON/UI event queue or a hardware ADM.
// The sink is synchronous, receives borrowed PCM16 mono 24 kHz, and must not
// block or stop the pump from its callback. Stop joins all in-flight callbacks.
class HeadlessPCMPump {
 public:
  using Pull = std::function<size_t(int16_t*, size_t)>;
  using Sink = void (*)(void*, const int16_t*, unsigned);
  HeadlessPCMPump(Pull pull, Sink sink, void* context)
      : pull_(std::move(pull)), sink_(sink), context_(context) {}
  ~HeadlessPCMPump() { Stop(); }
  bool Start() {
    if (!sink_) return false;
    if (running_.exchange(true)) return true;
    thread_ = std::thread([this] {
      auto next = std::chrono::steady_clock::now();
      while (running_.load(std::memory_order_acquire)) {
        std::array<int16_t, 240> samples{};
        const auto count = pull_(samples.data(), samples.size());
        if (count > 0 && count <= samples.size() && running_.load(std::memory_order_acquire))
          sink_(context_, samples.data(), static_cast<unsigned>(count));
        next += std::chrono::milliseconds(10);
        const auto now = std::chrono::steady_clock::now();
        // Never replay a burst after a scheduling stall.
        if (now > next + std::chrono::milliseconds(20)) next = now + std::chrono::milliseconds(10);
        std::this_thread::sleep_until(next);
      }
    });
    return true;
  }
  void Stop() {
    running_.store(false, std::memory_order_release);
    if (thread_.joinable()) thread_.join();
  }
 private:
  const Pull pull_;
  const Sink sink_;
  void* const context_;
  std::atomic<bool> running_{false};
  std::thread thread_;
};
}  // namespace cv
