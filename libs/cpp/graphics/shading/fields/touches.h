#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "placement.h"
#include "rows.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "sample.h"
#include "site.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct field_touch {
    packed_float3 place PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Where it lands, in the lengths of the basis of its list");
    float began PARAMETER(parameter_unit_second, -INFINITY, INFINITY, "Moment it lands");
    float ended PARAMETER(parameter_unit_second, -INFINITY, INFINITY, "Moment it lifts, infinite while it rests");
    float strength PARAMETER(parameter_unit_one, 0.0F, INFINITY, "How hard it lands, 1 for a plain tap") USUAL(0.0F, 2.0F);
} field_touch;

ROWS(field_touch);

typedef struct LANES("ring", "glow", "distance", "seconds") field_touches {
    field_touch_rows touches MEANING("Fingers, drops, steps or blows, in any order");
    field_basis basis;
    uint32_t clock FIELD("Field whose seconds they are timed by, counted from 1, 0 for the time of the picture");
    float speed PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Length a ring travels a second, 0 to answer everywhere at once") SUBJECT(motion);
    float wavelength PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Distance from crest to crest, 0 for one swell without rings") SUBJECT(pattern);
    float attack PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time a place takes to rise once the front reaches it") USUAL(0.0F, 1.0F) SUBJECT(motion);
    float decay PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time in which it then falls to a third") USUAL(0.05F, 3.0F) SUBJECT(motion);
    float fading PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Distance over which a ring falls to a third on its way, 0 to keep its height") SUBJECT(pattern);
    float glow PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Radius of the light around a resting touch") SUBJECT(light);
#ifdef __METAL_VERSION__
    template <typename Read>
    auto operator()(Field_site at, Read read) const -> Field_sample;
#endif
} field_touches;

static_assert(sizeof(field_touch) == 24U && alignof(field_touch) == 4U);
static_assert(sizeof(field_touches) == 48U && alignof(field_touches) == 8U && __builtin_offsetof(field_touches, speed) == 24U);

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Read>
[[gnu::always_inline]] inline auto field_touches::operator()(const Field_site at, const Read read) const -> Field_sample {
    struct Answered_touches {
        Dual<2> ring;
        Dual<2> light;
        Dual<2> nearest;
        float since;
    };

    const Field_site now = read.timed(at, clock);
    const auto offset = place_duals(read.placed(at, basis));
    const auto rows = read.rows(touches);
    const auto fallen = [](const Dual<2> passed, const float length_there) { return length_there > 0.0F ? exp(-passed / length_there) : Dual<2>(1.0F); };
    const auto answered = [&](const uint index, const Answered_touches held) {
        const field_touch touch = rows[index];
        const Dual<2> distance = length(offset - float3(touch.place));
        const float elapsed = now.time - touch.began;
        const auto spread = [&] {
            const Dual<2> since = speed > 0.0F ? elapsed - distance / speed : Dual<2>(elapsed);
            const float rising = metal::max(attack, metal::length(since.slope));
            const Dual<2> risen = rising > 0.0F ? smoothstep(0.0F, rising, since) : Dual<2>(1.0F);
            const Dual<2> lasting = max(since - attack, 0.0F);
            const auto waved = [&] {
                const Dual<2> turns = since * (speed / wavelength);
                const float2 seen = metal::max(sinc(turns.slope), 0.0F);
                const float angle = 2.0F * turns.value;
                const float kept = seen.x * seen.y;
                const float sine = metal::sinpi(angle);
                const Dual<2> wave = turns.mapped(kept * sine, kept * math_tau * metal::cospi(angle), -kept * math_tau * math_tau * sine);
                return beyond_slope(with<&Dual<2>::variance>(wave, 0.5F * (1.0F - kept * kept)));
            };
            const Dual<2> wave = wavelength > 0.0F && speed > 0.0F ? waved() : Dual<2>(1.0F);
            return since.value > 0.0F ? risen * fallen(lasting, decay) * fallen(distance, fading) * wave * touch.strength : Dual<2>();
        };
        const auto lit = [&] {
            const float up = attack > 0.0F ? metal::smoothstep(0.0F, attack, elapsed) : 1.0F;
            const float lifted = metal::max(now.time - touch.ended, 0.0F);
            const float left = lifted > 0.0F ? (decay > 0.0F ? metal::exp(-lifted / decay) : 0.0F) : 1.0F;
            const Dual<2> near = max(1.0F - squared(distance / glow), 0.0F);
            return near * near * (up * left * touch.strength);
        };
        const Dual<2> light = glow > 0.0F && distance.value < glow ? max(held.light, lit()) : held.light;
        const bool closer = distance.value < held.nearest.value;
        return elapsed >= 0.0F ? Answered_touches{held.ring + spread(), light, select(held.nearest, distance, closer), metal::select(held.since, elapsed, closer)} : held;
    };
    const Answered_touches found = fold(Steps<field_rows_limit>(touches.count), Answered_touches{Dual<2>(), Dual<2>(), Dual<2>(INFINITY), INFINITY}, answered);
    return Field_sample(found.ring, found.light, found.nearest, Dual<2>(found.since));
}

#endif
