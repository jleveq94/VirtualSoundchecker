// Exercises the real-time core with real threads and files. Run via scripts/test-core.sh, which
// builds it under AddressSanitizer/UBSan and ThreadSanitizer.
#include "../../Sources/CEngine/internal.h"
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#define CHECK(x) do { if (!(x)) { printf("FAIL %s:%d  %s\n", __func__, __LINE__, #x); failures++; } } while (0)
static int failures;
static char dir[512];
#define RATE 48000u
#define BLOCK 512u

static const char *path(const char *n) {
    static char b[8][700]; static int i; char *s = b[i++ & 7];
    snprintf(s, 700, "%s/%s", dir, n); return s;
}
/// Every sample encodes its own channel and frame, so misplaced audio is detectable anywhere.
static int32_t code(uint32_t ch, uint64_t frame) { return (int32_t)(((frame * 131 + ch * 7919) % 8000000) - 4000000) | 1; }

typedef struct { float *buf; uint32_t chans; vsc_in_view v[VSC_MAX_CHANNELS]; } block_t;
static block_t block_make(uint32_t ch) {
    block_t b = { malloc(ch * BLOCK * 4), ch, {{0}} };
    for (uint32_t c = 0; c < ch; c++) b.v[c] = (vsc_in_view){ b.buf + c, ch };
    return b;
}
static void feed(vsc_capture *c, block_t *b, uint64_t frame, uint32_t n, uint64_t ns, double st, bool sv) {
    for (uint32_t i = 0; i < n; i++) for (uint32_t ch = 0; ch < b->chans; ch++)
        b->buf[i * b->chans + ch] = (float)code(ch, frame + i) / 8388608.0f;
    vsc_capture_process(c, b->v, b->chans, n, ns, st, sv);
}
static int32_t *load24(const char *p, uint64_t *frames) {
    vsc_wav_info i; if (vsc_wav_read_info(p, &i)) { *frames = 0; return NULL; }
    int fd = open(p, O_RDONLY); uint8_t *raw = malloc(i.frames * 3 + 1); size_t got;
    vsc_pread_all(fd, raw, i.frames * 3, i.data_offset, &got); close(fd);
    int32_t *o = malloc(i.frames * 4 + 4);
    for (uint64_t k = 0; k < i.frames; k++)
        o[k] = (int32_t)((uint32_t)raw[k*3] << 8 | (uint32_t)raw[k*3+1] << 16 | (uint32_t)raw[k*3+2] << 24) >> 8;
    free(raw); *frames = i.frames; return o;
}
static vsc_recorder *rec(const char *prefix, uint32_t tracks, double secs, uint32_t bits, char names[][64]) {
    vsc_recorder_config cfg = { RATE, bits, tracks, secs, 1000 };
    const char *ps[64]; int32_t ch[64]; static char full[64][700]; int err;
    for (uint32_t i = 0; i < tracks; i++) {
        snprintf(names[i], 64, "%s-%u.wav", prefix, i);
        snprintf(full[i], 700, "%s/%s", dir, names[i]); ps[i] = full[i];
        ch[i] = (int32_t)(tracks - 1 - i);     // reversed on purpose: proves routing
    }
    vsc_recorder *r = vsc_recorder_create(&cfg, ps, ch, &err);
    if (!r) printf("create failed: %s\n", strerror(err));
    return r;
}
static vsc_recorder_status finish(vsc_capture *c, vsc_recorder *r) {
    vsc_recorder_status s;
    vsc_capture_detach(c, r); vsc_recorder_request_stop(r);
    do { vsc_sleep_ms(2); vsc_recorder_get_status(r, &s); } while (s.state == VSC_REC_RUNNING);
    return s;
}

