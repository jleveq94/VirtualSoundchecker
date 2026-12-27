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
#include <unistd.h>

#define SEGMENTS 256
#define RAMP_SECONDS 0.01f

typedef struct { int fd; vsc_wav_info info; } source_t;
/// From ring index `at` onwards, audio comes from file frame `frame`.
typedef struct { uint64_t at, frame; } segment_t;

struct vsc_player {
    uint32_t tracks, rate, chunk;
    source_t *src;
    float *ring;
    uint64_t cap, length;
    uint8_t *scratch;
    pthread_t thread;
    bool have_thread;

    _Atomic uint64_t head, tail;
    _Atomic int playing, hold, hard_hold, silent, in_callback, eof, quit, error;
    _Atomic uint64_t underruns, callbacks;
    _Atomic uint32_t *gain, *gain_r, *peak, master;    // float bits
    _Atomic int32_t *out, left, right;                 // left >= 0: mix everything to this pair

    // audio thread only
    float ramp, *now_l, *now_r, now_master, env, release;

    pthread_mutex_t lock;              // control <-> reader; never the audio thread
    bool seek_pending;
    uint64_t seek_to, loop_start, loop_end;
    segment_t seg[SEGMENTS];
    uint32_t seg_first, seg_count;
    uint64_t file_pos;
};

static float bits_f(uint32_t u) { union { uint32_t u; float f; } v = { .u = u }; return v.f; }
static uint32_t f_bits(float f) { union { float f; uint32_t u; } v = { .f = f }; return v.u; }

static void add_segment(vsc_player *p, uint64_t at, uint64_t frame) {
    if (p->seg_count == SEGMENTS) { p->seg_first = (p->seg_first + 1) % SEGMENTS; p->seg_count--; }
    p->seg[(p->seg_first + p->seg_count++) % SEGMENTS] = (segment_t){ at, frame };
}

static void do_seek(vsc_player *p) {
    // Let the audio thread fade out; if no device is running there is nothing to fade.
    atomic_store(&p->silent, 0);
    atomic_store(&p->hold, 1);
    for (int i = 0; i < 100 && !atomic_load(&p->silent); i++) vsc_sleep_ms(1);
    atomic_store(&p->hard_hold, 1);
    while (atomic_load(&p->in_callback)) vsc_sleep_ms(1);
    pthread_mutex_lock(&p->lock);
    p->file_pos = p->seek_to < p->length ? p->seek_to : p->length;
    p->seek_pending = false;
    p->seg_first = p->seg_count = 0;
    atomic_store(&p->head, 0);
    atomic_store(&p->tail, 0);
    add_segment(p, 0, p->file_pos);
    atomic_store(&p->eof, 0);
    pthread_mutex_unlock(&p->lock);
}

/// Returns true if it did work.
static bool fill(vsc_player *p) {
    uint64_t head = atomic_load(&p->head);
    uint64_t space = p->cap - (head - atomic_load(&p->tail));
    pthread_mutex_lock(&p->lock);
    uint64_t end = p->length;
    bool loop = p->loop_end > p->loop_start && p->file_pos <= p->loop_end;
    if (loop && p->loop_end < end) end = p->loop_end;
    if (p->file_pos >= end) {
        if (loop) { p->file_pos = p->loop_start; add_segment(p, head, p->file_pos); }
        else atomic_store(&p->eof, 1);
    } else atomic_store(&p->eof, 0);
    uint64_t pos = p->file_pos;
    pthread_mutex_unlock(&p->lock);
    if (atomic_load(&p->eof)) return false;
    uint64_t n = p->chunk;
    if (n > end - pos) n = end - pos;
    if (space < n) return false;
    uint64_t at = head % p->cap;
    if (n > p->cap - at) n = p->cap - at;
    for (uint32_t t = 0; t < p->tracks; t++) {
        source_t *s = &p->src[t];
        float *dst = p->ring + t * p->cap + at;
        size_t want = 0;
        if (s->fd >= 0 && pos < s->info.frames) {
            uint64_t left = s->info.frames - pos;
            want = left < n ? (size_t)left : (size_t)n;
            size_t block = (size_t)s->info.channels * (s->info.bits / 8), done = 0;
            size_t per = (size_t)p->chunk * 4 / block;   // scratch is chunk * 4 bytes
            while (done < want) {
                size_t k = want - done < per ? want - done : per, got;
                int e = vsc_pread_all(s->fd, p->scratch, k * block, s->info.data_offset + (pos + done) * block, &got);
                if (e || got < k * block) {
                    // One bad file must not silence the others.
                    int none = 0;
                    atomic_compare_exchange_strong(&p->error, &none, e ? e : EIO);
                    break;
                }
                vsc_wav_decode(dst + done, p->scratch, k, &s->info);
                done += k;
            }
            want = done;
        }
        memset(dst + want, 0, (size_t)(n - want) * sizeof(float));
    }
    pthread_mutex_lock(&p->lock);
    p->file_pos = pos + n;
    pthread_mutex_unlock(&p->lock);
    atomic_store_explicit(&p->head, head + n, memory_order_release);
    return true;
}

