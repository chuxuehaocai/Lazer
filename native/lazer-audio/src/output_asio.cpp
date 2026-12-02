#include "output_asio.h"
#include "ring_buffer.h"
#include "../third_party/cwasio/cwASIO.h"

#include <windows.h>
#include <objbase.h>
#include <array>
#include <atomic>
#include <cstring>
#include <future>
#include <thread>

namespace lazer::audio {
namespace {

cwASIODriver *loadRegisteredDriver(const std::string &token, void *&lease) {
    if (!token.starts_with("asio:")) return nullptr;
    wchar_t name[256]{};
    if (MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, token.c_str() + 5, -1, name, 256) <= 1 ||
        wcschr(name, L'\\')) return nullptr;
    const auto key = std::wstring(L"SOFTWARE\\ASIO\\") + name;
    wchar_t text[40]{};
    DWORD bytes = sizeof(text);
    CLSID clsid{};
    if (RegGetValueW(HKEY_LOCAL_MACHINE, key.c_str(), L"CLSID", RRF_RT_REG_SZ,
            nullptr, text, &bytes) != ERROR_SUCCESS || text[0] != L'{' ||
        FAILED(CLSIDFromString(text, &clsid))) return nullptr;
    // A multi-client driver may allow several independent hosts. Serialize
    // Lazer instances by the actual registered class, including driver aliases.
    wchar_t canonical[40]{};
    if (!StringFromGUID2(clsid, canonical, 40)) return nullptr;
    auto mutexName = std::wstring(L"Local\\Lazer.Asio.") + canonical;
    HANDLE mutex = CreateMutexW(nullptr, FALSE, mutexName.c_str());
    if (!mutex) return nullptr;
    const DWORD acquired = WaitForSingleObject(mutex, 0);
    if (acquired != WAIT_OBJECT_0 && acquired != WAIT_ABANDONED) {
        CloseHandle(mutex);
        return nullptr;
    }
    lease = mutex;
    cwASIODriver *driver = nullptr;
    if (FAILED(CoCreateInstance(clsid, nullptr, CLSCTX_INPROC_SERVER, clsid,
            reinterpret_cast<void **>(&driver)))) return nullptr;
    return driver;
}

struct SampleLayout {
    int bits = 0;
    int bytes = 0;
    bool bigEndian = false;
    bool rightAligned = false;
};

SampleLayout sampleLayout(long type) {
    switch (type) {
        case ASIOSTInt16LSB: return {16, 2};
        case ASIOSTInt24LSB: return {24, 3};
        case ASIOSTInt32LSB: return {32, 4};
        case ASIOSTInt32LSB16: return {16, 4, false, true};
        case ASIOSTInt32LSB24: return {24, 4, false, true};
        case ASIOSTInt16MSB: return {16, 2, true};
        case ASIOSTInt24MSB: return {24, 3, true};
        case ASIOSTInt32MSB: return {32, 4, true};
        case ASIOSTInt32MSB16: return {16, 4, true, true};
        case ASIOSTInt32MSB24: return {24, 4, true, true};
        default: return {};
    }
}

// Dart FFI control calls may arrive on different OS threads. Keep every driver
// control call, including Release, on one STA with a Windows message pump.
class DriverThread {
public:
    bool launch() {
        wake_ = CreateEventW(nullptr, FALSE, FALSE, nullptr);
        if (!wake_) return false;
        std::promise<bool> ready;
        auto initialized = ready.get_future();
        thread_ = std::thread([this, ready = std::move(ready)]() mutable {
            if (FAILED(CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED))) {
                ready.set_value(false);
                return;
            }
            ready.set_value(true);
            for (;;) {
                const DWORD result = MsgWaitForMultipleObjectsEx(1, &wake_, INFINITE,
                    QS_ALLINPUT, MWMO_INPUTAVAILABLE);
                if (result == WAIT_OBJECT_0) {
                    std::unique_ptr<Task> task(pending_.exchange(nullptr));
                    if (!task) break;
                    (*task)();
                } else if (result == WAIT_OBJECT_0 + 1) {
                    MSG msg{};
                    if (PeekMessageW(&msg, nullptr, 0, 0, PM_REMOVE)) {
                        TranslateMessage(&msg);
                        DispatchMessageW(&msg);
                    }
                }
            }
            CoUninitialize();
        });
        running_ = initialized.get();
        return running_;
    }

