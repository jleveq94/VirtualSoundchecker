#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include "internal.h"
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <unistd.h>

#define GAP_SLOTS 256
#define RETRY_MS 5000

// Silence is queued out of band as (position, length), so a ten minute outage costs the audio
// thread the same as a one sample glitch.
typedef struct { uint64_t at, frames; } gap_t;

struct vsc_recorder {
    vsc_recorder_config cfg;
    int32_t *channels;
    int *fds;
    float *ring;            // planar: track * cap
    uint64_t cap;

    _Atomic uint64_t head;  // audio thread
    _Atomic uint64_t tail;  // writer thread
    gap_t gaps[GAP_SLOTS];
    _Atomic uint32_t gap_head, gap_tail;

    // audio thread only
    bool started;
    uint64_t pending_gap;

    // The past. Set before attaching; `began` publishes it together with `splice` to the writer.
    vsc_history *history;
    uint64_t from, splice;  // history[from, splice) comes before ring[0]
    _Atomic int began;

    _Atomic uint64_t timeline, written, dropped, gap_frames, heartbeat;
    _Atomic uint32_t gap_count;
    _Atomic int state, error, stop, refs;
    _Atomic int fault_stall, fault_error;
    uint64_t final_gap;     // published by `stop`

    // writer thread only
    uint64_t pos;           // frames in every file
    uint8_t *scratch;
    uint32_t chunk;
    uint32_t sync_cursor;
};

static void free_recorder(vsc_recorder *r) {
    if (r->history) vsc_history_unref(r->history);
    if (r->fds) for (uint32_t i = 0; i < r->cfg.track_count; i++) if (r->fds[i] >= 0) close(r->fds[i]);
    free(r->fds); free(r->channels); free(r->ring); free(r->scratch); free(r);
}
static void unref(vsc_recorder *r) {
    if (atomic_fetch_sub(&r->refs, 1) == 1) free_recorder(r);
}

// ------------------------------------------------------------ writer thread

static int write_header(vsc_recorder *r, uint32_t t) {
    uint8_t h[VSC_WAV_HEADER_SIZE];
    vsc_wav_build_header(h, r->cfg.sample_rate, 1, (uint16_t)r->cfg.bits, r->cfg.bits == 32,
                         r->pos * (r->cfg.bits / 8));
    return vsc_pwrite_all(r->fds[t], h, sizeof h, 0);
}

/// True while history frames from `at` onwards are safe to read.
static bool still_held(vsc_history *h, uint64_t at, uint64_t margin) {
    atomic_thread_fence(memory_order_acquire);
    return atomic_load(&h->reserve) + margin <= at + h->cap;
}

/// Fills scratch with n frames of history for one track. Silence if it was overwritten first.
static void from_history(vsc_recorder *r, vsc_history *h, uint32_t t, uint64_t at, uint32_t n) {
    uint32_t col = 0;
    while (col < h->count && h->channels[col] != r->channels[t]) col++;
    if (r->channels[t] >= 0 && col < h->count && still_held(h, at, h->margin / 2)) {
        vsc_wav_encode(r->scratch, h->ring + col * h->cap + at % h->cap, n, r->cfg.bits);
        if (still_held(h, at, 0)) return;
    }
    memset(r->scratch, 0, (size_t)n * (r->cfg.bits / 8));
}

