#include "daf_shm.h"
#include "daf_protocol.h"
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

static pthread_mutex_t g_umask_lock = PTHREAD_MUTEX_INITIALIZER;

const char *daf_shm_name(void) { const char *o = getenv("DAF_SHM_NAME"); return o && o[0] == '/' && strlen(o) <= 31 ? o : DAF_SHM_NAME; }
size_t daf_shm_total_bytes(void) { const size_t p = (size_t)getpagesize(); return DAF_SHM_HEADER_BYTES + (daf_vring_bytes() + p - 1) / p * p; }
daf_vring *daf_shm_vring(const daf_shm_mapping *m) { return (m && m->base) ? (daf_vring *)((char *)m->base + DAF_SHM_HEADER_BYTES) : NULL; }
const daf_shm_header *daf_shm_header_of(const daf_shm_mapping *m) { return (m && m->base) ? (const daf_shm_header *)m->base : NULL; }

static int map_fd(int fd, size_t bytes, void **out) {
    void *base = mmap(NULL, bytes, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    const int err = base == MAP_FAILED ? errno : 0; close(fd);
    *out = base == MAP_FAILED ? NULL : base;
    return err;
}

int daf_shm_create(const daf_clock *clock, uint32_t rate, uint64_t gen, daf_shm_mapping *out) {
    if (!clock || !out || !rate || !clock->period || !isfinite(clock->ticks_per_frame) || clock->ticks_per_frame <= 0.0) return EINVAL;
    const char *name = daf_shm_name(); const size_t bytes = daf_shm_total_bytes();
    shm_unlink(name);
    pthread_mutex_lock(&g_umask_lock);
    const mode_t old = umask(0);
    const int fd = shm_open(name, O_CREAT | O_EXCL | O_RDWR, 0666), open_err = errno;
    umask(old); pthread_mutex_unlock(&g_umask_lock);
    if (fd < 0) return open_err;
    if (ftruncate(fd, (off_t)bytes) != 0) { const int e = errno; close(fd); shm_unlink(name); return e; }
    void *base = NULL; const int err = map_fd(fd, bytes, &base);
    if (err) { shm_unlink(name); return err; }
    daf_shm_header *h = memset(base, 0, DAF_SHM_HEADER_BYTES);
    daf_vring_init_at((char *)base + DAF_SHM_HEADER_BYTES);
    *h = (daf_shm_header){0, DAF_SHM_LAYOUT, bytes, daf_vring_bytes(), gen, clock->anchor_host, clock->ticks_per_frame, clock->period, rate};
    atomic_store_explicit((_Atomic uint32_t *)&h->magic, DAF_SHM_MAGIC, memory_order_release);
    *out = (daf_shm_mapping){base, bytes};
    return 0;
}

int daf_shm_open(daf_shm_mapping *out) {
    if (!out) return EINVAL;
    const size_t bytes = daf_shm_total_bytes();
    const int fd = shm_open(daf_shm_name(), O_RDWR, 0);
    if (fd < 0) return errno;
    struct stat st;
    if (fstat(fd, &st) != 0 || st.st_size < 0 || (size_t)st.st_size < bytes) { close(fd); return EINVAL; }
    void *base = NULL; const int err = map_fd(fd, bytes, &base);
    if (err) return err;
    const daf_shm_header *h = base;
    if (atomic_load_explicit((_Atomic uint32_t *)&h->magic, memory_order_acquire) != DAF_SHM_MAGIC ||
        h->layout != DAF_SHM_LAYOUT || h->total_bytes != bytes || h->vring_bytes != daf_vring_bytes() ||
        h->sample_rate != DAF_SAMPLE_RATE || !h->period || !isfinite(h->ticks_per_frame) || h->ticks_per_frame <= 0.0) {
        munmap(base, bytes); return EINVAL;
    }
    *out = (daf_shm_mapping){base, bytes};
    return 0;
}

void daf_shm_unmap(daf_shm_mapping *m) { if (m && m->base) { munmap(m->base, m->bytes); *m = (daf_shm_mapping){0}; } }
