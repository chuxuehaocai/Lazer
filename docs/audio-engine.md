# Native audio engine

## ASIO and USB bit-perfect PCM

In HiFi settings, select **ASIO · driver name** on Windows or the connected
**USB DAC** on Android. Grant USB permission on Android and enable **Bit-perfect**
before opening the track. Use 100% software volume and turn off AutoMix and
ReplayGain. The output path panel shows the format negotiated for that track.

The strict path accepts mono or stereo lossless integer PCM at 16, 24 or 32 bits.
A wider integer endpoint can carry every source bit by adding zero low bits.
The source rate and channel count must match. An incompatible source, clock or
occupied device produces a playback error.

On Windows the host uses the first one or two ASIO output channels, reads back
the driver clock, and feeds the driver's planar buffers. Lazer reserves the
registered driver across its own instances. The driver's multi-client policy
determines whether other software can also access the hardware. On Android,
Lazer claims the UAC2 control and streaming interfaces. Digital loopback or a
DAC bit test is needed to verify a particular physical output.

The first play command now reaches the transport worker before any successor
probe. Native queue preparation can block on network bytes, so starting that
probe during the current track's startup buffer wait could hold its play
command behind an unrelated request. Successor preparation now follows a
successful play, and an existing prepared successor is reused on resume.
Platform queues whose play future lasts until completion retain eager prefetch.

New native readers receive the cache's current download state when they attach,
including completion or cancellation that happened before their callbacks were
installed. Startup buffer estimation refreshes the native clock directly and
reports an unknown HTTP length or duration as unknown rather than as an empty
buffer. Such a stream starts through the engine's own buffering path on the
first request; measurable streams retain the configured startup lead.

Regression checks are in `test/startup_buffer_test.dart`,
`test/gapless_queue_test.dart` and `test/audio/audio_stream_cache_test.dart`.

The playback path inherited from the `master` branch: FFmpeg decodes, the
platform backend (WASAPI / ALSA / CoreAudio HAL) outputs, and one C++ engine owns
the clock, the gapless queue, DSD/DoP and the EQ/limiter chain. On `nextgen` it
runs behind the same `AudioEngine` interface the Flutter app already used, so
everything above the engine — queue, lyrics, media session, seek rail — is
unchanged.

`just_audio`/media_kit is still the fallback. The native engine is used only when
its shared library is next to the app and reports the ABI version this build
expects; otherwise the app uses the platform engine. The launch decision
(`AudioEnginePathDecision`) remains in diagnostics through
`FailureReportingAudioEngine.pendingFailure`; settings report the active engine
and capabilities. The player transport has no standing path banner. This keeps
Android, iOS, and desktop builds without a DSD-capable FFmpeg working.

On this fallback, an MPV error mentioning `127.0.0.1:<port>/videoplayback`
can refer to `just_audio`'s local HTTP header relay, not to a plugin server.
The relay uses the app's proxy setting and the provider's per-source headers;
the decoder sets the byte range when seeking. During automatic queue resume,
expiring HTTP links are checked with a one-byte GET. An upstream 401, 403, 404
or 410 triggers one new resolve. If the provider returns the same rejected
request, or its replacement is also rejected, the track stays paused at the
saved position. A playback error dialog shows the track, the reason and the
HTTP status when known. Retry reopens the track at its saved position; Close
leaves it paused. A successful automatic recovery does not interrupt the UI.
The status is also recorded in `[playback] auto_resume_source_rejected`.
Manual Play and local files do not need this probe.

```
AppState ──► AudioEngine ──► NativeAudioEngine ──► LazerAudioWorker (isolate)
                │                   │                      │
                │                   ├── AudioStreamCache ──┤ blocking C ABI calls
                │                   │   (HTTP → cache file)│
                │                   └── events ◄───────────┴── lazer-audio(.dll/.so/.dylib)
                └──► just_audio (fallback)                        ▲
                                                                  │
                                              lazer-audio-bridge ─┘ (growing-file reader)
```

