#pragma once

#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/scatter.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"

#ifdef __METAL_VERSION__
#include "graphics/imaging/color/program.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/fields/gradient_noise.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/textures.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum Flame_limit : uint32_t { flame_limit_slices = 16U } Flame_limit;

typedef struct Flame {
    metal_table_texture glow MEANING("Light of soot from the coolest to the hottest");
    metal_packed_float3x2 frame MEANING("Pixels to places over the root of the flame, up along the second axis");
    metal_seed_parameters seed;
    float width MEANING("Width of the fuel at the root");
    float height MEANING("Height at which still air has burned it");
    float root PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the height over which the flame rounds in under itself") USUAL(0.05F, 0.3F);
    float lean MEANING("Way to the side for each unit of rise");
    float climb MEANING("Way the gas has risen");
    float churn MEANING("Way its folds have turned over, in folds");
    float fold MEANING("Width of a fold");
    float stretch PARAMETER(parameter_unit_one, 0.1F, 10.0F, "Height of a fold over its width") USUAL(1.0F, 4.0F);
    metal_octaves_parameters octaves;
    float turbulence PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Swing of the fuel around its mean, 0 for a still flame") USUAL(0.2F, 2.0F);
    float sway PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Widths the tip is carried to the side") USUAL(0.0F, 1.0F);
    float sheet PARAMETER(parameter_unit_one, 0.001F, 1.0F, "Share of the fuel burning at once, which is the thickness of the glowing sheet") USUAL(0.05F, 0.3F);
    float soot PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Optical depth of a radius filled with soot") USUAL(0.5F, 5.0F);
    float cooling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Heat the gas loses on its way to the tip");
    uint32_t slices PARAMETER(parameter_unit_one, 1, flame_limit_slices, "Slices through the depth, which the sheet crosses in between") USUAL(4, 8);
    uint32_t reserved;
} Flame;

typedef struct Embers {
    metal_table_texture glow MEANING("Light of an ember from the coolest to the hottest");
    metal_scatter_parameters sparks;
    metal_packed_float3x2 frame MEANING("Pixels to places over the root of the flame, up along the second axis");
    metal_packed_float3x2 within MEANING("Those places to shares of the picture");
    float width MEANING("Width of the plume at the root, 0 to fill the picture");
    float height MEANING("Height of the flame, twice of which the last ember reaches");
    float lean MEANING("Way to the side for each unit of rise");
    float streak PARAMETER(parameter_unit_one, 1.0F, 100.0F, "Length of an ember along its way over its width") USUAL(1.0F, 4.0F);
    float halo PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light spread around an ember over the light in it") USUAL(0.0F, 0.2F);
    float halo_reach PARAMETER(parameter_unit_one, 1.0F, 20.0F, "Radii over which it spreads") USUAL(2.0F, 5.0F);
    float reflected PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light a cold ember returns") USUAL(0.01F, 0.05F);
    uint32_t reserved;
} Embers;

