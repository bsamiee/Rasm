#pragma once

#include "../stage.h"
#include "../../shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_molten_waves = 12 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 0.3F) material_molten {
    packed_float3 conductor COLOR("Reflectance at normal incidence, linear Rec.709");
    packed_float3 edge COLOR("Reflectance at 82 degrees over what Schlick's curve gives, linear Rec.709");
    packed_float2 center PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Middle of the pool");
    packed_float2 extent PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Width and height of the pool, 0 for metal without a rim");
    float corner PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Radius of the pool's corners");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Height the metal stands at behind its rim") USUAL(0.001F, 0.02F);
    float capillary PARAMETER(parameter_unit_meter, 0.00001F, 0.1F, "Length over which surface tension outweighs gravity and the rim rounds, 0.0019 for mercury");
    float wavelength PARAMETER(parameter_unit_meter, 0.0001F, 100.0F, "Length of the longest wave") USUAL(0.01F, 0.5F);
    float steepness PARAMETER(parameter_unit_one, 0.0F, 0.4F, "Root of the mean squared slope of the waves") USUAL(0.0F, 0.2F);
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction most waves run in");
    float turning PARAMETER(parameter_unit_radian, 0.0F, 3.1416F, "Farthest a wave departs from it");
    float waves PARAMETER(parameter_unit_one, 0.0F, material_molten_waves, "Number of waves, each a step shorter than the one before");
    float shortening PARAMETER(parameter_unit_one, 1.0F, 4.0F, "Length of a wave over that of the next") USUAL(1.2F, 2.0F);
    float time PARAMETER(parameter_unit_second, -__FLT_MAX__, __FLT_MAX__, "Time the waves have run for");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the skin");
    uint32_t seed MEANING("Draw of the waves");
    STAGE
} material_molten;

#ifdef __METAL_VERSION__

#include "../../shading/gradient_noise.h"
#include "../../shading/hash.h"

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

inline auto material_molten::operator()(const Surface_state held) const -> Surface_state {
    const Dual<2> x = plane_axis(held.stock, float2(1.0F, 0.0F)) - center[0];
    const Dual<2> y = plane_axis(held.stock, float2(0.0F, 1.0F)) - center[1];
    const bool rimmed = extent[0] > 0.0F && extent[1] > 0.0F;
    const auto shored = [&] {
        const float radius = metal::min(corner, 0.5F * metal::min(extent[0], extent[1]));
        const Dual<2> across = abs(x) - (0.5F * extent[0] - radius);
        const Dual<2> down = abs(y) - (0.5F * extent[1] - radius);
        return length(max(across, 0.0F), max(down, 0.0F)) + min(max(across, down), 0.0F) - radius;
    };
    const Dual<2> shore = rimmed ? shored() : Dual<2>(-INFINITY);
    const Dual<2> bead = rimmed ? meniscus(-shore, capillary) : Dual<2>(1.0F);
    const Steps<material_molten_waves> count(waves);
    const float slope = steepness * metal::sqrt(2.0F / metal::max(float(count.count), 1.0F));
    const Dual<2> running = fold(count, Dual<2>(0.0F), [&](const uint index, const Dual<2> sum) {
        const float4 draw = unit_draws(pcg(uint4(index, seed, 0U, 0U)));
        const float2 heading = bearing(direction + turning * (2.0F * draw.x - 1.0F));
        const float number = math_tau / (wavelength * metal::powr(shortening, -(float(index) + draw.y)));
        const float bound = number * capillary;
        const float rate = metal::sqrt(standard_gravity * number * (1.0F + bound * bound) * metal::tanh(number * depth));
        const Dual<2> phase = (x * heading.x + y * heading.y) * (number * M_1_PI_F) - (metal::fract(rate * time / math_tau) + draw.z) * 2.0F;
        const float step = metal::length(phase.slope);
        const float seen = noise_visibility(step);
        const float height = slope / number;
        const float lost = M_SQRT1_2_F * M_PI_F * step * height;
        const Dual<2> wave = cospi(phase) * (seen * height);
        return sum + Dual<2>(wave.value, wave.slope, wave.curvature, 0.5F * height * height * (1.0F - seen * seen), lost * lost * (1.0F - seen * seen));
    });
    const auto metal_skin = with<&metal_surface_properties::conductor, &metal_surface_properties::edge, &metal_surface_properties::roughness>(dielectric_surface(), float4(float3(conductor), 1.0F), edge, roughness);
    const Dual<2> covered = coverage(shore);
    const Surface_state poured = held.replaced(metal_skin, covered, held.constituent + 1U);
    return poured.raised(bead * depth + bead * bead * running - held.height * covered).with<&Surface_state::edge>(rimmed ? max(-abs(shore), held.edge) : held.edge);
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_molten material_molten_mercury = {
    .conductor = {0.781F, 0.780F, 0.778F}, .edge = {0.813F, 0.852F, 0.902F}, .depth = 0.0035F, .capillary = 0.0019F, .wavelength = 0.06F, .steepness = 0.03F, .turning = 3.1416F, .waves = 6.0F, .shortening = 1.5F, .roughness = 0.01F
};
PRESET material_molten material_molten_chrome = {
    .conductor = {0.550F, 0.556F, 0.554F}, .edge = {0.741F, 0.749F, 0.814F}, .depth = 0.008F, .capillary = 0.004F, .wavelength = 0.18F, .steepness = 0.16F, .turning = 1.2F, .waves = 8.0F, .shortening = 1.4F, .roughness = 0.02F, .seed = 1U
};