static void test_exact(void) {
    char n[64][64]; vsc_capture *c = vsc_capture_create(); block_t b = block_make(8);
    vsc_recorder *r = rec("exact", 8, 4, 24, n);
    vsc_capture_mark_restart(c, RATE); vsc_capture_attach(c, r, UINT64_MAX, NULL);
    uint64_t f = 0;
    for (int i = 0; i < 1000; i++) { feed(c, &b, f, BLOCK - (uint32_t)(i % 3), 0, (double)f, true); f += BLOCK - (uint32_t)(i % 3); vsc_sleep_ms(1); }
    vsc_recorder_status s = finish(c, r); vsc_recorder_release(r);
    CHECK(s.state == VSC_REC_FINISHED && s.dropped_frames == 0 && s.gap_count == 0 && s.written_frames == f);
    for (uint32_t t = 0; t < 8; t++) {
        uint64_t got; int32_t *d = load24(path(n[t]), &got); uint64_t bad = 0;
        for (uint64_t k = 0; k < got; k++) bad += d[k] != code(7 - t, k);
        CHECK(got == f && bad == 0); free(d);
    }
    vsc_capture_destroy(c); free(b.buf);
}

static void test_stall_keeps_sync(void) {
    char n[64][64]; vsc_capture *c = vsc_capture_create(); block_t b = block_make(2);
    vsc_recorder *r = rec("stall", 2, 1, 24, n);
    vsc_capture_mark_restart(c, RATE); vsc_capture_attach(c, r, UINT64_MAX, NULL);
    uint64_t f = 0;
    for (int i = 0; i < 100; i++, f += BLOCK) { feed(c, &b, f, BLOCK, 0, (double)f, true); vsc_sleep_ms(1); }
    vsc_recorder_test_set_fault(r, 1, 0);
    for (int i = 0; i < 300; i++, f += BLOCK) feed(c, &b, f, BLOCK, 0, (double)f, true);   // 3.2 s into a 1 s buffer
    vsc_recorder_test_set_fault(r, 0, 0);
    // How long the disk takes to catch up is its own business. Everything after it has must be there.
    vsc_recorder_status w; int waited = 0;
    do { vsc_sleep_ms(10); vsc_recorder_get_status(r, &w); } while (w.buffer_fill > 0.5 && ++waited < 1000);
    CHECK(w.buffer_fill <= 0.5);
    uint64_t resume = f;
    for (int i = 0; i < 100; i++, f += BLOCK) { feed(c, &b, f, BLOCK, 0, (double)f, true); vsc_sleep_ms(1); }
    vsc_recorder_status s = finish(c, r); vsc_recorder_release(r);
    CHECK(s.state == VSC_REC_FINISHED && s.dropped_frames > 0 && s.written_frames == f && s.timeline_frames == f);
    uint64_t got, misplaced = 0, missing = 0; int32_t *d = load24(path(n[0]), &got);
    for (uint64_t k = 0; k < got; k++) misplaced += d[k] != 0 && d[k] != code(1, k);
    for (uint64_t k = resume; k < got; k++) missing += d[k] == 0;
    CHECK(got == f); CHECK(misplaced == 0); CHECK(missing == 0); free(d);
    vsc_capture_destroy(c); free(b.buf);
}

static void test_outage_and_overload(void) {
    char n[64][64]; vsc_capture *c = vsc_capture_create(); block_t b = block_make(1);
    vsc_recorder *r = rec("gap", 1, 4, 24, n);
    vsc_capture_mark_restart(c, RATE); vsc_capture_attach(c, r, UINT64_MAX, NULL);
    const uint64_t t0 = 5000000000ull;
    #define NS(fr) (t0 + (fr) * 1000000000ull / RATE)
    uint64_t f = 0;
    for (int i = 0; i < 20; i++, f += BLOCK) feed(c, &b, f, BLOCK, NS(f), (double)f, true);
    f += 1024;                                      // HAL skipped two cycles
    for (int i = 0; i < 20; i++, f += BLOCK) feed(c, &b, f, BLOCK, NS(f), (double)f, true);
    f += RATE * 30;                                 // device unplugged for 30 s, sample time restarts
    vsc_capture_mark_restart(c, RATE);
    for (int i = 0; i < 20; i++, f += BLOCK) feed(c, &b, f, BLOCK, NS(f), (double)(i * BLOCK), true);
    vsc_recorder_status s = finish(c, r); vsc_recorder_release(r);
    CHECK(s.gap_count == 2);
    uint64_t got, bad = 0; int32_t *d = load24(path(n[0]), &got);
    CHECK(llabs((long long)got - (long long)f) <= 1);
    // Allow one frame of rounding in the clock-derived gap.
    uint64_t tail = got - 20 * BLOCK;
    for (uint64_t k = 0; k < 20 * BLOCK; k++) bad += d[tail + k] != code(0, f - 20 * BLOCK + k);
    CHECK(bad == 0 && d[20 * BLOCK] == 0 && d[tail - 1] == 0); free(d);
    vsc_capture_destroy(c); free(b.buf);
}