/// Writes n frames to every file at the current position, from `h` if given, otherwise from the
/// ring. src_index == UINT64_MAX means silence.
static int write_block(vsc_recorder *r, vsc_history *h, uint64_t src_index, uint32_t n) {
    uint32_t bytes = r->cfg.bits / 8;
    uint64_t off = VSC_WAV_HEADER_SIZE + r->pos * bytes;
    if (src_index == UINT64_MAX) memset(r->scratch, 0, (size_t)n * bytes);
    for (uint32_t t = 0; t < r->cfg.track_count; t++) {
        if (h) from_history(r, h, t, src_index, n);
        else if (src_index != UINT64_MAX) vsc_wav_encode(r->scratch, r->ring + t * r->cap + src_index % r->cap, n, r->cfg.bits);
        uint64_t began = vsc_now_ns();
        for (;;) {
            while (atomic_load(&r->fault_stall)) vsc_sleep_ms(5);
            int e = atomic_load(&r->fault_error);
            if (!e) e = vsc_pwrite_all(r->fds[t], r->scratch, (size_t)n * bytes, off);
            if (!e) break;
            // Absolute offsets make a retry harmless; the ring buffer holds the audio meanwhile.
            bool permanent = e == ENOSPC || e == ENXIO || e == ENODEV || e == EBADF || e == EROFS || e == EFBIG;
            if (permanent || vsc_now_ns() - began > RETRY_MS * 1000000ull) return e;
            vsc_sleep_ms(50);
        }
        atomic_fetch_add_explicit(&r->heartbeat, 1, memory_order_relaxed);
    }
    r->pos += n;
    atomic_store_explicit(&r->written, r->pos, memory_order_relaxed);
    // Staggered so one pass never has to flush every file at once.
    uint32_t per_sec = 1000 * r->cfg.track_count;
    uint32_t files = (uint32_t)((uint64_t)per_sec * n / r->cfg.sample_rate / r->cfg.sync_interval_ms) + 1;
    if (files > r->cfg.track_count) files = r->cfg.track_count;
    for (uint32_t i = 0; i < files; i++) {
        uint32_t t = r->sync_cursor++ % r->cfg.track_count;
        int e = write_header(r, t);
        if (e) return e;
        vsc_flush_file(r->fds[t]);
    }
    return 0;
}

static int write_silence(vsc_recorder *r, uint64_t frames) {
    while (frames) {
        uint32_t n = frames > r->chunk ? r->chunk : (uint32_t)frames;
        int e = write_block(r, NULL, UINT64_MAX, n);
        if (e) return e;
        frames -= n;
    }
    return 0;
}

/// Live audio waits in the ring meanwhile.
static int write_history(vsc_recorder *r) {
    vsc_history *h = r->history;
    int e = 0;
    for (uint64_t at = r->from; at < r->splice && !e;) {
        uint64_t n = r->splice - at, to_wrap = h->cap - at % h->cap;
        if (n > to_wrap) n = to_wrap;
        if (n > r->chunk) n = r->chunk;
        if (!still_held(h, at, h->margin / 2)) atomic_fetch_add(&r->dropped, n);
        e = write_block(r, h, at, (uint32_t)n);
        at += n;
    }
    r->history = NULL;
    vsc_history_unref(h);
    return e;
}

static int drain(vsc_recorder *r, bool all) {
    for (;;) {
        uint64_t head = atomic_load_explicit(&r->head, memory_order_acquire);
        uint64_t tail = atomic_load_explicit(&r->tail, memory_order_relaxed);
        uint32_t gt = atomic_load_explicit(&r->gap_tail, memory_order_relaxed);
        uint64_t limit = head - tail;
        if (gt != atomic_load_explicit(&r->gap_head, memory_order_acquire)) {
            gap_t g = r->gaps[gt % GAP_SLOTS];
            if (g.at == tail) {
                int e = write_silence(r, g.frames);
                if (e) return e;
                atomic_store_explicit(&r->gap_tail, gt + 1, memory_order_release);
                continue;
            }
            if (g.at - tail < limit) limit = g.at - tail;
        } else if (!all && limit < r->chunk) {
            return 0;
        }
        if (!limit) return 0;
        uint64_t n = limit < r->chunk ? limit : r->chunk;
        uint64_t to_wrap = r->cap - tail % r->cap;
        if (n > to_wrap) n = to_wrap;
        int e = write_block(r, NULL, tail, (uint32_t)n);
        if (e) return e;
        atomic_store_explicit(&r->tail, tail + n, memory_order_release);
    }
}

static int finalise(vsc_recorder *r) {
    int first = 0;
    uint64_t bytes = r->pos * (r->cfg.bits / 8);
    for (uint32_t t = 0; t < r->cfg.track_count; t++) {
        int e = write_header(r, t);
        uint8_t zero = 0;
        if (!e && (bytes & 1)) e = vsc_pwrite_all(r->fds[t], &zero, 1, VSC_WAV_HEADER_SIZE + bytes);
        if (!e && fsync(r->fds[t])) e = errno;
        if (close(r->fds[t]) && !e) e = errno;
        r->fds[t] = -1;
        if (e && !first) first = e;
        atomic_fetch_add_explicit(&r->heartbeat, 1, memory_order_relaxed);
    }
    return first;
}

