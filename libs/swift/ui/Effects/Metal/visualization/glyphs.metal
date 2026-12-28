#include <metal_stdlib>

#include "graphics/effects/illumination.h"
#include "graphics/effects/layers/forms.h"
#include "graphics/effects/visualization.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/textures.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Glyph_field {
    shader_glyph_tile tile;
    metal::texture2d<float> image;

    auto operator()(const float2 at) const -> float {
        constexpr metal::sampler lookup(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
        const float4 crop(tile.crop);
        const float2 inside = metal::clamp(at, crop.xy + 0.5F, crop.xy + crop.zw - 0.5F);
        const float3 channels = image.sample(lookup, inside).xyz;
        const float level = metal::median3(channels.x, channels.y, channels.z);
        const float beyond = metal::length(at - inside);
        return (beyond > 0.0F ? metal::max(level, 0.0F) + beyond : level) - tile.weight;
    }

    auto slope(const float2 at, const float pixel) const -> float2 { return safe_normalize(central_difference(*this, at, pixel)); }
};

struct Glyph_site {
    Glyph_field field;
    float2 at;
    float pixel;
    float distance;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto glow(const shader_glyph_halo halo, const float distance) -> float {
    const float place = safe_div(metal::max(distance, 0.0F), halo.radius, 1.0F);
    return halo.radius > 0.0F ? metal::exp2(-halo.falloff * place) * (1.0F - smootherstep(halo.shoulder, 1.0F, place)) : 0.0F;
}

static inline auto diffused(const Illumination light, const float3 normal) -> float3 {
    const float3 room = shading::studio_radiance(light.held.studio, float3(normal.x, normal.z, -normal.y), 1.0F);
    return fold(Steps<shader_most_lamps>(light.held.lamps), room, [&](const uint index, const float3 sum) {
        const shader_finish_light lamp = light.lamps[index];
        return sum + M_1_PI_F * metal::saturate(metal::dot(normal, lamp.direction.xyz)) * lamp.color.rgb;
    });
}

// --- [SOLIDS]

static inline auto shaded(const shader_glyph_solid record, const Glyph_site site, const device void* const items) -> float4 {
    struct Sweep {
        float travel;
        float distance;
        float nearest;
        float reached;
    };

    const float pixel = site.pixel;
    const Illumination light{record.room, static_cast<const device shader_finish_light*>(items)};
    const auto toned = [&](const float3 color, const float3 normal) { return color * safe_div(diffused(light, normal), diffused(light, float3(0.0F, 0.0F, 1.0F)), float3(1.0F)); };
    const float depth = metal::length(record.extrusion);
    const auto walled = [&] {
        const float2 toward = record.extrusion / depth;
        const Sweep sweep = fold(
            Steps<shader_most_extrusion_steps>(record.steps),
            Sweep{0.0F, site.distance, site.distance, 0.0F},
            [&](const uint, const Sweep held) {
                const float travel = metal::min(depth, held.travel + metal::max(held.distance, pixel));
                const float distance = site.field(site.at - travel * toward);
                return distance < held.nearest ? Sweep{travel, distance, distance, travel} : Sweep{travel, distance, held.nearest, held.reached};
            },
            [&](const Sweep held) { return held.travel < depth && held.nearest > -0.5F * pixel; });
        const auto lit = [&] {
            const float2 slope = site.field.slope(site.at - sweep.reached * toward, pixel);
            const float open = 1.0F - record.occlusion * sweep.reached / depth;
            return premultiply(float4(open * toned(record.wall.rgb, float3(slope, 0.0F)), record.wall.a), shape_coverage(sweep.nearest, pixel));
        };
        return sweep.nearest < 0.5F * pixel ? lit() : float4(0.0F);
    };
    const auto faced = [&] {
        const auto raised = [&] {
            const Shape_contour contour{site.distance, site.field.slope(site.at, pixel)};
            const effect_layer_outline rim{.bezel = {record.bevel, 0.0F}, .rise = record.height, .section = effect_layer_section_smooth};
            const Dual<2> height = beveled(rim, contour, 0.0F, layer_place(float2(0.0F), pixel));
            const auto cut = [&] {
                const auto profile = reinterpret_cast<const device float*>(light.lamps + record.room.lamps);
                const auto level = [&](const float shift) { return ramp_sample(profile, 0U, record.profile, 0.0F, (shift * pixel - contour.distance) / record.bevel).x; };
                return safe_normalize(float3(record.height * (level(0.5F) - level(-0.5F)) / pixel * contour.slope, 1.0F));
            };
            const float3 normal = record.profile > 0U ? cut() : slope_normal(height.slope);
            return toned(record.face.rgb, normal) + light.reflected(normal, record.refractive_index, height.slope_variance());
        };
        const bool solid = record.height != 0.0F && record.bevel > 0.0F;
        return premultiply(float4(solid ? raised() : record.face.rgb, record.face.a), shape_coverage(site.distance, pixel));
    };
    const float shade = record.shadow_feather > 0.0F ? blurred_coverage(site.field(site.at - record.shadow_offset), record.shadow_feather) : 0.0F;
    const float4 behind = source_over(premultiply(record.shadow, shade), premultiply(record.glow, glow(record.halo, site.distance)));
    const float4 body = depth > 0.0F ? source_over(behind, walled()) : behind;
    const float4 front = site.distance < 0.5F * pixel ? source_over(body, faced()) : body;
    return source_over(front, premultiply(record.outline, outline_coverage(site.distance, record.outline_width, pixel)));
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void glyph_shade(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float> field [[texture(1)]],
    const constant shader_glyph_solid& record [[buffer(0)]],
    const device void* const items [[buffer(1)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const shader_glyph_solid style = record;
    const Glyph_field source{style.tile, field};
    const float4 crop(style.tile.crop);
    const float2 scale = crop.zw / float2(texture_extent(output));
    const float2 at = crop.xy + shading::sample_position(gid) * scale;
    output.write(shaded(style, Glyph_site{source, at, metal::max(scale.x, scale.y), source(at)}, items), gid);
}