The engine's own design history — format policy, what each platform backend does
and does not prove, the offline probe suite — is still documented on the `master`
branch in `docs/HIFI_PLAYER_DEVELOPMENT.md` and `docs/HIFI_PLAYER_HANDOFF.md`; this
file only covers what the Flutter port adds and what it does not yet do.

## Local changes to the vendored engine

`native/lazer-audio/` is the master branch's tree, with one deliberate addition:
the **crossfeed** stage, ported from the Twilight Echo engine (Apache-2.0, see
`THIRD-PARTY-NOTICES.md`). It is an interleaved float stage between the EQ and the
limiter, so the limiter still protects the summed signal, and it is exercised by
`lazer-audio-crossfeed-probe` (CTest `lazer-audio-crossfeed`).

That change appends fields to `LazerAudioDspConfig` and bumps
`LAZER_AUDIO_ABI_VERSION` to **24** — the header's own rule for additive changes. The
Dart mirror, the layout expectations and the worker message were updated together, so
`dart tool/native_abi_check.dart` fails loudly if they ever drift.

A second deliberate change, for the bit-perfect work, appends to
`LazerAudioStreamInfo` (`output_dsp_active`, `output_format_matches_source`) and to
`LazerAudioSnapshot` (`ring_fill_frames`, `ring_capacity_frames`) and bumps the ABI to
**25**; the output-ring rework adds `ring_low_watermark_frames` /
`ring_high_watermark_frames` and takes it to **26**. The reason is that `bit_perfect_active` alone is a claim nobody can check: the
engine now publishes the three facts it derives that flag from — whether the session is
exclusive, whether the float DSP/volume chain is on the signal path, and whether the
output runs the source's own rate/channels/depth — and `lib/audio/native/output_path_state.dart`
derives the verdict from them, so a stale flag cannot light the indicator in the UI.
The explicit DSP order took the contract to **27**, the DSD bit-perfect definition
to **28**, and caller-supplied convolution to **29**. This iOS transport work takes
it to **30** because the format-selection enum gained iOS USB PCM and DoP values.
Those native values remain in the ABI for the dormant implementation, but the iOS
product layer does not expose or select them. The two implementations that both
called themselves ABI 29 also differed in semantics, so the version bump prevents
the loader from accepting the wrong native library.

Everything else in the tree is the master branch's, including its probes.

## Layout

| Path | What it is |
| --- | --- |
| `native/lazer-audio/` | The engine from `master` plus the changes above: `include/lazer_audio_api.h` (**ABI v31**), FFmpeg decode, WASAPI/ALSA/CoreAudio output, DSD/DoP, DSP chain, offline probes. |
| `native/lazer-audio-bridge/` | Growing-file reader over a cache file, plus the ABI layout probe. |
| `native/CMakeLists.txt` | Builds both for the host when an FFmpeg prefix is available. |
| `lib/audio/native/lazer_audio_abi.dart` | Dart mirror of the C ABI (structs, enums, constants). |
| `lib/audio/native/lazer_audio_library.dart` | Library resolution, ABI check, typed function pointers. |
| `lib/audio/native/lazer_audio_worker.dart` | Isolate that owns the blocking engine calls. |
| `lib/audio/native/lazer_audio_reader.dart` | Dart handle for one bridge reader. |
| `lib/audio/native/audio_stream_cache.dart` | HTTP → growing cache file download. |
| `lib/audio/native/lazer_audio_engine.dart` | `AudioEngine` / `QueueAudioEngine` / `BufferedAudioEngine` / `FailureReportingAudioEngine`. |
| `lib/audio/engine_factory.dart` | Picks the native engine or `just_audio` for this launch. |
| `lib/audio/native/lazer_audio_devices.dart` | Output-device catalogs (Windows endpoints vs. UTF-8 Linux/macOS), the exclusive PCM format probe and endpoint volume. |
| `lib/state/hifi_settings.dart` | The HiFi settings model: band layout, presets, DSD mode/rate policy, normalisation modes, crossfeed and their encodings. |
| `lib/audio/hifi_controller.dart` | Applies those settings to the engine and reports what it negotiated. |
| `lib/widgets/hifi_settings_section.dart` | The 高保真播放 / 均衡器 / 信号路径 groups on the Settings page. |

