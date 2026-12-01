// Shared-memory transport between the app and the driver.
//
// The driver creates the segment (world read/write, since it runs as _coreaudiod) and owns the
// clock; the app maps it and writes rendered audio straight into the loopback ring. That way the
// app never plays audio itself, so screen capture (which records what apps play) can't pick up
// the virtual mics.
//
// Layout: [daf_shm_header, padded to DAF_SHM_HEADER_BYTES][daf_vring]
#ifndef DAF_SHM_H
#define DAF_SHM_H

#include "daf_clock.h"
#include "daf_vring.h"

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define DAF_SHM_NAME "/daf.ring.v2" // max 31 characters on macOS
#define DAF_SHM_MAGIC 0x44414652u   // 'DAFR'
#define DAF_SHM_LAYOUT 1u
#define DAF_SHM_HEADER_BYTES 4096u

typedef struct {
    uint32_t magic; // written last; a mapping with the wrong magic is not ready
    uint32_t layout;
    uint64_t total_bytes;
    uint64_t vring_bytes;
    uint64_t generation; // random per driver load
    uint64_t anchor_host;
    double ticks_per_frame;
    uint32_t period;
    uint32_t sample_rate;
} daf_shm_header;

typedef struct {
    void *base;
    size_t bytes;
} daf_shm_mapping;

// DAF_SHM_NAME, unless the DAF_SHM_NAME environment variable overrides it (tests only, so an
// in-process test driver never replaces the live driver's segment).
const char *daf_shm_name(void);

size_t daf_shm_total_bytes(void);
daf_vring *daf_shm_vring(const daf_shm_mapping *m);
const daf_shm_header *daf_shm_header_of(const daf_shm_mapping *m);

// Driver: (re)creates the segment, initializes the ring and publishes the header.
// Returns 0 or an errno value.
int daf_shm_create(const daf_clock *clock, uint32_t sample_rate, uint64_t generation,
                   daf_shm_mapping *out);

// App: maps an existing segment read/write and validates it. Returns 0 or an errno value
// (EINVAL when the header doesn't match this build's layout).
int daf_shm_open(daf_shm_mapping *out);

void daf_shm_unmap(daf_shm_mapping *m);

#ifdef __cplusplus
}
#endif

#endif
