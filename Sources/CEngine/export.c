#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include "internal.h"
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define BLOCK 65536u

static int finish_file(int fd, const char *path, int e, uint32_t rate, uint16_t channels, uint16_t bits, bool is_float, uint64_t bytes) {
    uint8_t h[VSC_WAV_HEADER_SIZE], zero = 0;
    vsc_wav_build_header(h, rate, channels, bits, is_float, bytes);
    if (!e && (bytes & 1)) e = vsc_pwrite_all(fd, &zero, 1, VSC_WAV_HEADER_SIZE + bytes);
    if (!e) e = vsc_pwrite_all(fd, h, sizeof h, 0);
    if (!e && fsync(fd)) e = errno;
    if (close(fd) && !e) e = errno;
    if (e) unlink(path);        // only ever a file this function created
    return e;
}

int vsc_export_mix(const char *const *paths, const float *left, const float *right, uint32_t count, float master,
                   uint64_t start, uint64_t frames, const char *out, vsc_progress progress, void *context) {
    if (!count || count > VSC_MAX_CHANNELS || !frames) return EINVAL;
    int e = 0, fd = -1;
    uint32_t rate = 0;
    int *fds = malloc(count * sizeof *fds);
    vsc_wav_info *info = calloc(count, sizeof *info);
    float *mix = malloc(BLOCK * 2 * sizeof(float)), *one = malloc(BLOCK * sizeof(float));
    uint8_t *raw = malloc(BLOCK * 8);
    if (fds) for (uint32_t i = 0; i < count; i++) fds[i] = -1;
    if (!fds || !info || !mix || !one || !raw) e = ENOMEM;
    for (uint32_t i = 0; i < count && !e; i++) {
        if (!paths[i] || (left[i] == 0 && right[i] == 0)) continue;
        e = vsc_wav_read_info(paths[i], &info[i]);
        if (!e && info[i].channels != 1) e = EINVAL;
        if (!e && rate && info[i].sample_rate != rate) e = EINVAL;
        if (!e && (fds[i] = open(paths[i], O_RDONLY | O_CLOEXEC)) < 0) e = errno;
        if (!e) rate = info[i].sample_rate;
    }
    if (!e && !rate) e = EINVAL;        // nothing audible to mix
    if (!e && (fd = open(out, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0644)) < 0) e = errno;
    if (!e) {
        float env = 0, release = expf(-1.0f / (0.15f * (float)rate));
        uint64_t done = 0;
        while (done < frames && !e) {
            uint32_t n = frames - done < BLOCK ? (uint32_t)(frames - done) : BLOCK;
            memset(mix, 0, n * 2 * sizeof(float));
            for (uint32_t i = 0; i < count && !e; i++) {
                uint64_t at = start + done;
                if (fds[i] < 0 || at >= info[i].frames) continue;
                uint32_t k = info[i].frames - at < n ? (uint32_t)(info[i].frames - at) : n;
                size_t width = info[i].bits / 8, got;
                e = vsc_pread_all(fds[i], raw, k * width, info[i].data_offset + at * width, &got);
                if (!e && got < k * width) e = EIO;
                if (e) break;
                vsc_wav_decode(one, raw, k, &info[i]);
                for (uint32_t j = 0; j < k; j++) { mix[j * 2] += one[j] * left[i]; mix[j * 2 + 1] += one[j] * right[i]; }
            }
            if (e) break;
            for (uint32_t j = 0; j < n; j++) {
                mix[j * 2] *= master; mix[j * 2 + 1] *= master;
                vsc_limit(&mix[j * 2], &mix[j * 2 + 1], &env, release);
            }
            vsc_wav_encode(raw, mix, n * 2, 24);
            e = vsc_pwrite_all(fd, raw, (size_t)n * 6, VSC_WAV_HEADER_SIZE + done * 6);
            done += n;
            if (!e && progress && !progress(context, (double)done / (double)frames)) e = ECANCELED;
        }
        e = finish_file(fd, out, e, rate, 2, 24, false, frames * 6);
    }
    if (fds) for (uint32_t i = 0; i < count; i++) if (fds[i] >= 0) close(fds[i]);
    free(fds); free(info); free(mix); free(one); free(raw);
    return e;
}

int vsc_export_part(const char *in, uint64_t start, uint64_t frames, const char *out, vsc_progress progress, void *context) {
    vsc_wav_info i;
    int e = vsc_wav_read_info(in, &i);
    if (e) return e;
    if (i.channels != 1 || start >= i.frames || !frames) return EINVAL;
    if (frames > i.frames - start) frames = i.frames - start;
    size_t width = i.bits / 8;
    uint8_t *raw = malloc(BLOCK * width);
    if (!raw) return ENOMEM;
    int src = open(in, O_RDONLY | O_CLOEXEC);
    if (src < 0) { e = errno; free(raw); return e; }
    int fd = open(out, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0644);
    if (fd < 0) { e = errno; close(src); free(raw); return e; }
    for (uint64_t done = 0; done < frames && !e;) {
        size_t n = frames - done < BLOCK ? (size_t)(frames - done) : BLOCK, got;
        e = vsc_pread_all(src, raw, n * width, i.data_offset + (start + done) * width, &got);
        if (!e && got < n * width) e = EIO;
        if (!e) e = vsc_pwrite_all(fd, raw, n * width, VSC_WAV_HEADER_SIZE + done * width);
        done += n;
        if (!e && progress && !progress(context, (double)done / (double)frames)) e = ECANCELED;
    }
    e = finish_file(fd, out, e, i.sample_rate, 1, i.bits, i.is_float, frames * width);
    close(src);
    free(raw);
    return e;
}
