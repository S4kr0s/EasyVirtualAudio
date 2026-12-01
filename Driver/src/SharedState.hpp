// State shared by every device of the plug-in: one clock and one loopback ring.
#pragma once

#include "daf_clock.h"
#include "daf_shm.h"
#include "daf_vring.h"

namespace daf {

struct SharedState
{
    daf_clock clock = {};
    daf_vring* vring = nullptr;

    // Set when the ring lives in shared memory (the app writes it directly); otherwise the
    // ring is private and only the hidden feeder device can fill it.
    daf_shm_mapping shm = {};
    uint64_t shmGeneration = 0;
};

} // namespace daf
