#pragma once

#include "graphics/shading/fields/ornament.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { imaging_ornament_most_pulses = 64U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) imaging_ornament_color : uint32_t {
    imaging_ornament_color_strand MEANING("Straps of every other strand"),
    imaging_ornament_color_other_strand,
    imaging_ornament_color_ground MEANING("Pieces between the straps, unlit"),
    imaging_ornament_color_lit_ground MEANING("The same, fully lit"),
    imaging_ornament_color_inlay
} imaging_ornament_color;

typedef struct imaging_ornament_pulse {
    packed_float2 origin MEANING("Where the wave starts, in lengths of a tile's side");
    float elapsed MEANING("Seconds since it started");
    float strength PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Light of the wave") USUAL(0.0F, 2.0F);
} imaging_ornament_pulse;

typedef struct imaging_ornament_picture {
    metal_packed_float3x2 frame MEANING("Pixels to lengths of a tile's side");
    shading_ornament_strap strap;
    float shade PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far a strap gives way to the ground where its height falls") SUBJECT(color);
    float rim PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Light along the edges of a strap") USUAL(0.0F, 1.0F) SUBJECT(light);
    float lip PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of half the strap that bright edge takes") SUBJECT(light);
    float resting PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light of every piece at rest") SUBJECT(color);
    float kinds PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light every other kind of piece adds, as in a checker") SUBJECT(color);
    float spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Most light a piece adds by a draw of its own") SUBJECT(variation);
    float speed PARAMETER(parameter_unit_per_second, 0.0001F, INFINITY, "Rings of pieces a wave crosses in a second") USUAL(1.0F, 40.0F) SUBJECT(motion);
    float attack PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time in which a piece lights up") USUAL(0.0F, 1.0F) SUBJECT(motion);
    float decay PARAMETER(parameter_unit_second, 0.0001F, INFINITY, "Time in which a lit piece falls to a third") USUAL(0.05F, 3.0F) SUBJECT(motion);
    uint32_t pulses PARAMETER(parameter_unit_one, 0, imaging_ornament_most_pulses, "Waves given beside the record");
} imaging_ornament_picture;

static_assert(sizeof(imaging_ornament_pulse) == 16U && alignof(imaging_ornament_pulse) == 4U);
static_assert(sizeof(imaging_ornament_picture) == 144U && alignof(imaging_ornament_picture) == 4U && __builtin_offsetof(imaging_ornament_picture, shade) == 104U);

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto ornament_place(const metal::float3x2 frame, const float2 pixel) -> Dual_vector<2, 2> {
    const float2 at = frame * float3(pixel, 1.0F);
    return {{{Dual<2>(at.x, float2(frame[0].x, frame[1].x)), Dual<2>(at.y, float2(frame[0].y, frame[1].y))}}};
}

[[gnu::always_inline]] static inline auto ornament_light(const imaging_ornament_picture picture, const Ornament ornament, const Ornament_sample laid, const device imaging_ornament_pulse* const pulses)
    -> float {
    const metal::float2x2 steps(float2(ornament.rows.along), float2(ornament.rows.up));
    const float pulsed = fold(Steps<imaging_ornament_most_pulses>(picture.pulses), 0.0F, [&](const uint index, const float held) {
        const imaging_ornament_pulse pulse = pulses[index];
        const int rings = ornament_rings(int2(metal::rint(inverted(steps) * float2(pulse.origin))), laid.address);
        const float elapsed = pulse.elapsed - float(rings) / picture.speed;
        const float risen = picture.attack > 0.0F ? metal::smoothstep(0.0F, picture.attack, elapsed) : 1.0F;
        return elapsed >= 0.0F ? held + pulse.strength * risen * metal::exp(-metal::max(elapsed - picture.attack, 0.0F) / picture.decay) : held;
    });
    const float drawn = picture.spread > 0.0F ? picture.spread * metal::mix(0.5F, laid.draws(picture.strap.seed).x, laid.seen) : 0.0F;
    const float alternate = picture.kinds * metal::mix(0.5F, float(laid.kind & 1U), laid.seen);
    return metal::saturate(picture.resting + alternate + drawn + pulsed);
}

template <typename Color>
[[gnu::always_inline]] static inline auto ornament_painted(const imaging_ornament_picture picture, const Ornament_sample laid, const float light, const Color color) -> float4 {
    const auto ink = [&](const imaging_ornament_color entry) { return premultiply(color(entry)); };
    const float half_lip = 0.25F * laid.breadth * picture.lip;
    const float edged = picture.rim > 0.0F && half_lip > 0.0F ? picture.rim * outline_coverage(laid.edge + half_lip, 2.0F * half_lip).value * laid.seen : 0.0F;
    const float covered = metal::saturate(metal::mix(laid.band.value, laid.height.value, picture.shade) + edged);
    const float4 ground = metal::mix(ink(imaging_ornament_color_ground), ink(imaging_ornament_color_lit_ground), light);
    const float4 strap = metal::mix(ink(imaging_ornament_color_strand), ink(imaging_ornament_color_other_strand), metal::mix(0.5F, float(laid.strand & 1U), laid.seen));
    const float4 woven = metal::mix(ground, strap, covered);
    return laid.inlay.value > 0.0F ? metal::mix(woven, ink(imaging_ornament_color_inlay), metal::saturate(laid.inlay.value)) : woven;
}

#endif
