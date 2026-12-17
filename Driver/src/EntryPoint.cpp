// CFPlugIn factory: coreaudiod's driver helper loads the bundle and calls DAF_Create.
#include "DAFPlugin.hpp"
#include "Log.hpp"
#include "SharedState.hpp"
#include "daf_protocol.h"

#include <aspl/Driver.hpp>
#include <aspl/DriverRequestHandler.hpp>
#include <aspl/Storage.hpp>
#include <aspl/Tracer.hpp>

#include <CoreAudio/AudioServerPlugIn.h>
#include <mach/mach_time.h>

#include <cstdlib>
#include <memory>

namespace {

class DriverHandler : public aspl::DriverRequestHandler
{
public:
    DriverHandler(std::shared_ptr<daf::DAFPlugin> plugin, std::shared_ptr<aspl::Storage> storage)
        : plugin_(std::move(plugin))
        , storage_(std::move(storage))
    {
    }

    OSStatus OnInitialize() override
    {
        plugin_->Start(storage_);
        return kAudioHardwareNoError;
    }

private:
    std::shared_ptr<daf::DAFPlugin> plugin_;
    std::shared_ptr<aspl::Storage> storage_;
};

std::shared_ptr<aspl::Driver> CreateDriver()
{
#if DAF_DRIVER_TRACE
    auto tracer = std::make_shared<aspl::Tracer>(aspl::Tracer::Mode::Syslog);
#else
    auto tracer = std::make_shared<aspl::Tracer>(aspl::Tracer::Mode::Noop);
#endif
    auto context = std::make_shared<aspl::Context>(tracer);

    auto state = std::make_shared<daf::SharedState>();
    mach_timebase_info_data_t timebase = {};
    mach_timebase_info(&timebase);
    daf_clock_init(&state->clock,
        mach_absolute_time(),
        timebase.numer,
        timebase.denom,
        DAF_SAMPLE_RATE,
        DAF_ZERO_TIMESTAMP_PERIOD);
    // The ring lives for the whole process: in shared memory when possible, so the app can
    // fill it without playing audio; otherwise privately, fed through the hidden feeder.
    arc4random_buf(&state->shmGeneration, sizeof(state->shmGeneration));
    if (const int err = daf_shm_create(
            &state->clock, DAF_SAMPLE_RATE, state->shmGeneration, &state->shm);
        err == 0) {
        state->vring = daf_shm_vring(&state->shm);
        DAF_LOG("shared memory ring %{public}s ready", daf_shm_name());
    } else {
        DAF_LOG_ERROR("shared memory unavailable (errno %d), using the feeder device", err);
        state->vring = daf_vring_create();
        if (!state->vring) {
            DAF_LOG_ERROR("failed to allocate loopback ring");
        }
    }

    auto plugin = std::make_shared<daf::DAFPlugin>(context, state);
    auto storage = std::make_shared<aspl::Storage>(context);
    auto driver = std::make_shared<aspl::Driver>(context, plugin, storage);
    driver->SetDriverHandler(std::make_shared<DriverHandler>(plugin, storage));
    return driver;
}

} // namespace

extern "C" __attribute__((visibility("default"))) void* DAF_Create(CFAllocatorRef /*allocator*/,
    CFUUIDRef typeUUID)
{
    if (!CFEqual(typeUUID, kAudioServerPlugInTypeUUID)) {
        return nullptr;
    }
    static std::shared_ptr<aspl::Driver> driver = CreateDriver();
    return driver->GetReference();
}
