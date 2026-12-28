#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_pool_waves = 12 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.3F) material_pool {
    packed_float2 center PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Middle of the pool");
    packed_float2 extent PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Width and height of the pool, cut away outside, 0 for metal without a rim");
    float corner PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Radius of the pool's corners");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Height the metal stands at behind its rim") USUAL(0.001F, 0.02F);
    float capillary PARAMETER(
        parameter_unit_meter, 0.00001F, 0.1F, "Length over which surface tension outweighs gravity and the rim rounds, 0.0019 for mercury, 0.0035 for zinc and 0.0061 for aluminum");
    float wavelength PARAMETER(parameter_unit_meter, 0.0001F, 100.0F, "Length of the longest wave") USUAL(0.01F, 0.5F);
    float steepness PARAMETER(parameter_unit_one, 0.0F, 0.4F, "Root of the mean squared slope of the waves") USUAL(0.0F, 0.2F);
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction most waves run in, wrinkles of a pool without a rim lying across it");
    float turning PARAMETER(parameter_unit_radian, 0.0F, 3.1416F, "Farthest a wave departs from it");
    float waves PARAMETER(parameter_unit_one, 0.0F, material_pool_waves, "Number of waves, each a step shorter than the one before");
    float shortening PARAMETER(parameter_unit_one, 1.0F, 4.0F, "Length of a wave over that of the next") USUAL(1.2F, 2.0F);
    float time PARAMETER(parameter_unit_second, -__FLT_MAX__, __FLT_MAX__, "Time the waves have run for");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the bare liquid") USUAL(0.0F, 0.1F);
    material_patches skin MEANING("Oxide that floats on the metal, holds the waves under it still and stays as it sets");
    float skin_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the skin") USUAL(0.1F, 0.5F);
    packed_float3 skin_tint COLOR("Share of its light the metal keeps under the skin, linear Rec.709");
    float wrinkle PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height of the wrinkles a skin gathers where the metal pushes it together, along the rim where there is one") USUAL(0.0F, 0.0005F);
    float wrinkle_pitch PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between wrinkles, longer for a thicker skin") USUAL(0.001F, 0.02F);
    float set PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the way from the rim to the middle that has set, or of the face where there is no rim");
    float shrinkage PARAMETER(
        parameter_unit_one, -0.2F, 0.2F, "Share of its volume the metal loses as it sets, 0.066 for aluminum, 0.045 for zinc, 0.035 for iron and lead, below 0 for bismuth and gallium, which swell")
        USUAL(-0.035F, 0.07F);
    float bay PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between bays of the setting front, 0 for a front that follows the rim") USUAL(0.0F, 0.05F);
    float stray PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of that front over the way to the middle") USUAL(0.0F, 0.15F);
    float ring PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height of the rings the front leaves as it stops and starts") USUAL(0.0F, 0.0001F);
    float ring_pitch PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between rings") USUAL(0.0005F, 0.01F);
    float set_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the metal that has set") USUAL(0.1F, 0.5F);
    uint32_t seed SEED("Draw of the waves, the front and the wrinkles");
#ifdef __METAL_VERSION__
#include "graphics/shading/fields/coverage.h"
    auto running(const Dual<2> x, const Dual<2> y) const -> Dual<2>;
    auto crested(const struct Surface_location at, const Dual<2> across, const float height, const float pitch, const uint stream) const -> Dual<2>;
#endif
    STAGE
} material_pool;

#ifdef __METAL_VERSION__

#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/gaussian_field.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float standard_gravity = 9.80665F;
constexpr constant float steepest_rim = 0x1p-8F;

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto meniscus(const Dual<2> inward, const float capillary) -> Dual<2> {
    const float span = metal::max(metal::length(inward.slope) / capillary, steepest_rim);
    const float2 ends = metal::max(inward.value / capillary + span * float2(-0.5F, 0.5F), 0.0F);
    const float2 fallen = metal::exp(-ends);
    const float2 risen = metal::sqrt(1.0F - fallen);
    const float2 settled = ends + 2.0F * (metal::log(1.0F + risen) - risen);
    const float2 steepened = metal::log(metal::max(1.0F - fallen, steepest_rim)) + fallen;
    const float rise = risen.y - risen.x;
    const float lost = 0.25F * (steepened.y - steepened.x) * span - rise * rise;
    return {(settled.y - settled.x) / span, inward.slope * (rise / (span * capillary)), metal::float2x2(0.0F), 0.0F, metal::max(lost, 0.0F)};
}

