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
    vsc_capture_mark_restart(c, RATE); vsc_capture_attach(c, r);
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
    vsc_capture_mark_restart(c, RATE); vsc_capture_attach(c, r);
    uint64_t f = 0;
    for (int i = 0; i < 100; i++, f += BLOCK) { feed(c, &b, f, BLOCK, 0, (double)f, true); vsc_sleep_ms(1); }
    vsc_recorder_test_set_fault(r, 1, 0);
    for (int i = 0; i < 300; i++, f += BLOCK) feed(c, &b, f, BLOCK, 0, (double)f, true);   // 3.2 s into a 1 s buffer
    vsc_recorder_test_set_fault(r, 0, 0); vsc_sleep_ms(200);
    uint64_t resume = f;
    for (int i = 0; i < 100; i++, f += BLOCK) { feed(c, &b, f, BLOCK, 0, (double)f, true); vsc_sleep_ms(1); }
    vsc_recorder_status s = finish(c, r); vsc_recorder_release(r);
    CHECK(s.state == VSC_REC_FINISHED && s.dropped_frames > 0 && s.written_frames == f && s.timeline_frames == f);
    uint64_t got, bad = 0; int32_t *d = load24(path(n[0]), &got);
    for (uint64_t k = 0; k < got; k++) bad += d[k] != 0 && d[k] != code(1, k);
    for (uint64_t k = resume; k < got; k++) bad += d[k] != code(1, k);
    CHECK(got == f && bad == 0); free(d);
    vsc_capture_destroy(c); free(b.buf);
}

static void test_outage_and_overload(void) {
    char n[64][64]; vsc_capture *c = vsc_capture_create(); block_t b = block_make(1);
    vsc_recorder *r = rec("gap", 1, 4, 24, n);
    vsc_capture_mark_restart(c, RATE); vsc_capture_attach(c, r);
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
    vsc_capture_mark_restart(c, RATE); CHECK(vsc_capture_attach(c, bad)); CHECK(vsc_capture_attach(c, good));
    CHECK(vsc_capture_attach(c, good) && vsc_capture_attach(c, good) && !vsc_capture_attach(c, good));   // slots are bounded
    vsc_capture_detach(c, good); vsc_capture_attach(c, good);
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
static void test_concurrent(void) {
    const char *ps[1] = { path("exact-0.wav") }; int32_t o[1] = { 0 }; int err; char n[64][64], pre[32];
    vsc_capture *c = vsc_capture_create(); vsc_capture_mark_restart(c, RATE);
    vsc_player *p = vsc_player_create(ps, o, 1, RATE, 1, &err); vsc_player_set_playing(p, true);
    void *x[2] = { c, p }; pthread_t th; atomic_store(&run, 1); pthread_create(&th, NULL, audio_thread, x);
    int32_t m[4] = { 0, 1, 2, 3 };
    for (int i = 0; i < 25; i++) {
        snprintf(pre, 32, "con%d", i); vsc_recorder *r = rec(pre, 4, 1, i & 1 ? 32 : 24, n);
        vsc_capture_attach(c, r); vsc_capture_set_meters(c, m, 4);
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
    RUN(test_repair); RUN(test_player); RUN(test_concurrent);
    char cmd[600]; snprintf(cmd, sizeof cmd, "rm -rf '%s'", dir); if (system(cmd)) return 2;
    printf(failures ? "%d FAILURES\n" : "all core tests passed\n", failures);
    return failures != 0;
}