    // Engine lifecycle operations serialize callers. The callback never submits
    // a task. An event keeps control requests out of a driver's own message loop.
    template<class F> bool call(F &&fn) {
        if (!running_) return false;
        auto task = std::make_unique<Task>(std::forward<F>(fn));
        auto done = task->get_future();
        pending_.store(task.release());
        SetEvent(wake_);
        done.get();
        return true;
    }
    void close() {
        if (running_) SetEvent(wake_);
        if (thread_.joinable()) thread_.join();
        running_ = false;
        if (wake_) CloseHandle(wake_);
        wake_ = nullptr;
    }
private:
    using Task = std::packaged_task<void()>;
    HANDLE wake_ = nullptr;
    bool running_ = false;
    std::atomic<Task *> pending_{nullptr};
    std::thread thread_;
};

class AsioOutput final : public AudioOutput {
public:
    explicit AsioOutput(AsioDriverLoader loader) : load_(loader) {}
    ~AsioOutput() override { close(); }

    int32_t open(const AudioOutputRequest &request, const StreamDescription &source,
        AudioOutputSession &session, std::string &error, LogProxy *) override {
        close();
        session = {};
        if (request.requireDoP || request.requireNativeDsd || source.dsd ||
            source.channels < 1 || source.channels > 2 || source.sampleRate <= 0) {
            error = "ASIO output requires mono or stereo PCM";
            return LazerAudioErrorUnsupported;
        }
        AsioOutput *empty = nullptr;
        if (!owner_.compare_exchange_strong(empty, this)) {
            error = "An ASIO driver session is already open";
            return LazerAudioErrorDevice;
        }
        rate_ = source.sampleRate;
        channels_ = source.channels;
        ready_ = CreateEventW(nullptr, FALSE, FALSE, nullptr);
        int32_t result = LazerAudioErrorDevice;
        error = "Could not start the ASIO driver thread";
        if (ready_ && control_.launch()) {
            control_.call([&] { result = prepare(request, source, session, error); });
        }
        if (result != LazerAudioOk) close();
        return result;
    }

    void close() override {
        if (owner_.load() != this) return;
        control_.call([this] {
            if (driver_) {
                playing_.store(false);
                if (started_) driver_->lpVtbl->stop(driver_);
                if (buffersCreated_) driver_->lpVtbl->disposeBuffers(driver_);
                driver_->lpVtbl->release(driver_);
                driver_ = nullptr;
            }
            if (lease_) {
                ReleaseMutex(lease_);
                CloseHandle(lease_);
                lease_ = nullptr;
            }
        });
        control_.close();
        if (ready_) CloseHandle(ready_);
        ready_ = nullptr;
        opened_ = started_ = buffersCreated_ = false;
        lost_.store(false);
        lastCallback_.store(0);
        submitted_ = 0;
        retired_.store(0);
        retireIndex_ = 0;
        owner_.store(nullptr);
    }

