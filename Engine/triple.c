#include "daf_triple.h"

void daf_triple_init(daf_triple *t, const daf_params *initial) {
    for (int i = 0; i < 3; i++) t->slots[i] = *initial;
    t->front = 0; t->back = 1;
    atomic_init(&t->mailbox, 2u);
}

void daf_triple_publish(daf_triple *t, const daf_params *p) {
    t->slots[t->back] = *p;
    t->back = atomic_exchange_explicit(&t->mailbox, t->back | DAF_TRIPLE_DIRTY, memory_order_acq_rel) & 3u;
}

DAF_RT const daf_params *daf_triple_acquire(daf_triple *t) {
    if (DAF_ALOAD(&t->mailbox) & DAF_TRIPLE_DIRTY)
        t->front = atomic_exchange_explicit(&t->mailbox, t->front, memory_order_acq_rel) & 3u;
    return &t->slots[t->front];
}
