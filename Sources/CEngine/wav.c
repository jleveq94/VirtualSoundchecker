#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include "internal.h"
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <math.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#ifdef __APPLE__
#include <pthread/qos.h>
#endif

static void p16(uint8_t *p, uint16_t v) { p[0] = v & 255; p[1] = v >> 8; }
static void p32(uint8_t *p, uint32_t v) { for (int i = 0; i < 4; i++) p[i] = (v >> (8 * i)) & 255; }
static void p64(uint8_t *p, uint64_t v) { for (int i = 0; i < 8; i++) p[i] = (v >> (8 * i)) & 255; }
static uint16_t g16(const uint8_t *p) { return (uint16_t)(p[0] | p[1] << 8); }
static uint32_t g32(const uint8_t *p) {
    return (uint32_t)p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24;
}

int vsc_pwrite_all(int fd, const void *buf, size_t len, uint64_t off) {
    const uint8_t *b = buf;
    while (len) {
        ssize_t n = pwrite(fd, b, len, (off_t)off);
        if (n < 0) { if (errno == EINTR) continue; return errno; }
        if (n == 0) return EIO;
        b += n; off += (uint64_t)n; len -= (size_t)n;
    }
    return 0;
}

int vsc_pread_all(int fd, void *buf, size_t len, uint64_t off, size_t *got) {
    uint8_t *b = buf;
    *got = 0;
    while (len) {
        ssize_t n = pread(fd, b, len, (off_t)off);
        if (n < 0) { if (errno == EINTR) continue; return errno; }
        if (n == 0) break;
        b += n; off += (uint64_t)n; len -= (size_t)n; *got += (size_t)n;
    }
    return 0;
}

void vsc_flush_file(int fd) {
#ifdef F_BARRIERFSYNC
    if (fcntl(fd, F_BARRIERFSYNC) == 0) return;
#endif
    fsync(fd);
}

void vsc_sleep_ms(uint32_t ms) {
    struct timespec t = { ms / 1000, (long)(ms % 1000) * 1000000L };
    nanosleep(&t, NULL);
}

void vsc_thread_high_priority(void) {
#ifdef __APPLE__
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
#endif
}

void vsc_lock_memory(void *p, size_t n) {
    memset(p, 0, n);      // fault every page in now, not on the audio thread
    (void)mlock(p, n);    // best effort: keeps it out of swap
}

uint64_t vsc_now_ns(void) {
    struct timespec t;
#ifdef __APPLE__
    clock_gettime(CLOCK_UPTIME_RAW, &t);   // same clock as mach_absolute_time / CoreAudio host time
#else
    clock_gettime(CLOCK_MONOTONIC, &t);
#endif
    return (uint64_t)t.tv_sec * 1000000000ull + (uint64_t)t.tv_nsec;
}

void vsc_wav_build_header(uint8_t *h, uint32_t rate, uint16_t channels, uint16_t bits,
                          bool is_float, uint64_t data_bytes) {
    uint16_t block = (uint16_t)(channels * (bits / 8));
    uint64_t riff = VSC_WAV_HEADER_SIZE - 8 + data_bytes + (data_bytes & 1);
    bool big = riff > 0xFFFFFFFFull;
    memset(h, 0, VSC_WAV_HEADER_SIZE);
    memcpy(h, big ? "RF64" : "RIFF", 4);
    p32(h + 4, big ? 0xFFFFFFFFu : (uint32_t)riff);
    memcpy(h + 8, "WAVE", 4);
    // Space for the 64-bit sizes is reserved up front, so passing 4 GB is just a header rewrite.
    memcpy(h + 12, big ? "ds64" : "JUNK", 4);
    p32(h + 16, 28);
    if (big) {
        p64(h + 20, riff);
        p64(h + 28, data_bytes);
        p64(h + 36, data_bytes / block);
    }
    memcpy(h + 48, "fmt ", 4);
    p32(h + 52, 16);
    p16(h + 56, is_float ? 3 : 1);
    p16(h + 58, channels);
    p32(h + 60, rate);
    p32(h + 64, rate * block);
    p16(h + 68, block);
    p16(h + 70, bits);
    memcpy(h + 72, "data", 4);
    p32(h + 76, big ? 0xFFFFFFFFu : (uint32_t)data_bytes);
}

