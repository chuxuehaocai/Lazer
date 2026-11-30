/* The engine: two threads and one ring. The pump thread turns the container into PCM blocks and runs
 * them through the DSP chain; the render thread owns the audio endpoint and drains the ring one
 * device period at a time. Control calls are answered from the caller's thread and only ever set
 * flags, so no JNA call can block on the device. */
#ifndef LAZER_AUDIO_ENGINE_H
#define LAZER_AUDIO_ENGINE_H

#include <array>
#include <atomic>
#include <condition_variable>
#include <cstdint>
#include <mutex>
#include <memory>
#include <string>
#include <thread>
#include <vector>

#include "dsp_chain.h"
#include "internal.h"
#include "audio_output.h"
#include "ring_buffer.h"
#include "source.h"

namespace lazer::audio {

/* How the outgoing song leaves a transition. The reference player's DJ planner chooses between a
 * beat repeat, a reverb, a closing filter and an echo (`am_dj.inc`); the engine renders the last
 * three — there is no repeat to render — and picks between them in engine.cpp. */
enum class AutoMixExit { Echo, Reverb, Filter };

class Engine;

class Engine : public SourceConsumer {
public:
    static Engine *create(const LazerAudioEngineConfig &config);
    static Engine *create(const LazerAudioEngineConfig &config, std::unique_ptr<AudioOutput> output);
    void destroy();

    int32_t open(const wchar_t *path, const LazerAudioReader *reader,
        const LazerAudioOpenParams &params);
    int32_t queueReader(uint64_t queueGeneration, const LazerAudioReader &reader,
        const LazerAudioOpenParams &params);
    int32_t clearQueuedReader(uint64_t queueGeneration, bool preserveAudible = false);
    int32_t clearQueuedReaderEx(uint64_t targetQueueGeneration, uint64_t requestGeneration,
        bool preserveAudible = false);
    int32_t play();
    int32_t pause();
    int32_t stop();
    int32_t seek(int64_t positionMillis);
    int32_t setVolume(double volume);
    int32_t setAutoMix(int32_t durationMillis);
    int32_t setDsp(const LazerAudioDspConfig &dsp);
    int32_t setDevice(const LazerAudioDeviceConfig &device);
    void snapshot(LazerAudioSnapshot &out);
    void streamInfo(LazerAudioStreamInfo &out);
    int32_t readSamples(float *out, int32_t capacity);
    [[nodiscard]] const std::string &lastError() const { return lastError_; }
    int32_t readLog(int32_t *level, char *message, uint32_t capacity) {
        return log_.read(level, message, capacity);
    }

    static std::string buildInformation();

private:
    struct SourceSlot;

    explicit Engine(LazerAudioEngineConfig config);
    Engine(LazerAudioEngineConfig config, std::unique_ptr<AudioOutput> output);
    ~Engine() override;

    /* SourceConsumer */
    int32_t accept(const uint8_t *bytes, int32_t frameCount) override;
    bool shouldPump() const override;
    bool isCancelled() const override;
    void onSeekApplied() override;

