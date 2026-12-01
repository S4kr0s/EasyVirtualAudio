// Loads the built driver bundle in-process with a fake HAL host and exercises it end to end:
// device set, custom properties, config diffing, persistence, and feeder -> mic loopback IO.
// Runs without installing anything:  make driver-test
#include "daf_protocol.h"
#include "daf_shm.h"

#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <dlfcn.h>
#include <sys/mman.h>
#include <mach/mach_time.h>

#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

namespace {

int gFailures = 0;

#define CHECK(cond, ...)                                                                        \
    do {                                                                                        \
        if (!(cond)) {                                                                          \
            gFailures++;                                                                        \
            std::printf("FAIL %s:%d: %s — ", __FILE__, __LINE__, #cond);                      \
            std::printf(__VA_ARGS__);                                                           \
            std::printf("\n");                                                                  \
        }                                                                                       \
    } while (0)

// ---------------------------------------------------------------- fake host

std::mutex gHostMutex;
CFMutableDictionaryRef gStorage = nullptr;
std::vector<AudioObjectPropertySelector> gChanged;

OSStatus HostPropertiesChanged(AudioServerPlugInHostRef, AudioObjectID, UInt32 n,
    const AudioObjectPropertyAddress* addrs)
{
    std::lock_guard lock(gHostMutex);
    for (UInt32 i = 0; i < n; i++) {
        gChanged.push_back(addrs[i].mSelector);
    }
    return 0;
}

OSStatus HostCopyFromStorage(AudioServerPlugInHostRef, CFStringRef key, CFPropertyListRef* out)
{
    std::lock_guard lock(gHostMutex);
    CFPropertyListRef value = CFDictionaryGetValue(gStorage, key);
    *out = value ? CFRetain(value) : nullptr;
    return 0;
}

OSStatus HostWriteToStorage(AudioServerPlugInHostRef, CFStringRef key, CFPropertyListRef value)
{
    std::lock_guard lock(gHostMutex);
    CFDictionarySetValue(gStorage, key, value);
    return 0;
}

OSStatus HostDeleteFromStorage(AudioServerPlugInHostRef, CFStringRef key)
{
    std::lock_guard lock(gHostMutex);
    CFDictionaryRemoveValue(gStorage, key);
    return 0;
}

struct PendingChange
{
    AudioObjectID device;
    UInt64 action;
    void* info;
};
std::vector<PendingChange> gPending;

OSStatus HostRequestConfigChange(AudioServerPlugInHostRef, AudioObjectID device, UInt64 action,
    void* info)
{
    std::lock_guard lock(gHostMutex);
    gPending.push_back({device, action, info});
    return 0;
}

AudioServerPlugInHostInterface gHost = {
    HostPropertiesChanged,
    HostCopyFromStorage,
    HostWriteToStorage,
    HostDeleteFromStorage,
    HostRequestConfigChange,
};

// ---------------------------------------------------------------- driver access

AudioServerPlugInDriverRef gDriver = nullptr;

AudioServerPlugInDriverInterface& D()
{
    return **gDriver;
}

void DrainConfigChanges()
{
    std::vector<PendingChange> pending;
    {
        std::lock_guard lock(gHostMutex);
        pending.swap(gPending);
    }
    for (auto& p : pending) {
        D().PerformDeviceConfigurationChange(gDriver, p.device, p.action, p.info);
    }
}

AudioObjectPropertyAddress Addr(AudioObjectPropertySelector sel,
    AudioObjectPropertyScope scope = kAudioObjectPropertyScopeGlobal)
{
    return {sel, scope, kAudioObjectPropertyElementMain};
}

template <class T>
T Get(AudioObjectID obj, AudioObjectPropertySelector sel,
    AudioObjectPropertyScope scope = kAudioObjectPropertyScopeGlobal)
{
    T value{};
    auto addr = Addr(sel, scope);
    UInt32 size = sizeof(T);
    OSStatus st = D().GetPropertyData(gDriver, obj, 0, &addr, 0, nullptr, size, &size, &value);
    CHECK(st == 0, "GetPropertyData(obj=%u, sel=0x%x) -> %d", obj, sel, int(st));
    return value;
}

std::vector<AudioObjectID> GetIDs(AudioObjectID obj, AudioObjectPropertySelector sel,
    AudioObjectPropertyScope scope = kAudioObjectPropertyScopeGlobal)
{
    auto addr = Addr(sel, scope);
    UInt32 size = 0;
    D().GetPropertyDataSize(gDriver, obj, 0, &addr, 0, nullptr, &size);
    std::vector<AudioObjectID> ids(size / sizeof(AudioObjectID));
    D().GetPropertyData(gDriver, obj, 0, &addr, 0, nullptr, size, &size, ids.data());
    ids.resize(size / sizeof(AudioObjectID));
    return ids;
}

std::string CFToString(CFStringRef s)
{
    if (!s) {
        return "";
    }
    char buf[512] = {};
    CFStringGetCString(s, buf, sizeof(buf), kCFStringEncodingUTF8);
    return buf;
}

std::string GetString(AudioObjectID obj, AudioObjectPropertySelector sel)
{
    CFStringRef s = Get<CFStringRef>(obj, sel);
    std::string r = CFToString(s);
    if (s) {
        CFRelease(s);
    }
    return r;
}

CFPropertyListRef GetPlist(AudioObjectPropertySelector sel)
{
    return Get<CFPropertyListRef>(kAudioObjectPlugInObject, sel);
}

OSStatus SetPlist(AudioObjectPropertySelector sel, CFPropertyListRef value)
{
    auto addr = Addr(sel);
    return D().SetPropertyData(
        gDriver, kAudioObjectPlugInObject, 0, &addr, 0, nullptr, sizeof(value), &value);
}

CFDictionaryRef MakeConfig(const std::vector<std::pair<int, std::string>>& mics)
{
    CFMutableArrayRef arr = CFArrayCreateMutable(nullptr, 0, &kCFTypeArrayCallBacks);
    for (auto& [slot, name] : mics) {
        CFMutableDictionaryRef m = CFDictionaryCreateMutable(
            nullptr, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
        CFNumberRef n = CFNumberCreate(nullptr, kCFNumberIntType, &slot);
        CFStringRef s = CFStringCreateWithCString(nullptr, name.c_str(), kCFStringEncodingUTF8);
        CFDictionarySetValue(m, CFSTR(DAF_KEY_SLOT), n);
        CFDictionarySetValue(m, CFSTR(DAF_KEY_NAME), s);
        CFRelease(n);
        CFRelease(s);
        CFArrayAppendValue(arr, m);
        CFRelease(m);
    }
    CFMutableDictionaryRef d = CFDictionaryCreateMutable(
        nullptr, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    int v = DAF_CONFIG_SCHEMA;
    CFNumberRef vn = CFNumberCreate(nullptr, kCFNumberIntType, &v);
    CFDictionarySetValue(d, CFSTR(DAF_KEY_SCHEMA), vn);
    CFDictionarySetValue(d, CFSTR(DAF_KEY_MICS), arr);
    CFRelease(vn);
    CFRelease(arr);
    return d;
}

struct DeviceInfo
{
    AudioObjectID id;
    std::string uid, name;
    bool hidden;
};

std::vector<DeviceInfo> Devices()
{
    std::vector<DeviceInfo> out;
    for (AudioObjectID id : GetIDs(kAudioObjectPlugInObject, kAudioPlugInPropertyDeviceList)) {
        out.push_back({id,
            GetString(id, kAudioDevicePropertyDeviceUID),
            GetString(id, kAudioObjectPropertyName),
            Get<UInt32>(id, kAudioDevicePropertyIsHidden) != 0});
    }
    return out;
}

const DeviceInfo* FindUID(const std::vector<DeviceInfo>& devs, const std::string& uid)
{
    for (auto& d : devs) {
        if (d.uid == uid) {
            return &d;
        }
    }
    return nullptr;
}

std::string MicUID(int slot)
{
    return std::string(DAF_MIC_UID_PREFIX) + std::to_string(slot);
}

void WaitForApply()
{
    std::this_thread::sleep_for(std::chrono::milliseconds(150));
    DrainConfigChanges();
}

// ---------------------------------------------------------------- IO helpers

AudioServerPlugInIOCycleInfo Cycle(Float64 sampleTime, UInt32 frames)
{
    AudioServerPlugInIOCycleInfo c = {};
    c.mNominalIOBufferFrameSize = frames;
    c.mInputTime.mSampleTime = sampleTime;
    c.mInputTime.mFlags = kAudioTimeStampSampleTimeValid;
    c.mOutputTime.mSampleTime = sampleTime;
    c.mOutputTime.mFlags = kAudioTimeStampSampleTimeValid;
    return c;
}

OSStatus DoIO(AudioObjectID dev, UInt32 client, UInt32 op, UInt32 frames, Float64 t, void* buf)
{
    AudioObjectID stream = GetIDs(dev, kAudioDevicePropertyStreams)[0];
    auto cycle = Cycle(t, frames);
    Boolean willDo = false, inPlace = false;
    D().WillDoIOOperation(gDriver, dev, client, op, &willDo, &inPlace);
    CHECK(willDo, "device %u should do op %u", dev, op);
    D().BeginIOOperation(gDriver, dev, client, op, frames, &cycle);
    OSStatus st = D().DoIOOperation(gDriver, dev, stream, client, op, frames, &cycle, buf, nullptr);
    D().EndIOOperation(gDriver, dev, client, op, frames, &cycle);
    return st;
}

void AddClient(AudioObjectID dev, UInt32 clientID, pid_t pid, CFStringRef bundle)
{
    AudioServerPlugInClientInfo info = {clientID, pid, true, bundle};
    CHECK(D().AddDeviceClient(gDriver, dev, &info) == 0, "AddDeviceClient");
}

} // namespace

int main(int argc, char** argv)
{
    const char* bundlePath = argc > 1 ? argv[1] : "build/EasyVirtualAudio.driver";
    std::string exe = std::string(bundlePath) + "/Contents/MacOS/EasyVirtualAudio";

    // Never touch the live driver's shared-memory segment.
    setenv("DAF_SHM_NAME", "/daf.ring.test", 1);
    shm_unlink("/daf.ring.test");

    void* handle = dlopen(exe.c_str(), RTLD_NOW | RTLD_LOCAL);
    if (!handle) {
        std::printf("dlopen failed: %s\n", dlerror());
        return 1;
    }

    // CFBundle lookups by identifier (used for 'dafV') need the bundle registered.
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(
        nullptr, (const UInt8*)bundlePath, (CFIndex)strlen(bundlePath), true);
    CFBundleRef bundle = CFBundleCreate(nullptr, url);
    CFRelease(url);
    CHECK(bundle != nullptr, "bundle at %s", bundlePath);
    using Factory = void* (*)(CFAllocatorRef, CFUUIDRef);
    auto factory = (Factory)dlsym(handle, "DAF_Create");
    CHECK(factory != nullptr, "DAF_Create exported");
    CHECK(factory(nullptr, CFUUIDGetConstantUUIDWithBytes(nullptr, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16)) == nullptr,
        "rejects wrong type");

    gDriver = (AudioServerPlugInDriverRef)factory(nullptr, kAudioServerPlugInTypeUUID);
    CHECK(gDriver != nullptr, "factory returns driver");

    gStorage = CFDictionaryCreateMutable(
        nullptr, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    AudioServerPlugInHostRef host = &gHost;
    CHECK(D().Initialize(gDriver, host) == 0, "Initialize");
    DrainConfigChanges();

    // ---- initial device set: hidden feeder + default mic 0
    auto devs = Devices();
    CHECK(devs.size() == 2, "expected 2 devices, got %zu", devs.size());
    const DeviceInfo* feeder = FindUID(devs, DAF_FEEDER_UID);
    const DeviceInfo* mic0 = FindUID(devs, MicUID(0));
    CHECK(feeder && feeder->hidden, "feeder present and hidden");
    CHECK(mic0 && !mic0->hidden && mic0->name == "Virtual Mic 1", "mic 0 default");
    if (!feeder || !mic0) {
        return 1;
    }
    const AudioObjectID feederID = feeder->id;
    const AudioObjectID mic0ID = mic0->id;

    // ---- formats and clock
    for (auto& d : devs) {
        const bool isFeeder = d.id == feederID;
        auto inStreams = GetIDs(d.id, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput);
        auto outStreams = GetIDs(d.id, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput);
        CHECK(inStreams.size() == (isFeeder ? 0u : 1u), "%s input streams", d.uid.c_str());
        CHECK(outStreams.size() == (isFeeder ? 1u : 0u), "%s output streams", d.uid.c_str());
        AudioObjectID s = isFeeder ? outStreams[0] : inStreams[0];
        auto fmt = Get<AudioStreamBasicDescription>(s, kAudioStreamPropertyVirtualFormat);
        CHECK(fmt.mSampleRate == 48000, "rate");
        CHECK(fmt.mChannelsPerFrame == (isFeeder ? 16u : 2u), "channels %u", fmt.mChannelsPerFrame);
        CHECK(fmt.mFormatFlags & kAudioFormatFlagIsFloat, "float");
        CHECK(fmt.mBitsPerChannel == 32, "32 bit");
        CHECK(Get<UInt32>(d.id, kAudioDevicePropertyClockDomain) == DAF_CLOCK_DOMAIN, "clock domain");
        CHECK(Get<UInt32>(d.id, kAudioDevicePropertyTransportType) == kAudioDeviceTransportTypeVirtual,
            "transport");
        auto addr = Addr(kAudioDevicePropertyAvailableNominalSampleRates);
        UInt32 size = 0;
        D().GetPropertyDataSize(gDriver, d.id, 0, &addr, 0, nullptr, &size);
        CHECK(size == sizeof(AudioValueRange), "exactly one available rate");
        // Setting another rate must fail.
        Float64 rate = 44100;
        auto rateAddr = Addr(kAudioDevicePropertyNominalSampleRate);
        OSStatus st = D().SetPropertyData(gDriver, d.id, 0, &rateAddr, 0, nullptr, sizeof(rate), &rate);
        DrainConfigChanges();
        CHECK(st != 0 || Get<Float64>(d.id, kAudioDevicePropertyNominalSampleRate) == 48000,
            "rate stays locked at 48k");
        CHECK(Get<UInt32>(d.id, kAudioDevicePropertyDeviceCanBeDefaultDevice, kAudioObjectPropertyScopeInput) ==
                  (isFeeder ? 0u : 1u) ||
                  isFeeder,
            "mic can be default input");
    }

    // ---- version property
    {
        CFPropertyListRef v = GetPlist(DAF_PROP_VERSION);
        CHECK(v && CFGetTypeID(v) == CFDictionaryGetTypeID(), "dafV dict");
        if (v) {
            int proto = 0;
            CFNumberGetValue((CFNumberRef)CFDictionaryGetValue((CFDictionaryRef)v, CFSTR(DAF_KEY_PROTOCOL)),
                kCFNumberIntType, &proto);
            CHECK(proto == DAF_PROTOCOL_VERSION, "protocol");
            std::printf("dafV version=%s build=%s\n",
                CFToString((CFStringRef)CFDictionaryGetValue((CFDictionaryRef)v, CFSTR(DAF_KEY_VERSION))).c_str(),
                CFToString((CFStringRef)CFDictionaryGetValue((CFDictionaryRef)v, CFSTR(DAF_KEY_BUILD))).c_str());
            CFRelease(v);
        }
    }

    // ---- shared-memory transport
    daf_shm_mapping shm = {};
    {
        CHECK(daf_shm_open(&shm) == 0, "shared memory segment opens and validates");
        CFPropertyListRef v = GetPlist(DAF_PROP_VERSION);
        if (v) {
            auto d = (CFDictionaryRef)v;
            CHECK(CFToString((CFStringRef)CFDictionaryGetValue(d, CFSTR(DAF_KEY_TRANSPORT))) == DAF_TRANSPORT_SHM,
                "dafV transport is shm");
            if (shm.base) {
                const std::string gen = CFToString((CFStringRef)CFDictionaryGetValue(d, CFSTR(DAF_KEY_SHM_GENERATION)));
                CHECK(gen == std::to_string(daf_shm_header_of(&shm)->generation), "generation matches");
            }
            CFRelease(v);
        }
        if (shm.base) {
            const daf_shm_header* h = daf_shm_header_of(&shm);
            mach_timebase_info_data_t tb = {};
            mach_timebase_info(&tb);
            const double expectedTpf = 1e9 * tb.denom / tb.numer / 48000.0;
            CHECK(h->ticks_per_frame == expectedTpf && h->period == DAF_ZERO_TIMESTAMP_PERIOD &&
                      h->sample_rate == 48000 && h->anchor_host <= mach_absolute_time(),
                "header carries the plug-in clock");
        }
    }

    // ---- custom property info list advertises all three
    {
        auto addr = Addr(kAudioObjectPropertyCustomPropertyInfoList);
        UInt32 size = 0;
        D().GetPropertyDataSize(gDriver, kAudioObjectPlugInObject, 0, &addr, 0, nullptr, &size);
        CHECK(size == 3 * sizeof(AudioServerPlugInCustomPropertyInfo), "3 custom props, size=%u", size);
    }

    // ---- invalid configs are rejected
    {
        auto bad1 = MakeConfig({{0, "A"}, {0, "B"}});
        CHECK(SetPlist(DAF_PROP_CONFIG, bad1) != 0, "duplicate slot rejected");
        CFRelease(bad1);
        auto bad2 = MakeConfig({{9, "A"}});
        CHECK(SetPlist(DAF_PROP_CONFIG, bad2) != 0, "slot out of range rejected");
        CFRelease(bad2);
        auto bad3 = MakeConfig({{1, "Same"}, {2, "Same"}});
        CHECK(SetPlist(DAF_PROP_CONFIG, bad3) != 0, "duplicate name rejected");
        CFRelease(bad3);
        auto bad4 = MakeConfig({{1, ""}});
        CHECK(SetPlist(DAF_PROP_CONFIG, bad4) != 0, "empty name rejected");
        CFRelease(bad4);
        CHECK(SetPlist(DAF_PROP_CONFIG, CFSTR("nope")) != 0, "wrong type rejected");
        WaitForApply();
        CHECK(Devices().size() == 2, "device set unchanged after bad configs");
    }

    // ---- diff apply: rename slot 0, add 2 and 5
    {
        auto cfg = MakeConfig({{0, "Voice"}, {2, "Synth"}, {5, "Room"}});
        CHECK(SetPlist(DAF_PROP_CONFIG, cfg) == 0, "valid config accepted");
        CFRelease(cfg);
        WaitForApply();
        devs = Devices();
        CHECK(devs.size() == 4, "4 devices after add, got %zu", devs.size());
        auto* m0 = FindUID(devs, MicUID(0));
        CHECK(m0 && m0->id == mic0ID && m0->name == "Voice", "slot 0 renamed in place");
        CHECK(FindUID(devs, MicUID(2)) && FindUID(devs, MicUID(2))->name == "Synth", "slot 2 added");
        CHECK(FindUID(devs, MicUID(5)) && FindUID(devs, MicUID(5))->name == "Room", "slot 5 added");
        CHECK(FindUID(devs, DAF_FEEDER_UID)->id == feederID, "feeder untouched");

        // Persisted to host storage.
        CFPropertyListRef stored = nullptr;
        HostCopyFromStorage(nullptr, CFSTR(DAF_STORAGE_CONFIG_KEY), &stored);
        CHECK(stored != nullptr, "config persisted");
        if (stored) {
            CFArrayRef mics = (CFArrayRef)CFDictionaryGetValue((CFDictionaryRef)stored, CFSTR(DAF_KEY_MICS));
            CHECK(mics && CFArrayGetCount(mics) == 3, "persisted 3 mics");
            CFRelease(stored);
        }
        // Change notification sent.
        bool notified = false;
        {
            std::lock_guard lock(gHostMutex);
            for (auto s : gChanged) {
                notified |= (s == DAF_PROP_CONFIG);
            }
        }
        CHECK(notified, "dafC change notified");
    }

    // ---- loopback IO: feeder -> mic slots
    {
        devs = Devices();
        const AudioObjectID mic2ID = FindUID(devs, MicUID(2))->id;
        AddClient(mic0ID, 9, 999, CFSTR("com.example.idle")); // registered, never starts IO
        AddClient(feederID, 1, 4242, CFSTR("de.sakros.EasyVirtualAudio"));
        AddClient(mic0ID, 2, 777, CFSTR("com.hnc.Discord"));
        AddClient(mic2ID, 3, 777, CFSTR("com.hnc.Discord"));
        CHECK(D().StartIO(gDriver, feederID, 1) == 0, "start feeder");
        CHECK(D().StartIO(gDriver, mic0ID, 2) == 0, "start mic0");
        CHECK(D().StartIO(gDriver, mic2ID, 3) == 0, "start mic2");

        // Zero timestamps identical for all devices (shared clock).
        Float64 st1 = 0, st2 = 0;
        UInt64 ht1 = 0, ht2 = 0, seed = 0;
        D().GetZeroTimeStamp(gDriver, feederID, 1, &st1, &ht1, &seed);
        D().GetZeroTimeStamp(gDriver, mic0ID, 2, &st2, &ht2, &seed);
        CHECK(ht1 == ht2 && st1 == st2, "shared timeline (%f/%llu vs %f/%llu)", st1, ht1, st2, ht2);
        CHECK(ht1 <= mach_absolute_time(), "zero timestamp not in the future");

        const UInt32 frames = 512;
        const Float64 t0 = 1000000.0; // arbitrary, wraps the ring several times
        std::vector<float> feed(frames * 16);
        for (UInt32 f = 0; f < frames; f++) {
            for (UInt32 c = 0; c < 16; c++) {
                feed[f * 16 + c] = float(c) * 0.01f + float(f) * 1e-5f;
            }
        }
        CHECK(DoIO(feederID, 1, kAudioServerPlugInIOOperationWriteMix, frames, t0, feed.data()) == 0, "write");

        std::vector<float> out(frames * 2, -1.0f);
        DoIO(mic0ID, 2, kAudioServerPlugInIOOperationReadInput, frames, t0, out.data());
        bool ok0 = true;
        for (UInt32 f = 0; f < frames; f++) {
            ok0 &= out[f * 2] == feed[f * 16 + 0] && out[f * 2 + 1] == feed[f * 16 + 1];
        }
        CHECK(ok0, "mic0 receives feeder channels 1/2");

        DoIO(mic2ID, 3, kAudioServerPlugInIOOperationReadInput, frames, t0 + 100, out.data());
        bool ok2 = true;
        for (UInt32 f = 0; f < frames - 100; f++) {
            ok2 &= out[f * 2] == feed[(f + 100) * 16 + 4] && out[f * 2 + 1] == feed[(f + 100) * 16 + 5];
        }
        for (UInt32 f = frames - 100; f < frames; f++) {
            ok2 &= out[f * 2] == 0.0f && out[f * 2 + 1] == 0.0f; // never written -> silence
        }
        CHECK(ok2, "mic2 receives channels 5/6 at offset, silence past the written range");

        // The app's path: write through a separate mapping of the shared segment, read on the mic.
        if (shm.base) {
            const Float64 t1 = 5000000.0;
            std::vector<float> app(frames * 16);
            for (UInt32 f = 0; f < frames; f++) {
                for (UInt32 c = 0; c < 16; c++) {
                    app[f * 16 + c] = 0.25f + float(c) * 0.001f + float(f) * 1e-6f;
                }
            }
            daf_vring_write(daf_shm_vring(&shm), int64_t(t1), app.data(), frames);
            DoIO(mic0ID, 2, kAudioServerPlugInIOOperationReadInput, frames, t1, out.data());
            bool okShm = true;
            for (UInt32 f = 0; f < frames; f++) {
                okShm &= out[f * 2] == app[f * 16] && out[f * 2 + 1] == app[f * 16 + 1];
            }
            CHECK(okShm, "audio written through shared memory reaches the mic");
        }

        // Stale data after a full ring lap must not be returned.
        DoIO(mic0ID, 2, kAudioServerPlugInIOOperationReadInput, frames, t0 + Float64(DAF_VRING_FRAMES), out.data());
        bool silent = true;
        for (float v : out) {
            silent &= v == 0.0f;
        }
        CHECK(silent, "lapped frames read as silence");

        // Status reflects clients and gaps.
        CFPropertyListRef s = GetPlist(DAF_PROP_STATUS);
        CHECK(s != nullptr, "dafS");
        if (s) {
            CFBooleanRef running = (CFBooleanRef)CFDictionaryGetValue((CFDictionaryRef)s, CFSTR(DAF_KEY_FEEDER_RUNNING));
            CHECK(running == kCFBooleanTrue, "feederRunning");
            CFArrayRef mics = (CFArrayRef)CFDictionaryGetValue((CFDictionaryRef)s, CFSTR(DAF_KEY_MICS));
            CHECK(mics && CFArrayGetCount(mics) == 3, "status lists 3 mics");
            if (mics && CFArrayGetCount(mics) == 3) {
                CFDictionaryRef m0 = (CFDictionaryRef)CFArrayGetValueAtIndex(mics, 0);
                CFArrayRef clients = (CFArrayRef)CFDictionaryGetValue(m0, CFSTR(DAF_KEY_CLIENTS));
                CHECK(clients && CFArrayGetCount(clients) == 1, "mic0 lists only the client doing IO");
                long long gaps = 0;
                CFNumberGetValue((CFNumberRef)CFDictionaryGetValue(m0, CFSTR(DAF_KEY_GAP_FRAMES)),
                    kCFNumberLongLongType, &gaps);
                CHECK(gaps == frames, "mic0 counted %u gap frames (got %lld)", frames, gaps);
            }
            CFRelease(s);
        }

        D().StopIO(gDriver, mic2ID, 3);
        D().StopIO(gDriver, mic0ID, 2);
        D().StopIO(gDriver, feederID, 1);
    }

    // ---- remove slot 2 while slot 0 stays
    {
        auto cfg = MakeConfig({{0, "Voice"}, {5, "Room"}});
        CHECK(SetPlist(DAF_PROP_CONFIG, cfg) == 0, "remove accepted");
        CFRelease(cfg);
        WaitForApply();
        devs = Devices();
        CHECK(devs.size() == 3, "3 devices after removal, got %zu", devs.size());
        CHECK(FindUID(devs, MicUID(2)) == nullptr, "slot 2 removed");
        CHECK(FindUID(devs, MicUID(0)) && FindUID(devs, MicUID(0))->id == mic0ID, "slot 0 kept its ID");
    }

    // ---- zero mics is allowed
    {
        auto cfg = MakeConfig({});
        CHECK(SetPlist(DAF_PROP_CONFIG, cfg) == 0, "empty config accepted");
        CFRelease(cfg);
        WaitForApply();
        CHECK(Devices().size() == 1, "only the feeder remains");
    }

    daf_shm_unmap(&shm);
    shm_unlink("/daf.ring.test");
    std::printf(gFailures ? "driver harness: %d FAILURES\n" : "driver harness: all checks passed\n", gFailures);
    return gFailures ? 1 : 0;
}
