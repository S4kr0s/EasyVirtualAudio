// Lock-free triple buffer for daf_params: one writer (control thread), one reader (render thread).
// No allocation, no blocking; the reader always sees the newest complete parameter set.
#ifndef DAF_TRIPLE_H
#define DAF_TRIPLE_H

#include "daf_params.h"
#include "daf_rt.h"

#include <stdatomic.h>

typedef struct {
    daf_params slots[3];
    _Atomic uint32_t mailbox; // slot index | DAF_TRIPLE_DIRTY
    uint32_t back;            // writer-owned
    uint32_t front;           // reader-owned
} daf_triple;

#define DAF_TRIPLE_DIRTY 4u

void daf_triple_init(daf_triple *t, const daf_params *initial);
void daf_triple_publish(daf_triple *t, const daf_params *p);
DAF_RT const daf_params *daf_triple_acquire(daf_triple *t);

#endif