    void pumpLoop();
    /* Feeds the first seconds of the active source into its beat grid. */
    void captureBeatGridLocked(const float *samples, int32_t frames, size_t channels);
    void renderLoop();
    void releasePipelineBuffers();
    /* Consumes the incoming source's silent intro from its prefetch buffer and returns the frames
     * it skipped, so the overlap starts on music instead of dead air. */
    int64_t consumeIncomingSilence(SourceSlot &candidate, int32_t sampleRate, size_t channels);
    /* How strongly the two decks' low bands clash (0 = none, up to `kBassSwapMax`), measured from
     * the outgoing block and the head of the incoming prefetch buffer. Writes the head's peak
     * sample into `incomingPeak` when it is given: the level half of the exit planner, whose
     * outgoing half is the deck's own held peak. */
    double measureBassClash(
        const float *outgoing, int32_t outgoingFrames, SourceSlot &candidate, int32_t sampleRate,
        size_t channels, double *incomingPeak);
    /* One frame of the armed exit effect on one channel: returns what it adds to the output and
     * feeds the effect's delay line. `input` is the outgoing lane while the mix runs, and zero
     * during the ring-out that follows it. */
    double mixExitEffect(double input, size_t channel);
    /* The reference player's DJ choice, run on the two facts the engine can measure: the level
     * difference between the songs (its filter) and, in place of the musical key it has no analysis
     * for, how much their low bands clash. */
    static AutoMixExit planExitEffect(double levelDeltaDb, double bassClash);
    /* The overlap, moved onto the outgoing source's beat grid so the mix starts on a beat. */
    int64_t snapOverlapToBeat(
        const SourceSlot &slot, int64_t desiredFrames, int64_t mixStartOutputFrames);
    /* Extra frames to skip at the head of the incoming source so that its beat lines fall where the
     * outgoing source's do at the moment the mix starts. */
    int64_t beatPhaseSkipFrames(const SourceSlot &incoming, int64_t consumedFrames,
        const SourceSlot &outgoing, int64_t mixStartOutputFrames);
    int32_t configurePipeline();
    /* True while the float DSP/volume chain is actually on the signal path. */
    [[nodiscard]] bool dspInPath() const;
    /* Position from atomics only: usable from the render thread, which must not take sourceMutex_. */
    [[nodiscard]] int64_t renderPositionMillis() const noexcept;
    /* Applies the codec-string commit the render thread asked for at a frame seam. Producer side. */
    void applyPendingPresentationCommit();
    void raise(int32_t event, int32_t detail, int64_t positionMillis);
    void publishTerminal(int32_t event, int32_t detail, int64_t positionMillis);
    void setError(const std::string &text, int32_t code);
    void setErrorLocked(const std::string &text, int32_t code);
    void joinThreads();
    void teardown();
    AudioSource &currentSource() noexcept;
    const AudioSource &currentSource() const noexcept;
    bool currentSourceEnded() const;
    void resetTimelineForSeek();
    int32_t tryStartQueuedSource(bool &started, std::string &error);
    void cancelCurrentSources();
    /* Moves the live slots out of the engine state and cancels their workers. The returned slots
     * keep waiting for their preparation on `retiredSources_` until reapRetiredSources() runs. */
    void retireCurrentSources();
    /* Waits — outside every engine mutex — until each retired slot has finished its preparation,
     * joined its worker and closed its reader, then drops them. Must not be called with
     * lifecycleMutex_ or sourceMutex_ held: the preparation thread takes both to publish or
     * abandon its slot, so waiting under either one would deadlock. */
    void reapRetiredSources();
    int64_t currentPositionMillis() const;
    int64_t currentPositionMillisLocked() const;
    uint64_t convertToOutput(const float *source, int32_t frames, uint8_t *destination);
    void resetDopMarker() noexcept;

    LazerAudioEngineConfig config_{};
    LogProxy log_;