static void test_failures(void) {
    char n[64][64], m[64][64]; vsc_capture *c = vsc_capture_create(); block_t b = block_make(2);
    vsc_recorder *bad = rec("bad", 2, 2, 24, n), *good = rec("good", 2, 2, 24, m);
    vsc_capture_mark_restart(c, RATE); CHECK(vsc_capture_attach(c, bad, UINT64_MAX, NULL)); CHECK(vsc_capture_attach(c, good, UINT64_MAX, NULL));
    CHECK(vsc_capture_attach(c, good, UINT64_MAX, NULL) && vsc_capture_attach(c, good, UINT64_MAX, NULL) && !vsc_capture_attach(c, good, UINT64_MAX, NULL));   // slots are bounded
    vsc_capture_detach(c, good); vsc_capture_attach(c, good, UINT64_MAX, NULL);
    uint64_t f = 0;
    for (int i = 0; i < 400; i++, f += BLOCK) { if (i == 150) vsc_recorder_test_set_fault(bad, 0, ENOSPC); feed(c, &b, f, BLOCK, 0, 0, false); vsc_sleep_ms(1); }
    vsc_recorder_status sb, sg; vsc_recorder_get_status(bad, &sb);
    CHECK(sb.state == VSC_REC_FAILED && sb.error == ENOSPC);
    vsc_capture_detach(c, bad); vsc_recorder_release(bad);
    sg = finish(c, good); vsc_recorder_release(good);
    CHECK(sg.state == VSC_REC_FINISHED && sg.written_frames == f && sg.dropped_frames == 0);
    uint64_t got; int32_t *d = load24(path(n[0]), &got);   // the failed copy is still a valid file
    CHECK(got == sb.written_frames && got > 0); free(d);
    // Never overwrites, and cleans up only what it made.
    int err; const char *ps[2] = { path("fresh.wav"), path("good-0.wav") }; int32_t ch[2] = { 0, 1 };
    vsc_recorder_config cfg = { RATE, 24, 2, 1, 1000 };
    CHECK(!vsc_recorder_create(&cfg, ps, ch, &err) && err == EEXIST);
    CHECK(access(path("fresh.wav"), F_OK) != 0 && access(path("good-0.wav"), F_OK) == 0);
    // Abandoning a hung writer returns immediately and frees itself later.
    vsc_recorder *hung = rec("hung", 2, 1, 24, n); vsc_recorder_test_set_fault(hung, 1, 0); vsc_sleep_ms(30);
    uint64_t t = vsc_now_ns(); vsc_recorder_release(hung); CHECK(vsc_now_ns() - t < 50000000ull);
    vsc_capture_destroy(c); free(b.buf);
}

