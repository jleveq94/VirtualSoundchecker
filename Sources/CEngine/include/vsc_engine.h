// Virtual Soundchecker real-time core.
//
// Threading model
//   audio thread   : vsc_capture_process / vsc_player_process. Never allocates, locks, or does I/O.
//   writer thread  : one per recorder. Owns the files.
//   reader thread  : one per player. Owns the files.
//   control thread : everything else. Calls on one object must be serialised by the caller.
#ifndef VSC_ENGINE_H
#define VSC_ENGINE_H

#pragma clang diagnostic ignored "-Wnullability-completeness"

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define VSC_MAX_CHANNELS 512
#define VSC_MAX_RECORDERS 4
#define VSC_NO_CHANNEL (-1)

/// One device channel inside a (possibly interleaved) buffer.
typedef struct { const float *data; uint32_t stride; } vsc_in_view;
typedef struct { float *data; uint32_t stride; } vsc_out_view;

// ---------------------------------------------------------------- WAV

typedef struct {
    uint32_t sample_rate;
    uint16_t channels;
    uint16_t bits;       // 16, 24, 32
    bool is_float;
    uint64_t data_offset;
    uint64_t frames;     // never more than the file really contains
} vsc_wav_info;

/// Returns 0 or an errno value.
int vsc_wav_read_info(const char *path, vsc_wav_info *out);
/// Rewrites a header left stale by a crash or power loss. Audio data is never modified.
/// Returns 0 or an errno value. `changed` may be NULL.
int vsc_wav_repair(const char *path, bool *changed);

// ---------------------------------------------------------------- Recorder

typedef struct vsc_recorder vsc_recorder;

typedef struct {
    uint32_t sample_rate;
    uint32_t bits;             // 24 (PCM) or 32 (float)
    uint32_t track_count;
    double buffer_seconds;     // how long the disk may stall before audio is lost
    uint32_t sync_interval_ms; // upper bound on audio lost to a power cut
} vsc_recorder_config;

typedef enum {
    VSC_REC_RUNNING = 0,
    VSC_REC_FINISHED = 1,
    VSC_REC_FAILED = 2,
} vsc_recorder_state;

typedef struct {
    vsc_recorder_state state;
    int error;                 // errno of the failure when FAILED
    uint64_t timeline_frames;  // length of the take including silence inserted for gaps
    uint64_t written_frames;   // safely handed to the filesystem
    uint64_t dropped_frames;   // audio lost because the disk could not keep up
    uint64_t gap_frames;       // silence inserted because the device delivered nothing
    uint32_t gap_count;
    double buffer_fill;        // 0...1
    uint64_t heartbeat;        // changes while the writer thread is making progress
} vsc_recorder_status;

/// `input_channels[i]` is the zero-based device channel for track i. Returns NULL and sets `err`.
vsc_recorder *vsc_recorder_create(const vsc_recorder_config *cfg, const char *const *paths,
                                  const int32_t *input_channels, int *err);
void vsc_recorder_get_status(vsc_recorder *r, vsc_recorder_status *out);
/// Asks the writer to drain, finalise headers and finish. The recorder must be detached first.
void vsc_recorder_request_stop(vsc_recorder *r);
/// Drops the caller's reference. Never blocks: if the writer thread is stuck in the kernel on a
/// dead drive it frees the object itself if it ever returns.
void vsc_recorder_release(vsc_recorder *r);
/// Test hook: makes the writer behave as if the disk stalled / failed.
void vsc_recorder_test_set_fault(vsc_recorder *r, int stall, int err);

// ---------------------------------------------------------------- Capture

typedef struct vsc_capture vsc_capture;

vsc_capture *vsc_capture_create(void);
/// The device callback must be stopped.
void vsc_capture_destroy(vsc_capture *c);
/// Which device channel each meter follows. VSC_NO_CHANNEL for none.
void vsc_capture_set_meters(vsc_capture *c, const int32_t *input_channels, uint32_t count);
/// Keeps the last `seconds` of these inputs in memory so recordings can begin before they were
/// asked for. Replaces any earlier history. count == 0 turns it off. Returns false if out of memory.
bool vsc_capture_set_history(vsc_capture *c, const int32_t *input_channels, uint32_t count,
                             double sample_rate, double seconds);