    /* Guards the control-facing fields: state, error text and the descriptors published to the UI. */
    /* Event callbacks can reenter a control API on the opening thread. Recursive
     * ownership makes try_lock defined in that case; controls still reject
     * Preparing so the selected strict-output policy cannot change mid-open. */
    mutable std::recursive_mutex apiMutex_;
    /* Serializes open/stop/teardown while allowing worker errors to take apiMutex_ during joins. */
    std::mutex lifecycleMutex_;
    /* Protects the active and queued source slots while control/snapshot calls read metadata. */
    mutable std::mutex sourceMutex_;
    std::mutex sourceRetirementMutex_;
    std::condition_variable sourceRetirementChanged_;
    std::atomic<bool> sourceRetirementPending_{false};
    std::atomic<int32_t> state_{LazerAudioStateIdle};
    std::atomic<bool> paused_{true};
    std::atomic<bool> cancelled_{false};
    std::atomic<bool> stopping_{false};
    std::atomic<uint64_t> sessionGeneration_{0};
    /* Queue requests and installed successors use separate generations. A request advances as
     * soon as it is accepted so an older in-flight preparation cannot publish; the installed
     * generation changes only when nextSource_ is actually published. */
    std::atomic<uint64_t> queueRequestGeneration_{0};
    std::atomic<uint64_t> queueInstalledGeneration_{0};
    std::string lastError_;
    std::atomic<int32_t> lastErrorCode_{LazerAudioOk};
    /* The first terminal writer publishes one coherent immutable event record before publishing
     * the terminal engine state. The record resets only after the previous session's workers join. */
    std::atomic<bool> terminalClaimed_{false};
    std::atomic<int32_t> terminalEvent_{-1};
    std::atomic<int32_t> terminalDetail_{0};
    std::atomic<int64_t> terminalPositionMillis_{0};

    std::shared_ptr<SourceSlot> source_;
    std::shared_ptr<SourceSlot> nextSource_;
    std::shared_ptr<SourceSlot> preparingSource_;
    /* Slots retired from the live fields, waiting to be reaped. Guarded by `sourceMutex_`; the
     * waiter must hold no engine mutex while it waits on them. */
    std::vector<std::shared_ptr<SourceSlot>> retiredSources_;
    /* During a queued transition, source_ is already decoding the successor while the ring still
     * contains frames from the audible track. Keep the last audible metadata until its frame seam.
     *
     * The render thread must be able to report the audible track without taking `sourceMutex_` — a
     * blocking acquisition inside the output callback is exactly what this engine forbids — so the
     * scalars it needs are mirrored twice: the producer fills `pendingPresentation_` when it prepares
     * a successor, and the render thread commits them into `activePresentation_` with plain atomic
     * stores at the frame seam. `presentationDescription_` keeps the full description (including the
     * codec string, which only the UI reads) and is committed by the producer once it observes the
     * render thread's commit counter. */
    struct RenderPresentation {
        std::atomic<int64_t> durationMillis{0};
        std::atomic<int64_t> seekTargetMillis{0};
        std::atomic<int32_t> sampleRate{0};
        std::atomic<int32_t> channels{0};
        std::atomic<int32_t> bitsPerSample{0};
        std::atomic<int32_t> bitrateKbps{0};
        std::atomic<int32_t> dsd{0};
        std::atomic<int32_t> dsdRateMultiplier{0};
        std::atomic<int32_t> lossless{0};

        /* Plain stores: each field is independent and only ever read as "the audible track's". */
        void publish(const StreamDescription &description, int64_t seekTarget) noexcept {
            durationMillis.store(description.durationMillis, std::memory_order_release);
            seekTargetMillis.store(seekTarget, std::memory_order_release);
            sampleRate.store(description.sampleRate, std::memory_order_release);
            channels.store(description.channels, std::memory_order_release);
            bitsPerSample.store(description.bitsPerSample, std::memory_order_release);
            bitrateKbps.store(description.bitrateKbps, std::memory_order_release);
            dsd.store(description.dsd ? 1 : 0, std::memory_order_release);
            dsdRateMultiplier.store(description.dsdRateMultiplier, std::memory_order_release);
            lossless.store(description.lossless ? 1 : 0, std::memory_order_release);
        }
    };