static_assert(sizeof(Flame_limit) == 4U && alignof(Flame_limit) == 4U);
static_assert(sizeof(Flame) == 128U && alignof(Flame) == 8U && __builtin_offsetof(Flame, width) == 44U && __builtin_offsetof(Flame, octaves) == 76U);
static_assert(sizeof(Embers) == 392U && alignof(Embers) == 8U && __builtin_offsetof(Embers, frame) == 312U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
template <typename Table>
[[gnu::always_inline]] inline auto flame_from(const float4 color, const float2 pixel, const Flame flame, const Table glow) -> float4 {
    constexpr float churned_root = 0.3F;
    const metal::float3x2 frame = transform(flame.frame);
    const float2 local = frame * float3(pixel, 1.0F);
    const float span = noise_footprint(frame);
    const float radius = 0.5F * flame.width;
    const float rise = local.y / flame.height;
    const float side = local.x - flame.lean * local.y;
    const float swing = flame.turbulence * (churned_root + metal::saturate(rise));
    const float carried = flame.sway * flame.width * metal::max(rise, 0.0F);
    const float under = flame.root > 0.0F ? metal::max(1.0F - rise / flame.root, 0.0F) : 0.0F;
    const float sheet = metal::max(flame.sheet, span * (1.0F / radius + swing / flame.fold));
    const float still = 1.0F - rise - under * under;
    const float beside = metal::max(metal::abs(side) - carried, 0.0F) / radius;
    const uint field = seeded(flame.seed);
    const auto folds = fbm(branch(field, 0U), flame.octaves);
    const auto wind = gradient_noise(branch(field, 1U)).vector(carried);
    const auto fuel = [&](const float depth) {
        const float height = (local.y - flame.climb) / flame.stretch;
        const float3 eddy = wind(float3(side, height, depth) / flame.width + float3(0.0F, 0.0F, flame.churn * flame.fold / flame.width), span / flame.width).value();
        const float2 across = float2(side, depth) + eddy.xy;
        return still - metal::length_squared(across / radius) + swing * folds(float3(across.x, height, across.y) / flame.fold + float3(0.0F, 0.0F, flame.churn), span / flame.fold).value;
    };

    struct Marched {
        float fuel;
        float4 light;
    };

    const auto marched = [&] {
        const Steps<flame_limit_slices> slices(metal::max(flame.slices, 1U));
        const float reach = radius * metal::sqrt(1.0F + churned_root * flame.turbulence) + carried;
        const float thickness = 2.0F * reach / float(slices.count);
        const float4 passed = fold(slices, Marched{fuel(reach) / sheet, float4(0.0F, 0.0F, 0.0F, 1.0F)}, [&](const uint slice, const Marched held) {
            const float next = fuel(reach - thickness * float(slice + 1U)) / sheet;
            const float2 burned = metal::precise::tanh(float2(held.fuel, next));
            const float crossed = next - held.fuel;
            const float middle = metal::precise::tanh(0.5F * (held.fuel + next));
            const float density = metal::abs(crossed) > 1e-2F ? (burned.y - burned.x) / crossed : 1.0F - middle * middle;
            const float heat = metal::saturate(0.5F + 0.25F * (burned.x + burned.y)) * (1.0F - flame.cooling * metal::saturate(rise));
            const float kept = metal::exp(-flame.soot * density * thickness / radius);
            return Marched{next, float4(held.light.rgb + held.light.a * (1.0F - kept) * ramp_sample(glow, 0U, glow.get_width(), 0.0F, heat).rgb, held.light.a * kept)};
        }).light;
        return source_over(color, float4(passed.rgb, 1.0F - passed.a));
    };
    return still - beside * beside + swing > -3.0F * sheet ? marched() : color;
}

template <typename Table>
[[gnu::always_inline]] inline auto embers_from(const float4 color, const float2 pixel, const Embers embers, const Table glow) -> float4 {
    const metal::float3x2 frame = transform(embers.frame);
    const float2 local = frame * float3(pixel, 1.0F);
    const float span = noise_footprint(frame);
    const float2 drawn_out(metal::sqrt(embers.streak), metal::rsqrt(embers.streak));
    const auto reach = [&](const float size, const float, const Scatter_lattice) { return size * embers.halo_reach * drawn_out.x * (1.0F + metal::abs(embers.lean)); };
    const auto plume = [&](const float2 site) {
        const float rise = site.y / embers.height;
        const float beside = metal::abs(site.x - embers.lean * site.y) / (0.5F * embers.width * (1.0F + metal::max(rise, 0.0F)));
        return rise > 0.0F ? (1.0F - metal::smoothstep(0.5F, 1.0F, beside)) * (1.0F - metal::smoothstep(1.0F, 2.0F, rise)) : 0.0F;
    };
    return scatter_fold(embers.sparks, local, reach, span, Scatter_frame{transform(embers.within)}, color, [&](const float4 held, const Scattered ember, const float2 offset, const Scatter_lattice) {
        const float2 across = float2(offset.x - embers.lean * offset.y, offset.y) * drawn_out;
        const float2 edge = across / (embers.halo_reach * metal::max(ember.size, span));
        const float spread = metal::saturate(1.0F - metal::length_squared(edge));
        const float share = ember.share * (embers.width > 0.0F ? plume(ember.site) : 1.0F);
        const float body = metal::saturate(share * scatter_disc(ember, across, 0.0F, span));
        const float light = ember.gain * (body + share * embers.halo * spread * spread);
        const float3 hot = ramp_sample(glow, 0U, glow.get_width(), 0.0F, 1.0F - ember.age).rgb;
        return source_over(held, float4(light * hot + embers.reflected * body, body));
    });
}
#endif
