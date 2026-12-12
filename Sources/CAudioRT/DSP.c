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

RTResampler rt_resampler_init(double input_rate, double output_rate) {
    return (RTResampler){.ratio = input_rate / output_rate};
}

void rt_resampler_adjust(RTResampler *state, double requested_ppm, double seconds) {
    double target = fabs(requested_ppm) <= 8 ? 0 : requested_ppm;
    target = fmax(-1500, fmin(1500, target));
    double max_change = seconds * 300;
    state->ppm += fmax(-max_change, fmin(max_change, target - state->ppm));
}

static RTFrame mix(RTFrame a, RTFrame b, float amount) {
    return (RTFrame){a.left + (b.left - a.left) * amount,
                     a.right + (b.right - a.right) * amount};
}

bool rt_resampler_read(RTResampler *state, RTRing *ring, RTFrame *frame) {
    double next = state->phase + state->ratio * (1 + state->ppm * 1e-6);
    uint32_t advance = (uint32_t)next;
    uint64_t read = atomic_load_explicit(&ring->read, memory_order_relaxed);
    uint32_t required = advance > 2 ? advance : 2;
    if (available(ring, read) < required) return underrun(ring);
    *frame = mix(ring->frames[read & ring->mask], ring->frames[(read + 1) & ring->mask],
                 (float)state->phase);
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
    uint32_t count = (uint32_t)ceil(rate * .3) + 1;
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
    delay->requested = (uint32_t)lround(delay->rate * (milliseconds > 300 ? 300 : milliseconds) / 1000);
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