static void test_repair(void) {
    const char *p = path("crash.wav"); uint8_t h[VSC_WAV_HEADER_SIZE]; bool ch; vsc_wav_info i;
    vsc_wav_build_header(h, RATE, 1, 24, false, 300);
    int fd = open(p, O_CREAT | O_RDWR | O_TRUNC, 0644); vsc_pwrite_all(fd, h, sizeof h, 0);
    uint8_t junk[30002]; memset(junk, 1, sizeof junk); vsc_pwrite_all(fd, junk, sizeof junk, sizeof h); close(fd);
    CHECK(!vsc_wav_read_info(p, &i) && i.frames == 100);
    CHECK(!vsc_wav_repair(p, &ch) && ch && !vsc_wav_read_info(p, &i) && i.frames == 10000);
    CHECK(!vsc_wav_repair(p, &ch) && !ch);
    // Past 4 GB (sparse file).
    uint64_t frames = 2000000000ull;
    CHECK(!truncate(p, (off_t)(sizeof h + frames * 3)));
    CHECK(!vsc_wav_repair(p, &ch) && ch && !vsc_wav_read_info(p, &i) && i.frames == frames);
    uint8_t id[4]; size_t got; fd = open(p, O_RDONLY); vsc_pread_all(fd, id, 4, 0, &got); close(fd);
    CHECK(!memcmp(id, "RF64", 4)); unlink(p);
    fd = open(p, O_CREAT | O_RDWR, 0644); vsc_pwrite_all(fd, "hello", 5, 0); close(fd);
    CHECK(vsc_wav_repair(p, &ch) == EINVAL && !ch);
}

static void pull(vsc_player *p, float *buf, vsc_out_view *v, uint32_t outs) {
    memset(buf, 0, outs * BLOCK * 4); vsc_player_process(p, v, outs, BLOCK);
}
static void test_player(void) {
    const char *ps[3] = { path("exact-0.wav"), path("exact-1.wav"), NULL }; int32_t outs[3] = { 3, 0, 1 }; int err;
    vsc_player *p = vsc_player_create(ps, outs, 3, RATE, 1, &err); CHECK(p);
    float buf[4 * BLOCK]; vsc_out_view v[4]; for (int c = 0; c < 4; c++) v[c] = (vsc_out_view){ buf + c, 4 };
    vsc_player_status s; vsc_sleep_ms(100);
    pull(p, buf, v, 4); CHECK(buf[3] == 0);         // silent until told to play
    vsc_player_set_playing(p, true);
    for (int i = 0; i < 4; i++) pull(p, buf, v, 4);
    uint64_t f = 3 * BLOCK; int bad = 0;            // past the 10 ms fade in
    for (uint32_t i = 0; i < BLOCK; i++) {
        bad += buf[i*4+3] != (float)code(7, f + i) / 8388608.0f; bad += buf[i*4] != (float)code(6, f + i) / 8388608.0f;
        bad += buf[i*4+1] != 0 || buf[i*4+2] != 0;
    }
    CHECK(bad == 0); vsc_player_get_status(p, &s); CHECK(s.position == 4 * BLOCK && s.underruns == 0);
    vsc_player_seek(p, 100000); vsc_player_get_status(p, &s); CHECK(s.position == 100000);
    for (int i = 0; i < 100; i++) { pull(p, buf, v, 4); vsc_sleep_ms(2); }
    vsc_player_get_status(p, &s); CHECK(s.position > 100000 && s.position < 100000 + 101 * BLOCK);
    f = s.position - BLOCK; bad = 0;
    for (uint32_t i = 0; i < BLOCK; i++) bad += buf[i*4+3] != (float)code(7, f + i) / 8388608.0f;
    CHECK(bad == 0);
    // Loop: position must stay inside and audio must match it.
    vsc_player_set_loop(p, 48000, 72000); vsc_player_seek(p, 48000);
    for (int i = 0; i < 300; i++) { pull(p, buf, v, 4); vsc_sleep_ms(1); vsc_player_get_status(p, &s); if (i > 100) CHECK(s.position >= 48000 && s.position <= 72000); }
    vsc_player_set_loop(p, 0, 0); vsc_player_seek(p, s.length - 5000);
    for (int i = 0; i < 100; i++) { pull(p, buf, v, 4); vsc_sleep_ms(2); }
    vsc_player_get_status(p, &s); CHECK(s.finished && s.position == s.length && s.error == 0);
    vsc_player_seek(p, 0); for (int i = 0; i < 60; i++) { pull(p, buf, v, 4); vsc_sleep_ms(2); }
    vsc_player_get_status(p, &s); CHECK(!s.finished && s.position > 0);
    vsc_player_destroy(p);
}

