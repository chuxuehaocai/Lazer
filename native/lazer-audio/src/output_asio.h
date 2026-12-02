#pragma once

#include "audio_output.h"

struct cwASIODriver;

namespace lazer::audio {
// The loader runs on the driver's owning COM apartment. The backend releases
// the reference there after the last driver callback.
using AsioDriverLoader = cwASIODriver *(*)(const std::string &token, void *&driverLease);
std::unique_ptr<AudioOutput> createAsioOutput(AsioDriverLoader loader = nullptr);
}
