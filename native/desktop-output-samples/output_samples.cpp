#include "output_samples.h"
#include "output_samples_api.h"

#include <algorithm>
#include <thread>

namespace lazer {
namespace {
using namespace std::chrono_literals;
constexpr auto idleAfter = 1s;
constexpr auto staleAfter = 160ms;
constexpr auto retryAfter = 1s;
} // namespace

bool OutputSamples::wantsCapture(uint64_t generation) const {
    return generation == generation_ && Clock::now() < deadline_.load();
}

void OutputSamples::append(uint64_t generation, uint32_t stream, const float* pcm, size_t count) {
    if (count == 0) return;
    std::lock_guard lock(mutex_);
    if (!wantsCapture(generation)) return;

    const auto now = Clock::now();
    auto& state = streams_.try_emplace(stream).first->second;
    if (state.updated < now - staleAfter) state.written = 0;
    if (count > capacity) {
        if (pcm) pcm += count - capacity;
        count = capacity;
    }
    for (size_t i = 0; i < count; ++i) {
        state.ring[state.written++ % capacity] = pcm ? pcm[i] : 0.0f;
    }
    state.updated = now;
}

void OutputSamples::remove(uint32_t stream) {
    std::lock_guard lock(mutex_);
    streams_.erase(stream);
}

int OutputSamples::read(float* out, int length) {
    if (length <= 0) return 0;
    // Reading from the UI never waits for a capture callback or device call.
    std::unique_lock lock(mutex_, std::try_to_lock);
    if (!lock) return 0;

    const auto now = Clock::now();
    if (now >= deadline_.load()) {
        ++generation_;
        streams_.clear();
    }
    deadline_ = now + idleAfter;
    if (!workerRunning_) {
        std::thread([samples = shared_from_this()] { samples->run(); }).detach();
        workerRunning_ = true;
    }

    // Align streams by the end of their latest batch before adding them. This
    // allows both sides of a crossfade to contribute even if callbacks stagger.
    const auto oldest = now - staleAfter;
    auto end = now;
    for (const auto& [id, stream] : streams_) {
        if (stream.updated >= oldest) end = std::min(end, stream.updated);
    }
    const int requested = std::min(length, window);
    const auto frames = [&](const Stream& stream) -> std::pair<size_t, int> {
        if (stream.updated < oldest) return {0, 0};
        const auto elapsed = std::chrono::duration<double>(stream.updated - end).count();
        const auto back = static_cast<size_t>(elapsed * rate);
        const auto available = std::min<size_t>(capacity, stream.written);
        if (back >= available) return {0, 0};
        return {stream.written - back, std::min(requested, static_cast<int>(available - back))};
    };

    int longest = 0;
    for (const auto& [id, stream] : streams_) {
        longest = std::max(longest, frames(stream).second);
    }
    if (!out || longest == 0) return longest;
    std::fill_n(out, longest, 0.0f);
    for (const auto& [id, stream] : streams_) {
        const auto [last, count] = frames(stream);
        for (int i = 0; i < count; ++i) {
            out[longest - count + i] += stream.ring[(last - count + i) % capacity];
        }
    }
    return longest;
}

void OutputSamples::reset() {
    std::lock_guard lock(mutex_);
    ++generation_;
    streams_.clear();
    interrupted_.notify_one();
}

void OutputSamples::stop() {
    std::lock_guard lock(mutex_);
    ++generation_;
    deadline_ = Clock::time_point::min();
    streams_.clear();
    interrupted_.notify_one();
}

void OutputSamples::run() {
    std::unique_lock lock(mutex_);
    for (;;) {
        const uint64_t generation = generation_;
        if (!wantsCapture(generation)) break;
        lock.unlock();
        try {
            captureOutput(*this, generation);
        } catch (...) {
            // Capture is optional. A failed session is retried off the UI.
        }
        lock.lock();
        streams_.clear();
        // A reset starts a new capture session immediately. Server or device
        // errors back off while there is still a reader requesting samples.
        const auto retryAt = Clock::now() + retryAfter;
        while (wantsCapture(generation) && Clock::now() < retryAt) {
            interrupted_.wait_until(lock, std::min(retryAt, deadline_.load()));
        }
    }
    workerRunning_ = false;
}

} // namespace lazer

struct LazerOutputSamples {
    std::shared_ptr<lazer::OutputSamples> samples;
};

uint32_t lazer_output_samples_abi_version() {
    return 1;
}

uint32_t lazer_output_samples_rate() {
    return lazer::OutputSamples::rate;
}

LazerOutputSamples* lazer_output_samples_create() {
    if (!lazer::supportsOutputCapture()) return nullptr;
    try {
        return new LazerOutputSamples{std::make_shared<lazer::OutputSamples>()};
    } catch (...) {
        return nullptr;
    }
}

int32_t lazer_output_samples_read(LazerOutputSamples* handle, float* out, int32_t length) {
    try {
        return handle ? handle->samples->read(out, length) : 0;
    } catch (...) {
        return 0;
    }
}

void lazer_output_samples_reset(LazerOutputSamples* handle) {
    if (handle) handle->samples->reset();
}

void lazer_output_samples_stop(LazerOutputSamples* handle) {
    if (handle) handle->samples->stop();
}

void lazer_output_samples_destroy(LazerOutputSamples* handle) {
    if (!handle) return;
    handle->samples->stop();
    delete handle;
}
