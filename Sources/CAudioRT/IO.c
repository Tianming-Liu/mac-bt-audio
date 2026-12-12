#include "RTInternal.h"

#include <mach/mach_time.h>
#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    uint64_t host;
    double sample, ppm;
} Clock;

struct RTRoute {
    RTRing *ring;
    RTDelay *delay;
    RTResampler resampler;
    RTGain gain;
    RTFrame last;
    Clock clock;
    double rate, input_rate, seconds_per_tick, lead;
    double level, target_level, settling_seconds;
    uint32_t left, right, prefill, fade_frames, resume_fade, tail;
    uint64_t seen_overflows;
    bool started;

    _Atomic uint64_t anchor, resyncs;
    _Atomic uint32_t volume, delay_ms, ready, running;
    _Atomic int32_t capture_ppm, drift_ppm;
};

struct RTCapture {
    Clock clock;
    double rate, seconds_per_tick;
    uint64_t anchor;
    uint32_t count;
    bool published;
    _Atomic uint64_t frames, audible_frames;
    RTRoute *routes[];
};

static double seconds_per_tick(void) {
    mach_timebase_info_data_t timebase;
    if (mach_timebase_info(&timebase) != KERN_SUCCESS || !timebase.denom) return 0;
    return (double)timebase.numer / timebase.denom * 1e-9;
}

static uint64_t host_time(const AudioTimeStamp *stamp) {
    return stamp && (stamp->mFlags & kAudioTimeStampHostTimeValid) ? stamp->mHostTime : 0;
}

static void update_clock(Clock *clock, const AudioTimeStamp *stamp, double rate, double tick) {
    uint64_t host = host_time(stamp);
    if (!host || !(stamp->mFlags & kAudioTimeStampSampleTimeValid)) return;
    if (clock->host && host >= clock->host && stamp->mSampleTime >= clock->sample) {
        double seconds = (host - clock->host) * tick;
        if (seconds < .5) return;
        double ppm = ((stamp->mSampleTime - clock->sample) / (seconds * rate) - 1) * 1e6;
        if (fabs(ppm) < 5000) clock->ppm += .2 * (ppm - clock->ppm);
    }
    clock->host = host;
    clock->sample = stamp->mSampleTime;
}

RTRoute *rt_route_create(double output_rate, uint32_t initial_ms, uint32_t left, uint32_t right) {
    RTRoute *route = calloc(1, sizeof(*route));
    if (!route) return NULL;
    route->seconds_per_tick = seconds_per_tick();
    route->delay = rt_delay_create(output_rate, initial_ms);
    if (!route->delay || route->seconds_per_tick <= 0) {
        rt_route_destroy(route);
        return NULL;
    }
    route->rate = output_rate;
    route->left = left;
    route->right = right;
    route->fade_frames = (uint32_t)lround(output_rate * .01);
    atomic_init(&route->anchor, 0);
    atomic_init(&route->resyncs, 0);
    atomic_init(&route->volume, 100);
    atomic_init(&route->delay_ms, initial_ms);
    atomic_init(&route->ready, 0);
    atomic_init(&route->running, 0);
    atomic_init(&route->capture_ppm, 0);
    atomic_init(&route->drift_ppm, 0);
    return route;
}

void rt_route_destroy(RTRoute *route) {
    if (!route) return;
    rt_ring_destroy(route->ring);
    rt_delay_destroy(route->delay);
    free(route);
}

bool rt_route_configure(RTRoute *route, double input_rate, double lead_seconds) {
    if (route->ring || !(input_rate >= 1000 && input_rate <= 768000) ||
        !(lead_seconds > 0 && lead_seconds <= 2)) return false;
    uint32_t capacity = 2;
    while (capacity < input_rate * (2 * lead_seconds + .25)) capacity *= 2;
    route->ring = rt_ring_create(capacity);
    if (!route->ring) return false;
    route->resampler = rt_resampler_init(input_rate, route->rate);
    route->input_rate = input_rate;
    route->lead = lead_seconds;
    route->prefill = (uint32_t)ceil(input_rate * lead_seconds);
    return true;
}

void rt_route_set_volume(RTRoute *route, uint32_t percent, bool muted) {
    atomic_store_explicit(&route->volume, muted ? 0 : percent > 100 ? 100 : percent, memory_order_relaxed);
}
void rt_route_set_delay(RTRoute *route, uint32_t milliseconds) {
    atomic_store_explicit(&route->delay_ms, milliseconds, memory_order_relaxed);
}

RTRouteStats rt_route_stats(const RTRoute *route) {
    return (RTRouteStats){
        .level = route->ring ? rt_ring_level(route->ring) : 0,
        .overflows = route->ring ? rt_ring_overflows(route->ring) : 0,
        .underruns = route->ring ? rt_ring_underruns(route->ring) : 0,
        .resyncs = atomic_load_explicit(&route->resyncs, memory_order_relaxed),
        .drift_ppm = atomic_load_explicit(&route->drift_ppm, memory_order_relaxed),
        .running = atomic_load_explicit(&route->running, memory_order_relaxed),
    };
}

