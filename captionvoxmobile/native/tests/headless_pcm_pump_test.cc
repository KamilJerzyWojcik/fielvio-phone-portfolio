#include "headless_pcm_pump.h"
#include <atomic>
#include <cassert>
#include <chrono>
#include <thread>
#include <vector>

struct Sink {
  std::atomic<int> calls{0};
  std::atomic<int> bad{0};
  int16_t expected;
  static void Write(void* context, const int16_t* pcm, unsigned count) {
    auto& sink = *static_cast<Sink*>(context);
    if (count != 240) ++sink.bad;
    for (unsigned i = 0; i < count; ++i) if (pcm[i] != sink.expected) ++sink.bad;
    ++sink.calls;
  }
};
int main() {
  Sink outgoing{{0}, {0}, 1800}, incoming{{0}, {0}, -1400};
  cv::HeadlessPCMPump a([&](int16_t* pcm, size_t count) {
    std::fill(pcm, pcm + count, outgoing.expected); return count;
  }, Sink::Write, &outgoing);
  cv::HeadlessPCMPump b([&](int16_t* pcm, size_t count) {
    std::fill(pcm, pcm + count, incoming.expected); return count;
  }, Sink::Write, &incoming);
  assert(a.Start()); assert(a.Start()); assert(b.Start());
  std::this_thread::sleep_for(std::chrono::milliseconds(85));
  a.Stop(); b.Stop();
  const int before = outgoing.calls;
  assert(before >= 3 && before <= 16);
  assert(incoming.calls >= 3 && incoming.calls <= 16);
  assert(outgoing.bad == 0 && incoming.bad == 0);
  std::this_thread::sleep_for(std::chrono::milliseconds(30));
  assert(outgoing.calls == before);
  Sink malformed{{0}, {0}, 0};
  cv::HeadlessPCMPump invalid([](int16_t*, size_t count) { return count + 1; }, Sink::Write, &malformed);
  assert(invalid.Start());
  std::this_thread::sleep_for(std::chrono::milliseconds(25));
  invalid.Stop(); assert(malformed.calls == 0);
  struct Times {
    std::vector<std::chrono::steady_clock::time_point> values;
    static void Write(void* context, const int16_t*, unsigned) {
      static_cast<Times*>(context)->values.push_back(std::chrono::steady_clock::now());
    }
  } times;
  bool first = true;
  cv::HeadlessPCMPump delayed([&](int16_t*, size_t count) {
    if (first) { first = false; std::this_thread::sleep_for(std::chrono::milliseconds(65)); }
    return count;
  }, Times::Write, &times);
  assert(delayed.Start());
  std::this_thread::sleep_for(std::chrono::milliseconds(105));
  delayed.Stop();
  assert(times.values.size() >= 2);
  // A delayed decode must not cause a catch-up pair of callbacks at once.
  assert(times.values[1] - times.values[0] >= std::chrono::milliseconds(8));
}
