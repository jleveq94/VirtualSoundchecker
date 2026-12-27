#include "internal.h"
#include <math.h>
#include <stdlib.h>

struct vsc_capture {
    _Atomic(vsc_recorder *) rec[VSC_MAX_RECORDERS];
    _Atomic int in_callback;
    _Atomic uint32_t meter_count;
    _Atomic int32_t meter_channel[VSC_MAX_CHANNELS];
    _Atomic uint32_t peak[VSC_MAX_CHANNELS];
    _Atomic uint64_t clips[VSC_MAX_CHANNELS];
    _Atomic uint64_t callbacks;
    _Atomic uint32_t rate;
    _Atomic int restart;

    // audio thread only
    bool have_last;
    uint64_t last_end_ns;
    bool have_expected;
    double expected_sample;
};

vsc_capture *vsc_capture_create(void) { return calloc(1, sizeof(vsc_capture)); }
void vsc_capture_destroy(vsc_capture *c) { free(c); }

// Pairs with the seq_cst store at the top of the callback: once a pointer has been cleared and
// in_callback read as 0, no callback can still hold it. The audio thread itself never waits.
static void wait_out(vsc_capture *c) {
    while (atomic_load(&c->in_callback)) vsc_sleep_ms(1);
}

void vsc_capture_set_meters(vsc_capture *c, const int32_t *ch, uint32_t count) {
    if (count > VSC_MAX_CHANNELS) count = VSC_MAX_CHANNELS;
    for (uint32_t i = 0; i < count; i++) {
        atomic_store(&c->meter_channel[i], ch[i]);
        atomic_store(&c->peak[i], 0);
        atomic_store(&c->clips[i], 0);
    }
    atomic_store(&c->meter_count, count);
}

bool vsc_capture_attach(vsc_capture *c, vsc_recorder *r) {
    for (int i = 0; i < VSC_MAX_RECORDERS; i++) {
        vsc_recorder *none = NULL;
        if (atomic_compare_exchange_strong(&c->rec[i], &none, r)) return true;
    }
    return false;
}

void vsc_capture_detach(vsc_capture *c, vsc_recorder *r) {
    for (int i = 0; i < VSC_MAX_RECORDERS; i++) {
        vsc_recorder *want = r;
        atomic_compare_exchange_strong(&c->rec[i], &want, NULL);
    }
    wait_out(c);
}

void vsc_capture_mark_restart(vsc_capture *c, double rate) {
    atomic_store(&c->rate, (uint32_t)lrint(rate));
    atomic_store(&c->restart, 1);
}

uint64_t vsc_capture_callback_count(vsc_capture *c) { return atomic_load(&c->callbacks); }
float vsc_capture_take_peak(vsc_capture *c, uint32_t m) {
    return m < VSC_MAX_CHANNELS ? vsc_atomic_take(&c->peak[m]) : 0;
}
uint64_t vsc_capture_clip_count(vsc_capture *c, uint32_t m) {
    return m < VSC_MAX_CHANNELS ? atomic_load(&c->clips[m]) : 0;
}

void vsc_capture_process(vsc_capture *c, const vsc_in_view *in, uint32_t in_count, uint32_t frames,
                         uint64_t host_ns, double sample_time, bool sample_valid) {
    atomic_store(&c->in_callback, 1);
    uint32_t rate = atomic_load_explicit(&c->rate, memory_order_relaxed);

    uint64_t gap = 0;
    if (atomic_exchange(&c->restart, 0)) {
        if (c->have_last && host_ns > c->last_end_ns)
            gap = (uint64_t)((double)(host_ns - c->last_end_ns) * rate / 1e9 + 0.5);
        c->have_expected = false;
    }
    if (sample_valid) {
        // The HAL skips sample time forward when it misses a cycle.
        double jump = c->have_expected ? sample_time - c->expected_sample : 0;
        if (jump >= 1 && jump < (double)rate * 10) gap = (uint64_t)(jump + 0.5);
        c->expected_sample = sample_time + frames;
        c->have_expected = true;
    }
    if (rate) {
        c->last_end_ns = host_ns + (uint64_t)frames * 1000000000ull / rate;
        c->have_last = true;
    }

    for (int i = 0; i < VSC_MAX_RECORDERS; i++) {
        vsc_recorder *r = atomic_load(&c->rec[i]);
        if (!r) continue;
        if (gap) vsc_recorder_rt_gap(r, gap);
        vsc_recorder_rt_push(r, in, in_count, frames);
    }

    uint32_t meters = atomic_load_explicit(&c->meter_count, memory_order_relaxed);
    for (uint32_t m = 0; m < meters; m++) {
        int32_t ch = atomic_load_explicit(&c->meter_channel[m], memory_order_relaxed);
        if (ch < 0 || (uint32_t)ch >= in_count || !in[ch].data) continue;
        const float *s = in[ch].data;
        uint32_t st = in[ch].stride;
        float p = 0;
        for (uint32_t i = 0; i < frames; i++) {
            float a = fabsf(s[(size_t)i * st]);
            if (a > p) p = a;
        }
        vsc_atomic_peak(&c->peak[m], p);
        if (p >= 0.99998f) atomic_fetch_add_explicit(&c->clips[m], 1, memory_order_relaxed);
    }
    atomic_fetch_add_explicit(&c->callbacks, 1, memory_order_relaxed);
    atomic_store(&c->in_callback, 0);
}
