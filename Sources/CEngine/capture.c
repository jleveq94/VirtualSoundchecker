#include "internal.h"
#include <math.h>
#include <stdlib.h>
#include <string.h>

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
    _Atomic(vsc_history *) history;
    _Atomic uint32_t load;             // float bits

    // audio thread only
    bool have_last;
    uint64_t last_end_ns;
    bool have_expected;
    double expected_sample;
};

vsc_capture *vsc_capture_create(void) { return calloc(1, sizeof(vsc_capture)); }
void vsc_capture_destroy(vsc_capture *c) {
    vsc_history *h = atomic_load(&c->history);
    if (h) vsc_history_unref(h);
    free(c);
}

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

// ------------------------------------------------------------ history

void vsc_history_unref(vsc_history *h) {
    if (atomic_fetch_sub(&h->refs, 1) != 1) return;
    free(h->channels); free(h->ring); free(h);
}

bool vsc_capture_set_history(vsc_capture *c, const int32_t *ch, uint32_t count, double rate, double seconds) {
    vsc_history *h = NULL;
    bool ok = true;
    if (count && count <= VSC_MAX_CHANNELS && rate >= 1000 && seconds >= 1) {
        h = calloc(1, sizeof *h);
        if (h) {
            atomic_store(&h->refs, 1);
            h->rate = (uint32_t)lrint(rate);
            h->count = count;
            h->cap = (uint64_t)(seconds * rate);
            h->margin = h->rate < h->cap / 4 ? h->rate : h->cap / 4;
            h->channels = malloc(count * sizeof *h->channels);
            h->ring = calloc((size_t)count * h->cap, sizeof(float));
        }
        ok = h && h->channels && h->ring;
        if (ok) {
            memcpy(h->channels, ch, count * sizeof *ch);
            vsc_lock_memory(h->ring, (size_t)count * h->cap * sizeof(float));
        } else if (h) { vsc_history_unref(h); h = NULL; }
    }
    vsc_history *old = atomic_exchange(&c->history, h);
    if (old) { wait_out(c); vsc_history_unref(old); }
    return ok;
}

uint64_t vsc_capture_history_position(vsc_capture *c) {
    vsc_history *h = atomic_load(&c->history);
    return h ? atomic_load(&h->head) : 0;
}

/// Reserves the next frames and returns the ring offset to write them at.
static uint64_t history_reserve(vsc_history *h, uint32_t frames) {
    uint64_t head = atomic_load_explicit(&h->head, memory_order_relaxed);
    atomic_store(&h->reserve, head + frames);
    atomic_thread_fence(memory_order_release);
    return head % h->cap;
}

static void history_gap(vsc_history *h, uint64_t gap) {
    uint64_t head = atomic_load_explicit(&h->head, memory_order_relaxed);
    if (gap > h->rate / 10 || gap > h->cap / 4) {       // a real outage: the past no longer joins up
        atomic_store_explicit(&h->valid, head, memory_order_relaxed);
        return;
    }
    uint64_t at = history_reserve(h, (uint32_t)gap);
    for (uint32_t k = 0; k < h->count; k++)
        for (uint64_t i = 0; i < gap; i++) h->ring[k * h->cap + (at + i) % h->cap] = 0;
    atomic_store_explicit(&h->head, head + gap, memory_order_release);
}

static void history_push(vsc_history *h, const vsc_in_view *in, uint32_t in_count, uint32_t frames) {
    if (frames > h->cap) return;
    uint64_t head = atomic_load_explicit(&h->head, memory_order_relaxed), at = history_reserve(h, frames);
    uint32_t a = h->cap - at < frames ? (uint32_t)(h->cap - at) : frames;
    for (uint32_t k = 0; k < h->count; k++) {
        float *base = h->ring + k * h->cap, *d = base + at;
        int32_t ch = h->channels[k];
        if (ch < 0 || (uint32_t)ch >= in_count || !in[ch].data) {
            memset(d, 0, a * sizeof(float));
            memset(base, 0, (frames - a) * sizeof(float));
            continue;
        }
        const float *s = in[ch].data;
        uint32_t st = in[ch].stride;
        for (uint32_t i = 0; i < a; i++) d[i] = s[(size_t)i * st];
        for (uint32_t i = a; i < frames; i++) base[i - a] = s[(size_t)i * st];
    }
    atomic_store_explicit(&h->head, head + frames, memory_order_release);
}

bool vsc_capture_attach(vsc_capture *c, vsc_recorder *r, uint64_t from, uint64_t *history) {
    vsc_history *h = atomic_load(&c->history);
    if (history) *history = 0;
    if (h && from != UINT64_MAX && vsc_recorder_rate(r) == h->rate) {
        uint64_t head = atomic_load(&h->head), valid = atomic_load(&h->valid), keep = h->cap - h->margin;
        if (from < valid) from = valid;
        if (head > keep && from < head - keep) from = head - keep;
        if (from > head) from = head;
        vsc_recorder_set_history(r, h, from);
        if (history) *history = head - from;
    }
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

float vsc_capture_load(vsc_capture *c) { union { uint32_t u; float f; } v = { .u = atomic_load(&c->load) }; return v.f; }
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
    uint64_t began = vsc_now_ns();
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

    vsc_history *h = atomic_load(&c->history);
    if (h && gap) history_gap(h, gap);
    for (int i = 0; i < VSC_MAX_RECORDERS; i++) {
        vsc_recorder *r = atomic_load(&c->rec[i]);
        if (!r) continue;
        vsc_recorder_rt_splice(r, h);
        if (gap) vsc_recorder_rt_gap(r, gap);
        vsc_recorder_rt_push(r, in, in_count, frames);
    }
    if (h) history_push(h, in, in_count, frames);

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
    if (rate && frames) {
        union { uint32_t u; float f; } v = { .u = atomic_load_explicit(&c->load, memory_order_relaxed) };
        v.f += 0.05f * ((float)(vsc_now_ns() - began) * (float)rate / (1e9f * (float)frames) - v.f);
        atomic_store_explicit(&c->load, v.u, memory_order_relaxed);
    }
    atomic_fetch_add_explicit(&c->callbacks, 1, memory_order_relaxed);
    atomic_store(&c->in_callback, 0);
}