typedef struct { float *samples; uint32_t stride; } Channel;

static Channel channel(const AudioBufferList *buffers, uint32_t index) {
    for (uint32_t i = 0; i < buffers->mNumberBuffers; ++i) {
        const AudioBuffer *buffer = &buffers->mBuffers[i];
        if (index < buffer->mNumberChannels) {
            if (!buffer->mData || buffer->mDataByteSize / sizeof(float) < buffer->mNumberChannels) break;
            return (Channel){(float *)buffer->mData + index, buffer->mNumberChannels};
        }
        index -= buffer->mNumberChannels;
    }
    return (Channel){0};
}

static uint32_t buffer_frames(const AudioBufferList *buffers, bool clear) {
    uint32_t frames = UINT32_MAX;
    for (uint32_t i = 0; i < buffers->mNumberBuffers; ++i) {
        const AudioBuffer *buffer = &buffers->mBuffers[i];
        if (clear && buffer->mData) memset(buffer->mData, 0, buffer->mDataByteSize);
        if (buffer->mNumberChannels && buffer->mData) {
            uint32_t length = buffer->mDataByteSize / sizeof(float) / buffer->mNumberChannels;
            if (length < frames) frames = length;
        }
    }
    return frames == UINT32_MAX ? 0 : frames;
}

static void reset_playback(RTRoute *route) {
    route->started = false;
    route->resampler.phase = 0;
    route->tail = route->fade_frames;
    rt_delay_clear(route->delay);
    atomic_fetch_add_explicit(&route->resyncs, 1, memory_order_relaxed);
    atomic_store_explicit(&route->running, 0, memory_order_relaxed);
}

static uint32_t prepare_output(RTRoute *route, const AudioTimeStamp *stamp, uint32_t frames) {
    update_clock(&route->clock, stamp, route->rate, route->seconds_per_tick);
    double ppm = atomic_load_explicit(&route->capture_ppm, memory_order_relaxed) - route->clock.ppm;
    atomic_store_explicit(&route->drift_ppm, (int32_t)lround(ppm), memory_order_relaxed);

    uint64_t overflows = rt_ring_overflows(route->ring);
    uint32_t level = rt_ring_level(route->ring);
    if (overflows != route->seen_overflows) {
        route->seen_overflows = overflows;
        reset_playback(route);
        if (level > route->prefill) {
            rt_ring_discard(route->ring, level - route->prefill);
            level = route->prefill;
        }
    }

    uint32_t start = 0;
    if (!route->started) {
        uint64_t anchor = atomic_load_explicit(&route->anchor, memory_order_relaxed);
        uint64_t host = host_time(stamp);
        uint32_t skip = 0;
        if (anchor && host) {
            if (host < anchor) {
                double offset = (anchor - host) * route->seconds_per_tick * route->rate;
                if (offset >= frames) return frames;
                start = (uint32_t)ceil(offset);
                if (start >= frames) return frames;
            } else {
                double late = (host - anchor) * route->seconds_per_tick * route->input_rate;
                skip = late >= level ? level : (uint32_t)late;
            }
        } else if (level < route->prefill) {
            return frames;
        }
        uint32_t minimum = (uint32_t)ceil((frames - start) * route->input_rate / route->rate) + 2;
        if (route->tail) return frames;
        if (level - skip < minimum) {
            if (skip) {
                atomic_store_explicit(&route->anchor, 0, memory_order_relaxed);
                if (level >= route->prefill) rt_ring_discard(route->ring, level - route->prefill);
                atomic_fetch_add_explicit(&route->resyncs, 1, memory_order_relaxed);
            }
            return frames;
        }
        if (skip) rt_ring_discard(route->ring, skip);
        atomic_store_explicit(&route->anchor, 0, memory_order_relaxed);
        level -= skip;
        route->target_level = route->level = level + start * (route->input_rate / route->rate);
        route->settling_seconds = 2;
        route->started = true;
        route->resume_fade = route->fade_frames;
        atomic_store_explicit(&route->running, 1, memory_order_relaxed);
    }

    double interval = frames / route->rate;
    route->level += fmin(1, interval / 2) * (level + start * (route->input_rate / route->rate) - route->level);
    if (route->settling_seconds > 0) {
        route->settling_seconds -= interval;
        route->target_level = route->level;
    }
    double relative_error = (route->level - route->target_level) / route->input_rate;
    double water_ppm = fmax(-750, fmin(750, relative_error * 100000));
    rt_resampler_adjust(&route->resampler, ppm + water_ppm, interval);
    return start;
}

