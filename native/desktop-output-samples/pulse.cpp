#include "output_samples.h"

#include <pulse/pulseaudio.h>
#include <unistd.h>

#include <chrono>
#include <memory>
#include <set>
#include <string>

namespace lazer {
namespace {
using namespace std::chrono_literals;

struct DisconnectContext {
    void operator()(pa_context* context) const {
        pa_context_disconnect(context);
        pa_context_unref(context);
    }
};

struct DisconnectStream {
    void operator()(pa_stream* stream) const {
        pa_stream_set_read_callback(stream, nullptr, nullptr);
        pa_stream_disconnect(stream);
        pa_stream_unref(stream);
    }
};

class InputMonitor {
public:
    InputMonitor(OutputSamples& samples, uint64_t generation, pa_context* context,
                 uint32_t input, uint32_t sink)
        : samples_(samples), generation_(generation), input_(input), sink_(sink) {
        const std::unique_ptr<pa_proplist, decltype(&pa_proplist_free)> properties{
            pa_proplist_new(), pa_proplist_free};
        if (!properties || pa_proplist_sets(properties.get(), "node.dont-fallback", "true") < 0) return;

        const pa_sample_spec format{PA_SAMPLE_FLOAT32NE, OutputSamples::rate, 1};
        stream_.reset(pa_stream_new_with_proplist(context, "Lazer playback analysis", &format,
                                                  nullptr, properties.get()));
        if (!stream_ || pa_stream_set_monitor_stream(stream_.get(), input) < 0) {
            stream_.reset();
            return;
        }

        // The server can queue past one analysis window when the worker is
        // descheduled. Keep the fragment small for prompt delivery at startup.
        const uint32_t unset = static_cast<uint32_t>(-1);
        const pa_buffer_attr buffer{OutputSamples::rate * sizeof(float), unset, unset, unset,
                                    OutputSamples::rate / 50 * sizeof(float)};
        const auto flags = static_cast<pa_stream_flags_t>(PA_STREAM_DONT_MOVE | PA_STREAM_ADJUST_LATENCY);
        pa_stream_set_read_callback(stream_.get(), onRead, this);
        // PulseAudio selects the associated monitor source when a specific
        // sink input is set. pipewire-pulse targets the playback node itself.
        if (pa_stream_connect_record(stream_.get(), nullptr, &buffer, flags) < 0) stream_.reset();
    }

    bool connecting() const {
        return stream_ && pa_stream_get_state(stream_.get()) == PA_STREAM_CREATING;
    }

    bool needsReplacement(uint32_t sink) const {
        return !stream_ || failed_ || sink != sink_ ||
            !(connecting() || pa_stream_get_state(stream_.get()) == PA_STREAM_READY);
    }

private:
    static void onRead(pa_stream* stream, size_t, void* userdata) {
        auto& monitor = *static_cast<InputMonitor*>(userdata);
        try {
            monitor.read(stream);
        } catch (...) {
            monitor.failed_ = true;
        }
    }

    void read(pa_stream* stream) {
        const auto* format = pa_stream_get_sample_spec(stream);
        if (!format || format->format != PA_SAMPLE_FLOAT32NE ||
            format->rate != OutputSamples::rate || format->channels != 1) {
            failed_ = true;
        }
        while (!failed_ && samples_.wantsCapture(generation_)) {
            const void* pcm = nullptr;
            size_t bytes = 0;
            if (pa_stream_peek(stream, &pcm, &bytes) < 0) {
                failed_ = true;
                return;
            }
            if (!bytes) return;
            if (pcm) {
                samples_.append(generation_, input_, static_cast<const float*>(pcm), bytes / sizeof(float));
            } else {
                // A hole in the server buffer makes the PCM discontinuous.
                samples_.remove(input_);
            }
            if (pa_stream_drop(stream) < 0) {
                failed_ = true;
                return;
            }
        }
    }

    OutputSamples& samples_;
    const uint64_t generation_;
    const uint32_t input_;
    const uint32_t sink_;
    std::unique_ptr<pa_stream, DisconnectStream> stream_;
    bool failed_ = false;
};

class PulseCapture {
public:
    PulseCapture(OutputSamples& samples, uint64_t generation)
        : samples_(samples), generation_(generation) {}

