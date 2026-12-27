#ifndef VSC_INTERNAL_H
#define VSC_INTERNAL_H
#include "vsc_engine.h"
#include <stdatomic.h>

#define VSC_WAV_HEADER_SIZE 80

/// Fills an 80 byte header: RIFF/RF64, JUNK/ds64, fmt, data.
void vsc_wav_build_header(uint8_t *h, uint32_t rate, uint16_t channels, uint16_t bits,
                          bool is_float, uint64_t data_bytes);
/// Complete a pwrite/pread despite EINTR and short transfers. Returns 0 or errno.
int vsc_pwrite_all(int fd, const void *buf, size_t len, uint64_t off);
int vsc_pread_all(int fd, void *buf, size_t len, uint64_t off, size_t *got);
void vsc_flush_file(int fd);
void vsc_sleep_ms(uint32_t ms);
void vsc_thread_high_priority(void);
void vsc_lock_memory(void *p, size_t n);

/// Audio thread entry points used by the capture object.
void vsc_recorder_rt_push(vsc_recorder *r, const vsc_in_view *in, uint32_t in_count, uint32_t frames);
void vsc_recorder_rt_gap(vsc_recorder *r, uint64_t frames);
uint32_t vsc_recorder_rate(const vsc_recorder *r);

static inline void vsc_atomic_peak(_Atomic uint32_t *slot, float v) {
    union { float f; uint32_t u; } old, new_;
    old.u = atomic_load_explicit(slot, memory_order_relaxed);
    if (v > old.f) {
        new_.f = v;
        atomic_store_explicit(slot, new_.u, memory_order_relaxed);
    }
}
static inline float vsc_atomic_take(_Atomic uint32_t *slot) {
    union { float f; uint32_t u; } v;
    v.u = atomic_exchange_explicit(slot, 0, memory_order_relaxed);
    return v.f;
}
#endif
