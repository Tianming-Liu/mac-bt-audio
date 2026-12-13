#include "RTInternal.h"

#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>

_Static_assert(ATOMIC_INT_LOCK_FREE == 2 && ATOMIC_LONG_LOCK_FREE == 2 &&
               ATOMIC_LLONG_LOCK_FREE == 2, "Real-time counters require lock-free atomics");

struct RTRing {
    uint32_t mask;
    _Atomic uint64_t write, read, overflows, underruns;
    RTFrame frames[];
};

bool rt_atomics_lock_free(void) {
    _Atomic uint64_t wide = 0;
    _Atomic uint32_t narrow = 0;
    _Atomic int32_t signed_word = 0;
    return atomic_is_lock_free(&wide) && atomic_is_lock_free(&narrow) &&
           atomic_is_lock_free(&signed_word);
}

RTRing *rt_ring_create(uint32_t capacity) {
    if (capacity < 2 || (capacity & (capacity - 1))) return NULL;
    RTRing *ring = calloc(1, sizeof(*ring) + capacity * sizeof(RTFrame));
    if (!ring) return NULL;
    ring->mask = capacity - 1;
    atomic_init(&ring->write, 0);
    atomic_init(&ring->read, 0);
    atomic_init(&ring->overflows, 0);
    atomic_init(&ring->underruns, 0);
    return ring;
}

void rt_ring_destroy(RTRing *ring) { free(ring); }

void rt_ring_reset(RTRing *ring) {
    atomic_store_explicit(&ring->write, 0, memory_order_relaxed);
    atomic_store_explicit(&ring->read, 0, memory_order_relaxed);
    atomic_store_explicit(&ring->overflows, 0, memory_order_relaxed);
    atomic_store_explicit(&ring->underruns, 0, memory_order_relaxed);
}

bool rt_ring_write(RTRing *ring, RTFrame frame) {
    uint64_t write = atomic_load_explicit(&ring->write, memory_order_relaxed);
    uint64_t read = atomic_load_explicit(&ring->read, memory_order_acquire);
    if (write - read > ring->mask) {
        atomic_fetch_add_explicit(&ring->overflows, 1, memory_order_relaxed);
        return false;
    }
    ring->frames[write & ring->mask] = frame;
    atomic_store_explicit(&ring->write, write + 1, memory_order_release);
    return true;
}

static uint64_t available(const RTRing *ring, uint64_t read) {
    return atomic_load_explicit(&ring->write, memory_order_acquire) - read;
}

static bool underrun(RTRing *ring) {
    atomic_fetch_add_explicit(&ring->underruns, 1, memory_order_relaxed);
    return false;
}

bool rt_ring_read(RTRing *ring, RTFrame *frame) {
    uint64_t read = atomic_load_explicit(&ring->read, memory_order_relaxed);
    if (!available(ring, read)) return underrun(ring);
    *frame = ring->frames[read & ring->mask];
    atomic_store_explicit(&ring->read, read + 1, memory_order_release);
    return true;
}

void rt_ring_discard(RTRing *ring, uint32_t frames) {
    uint64_t read = atomic_load_explicit(&ring->read, memory_order_relaxed);
    uint64_t level = available(ring, read);
    atomic_store_explicit(&ring->read, read + (frames < level ? frames : level), memory_order_release);
}

uint32_t rt_ring_level(const RTRing *ring) {
    uint64_t read = atomic_load_explicit(&ring->read, memory_order_acquire);
    // A monitoring thread can see a producer publication after the consumer has advanced.
    uint64_t level = available(ring, read);
    return level > ring->mask ? ring->mask + 1 : (uint32_t)level;
}

uint64_t rt_ring_overflows(const RTRing *ring) {
    return atomic_load_explicit(&ring->overflows, memory_order_relaxed);
}
uint64_t rt_ring_underruns(const RTRing *ring) {
    return atomic_load_explicit(&ring->underruns, memory_order_relaxed);
}

enum { phases = 256, past = RT_RESAMPLER_LOOKAHEAD - 2, taps = past + RT_RESAMPLER_LOOKAHEAD };

struct RTResampler {
    double ratio, phase, ppm;
    uint32_t head;
    bool have_history;
    RTFrame history[2 * past];
    float kernel[phases + 1][taps];
};

RTResampler *rt_resampler_create(double input_rate, double output_rate) {
    if (!(input_rate >= 1000 && input_rate <= 768000 &&
          output_rate >= 1000 && output_rate <= 768000)) return NULL;
    RTResampler *state = calloc(1, sizeof(*state));
    if (!state) return NULL;
    state->ratio = input_rate / output_rate;

    // Blackman-windowed sinc. Keep the cutoff below the lowest possible output Nyquist.
    const double pi = acos(-1);
    double bandwidth = fmin(1, 1 / (state->ratio * (1 + RT_RESAMPLER_MAX_PPM * 1e-6)));
    for (uint32_t phase = 0; phase <= phases; ++phase) {
        double coefficients[taps], sum = 0;
        for (int i = 0; i < taps; ++i) {
            double distance = i - past - (double)phase / phases;
            double angle = pi * distance / (taps / 2);
            double window = .42 + .5 * cos(angle) + .08 * cos(2 * angle);
            double x = pi * bandwidth * distance;
            coefficients[i] = window * bandwidth * (x == 0 ? 1 : sin(x) / x);
            sum += coefficients[i];
        }
        for (uint32_t i = 0; i < taps; ++i) state->kernel[phase][i] = (float)(coefficients[i] / sum);
    }
    return state;
}

void rt_resampler_destroy(RTResampler *state) { free(state); }
double rt_resampler_ppm(const RTResampler *state) { return state->ppm; }

