#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "placement.h"
#ifdef __METAL_VERSION__
#include "filtered.h"
#include "graphics/shading/numerics/dual.h"
#include "sample.h"
#include "site.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) field_ramp_shape : uint32_t {
    field_ramp_shape_linear MEANING("Way from the start toward the end"),
    field_ramp_shape_radial MEANING("Distance from the start to any side"),
    field_ramp_shape_conic MEANING("Turn about the start, from 0 on the way to the end round to 1"),
    field_ramp_shape_time MEANING("Seconds since it begins")
} field_ramp_shape;

typedef enum __attribute__((enum_extensibility(closed))) field_repeat : uint32_t {
    field_repeat_continued MEANING("Runs on past both ends"),
    field_repeat_held MEANING("Stays at its ends"),
    field_repeat_repeated MEANING("Starts over"),
    field_repeat_mirrored MEANING("Runs back, then starts over")
} field_repeat;

typedef struct field_ramp {
    field_ramp_shape shape SUBJECT(pattern);
    field_repeat past MEANING("What follows past its ends") SUBJECT(pattern);
    field_basis basis;
    packed_float3 start PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Place it starts at, in the lengths of its basis") SUBJECT(pattern);
    packed_float3 end PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Place it reaches its whole length at") SUBJECT(pattern);
    uint32_t clock MEANING("Field whose seconds a ramp over time reads, counted from 1, 0 for the time of the picture");
    float begin PARAMETER(parameter_unit_second, -INFINITY, INFINITY, "Moment a ramp over time begins") SUBJECT(motion);
    float duration PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time it takes from start to end") USUAL(0.0F, 10.0F) SUBJECT(motion);
#ifdef __METAL_VERSION__
    template <typename Read>
    auto operator()(Field_site at, Read read) const -> Field_sample;
#endif
} field_ramp;

static_assert(sizeof(field_ramp) == 48U && alignof(field_ramp) == 4U && __builtin_offsetof(field_ramp, clock) == 36U);

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Read>
[[gnu::always_inline]] inline auto field_ramp::operator()(const Field_site at, const Read read) const -> Field_sample {
    struct Measured {
        Dual<2> level;
        float whole;
    };

    const float3 way = float3(end) - float3(start);
    const float reach = metal::length(way);
    const float3 heading = safe_normalize(way);
    const Dual_vector<3, 2> offset = place_duals(read.placed(at, basis)) - float3(start);
    const auto turned = [&] {
        const float2 along = reach > 0.0F ? heading.xy : float2(1.0F, 0.0F);
        const Dual<2> found = turn(offset[0] * along.x + offset[1] * along.y, offset[1] * along.x - offset[0] * along.y);
        return found.value < 0.0F ? found + 1.0F : found;
    };
    const auto timed = [&] {
        const Field_site now = read.timed(at, clock);
        return Dual<2>(now.time - begin, 0.0F, metal::float2x2(0.0F), now.shutter * now.shutter / 12.0F);
    };
    const auto measured = [&]() -> Measured {
        switch (shape) {
        case field_ramp_shape_linear:
            return {dot(offset, heading), reach};
        case field_ramp_shape_radial:
            return {length(offset), reach};
        case field_ramp_shape_conic:
            return {turned(), 1.0F};
        case field_ramp_shape_time:
            return {timed(), duration};
        }
    };
    const auto [level, whole] = measured();
    const Dual<2> share = whole > 0.0F ? level / whole : Dual<2>(float(level.value >= 0.0F));
    const auto cycled = [&] {
        const bool mirrored = past == field_repeat_mirrored;
        const auto periods = mirrored ? share * 0.5F : share;
        const Blur blur = Blur::of(periods.slope, periods.variance);
        const auto seen = past == field_repeat_held ? Profile<Ramp_shape>{}.averaged(periods.value, blur)
                                                    : Profile<Wave_shape>{{.rise = mirrored ? 0.5F : 1.0F, .hold = 0.0F, .fall = mirrored ? 0.5F : 0.0F}}.averaged(periods.value, blur);
        const Dual<2> found = seen.applied(periods);
        return with<&Dual<2>::variance>(found, metal::fdim(found.variance, metal::length_squared(found.slope) / 12.0F));
    };
    const Dual<2> passed = past == field_repeat_continued ? share : cycled();
    return Field_sample(past == field_repeat_continued || whole <= 0.0F ? level : passed * whole, passed);
}

#endif
