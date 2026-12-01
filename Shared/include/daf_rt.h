// Marks functions that run on a realtime audio thread. Clang verifies with -Wfunction-effects
// that they never allocate, lock, or call anything not itself marked nonblocking.
#ifndef DAF_RT_H
#define DAF_RT_H

#if defined(__clang__) && __has_attribute(nonblocking)
#define DAF_RT __attribute__((nonblocking))
#else
#define DAF_RT
#endif

#define DAF_LIKELY(x) __builtin_expect(!!(x), 1)
#define DAF_UNLIKELY(x) __builtin_expect(!!(x), 0)

#endif
