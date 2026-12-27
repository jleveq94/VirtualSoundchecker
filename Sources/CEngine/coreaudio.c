#ifdef __APPLE__
#include "internal.h"
#include <mach/mach_time.h>
#include <pthread.h>

static mach_timebase_info_data_t timebase;
static void init_timebase(void) { mach_timebase_info(&timebase); }
__attribute__((constructor)) static void setup(void) { init_timebase(); }

static uint64_t host_ns(uint64_t t) {
    return (uint64_t)((__uint128_t)t * timebase.numer / timebase.denom);
}

OSStatus vsc_capture_ioproc(AudioObjectID dev, const AudioTimeStamp *now, const AudioBufferList *in,
                            const AudioTimeStamp *in_time, AudioBufferList *out,
                            const AudioTimeStamp *out_time, void *client) {
    (void)dev; (void)out; (void)out_time;
    vsc_in_view v[VSC_MAX_CHANNELS];
    uint32_t n = 0, frames = 0;
    for (UInt32 b = 0; in && b < in->mNumberBuffers; b++) {
        const AudioBuffer *buf = &in->mBuffers[b];
        if (!buf->mNumberChannels) continue;
        uint32_t f = buf->mDataByteSize / (buf->mNumberChannels * (UInt32)sizeof(float));
        if (!frames || (f && f < frames)) frames = f;
        for (UInt32 c = 0; c < buf->mNumberChannels && n < VSC_MAX_CHANNELS; c++, n++)
            v[n] = (vsc_in_view){ buf->mData ? (const float *)buf->mData + c : NULL, buf->mNumberChannels };
    }
    if (!frames) return noErr;
    bool host_ok = in_time && (in_time->mFlags & kAudioTimeStampHostTimeValid);
    uint64_t t = host_ns(host_ok ? in_time->mHostTime : now->mHostTime);
    bool s_ok = in_time && (in_time->mFlags & kAudioTimeStampSampleTimeValid);
    vsc_capture_process(client, v, n, frames, t, s_ok ? in_time->mSampleTime : 0, s_ok);
    return noErr;
}

OSStatus vsc_player_ioproc(AudioObjectID dev, const AudioTimeStamp *now, const AudioBufferList *in,
                           const AudioTimeStamp *in_time, AudioBufferList *out,
                           const AudioTimeStamp *out_time, void *client) {
    (void)dev; (void)now; (void)in; (void)in_time; (void)out_time;
    vsc_out_view v[VSC_MAX_CHANNELS];
    uint32_t n = 0, frames = 0;
    for (UInt32 b = 0; out && b < out->mNumberBuffers; b++) {
        AudioBuffer *buf = &out->mBuffers[b];
        if (!buf->mNumberChannels) continue;
        uint32_t f = buf->mDataByteSize / (buf->mNumberChannels * (UInt32)sizeof(float));
        if (!frames || (f && f < frames)) frames = f;
        for (UInt32 c = 0; c < buf->mNumberChannels && n < VSC_MAX_CHANNELS; c++, n++)
            v[n] = (vsc_out_view){ buf->mData ? (float *)buf->mData + c : NULL, buf->mNumberChannels };
    }
    if (frames) vsc_player_process(client, v, n, frames);
    return noErr;
}
#endif