## Three things the port had to solve

**Blocking calls can't run on the UI isolate.** `lazer_audio_open_reader` reads —
and waits for — the source; `queue_reader` decodes a successor; `stop`,
`clear_queued_reader` and `destroy` join engine threads. The master branch ran
those on `Dispatchers.IO`. Here they run in `LazerAudioWorker`, a dedicated
isolate, which also serialises them: one isolate, one event loop, so a device
change can never overtake the open it was meant for. Calls that do not block
(`snapshot`, `stream_info`, `last_error`) are made from the UI isolate so
`AudioEngine.position` stays synchronous.

**Dart cannot service a blocking native callback.** The engine pulls bytes
through `LazerAudioReader` callbacks on its own decode thread and expects a
synchronous return value (`> 0` bytes, `0` = not yet, `-1` = EOF, `-2` = error).
`dart:ffi` offers only `NativeCallable.isolateLocal` (illegal from a foreign
thread) or `NativeCallable.listener` (asynchronous, no return value). So the byte
source lives in `native/lazer-audio-bridge`: it opens the cache file, blocks on a
condition variable until the download appends, and exposes the five callbacks as
plain C function pointers that Dart writes into the reader struct. Dart keeps the
lifecycle (`create`, `notify`, `finish`, `destroy`) and never enters the read
path.

**Reader lifetime is a real hazard.** The engine may keep reading a reader until
it stops or replaces the source, so a reader is freed only after a *serialised*
worker call that guarantees the engine dropped it — a later
`clear_queued_reader`, a finished `open`, or `stop`/`destroy`. Freeing on the Dart
side alone would let the decoder read freed memory.

Network playback follows the master design: the app downloads into a cache file
while the engine reads it, so a read for a range that has not landed yet waits
for the download instead of looking like a short file. Local files are opened
directly with `lazer_audio_open_file_utf8`.

### Streaming failure handling

A growing cache file makes "how much is buffered" and "is the download alive"
two different questions, and the app answers them separately:

| Question | Source | Used for |
| --- | --- | --- |
| Buffered fraction | `AudioStreamEntry.progress` (`Content-Length` / `Content-Range`) | Startup wait, seek rail, seek limit |
| Downloaded bytes | `AudioStreamEntry.downloadedBytes` | Startup wait when the fraction is unmeasurable |
| Download failed | `AudioStreamEntry.failure` | Recovery instead of a dead player |
| No byte for 25 s | `AudioStreamEntry.stalledFor` | Recovery of a parked decoder |

Seeking a streaming source is bounded by what the download has landed: the
engine answers `canSeekTo` from the buffered fraction and refuses a position past
it (`SeekRangeReportingAudioEngine`), so the rail stops at the cached part instead
of asking the decoder for a position it cannot serve yet. Resuming after a device
reopen or a recovered download waits for the buffer to cover the position
(`AppState._seekWhenReachable`) rather than seeking into undownloaded bytes, and
nothing fetches a byte range on demand: the download is the only source of bytes,
which is why the cache is a single growing prefix whose length is announced to the
reader as soon as the response reports it (a demuxer needs it to turn a seek into
a byte offset at all).

A CDN that never announces a length (chunked transfer, an HTTP/2 front end)
reports `progress == null`, not zero: the bytes are real but the fraction is
unknown. Starting playback on zero bytes hands the decoder an empty file that
parks in `read` until the bridge's own 45 s stall deadline, which is why the
startup path waits for `AppState.startupBytes` whenever the fraction cannot be
measured. `NativeAudioEngine` exposes all four facts through
`StreamingBufferHealthAudioEngine`.

The decode thread cannot be interrupted from Dart, so recovery goes through the
engine: `NativeAudioEngine.restartStream()` runs `stop()` on the worker isolate
(which closes the reader and releases the parked read) and then reopens the same
URL with `AudioStreamCache.open(force: true)`, which resumes the HTTP range from
the bytes already on disk. `AppState` drives that from two places — the
`failures` stream (`_recoverFailedStream`) and its own no-progress watchdog
(`_checkStreamStall`) — reloading the source at the position the listener was at,
up to `AppState.maxStreamRetries` times per track before reporting the failure.

