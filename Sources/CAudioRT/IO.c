#include "RTInternal.h"

#include <mach/mach_time.h>
#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    uint64_t host, frames, callbacks;
    double ppm, callback_rate;
} Clock;

typedef struct {
    _Atomic uint32_t buffers, frames, left_stride, right_stride;
    _Atomic uint64_t invalid_callbacks;
} BufferMonitor;

static void init_monitor(BufferMonitor *monitor) {
    atomic_init(&monitor->buffers, 0);
    atomic_init(&monitor->frames, 0);
    atomic_init(&monitor->left_stride, 0);
    atomic_init(&monitor->right_stride, 0);
    atomic_init(&monitor->invalid_callbacks, 0);
}

static RTBufferStats read_monitor(const BufferMonitor *monitor) {
    return (RTBufferStats){
        .buffers = atomic_load_explicit(&monitor->buffers, memory_order_relaxed),
        .frames = atomic_load_explicit(&monitor->frames, memory_order_relaxed),
        .left_stride = atomic_load_explicit(&monitor->left_stride, memory_order_relaxed),
        .right_stride = atomic_load_explicit(&monitor->right_stride, memory_order_relaxed),
        .invalid_callbacks = atomic_load_explicit(&monitor->invalid_callbacks, memory_order_relaxed),
    };
}

struct RTRoute {
    BufferMonitor buffers;
    RTRing *ring;
    RTDelay *delay;
    RTResampler *resampler;
    RTGain gain;
    RTFrame last;
    Clock clock;
    double rate, input_rate, seconds_per_tick, lead;
    double level, target_level, startup_sum, startup_seconds, integral;
    uint32_t left, right, prefill, fade_frames, resume_fade, tail;
    uint64_t seen_overflows;
    bool started;

    _Atomic uint64_t anchor, resyncs;
    _Atomic uint64_t output_callbacks, output_frames, output_audible_frames;
    _Atomic uint32_t peak_bits;
    _Atomic uint32_t volume, delay_ms, ready, running;
    _Atomic int32_t output_ppm, correction_ppm;
    _Atomic uint32_t target_frames, filtered_frames;
};

