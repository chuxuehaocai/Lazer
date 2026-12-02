#pragma once

#include "audio_output.h"
#include <algorithm>
#include <utility>

namespace lazer::audio {

// Select by the persistent device namespace before opening. A refusal from the
// explicitly selected driver is returned to the player without opening system audio.
class RoutedAudioOutput final : public AudioOutput {
public:
    RoutedAudioOutput(std::string prefix, std::unique_ptr<AudioOutput> system,
        std::unique_ptr<AudioOutput> direct)
        : prefix_(std::move(prefix)), system_(std::move(system)),
          direct_(std::move(direct)), active_(system_.get()) {}

    bool strictDirectOutputRequests(std::wstring_view id) const noexcept override {
        return id.size() >= prefix_.size() && std::equal(prefix_.begin(), prefix_.end(), id.begin());
    }
    int32_t open(const AudioOutputRequest &request, const StreamDescription &source,
        AudioOutputSession &facts, std::string &error, LogProxy *log) override {
        close();
        active_ = request.deviceId.starts_with(prefix_) ? direct_.get() : system_.get();
        return active_->open(request, source, facts, error, log);
    }
    void close() override { active_->close(); }
    void closeForReplacement() override { active_->closeForReplacement(); }
    int32_t start(std::string &error) override { return active_->start(error); }
    int32_t stop(std::string &error) override { return active_->stop(error); }
    int32_t reset(std::string &error) override { return active_->reset(error); }
    int32_t enterRenderThread(std::string &error) override { return active_->enterRenderThread(error); }
    void leaveRenderThread() noexcept override { active_->leaveRenderThread(); }
    OutputWaitResult waitForReady(int32_t timeout, std::string &error) override {
        return active_->waitForReady(timeout, error);
    }
    int32_t writableFrames(std::string &error) override { return active_->writableFrames(error); }
    int32_t queuedFrames(std::string &error) override { return active_->queuedFrames(error); }
    OutputDrainResult drain(std::string &error) override { return active_->drain(error); }
    int32_t write(const uint8_t *bytes, int32_t frames, std::string &error) override {
        return active_->write(bytes, frames, error);
    }
    bool isOpen() const noexcept override { return active_->isOpen(); }

private:
    std::string prefix_;
    std::unique_ptr<AudioOutput> system_, direct_;
    AudioOutput *active_;
};
} // namespace lazer::audio
