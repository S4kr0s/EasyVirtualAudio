#include "PlistUtil.hpp"

#include "daf_protocol.h"

#include <algorithm>
#include <cstring>
#include <set>

namespace daf {
namespace {

CFTypeRef DictGet(CFDictionaryRef dict, const char* key)
{
    CFStringRef cfKey = CFStringCreateWithCString(nullptr, key, kCFStringEncodingUTF8);
    if (!cfKey) return nullptr;
    CFTypeRef value = CFDictionaryGetValue(dict, cfKey);
    CFRelease(cfKey);
    return value;
}

std::optional<int64_t> NumberFromCF(CFTypeRef value)
{
    int64_t result = 0;
    if (!value || CFGetTypeID(value) != CFNumberGetTypeID() ||
        !CFNumberGetValue((CFNumberRef)value, kCFNumberSInt64Type, &result)) {
        return std::nullopt;
    }
    return result;
}

} // namespace

std::optional<std::string> StringFromCF(CFStringRef value)
{
    if (!value || CFGetTypeID(value) != CFStringGetTypeID()) return std::nullopt;
    const CFIndex maxBytes = CFStringGetMaximumSizeForEncoding(CFStringGetLength(value), kCFStringEncodingUTF8) + 1;
    if (maxBytes <= 0 || maxBytes > 4096) return std::nullopt;
    std::string buf(size_t(maxBytes), '\0');
    if (!CFStringGetCString(value, buf.data(), maxBytes, kCFStringEncodingUTF8)) return std::nullopt;
    buf.resize(strlen(buf.c_str()));
    return buf;
}

CFStringRef CreateCFString(const std::string& value)
{
    CFStringRef result = CFStringCreateWithCString(nullptr, value.c_str(), kCFStringEncodingUTF8);
    return result ? result : (CFStringRef)CFRetain(CFSTR(""));
}

void DictSetValue(CFMutableDictionaryRef dict, const char* key, CFTypeRef value)
{
    if (CFStringRef cfKey = CFStringCreateWithCString(nullptr, key, kCFStringEncodingUTF8)) {
        CFDictionarySetValue(dict, cfKey, value);
        CFRelease(cfKey);
    }
}

void DictSetString(CFMutableDictionaryRef dict, const char* key, const std::string& value)
{
    CFStringRef cfValue = CreateCFString(value);
    DictSetValue(dict, key, cfValue);
    CFRelease(cfValue);
}

void DictSetInt(CFMutableDictionaryRef dict, const char* key, int64_t value)
{
    CFNumberRef cfValue = CFNumberCreate(nullptr, kCFNumberSInt64Type, &value);
    DictSetValue(dict, key, cfValue);
    CFRelease(cfValue);
}

void DictSetBool(CFMutableDictionaryRef dict, const char* key, bool value)
{
    DictSetValue(dict, key, value ? kCFBooleanTrue : kCFBooleanFalse);
}

std::string DefaultMicName(uint32_t slot) { return std::string(DAF_DEFAULT_MIC_NAME_PREFIX) + std::to_string(slot + 1); }
Config DefaultConfig() { return {MicConfig{0, DefaultMicName(0)}}; }

std::optional<Config> ParseConfig(CFPropertyListRef plist, std::string* error)
{
    auto fail = [error](const char* msg) -> std::optional<Config> {
        if (error) *error = msg;
        return std::nullopt;
    };
    if (!plist || CFGetTypeID(plist) != CFDictionaryGetTypeID()) return fail("config is not a dictionary");
    auto dict = (CFDictionaryRef)plist;
    if (NumberFromCF(DictGet(dict, DAF_KEY_SCHEMA)) != DAF_CONFIG_SCHEMA) return fail("unsupported config schema");
    CFTypeRef micsVal = DictGet(dict, DAF_KEY_MICS);
    if (!micsVal || CFGetTypeID(micsVal) != CFArrayGetTypeID()) return fail("mics is not an array");

    auto mics = (CFArrayRef)micsVal;
    const CFIndex count = CFArrayGetCount(mics);
    if (count < 0 || count > DAF_MAX_SLOTS) return fail("too many mics");

    Config config;
    std::set<uint32_t> slots;
    std::set<std::string> names;
    for (CFIndex i = 0; i < count; i++) {
        CFTypeRef entry = CFArrayGetValueAtIndex(mics, i);
        if (!entry || CFGetTypeID(entry) != CFDictionaryGetTypeID()) return fail("mic entry is not a dictionary");
        const auto slot = NumberFromCF(DictGet((CFDictionaryRef)entry, DAF_KEY_SLOT));
        if (!slot || *slot < 0 || *slot >= DAF_MAX_SLOTS) return fail("invalid slot");
        const auto name = StringFromCF((CFStringRef)DictGet((CFDictionaryRef)entry, DAF_KEY_NAME));
        if (!name || name->empty() || name->size() > DAF_MAX_NAME_BYTES) return fail("invalid name");
        if (!slots.insert(uint32_t(*slot)).second) return fail("duplicate slot");
        if (!names.insert(*name).second) return fail("duplicate name");
        config.push_back(MicConfig{uint32_t(*slot), *name});
    }
    std::sort(config.begin(), config.end(), [](const MicConfig& a, const MicConfig& b) { return a.slot < b.slot; });
    return config;
}

CFDictionaryRef CreateConfigPlist(const Config& config)
{
    CFMutableArrayRef mics = CFArrayCreateMutable(nullptr, 0, &kCFTypeArrayCallBacks);
    for (const auto& mic : config) {
        CFMutableDictionaryRef entry = CFDictionaryCreateMutable(
            nullptr, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
        DictSetInt(entry, DAF_KEY_SLOT, mic.slot);
        DictSetString(entry, DAF_KEY_NAME, mic.name);
        CFArrayAppendValue(mics, entry);
        CFRelease(entry);
    }
    CFMutableDictionaryRef dict = CFDictionaryCreateMutable(
        nullptr, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    DictSetInt(dict, DAF_KEY_SCHEMA, DAF_CONFIG_SCHEMA);
    DictSetValue(dict, DAF_KEY_MICS, mics);
    CFRelease(mics);
    return dict;
}

} // namespace daf