struct RTCapture {
    BufferMonitor buffers;
    Clock clock;
    double rate, seconds_per_tick;
    uint32_t count;
    bool published;
    _Atomic uint64_t frames, audible_frames;
    _Atomic int32_t cadence_ppm;
    _Atomic uint32_t callbacks_millihz;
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

static void update_clock(Clock *clock, const AudioTimeStamp *now, uint32_t frames,
                         double rate, double tick) {
    // Count frames transferred by the IOProc against callback host time. Presentation
    // sample time and rate scalar describe the HAL timeline, not buffer throughput.
    uint64_t host = host_time(now);
    if (!host) host = mach_absolute_time();
    double seconds = clock->host && host > clock->host ? (host - clock->host) * tick : 0;
    if (!seconds || seconds >= 2) {
        if (seconds >= 2) {
            double ppm = (clock->frames / (seconds * rate) - 1) * 1e6;
            if (fabs(ppm) < 100000) {
                clock->ppm += .5 * (ppm - clock->ppm);
                double callbacks = clock->callbacks / seconds;
                clock->callback_rate += (clock->callback_rate ? .5 : 1) * (callbacks - clock->callback_rate);
            }
        }
        clock->host = host;
        clock->frames = clock->callbacks = 0;
    }
    clock->frames += frames;
    ++clock->callbacks;
}

RTRoute *rt_route_create(double output_rate, uint32_t initial_ms, uint32_t left, uint32_t right) {
    RTRoute *route = calloc(1, sizeof(*route));
    if (!route) return NULL;
    init_monitor(&route->buffers);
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
    atomic_init(&route->output_callbacks, 0);
    atomic_init(&route->output_frames, 0);
    atomic_init(&route->output_audible_frames, 0);
    atomic_init(&route->peak_bits, 0);
    atomic_init(&route->volume, 100);
    atomic_init(&route->delay_ms, initial_ms);
    atomic_init(&route->ready, 0);
    atomic_init(&route->running, 0);
    atomic_init(&route->output_ppm, 0);
    atomic_init(&route->correction_ppm, 0);
    atomic_init(&route->target_frames, 0);
    atomic_init(&route->filtered_frames, 0);
    return route;
}

void rt_route_destroy(RTRoute *route) {
    if (!route) return;
    rt_resampler_destroy(route->resampler);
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
    route->resampler = rt_resampler_create(input_rate, route->rate);
    if (!route->resampler) {
        rt_ring_destroy(route->ring);
        route->ring = NULL;
        return false;
    }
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
    uint32_t peak_bits = atomic_load_explicit(&route->peak_bits, memory_order_relaxed);
    float peak;
    memcpy(&peak, &peak_bits, sizeof(peak));
    return (RTRouteStats){
        .level = route->ring ? rt_ring_level(route->ring) : 0,
        .overflows = route->ring ? rt_ring_overflows(route->ring) : 0,
        .underruns = route->ring ? rt_ring_underruns(route->ring) : 0,
        .resyncs = atomic_load_explicit(&route->resyncs, memory_order_relaxed),
        .output_callbacks = atomic_load_explicit(&route->output_callbacks, memory_order_relaxed),
        .output_frames = atomic_load_explicit(&route->output_frames, memory_order_relaxed),
        .output_audible_frames = atomic_load_explicit(&route->output_audible_frames, memory_order_relaxed),
        .peak = peak,
        .output_ppm = atomic_load_explicit(&route->output_ppm, memory_order_relaxed),
        .correction_ppm = atomic_load_explicit(&route->correction_ppm, memory_order_relaxed),
        .target_frames = atomic_load_explicit(&route->target_frames, memory_order_relaxed),
        .filtered_frames = atomic_load_explicit(&route->filtered_frames, memory_order_relaxed),
        .running = atomic_load_explicit(&route->running, memory_order_relaxed),
        .buffers = read_monitor(&route->buffers),
    };
}

typedef struct { float *samples; uint32_t stride, frames; } Channel;
typedef struct { Channel left, right; uint32_t frames; } PCMBlock;

static PCMBlock inspect_buffers(const AudioBufferList *list, uint32_t left, uint32_t right,
                                bool output, BufferMonitor *monitor) {
    PCMBlock block = {0};
    uint64_t channel = 0;
    bool invalid = false;
    for (uint32_t i = 0; i < list->mNumberBuffers; ++i) {
        const AudioBuffer *buffer = &list->mBuffers[i];
        uint64_t start = channel;
        channel += buffer->mNumberChannels;
        if (!buffer->mData) continue; // Core Audio supplies a null pointer for disabled streams.
        if (output) memset(buffer->mData, 0, buffer->mDataByteSize);
        if (!buffer->mDataByteSize) continue;
        uint64_t frame_bytes = (uint64_t)buffer->mNumberChannels * sizeof(float);
        if (!frame_bytes || buffer->mDataByteSize % frame_bytes ||
            (uintptr_t)buffer->mData % _Alignof(float)) {
            invalid = true;
            continue;
        }
        uint32_t frames = (uint32_t)(buffer->mDataByteSize / frame_bytes);
        float *samples = buffer->mData;
        if (left >= start && left < channel)
            block.left = (Channel){samples + (left - start), buffer->mNumberChannels, frames};
        if (right >= start && right < channel)
            block.right = (Channel){samples + (right - start), buffer->mNumberChannels, frames};
    }

    // The tap is stereo. A mono output intentionally maps both sides to the same channel.
    if (invalid || (!output && channel != 2) || !block.left.samples || !block.right.samples ||
        block.left.frames != block.right.frames || (left != right && block.left.samples == block.right.samples)) {
        atomic_fetch_add_explicit(&monitor->invalid_callbacks, 1, memory_order_relaxed);
    } else {
        block.frames = block.left.frames;
    }
    atomic_store_explicit(&monitor->buffers, list->mNumberBuffers, memory_order_relaxed);
    atomic_store_explicit(&monitor->frames, block.frames, memory_order_relaxed);
    atomic_store_explicit(&monitor->left_stride, block.left.stride, memory_order_relaxed);
    atomic_store_explicit(&monitor->right_stride, block.right.stride, memory_order_relaxed);
    return block;
}

static void reset_playback(RTRoute *route) {
    route->started = false;
    rt_resampler_reset(route->resampler);
    route->tail = route->fade_frames;
    rt_delay_clear(route->delay);
    atomic_fetch_add_explicit(&route->resyncs, 1, memory_order_relaxed);
    atomic_store_explicit(&route->running, 0, memory_order_relaxed);
}

static uint32_t prepare_output(RTRoute *route, const AudioTimeStamp *stamp, uint32_t frames) {
    uint64_t overflows = rt_ring_overflows(route->ring);
    uint32_t level = rt_ring_level(route->ring);
    bool have_target = route->startup_seconds >= .5;
    uint32_t recovery_level = have_target ? (uint32_t)ceil(route->target_level) : route->prefill;
    // Recover from a stalled route before the backlog becomes audible as hundreds of ms of lag.
    bool backlog = route->started && level > route->target_level + route->input_rate * .075;
    if (backlog || overflows != route->seen_overflows) {
        route->seen_overflows = overflows;
        reset_playback(route);
        if (level > recovery_level) {
            rt_ring_discard(route->ring, level - recovery_level);
            level = recovery_level;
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
        } else if (level < recovery_level) {
            return frames;
        }
        double max_step = route->input_rate / route->rate * (1 + RT_RESAMPLER_MAX_PPM * 1e-6);
        uint32_t minimum = (uint32_t)ceil((frames - start) * max_step) + RT_RESAMPLER_LOOKAHEAD;
        if (route->tail) return frames;
        if (level - skip < minimum) {
            if (skip) {
                atomic_store_explicit(&route->anchor, 0, memory_order_relaxed);
                if (level >= route->prefill) rt_ring_discard(route->ring, level - route->prefill);
                atomic_fetch_add_explicit(&route->resyncs, 1, memory_order_relaxed);
            }
            return frames;
        }
        if (have_target && !anchor) {
            // Discard the excess accumulated during the fade at the original watermark.
            uint32_t keep = recovery_level > minimum ? recovery_level : minimum;
            if (level > keep) skip = level - keep;
        }
        if (skip) rt_ring_discard(route->ring, skip);
        atomic_store_explicit(&route->anchor, 0, memory_order_relaxed);
        level -= skip;
        route->level = level + start * (route->input_rate / route->rate);
        if (!have_target) {
            route->target_level = route->level;
            route->startup_seconds = route->startup_sum = 0;
            route->integral = rt_resampler_ppm(route->resampler);
        }
        route->started = true;
        route->resume_fade = route->fade_frames;
        atomic_store_explicit(&route->running, 1, memory_order_relaxed);
    }

    double interval = frames / route->rate;
    double watermark = level + start * (route->input_rate / route->rate);
    route->level += interval / (.35 + interval) * (watermark - route->level);
    if (route->startup_seconds < .5) {
        // Average the buffer quanta around the shared start position, then hold that target.
        route->startup_seconds += interval;
        route->startup_sum += watermark * interval;
        route->target_level = route->startup_sum / route->startup_seconds;
    } else {
        // Positive error means more input frames must be consumed per output frame.
        // The integral learns the persistent frame-rate mismatch, including HAL padding or gaps.
        double error = (route->level - route->target_level) / route->input_rate;
        double proportional = 500000 * error;
        double integral = fmax(-RT_RESAMPLER_MAX_PPM, fmin(RT_RESAMPLER_MAX_PPM,
                               route->integral + 70000 * error * interval));
        double requested = proportional + integral;
        if (fabs(requested) <= RT_RESAMPLER_MAX_PPM || requested * error < 0) {
            route->integral = integral;
        }
        rt_resampler_adjust(route->resampler, proportional + route->integral, interval);
    }
    // Expose filtered levels on the same post-render basis as the raw ring snapshot.
    double consumed = frames * (route->input_rate / route->rate);
    atomic_store_explicit(&route->target_frames, (uint32_t)fmax(0, route->target_level - consumed),
                          memory_order_relaxed);
    atomic_store_explicit(&route->filtered_frames, (uint32_t)fmax(0, route->level - consumed),
                          memory_order_relaxed);
    atomic_store_explicit(&route->correction_ppm, (int32_t)lround(rt_resampler_ppm(route->resampler)),
                          memory_order_relaxed);
    return start;
}

OSStatus rt_route_io(AudioObjectID device, const AudioTimeStamp *now,
                            const AudioBufferList *input, const AudioTimeStamp *in_time,
                            AudioBufferList *output, const AudioTimeStamp *out_time, void *context) {
    RTRoute *route = context;
    atomic_fetch_add_explicit(&route->output_callbacks, 1, memory_order_relaxed);
    if (!output) return noErr;
    PCMBlock block = inspect_buffers(output, route->left, route->right, true, &route->buffers);
    uint32_t frames = block.frames;
    atomic_fetch_add_explicit(&route->output_frames, frames, memory_order_relaxed);
    if (!frames || !atomic_load_explicit(&route->ready, memory_order_acquire)) return noErr;
    update_clock(&route->clock, now, frames, route->rate, route->seconds_per_tick);
    atomic_store_explicit(&route->output_ppm, (int32_t)lround(route->clock.ppm), memory_order_relaxed);
    Channel left = block.left, right = block.right;
    rt_gain_set(&route->gain, atomic_load_explicit(&route->volume, memory_order_relaxed) / 100.f,
                route->fade_frames);
    rt_delay_set(route->delay, atomic_load_explicit(&route->delay_ms, memory_order_relaxed));
    uint32_t start = prepare_output(route, out_time, frames);
    uint64_t audible = 0;
    float peak = 0;
    bool stereo = left.samples != right.samples;
    for (uint32_t i = 0; i < frames; ++i) {
        RTFrame frame = {0};
        if (i >= start && route->started) {
            if (rt_resampler_read(route->resampler, route->ring, &frame)) {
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
        if (!stereo) frame = (RTFrame){.5f * (frame.left + frame.right), 0};
        left.samples[i * left.stride] = frame.left;
        if (stereo) right.samples[i * right.stride] = frame.right;
        audible += (frame.left != 0 || frame.right != 0);
        peak = fmaxf(peak, fmaxf(fabsf(frame.left), fabsf(frame.right)));
    }
    atomic_fetch_add_explicit(&route->output_audible_frames, audible, memory_order_relaxed);
    // Positive Float32 bit patterns are ordered by amplitude. This IOProc is the only writer.
    uint32_t peak_bits;
    memcpy(&peak_bits, &peak, sizeof(peak_bits));
    if (peak_bits > atomic_load_explicit(&route->peak_bits, memory_order_relaxed))
        atomic_store_explicit(&route->peak_bits, peak_bits, memory_order_relaxed);
    return noErr;
}

RTCapture *rt_capture_create(RTRoute *const *routes, uint32_t count, double rate) {
    RTCapture *capture = calloc(1, sizeof(*capture) + count * sizeof(*routes));
    if (!capture) return NULL;
    init_monitor(&capture->buffers);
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
    atomic_init(&capture->cadence_ppm, 0);
    atomic_init(&capture->callbacks_millihz, 0);
    return capture;
}

void rt_capture_destroy(RTCapture *capture) { free(capture); }
uint64_t rt_capture_frames(const RTCapture *capture) {
    return atomic_load_explicit(&capture->frames, memory_order_relaxed);
}
uint64_t rt_capture_audible_frames(const RTCapture *capture) {
    return atomic_load_explicit(&capture->audible_frames, memory_order_relaxed);
}

RTCaptureCadence rt_capture_cadence(const RTCapture *capture) {
    return (RTCaptureCadence){
        .ppm = atomic_load_explicit(&capture->cadence_ppm, memory_order_relaxed),
        .callbacks_millihz = atomic_load_explicit(&capture->callbacks_millihz, memory_order_relaxed),
    };
}

RTBufferStats rt_capture_buffers(const RTCapture *capture) {
    return read_monitor(&capture->buffers);
}

OSStatus rt_capture_io(AudioObjectID device, const AudioTimeStamp *now,
                           const AudioBufferList *input, const AudioTimeStamp *in_time,
                           AudioBufferList *output, const AudioTimeStamp *out_time, void *context) {
    RTCapture *capture = context;
    if (!input) return noErr;
    PCMBlock block = inspect_buffers(input, 0, 1, false, &capture->buffers);
    uint32_t frames = block.frames;
    if (!frames) return noErr;
    Channel left = block.left, right = block.right;

    update_clock(&capture->clock, now, frames, capture->rate, capture->seconds_per_tick);
    atomic_store_explicit(&capture->cadence_ppm, (int32_t)lround(capture->clock.ppm), memory_order_relaxed);
    atomic_store_explicit(&capture->callbacks_millihz, (uint32_t)lround(capture->clock.callback_rate * 1000),
                          memory_order_relaxed);
    uint64_t audible = 0;
    for (uint32_t i = 0; i < frames; ++i) {
        RTFrame frame = {left.samples[i * left.stride], right.samples[i * right.stride]};
        audible += (frame.left != 0 || frame.right != 0);
        for (uint32_t r = 0; r < capture->count; ++r) rt_ring_write(capture->routes[r]->ring, frame);
    }

    if (!capture->published) {
        uint64_t host = host_time(in_time);
        for (uint32_t r = 0; r < capture->count; ++r) {
            RTRoute *route = capture->routes[r];
            uint64_t anchor = host ? host + (uint64_t)(route->lead / route->seconds_per_tick) : 0;
            atomic_store_explicit(&route->anchor, anchor, memory_order_relaxed);
            atomic_store_explicit(&route->ready, 1, memory_order_release);
        }
        capture->published = true;
    }
    atomic_fetch_add_explicit(&capture->frames, frames, memory_order_relaxed);
    atomic_fetch_add_explicit(&capture->audible_frames, audible, memory_order_relaxed);
    return noErr;
}

OSStatus rt_route_register(AudioDeviceID device, RTRoute *route, AudioDeviceIOProcID *proc) {
    return AudioDeviceCreateIOProcID(device, rt_route_io, route, proc);
}
OSStatus rt_capture_register(AudioDeviceID device, RTCapture *capture, AudioDeviceIOProcID *proc) {
    return AudioDeviceCreateIOProcID(device, rt_capture_io, capture, proc);
}
