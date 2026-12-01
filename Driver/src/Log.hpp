// Non-realtime logging for the driver. Never call from IO paths.
#pragma once

#include <os/log.h>

namespace daf {

inline os_log_t DriverLog()
{
    static os_log_t log = os_log_create("de.sakros.EasyVirtualAudio.driver", "driver");
    return log;
}

} // namespace daf

#define DAF_LOG(fmt, ...) os_log(daf::DriverLog(), fmt, ##__VA_ARGS__)
#define DAF_LOG_ERROR(fmt, ...) os_log_error(daf::DriverLog(), fmt, ##__VA_ARGS__)