static int parse(int fd, vsc_wav_info *out, uint64_t *file_size) {
    struct stat st;
    if (fstat(fd, &st)) return errno;
    uint64_t size = (uint64_t)st.st_size;
    *file_size = size;
    uint8_t b[40];
    size_t got;
    int e = vsc_pread_all(fd, b, 12, 0, &got);
    if (e) return e;
    if (got < 12 || (memcmp(b, "RIFF", 4) && memcmp(b, "RF64", 4)) || memcmp(b + 8, "WAVE", 4)) return EINVAL;
    memset(out, 0, sizeof *out);
    uint64_t pos = 12, ds64_data = 0;
    bool have_fmt = false;
    while (pos + 8 <= size) {
        if ((e = vsc_pread_all(fd, b, 8, pos, &got))) return e;
        if (got < 8) break;
        uint32_t len = g32(b + 4);
        if (!memcmp(b, "data", 4)) {
            if (!have_fmt) return EINVAL;
            uint32_t block = (uint32_t)out->channels * (out->bits / 8);
            uint64_t avail = size - (pos + 8);
            uint64_t bytes = len == 0xFFFFFFFFu && ds64_data ? ds64_data : len;
            // Size 0 or past the end means the header was never finalised: trust the file length.
            if (bytes == 0 || bytes > avail) bytes = avail;
            out->data_offset = pos + 8;
            out->frames = bytes / block;
            return 0;
        }
        if (!memcmp(b, "fmt ", 4)) {
            if ((e = vsc_pread_all(fd, b, len < 40 ? len : 40, pos + 8, &got))) return e;
            if (got < 16) return EINVAL;
            uint16_t tag = g16(b);
            if (tag == 0xFFFE && got >= 26) tag = g16(b + 24);
            out->channels = g16(b + 2);
            out->sample_rate = g32(b + 4);
            out->bits = g16(b + 14);
            out->is_float = tag == 3;
            bool ok = (tag == 1 && (out->bits == 16 || out->bits == 24 || out->bits == 32)) ||
                      (tag == 3 && out->bits == 32);
            if (!ok || !out->channels || !out->sample_rate) return EINVAL;
            have_fmt = true;
        } else if (!memcmp(b, "ds64", 4)) {
            if ((e = vsc_pread_all(fd, b, 16, pos + 8, &got))) return e;
            if (got == 16) ds64_data = (uint64_t)g32(b + 8) | (uint64_t)g32(b + 12) << 32;
        }
        pos += 8 + (uint64_t)len + (len & 1);
    }
    return EINVAL;
}

int vsc_wav_read_info(const char *path, vsc_wav_info *out) {
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return errno;
    uint64_t size;
    int e = parse(fd, out, &size);
    close(fd);
    return e;
}

int vsc_wav_repair(const char *path, bool *changed) {
    if (changed) *changed = false;
    int fd = open(path, O_RDWR | O_CLOEXEC);
    if (fd < 0) return errno;
    vsc_wav_info i;
    uint64_t size;
    int e = parse(fd, &i, &size);
    // Only touch files with exactly the layout this app writes.
    if (!e && i.data_offset != VSC_WAV_HEADER_SIZE) e = EINVAL;
    if (!e) {
        uint32_t block = (uint32_t)i.channels * (i.bits / 8);
        uint64_t bytes = (size - VSC_WAV_HEADER_SIZE) / block * block;
        uint8_t now[VSC_WAV_HEADER_SIZE], want[VSC_WAV_HEADER_SIZE];
        size_t got;
        vsc_wav_build_header(want, i.sample_rate, i.channels, i.bits, i.is_float, bytes);
        e = vsc_pread_all(fd, now, sizeof now, 0, &got);
        if (!e && memcmp(now, want, sizeof now)) {
            e = vsc_pwrite_all(fd, want, sizeof want, 0);
            // A torn final sample would otherwise make the chunk run past its declared size.
            if (!e && ftruncate(fd, (off_t)(VSC_WAV_HEADER_SIZE + bytes + (bytes & 1)))) e = errno;
            if (!e) { fsync(fd); if (changed) *changed = true; }
        }
    }
    close(fd);
    return e;
}

void vsc_wav_decode(float *dst, const uint8_t *b, size_t n, const vsc_wav_info *i) {
    size_t block = (size_t)i->channels * (i->bits / 8);
    for (size_t k = 0; k < n; k++, b += block) {
        if (i->is_float) memcpy(&dst[k], b, 4);
        else if (i->bits == 16) dst[k] = (float)(int16_t)(b[0] | b[1] << 8) / 32768.0f;
        else if (i->bits == 24)
            dst[k] = (float)((int32_t)((uint32_t)b[0] << 8 | (uint32_t)b[1] << 16 | (uint32_t)b[2] << 24) >> 8) / 8388608.0f;
        else dst[k] = (float)((double)(int32_t)((uint32_t)b[0] | (uint32_t)b[1] << 8 | (uint32_t)b[2] << 16 | (uint32_t)b[3] << 24) / 2147483648.0);
    }
}

void vsc_wav_encode(uint8_t *dst, const float *src, uint32_t n, uint32_t bits) {
    if (bits == 32) { memcpy(dst, src, (size_t)n * 4); return; }
    for (uint32_t i = 0; i < n; i++) {
        float x = src[i] * 8388608.0f;
        // Written so NaN falls through to 0.
        int32_t v = x >= 8388607.0f ? 8388607 : x <= -8388608.0f ? -8388608 : x == x ? (int32_t)lrintf(x) : 0;
        dst[0] = (uint8_t)v; dst[1] = (uint8_t)(v >> 8); dst[2] = (uint8_t)(v >> 16);
        dst += 3;
    }
}