## Building

The engine needs a **DSD-capable** FFmpeg (`AV_SAMPLE_FMT_DSD`, `AVChannelLayout`,
`swr_alloc_set_opts2`). Distro packages usually are not; build one with
`native/lazer-audio/tools/build_dsd_ffmpeg.sh`. A prebuilt Windows bundle such as
`ffmpeg-master-latest-win64-gpl-shared` has the APIs and the MSVC import libraries;
unpack it anywhere and point `LAZER_FFMPEG_ROOT` at it.

On Windows the engine must be built with **MSVC**. Its WASAPI backend links GUID
symbols (`KSDATAFORMAT_SUBTYPE_PCM`, `PKEY_Device_FriendlyName`) that MinGW only
declares, so a MinGW link fails with undefined references;
`tool/build_native_audio.dart` therefore selects the Visual Studio generator when it
can find one.

Windows and Linux are wired into the Flutter build:

```bash
LAZER_FFMPEG_ROOT=/path/to/ffmpeg flutter build windows --release
LAZER_FFMPEG_ROOT=/path/to/ffmpeg flutter build linux --release
```

`windows/CMakeLists.txt` and `linux/CMakeLists.txt` add `native/` and install
`lazer-audio`, `lazer-audio-bridge` and (on Windows) FFmpeg's DLLs next to the
executable. Without `LAZER_FFMPEG_ROOT` (or `third_party/ffmpeg`) the engine is
skipped with a status message and the app builds against `just_audio`.

Windows `flutter run` automatically compiles the native targets when the SDK is
available. Debug/Profile builds also update the root `lazer-audio.dll` and keep
the bridge/FFmpeg DLLs in `build/native-audio`. Cached SDKs at
`build/native-ffmpeg/windows-x64` or `build/windows-ffmpeg-local` are discovered
automatically. The FFmpeg SDK remains a build prerequisite on a fresh checkout.

For a standalone Windows build with a root DLL, use
`dart run tool/build_native_audio.dart --project-root`. The generated root DLL
is local only; do not stage it or add a `.gitignore` entry.

For macOS (whose Xcode build has no CMake step), or a standalone host build,
stage the libraries into `build/native-audio/`:

```bash
dart run tool/build_native_audio.dart --ffmpeg-root /path/to/ffmpeg
```

`LAZER_AUDIO_LIBRARY` and `LAZER_AUDIO_BRIDGE_LIBRARY` override the resolved paths
for one process. Non-release development checkouts prefer root/staged libraries.
Installed release builds use the executable's directory (or its Linux `lib/`
child) and fall back to the system engine when unavailable. Imported engines
and an explicit system-engine preference remain authoritative.

## Verification

### Engine regression suite

With `-DLAZER_AUDIO_NATIVE_PROBES=ON` the engine's own offline probes are built and
registered with CTest. They drive fake platform-output backends, so no audio device is
needed, and they cover PCM matrix byte-exactness across the advertised rate/depth grid,
gapless A→B seams, DoP carrier framing, Native DSD packing, CUE segments, ReplayGain
transitions, the DSP/limiter chain, the platform format policies, and the bit-perfect
claim itself (`lazer-audio-engine-bit-perfect`: the captured output bytes must equal the
source PCM exactly, and the claim must go away — with `dsp_active` /
`format_matches_source` saying why — when the DSP is in the path or the endpoint runs a
different format), and the output ring (`lazer-audio-ring-stress`: 40 s through a paced
endpoint must report zero padded frames, and an injected 800 ms decoder stall must produce
a bounded, recovered-from underrun count). The `windows` CI job runs this suite on every
build:

```bash
cmake -S native -B build/native-probes -DLAZER_FFMPEG_ROOT=/path/to/ffmpeg -DLAZER_AUDIO_NATIVE_PROBES=ON
cmake --build build/native-probes --config Release
ctest --test-dir build/native-probes -C Release --output-on-failure
```

### Checks that need no engine binary

