// Drive the production backend through the same callback ABI as an installed
// driver. Capture the two hardware buffer halves before they are recycled.
#include "output_asio.h"
#include "cwASIO.h"
#include <windows.h>
#include <array>
#include <iostream>
#include <stdexcept>
#include <vector>

using namespace lazer::audio;
namespace {
void check(bool value, const char *message) {
    if (!value) throw std::runtime_error(message);
}
constexpr long period = 4;
struct Fake {
    cwASIODriver driver{};
    cwASIODriverVtbl api{};
    const cwASIOCallbacks *callbacks = nullptr;
    std::array<std::array<std::array<uint8_t, period * 4>, 2>, 2> banks{};
    long type = ASIOSTInt32LSB24;
    double clock = 48000;
    bool ignoreClock = false, refuseBuffers = false;
    DWORD apartment = 0;
    int loaded = 0, released = 0, disposed = 0;
    bool wrongThread = false;
} fake;

cwASIODriver *load(const std::string &, void *&) {
    auto &api = fake.api;
    fake.driver.lpVtbl = &api;
    fake.apartment = GetCurrentThreadId();
    ++fake.loaded;
    api.release = [](cwASIODriver *) -> unsigned long {
        ++fake.released;
        fake.wrongThread |= GetCurrentThreadId() != fake.apartment;
        return 0;
    };
    api.init = [](cwASIODriver *, void *) -> long { return ASIOTrue; };
    api.getChannels = [](cwASIODriver *, long *in, long *out) -> long {
        *in = 0; *out = 2; return ASE_OK;
    };
    api.getSampleRate = [](cwASIODriver *, double *rate) -> long { *rate = fake.clock; return ASE_OK; };
    api.canSampleRate = [](cwASIODriver *, double) -> long { return ASE_OK; };
    api.setSampleRate = [](cwASIODriver *, double rate) -> long {
        if (!fake.ignoreClock) fake.clock = rate;
        return ASE_OK;
    };
    api.getChannelInfo = [](cwASIODriver *, cwASIOChannelInfo *info) -> long {
        info->type = fake.type; return ASE_OK;
    };
    api.getBufferSize = [](cwASIODriver *, long *min, long *max, long *preferred, long *step) -> long {
        *min = *max = *preferred = period; *step = 0; return ASE_OK;
    };
    api.getLatencies = [](cwASIODriver *, long *in, long *out) -> long {
        *in = 0; *out = period * 2; return ASE_OK;
    };
    api.createBuffers = [](cwASIODriver *, cwASIOBufferInfo *info, long channels, long frames,
                           const cwASIOCallbacks *callbacks) -> long {
        if (fake.refuseBuffers || frames != period) return ASE_InvalidMode;
        for (long ch = 0; ch < channels; ++ch) {
            if (info[ch].isInput || info[ch].channelNum != ch) return ASE_InvalidParameter;
            for (int half = 0; half < 2; ++half) info[ch].buffers[half] = fake.banks[ch][half].data();
        }
        fake.callbacks = callbacks;
        return ASE_OK;
    };
    api.disposeBuffers = [](cwASIODriver *) -> long { ++fake.disposed; fake.callbacks = nullptr; return ASE_OK; };
    api.start = api.stop = [](cwASIODriver *) -> long {
        fake.wrongThread |= GetCurrentThreadId() != fake.apartment;
        return ASE_OK;
    };
    api.outputReady = [](cwASIODriver *) -> long { return ASE_OK; };
    return &fake.driver;
}

void checkStream() {
    StreamDescription source{};
    source.sampleRate = 44100;
    source.channels = 2;
    source.bitsPerSample = 24;
    source.canonicalChannelLayout = source.decoderFormatMatchesStream = source.integerPcm = source.lossless = true;
    AudioOutputRequest request;
    request.deviceId = "asio:test";
    request.bitPerfect = request.exclusive = true;
    std::string error;
    AudioOutputSession facts;
    auto output = createAsioOutput(load);
    auto competitor = createAsioOutput(load);
    for (const long type : {ASIOSTInt24LSB, ASIOSTInt32LSB24, ASIOSTInt32MSB, ASIOSTInt32LSB}) {
        fake.type = type;
        check(output->open(request, source, facts, error, nullptr) == LazerAudioOk, "driver open failed");
        check(fake.clock == source.sampleRate && facts.exclusive && facts.target.preservesIntegerPcm(source),
            "session advertised an incorrect format");
        AudioOutputSession unused;
        check(competitor->open(request, source, unused, error, nullptr) == LazerAudioErrorDevice,
            "a second host stole the active callback");
        const int width = facts.target.containerBitsPerSample / 8;
        std::vector<uint8_t> interleaved;
        std::array<std::vector<uint8_t>, 2> expected;
        for (int frame = 0; frame < period; ++frame) {
            for (int ch = 0; ch < 2; ++ch) {
                const auto lo = static_cast<uint8_t>(0x81 + frame + ch * 7);
                const auto hi = static_cast<uint8_t>(ch == 0 ? 0x80 : 0x7f);
                if (width == 4) interleaved.push_back(0);
                interleaved.insert(interleaved.end(), {lo, 0xfe, hi});
                if (type == ASIOSTInt32MSB) expected[ch].insert(expected[ch].end(), {hi, 0xfe, lo, 0});
                else {
                    if (type == ASIOSTInt32LSB) expected[ch].push_back(0);
                    expected[ch].insert(expected[ch].end(), {lo, 0xfe, hi});
                    if (type == ASIOSTInt32LSB24) expected[ch].push_back(0);
                }
            }
        }
        check(output->write(interleaved.data(), period, error) == period, "queue rejected PCM");
        check(output->start(error) == LazerAudioOk && output->stop(error) == LazerAudioOk, "start/pause failed");
        fake.callbacks->bufferSwitch(0, 1);
        check(output->queuedFrames(error) == period, "pause dropped PCM");
        check(output->start(error) == LazerAudioOk, "resume failed");
        fake.callbacks->bufferSwitch(1, 1);
        for (int ch = 0; ch < 2; ++ch) {
            check(std::equal(expected[ch].begin(), expected[ch].end(), fake.banks[ch][1].begin()),
                "ASIO changed a sample or swapped channels");
        }
        check(output->drain(error) == OutputDrainResult::Pending, "stream drained before hardware latency");
        fake.callbacks->bufferSwitch(0, 1);
        fake.callbacks->bufferSwitch(1, 1);
        check(output->drain(error) == OutputDrainResult::Drained, "stream did not drain");
        check(output->write(interleaved.data(), period, error) == period &&
            output->reset(error) == LazerAudioOk && output->queuedFrames(error) == 0, "reset retained PCM");
        fake.callbacks->sampleRateDidChange(96000);
        check(output->start(error) == LazerAudioErrorDevice && output->write(interleaved.data(), 1, error) < 0,
            "clock loss kept accepting PCM");
        output->close();
        check(fake.released == fake.loaded && !fake.callbacks && !fake.wrongThread,
            "driver cleanup or COM thread ownership failed");
    }
    fake.clock = 48000;
    fake.ignoreClock = true;
    check(output->open(request, source, facts, error, nullptr) == LazerAudioErrorUnsupported && !output->isOpen(),
        "accepted a driver which retained the wrong rate");
    fake.ignoreClock = false;
    fake.type = ASIOSTFloat32LSB;
    check(output->open(request, source, facts, error, nullptr) == LazerAudioErrorUnsupported, "accepted float output");
    fake.type = ASIOSTInt16LSB;
    check(output->open(request, source, facts, error, nullptr) == LazerAudioErrorUnsupported, "truncated 24-bit PCM");
    fake.type = ASIOSTInt32LSB;
    fake.refuseBuffers = true;
    check(output->open(request, source, facts, error, nullptr) == LazerAudioErrorDevice, "ignored a busy device");
    check(fake.released == fake.loaded && !fake.callbacks, "failed open retained driver ownership");
}
}
int main() {
    try { checkStream(); }
    catch (const std::exception &error) { std::cerr << error.what() << '\n'; return 1; }
    std::cout << "PASS: ASIO sample bytes, callbacks, clock readback, pause, drain, reset and exclusive ownership\n";
}