    int32_t start(std::string &error) override {
        if (!healthy(error)) return LazerAudioErrorDevice;
        bool ok = false;
        control_.call([&] {
            playing_.store(true);
            if (!started_) {
                lastCallback_.store(GetTickCount64());
                started_ = driver_->lpVtbl->start(driver_) == ASE_OK;
            }
            ok = started_;
        });
        if (ok && healthy(error)) return LazerAudioOk;
        playing_.store(false);
        error = "ASIO driver could not start playback at the negotiated rate";
        return LazerAudioErrorDevice;
    }
    int32_t stop(std::string &error) override {
        // Keep the driver's clock running while paused. The callback outputs
        // silence and retains all unread source frames for resume.
        playing_.store(false);
        return healthy(error) ? LazerAudioOk : LazerAudioErrorDevice;
    }
    int32_t reset(std::string &error) override {
        if (stop(error) != LazerAudioOk) return LazerAudioErrorDevice;
        bool stopped = false;
        control_.call([&] {
            stopped = !started_ || driver_->lpVtbl->stop(driver_) == ASE_OK;
            if (!stopped) return;
            started_ = false;
            lastCallback_.store(0);
            ring_.clearForProducer();
            ring_.acknowledgeFlushForConsumer();
            std::fill(retireSlots_.begin(), retireSlots_.end(), 0);
            submitted_ = 0;
            retired_.store(0);
        });
        if (stopped) return LazerAudioOk;
        error = "ASIO driver failed to reset playback";
        return LazerAudioErrorDevice;
    }
    OutputWaitResult waitForReady(int32_t timeout, std::string &error) override {
        if (!healthy(error)) return OutputWaitResult::Error;
        const auto status = WaitForSingleObject(ready_, std::max(0, timeout));
        if (!healthy(error)) return OutputWaitResult::Error;
        if (status == WAIT_OBJECT_0) return OutputWaitResult::Ready;
        if (status == WAIT_TIMEOUT) return OutputWaitResult::Timeout;
        error = "ASIO callback event failed";
        return OutputWaitResult::Error;
    }
    int32_t writableFrames(std::string &error) override {
        return healthy(error) ? ring_.writableFrames() : -1;
    }
    int32_t queuedFrames(std::string &error) override {
        return healthy(error) ? static_cast<int32_t>(submitted_ - retired_.load()) : -1;
    }
    OutputDrainResult drain(std::string &error) override {
        const auto queued = queuedFrames(error);
        return queued < 0 ? OutputDrainResult::Error :
            queued == 0 ? OutputDrainResult::Drained : OutputDrainResult::Pending;
    }
    int32_t write(const uint8_t *data, int32_t frames, std::string &error) override {
        if (!healthy(error)) return LazerAudioErrorDevice;
        if (frames < 0 || (frames && !data)) return LazerAudioErrorInvalidArgument;
        const auto written = ring_.write(data, frames);
        submitted_ += written;
        return written;
    }
    bool isOpen() const noexcept override { return opened_; }

private:
    int32_t prepare(const AudioOutputRequest &request, const StreamDescription &source,
        AudioOutputSession &session, std::string &error) {
        driver_ = load_(request.deviceId, lease_);
        if (!driver_ || !driver_->lpVtbl->init(driver_, GetDesktopWindow())) {
            error = "Selected ASIO driver is unavailable, busy, or failed to initialize";
            return LazerAudioErrorDevice;
        }
        auto &api = *driver_->lpVtbl;
        long inputs = 0, outputs = 0;
        double rate = 0;
        if (api.getChannels(driver_, &inputs, &outputs) != ASE_OK || outputs < channels_ ||
            ((api.getSampleRate(driver_, &rate) != ASE_OK || rate != rate_) && (api.canSampleRate(driver_, rate_) != ASE_OK ||
                api.setSampleRate(driver_, rate_) != ASE_OK))) {
            error = "ASIO driver refused the source channel count or sample rate";
            return LazerAudioErrorUnsupported;
        }
        buffers_ = {};
        long sampleType = -1;
        for (int ch = 0; ch < channels_; ++ch) {
            cwASIOChannelInfo info{};
            info.channel = ch;
            if (api.getChannelInfo(driver_, &info) != ASE_OK ||
                (ch && info.type != sampleType) || !sampleLayout(info.type).bytes) {
                error = "ASIO output channels must have a supported, matching integer PCM format";
                return LazerAudioErrorUnsupported;
            }
            sampleType = info.type;
            buffers_[ch].channelNum = ch;
        }
        layout_ = sampleLayout(sampleType);
        TargetFormat target{rate_, channels_, layout_.bits, layout_.bytes * 8};
        target.allowsPcmPadding = true;
        if (request.bitPerfect && !target.preservesIntegerPcm(source)) {
            error = "ASIO endpoint cannot preserve the decoded source precision or layout";
            return LazerAudioErrorUnsupported;
        }
        long minimum{}, maximum{}, step{};
        if (api.getBufferSize(driver_, &minimum, &maximum, &period_, &step) != ASE_OK ||
            period_ < 1 || period_ < minimum || period_ > maximum || period_ > 65536) {
            error = "ASIO driver reported an unusable buffer size";
            return LazerAudioErrorUnsupported;
        }
        ring_.reset(period_ * 4, target.frameBytes());
        scratch_.resize(static_cast<size_t>(period_) * target.frameBytes());
        if (api.createBuffers(driver_, buffers_.data(), channels_, period_, &callbacks_) != ASE_OK) {
            error = "ASIO driver refused the output buffers";
            return LazerAudioErrorDevice;
        }
        buffersCreated_ = true;
        for (int ch = 0; ch < channels_; ++ch) {
            cwASIOChannelInfo info{};
            info.channel = ch;
            if (api.getChannelInfo(driver_, &info) != ASE_OK || info.type != sampleType) {
                error = "ASIO driver changed its negotiated PCM format";
                return LazerAudioErrorUnsupported;
            }
            for (auto half : buffers_[ch].buffers) {
                if (!half) { error = "ASIO driver returned an empty channel buffer"; return LazerAudioErrorDevice; }
                std::memset(half, 0, period_ * layout_.bytes);
            }
        }
        if (api.getSampleRate(driver_, &rate) != ASE_OK || rate != rate_ || lost_.load()) {
            error = "ASIO sample clock did not lock to the source rate";
            return LazerAudioErrorUnsupported;
        }
        long inputLatency{}, latency{};
        if (api.getLatencies(driver_, &inputLatency, &latency) != ASE_OK || latency < 0 || latency > rate_ * 2LL) {
            error = "ASIO driver did not report a valid output latency";
            return LazerAudioErrorDevice;
        }
        retireSlots_.assign(std::max(2L, (latency + period_ - 1) / period_), 0);
        outputReady_ = api.outputReady(driver_) == ASE_OK;
        session.target = target;
        session.engineFormat = {rate_, channels_};
        session.exclusive = true;
        session.periodFrames = period_;
        session.bufferFrames = ring_.capacityFrames();
        session.formatSelection = source.bitsPerSample == layout_.bits ?
            LazerAudioFormatSelectionExclusiveSource : LazerAudioFormatSelectionExclusiveSameRateAlternate;
        session.description = "ASIO direct PCM, " + request.deviceId.substr(5) + ", " +
            std::to_string(rate_) + " Hz, " + std::to_string(layout_.bits) + " valid bits";
        opened_ = true;
        error.clear();
        return LazerAudioOk;
    }