```bash
dart tool/native_abi_check.dart     # Dart struct mirror vs. the C compiler
dart tool/native_cache_check.dart   # HTTP → cache → resume/fail/evict
dart tool/native_engine_check.dart  # worker messages + format summaries
dart tool/native_hifi_check.dart    # settings encodings, presets, engine mapping
flutter test test/audio/            # the same, under flutter test
```

### Live check on a machine with the engine and an output device

```bash
dart run tool/build_native_audio.dart --ffmpeg-root /path/to/ffmpeg
dart tool/native_bridge_check.dart   # the reader bridge against the real library
dart tool/native_engine_smoke.dart   # real playback, seek, gapless, exclusive
```

`native_engine_smoke.dart` walks the device catalog, plays a generated tone, samples the
clock, seeks, crosses a gapless boundary, applies the EQ through the settings layer, and
— if the endpoint allows it — opens an exclusive bit-perfect session and checks that the
engine reports the source format unchanged. It reads a WAV/FLAC under
`build/native-audio/testdata` (or `--file`), which FFmpeg can generate:

```bash
ffmpeg -f lavfi -i "sine=frequency=440:sample_rate=44100:duration=3" -ac 2 -c:a pcm_s16le build/native-audio/testdata/tone441.wav
```

* **ABI layout.** `native/lazer-audio-bridge/tools/abi_layout_probe.cpp` prints
  `sizeof`/`offsetof` for every struct the Dart side builds or reads; the Dart
  side asserts the same numbers. A wrong offset is silent corruption (the engine
  copies structs byte-for-byte), so this is the check that keeps the mirror
  honest. Rerun the probe after any header change.
* **Reader bridge.** The check drives the real `lazer-audio-bridge` library: a
  read blocks until bytes are appended, `seek` waits for an undownloaded offset,
  the announced length is reported while the file grows, `finish` yields a clean
  EOF, a failed download becomes a terminal error, and `cancel` wakes a blocked
  read.
* **Streaming cache.** Whole download, range resume after an interrupted
  download, a server that ignores `Range` (truncate, no duplication), a failed
  download reported as failure, and bounded eviction.
* **Crossfeed.** `lazer-audio-crossfeed-probe` measures cross-channel leakage, its delay,
  the strength scaling, bit-transparency when off, the mono bypass, that the named
  algorithms differ from the custom default, and that the limiter still catches the
  summed signal.
* **Settings layer.** The master branch's equaliser encoding still parses (including
  its Kotlin enum names — that check found a real incompatibility, now fixed), a
  malformed value falls back to a flat curve, every preset round-trips, and
  bit-perfect sends no bands at all.
* **Live engine on this machine** (Windows, Realtek USB endpoint): the endpoint
  catalog, the endpoint master-volume read/write round-trip, the exclusive PCM format
  probe, shared-mode playback at the endpoint's own mix format, seeking, `pause`/`stop`
  states, the reader bridge feeding a live FLAC decode, a gapless `TrackChanged` →
  `Ended` crossing, EQ/limiter telemetry that moves with the preamp, and an exclusive
  bit-perfect session for a `44100 Hz/16-bit` source that reported
  `44100 Hz/16-bit`, `exclusive`, `selection = ExclusiveSource`. A shared-only
  endpoint refuses the same request instead of silently converting.

Status of this port:

