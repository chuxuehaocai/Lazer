#pragma once

#include <array>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstddef>
#include <cstdint>
#include <map>
#include <memory>
#include <mutex>

namespace lazer {

class OutputSamples : public std::enable_shared_from_this<OutputSamples> {
public:
    using Clock = std::chrono::steady_clock;
    static constexpr int rate = 48000;
    static constexpr int window = 2048;
    // Keep enough history to align sink inputs delivered in different batches.
    static constexpr int capacity = 16384;

    bool wantsCapture(uint64_t generation) const;
    void append(uint64_t generation, uint32_t stream, const float* pcm, size_t count);
    void remove(uint32_t stream);
    int read(float* out, int length);
    void reset();
    void stop();

private:
    struct Stream {
        std::array<float, capacity> ring;
        size_t written = 0;
        Clock::time_point updated = Clock::time_point::min();
    };

    void run();

    std::atomic<uint64_t> generation_{0};
    std::atomic<Clock::time_point> deadline_{Clock::time_point::min()};
    std::mutex mutex_;
    std::condition_variable interrupted_;
    bool workerRunning_ = false;
    std::map<uint32_t, Stream> streams_;
};

bool supportsOutputCapture();
// Runs on the worker until demand ends, reset invalidates the session, or the
// server/device is lost. It must never fall back to whole-device capture.
void captureOutput(OutputSamples& samples, uint64_t generation);

} // namespace lazer