static void *writer_main(void *arg) {
    vsc_recorder *r = arg;
    vsc_thread_high_priority();
    int e = 0;
    while (!e) {
        while (atomic_load(&r->fault_stall)) vsc_sleep_ms(5);
        bool stop = atomic_load_explicit(&r->stop, memory_order_acquire);
        // `began` is loaded after `stop`: once stopped, the audio thread has said all it will say.
        if (atomic_load_explicit(&r->began, memory_order_acquire)) {
            if (r->history) e = write_history(r);
            if (!e) e = drain(r, stop);
        }
        if (!e && stop) { e = write_silence(r, r->final_gap); break; }
        atomic_fetch_add_explicit(&r->heartbeat, 1, memory_order_relaxed);
        vsc_sleep_ms(20);
    }
    int e2 = finalise(r);   // after a failure too: keeps everything written so far readable
    if (!e) e = e2;
    atomic_store(&r->error, e);
    atomic_store(&r->state, e ? VSC_REC_FAILED : VSC_REC_FINISHED);
    unref(r);
    return NULL;
}

// ------------------------------------------------------------ control thread

static void raise_fd_limit(void) {
    // GUI apps on macOS start with 256 descriptors: too few for 128 tracks and a backup.
    struct rlimit l;
    if (getrlimit(RLIMIT_NOFILE, &l) == 0 && l.rlim_cur < 4096) {
        l.rlim_cur = l.rlim_max == RLIM_INFINITY || l.rlim_max > 4096 ? 4096 : l.rlim_max;
        setrlimit(RLIMIT_NOFILE, &l);
    }
}

vsc_recorder *vsc_recorder_create(const vsc_recorder_config *cfg, const char *const *paths,
                                  const int32_t *input_channels, int *err) {
    *err = EINVAL;
    if (!cfg->track_count || cfg->track_count > VSC_MAX_CHANNELS || !cfg->sample_rate ||
        (cfg->bits != 24 && cfg->bits != 32) || !(cfg->buffer_seconds >= 0.5)) return NULL;
    raise_fd_limit();
    *err = ENOMEM;
    vsc_recorder *r = calloc(1, sizeof *r);
    if (!r) return NULL;
    uint32_t n = cfg->track_count;
    r->cfg = *cfg;
    if (!r->cfg.sync_interval_ms) r->cfg.sync_interval_ms = 5000;
    r->cap = (uint64_t)(cfg->buffer_seconds * cfg->sample_rate);
    r->chunk = cfg->sample_rate;
    if (r->chunk > r->cap / 4) r->chunk = (uint32_t)(r->cap / 4);
    r->channels = malloc(n * sizeof *r->channels);
    r->fds = malloc(n * sizeof *r->fds);
    if (r->fds) for (uint32_t i = 0; i < n; i++) r->fds[i] = -1;
    r->ring = malloc((size_t)n * r->cap * sizeof(float));
    r->scratch = malloc((size_t)r->chunk * 4);
    if (!r->channels || !r->fds || !r->ring || !r->scratch) { free_recorder(r); return NULL; }
    memcpy(r->channels, input_channels, n * sizeof *r->channels);
    vsc_lock_memory(r->ring, (size_t)n * r->cap * sizeof(float));
    uint32_t made = 0;
    int e = 0;
    for (; made < n && !e; made++) {
        // O_EXCL: this function can never destroy an existing recording.
        r->fds[made] = open(paths[made], O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0644);
        if (r->fds[made] < 0) { e = errno; break; }
        e = write_header(r, made);
    }
    if (!e) {
        atomic_store(&r->refs, 2);
        pthread_t th;
        e = pthread_create(&th, NULL, writer_main, r);
        if (!e) { pthread_detach(th); *err = 0; return r; }
    }
    for (uint32_t i = 0; i < made; i++) unlink(paths[i]);
    free_recorder(r);
    *err = e;
    return NULL;
}

void vsc_recorder_get_status(vsc_recorder *r, vsc_recorder_status *o) {
    o->state = (vsc_recorder_state)atomic_load(&r->state);
    o->error = atomic_load(&r->error);
    o->timeline_frames = atomic_load(&r->timeline);
    o->written_frames = atomic_load(&r->written);
    o->dropped_frames = atomic_load(&r->dropped);
    o->gap_frames = atomic_load(&r->gap_frames);
    o->gap_count = atomic_load(&r->gap_count);
    uint64_t tail = atomic_load(&r->tail);   // tail first so the difference cannot go negative
    o->buffer_fill = (double)(atomic_load(&r->head) - tail) / (double)r->cap;
    o->heartbeat = atomic_load(&r->heartbeat);
}