| Item | State |
| --- | --- |
| Engine sources, ABI and probes | Ported unmodified from `master`. |
| ABI mirror in Dart | Verified against the C compiler (14 structs). |
| Reader bridge | Built and exercised end to end. |
| Streaming cache | Exercised end to end. |
| `AudioEngine` transport, gapless queue, buffered position, failure reporting | Implemented and verified live. |
| Windows bundle integration | Built with MSVC against a DSD-capable FFmpeg; **CTest 19/19** under both the Ninja and Visual Studio generators, and the suite runs in CI on every Windows build. |
| Linux bundle integration | Written; not built or run here. |
| macOS bundle integration | Manual staging only; not run. |
| Real playback through WASAPI | **Verified on one Windows host**: shared and exclusive, seek, pause/stop, gapless crossing, reader-bridge streaming, EQ. |
| DSD/DoP/Native DSD | Bound and reachable from the settings page; **no DSD source and no DoP-capable DAC were available**, so none of it is device-verified. |
| Exclusive mode + bit-perfect | Verified: the session reported the source format unchanged; a shared-only endpoint is rejected rather than downgraded. |
| EQ/limiter | Verified end to end (telemetry moves with the preamp) and reachable from the settings page. |
| Crossfeed (ported from Twilight Echo) | Verified by its own CTest probe and live through the settings layer (a Bauer preset reaches the engine and playback still runs). |
| DSD `auto` policy | Implemented in this layer as a Native → DoP → PCM retry chain, since the engine accepts one explicit policy per open. Not device-verified: no DSD source or DoP DAC was available. |
| Normalisation modes | `off`/`track`/`album` map onto the engine's per-source ReplayGain; `loudnorm` needs an EBU R128 measurement stage the engine does not have, so it is offered and reported as unavailable. |
| Settings page (device, exclusive, bit-perfect, DSD, buffer, EQ + presets, live format) | Written; **not run**, because this machine cannot build the Flutter app (see below). |
| ReplayGain | Supported per source by the ABI; the app does not compute or pass it yet. |
| Linux/macOS playback | Not run. The code is the master branch's, unchanged, but ALSA/CoreAudio device behaviour is unverified here. |
| Android | Wired at the build and load layers: CI builds the engine for `arm64-v8a` and `armeabi-v7a`, stages them into `jniLibs` and verifies the APK, and `LazerAudioLoader` resolves `liblazer-audio.so` on `androidArm64`/`androidX64`. See `docs/android-audio.md`. **`armeabi-v7a` is not in the loader's candidate list**, so a 32-bit ARM build ships the engine without ever selecting it; Android has no exclusive/bit-perfect/DSD path (AAudio shared PCM only). |
| iOS | just_audio platform audio | System audio route; native HiFi controls are unavailable |

Nothing here is evidence that a DAC received the source bits unaltered: the engine
reports what the platform endpoint accepted, which is necessary but not sufficient, and
no digital loopback has been captured for any device. What *is* now checkable is the
engine's own output: `lazer-audio-engine-bit-perfect` captures the bytes the engine
hands to its (fake) endpoint and requires them to equal the source PCM exactly, and the
desktop `native_path_check --play --bit-perfect` prints the same three conditions
(`exclusive`, `dsp_active`, `format_matches_source`) the UI derives its indicator from.
An exclusive/bit-perfect session reporting the source format unchanged still means only
that the endpoint accepted the exact format and the engine reported no processing.
The dormant iOS strict USB backend must not be treated as an exception: product code
normalizes iOS to shared output and DSD-to-PCM. NICEHCK NK1's published 384 kHz
specification is not evidence that it supports DoP, and none of it makes the
unsupported iOS modes user-selectable.

This machine could not build the Flutter app itself when this port was written: `flutter build`
and `flutter test` need Windows Developer Mode for plugin symlinks, which required administrator
rights the account did not have. **That no longer holds** — Developer Mode is enabled, and on
2026-10-31 `flutter build windows --release` produced a bundle whose `Audio engine: native
(lazer-audio)` log line and `native-bundle-check` run both pass locally, and the engine's own
CTest suite is 17/17 here. Everything under `lib/` used to be covered by `flutter analyze` plus
the plain-Dart checks that share its logic; it can now be exercised by a running app.

The factual baseline for what the engine does and does not do today — build switches, CI
enablement, the `QueueAudioEngine`/`FailureReportingAudioEngine` contracts, the native symbol
surface bound from Dart, and a per-phase gap list — is `docs/audio-engine-status.md`.

## Settings surface

Ported from Twilight Echo's HiFi settings, in this app's own visual language:

