#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "sample.h"
#include "site.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct LANES("seconds", "steps", "shutter", "turn") field_time {
    uint32_t clock FIELD("Field whose seconds it moves, counted from 1, 0 for the time of the picture");
    float offset PARAMETER(parameter_unit_second,
        -INFINITY,
        INFINITY,
        "Seconds later at which everything happens. Following identity it staggers copies, following place or the way along a stroke it sweeps, draws on or scans a slit") USUAL(-5.0F, 5.0F)
        SUBJECT(motion);
    float pace PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Seconds that pass here for each second of its clock, below 0 to run back") USUAL(-2.0F, 2.0F) SUBJECT(motion);
    float hold PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time one moment stays, 1/12 for animation on twos and lines that boil, 0 to run on") USUAL(0.0F, 0.5F) SUBJECT(motion);
    float period PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time after which it starts over, 0 for never") USUAL(0.0F, 10.0F) SUBJECT(motion);
    uint32_t returning MEANING("1 to run every second period back to its start");
#ifdef __METAL_VERSION__
    template <typename Read>
    auto operator()(Field_site at, Read read) const -> Field_sample;
#endif
} field_time;

static_assert(sizeof(field_time) == 24U && alignof(field_time) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline packed_float4 field_time_moved(const field_time timing, const float seconds, const float shutter) {
    const float settled = 0x1p-10F;
    const float moved = (seconds - timing.offset) * timing.pace;
    const float turn = timing.period > 0.0F ? __builtin_floorf(moved / timing.period) : 0.0F;
    const float within = timing.period > 0.0F ? moved - turn * timing.period : moved;
    const float back = timing.returning != 0U && turn - 2.0F * __builtin_floorf(0.5F * turn) > 0.0F ? timing.period - within : within;
    const float step = timing.hold > 0.0F ? __builtin_floorf(back / timing.hold + settled) : 0.0F;
    const packed_float4 found = {
        timing.hold > 0.0F ? step * timing.hold : back,
        step + (timing.hold > 0.0F && timing.period > 0.0F ? turn * __builtin_ceilf(timing.period / timing.hold) : 0.0F),
        timing.hold > 0.0F ? 0.0F : __builtin_fabsf(timing.pace) * shutter,
        turn
    };
    return found;
}

#ifdef __METAL_VERSION__

template <typename Read>
[[gnu::always_inline]] inline auto field_time::operator()(const Field_site at, const Read read) const -> Field_sample {
    const Field_site now = read.timed(at, clock);
    return Field_sample(float4(field_time_moved(*this, now.time, now.shutter)));
}

#endif