void rt_resampler_reset(RTResampler *state) {
    state->phase = 0;
    state->head = 0;
    state->have_history = false;
}

void rt_resampler_adjust(RTResampler *state, double requested_ppm, double seconds) {
    double target = fmax(-RT_RESAMPLER_MAX_PPM, fmin(RT_RESAMPLER_MAX_PPM, requested_ppm));
    double max_change = seconds * 2000;
    state->ppm += fmax(-max_change, fmin(max_change, target - state->ppm));
}

static RTFrame mix(RTFrame a, RTFrame b, float amount) {
    return (RTFrame){a.left + (b.left - a.left) * amount,
                     a.right + (b.right - a.right) * amount};
}

static inline void convolve(RTFrame *result, const RTFrame *samples,
                            const float *a, const float *b, float fraction, uint32_t count) {
    float left = 0, right = 0;
    for (uint32_t i = 0; i < count; ++i) {
        float weight = a[i] + (b[i] - a[i]) * fraction;
        left += samples[i].left * weight;
        right += samples[i].right * weight;
    }
    result->left += left;
    result->right += right;
}

bool rt_resampler_read(RTResampler *state, RTRing *ring, RTFrame *frame) {
    double next = state->phase + state->ratio * (1 + state->ppm * 1e-6);
    uint32_t advance = (uint32_t)next;
    uint64_t read = atomic_load_explicit(&ring->read, memory_order_relaxed);
    uint32_t required = advance > RT_RESAMPLER_LOOKAHEAD ? advance : RT_RESAMPLER_LOOKAHEAD;
    if (available(ring, read) < required) return underrun(ring);

    uint32_t index = (uint32_t)read & ring->mask;
    if (!state->have_history) {
        for (uint32_t i = 0; i < 2 * past; ++i) state->history[i] = ring->frames[index];
        state->have_history = true;
    }
    double position = state->phase * phases;
    uint32_t phase = (uint32_t)position;
    float fraction = (float)(position - phase);
    const float *a = state->kernel[phase], *b = state->kernel[phase + 1];
    *frame = (RTFrame){0};
    convolve(frame, state->history + state->head, a, b, fraction, past);
    uint32_t contiguous = ring->mask + 1 - index;
    uint32_t first = contiguous < RT_RESAMPLER_LOOKAHEAD ? contiguous : RT_RESAMPLER_LOOKAHEAD;
    convolve(frame, ring->frames + index, a + past, b + past, fraction, first);
    if (first < RT_RESAMPLER_LOOKAHEAD) {
        convolve(frame, ring->frames, a + past + first, b + past + first, fraction,
                 RT_RESAMPLER_LOOKAHEAD - first);
    }

    // Copy the consumed samples before the producer can overwrite them.
    uint32_t keep = advance < past ? advance : past;
    for (uint32_t i = advance - keep; i < advance; ++i) {
        RTFrame sample = ring->frames[(index + i) & ring->mask];
        state->history[state->head] = state->history[state->head + past] = sample;
        if (++state->head == past) state->head = 0;
    }
    state->phase = next - advance;
    atomic_store_explicit(&ring->read, read + advance, memory_order_release);
    return true;
}

struct RTDelay {
    double rate;
    uint32_t head, count, valid, current, next, requested, fade, progress;
    RTFrame frames[];
};

RTDelay *rt_delay_create(double rate, uint32_t initial_ms) {
    if (!(rate >= 1000 && rate <= 768000)) return NULL;
    uint32_t count = (uint32_t)ceil(rate * RT_DELAY_TOTAL_MAX_MS / 1000) + 1;
    RTDelay *delay = calloc(1, sizeof(*delay) + count * sizeof(RTFrame));
    if (!delay) return NULL;
    delay->rate = rate;
    delay->count = count;
    delay->fade = (uint32_t)lround(rate * .01);
    rt_delay_set(delay, initial_ms);
    delay->current = delay->requested;
    return delay;
}
void rt_delay_destroy(RTDelay *delay) { free(delay); }

void rt_delay_set(RTDelay *delay, uint32_t milliseconds) {
    uint32_t bounded = milliseconds > RT_DELAY_TOTAL_MAX_MS ? RT_DELAY_TOTAL_MAX_MS : milliseconds;
    delay->requested = (uint32_t)lround(delay->rate * bounded / 1000);
}

void rt_delay_clear(RTDelay *delay) {
    delay->valid = 0;
    delay->progress = 0;
    delay->current = delay->requested;
}

static RTFrame delayed(const RTDelay *delay, uint32_t distance) {
    if (distance >= delay->valid) return (RTFrame){0};
    uint32_t index = delay->head + delay->count - distance;
    if (index >= delay->count) index -= delay->count;
    return delay->frames[index];
}

RTFrame rt_delay_process(RTDelay *delay, RTFrame frame) {
    delay->frames[delay->head] = frame;
    if (delay->valid < delay->count) ++delay->valid;
    RTFrame output = delayed(delay, delay->current);
    if (!delay->progress) delay->next = delay->requested;
    if (delay->current != delay->next) {
        ++delay->progress;
        output = mix(output, delayed(delay, delay->next), (float)delay->progress / delay->fade);
        if (delay->progress == delay->fade) {
            delay->current = delay->next;
            delay->progress = 0;
        }
    }
    if (++delay->head == delay->count) delay->head = 0;
    return output;
}

void rt_gain_set(RTGain *gain, float target, uint32_t frames) {
    if (target == gain->target) return;
    gain->target = target;
    gain->remaining = frames;
    if (frames) gain->step = (target - gain->value) / frames;
    else gain->value = target;
}

float rt_gain_next(RTGain *gain) {
    if (gain->remaining) gain->value = --gain->remaining ? gain->value + gain->step : gain->target;
    return gain->value;
}