| Group | Rows |
| --- | --- |
| 高保真播放 | 引擎状态, 输出设备 (with refresh), 独占输出, Bit-perfect, DSD 输出 (auto/PCM/DoP/native), DSD 倍率策略, 响度归一, 输出缓冲。iOS 将不可用项替换为“独占 / 严格 PCM / DoP：不支持”，且不显示 DSD 模式选择器 |
| 耳机串扰 | crossfeed 开关, 强度, 算法 (custom/Bauer/BS2B/Meier) |
| 均衡器 | 开关, 预设, 前级, 限幅器, 10 段滑杆, 重置 |
| 信号路径 | 桌面显示解码格式, 源, 输出会话, 格式选择, Bit-perfect（独占 / 无 DSP / 格式一致）, 独占, DSP, 格式与源一致；iOS 以“严格输出：不支持”替代这些直通判定, 输出缓冲（环形缓冲水位 + 欠载计数）, 遥测 |

The page enforces the honest combinations rather than letting the engine refuse later:
bit-perfect greys out the EQ and crossfeed (both are bypassed by that promise), holds the
preamp and limiter out of the request it sends, states on the page that they are not in
the signal path (the engine refuses processing during a bit-perfect session rather than
silently dropping it), a
non-unity software volume is called out, and policies the engine cannot implement are
labelled as such instead of silently behaving like the fallback.

## Next steps

1. Run the app (`flutter run -d windows`) with the engine staged and check the settings
   page against real hardware: device switching, exclusive mode, a DSD/DoP file on a
   DoP-capable DAC, and the EQ while playing.
2. Capture a digital loopback for one endpoint, which turns "the endpoint accepted the
   format" into a bit-exactness result.
3. Feed ReplayGain from the local-library metadata into `LazerOpenSettings`.
4. Verify on Linux (ALSA `hw:`) and macOS (CoreAudio HAL, Hog Mode).

## Synthetic waves through the real engine

`lib/audio/synthetic_wave_pcm.dart` renders a deterministic PCM16 WAV
(harmonic series, short attack/release envelope) without Flutter, and
`lib/audio/synthetic_wave_fixture.dart` hands that file to whichever
`AudioEngine` is active with a plain `setUrl` + `play`. Nothing is injected into
the visualizer: the wave the capsule reads is whatever the engine publishes
after its own DSP.

The point of the fixture is to prove the whole chain on a machine that has the
native engine staged:

1. `dart tool/build_native_audio.dart` stages `lazer-audio` next to the app.
2. `dart tool/native_engine_smoke.dart` synthesizes its own WAV (no bundled
   tone needed), opens it through the engine's file reader, plays it, and reads
   `lazer_audio_read_samples` to assert the post-DSP ring carries non-silent
   samples for the track. `--file <path>` keeps the old behaviour of driving a
   specific file.
3. `AppleLikeWaves` reads the same ring through `AnalysisSampleSource`, so the
   animation and the assertion above describe one signal, not two.

## PCM used by the playback visualizer

Visible waveforms share the latest PCM window and its sample rate. The platform
engine supplies that window from the stream already playing.

| Playback route | PCM source |
| --- | --- |
| Native PCM | The engine's post-DSP analysis ring. |
| Windows system player | WASAPI process loopback on Windows build 20348 and later. It captures this app's shared playback mix, including both sides of a transition. |
| Linux system player | Per-stream monitors for this app on PulseAudio or a PipeWire Pulse server. With the latter, both libmpv PulseAudio and native PipeWire outputs are supported when the server exposes the app's stream. Linux builds use the `libpulse` development package. |
| Android system player | The Media3 audio sink for the current decoder. Samples are aligned to the sink's playback clock. |
| iOS and macOS system player | An audio-processing tap on the active AVPlayer item when it exposes a supported audio track. |
| Web player | A Web Audio analyser on the current media element's capture stream. The element keeps its original output. |

During an AutoMix transition, Android, Apple and Web follow the decoder for the
track shown in the player and apply its playback gain. The Windows and Linux
taps read the application's mixed output, including both audible decoders.

The capsules settle when playback pauses, the audio is silent, or the output
route exposes no PCM. This includes DSD passthrough, Android hardware offload
without decoded PCM, AVPlayer HLS, exclusive device output outside the desktop
tap and browsers or media origins that restrict element capture.

