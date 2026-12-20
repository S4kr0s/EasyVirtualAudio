// EasyVirtualAudio HAL AudioServerPlugIn: plist config, virtual devices, plugin, and CFPlugIn entry point.
#include "daf_clock.h"
#include "daf_protocol.h"
#include "daf_shm.h"
#include "daf_vring.h"
#include <aspl/Device.hpp>
#include <aspl/Driver.hpp>
#include <aspl/DriverRequestHandler.hpp>
#include <aspl/Plugin.hpp>
#include <aspl/Storage.hpp>
#include <aspl/Tracer.hpp>
#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <dispatch/dispatch.h>
#include <mach/mach_time.h>
#include <os/log.h>
#include <algorithm>
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <set>
#include <string>
#include <vector>

namespace daf {
namespace {

inline os_log_t Log() { static os_log_t l = os_log_create("de.sakros.EasyVirtualAudio.driver", "driver"); return l; }
#define DAF_LOG(fmt, ...) os_log(daf::Log(), fmt, ##__VA_ARGS__)
#define DAF_ERR(fmt, ...) os_log_error(daf::Log(), fmt, ##__VA_ARGS__)

struct SharedState { daf_clock clock = {}; daf_vring* vring = nullptr; daf_shm_mapping shm = {}; uint64_t shmGeneration = 0; };
struct MicConfig { uint32_t slot = 0; std::string name; bool operator==(const MicConfig&) const = default; };
using Config = std::vector<MicConfig>;

CFMutableDictionaryRef NewDict() { return CFDictionaryCreateMutable(nullptr, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks); }
CFMutableArrayRef NewArr() { return CFArrayCreateMutable(nullptr, 0, &kCFTypeArrayCallBacks); }
void ArrPush(CFMutableArrayRef a, CFTypeRef v) { CFArrayAppendValue(a, v); CFRelease(v); }

CFTypeRef DictGet(CFDictionaryRef d, const char* key) {
    CFStringRef k = CFStringCreateWithCString(nullptr, key, kCFStringEncodingUTF8);
    if (!k) return nullptr;
    CFTypeRef v = CFDictionaryGetValue(d, k); CFRelease(k); return v;
}
std::optional<std::string> CFStr(CFTypeRef v) {
    if (!v || CFGetTypeID(v) != CFStringGetTypeID()) return std::nullopt;
    const CFIndex max = CFStringGetMaximumSizeForEncoding(CFStringGetLength((CFStringRef)v), kCFStringEncodingUTF8) + 1;
    if (max <= 0 || max > 4096) return std::nullopt;
    std::string buf(size_t(max), '\0');
    if (!CFStringGetCString((CFStringRef)v, buf.data(), max, kCFStringEncodingUTF8)) return std::nullopt;
    buf.resize(strlen(buf.c_str())); return buf;
}
std::optional<int64_t> CFInt(CFTypeRef v) {
    int64_t out = 0;
    return (v && CFGetTypeID(v) == CFNumberGetTypeID() && CFNumberGetValue((CFNumberRef)v, kCFNumberSInt64Type, &out)) ? std::optional(out) : std::nullopt;
}
void Put(CFMutableDictionaryRef d, const char* key, CFTypeRef val, bool rel = false) {
    if (CFStringRef k = CFStringCreateWithCString(nullptr, key, kCFStringEncodingUTF8)) { CFDictionarySetValue(d, k, val); CFRelease(k); }
    if (rel && val) CFRelease(val);
}
void PutStr(CFMutableDictionaryRef d, const char* k, const std::string& v) {
    CFStringRef s = CFStringCreateWithCString(nullptr, v.c_str(), kCFStringEncodingUTF8);
    Put(d, k, s ? s : (CFStringRef)CFRetain(CFSTR("")), true);
}
void PutInt(CFMutableDictionaryRef d, const char* k, int64_t v) { Put(d, k, CFNumberCreate(nullptr, kCFNumberSInt64Type, &v), true); }
void PutBool(CFMutableDictionaryRef d, const char* k, bool v) { Put(d, k, v ? kCFBooleanTrue : kCFBooleanFalse); }

Config DefaultConfig() { return {{0, std::string(DAF_DEFAULT_MIC_NAME_PREFIX) + "1"}}; }

std::optional<Config> ParseConfig(CFPropertyListRef plist, std::string* err) {
    auto fail = [err](const char* m) -> std::optional<Config> { if (err) *err = m; return std::nullopt; };
    if (!plist || CFGetTypeID(plist) != CFDictionaryGetTypeID()) return fail("config is not a dictionary");
    auto dict = (CFDictionaryRef)plist;
    if (CFInt(DictGet(dict, DAF_KEY_SCHEMA)) != DAF_CONFIG_SCHEMA) return fail("unsupported config schema");
    CFTypeRef mv = DictGet(dict, DAF_KEY_MICS);
    if (!mv || CFGetTypeID(mv) != CFArrayGetTypeID()) return fail("mics is not an array");
    const CFIndex n = CFArrayGetCount((CFArrayRef)mv);
    if (n < 0 || n > DAF_MAX_SLOTS) return fail("too many mics");
    Config cfg; std::set<uint32_t> slots; std::set<std::string> names;
    for (CFIndex i = 0; i < n; i++) {
        CFTypeRef e = CFArrayGetValueAtIndex((CFArrayRef)mv, i);
        if (!e || CFGetTypeID(e) != CFDictionaryGetTypeID()) return fail("mic entry is not a dictionary");
        const auto slot = CFInt(DictGet((CFDictionaryRef)e, DAF_KEY_SLOT));
        if (!slot || *slot < 0 || *slot >= DAF_MAX_SLOTS) return fail("invalid slot");
        const auto name = CFStr(DictGet((CFDictionaryRef)e, DAF_KEY_NAME));
        if (!name || name->empty() || name->size() > DAF_MAX_NAME_BYTES) return fail("invalid name");
        if (!slots.insert(uint32_t(*slot)).second) return fail("duplicate slot");
        if (!names.insert(*name).second) return fail("duplicate name");
        cfg.push_back({uint32_t(*slot), *name});
    }
    std::sort(cfg.begin(), cfg.end(), [](const MicConfig& a, const MicConfig& b) { return a.slot < b.slot; });
    return cfg;
}

CFDictionaryRef CreateConfigPlist(const Config& cfg) {
    CFMutableArrayRef mics = NewArr();
    for (const auto& m : cfg) { CFMutableDictionaryRef e = NewDict(); PutInt(e, DAF_KEY_SLOT, m.slot); PutStr(e, DAF_KEY_NAME, m.name); ArrPush(mics, e); }
    CFMutableDictionaryRef d = NewDict();
    PutInt(d, DAF_KEY_SCHEMA, DAF_CONFIG_SCHEMA); Put(d, DAF_KEY_MICS, mics, true);
    return d;
}

enum class Role { Feeder, Mic };

class DAFDevice : public aspl::Device {
public:
    DAFDevice(std::shared_ptr<const aspl::Context> ctx, const aspl::DeviceParameters& p, Role role, uint32_t slot, std::shared_ptr<SharedState> st)
        : aspl::Device(std::move(ctx), p), role_(role), slot_(slot), state_(std::move(st)), name_(p.Name) {}
    std::string GetName() const override { std::lock_guard l(nameMu_); return name_; }
    void SetNameAndNotify(const std::string& n) { { std::lock_guard l(nameMu_); if (name_ == n) return; name_ = n; } NotifyPropertyChanged(kAudioObjectPropertyName); }
    std::set<UInt32> GetRunningClientIDs() const { std::lock_guard l(runMu_); return running_; }

protected:
    OSStatus StartIOImpl(UInt32 cid, UInt32 cnt) override {
        const OSStatus st = aspl::Device::StartIOImpl(cid, cnt);
        if (st == kAudioHardwareNoError) {
            { std::lock_guard l(runMu_); running_.insert(cid); }
            if (cnt == 0 && role_ == Role::Feeder && state_->vring) daf_vring_set_feeder_running(state_->vring, 1);
        }
        return st;
    }
    OSStatus StopIOImpl(UInt32 cid, UInt32 cnt) override {
        const OSStatus st = aspl::Device::StopIOImpl(cid, cnt);
        { std::lock_guard l(runMu_); running_.erase(cid); }
        if (cnt == 0 && role_ == Role::Feeder && state_->vring) daf_vring_set_feeder_running(state_->vring, 0);
        return st;
    }
    OSStatus GetZeroTimeStampImpl(UInt32, Float64* st, UInt64* ht, UInt64* seed) override {
        daf_clock_zero_timestamp(&state_->clock, mach_absolute_time(), st, ht); *seed = 1; return kAudioHardwareNoError;
    }
    OSStatus WillDoIOOperationImpl(UInt32, UInt32 op, Boolean* will, Boolean* inPlace) override {
        *will = (role_ == Role::Mic && op == kAudioServerPlugInIOOperationReadInput) || (role_ == Role::Feeder && op == kAudioServerPlugInIOOperationWriteMix);
        *inPlace = true; return kAudioHardwareNoError;
    }
    OSStatus DoIOOperationImpl(AudioObjectID, UInt32, UInt32 op, UInt32 frames, const AudioServerPlugInIOCycleInfo* info, void* buf, void*) override {
        if (!buf || !info || !state_->vring || !frames) return kAudioHardwareNoError;
        if (role_ == Role::Feeder && op == kAudioServerPlugInIOOperationWriteMix) {
            if (std::isfinite(info->mOutputTime.mSampleTime))
                daf_vring_write(state_->vring, int64_t(std::llround(info->mOutputTime.mSampleTime)), static_cast<const float*>(buf), frames);
        } else if (role_ == Role::Mic && op == kAudioServerPlugInIOOperationReadInput) {
            if (std::isfinite(info->mInputTime.mSampleTime))
                daf_vring_read(state_->vring, slot_, int64_t(std::llround(info->mInputTime.mSampleTime)), static_cast<float*>(buf), frames);
            else memset(buf, 0, size_t(frames) * DAF_MIC_CHANNELS * sizeof(float));
        }
        return kAudioHardwareNoError;
    }
private:
    const Role role_; const uint32_t slot_; const std::shared_ptr<SharedState> state_;
    mutable std::mutex nameMu_, runMu_; std::string name_; std::set<UInt32> running_;
};

std::shared_ptr<DAFDevice> MakeDevice(std::shared_ptr<const aspl::Context> ctx, std::shared_ptr<SharedState> st,
                                      Role role, uint32_t slot = 0, const std::string& name = DAF_FEEDER_NAME) {
    const bool mic = role == Role::Mic; const UInt32 ch = mic ? DAF_MIC_CHANNELS : DAF_FEEDER_CHANNELS;
    aspl::DeviceParameters dp;
    dp.Manufacturer = DAF_MANUFACTURER; dp.SampleRate = DAF_SAMPLE_RATE; dp.Latency = dp.SafetyOffset = 0;
    dp.ZeroTimeStampPeriod = DAF_ZERO_TIMESTAMP_PERIOD; dp.ClockIsStable = dp.EnableMixing = true;
    dp.ClockDomain = DAF_CLOCK_DOMAIN; dp.EnableRealtimeTracing = false; dp.Name = name;
    dp.DeviceUID = mic ? std::string(DAF_MIC_UID_PREFIX) + std::to_string(slot) : DAF_FEEDER_UID;
    dp.ModelUID = mic ? DAF_MIC_MODEL_UID : DAF_FEEDER_MODEL_UID;
    dp.ChannelCount = ch; dp.CanBeDefault = mic; dp.CanBeDefaultForSystemSounds = false;
    aspl::StreamParameters sp;
    sp.Direction = mic ? aspl::Direction::Input : aspl::Direction::Output; sp.StartingChannel = 1; sp.Latency = 0;
    sp.Format = {DAF_SAMPLE_RATE, kAudioFormatLinearPCM,
                 UInt32(kAudioFormatFlagIsFloat) | UInt32(kAudioFormatFlagsNativeEndian) | UInt32(kAudioFormatFlagIsPacked),
                 UInt32(sizeof(Float32)) * ch, 1, UInt32(sizeof(Float32)) * ch, ch, 32, 0};
    auto dev = std::make_shared<DAFDevice>(std::move(ctx), dp, role, slot, std::move(st));
    dev->AddStreamAsync(sp);
    if (!mic) dev->SetIsHidden(true);
    return dev;
}

class DAFPlugin : public aspl::Plugin {
public:
    DAFPlugin(std::shared_ptr<const aspl::Context> ctx, std::shared_ptr<SharedState> st)
        : aspl::Plugin(std::move(ctx), {.Manufacturer = DAF_MANUFACTURER, .ResourceBundlePath = ""}), state_(std::move(st)) {
        queue_ = dispatch_queue_create("de.sakros.EasyVirtualAudio.driver.config", DISPATCH_QUEUE_SERIAL);
        RegisterCustomProperty(DAF_PROP_CONFIG,
            std::function<CFPropertyListRef()>([this] { std::lock_guard l(cfgMu_); return CreateConfigPlist(applied_); }),
            std::function<void(CFPropertyListRef)>([](CFPropertyListRef) {}));
        RegisterCustomProperty(DAF_PROP_VERSION, [this] { return CopyVersion(); });
        RegisterCustomProperty(DAF_PROP_STATUS, [this] { return CopyStatus(); });
    }
    ~DAFPlugin() override { if (queue_) dispatch_release(queue_); }

