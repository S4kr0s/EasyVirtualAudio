// Parsing and building of the custom-property plists. Input comes from any HAL client,
// so everything is validated and nothing here may crash on malformed data.
#pragma once

#include <CoreFoundation/CoreFoundation.h>

#include <cstdint>
#include <optional>
#include <string>
#include <vector>

namespace daf {

struct MicConfig
{
    uint32_t slot = 0;
    std::string name;

    bool operator==(const MicConfig& other) const
    {
        return slot == other.slot && name == other.name;
    }
};

// Sorted by slot, slots unique in [0, DAF_MAX_SLOTS), names unique and non-empty.
using Config = std::vector<MicConfig>;

std::optional<Config> ParseConfig(CFPropertyListRef plist, std::string* error);
Config DefaultConfig();
std::string DefaultMicName(uint32_t slot);

// Returned objects are +1 (caller releases).
CFDictionaryRef CreateConfigPlist(const Config& config);

std::optional<std::string> StringFromCF(CFStringRef value);
CFStringRef CreateCFString(const std::string& value);
void DictSetValue(CFMutableDictionaryRef dict, const char* key, CFTypeRef value);
void DictSetString(CFMutableDictionaryRef dict, const char* key, const std::string& value);
void DictSetInt(CFMutableDictionaryRef dict, const char* key, int64_t value);
void DictSetBool(CFMutableDictionaryRef dict, const char* key, bool value);

} // namespace daf