void vsc_recorder_request_stop(vsc_recorder *r) {
    if (atomic_load(&r->stop)) return;
    r->final_gap = r->pending_gap;           // safe: detached, so the audio thread is done with it
    atomic_store_explicit(&r->stop, 1, memory_order_release);
}

void vsc_recorder_release(vsc_recorder *r) {
    vsc_recorder_request_stop(r);
    unref(r);
}

void vsc_recorder_test_set_fault(vsc_recorder *r, int stall, int err) {
    atomic_store(&r->fault_error, err);
    atomic_store(&r->fault_stall, stall);
}

uint32_t vsc_recorder_rate(const vsc_recorder *r) { return r->cfg.sample_rate; }

void vsc_recorder_set_history(vsc_recorder *r, vsc_history *h, uint64_t from) {
    atomic_fetch_add(&h->refs, 1);
    r->history = h;
    r->from = from;
}

// ------------------------------------------------------------ audio thread

void vsc_recorder_rt_splice(vsc_recorder *r, const vsc_history *now) {
    if (r->started || !r->history) return;
    uint64_t head = atomic_load_explicit(&r->history->head, memory_order_relaxed);
    uint64_t valid = atomic_load_explicit(&r->history->valid, memory_order_relaxed);
    if (r->from < valid) r->from = valid;
    // A history that has been replaced no longer joins up with the present.
    if (r->from > head || now != r->history) r->from = head;
    r->splice = head;
    atomic_fetch_add_explicit(&r->timeline, head - r->from, memory_order_relaxed);
}

void vsc_recorder_rt_gap(vsc_recorder *r, uint64_t frames) {
    if (!r->started || !frames) return;      // an outage before the first sample is not a gap
    r->pending_gap += frames;
    atomic_fetch_add_explicit(&r->gap_frames, frames, memory_order_relaxed);
    atomic_fetch_add_explicit(&r->gap_count, 1, memory_order_relaxed);
    atomic_fetch_add_explicit(&r->timeline, frames, memory_order_relaxed);
}

void vsc_recorder_rt_push(vsc_recorder *r, const vsc_in_view *in, uint32_t in_count, uint32_t frames) {
    uint64_t head = atomic_load_explicit(&r->head, memory_order_relaxed);
    uint64_t tail = atomic_load_explicit(&r->tail, memory_order_acquire);
    if (!r->started) { r->started = true; atomic_store_explicit(&r->began, 1, memory_order_release); }
    atomic_fetch_add_explicit(&r->timeline, frames, memory_order_relaxed);
    bool room = r->cap - (head - tail) >= frames;
    if (room && r->pending_gap) {
        uint32_t gh = atomic_load_explicit(&r->gap_head, memory_order_relaxed);
        if (gh - atomic_load_explicit(&r->gap_tail, memory_order_acquire) < GAP_SLOTS) {
            r->gaps[gh % GAP_SLOTS] = (gap_t){ head, r->pending_gap };
            atomic_store_explicit(&r->gap_head, gh + 1, memory_order_release);
            r->pending_gap = 0;
        } else room = false;
    }
    if (!room) {
        // Lost audio becomes silence of the same length: later material stays in sync.
        r->pending_gap += frames;
        atomic_fetch_add_explicit(&r->dropped, frames, memory_order_relaxed);
        return;
    }
    uint64_t at = head % r->cap;
    uint32_t a = r->cap - at < frames ? (uint32_t)(r->cap - at) : frames;
    for (uint32_t t = 0; t < r->cfg.track_count; t++) {
        float *base = r->ring + t * r->cap;
        int32_t ch = r->channels[t];
        if (ch < 0 || (uint32_t)ch >= in_count || !in[ch].data) {
            memset(base + at, 0, a * sizeof(float));
            memset(base, 0, (frames - a) * sizeof(float));
            continue;
        }
        const float *s = in[ch].data;
        uint32_t st = in[ch].stride;
        float *d = base + at;
        for (uint32_t i = 0; i < a; i++) d[i] = s[(size_t)i * st];
        for (uint32_t i = a; i < frames; i++) base[i - a] = s[(size_t)i * st];
    }
    atomic_store_explicit(&r->head, head + frames, memory_order_release);
}
