#ifndef DAF_SHM_H
#define DAF_SHM_H
#include "daf_clock.h"
#include "daf_vring.h"
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

#define DAF_SHM_NAME "/daf.ring.v2"
#define DAF_SHM_MAGIC 0x44414652u
#define DAF_SHM_LAYOUT 2u
#define DAF_SHM_HEADER_BYTES 4096u

typedef struct {
    uint32_t magic, layout;
    uint64_t total_bytes, vring_bytes, generation, anchor_host;
    double ticks_per_frame;
    uint32_t period, sample_rate;
} daf_shm_header;

typedef struct { void *base; size_t bytes; } daf_shm_mapping;

const char *daf_shm_name(void);
size_t daf_shm_total_bytes(void);
daf_vring *daf_shm_vring(const daf_shm_mapping *m);
const daf_shm_header *daf_shm_header_of(const daf_shm_mapping *m);
int daf_shm_create(const daf_clock *clock, uint32_t sample_rate, uint64_t generation, daf_shm_mapping *out);
int daf_shm_open(daf_shm_mapping *out);
void daf_shm_unmap(daf_shm_mapping *m);

#ifdef __cplusplus
}
#endif
#endif