    void Start(std::shared_ptr<aspl::Storage> storage) {
        storage_ = std::move(storage);
        if (CFBundleRef b = CFBundleGetBundleWithIdentifier(CFSTR(DAF_DRIVER_BUNDLE_ID))) {
            ver_ = CFStr(CFBundleGetValueForInfoDictionaryKey(b, CFSTR("CFBundleShortVersionString"))).value_or("");
            build_ = CFStr(CFBundleGetValueForInfoDictionaryKey(b, CFSTR(DAF_INFO_BUILD_ID_KEY))).value_or("");
        }
        { std::lock_guard l(devMu_); feeder_ = MakeDevice(GetContext(), state_, Role::Feeder); }
        AddDevice(feeder_);
        { std::lock_guard l(cfgMu_); desired_ = LoadStored(); }
        dispatch_sync(queue_, ^{ Apply(); });
        DAF_LOG("driver started");
    }

    OSStatus SetPropertyData(AudioObjectID oid, pid_t pid, const AudioObjectPropertyAddress* addr,
                             UInt32 qs, const void* q, UInt32 sz, const void* data) override {
        if (oid != GetID() || !addr || addr->mSelector != DAF_PROP_CONFIG)
            return aspl::Plugin::SetPropertyData(oid, pid, addr, qs, q, sz, data);
        if (!data || sz != sizeof(CFPropertyListRef)) return kAudioHardwareBadPropertySizeError;
        std::string err; auto cfg = ParseConfig(*static_cast<const CFPropertyListRef*>(data), &err);
        if (!cfg) { DAF_ERR("rejected config from pid %d: %{public}s", int(pid), err.c_str()); return kAudioHardwareIllegalOperationError; }
        { std::lock_guard l(cfgMu_); desired_ = std::move(*cfg); }
        dispatch_async(queue_, ^{ Apply(); });
        return kAudioHardwareNoError;
    }

private:
    Config LoadStored() const {
        if (!storage_) return DefaultConfig();
        auto [plist, ok] = storage_->ReadCustom(DAF_STORAGE_CONFIG_KEY);
        if (!ok || !plist) return DefaultConfig();
        std::string err; auto cfg = ParseConfig(plist, &err); CFRelease(plist);
        if (!cfg) { DAF_ERR("stored config invalid (%{public}s), using default", err.c_str()); return DefaultConfig(); }
        return *cfg;
    }
    void Apply() {
        Config desired;
        { std::lock_guard l(cfgMu_); desired = desired_; if (desired == applied_) return; }
        std::vector<std::shared_ptr<DAFDevice>> rem, add; std::vector<std::pair<std::shared_ptr<DAFDevice>, std::string>> ren;
        {
            std::lock_guard l(devMu_);
            for (auto it = mics_.begin(); it != mics_.end();) {
                if (std::any_of(desired.begin(), desired.end(), [&](const MicConfig& m) { return m.slot == it->first; })) ++it;
                else { rem.push_back(it->second); it = mics_.erase(it); }
            }
            for (const auto& m : desired) {
                if (auto it = mics_.find(m.slot); it != mics_.end()) ren.emplace_back(it->second, m.name);
                else { auto d = MakeDevice(GetContext(), state_, Role::Mic, m.slot, m.name); mics_[m.slot] = d; add.push_back(d); }
            }
        }
        for (auto& d : rem) RemoveDevice(d);
        for (auto& [d, n] : ren) d->SetNameAndNotify(n);
        for (auto& d : add) AddDevice(d);
        { std::lock_guard l(cfgMu_); applied_ = desired; }
        if (storage_) { CFDictionaryRef p = CreateConfigPlist(desired); if (!storage_->WriteCustom(DAF_STORAGE_CONFIG_KEY, p)) DAF_ERR("failed to persist config"); CFRelease(p); }
        NotifyPropertyChanged(DAF_PROP_CONFIG);
        DAF_LOG("config applied: %zu mics (-%zu +%zu)", desired.size(), rem.size(), add.size());
    }
    CFPropertyListRef CopyVersion() const {
        CFMutableDictionaryRef d = NewDict(); const bool shm = state_->shm.base != nullptr;
        PutInt(d, DAF_KEY_PROTOCOL, DAF_PROTOCOL_VERSION); PutStr(d, DAF_KEY_VERSION, ver_); PutStr(d, DAF_KEY_BUILD, build_);
        PutStr(d, DAF_KEY_TRANSPORT, shm ? DAF_TRANSPORT_SHM : DAF_TRANSPORT_FEEDER);
        if (shm) { PutStr(d, DAF_KEY_SHM_NAME, daf_shm_name()); PutStr(d, DAF_KEY_SHM_GENERATION, std::to_string(state_->shmGeneration)); }
        return d;
    }
    CFPropertyListRef CopyStatus() const {
        daf_vring_stats st = {}; if (state_->vring) daf_vring_get_stats(state_->vring, &st);
        std::map<uint32_t, std::shared_ptr<DAFDevice>> mics; { std::lock_guard l(devMu_); mics = mics_; }
        CFMutableArrayRef arr = NewArr();
        for (const auto& [slot, dev] : mics) {
            if (slot >= DAF_MAX_SLOTS) continue;
            CFMutableDictionaryRef e = NewDict();
            PutInt(e, DAF_KEY_SLOT, slot); PutBool(e, DAF_KEY_RUNNING, dev->GetIsRunning());
            PutInt(e, DAF_KEY_READ_FRAMES, int64_t(st.read_frames[slot]));
            PutInt(e, DAF_KEY_GAP_FRAMES, int64_t(st.gap_frames[slot]));
            PutInt(e, DAF_KEY_GAP_FRAMES_WHILE_FEEDING, int64_t(st.gap_frames_while_feeding[slot]));
            CFMutableArrayRef cls = NewArr(); const auto run = dev->GetRunningClientIDs();
            for (const auto& c : dev->GetClients()) {
                if (!run.count(c->GetClientID())) continue;
                CFMutableDictionaryRef cd = NewDict();
                PutInt(cd, DAF_KEY_PID, c->GetProcessID()); PutStr(cd, DAF_KEY_BUNDLE_ID, c->GetBundleID()); ArrPush(cls, cd);
            }
            Put(e, DAF_KEY_CLIENTS, cls, true); ArrPush(arr, e);
        }
        CFMutableDictionaryRef d = NewDict();
        PutBool(d, DAF_KEY_FEEDER_RUNNING, st.feeder_running != 0); PutInt(d, DAF_KEY_FRAMES_WRITTEN, int64_t(st.frames_written));
        Put(d, DAF_KEY_MICS, arr, true); return d;
    }
    const std::shared_ptr<SharedState> state_; dispatch_queue_t queue_ = nullptr; std::shared_ptr<aspl::Storage> storage_;
    mutable std::mutex cfgMu_, devMu_; Config desired_, applied_;
    std::shared_ptr<DAFDevice> feeder_; std::map<uint32_t, std::shared_ptr<DAFDevice>> mics_; std::string ver_, build_;
};

struct Handler : aspl::DriverRequestHandler {
    std::shared_ptr<DAFPlugin> plugin; std::shared_ptr<aspl::Storage> storage;
    Handler(std::shared_ptr<DAFPlugin> p, std::shared_ptr<aspl::Storage> s) : plugin(std::move(p)), storage(std::move(s)) {}
    OSStatus OnInitialize() override { plugin->Start(storage); return kAudioHardwareNoError; }
};

std::shared_ptr<aspl::Driver> CreateDriver() {
    auto ctx = std::make_shared<aspl::Context>(std::make_shared<aspl::Tracer>(DAF_DRIVER_TRACE ? aspl::Tracer::Mode::Syslog : aspl::Tracer::Mode::Noop));
    auto st = std::make_shared<SharedState>();
    mach_timebase_info_data_t tb = {}; mach_timebase_info(&tb);
    daf_clock_init(&st->clock, mach_absolute_time(), tb.numer, tb.denom, DAF_SAMPLE_RATE, DAF_ZERO_TIMESTAMP_PERIOD);
    arc4random_buf(&st->shmGeneration, sizeof(st->shmGeneration));
    if (const int err = daf_shm_create(&st->clock, DAF_SAMPLE_RATE, st->shmGeneration, &st->shm); err == 0) {
        st->vring = daf_shm_vring(&st->shm); DAF_LOG("shared memory ring %{public}s ready", daf_shm_name());
    } else {
        DAF_ERR("shared memory unavailable (errno %d), using the feeder device", err);
        if (!(st->vring = daf_vring_create())) DAF_ERR("failed to allocate loopback ring");
    }
    auto plugin = std::make_shared<DAFPlugin>(ctx, st);
    auto storage = std::make_shared<aspl::Storage>(ctx);
    auto drv = std::make_shared<aspl::Driver>(ctx, plugin, storage);
    drv->SetDriverHandler(std::make_shared<Handler>(plugin, storage));
    return drv;
}
} // namespace
} // namespace daf

extern "C" __attribute__((visibility("default"))) void* DAF_Create(CFAllocatorRef, CFUUIDRef typeUUID) {
    if (!CFEqual(typeUUID, kAudioServerPlugInTypeUUID)) return nullptr;
    static std::shared_ptr<aspl::Driver> drv = daf::CreateDriver();
    return drv->GetReference();
}
