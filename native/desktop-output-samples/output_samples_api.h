#pragma once

#include <stdint.h>

#if defined(_WIN32)
#  if defined(LAZER_OUTPUT_SAMPLES_BUILD)
#    define LAZER_OUTPUT_SAMPLES_API __declspec(dllexport)
#  else
#    define LAZER_OUTPUT_SAMPLES_API __declspec(dllimport)
#  endif
#else
#  define LAZER_OUTPUT_SAMPLES_API __attribute__((visibility("default")))
#endif

#ifdef __cplusplus
extern "C" {
#endif

typedef struct LazerOutputSamples LazerOutputSamples;

LAZER_OUTPUT_SAMPLES_API uint32_t lazer_output_samples_abi_version(void);
LAZER_OUTPUT_SAMPLES_API uint32_t lazer_output_samples_rate(void);

// Handles are local to their caller and initially idle. Creation can return
// null if this host does not support process-specific capture.
LAZER_OUTPUT_SAMPLES_API LazerOutputSamples* lazer_output_samples_create(void);

// Every nonempty read requests capture and renews its idle timeout. Writes at
// most 2048 of the newest mono frames in playback order. With a null buffer,
// returns the available frame count without copying. Zero means no fresh PCM.
LAZER_OUTPUT_SAMPLES_API int32_t lazer_output_samples_read(
    LazerOutputSamples* handle, float* out, int32_t length);

// Discard both published PCM and the capture session's queued packets.
LAZER_OUTPUT_SAMPLES_API void lazer_output_samples_reset(LazerOutputSamples* handle);

// Cancel capture and clear its samples. A later read starts capture again.
LAZER_OUTPUT_SAMPLES_API void lazer_output_samples_stop(LazerOutputSamples* handle);

// Releases the handle without waiting for operating-system capture to close.
LAZER_OUTPUT_SAMPLES_API void lazer_output_samples_destroy(LazerOutputSamples* handle);

#ifdef __cplusplus
}
#endif