static void *reader_main(void *arg) {
    vsc_player *p = arg;
    vsc_thread_high_priority();
    while (!atomic_load(&p->quit)) {
        pthread_mutex_lock(&p->lock);
        bool seek = p->seek_pending;
        pthread_mutex_unlock(&p->lock);
        if (seek) do_seek(p);
        bool worked = fill(p);
        if (atomic_load(&p->hard_hold)) {
            uint64_t have = atomic_load(&p->head);
            if (atomic_load(&p->eof) || have >= p->rate / 4 || !worked) {
                atomic_store(&p->hold, 0);
                atomic_store(&p->hard_hold, 0);
            }
        }
        if (!worked) vsc_sleep_ms(5);
    }
    return NULL;
}

vsc_player *vsc_player_create(const char *const *paths, const int32_t *outs, uint32_t n, uint32_t rate,
                              double seconds, int *err) {
    *err = EINVAL;
    if (!n || n > VSC_MAX_CHANNELS || !rate || !(seconds >= 0.5)) return NULL;
    *err = ENOMEM;
    vsc_player *p = calloc(1, sizeof *p);
    if (!p) return NULL;
    pthread_mutex_init(&p->lock, NULL);
    p->tracks = n;
    p->rate = rate;
    p->cap = (uint64_t)(seconds * rate);
    p->chunk = rate / 8;
    p->src = calloc(n, sizeof *p->src);
    if (p->src) for (uint32_t i = 0; i < n; i++) p->src[i].fd = -1;
    p->ring = malloc((size_t)n * p->cap * sizeof(float));
    p->scratch = malloc((size_t)p->chunk * 4);
    p->gain = calloc(n, sizeof *p->gain);
    p->gain_r = calloc(n, sizeof *p->gain_r);
    p->now_l = calloc(n, sizeof *p->now_l);
    p->now_r = calloc(n, sizeof *p->now_r);
    p->peak = calloc(n, sizeof *p->peak);
    atomic_store(&p->left, -1);
    atomic_store(&p->right, -1);
    atomic_store(&p->master, f_bits(1));
    p->release = expf(-1.0f / (0.15f * (float)rate));
    p->out = calloc(n, sizeof *p->out);
    if (!p->src || !p->ring || !p->scratch || !p->gain || !p->gain_r || !p->now_l || !p->now_r || !p->peak || !p->out) { vsc_player_destroy(p); return NULL; }
    vsc_lock_memory(p->ring, (size_t)n * p->cap * sizeof(float));
    for (uint32_t i = 0; i < n; i++) {
        atomic_store(&p->gain[i], f_bits(1));
        atomic_store(&p->gain_r[i], f_bits(1));
        atomic_store(&p->out[i], outs[i]);
        if (!paths[i]) continue;
        int e = vsc_wav_read_info(paths[i], &p->src[i].info);
        if (!e && p->src[i].info.sample_rate != rate) e = EINVAL;
        if (!e && (size_t)p->src[i].info.channels * (p->src[i].info.bits / 8) > (size_t)p->chunk * 4) e = EINVAL;
        if (!e && (p->src[i].fd = open(paths[i], O_RDONLY | O_CLOEXEC)) < 0) e = errno;
        if (e) { *err = e; vsc_player_destroy(p); return NULL; }
        if (p->src[i].info.frames > p->length) p->length = p->src[i].info.frames;
    }
    add_segment(p, 0, 0);
    int e = pthread_create(&p->thread, NULL, reader_main, p);
    if (e) { *err = e; vsc_player_destroy(p); return NULL; }
    p->have_thread = true;
    *err = 0;
    return p;
}

