// One device of the plug-in: either the hidden feeder (output) or a mic slot (input).
// IO goes straight to the shared loopback ring; timestamps come from the shared clock.
#pragma once

#include "SharedState.hpp"

#include <aspl/Device.hpp>

#include <memory>
#include <mutex>
#include <set>
#include <string>

namespace daf {

enum class DeviceRole
{
    Feeder,
    Mic,
};

class DAFDevice : public aspl::Device
{
public:
    DAFDevice(std::shared_ptr<const aspl::Context> context,
        const aspl::DeviceParameters& params,
        DeviceRole role,
        uint32_t slot,
        std::shared_ptr<SharedState> state);

    DeviceRole GetRole() const
    {
        return role_;
    }

    uint32_t GetSlot() const
    {
        return slot_;
    }

    std::string GetName() const override;

    // Renames in place (same AudioObjectID) and notifies the HAL.
    void SetNameAndNotify(const std::string& name);

    // Clients currently doing IO (every process that touches the HAL registers as a client of
    // every device, so GetClients() alone doesn't say who is actually recording).
    std::set<UInt32> GetRunningClientIDs() const;

protected:
    OSStatus StartIOImpl(UInt32 clientID, UInt32 startCount) override;
    OSStatus StopIOImpl(UInt32 clientID, UInt32 startCount) override;

    OSStatus GetZeroTimeStampImpl(UInt32 clientID,
        Float64* outSampleTime,
        UInt64* outHostTime,
        UInt64* outSeed) override;

    OSStatus WillDoIOOperationImpl(UInt32 clientID,
        UInt32 operationID,
        Boolean* outWillDo,
        Boolean* outWillDoInPlace) override;

    OSStatus DoIOOperationImpl(AudioObjectID streamID,
        UInt32 clientID,
        UInt32 operationID,
        UInt32 ioBufferFrameSize,
        const AudioServerPlugInIOCycleInfo* ioCycleInfo,
        void* ioMainBuffer,
        void* ioSecondaryBuffer) override;

private:
    const DeviceRole role_;
    const uint32_t slot_;
    const std::shared_ptr<SharedState> state_;

    mutable std::mutex nameMutex_;
    std::string name_;

    mutable std::mutex runningMutex_;
    std::set<UInt32> runningClients_;
};

// Exact parameters for both device kinds. Streams are added without volume/mute controls.
std::shared_ptr<DAFDevice> CreateFeederDevice(std::shared_ptr<const aspl::Context> context,
    std::shared_ptr<SharedState> state);

std::shared_ptr<DAFDevice> CreateMicDevice(std::shared_ptr<const aspl::Context> context,
    std::shared_ptr<SharedState> state,
    uint32_t slot,
    const std::string& name);

} // namespace daf
