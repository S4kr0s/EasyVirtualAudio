// Plug-in object: owns the device set and the app <-> driver control properties.
//   'dafC'  config (mic slots + names), read/write, persisted in host storage
//   'dafV'  protocol/version/build, read-only
//   'dafS'  runtime status (feeder state, per-slot clients and gap counters), read-only
// Config changes are applied as a per-slot diff on a serial queue, so unchanged slots keep
// their AudioObjectID and Discord keeps its selection.
#pragma once

#include "DAFDevice.hpp"
#include "PlistUtil.hpp"
#include "SharedState.hpp"

#include <aspl/Plugin.hpp>
#include <aspl/Storage.hpp>

#include <dispatch/dispatch.h>

#include <map>
#include <memory>
#include <mutex>

namespace daf {

class DAFPlugin : public aspl::Plugin
{
public:
    DAFPlugin(std::shared_ptr<const aspl::Context> context, std::shared_ptr<SharedState> state);
    ~DAFPlugin() override;

    // Called once the host is available: adds the feeder and restores the mic slots.
    void Start(std::shared_ptr<aspl::Storage> storage);

    OSStatus SetPropertyData(AudioObjectID objectID,
        pid_t clientPID,
        const AudioObjectPropertyAddress* address,
        UInt32 qualifierDataSize,
        const void* qualifierData,
        UInt32 inDataSize,
        const void* inData) override;

private:
    CFPropertyListRef CopyConfigProperty() const;
    CFPropertyListRef CopyVersionProperty() const;
    CFPropertyListRef CopyStatusProperty() const;

    void ScheduleApply();
    void ApplyDesiredConfig();
    Config LoadStoredConfig() const;

    const std::shared_ptr<SharedState> state_;
    dispatch_queue_t queue_ = nullptr;
    std::shared_ptr<aspl::Storage> storage_;

    mutable std::mutex configMutex_;
    Config desired_;
    Config applied_;

    mutable std::mutex devicesMutex_;
    std::shared_ptr<DAFDevice> feeder_;
    std::map<uint32_t, std::shared_ptr<DAFDevice>> mics_;

    std::string bundleVersion_;
    std::string bundleBuild_;
};

} // namespace daf