void vsc_player_destroy(vsc_player *p) {
    // The device is stopped by now; this covers a last callback still on its way out.
    atomic_store(&p->hard_hold, 1);
    for (int i = 0; i < 1000 && atomic_load(&p->in_callback); i++) vsc_sleep_ms(1);
    atomic_store(&p->quit, 1);
    if (p->have_thread) pthread_join(p->thread, NULL);
    if (p->src) for (uint32_t i = 0; i < p->tracks; i++) if (p->src[i].fd >= 0) close(p->src[i].fd);
    free(p->src); free(p->ring); free(p->scratch);
    free((void *)p->gain); free((void *)p->gain_r); free(p->now_l); free(p->now_r); free((void *)p->peak); free((void *)p->out);
    pthread_mutex_destroy(&p->lock);
    free(p);
}

void vsc_player_set_playing(vsc_player *p, bool on) { atomic_store(&p->playing, on); }

void vsc_player_seek(vsc_player *p, uint64_t frame) {
    pthread_mutex_lock(&p->lock);
    p->seek_to = frame;
    p->seek_pending = true;
    pthread_mutex_unlock(&p->lock);
}

static uint64_t position_locked(vsc_player *p) {
    if (p->seek_pending) return p->seek_to < p->length ? p->seek_to : p->length;
    uint64_t tail = atomic_load(&p->tail);
    segment_t s = p->seg[p->seg_first];
    for (uint32_t i = 0; i < p->seg_count; i++) {
        segment_t c = p->seg[(p->seg_first + i) % SEGMENTS];
        if (c.at > tail) break;
        s = c;
    }
    return s.frame + (tail > s.at ? tail - s.at : 0);
}

void vsc_player_set_loop(vsc_player *p, uint64_t start, uint64_t end) {
    pthread_mutex_lock(&p->lock);
    if (end > p->length) end = p->length;
    p->loop_start = start;
    p->loop_end = end > start ? end : 0;
    // Audio already buffered was read under the old loop, so re-read from the current position.
    if (!p->seek_pending) { p->seek_to = position_locked(p); p->seek_pending = true; }
    pthread_mutex_unlock(&p->lock);
}

void vsc_player_set_gain(vsc_player *p, uint32_t t, float l, float r) {
    if (t >= p->tracks) return;
    atomic_store(&p->gain[t], f_bits(l));
    atomic_store(&p->gain_r[t], f_bits(r));
}
void vsc_player_set_output(vsc_player *p, uint32_t t, int32_t ch) { if (t < p->tracks) atomic_store(&p->out[t], ch); }
void vsc_player_set_stereo(vsc_player *p, int32_t l, int32_t r, float master) {
    atomic_store(&p->right, r);
    atomic_store(&p->left, l);
    atomic_store(&p->master, f_bits(master));
}
float vsc_player_take_peak(vsc_player *p, uint32_t t) { return t < p->tracks ? vsc_atomic_take(&p->peak[t]) : 0; }

void vsc_player_get_status(vsc_player *p, vsc_player_status *o) {
    pthread_mutex_lock(&p->lock);
    o->position = position_locked(p);
    o->length = p->length;
    o->playing = atomic_load(&p->playing);
    o->finished = !p->seek_pending && !atomic_load(&p->hold) && atomic_load(&p->eof) &&
                  atomic_load(&p->tail) == atomic_load(&p->head);
    o->error = atomic_load(&p->error);
    o->underruns = atomic_load(&p->underruns);
    o->callbacks = atomic_load(&p->callbacks);
    pthread_mutex_unlock(&p->lock);
}

