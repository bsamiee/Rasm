#pragma once

#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/scatter.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"

#ifdef __METAL_VERSION__
#include "graphics/imaging/color/records.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/textures.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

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

static_assert(sizeof(Embers) == 392U && alignof(Embers) == 8U && __builtin_offsetof(Embers, frame) == 312U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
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
