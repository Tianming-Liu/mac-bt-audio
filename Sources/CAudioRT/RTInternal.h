#ifndef RT_INTERNAL_H
#define RT_INTERNAL_H

#include "CAudioRT.h"

void rt_delay_clear(RTDelay *delay);
void rt_ring_discard(RTRing *ring, uint32_t frames);

enum { RT_RESAMPLER_LOOKAHEAD = 41, RT_RESAMPLER_MAX_PPM = 10000 };
void rt_resampler_reset(RTResampler *state);

#endif
