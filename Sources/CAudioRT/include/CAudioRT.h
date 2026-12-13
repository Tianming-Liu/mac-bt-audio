#ifndef CAUDIORT_H
#define CAUDIORT_H
#include <CoreAudio/CoreAudio.h>
#include <stdbool.h>
#include <stdint.h>

typedef struct { float left, right; } RTFrame;
typedef struct RTRing RTRing;
typedef struct RTDelay RTDelay;
typedef struct RTRoute RTRoute;
typedef struct RTCapture RTCapture;

bool rt_atomics_lock_free(void);
RTRing *rt_ring_create(uint32_t capacity);
void rt_ring_destroy(RTRing *ring);
// Reset requires both producer and consumer to be stopped.
void rt_ring_reset(RTRing *ring);
bool rt_ring_write(RTRing *ring, RTFrame frame);
bool rt_ring_read(RTRing *ring, RTFrame *frame);
uint32_t rt_ring_level(const RTRing *ring);
uint64_t rt_ring_overflows(const RTRing *ring);
uint64_t rt_ring_underruns(const RTRing *ring);

typedef struct RTResampler RTResampler;
RTResampler *rt_resampler_create(double input_rate, double output_rate);
void rt_resampler_destroy(RTResampler *state);
double rt_resampler_ppm(const RTResampler *state);
void rt_resampler_adjust(RTResampler *state, double requested_ppm, double seconds);
bool rt_resampler_read(RTResampler *state, RTRing *ring, RTFrame *frame);

enum { RT_DELAY_MAX_MS = 500, RT_DELAY_TOTAL_MAX_MS = 1000 };
RTDelay *rt_delay_create(double rate, uint32_t initial_ms);
void rt_delay_destroy(RTDelay *delay);
void rt_delay_set(RTDelay *delay, uint32_t milliseconds);
RTFrame rt_delay_process(RTDelay *delay, RTFrame frame);

typedef struct { float value, target, step; uint32_t remaining; } RTGain;
void rt_gain_set(RTGain *gain, float target, uint32_t frames);
float rt_gain_next(RTGain *gain);

typedef struct {
    uint32_t buffers, frames, left_stride, right_stride;
    uint64_t invalid_callbacks;
} RTBufferStats;

typedef struct {
    uint32_t level, target_frames, filtered_frames;
    uint64_t overflows, underruns, resyncs;
    uint64_t output_callbacks, output_frames, output_audible_frames;
    float peak;
    int32_t output_ppm, correction_ppm;
    bool running;
    RTBufferStats buffers;
} RTRouteStats;

RTRoute *rt_route_create(double output_rate, uint32_t initial_ms, uint32_t left, uint32_t right);
void rt_route_destroy(RTRoute *route);
// Configure with the output IOProc running, before starting the capture IOProc.
bool rt_route_configure(RTRoute *route, double input_rate, double lead_seconds);
void rt_route_set_volume(RTRoute *route, uint32_t percent, bool muted);
void rt_route_set_delay(RTRoute *route, uint32_t milliseconds);
RTRouteStats rt_route_stats(const RTRoute *route);
OSStatus rt_route_register(AudioDeviceID device, RTRoute *route, AudioDeviceIOProcID *proc);

RTCapture *rt_capture_create(RTRoute *const *routes, uint32_t count, double rate);
void rt_capture_destroy(RTCapture *capture);
uint64_t rt_capture_frames(const RTCapture *capture);
uint64_t rt_capture_audible_frames(const RTCapture *capture);
typedef struct { int32_t ppm; uint32_t callbacks_millihz; } RTCaptureCadence;
RTCaptureCadence rt_capture_cadence(const RTCapture *capture);
RTBufferStats rt_capture_buffers(const RTCapture *capture);
OSStatus rt_capture_register(AudioDeviceID device, RTCapture *capture, AudioDeviceIOProcID *proc);
// Core Audio IOProcs, also usable with synthetic buffers and timestamps.
OSStatus rt_route_io(AudioObjectID device, const AudioTimeStamp *now,
                     const AudioBufferList *input, const AudioTimeStamp *in_time,
                     AudioBufferList *output, const AudioTimeStamp *out_time, void *context);
OSStatus rt_capture_io(AudioObjectID device, const AudioTimeStamp *now,
                       const AudioBufferList *input, const AudioTimeStamp *in_time,
                       AudioBufferList *output, const AudioTimeStamp *out_time, void *context);
#endif