    bool healthy(std::string &error) {
        const auto last = lastCallback_.load();
        if (opened_ && !lost_.load() &&
            (!last || GetTickCount64() - last <= std::max(2000L, 4000L * period_ / rate_))) return true;
        lost_.store(true);
        error = "ASIO clock stopped or driver requested reinitialization";
        return false;
    }

    void fill(long half) noexcept {
        if (!opened_ || half < 0 || half > 1) return;
        lastCallback_.store(GetTickCount64());
        const int frames = playing_.load() && !lost_.load() ? ring_.read(scratch_.data(), period_) : 0;
        for (int ch = 0; ch < channels_; ++ch) {
            auto *out = static_cast<uint8_t *>(buffers_[ch].buffers[half]);
            const int skip = layout_.rightAligned ? layout_.bytes - layout_.bits / 8 : 0;
            for (int i = 0; i < frames; ++i) {
                const auto *in = scratch_.data() + (i * channels_ + ch) * layout_.bytes;
                for (int b = 0; b < layout_.bytes; ++b) {
                    const int src = (layout_.bigEndian ? layout_.bytes - 1 - b : b) + skip;
                    *out++ = src < layout_.bytes ? in[src] : 0;
                }
            }
            std::memset(out, 0, (period_ - frames) * layout_.bytes);
        }
        retired_.fetch_add(retireSlots_[retireIndex_]);
        retireSlots_[retireIndex_] = frames;
        retireIndex_ = (retireIndex_ + 1) % retireSlots_.size();
        if (outputReady_) driver_->lpVtbl->outputReady(driver_);
        SetEvent(ready_);
    }
    static void onBuffer(long half, cwASIOBool) {
        if (auto *self = owner_.load()) self->fill(half);
    }
    static void onRate(double rate) {
        if (auto *self = owner_.load(); self && self->rate_ != rate) self->invalidate();
    }
    void invalidate() { lost_.store(true); SetEvent(ready_); }
    static long onMessage(long selector, long value, void *, double *) {
        const auto invalidates = [](long s) {
            return s == kAsioResetRequest || s == kAsioResyncRequest ||
                s == kAsioBufferSizeChange || s == kAsioLatenciesChanged;
        };
        if (selector == kAsioSelectorSupported) return invalidates(value) || value == kAsioEngineVersion;
        if (selector == kAsioEngineVersion) return 2;
        if (!invalidates(selector)) return 0;
        if (auto *self = owner_.load()) self->invalidate();
        return 1;
    }

    inline static std::atomic<AsioOutput *> owner_{nullptr}; // ASIO callbacks have no context parameter.
    inline static const cwASIOCallbacks callbacks_{onBuffer, onRate, onMessage, nullptr};
    AsioDriverLoader load_;
    DriverThread control_;
    cwASIODriver *driver_ = nullptr;
    HANDLE lease_ = nullptr;
    HANDLE ready_ = nullptr;
    std::array<cwASIOBufferInfo, 2> buffers_{};
    SampleLayout layout_{};
    long period_ = 0;
    int rate_ = 0, channels_ = 0;
    bool started_ = false, buffersCreated_ = false, outputReady_ = false;
    std::atomic<bool> opened_{false}, playing_{false}, lost_{false};
    std::atomic<ULONGLONG> lastCallback_{0};
    RingBuffer ring_;
    std::vector<uint8_t> scratch_;
    int64_t submitted_ = 0;
    std::atomic<int64_t> retired_{0};
    std::vector<int> retireSlots_;
    size_t retireIndex_ = 0;
};
} // namespace

std::unique_ptr<AudioOutput> createAsioOutput(AsioDriverLoader loader) {
    return std::make_unique<AsioOutput>(loader ? loader : loadRegisteredDriver);
}
} // namespace lazer::audio