static OSStatus output_proc(AudioObjectID device, const AudioTimeStamp *now,
                            const AudioBufferList *input, const AudioTimeStamp *in_time,
                            AudioBufferList *output, const AudioTimeStamp *out_time, void *context) {
    RTRoute *route = context;
    if (!output) return noErr;
    uint32_t frames = buffer_frames(output, true);
    if (!frames || !atomic_load_explicit(&route->ready, memory_order_acquire)) return noErr;
    Channel left = channel(output, route->left);
    Channel right = channel(output, route->right);
    rt_gain_set(&route->gain, atomic_load_explicit(&route->volume, memory_order_relaxed) / 100.f,
                route->fade_frames);
    rt_delay_set(route->delay, atomic_load_explicit(&route->delay_ms, memory_order_relaxed));
    uint32_t start = prepare_output(route, out_time, frames);
    for (uint32_t i = 0; i < frames; ++i) {
        RTFrame frame = {0};
        if (i >= start && route->started) {
            if (rt_resampler_read(&route->resampler, route->ring, &frame)) {
                frame = rt_delay_process(route->delay, frame);
                float gain = rt_gain_next(&route->gain);
                if (route->resume_fade) {
                    gain *= (float)(route->fade_frames - --route->resume_fade) / route->fade_frames;
                }
                frame.left *= gain;
                frame.right *= gain;
                route->last = frame;
            } else {
                reset_playback(route);
            }
        }
        if (route->tail) {
            float scale = (float)--route->tail / route->fade_frames;
            frame = (RTFrame){route->last.left * scale, route->last.right * scale};
            if (!route->tail) route->last = (RTFrame){0};
        }
        if (left.samples) {
            left.samples[i * left.stride] = left.samples == right.samples ?
                .5f * (frame.left + frame.right) : frame.left;
        }
        if (right.samples && right.samples != left.samples) right.samples[i * right.stride] = frame.right;
    }
    return noErr;
}

RTCapture *rt_capture_create(RTRoute *const *routes, uint32_t count, double rate) {
    RTCapture *capture = calloc(1, sizeof(*capture) + count * sizeof(*routes));
    if (!capture) return NULL;
    capture->seconds_per_tick = seconds_per_tick();
    if (capture->seconds_per_tick <= 0) {
        rt_capture_destroy(capture);
        return NULL;
    }
    capture->rate = rate;
    capture->count = count;
    memcpy(capture->routes, routes, count * sizeof(*routes));
    atomic_init(&capture->frames, 0);
    atomic_init(&capture->audible_frames, 0);
    return capture;
}

void rt_capture_destroy(RTCapture *capture) { free(capture); }
uint64_t rt_capture_frames(const RTCapture *capture) {
    return atomic_load_explicit(&capture->frames, memory_order_relaxed);
}
uint64_t rt_capture_audible_frames(const RTCapture *capture) {
    return atomic_load_explicit(&capture->audible_frames, memory_order_relaxed);
}

static OSStatus input_proc(AudioObjectID device, const AudioTimeStamp *now,
                           const AudioBufferList *input, const AudioTimeStamp *in_time,
                           AudioBufferList *output, const AudioTimeStamp *out_time, void *context) {
    RTCapture *capture = context;
    if (!input) return noErr;
    uint32_t frames = buffer_frames(input, false);
    if (!frames) return noErr;
    Channel left = channel(input, 0);
    Channel right = channel(input, 1);
    if (!left.samples) return noErr;
    if (!right.samples) right = left;

    update_clock(&capture->clock, in_time, capture->rate, capture->seconds_per_tick);
    uint64_t audible = 0;
    for (uint32_t i = 0; i < frames; ++i) {
        RTFrame frame = {left.samples[i * left.stride], right.samples[i * right.stride]};
        audible += (frame.left != 0 || frame.right != 0);
        for (uint32_t r = 0; r < capture->count; ++r) rt_ring_write(capture->routes[r]->ring, frame);
    }

    for (uint32_t r = 0; r < capture->count; ++r) {
        RTRoute *route = capture->routes[r];
        atomic_store_explicit(&route->capture_ppm, (int32_t)lround(capture->clock.ppm), memory_order_relaxed);
        if (!capture->published) {
            uint64_t host = host_time(in_time);
            uint64_t anchor = host ? host + (uint64_t)(route->lead / route->seconds_per_tick) : 0;
            atomic_store_explicit(&route->anchor, anchor, memory_order_relaxed);
            atomic_store_explicit(&route->ready, 1, memory_order_release);
        }
    }
    capture->published = true;
    atomic_fetch_add_explicit(&capture->frames, frames, memory_order_relaxed);
    atomic_fetch_add_explicit(&capture->audible_frames, audible, memory_order_relaxed);
    return noErr;
}

OSStatus rt_route_register(AudioDeviceID device, RTRoute *route, AudioDeviceIOProcID *proc) {
    return AudioDeviceCreateIOProcID(device, output_proc, route, proc);
}
OSStatus rt_capture_register(AudioDeviceID device, RTCapture *capture, AudioDeviceIOProcID *proc) {
    return AudioDeviceCreateIOProcID(device, input_proc, capture, proc);
}
