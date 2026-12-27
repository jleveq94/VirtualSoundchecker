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
/// Reads n frames of the file's first channel as float.
void vsc_wav_decode(float *dst, const uint8_t *src, size_t n, const vsc_wav_info *i);
/// bits is 24 (PCM) or 32 (float).
void vsc_wav_encode(uint8_t *dst, const float *src, uint32_t n, uint32_t bits);
void vsc_sleep_ms(uint32_t ms);
void vsc_thread_high_priority(void);
void vsc_lock_memory(void *p, size_t n);

/// The most recent seconds of every input, always running, so a recorder can begin in the past.
/// Written by the audio thread; read by writer threads, which check they have not been lapped.
typedef struct {
    _Atomic int refs;
    uint32_t rate, count;
    int32_t *channels;          // device channel held in each column
    float *ring;                // planar: column * cap
    uint64_t cap, margin;       // never read closer than `margin` to being overwritten
    _Atomic uint64_t head;      // frames written since creation
    _Atomic uint64_t reserve;   // about to be written
    _Atomic uint64_t valid;     // audio before this predates an outage
} vsc_history;
void vsc_history_unref(vsc_history *h);

/// Control thread, before the recorder is visible to the audio thread. Takes a reference.
void vsc_recorder_set_history(vsc_recorder *r, vsc_history *h, uint64_t from);
/// Audio thread, before the first push. `now` is the history currently being written.
void vsc_recorder_rt_splice(vsc_recorder *r, const vsc_history *now);

/// Keeps a stereo pair below full scale. Leaves quieter audio untouched.
static inline void vsc_limit(float *l, float *r, float *env, float release) {
    float a = *l < 0 ? -*l : *l, b = *r < 0 ? -*r : *r;
    if (b > a) a = b;
    *env = a > *env * release ? a : *env * release;
    if (*env > 0.98f) { float g = 0.98f / *env; *l *= g; *r *= g; }
}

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