void vsc_player_process(vsc_player *p, const vsc_out_view *out, uint32_t out_count, uint32_t frames) {
    atomic_store(&p->in_callback, 1);
    atomic_fetch_add_explicit(&p->callbacks, 1, memory_order_relaxed);
    if (atomic_load(&p->hard_hold)) { p->ramp = 0; atomic_store(&p->silent, 1); goto done; }

    float target = atomic_load(&p->playing) && !atomic_load(&p->hold) ? 1.0f : 0.0f;
    if (target == 0 && p->ramp == 0) { atomic_store(&p->silent, 1); goto done; }

    uint64_t tail = atomic_load_explicit(&p->tail, memory_order_relaxed);
    uint64_t have = atomic_load_explicit(&p->head, memory_order_acquire) - tail;
    uint32_t n = have < frames ? (uint32_t)have : frames;
    if (n < frames && !atomic_load(&p->eof)) atomic_fetch_add_explicit(&p->underruns, 1, memory_order_relaxed);

    int32_t left = atomic_load_explicit(&p->left, memory_order_relaxed), right = atomic_load_explicit(&p->right, memory_order_relaxed);
    bool stereo = left >= 0;
    float *lp = stereo && (uint32_t)left < out_count ? out[left].data : NULL;
    float *rp = stereo && right >= 0 && (uint32_t)right < out_count ? out[right].data : NULL;
    size_t ls = lp ? out[left].stride : 0, rs = rp ? out[right].stride : 0;

    float step = 1.0f / (RAMP_SECONDS * (float)p->rate);
    float end_ramp = p->ramp;
    for (uint32_t t = 0; t < p->tracks && n; t++) {
        const float *base = p->ring + t * p->cap;
        float to_l = bits_f(atomic_load_explicit(&p->gain[t], memory_order_relaxed));
        float to_r = stereo ? bits_f(atomic_load_explicit(&p->gain_r[t], memory_order_relaxed)) : 0;
        // Gain changes glide over one buffer so mutes and faders do not click.
        float gl = p->ramp > 0 ? p->now_l[t] : to_l, gr = p->ramp > 0 ? p->now_r[t] : to_r;
        float dl = (to_l - gl) / (float)n, dr = (to_r - gr) / (float)n;
        int32_t ch = atomic_load_explicit(&p->out[t], memory_order_relaxed);
        float *op = !stereo && ch >= 0 && (uint32_t)ch < out_count ? out[ch].data : NULL;
        size_t os = op ? out[ch].stride : 0;
        float peak = 0, ramp = p->ramp;
        for (uint32_t i = 0; i < n; i++) {
            if (ramp < target) { ramp += step; if (ramp > 1) ramp = 1; }
            else if (ramp > target) { ramp -= step; if (ramp < 0) ramp = 0; }
            gl += dl;
            gr += dr;
            float x = base[(tail + i) % p->cap] * ramp, v = x * gl, w = x * gr;
            float a = v < 0 ? -v : v, b = w < 0 ? -w : w;
            if (a > peak) peak = a;
            if (b > peak) peak = b;
            // += so two tracks sent to the same output are mixed. Buffers arrive zeroed.
            if (op) op[i * os] += v;
            if (lp) lp[i * ls] += v;
            if (rp) rp[i * rs] += w;
        }
        p->now_l[t] = to_l;
        p->now_r[t] = to_r;
        end_ramp = ramp;
        vsc_atomic_peak(&p->peak[t], peak);
    }
    if (lp && rp && lp != rp && n) {
        float to = bits_f(atomic_load_explicit(&p->master, memory_order_relaxed));
        float g = p->ramp > 0 ? p->now_master : to, d = (to - g) / (float)n;
        for (uint32_t i = 0; i < n; i++) {
            g += d;
            lp[i * ls] *= g;
            rp[i * rs] *= g;
            vsc_limit(&lp[i * ls], &rp[i * rs], &p->env, p->release);
        }
        p->now_master = to;
    }
    p->ramp = n ? end_ramp : 0;
    atomic_store_explicit(&p->tail, tail + n, memory_order_release);
done:
    atomic_store(&p->in_callback, 0);
}
