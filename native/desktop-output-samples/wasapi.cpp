#define NOMINMAX
#include <windows.h>
#include <audioclient.h>
#include <audioclientactivationparams.h>
#include <mmdeviceapi.h>
#include <wrl.h>

#include "output_samples.h"

#include <algorithm>
#include <cstring>

namespace lazer {
namespace {

using Microsoft::WRL::ComPtr;
using Microsoft::WRL::Make;
using namespace std::chrono_literals;

struct Event {
    HANDLE value = CreateEventW(nullptr, FALSE, FALSE, nullptr);
    ~Event() { if (value) CloseHandle(value); }
};

// The asynchronous operation can outlive our wait on stop/reset. It retains
// this agile handler and the parameters and event that the handler owns.
class Activation final : public Microsoft::WRL::RuntimeClass<
    Microsoft::WRL::RuntimeClassFlags<Microsoft::WRL::ClassicCom>,
    IActivateAudioInterfaceCompletionHandler, Microsoft::WRL::FtmBase> {
public:
    Event completed;
    AUDIOCLIENT_ACTIVATION_PARAMS params{};
    PROPVARIANT activation{};

    HRESULT activate(IActivateAudioInterfaceAsyncOperation** operation) {
        params.ActivationType = AUDIOCLIENT_ACTIVATION_TYPE_PROCESS_LOOPBACK;
        params.ProcessLoopbackParams.TargetProcessId = GetCurrentProcessId();
        params.ProcessLoopbackParams.ProcessLoopbackMode = PROCESS_LOOPBACK_MODE_INCLUDE_TARGET_PROCESS_TREE;
        activation.vt = VT_BLOB;
        activation.blob.cbSize = sizeof(params);
        activation.blob.pBlobData = reinterpret_cast<BYTE*>(&params);
        return ActivateAudioInterfaceAsync(VIRTUAL_AUDIO_DEVICE_PROCESS_LOOPBACK,
            __uuidof(IAudioClient), &activation, this, operation);
    }

    STDMETHOD(ActivateCompleted)(IActivateAudioInterfaceAsyncOperation*) override {
        SetEvent(completed.value);
        return S_OK;
    }
};

void capture(OutputSamples& samples, uint64_t generation) {
    auto callback = Make<Activation>();
    ComPtr<IActivateAudioInterfaceAsyncOperation> operation;
    if (!callback || !callback->completed.value || FAILED(callback->activate(&operation))) return;
    const auto activationDeadline = OutputSamples::Clock::now() + 3s;
    for (;;) {
        if (!samples.wantsCapture(generation) || OutputSamples::Clock::now() >= activationDeadline) return;
        const auto status = WaitForSingleObject(callback->completed.value, 30);
        if (status == WAIT_OBJECT_0) break;
        if (status != WAIT_TIMEOUT) return;
    }
    HRESULT result = E_FAIL;
    ComPtr<IUnknown> activated;
    ComPtr<IAudioClient> client;
    if (FAILED(operation->GetActivateResult(&result, &activated)) || FAILED(result) ||
        !activated || FAILED(activated.As(&client))) return;

    WAVEFORMATEX format{};
    format.wFormatTag = WAVE_FORMAT_PCM;
    format.nChannels = 2;
    format.nSamplesPerSec = OutputSamples::rate;
    format.wBitsPerSample = 16;
    format.nBlockAlign = format.nChannels * sizeof(int16_t);
    format.nAvgBytesPerSec = format.nSamplesPerSec * format.nBlockAlign;
    Event packet;
    ComPtr<IAudioCaptureClient> captureClient;
    if (!packet.value || !samples.wantsCapture(generation) ||
        FAILED(client->Initialize(AUDCLNT_SHAREMODE_SHARED,
            AUDCLNT_STREAMFLAGS_LOOPBACK | AUDCLNT_STREAMFLAGS_EVENTCALLBACK |
                AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM,
            0, 0, &format, nullptr)) || FAILED(client->SetEventHandle(packet.value)) ||
        FAILED(client->GetService(IID_PPV_ARGS(&captureClient))) || FAILED(client->Start())) return;

    struct StopClient {
        IAudioClient* client;
        ~StopClient() { client->Stop(); }
    } stopClient{client.Get()};

    std::array<float, OutputSamples::capacity> mono;
    while (samples.wantsCapture(generation)) {
        const auto status = WaitForSingleObject(packet.value, 30);
        if (status != WAIT_OBJECT_0 && status != WAIT_TIMEOUT) return;

        // Also probe when the event times out, so device errors with no further
        // callbacks can break the capture and allow the worker to reconnect.
        while (samples.wantsCapture(generation)) {
            UINT32 frames = 0;
            if (FAILED(captureClient->GetNextPacketSize(&frames))) return;
            if (!frames) break;

            BYTE* bytes = nullptr;
            DWORD flags = 0;
            result = captureClient->GetBuffer(&bytes, &frames, &flags, nullptr, nullptr);
            if (FAILED(result)) return;
            if (result == AUDCLNT_S_BUFFER_EMPTY) break;
            const size_t count = std::min<size_t>(frames, mono.size());
            const bool silent = (flags & AUDCLNT_BUFFERFLAGS_SILENT) != 0;
            if (!silent && bytes) {
                const auto* stereo = reinterpret_cast<const int16_t*>(bytes) + 2 * (frames - count);
                for (size_t i = 0; i < count; ++i) {
                    mono[i] = (stereo[2 * i] + stereo[2 * i + 1]) / 65536.0f;
                }
            }
            if (FAILED(captureClient->ReleaseBuffer(frames))) return;
            if (flags & AUDCLNT_BUFFERFLAGS_DATA_DISCONTINUITY) samples.remove(0);
            if (silent || bytes) samples.append(generation, 0, silent ? nullptr : mono.data(), count);
        }
    }
}

} // namespace

bool supportsOutputCapture() {
    // The process-loopback device was added in build 20348. RtlGetVersion
    // reports the running build independently of the caller's app manifest.
    using GetVersion = LONG(WINAPI*)(OSVERSIONINFOW*);
    static const bool supported = [] {
        const auto symbol = GetProcAddress(GetModuleHandleW(L"ntdll.dll"), "RtlGetVersion");
        if (!symbol) return false;
        GetVersion getVersion;
        static_assert(sizeof(getVersion) == sizeof(symbol));
        std::memcpy(&getVersion, &symbol, sizeof(symbol));
        OSVERSIONINFOW version{};
        version.dwOSVersionInfoSize = sizeof(version);
        return getVersion(&version) == 0 && version.dwBuildNumber >= 20348;
    }();
    return supported;
}

void captureOutput(OutputSamples& samples, uint64_t generation) {
    if (FAILED(CoInitializeEx(nullptr, COINIT_MULTITHREADED))) return;
    struct ComApartment {
        ~ComApartment() { CoUninitialize(); }
    } apartment;
    capture(samples, generation);
}

} // namespace lazer
