#ifndef DAF_TRIPLE_H
#define DAF_TRIPLE_H
#include "daf_params.h"
#include "daf_rt.h"
#include <stdatomic.h>

#define DAF_TRIPLE_DIRTY 4u

typedef struct {
    daf_params slots[3];
    _Atomic uint32_t mailbox;
    uint32_t back, front;
} daf_triple;

void daf_triple_init(daf_triple *t, const daf_params *initial);
void daf_triple_publish(daf_triple *t, const daf_params *p);
DAF_RT const daf_params *daf_triple_acquire(daf_triple *t);
#endif