    void run() {
        if (!loop_) return;
        context_.reset(pa_context_new(pa_mainloop_get_api(loop_.get()), "Lazer playback analysis"));
        if (!context_ || pa_context_connect(context_.get(), nullptr, PA_CONTEXT_NOAUTOSPAWN, nullptr) < 0) return;

        const auto connectionDeadline = OutputSamples::Clock::now() + 3s;
        while (!failed_ && samples_.wantsCapture(generation_)) {
            const auto state = pa_context_get_state(context_.get());
            if (!PA_CONTEXT_IS_GOOD(state)) return;
            if (state == PA_CONTEXT_READY) {
                // The application PID is only meaningful to a local audio
                // server. Protocol v13 introduced the sink-input selector.
                if (pa_context_is_local(context_.get()) <= 0 ||
                    pa_context_get_server_protocol_version(context_.get()) < 13) return;
                discoverInputs();
            } else if (OutputSamples::Clock::now() >= connectionDeadline) {
                return;
            }
            constexpr int pollWaitMicros = 30'000;
            if (pa_mainloop_prepare(loop_.get(), pollWaitMicros) < 0 || pa_mainloop_poll(loop_.get()) < 0 ||
                pa_mainloop_dispatch(loop_.get()) < 0) return;
        }
    }

private:
    void discoverInputs() {
        const auto now = OutputSamples::Clock::now();
        if (scanning_ || now < nextScan_) return;
        nextScan_ = now + 250ms;
        clients_.clear();
        inputs_.clear();
        if (auto* request = pa_context_get_client_info_list(context_.get(), onClient, this)) {
            scanning_ = true;
            pa_operation_unref(request);
        } else {
            discoverStreams();
        }
    }

    void discoverStreams() {
        auto* request = pa_context_get_sink_input_info_list(context_.get(), onInput, this);
        scanning_ = request != nullptr;
        if (request) pa_operation_unref(request);
    }

    static void onClient(pa_context*, const pa_client_info* info, int end, void* userdata) {
        auto& capture = *static_cast<PulseCapture*>(userdata);
        try {
            if (end != 0) {
                capture.discoverStreams();
            } else if (info && info->proplist) {
                const auto* pid = pa_proplist_gets(info->proplist, PA_PROP_APPLICATION_PROCESS_ID);
                if (pid && capture.processId_ == pid) capture.clients_.insert(info->index);
            }
        } catch (...) {
            capture.failed_ = true;
        }
    }

    static void onInput(pa_context*, const pa_sink_input_info* info, int end, void* userdata) {
        auto& capture = *static_cast<PulseCapture*>(userdata);
        try {
            capture.inspectInput(info, end);
        } catch (...) {
            capture.failed_ = true;
        }
    }

    void inspectInput(const pa_sink_input_info* info, int end) {
        if (end == 0) {
            if (!info || info->corked) return;
            // Native PipeWire playback nodes can identify the process only on
            // the client object, separate from the individual playback stream.
            const auto* pid = info->proplist
                ? pa_proplist_gets(info->proplist, PA_PROP_APPLICATION_PROCESS_ID) : nullptr;
            const bool owned = pid ? processId_ == pid : clients_.count(info->client) != 0;
            if (owned) inputs_[info->index] = info->sink;
            return;
        }
        scanning_ = false;
        if (end < 0) {
            failed_ = true;
            return;
        }
        for (auto it = monitors_.begin(); it != monitors_.end();) {
            const auto input = inputs_.find(it->first);
            if (input != inputs_.end() && !it->second.needsReplacement(input->second)) {
                ++it;
                continue;
            }
            if (it->second.connecting()) {
                // libpulse cannot disconnect a stream before the server has
                // assigned its channel. Close this context to cancel it.
                failed_ = true;
                return;
            }
            samples_.remove(it->first);
            it = monitors_.erase(it);
        }
        for (const auto& [input, sink] : inputs_) {
            monitors_.try_emplace(input, samples_, generation_, context_.get(), input, sink);
        }
    }

    OutputSamples& samples_;
    const uint64_t generation_;
    const std::string processId_ = std::to_string(getpid());
    std::unique_ptr<pa_mainloop, decltype(&pa_mainloop_free)> loop_{pa_mainloop_new(), pa_mainloop_free};
    std::unique_ptr<pa_context, DisconnectContext> context_;
    std::set<uint32_t> clients_;
    std::map<uint32_t, uint32_t> inputs_;
    std::map<uint32_t, InputMonitor> monitors_;
    OutputSamples::Clock::time_point nextScan_{};
    bool scanning_ = false;
    bool failed_ = false;
};

} // namespace

bool supportsOutputCapture() {
    return true;
}

void captureOutput(OutputSamples& samples, uint64_t generation) {
    PulseCapture(samples, generation).run();
}

} // namespace lazer