    RenderPresentation pendingPresentation_;
    RenderPresentation activePresentation_;
    StreamDescription presentationDescription_;
    StreamDescription pendingPresentationDescription_;
    int64_t presentationSeekTargetMillis_ = 0;
    int64_t pendingPresentationSeekTargetMillis_ = 0;
    int32_t presentationBufferedPercent_ = 0;
    /* The render thread asks for the codec-string commit; the producer applies it on its own thread. */
    std::atomic<uint64_t> presentationCommitRequested_{0};
    std::atomic<uint64_t> presentationCommitApplied_{0};
    /* Mirror of the current source's end-of-stream flag, published by the producer so the render
     * thread never has to take sourceMutex_ to ask. */
    std::atomic<bool> sourceEndedMirror_{false};
    std::unique_ptr<AudioOutput> output_;
    RingBuffer ring_;
    /* Ring hysteresis, published for the diagnostics panel (ABI v26). */
    std::atomic<int32_t> ringLowWatermarkFrames_{0};
    std::atomic<int32_t> ringHighWatermarkFrames_{0};
    /* Producer-side latch: feeding stops at the high watermark and resumes at the low one (or when
     * the pause has lasted longer than the engine's limit, so a parked consumer cannot latch it). */
    bool producerPausedForRing_ = false;
    std::chrono::steady_clock::time_point producerPausedSince_{};
    DspChain dsp_;

    std::atomic<double> volume_{1.0};
    std::atomic<bool> volumeDirty_{false};
    std::atomic<int64_t> volumeRampMillis_{200};
    std::atomic<int32_t> autoMixMillis_{0};
    std::atomic<double> cancelledOverlapGain_{-1.0};
    double overlapRecoveryGain_ = 1.0;
    int64_t overlapRecoveryFrames_ = 0;

    /* AutoMix transition accounting, all render-thread only.
     *
     * `autoMixOutgoingEnergy_`/`autoMixIncomingEnergy_` accumulate both sides of the overlap for
     * its first quarter second, which is what the level match is derived from: two songs mastered
     * at very different loudness must not step the level when they trade places. The match eases
     * back to unity by the end of the overlap so the hand-off is level-continuous, and
     * `autoMixLimiterGain_` is the peak envelope that keeps their sum inside full scale. */
    double autoMixOutgoingEnergy_ = 0.0;
    double autoMixIncomingEnergy_ = 0.0;
    int64_t autoMixLevelFrames_ = 0;
    /* The applied match and the one the measurement asked for: the applied value follows the
     * target over a few tens of milliseconds so the correction itself never steps. */
    double autoMixIncomingGain_ = 1.0;
    double autoMixIncomingGainTarget_ = 1.0;
    double autoMixLimiterGain_ = 1.0;
    /* The low end is handed over rather than doubled: each deck's one-pole low band
     * (`kBassSwapCutoffHz`) is subtracted from that deck while the other one owns the bass, by
     * `autoMixBassAmount_` — the reference player's `bass_handoff`. */
    std::vector<double> autoMixOutgoingLow_;
    std::vector<double> autoMixIncomingLow_;
    double autoMixBassAmount_ = 0.0;
    /* The outgoing song's exit: a delay line of its own lane, read back either at the reference
     * player's taps — three of them, one beat apart, each 0.28 of the previous — or through the
     * reverb's combs, while the mix runs and for a few beats after it. That ring-out is what lets
     * the song leave over the incoming one instead of being cut. */
    std::vector<double> autoMixEcho_;
    int64_t autoMixEchoCapacity_ = 0;
    int64_t autoMixEchoIndex_ = 0;
    int64_t autoMixEchoDelayFrames_ = 0;
    int64_t autoMixEchoTailFrames_ = 0;
    int64_t autoMixEchoElapsedFrames_ = 0;
    bool autoMixEchoActive_ = false;
    /* Which exit the song takes, and the state the two delay-line exits and the filter need: the
     * reverb's comb delays and damping, the filter's one-pole per channel, and the outgoing deck's
     * level as its planner sees it. */
    AutoMixExit autoMixExit_ = AutoMixExit::Echo;
    std::vector<int64_t> autoMixReverbDelayFrames_;
    std::vector<double> autoMixReverbDamp_;
    double autoMixReverbDampCoef_ = 0.5;
    std::vector<double> autoMixFilterState_;
    double autoMixOutgoingPeak_ = 0.0;
    /* Scratch for peeking at the incoming source's head: its silent intro and, when it has no grid
     * yet, its tempo. */
    std::vector<float> autoMixSilenceScratch_;