// Real threads: audio callback, UI polling and attach/detach all at once.
static _Atomic int run;
static void *audio_thread(void *a) {
    void **x = a; vsc_capture *c = x[0]; vsc_player *p = x[1]; block_t b = block_make(4); uint64_t f = 0;
    float buf[4 * BLOCK]; vsc_out_view v[4]; for (int i = 0; i < 4; i++) v[i] = (vsc_out_view){ buf + i, 4 };
    while (atomic_load(&run)) { feed(c, &b, f, BLOCK, vsc_now_ns(), (double)f, true); pull(p, buf, v, 4); f += BLOCK; vsc_sleep_ms(1); }
    free(b.buf); return NULL;
}
/// Recordings begin in the past, join the live audio without a seam, and line up with each other.
static void test_history(void) {
    char n[64][64], m[64][64], g[64][64]; vsc_capture *c = vsc_capture_create(); block_t b = block_make(4);
    int32_t ch[4] = { 0, 1, 2, 3 };
    vsc_capture_mark_restart(c, RATE);
    CHECK(vsc_capture_set_history(c, ch, 4, RATE, 3));
    uint64_t f = 0, past;
    for (; f < 400 * BLOCK; f += BLOCK) feed(c, &b, f, BLOCK, 0, (double)f, true);     // laps the 3 s ring
    uint64_t want = vsc_capture_history_position(c) - RATE; CHECK(want == f - RATE);
    vsc_recorder *r1 = rec("hist", 4, 2, 24, n), *r2 = rec("late", 4, 2, 24, m);
    CHECK(vsc_capture_attach(c, r1, want, &past) && past == RATE);
    for (int i = 0; i < 40; i++, f += BLOCK) { feed(c, &b, f, BLOCK, 0, (double)f, true); vsc_sleep_ms(2); }
    CHECK(vsc_capture_attach(c, r2, want, &past) && past == RATE + 40 * BLOCK);         // later, yet the same start
    for (int i = 0; i < 200; i++, f += BLOCK) { feed(c, &b, f, BLOCK, 0, (double)f, true); vsc_sleep_ms(2); }
    vsc_recorder_status a = finish(c, r1), z = finish(c, r2); vsc_recorder_release(r1); vsc_recorder_release(r2);
    CHECK(a.written_frames == f - want && z.written_frames == f - want && a.timeline_frames == f - want && !a.dropped_frames && !z.dropped_frames);
    for (uint32_t t = 0; t < 4; t++) {
        uint64_t x, y, bad = 0; int32_t *d = load24(path(n[t]), &x), *e = load24(path(m[t]), &y);
        CHECK(x == f - want && y == x);
        for (uint64_t k = 0; k < x; k++) if (d[k] != code(3 - t, want + k) || e[k] != d[k]) bad++;
        CHECK(bad == 0); free(d); free(e);
    }
    // Asking for more than is held gives what is held; an outage cuts the past off.
    vsc_recorder *r3 = rec("cut", 4, 2, 24, g);
    CHECK(vsc_capture_attach(c, r3, 0, &past) && past == 2 * RATE + RATE / 4);      // a 3 s ring keeps a quarter as safety margin
    feed(c, &b, f, BLOCK, 0, (double)(f + RATE), true); f += RATE; uint64_t from = f; f += BLOCK;
    a = finish(c, r3); vsc_recorder_release(r3);
    CHECK(a.written_frames == BLOCK && a.timeline_frames == BLOCK);
    uint64_t x; int32_t *d = load24(path(g[0]), &x); CHECK(x == BLOCK && d[0] == code(3, from - RATE)); free(d);
    // Stopped before any audio arrived.
    char q[64][64]; vsc_recorder *r4 = rec("none", 4, 2, 24, q);
    CHECK(vsc_capture_attach(c, r4, 0, NULL)); a = finish(c, r4); vsc_recorder_release(r4); CHECK(a.written_frames == 0);
    CHECK(vsc_capture_set_history(c, NULL, 0, 0, 0) && vsc_capture_history_position(c) == 0);
    CHECK(vsc_capture_load(c) > 0);
    vsc_capture_destroy(c); free(b.buf);
}

