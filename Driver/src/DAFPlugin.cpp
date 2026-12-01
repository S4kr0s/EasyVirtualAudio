#include "DAFPlugin.hpp"

#include "Log.hpp"
#include "daf_protocol.h"

#include <algorithm>
#include <vector>

namespace daf {

namespace {

std::string InfoString(CFBundleRef bundle, CFStringRef key)
{
    if (!bundle) {
        return "";
    }
    CFTypeRef value = CFBundleGetValueForInfoDictionaryKey(bundle, key);
    return StringFromCF((CFStringRef)value).value_or("");
}

} // namespace

DAFPlugin::DAFPlugin(std::shared_ptr<const aspl::Context> context,
    std::shared_ptr<SharedState> state)
    : aspl::Plugin(std::move(context),
          aspl::PluginParameters{.Manufacturer = DAF_MANUFACTURER, .ResourceBundlePath = ""})
    , state_(std::move(state))
{
    queue_ = dispatch_queue_create("de.sakros.EasyVirtualAudio.driver.config", DISPATCH_QUEUE_SERIAL);

    RegisterCustomProperty(
        DAF_PROP_CONFIG,
        std::function<CFPropertyListRef()>([this] { return CopyConfigProperty(); }),
        // Never called: SetPropertyData intercepts this selector to validate and report errors.
        std::function<void(CFPropertyListRef)>([](CFPropertyListRef) {}));
    RegisterCustomProperty(DAF_PROP_VERSION, [this] { return CopyVersionProperty(); });
    RegisterCustomProperty(DAF_PROP_STATUS, [this] { return CopyStatusProperty(); });
}

DAFPlugin::~DAFPlugin()
{
    if (queue_) {
        dispatch_release(queue_);
    }
}

Config DAFPlugin::LoadStoredConfig() const
{
    if (!storage_) {
        return DefaultConfig();
    }
    auto [plist, ok] = storage_->ReadCustom(DAF_STORAGE_CONFIG_KEY);
    if (!ok || !plist) {
        return DefaultConfig();
    }
    std::string error;
    auto config = ParseConfig(plist, &error);
    CFRelease(plist);
    if (!config) {
        DAF_LOG_ERROR("stored config invalid (%{public}s), using default", error.c_str());
        return DefaultConfig();
    }
    return *config;
}

void DAFPlugin::Start(std::shared_ptr<aspl::Storage> storage)
{
    storage_ = std::move(storage);

    {
        std::lock_guard lock(devicesMutex_);
        feeder_ = CreateFeederDevice(GetContext(), state_);
    }
    AddDevice(feeder_);

    {
        std::lock_guard lock(configMutex_);
        desired_ = LoadStoredConfig();
    }
    // Synchronous so the mics exist as soon as the driver has loaded; on the config queue so it
    // can never interleave with an apply triggered by a property write.
    dispatch_sync(queue_, ^{
        ApplyDesiredConfig();
    });
    DAF_LOG("driver started");
}

OSStatus DAFPlugin::SetPropertyData(AudioObjectID objectID,
    pid_t clientPID,
    const AudioObjectPropertyAddress* address,
    UInt32 qualifierDataSize,
    const void* qualifierData,
    UInt32 inDataSize,
    const void* inData)
{
    if (objectID != GetID() || !address || address->mSelector != DAF_PROP_CONFIG) {
        return aspl::Plugin::SetPropertyData(objectID,
            clientPID,
            address,
            qualifierDataSize,
            qualifierData,
            inDataSize,
            inData);
    }

    if (!inData || inDataSize != sizeof(CFPropertyListRef)) {
        return kAudioHardwareBadPropertySizeError;
    }
    std::string error;
    auto config = ParseConfig(*static_cast<const CFPropertyListRef*>(inData), &error);
    if (!config) {
        DAF_LOG_ERROR("rejected config from pid %d: %{public}s", int(clientPID), error.c_str());
        return kAudioHardwareIllegalOperationError;
    }

    {
        std::lock_guard lock(configMutex_);
        desired_ = std::move(*config);
    }
    // Never add/remove devices from inside a HAL property call.
    ScheduleApply();
    return kAudioHardwareNoError;
}

void DAFPlugin::ScheduleApply()
{
    dispatch_async(queue_, ^{
        ApplyDesiredConfig();
    });
}

void DAFPlugin::ApplyDesiredConfig()
{
    Config desired;
    {
        std::lock_guard lock(configMutex_);
        desired = desired_;
        if (desired == applied_) {
            return;
        }
    }

    std::vector<std::shared_ptr<DAFDevice>> toRemove;
    std::vector<std::pair<std::shared_ptr<DAFDevice>, std::string>> toRename;
    std::vector<std::shared_ptr<DAFDevice>> toAdd;

    {
        std::lock_guard lock(devicesMutex_);
        for (auto it = mics_.begin(); it != mics_.end();) {
            const bool keep = std::any_of(desired.begin(), desired.end(),
                [&](const MicConfig& mic) { return mic.slot == it->first; });
            if (keep) {
                ++it;
            } else {
                toRemove.push_back(it->second);
                it = mics_.erase(it);
            }
        }
        for (const auto& mic : desired) {
            auto it = mics_.find(mic.slot);
            if (it != mics_.end()) {
                toRename.emplace_back(it->second, mic.name);
            } else {
                auto device = CreateMicDevice(GetContext(), state_, mic.slot, mic.name);
                mics_[mic.slot] = device;
                toAdd.push_back(device);
            }
        }
    }

    // Plug-in calls happen outside our locks: they call into the host.
    for (auto& device : toRemove) {
        RemoveDevice(device);
    }
    for (auto& [device, name] : toRename) {
        device->SetNameAndNotify(name);
    }
    for (auto& device : toAdd) {
        AddDevice(device);
    }

    {
        std::lock_guard lock(configMutex_);
        applied_ = desired;
    }

    if (storage_) {
        CFDictionaryRef plist = CreateConfigPlist(desired);
        if (!storage_->WriteCustom(DAF_STORAGE_CONFIG_KEY, plist)) {
            DAF_LOG_ERROR("failed to persist config");
        }
        CFRelease(plist);
    }

    NotifyPropertyChanged(DAF_PROP_CONFIG);
    DAF_LOG("config applied: %zu mics (-%zu +%zu)", desired.size(), toRemove.size(), toAdd.size());
}

CFPropertyListRef DAFPlugin::CopyConfigProperty() const
{
    std::lock_guard lock(configMutex_);
    return CreateConfigPlist(applied_);
}

CFPropertyListRef DAFPlugin::CopyVersionProperty() const
{
    CFBundleRef bundle = CFBundleGetBundleWithIdentifier(CFSTR(DAF_DRIVER_BUNDLE_ID));
    CFMutableDictionaryRef dict = CFDictionaryCreateMutable(
        nullptr, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    DictSetInt(dict, DAF_KEY_PROTOCOL, DAF_PROTOCOL_VERSION);
    DictSetString(dict, DAF_KEY_VERSION, InfoString(bundle, CFSTR("CFBundleShortVersionString")));
    DictSetString(dict, DAF_KEY_BUILD, InfoString(bundle, CFSTR(DAF_INFO_BUILD_ID_KEY)));
    const bool shm = state_->shm.base != nullptr;
    DictSetString(dict, DAF_KEY_TRANSPORT, shm ? DAF_TRANSPORT_SHM : DAF_TRANSPORT_FEEDER);
    if (shm) {
        DictSetString(dict, DAF_KEY_SHM_NAME, daf_shm_name());
        // As a string: CFNumber has no unsigned 64-bit type.
        DictSetString(dict, DAF_KEY_SHM_GENERATION, std::to_string(state_->shmGeneration));
    }
    return dict;
}

CFPropertyListRef DAFPlugin::CopyStatusProperty() const
{
    daf_vring_stats stats = {};
    daf_vring_get_stats(state_->vring, &stats);

    std::map<uint32_t, std::shared_ptr<DAFDevice>> mics;
    {
        std::lock_guard lock(devicesMutex_);
        mics = mics_;
    }

    CFMutableArrayRef micArray = CFArrayCreateMutable(nullptr, 0, &kCFTypeArrayCallBacks);
    for (const auto& [slot, device] : mics) {
        CFMutableDictionaryRef entry = CFDictionaryCreateMutable(
            nullptr, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
        DictSetInt(entry, DAF_KEY_SLOT, slot);
        DictSetBool(entry, DAF_KEY_RUNNING, device->GetIsRunning());
        DictSetInt(entry, DAF_KEY_READ_FRAMES, int64_t(stats.read_frames[slot]));
        DictSetInt(entry, DAF_KEY_GAP_FRAMES, int64_t(stats.gap_frames[slot]));
        DictSetInt(entry,
            DAF_KEY_GAP_FRAMES_WHILE_FEEDING,
            int64_t(stats.gap_frames_while_feeding[slot]));

        CFMutableArrayRef clients = CFArrayCreateMutable(nullptr, 0, &kCFTypeArrayCallBacks);
        const auto running = device->GetRunningClientIDs();
        for (const auto& client : device->GetClients()) {
            if (!running.count(client->GetClientID())) {
                continue;
            }
            CFMutableDictionaryRef c = CFDictionaryCreateMutable(
                nullptr, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
            DictSetInt(c, DAF_KEY_PID, client->GetProcessID());
            DictSetString(c, DAF_KEY_BUNDLE_ID, client->GetBundleID());
            CFArrayAppendValue(clients, c);
            CFRelease(c);
        }
        CFStringRef clientsKey =
            CFStringCreateWithCString(nullptr, DAF_KEY_CLIENTS, kCFStringEncodingUTF8);
        CFDictionarySetValue(entry, clientsKey, clients);
        CFRelease(clientsKey);
        CFRelease(clients);

        CFArrayAppendValue(micArray, entry);
        CFRelease(entry);
    }

    CFMutableDictionaryRef dict = CFDictionaryCreateMutable(
        nullptr, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    DictSetBool(dict, DAF_KEY_FEEDER_RUNNING, stats.feeder_running != 0);
    DictSetInt(dict, DAF_KEY_FRAMES_WRITTEN, int64_t(stats.frames_written));
    CFStringRef micsKey = CFStringCreateWithCString(nullptr, DAF_KEY_MICS, kCFStringEncodingUTF8);
    CFDictionarySetValue(dict, micsKey, micArray);
    CFRelease(micsKey);
    CFRelease(micArray);
    return dict;
}

} // namespace daf