inline auto material_pool::running(const Dual<2> x, const Dual<2> y) const -> Dual<2> {
    const Steps<material_pool_waves> count(waves);
    const float slope = steepness * metal::sqrt(2.0F / metal::max(float(count.count), 1.0F));
    return fold(count, Dual<2>(0.0F), [&](const uint index, const Dual<2> sum) {
        const float4 draw = unit_draws(pcg(uint4(index, seed, 0U, 0U)));
        const float2 heading = bearing(direction + turning * (2.0F * draw.x - 1.0F));
        const float number = math_tau / (wavelength * metal::powr(shortening, -(float(index) + draw.y)));
        const float bound = number * capillary;
        const float rate = metal::sqrt(standard_gravity * number * (1.0F + bound * bound) * metal::precise::tanh(number * depth));
        const float cycles = rate > 0.0F ? coordinate_remainder(time, math_tau / rate) * (rate / math_tau) : 0.0F;
        const Dual<2> phase = (x * heading.x + y * heading.y) * (number * M_1_PI_F) - (cycles + draw.z) * 2.0F;
        const float step = metal::length(phase.slope);
        const float seen = frequency_clamp(step);
        const float height = slope / number;
        const float lost = M_SQRT1_2_F * M_PI_F * step * height;
        const Dual<2> wave = cospi(phase) * (seen * height);
        return sum + Dual<2>(wave.value, wave.slope, wave.curvature, 0.5F * height * height * (1.0F - seen * seen), lost * lost * (1.0F - seen * seen));
    });
}

inline auto material_pool::crested(const Surface_location at, const Dual<2> across, const float height, const float pitch, const uint stream) const -> Dual<2> {
    constexpr float reach = 5.0F;
    constexpr float bend = 0.6F;
    const auto waved = [&] {
        const Dual<2> phase = across * (1.0F / pitch) + undulation(at, reach * pitch, branch(seed, stream)) * bend;
        const float seen = frequency_clamp(metal::length(phase.slope));
        return (cospi(phase * 2.0F) * seen + hidden(phase, 0.5F * math_tau * math_tau, seen)) * height;
    };
    return height * pitch > 0.0F ? waved() : Dual<2>();
}

inline auto material_pool::operator()(const Surface_state held) const -> Surface_state {
    constexpr uint front_stream = 1U;
    constexpr uint wrinkle_stream = 2U;
    constexpr uint ring_stream = 3U;
    constexpr float last_to_set = 0x1p-6F;
    const Surface_location at = held.stock;
    const Dual<2> x = plane_axis(at, float2(1.0F, 0.0F)) - center[0];
    const Dual<2> y = plane_axis(at, float2(0.0F, 1.0F)) - center[1];
    const float narrowest = 0.5F * metal::min(extent[0], extent[1]);
    const bool rimmed = narrowest > 0.0F;
    const auto shored = [&] {
        const float radius = metal::min(corner, narrowest);
        const Dual<2> across = abs(x) - (0.5F * extent[0] - radius);
        const Dual<2> down = abs(y) - (0.5F * extent[1] - radius);
        return length(max(across, 0.0F), max(down, 0.0F)) + min(max(across, down), 0.0F) - radius;
    };
    const Dual<2> shore = rimmed ? shored() : Dual<2>(-FLT_MAX);
    const float2 heading = bearing(direction);
    const Dual<2> inward = rimmed ? -shore : x * heading.x + y * heading.y;
    const Dual<2> bead = rimmed ? meniscus(inward, capillary) : Dual<2>(1.0F);

    const auto fronted = [&] {
        const Dual<2> bays = bay > 0.0F ? undulation(at, bay, branch(seed, front_stream)) : Dual<2>();
        return rimmed ? inward * (1.0F / narrowest) + bays * stray : ranked(bays);
    };
    const Dual<2> place = set > 0.0F ? fronted() : Dual<2>(1.0F);
    const Dual<2> solid = set < 1.0F ? shape_coverage(place - set) : Dual<2>(1.0F);
    const Dual<2> open = 1.0F - min(max(place, 0.0F), set);
    const Dual<2> level = set * metal::abs(shrinkage) > 0.0F ? powr(max(open, last_to_set), shrinkage) : Dual<2>(1.0F);

    const Dual<2> skinned = skin(at);
    const Dual<2> moving = steepness * waves > 0.0F ? running(x, y) * (1.0F - solid) * (1.0F - skinned) : Dual<2>();
    const Dual<2> gathered = crested(at, inward, wrinkle, wrinkle_pitch, wrinkle_stream) * skinned + crested(at, inward, ring, ring_pitch, ring_stream) * solid;
    const Dual<2> face = bead * depth * level + squared(bead) * (moving + gathered);

    const float4 conductor = held.surface.conductor;
    const auto liquid =
        with<&metal_surface_properties::roughness, &metal_surface_properties::anisotropy, &metal_surface_properties::haze, &metal_surface_properties::film_weight, &metal_surface_properties::opacity>(
            held.surface, roughness, float2(0.0F), float4(held.surface.haze.rgb, 0.0F), 0.0F, held.surface.opacity * shape_coverage(shore).value);
    const auto frozen = with<&metal_surface_properties::roughness>(liquid, set_roughness);
    const auto filmed = with<&metal_surface_properties::conductor, &metal_surface_properties::roughness>(liquid, float4(conductor.rgb * float3(skin_tint), conductor.a), skin_roughness);
    const Band_spectrum kept = skinned.value > 0.0F ? mix(Band_spectrum(1.0F), Band_spectrum::reflecting(skin_tint), skinned.value) : Band_spectrum(1.0F);
    return held.with<&Surface_state::surface, &Surface_state::conductor, &Surface_state::height, &Surface_state::coat, &Surface_state::edge>(
        phase_mixed(phase_mixed(liquid, frozen, solid.value), filmed, skinned.value), held.conductor * kept, face, face, rimmed ? max(-abs(shore), held.edge) : held.edge);
}

#endif