static void make_wav(const char *p, uint32_t frames, float (*f)(uint32_t)) {
    uint8_t h[VSC_WAV_HEADER_SIZE], *raw = malloc(frames * 3); float *v = malloc(frames * 4);
    for (uint32_t i = 0; i < frames; i++) v[i] = f(i);
    vsc_wav_encode(raw, v, frames, 24); vsc_wav_build_header(h, RATE, 1, 24, false, frames * 3ull);
    int fd = open(p, O_CREAT | O_RDWR | O_EXCL, 0644);
    CHECK(!vsc_pwrite_all(fd, h, sizeof h, 0) && !vsc_pwrite_all(fd, raw, frames * 3, sizeof h));
    close(fd); free(raw); free(v);
}
static float steady(uint32_t i) { (void)i; return 0.25f; }
static float loud(uint32_t i) { (void)i; return 0.9f; }
static float ramp(uint32_t i) { return (float)(int32_t)(i % 100000) / 8388608.0f; }
static bool keep(void *c, double f) { *(double *)c = f; return true; }
static bool cancel(void *c, double f) { (void)c; (void)f; return false; }

static void test_mix_and_export(void) {
    const char *ps[3] = { path("mx-a.wav"), path("mx-b.wav"), path("mx-c.wav") }; int32_t outs[3] = { 0, 1, 2 }; int err;
    make_wav(ps[0], 200001, steady); make_wav(ps[1], 200001, loud); make_wav(ps[2], 200001, ramp);
    float buf[BLOCK * 4]; vsc_out_view v[4]; for (int i = 0; i < 4; i++) v[i] = (vsc_out_view){ buf + i, 4 };
    vsc_player *p = vsc_player_create(ps, outs, 3, RATE, 1, &err); CHECK(p);
    vsc_player_set_stereo(p, 2, 3, 0.5f);
    vsc_player_set_gain(p, 0, 1, 0.5f); vsc_player_set_gain(p, 1, 0, 0); vsc_player_set_gain(p, 2, 0, 0);
    vsc_player_set_playing(p, true); vsc_sleep_ms(100);
    #define PULL() do { memset(buf, 0, sizeof buf); vsc_player_process(p, v, 4, BLOCK); vsc_sleep_ms(1); } while (0)
    for (int i = 0; i < 6; i++) PULL();
    CHECK(fabsf(buf[2] - 0.125f) < 1e-5f && fabsf(buf[3] - 0.0625f) < 1e-5f && buf[0] == 0 && buf[1] == 0);
    vsc_player_set_gain(p, 1, 4, 4); PULL();
    float jump = 0; for (uint32_t i = 1; i < BLOCK; i++) jump = fmaxf(jump, fabsf(buf[i * 4 + 2] - buf[i * 4 - 2]));
    CHECK(jump < 0.02f);                                    // glides
    for (int i = 0; i < 5; i++) PULL();
    CHECK(buf[2] <= 0.9801f && buf[2] > 0.9f);              // limited, not clipped
    vsc_player_set_stereo(p, -1, -1, 1); vsc_player_set_output(p, 0, 3);
    for (uint32_t i = 0; i < 3; i++) vsc_player_set_gain(p, i, 1, 1);
    for (int i = 0; i < 3; i++) PULL();
    CHECK(buf[3] == 0.25f && buf[0] == 0 && fabsf(buf[1] - 0.9f) < 1e-6f);
    vsc_player_destroy(p);

    float l[3] = { 1, 0, 0 }, r[3] = { 0.5f, 0, 0 }; double at = 0;
    const char *o = path("mix.wav"); vsc_wav_info i;
    CHECK(!vsc_export_mix(ps, l, r, 3, 1, 1000, 199500, o, keep, &at) && at == 1);
    CHECK(!vsc_wav_read_info(o, &i) && i.channels == 2 && i.frames == 199500 && i.bits == 24);
    int fd = open(o, O_RDONLY); uint8_t raw[6]; size_t got; float two[2]; vsc_pread_all(fd, raw, 6, i.data_offset, &got);
    vsc_wav_info m = { .channels = 1, .bits = 24 }; vsc_wav_decode(two, raw, 2, &m);
    CHECK(two[0] == 0.25f && two[1] == 0.125f);
    vsc_pread_all(fd, raw, 6, i.data_offset + 199400 * 6, &got); vsc_wav_decode(two, raw, 2, &m); CHECK(two[0] == 0);   // past the end
    close(fd);
    CHECK(vsc_export_mix(ps, l, r, 3, 1, 0, 100, o, NULL, NULL) == EEXIST && !vsc_wav_read_info(o, &i) && i.frames == 199500);
    CHECK(vsc_export_mix(ps, l, r, 3, 1, 0, 100, path("stop.wav"), cancel, NULL) == ECANCELED && access(path("stop.wav"), F_OK) != 0);
    CHECK(!vsc_export_part(ps[2], 777, 90001, path("part.wav"), keep, &at));
    uint64_t n, bad = 0; int32_t *d = load24(path("part.wav"), &n); CHECK(n == 90001);
    for (uint64_t k = 0; k < n; k++) if (d[k] != (int32_t)((777 + k) % 100000)) bad++;
    CHECK(bad == 0); free(d);
}

