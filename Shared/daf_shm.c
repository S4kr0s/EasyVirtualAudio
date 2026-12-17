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

static pthread_mutex_t g_shm_umask_lock = PTHREAD_MUTEX_INITIALIZER;

const char *daf_shm_name(void)
{
    const char *override = getenv("DAF_SHM_NAME");
    return override && override[0] == '/' && strlen(override) <= 31 ? override : DAF_SHM_NAME;
}

size_t daf_shm_total_bytes(void)
{
    const size_t page = (size_t)getpagesize();
    const size_t ring = (daf_vring_bytes() + page - 1) / page * page;
    return DAF_SHM_HEADER_BYTES + ring;
}

daf_vring *daf_shm_vring(const daf_shm_mapping *m)
{
    return (m && m->base) ? (daf_vring *)((char *)m->base + DAF_SHM_HEADER_BYTES) : NULL;
}

const daf_shm_header *daf_shm_header_of(const daf_shm_mapping *m)
{
    return (m && m->base) ? (const daf_shm_header *)m->base : NULL;
}

int daf_shm_create(const daf_clock *clock, uint32_t sample_rate, uint64_t generation,
                   daf_shm_mapping *out)
{
    if (!clock || !out || sample_rate == 0 || clock->period == 0 ||
        !isfinite(clock->ticks_per_frame) || clock->ticks_per_frame <= 0.0) {
        return EINVAL;
    }
    const char *name = daf_shm_name();
    const size_t bytes = daf_shm_total_bytes();
    shm_unlink(name); // a previous driver instance's segment; mappings stay valid

    // The app runs as the logged-in user, the driver as _coreaudiod: the segment must be
    // world read/write, and fchmod is ignored on Darwin POSIX shm. Keep umask(0) serialized
    // and scoped strictly to the single shm_open call.
    pthread_mutex_lock(&g_shm_umask_lock);
    const mode_t old_mask = umask(0);
    const int fd = shm_open(name, O_CREAT | O_EXCL | O_RDWR, 0666);
    const int open_err = errno;
    umask(old_mask);
    pthread_mutex_unlock(&g_shm_umask_lock);
    if (fd < 0) {
        return open_err;
    }
    if (ftruncate(fd, (off_t)bytes) != 0) {
        const int err = errno;
        close(fd);
        shm_unlink(name);
        return err;
    }
    void *base = mmap(NULL, bytes, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    const int map_err = errno;
    close(fd);
    if (base == MAP_FAILED) {
        shm_unlink(name);
        return map_err;
    }

    daf_shm_header *h = base;
    memset(h, 0, DAF_SHM_HEADER_BYTES);
    daf_vring_init_at((char *)base + DAF_SHM_HEADER_BYTES);
    h->layout = DAF_SHM_LAYOUT;
    h->total_bytes = bytes;
    h->vring_bytes = daf_vring_bytes();
    h->generation = generation;
    h->anchor_host = clock->anchor_host;
    h->ticks_per_frame = clock->ticks_per_frame;
    h->period = clock->period;
    h->sample_rate = sample_rate;
    atomic_store_explicit((_Atomic uint32_t *)&h->magic, DAF_SHM_MAGIC, memory_order_release);

    out->base = base;
    out->bytes = bytes;
    return 0;
}

int daf_shm_open(daf_shm_mapping *out)
{
    if (!out) {
        return EINVAL;
    }
    const size_t bytes = daf_shm_total_bytes();
    const int fd = shm_open(daf_shm_name(), O_RDWR, 0);
    if (fd < 0) {
        return errno;
    }
    struct stat st;
    if (fstat(fd, &st) != 0 || st.st_size < 0 || (size_t)st.st_size < bytes) {
        close(fd);
        return EINVAL;
    }
    void *base = mmap(NULL, bytes, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    const int map_err = errno;
    close(fd);
    if (base == MAP_FAILED) {
        return map_err;
    }
    const daf_shm_header *h = base;
    const uint32_t magic =
        atomic_load_explicit((_Atomic uint32_t *)&h->magic, memory_order_acquire);
    if (magic != DAF_SHM_MAGIC || h->layout != DAF_SHM_LAYOUT || h->total_bytes != bytes ||
        h->vring_bytes != daf_vring_bytes() || h->sample_rate != DAF_SAMPLE_RATE ||
        h->period == 0 || !isfinite(h->ticks_per_frame) || h->ticks_per_frame <= 0.0) {
        munmap(base, bytes);
        return EINVAL;
    }
    out->base = base;
    out->bytes = bytes;
    return 0;
}

void daf_shm_unmap(daf_shm_mapping *m)
{
    if (m && m->base) {
        munmap(m->base, m->bytes);
        m->base = NULL;
        m->bytes = 0;
    }
}
