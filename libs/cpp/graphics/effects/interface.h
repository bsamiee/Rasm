#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <simd/vector_types.h>
#include <stdint.h>
#endif

#include "illumination.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { shader_most_regions = 256, shader_orb_steps = 12 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct shader_region {
    simd_float4 rectangle;
    simd_float4 radii;
} shader_region;

typedef struct shader_merge_region {
    shader_region region;
    simd_float4 fill;
} shader_merge_region;

typedef struct shader_control_merge {
    simd_float4 rim_color;
    shader_illumination room;
    float radius MEANING("Points over which neighboring shapes flow together");
    float rim;
    float reach MEANING("Points content may move into a joint");
    float relief MEANING("Points the middle of a control rises above its edge");
    float index PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Refractive index of the glossy skin") USUAL(1.3F, 1.8F);
    float support MEANING("Distance beyond which a shape adds nothing the target can store");
    uint32_t regions PARAMETER(parameter_unit_one, 0.0F, shader_most_regions, "Shapes read after the record");
} shader_control_merge;

typedef struct shader_pointer_light {
    simd_float4 color;
    simd_float4 radii;
    simd_float2 position;
    float radius;
    float presence;
    float border;
    float fill;
    float falloff;
} shader_pointer_light;

typedef struct shader_contrast_veil {
    float dark;
    float light;
    float pole;
    float limit;
    float softness;
    float blur;
    float history;
    float center;
} shader_contrast_veil;

typedef struct shader_spotlight {
    simd_float4 dim;
    simd_float4 rim_color;
    float feather;
    float rim;
    float desaturation;
    float falloff;
    uint32_t regions;
} shader_spotlight;

typedef struct shader_selection_ants {
    simd_float4 first;
    simd_float4 second;
    float phase;
    float dash;
    float width;
    float range;
} shader_selection_ants;

typedef struct shader_voice_orb {
    simd_float4 color;
    simd_float4 ribbon;
    shader_illumination room;
    packed_float3 bands MEANING("Loudness of low, middle and high tones, which light the core, the middle and the shell");
    float level;
    packed_float2 opacity MEANING("Opacity of clear and of dense fluid");
    float index PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Refractive index of the skin") USUAL(1.3F, 1.8F);
    float agitation;
    float phase PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a loop of the motion");
    float rim;
    float frequency;
    float turbulence;
    float emission;
    float ribbon_gain;
    float halo_gain;
    float resting MEANING("Light without sound");
    float haze MEANING("Light between the sheets");
    float sheet MEANING("Thickness of a luminous sheet in the units of the noise");
    float swirl MEANING("Radians the core turns ahead of the skin");
    float depth MEANING("Optical depth of one radius of fluid");
    uint32_t seed;
} shader_voice_orb;

typedef struct shader_pixel_loupe {
    shader_region region;
    simd_float4 grid;
    simd_float4 mark;
    simd_float2 center;
    simd_float2 anchor;
    simd_float2 marked;
    packed_float2 onset MEANING("Zoom at which the grid appears, and at which it is whole");
    float zoom;
} shader_pixel_loupe;

typedef struct shader_liquid_level {
    shader_region region;
    simd_float4 top;
    simd_float4 bottom;
    simd_float4 rim;
    simd_float2 waves;
    simd_float2 phase;
    simd_float2 back_phase;
    packed_float2 back MEANING("Height and opacity of the wave behind, as shares of the one in front");
    float value;
    float tilt;
    float amplitude;
    float meniscus MEANING("Points the liquid climbs a wall");
    float noise;
    float crest MEANING("Share of the rim light that enters the liquid under a crest");
    uint32_t seed;
} shader_liquid_level;

typedef struct shader_hold_fill {
    shader_region region;
    simd_float4 fill;
    simd_float4 rim;
    simd_float2 press;
    float progress;
    float radius;
    float edge;
    packed_float2 wake MEANING("Points the light behind the edge reaches, and its share of the rim");
} shader_hold_fill;

typedef struct shader_scan_reveal {
    simd_float4 color;
    simd_float4 tint;
    simd_float2 axis;
    float progress;
    float width;
    float grid;
    float decay;
    float feather;
    float guides;
    float base MEANING("Light of the band where the picture has no edge");
    float fade MEANING("Share of the progress over which the scan leaves");
} shader_scan_reveal;