    std::wstring deviceId_;
    LazerAudioDeviceConfig device_{};
    AudioOutputSession outputSession_{};
    TargetFormat floatTarget_{};
    /* One packer spans a complete Native DSD output session, including queued source boundaries. */
    NativeDsdPacker nativeDsdPacker_{};
    bool dspBypassed_ = false;
    /* Set by configurePipeline: the initialized session runs the source's own rate, channel count
     * and depth, with no resampling and no requantization. Reported as
     * `output_format_matches_source` so "bit-perfect" can be checked instead of asserted. */
    bool formatMatchesSource_ = false;
    /* Pump-thread-only per-source ReplayGain ramp; starts at the opened track's gain and retargets
     * only after the queued successor has been activated at the producer-side frame boundary. */
    double replayGainCurrentLinear_ = 1.0;
    double replayGainTargetLinear_ = 1.0;
    int64_t replayGainRampRemainingFrames_ = 0;
    std::atomic<bool> bitPerfectActive_{false};
    std::atomic<bool> dopActive_{false};
    std::atomic<bool> nativeDsdActive_{false};
    std::atomic<int32_t> outputPeakMilliDbfs_{-120'000};
    std::atomic<int32_t> limiterGainReductionMilliDb_{0};
    std::atomic<uint64_t> outputClippedSampleCount_{0};
    std::atomic<bool> outputTelemetryValid_{false};
    /* Analysis tap for the visualizer. `accept()` writes one mono sample per output-rate frame
     * right after the DSP chain runs, and `readSamples` copies the newest window out. It is a
     * plain ring under a short lock rather than an atomic buffer: the only reader is a UI frame
     * loop, and the alternative — a lock-free writer — would let a reader see a block that is
     * still being written. Bit-perfect, DoP and native DSD bypass the float path entirely, so a
     * tap that stays at zero is the honest answer there. */
    mutable std::mutex analysisMutex_;
    static constexpr size_t kAnalysisSampleCapacity = 2048;
    std::array<float, kAnalysisSampleCapacity> analysisSamples_{};
    size_t analysisWriteIndex_ = 0;
    size_t analysisSampleCount_ = 0;
    uint64_t ditherState_ = 0x9e3779b97f4a7c15ULL;
    uint8_t dopNextMarker_ = 0x05;

    std::thread pumpThread_;
    std::thread renderThread_;

    /* Reused by the pump thread so a DSP block never allocates per frame. */
    std::vector<uint8_t> convertScratch_;
    std::vector<uint8_t> queuedPcmScratch_;
    std::vector<uint8_t> nativeDsdScratch_;
    std::vector<float> autoMixScratch_;

    /* Render-side accounting, reset whenever the producer flushes the ring for a seek. */
    std::atomic<int64_t> renderedFrames_{0};
    std::atomic<int64_t> writtenFrames_{0};
    std::atomic<int64_t> acceptedFrames_{0};
    std::atomic<int64_t> trackStartOutputFrame_{0};
    std::atomic<int64_t> pendingTrackChangedFrame_{-1};
    std::atomic<bool> pendingPresentationReady_{false};
    /* A seek into an activated, not-yet-presented successor preserves its output-frame boundary. */
    std::atomic<bool> pendingPresentationSeek_{false};
    std::atomic<bool> seekFlushRequested_{false};
    std::atomic<int64_t> requestedSeekTargetMillis_{-1};
    std::atomic<bool> endedRaised_{false};
    std::atomic<bool> pumpFinished_{false};
    std::atomic<int32_t> exclusiveInFlightAudioFrames_{0};
    std::atomic<int32_t> underrunActive_{0};
    std::atomic<uint64_t> underrunFrames_{0};
    bool streamStarted_ = false;
};

}  // namespace lazer::audio

#endif  // LAZER_AUDIO_ENGINE_H