static void test_concurrent(void) {
    const char *ps[1] = { path("exact-0.wav") }; int32_t o[1] = { 0 }; int err; char n[64][64], pre[32];
    vsc_capture *c = vsc_capture_create(); vsc_capture_mark_restart(c, RATE);
    vsc_player *p = vsc_player_create(ps, o, 1, RATE, 1, &err); vsc_player_set_playing(p, true);
    void *x[2] = { c, p }; pthread_t th; atomic_store(&run, 1); pthread_create(&th, NULL, audio_thread, x);
    int32_t m[4] = { 0, 1, 2, 3 };
    for (int i = 0; i < 25; i++) {
        snprintf(pre, 32, "con%d", i); vsc_recorder *r = rec(pre, 4, 1, i & 1 ? 32 : 24, n);
        if (i % 3 == 0) vsc_capture_set_history(c, m, 4, RATE, 2);
        vsc_capture_attach(c, r, 0, NULL); vsc_capture_set_meters(c, m, 4);
        for (int k = 0; k < 10; k++) { vsc_player_status ps_; vsc_recorder_status rs; vsc_player_seek(p, (uint64_t)k * 9000); vsc_player_get_status(p, &ps_); vsc_recorder_get_status(r, &rs); vsc_capture_take_peak(c, 1); vsc_sleep_ms(3); }
        CHECK(finish(c, r).state == VSC_REC_FINISHED); vsc_recorder_release(r);
    }
    atomic_store(&run, 0); pthread_join(th, NULL); vsc_player_destroy(p); vsc_capture_destroy(c);
}

int main(void) {
    snprintf(dir, sizeof dir, "%s/vsc-test-XXXXXX", getenv("TMPDIR") ? getenv("TMPDIR") : "/tmp");
    if (!mkdtemp(dir)) return 2;
    #define RUN(t) do { int before = failures; t(); printf("%s %s\n", failures == before ? "ok  " : "FAIL", #t); fflush(stdout); } while (0)
    RUN(test_exact); RUN(test_stall_keeps_sync); RUN(test_outage_and_overload); RUN(test_failures);
    RUN(test_repair); RUN(test_player); RUN(test_history); RUN(test_mix_and_export); RUN(test_concurrent);
    char cmd[600]; snprintf(cmd, sizeof cmd, "rm -rf '%s'", dir); if (system(cmd)) return 2;
    printf(failures ? "%d FAILURES\n" : "all core tests passed\n", failures);
    return failures != 0;
}