static_assert(sizeof(shader_region) == 32U && alignof(shader_region) == 16U);
static_assert(sizeof(shader_merge_region) == 48U && alignof(shader_merge_region) == 16U);
static_assert(sizeof(shader_control_merge) == 128U && alignof(shader_control_merge) == 16U);
static_assert(sizeof(shader_pointer_light) == 64U && alignof(shader_pointer_light) == 16U);
static_assert(sizeof(shader_contrast_veil) == 32U && alignof(shader_contrast_veil) == 4U);
static_assert(sizeof(shader_spotlight) == 64U && alignof(shader_spotlight) == 16U);
static_assert(sizeof(shader_selection_ants) == 48U && alignof(shader_selection_ants) == 16U);
static_assert(sizeof(shader_voice_orb) == 208U && alignof(shader_voice_orb) == 16U);
static_assert(sizeof(shader_pixel_loupe) == 112U && alignof(shader_pixel_loupe) == 16U);
static_assert(sizeof(shader_liquid_level) == 144U && alignof(shader_liquid_level) == 16U);
static_assert(sizeof(shader_hold_fill) == 96U && alignof(shader_hold_fill) == 16U);
static_assert(sizeof(shader_scan_reveal) == 80U && alignof(shader_scan_reveal) == 16U);

#ifdef __METAL_VERSION__
#include "../shading/fields.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto corner_radius(const float4 radii, const float2 local) -> float {
    const float2 sides = metal::select(radii.xz, radii.yw, local.x > 0.0F);
    return metal::select(sides.x, sides.y, local.y > 0.0F);
}

static inline auto region_contour(const float2 point, const shader_region region) -> Field_contour {
    const float2 half_size = 0.5F * region.rectangle.zw;
    const float2 local = point - (region.rectangle.xy + half_size);
    return metal::all(half_size > 0.0F) ? sdf_shape_contour(local, half_size, corner_radius(region.radii, local), true) : Field_contour{INFINITY, float2(0.0F)};
}

static inline auto region_reach(const float2 point, const float4 rectangle) -> float {
    const float2 outside = metal::max(rectangle.xy - point, point - rectangle.xy - rectangle.zw);
    return metal::max3(outside.x, outside.y, 0.0F);
}

static inline auto dash_share(const float phase, const float duty, const float footprint) -> float {
    const auto inked = [duty](const float at) { return metal::floor(at) * duty + metal::min(metal::fract(at), duty); };
    return metal::saturate((inked(phase + 0.5F * footprint) - inked(phase - 0.5F * footprint)) / metal::max(footprint, FLT_EPSILON));
}

struct Merged_shape {
    Field_contour contour;
    float4 material;
    float weight;
};

template <typename Region, typename Material>
static inline auto merged(const float2 point, const uint count, const float radius, const float support, const float farthest, const Region region, const Material material) -> Merged_shape {
    const auto share = [&](const float lead) { return radius > 0.0F ? metal::exp(lead / radius) : float(lead == 0.0F); };
    const Merged_shape sum = fold(Steps<shader_most_regions>(count), Merged_shape{{farthest, float2(0.0F)}, float4(0.0F), 0.0F}, [&](const uint index, const Merged_shape held) {
        const auto nearby = [&] {
            const Field_contour own = region_contour(point, region(index));
            const float nearest = metal::min(held.contour.distance, own.distance);
            const auto joined = [&]() -> Merged_shape {
                const float added = share(nearest - own.distance);
                const float kept = share(nearest - held.contour.distance);
                return {{nearest, kept * held.contour.slope + added * own.slope}, kept * held.material + added * material(index, own), kept * held.weight + added};
            };
            return nearest - own.distance >= -support ? joined() : held;
        };
        return region_reach(point, region(index).rectangle) <= metal::max(held.contour.distance, 0.0F) + support ? nearby() : held;
    });
    const float inverse = safe_div(1.0F, sum.weight);
    return {{sum.contour.distance - (sum.weight > 0.0F ? radius * metal::log(sum.weight) : 0.0F), safe_normalize(sum.contour.slope)}, sum.material * inverse, sum.weight};
}
#endif