/// Position in the history, in frames. 0 without one.
uint64_t vsc_capture_history_position(vsc_capture *c);
/// Starts recording from history position `from`, or the oldest audio still held after it.
/// UINT64_MAX starts now. `history` receives the frames taken from the past and may be NULL.
/// Returns false when every slot is taken.
bool vsc_capture_attach(vsc_capture *c, vsc_recorder *r, uint64_t from, uint64_t *_Nullable history);
/// Smoothed share of each buffer period the audio callback uses. 1 is overload.
float vsc_capture_load(vsc_capture *c);
/// After this returns the audio thread will never touch `r` again.
void vsc_capture_detach(vsc_capture *c, vsc_recorder *r);
/// Call before (re)starting a device. The time since the last buffer becomes silence, so
/// everything after an outage still lines up with the clock.
void vsc_capture_mark_restart(vsc_capture *c, double sample_rate);
uint64_t vsc_capture_callback_count(vsc_capture *c);
/// Peak since the previous call, then resets. Linear.
float vsc_capture_take_peak(vsc_capture *c, uint32_t meter);
uint64_t vsc_capture_clip_count(vsc_capture *c, uint32_t meter);
void vsc_capture_process(vsc_capture *c, const vsc_in_view *in, uint32_t in_count, uint32_t frames,
                         uint64_t host_ns, double sample_time, bool sample_time_valid);

// ---------------------------------------------------------------- Player

typedef struct vsc_player vsc_player;

typedef struct {
    uint64_t position;    // frames
    uint64_t length;
    bool playing;
    bool finished;
    int error;            // errno of the first read failure
    uint64_t underruns;
    uint64_t callbacks;
} vsc_player_status;

/// Opens mono WAVs (first channel of multichannel files). NULL paths are silent tracks.
/// `output_channels[i]` may be VSC_NO_CHANNEL.
vsc_player *vsc_player_create(const char *const *paths, const int32_t *output_channels,
                              uint32_t track_count, uint32_t sample_rate, double buffer_seconds,
                              int *err);
/// The device callback must be stopped.
void vsc_player_destroy(vsc_player *p);
void vsc_player_set_playing(vsc_player *p, bool playing);
void vsc_player_seek(vsc_player *p, uint64_t frame);
/// end == 0 disables looping.
void vsc_player_set_loop(vsc_player *p, uint64_t start, uint64_t end);
/// Left and right gains. Only `left` is used when tracks go to their own outputs.
void vsc_player_set_gain(vsc_player *p, uint32_t track, float left, float right);
void vsc_player_set_output(vsc_player *p, uint32_t track, int32_t output_channel);
/// Mixes every track to one pair of outputs through a limiter. left < 0 returns to one output per track.
void vsc_player_set_stereo(vsc_player *p, int32_t left, int32_t right, float master);
float vsc_player_take_peak(vsc_player *p, uint32_t track);
void vsc_player_get_status(vsc_player *p, vsc_player_status *out);
void vsc_player_process(vsc_player *p, const vsc_out_view *out, uint32_t out_count, uint32_t frames);

// ---------------------------------------------------------------- Export

/// Called with 0...1. Return false to cancel.
typedef bool (*vsc_progress)(void *_Nullable context, double fraction);

/// Mixes part of a recording to a new 24-bit stereo WAV. Never overwrites. An unfinished file is removed.
/// Returns 0 or an errno value (ECANCELED when cancelled). NULL paths are silent.
int vsc_export_mix(const char *const *paths, const float *left, const float *right, uint32_t count,
                   float master, uint64_t start, uint64_t frames, const char *out,
                   vsc_progress _Nullable progress, void *_Nullable context);
/// Copies part of a mono WAV to a new file, bit for bit.
int vsc_export_part(const char *in, uint64_t start, uint64_t frames, const char *out,
                    vsc_progress _Nullable progress, void *_Nullable context);

uint64_t vsc_now_ns(void);

#ifdef __cplusplus
}
#endif

#ifdef __APPLE__
#include <CoreAudio/CoreAudio.h>
#ifdef __cplusplus
extern "C" {
#endif
/// AudioDeviceIOProcs. Client data is the vsc_capture / vsc_player.
OSStatus vsc_capture_ioproc(AudioObjectID dev, const AudioTimeStamp *_Nonnull now,
                            const AudioBufferList *_Nonnull in, const AudioTimeStamp *_Nonnull in_time,
                            AudioBufferList *_Nonnull out, const AudioTimeStamp *_Nonnull out_time,
                            void *_Nullable client);
OSStatus vsc_player_ioproc(AudioObjectID dev, const AudioTimeStamp *_Nonnull now,
                            const AudioBufferList *_Nonnull in, const AudioTimeStamp *_Nonnull in_time,
                            AudioBufferList *_Nonnull out, const AudioTimeStamp *_Nonnull out_time,
                            void *_Nullable client);
#ifdef __cplusplus
}
#endif
#endif

#endif
