#include <metal_stdlib>

#include "graphics/shading/camera.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/surfaces/layers.h"
#include "graphics/shading/surfaces/properties.h"
#include "graphics/shading/textures.h"
#include "graphics/shading/visibility.h"
#include "relighting.h"

#pragma METAL fp math_mode(safe)

// --- [VALUES] --------------------------------------------------------------------------

namespace {

constexpr constant float relative_depth_gap = 0.1F;
constexpr constant uint shadow_steps = 8U;
constexpr constant float darkest_share = 0.04F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Depth_picture {
    metal::texture2d<float> picture;
    shading_camera_depth coding;

    auto operator()(const float2 at) const -> float { return coding(picture.sample(edge_texels, at).r); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto present_share(const metal::texture2d<float, metal::access::read> light, const uint2 at) -> float3 {
    return metal::is_null_texture(light) ? float3(1.0F) : metal::clamp(light.read(at).rgb, darkest_share, 1.0F);
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [PRESENT_LIGHT]

[[kernel]] void imaging_present_light(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    metal::texture2d<float> depth [[texture(2)]],
    const constant Relighting& record [[buffer(0)]],
    const constant Present_light& settings [[buffer(1)]],
    const constant uint& spacing [[buffer(2)]]) {
    const uint2 id = grid_position();
    const uint2 extent = texture_extent(input);
    const Depth_picture read_depth{depth, record.view.depth};
    const float center = read_depth(shading::sample_position(id));
    const float4 own = input.read(id);
    const auto beside = [&](const float2 offset) { return uint2(metal::clamp(float2(id) + metal::rint(offset), float2(0.0F), float2(extent) - 1.0F)); };
    const auto compared = [&] {
        const auto measured = [](const float4 color) { return substance(unpremultiply(color).rgb); };
        const float3 mine = measured(own);
        const float reach = settings.reach * float(metal::min(extent.x, extent.y));
        const auto turn = rotation(math_tau * unit_draws(int2(id), 0U).x);
        const Steps<uint(relighting_most_taps)> taps(settings.taps);
        const float2 sum = fold(taps, float2(metal::powr(mine.x, 12.0F), 1.0F), [&](const uint tap, const float2 held) {
            const float4 color = input.read(beside(turn * (reach * fibonacci_point(tap, taps.count).disc())));
            const float3 other = measured(color);
            const float weight = metal::saturate(color.a) * same_substance(mine, other, settings.likeness);
            return held + weight * float2(metal::powr(other.x, 12.0F), 1.0F);
        });
        const float brightest = metal::max(metal::powr(sum.x / sum.y, 1.0F / 12.0F), mine.x);
        const float share = safe_div(mine.x, brightest, 1.0F);
        return share * share * share;
    };
    const auto smoothed = [&] {
        constexpr uint side = 5U;
        constexpr float span = 0.8F;
        const float level = metal::log2(metal::max(own.r, darkest_share));
        const float gap = metal::max(record.discontinuity, relative_depth_gap * center);
        const float2 sum = fold(Steps<side * side>(), float2(0.0F), [&](const uint index, const float2 held) {
            const float2 step = float2(index % side, index / side) - 2.0F;
            const uint2 at = beside(step * float(spacing));
            const float other = metal::log2(metal::max(input.read(at).r, darkest_share));
            const bool joined = metal::abs(read_depth(shading::sample_position(at)) - center) < gap;
            return joined ? held + gaussian_weight(metal::length_squared(step), M_SQRT2_F) * gaussian_weight((other - level) * (other - level), span) * float2(other, 1.0F) : held;
        });
        return metal::exp2(safe_div(sum.x, sum.y, level));
    };
    const bool surface = metal::isfinite(center) && own.a > 0.0F;
    const float share = !surface ? 1.0F : spacing == 0U ? compared() : smoothed();
    output.write(float4(float3(metal::clamp(share, darkest_share, 1.0F)), 1.0F), id);
}

// --- [RELIGHTING]

[[kernel]] void imaging_relight(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> scene [[texture(1)]],
    metal::texture2d<float> depth [[texture(2)]],
    metal::texture2d<float, metal::access::read> normals [[texture(3)]],
    metal::texture2d<float, metal::access::read> albedo [[texture(4)]],
    metal::texture2d<float, metal::access::read> light [[texture(5)]],
    const constant Relighting& record [[buffer(0)]],
    const constant Relighting_lamp* const lamps [[buffer(1)]]) {
    const uint2 id = grid_position();
    const float2 at = shading::sample_position(id);
    const uint2 size = texture_extent(output);
    const float4 original = scene.read(id);
    const shading_camera_view view = record.view;
    const Depth_picture read_depth{depth, view.depth};
    const auto relit = [&](const float center) {
        const float3 share = present_share(light, id);
        const float3 kept = original.rgb * metal::mix(float3(record.ambient) / share, 1.0F, record.retained);
        const float limit = metal::max(record.discontinuity, relative_depth_gap * center);
        const auto beside = [&](const float2 step) { return shading::inside_extent(at + step, size) ? read_depth(at + step) : INFINITY; };
        const float2 right(1.0F, 0.0F);
        const float2 across(beside(-right), beside(right));
        const float2 down(beside(-right.yx), beside(right.yx));
        const metal::float2x2 gaps(metal::abs(across - center), metal::abs(down - center));
        const float2 nearest = metal::select(float2(metal::min(gaps[0].x, gaps[0].y), metal::min(gaps[1].x, gaps[1].y)), float2(0.0F), size == 1U);
        const float gap = metal::max(nearest.x, nearest.y);
        const auto lit = [&] {
            const float3 point = world_point(view, at, center);
            const float3 facing = -world_ray(view.camera, at - float2(view.jitter)).direction;
            const float3 stored = sampled_normal(normals, id);
            const bool derived = metal::all(stored == 0.0F);
            const auto meters = [&](const uint2 pixel) { return read_depth(shading::sample_position(pixel)); };
            const float3 normal = derived ? depth_normal(meters, view, id, size, facing) : metal::faceforward(-stored, facing, stored);
            const float4 base = read_or(albedo, id, float4(0.0F));
            const float3 measured = unpremultiply(original).rgb;
            const float3 color = metal::saturate(base.a > 0.0F ? unpremultiply(base).rgb : safe_div(measured, float3(record.level) * share, measured));
            const float roughness = metal::max(record.roughness, derived ? 0.14F : 0.05F);
            const auto reflectance = shading::viewed(shading::Base{dielectric_surface(color, roughness), shading::basis(normal)}, {facing});
            const float grazing = 1.0F - metal::saturate(metal::dot(normal, facing));
            const metal_contact_parameters contact{
                .bias = metal::max(record.shadow_bias, 0.0025F * center), .thickness = limit, .growth = 2.0F, .soft = float2(0.0F), .clearance = 1.5F, .fade = 0.0F, .steps = shadow_steps
            };
            const auto blocker = [&](const uint2 texel) {
                const float distance = read_depth(shading::sample_position(texel));
                return shading::Blocker{distance, float(metal::isfinite(distance))};
            };
            const auto unhidden = [&](const float3 way, const float radius, const float trail) {
                const Steps<uint(relighting_most_rays)> rays(radius > 0.0F ? metal::max(record.rays, 1U) : 1U);
                const bool several = rays.count > 1U;
                const auto sequence = sample_sequence(id, 0U, 0U, rays.count);
                const metal::float3x3 lamp = shading::basis(way);
                const float2 sum = fold(rays, float2(0.0F), [&](const uint ray, const float2 held) {
                    const float3 toward = several ? lamp * sequence(ray).cap(1.0F - metal::cos(radius)) : way;
                    const float start = several ? sequence(ray, 1U).scalar() : 1.0F;
                    const auto open = [&] { return float(shading::contact_occlusion<shadow_steps>(view, size, id, contact, start, point, trail * toward, blocker) <= 0.0F); };
                    return !several || metal::dot(toward, normal) > 0.0F ? held + float2(open(), 1.0F) : held;
                });
                return safe_div(sum.x, sum.y);
            };
            const auto lamp_light = [&](const Relighting_lamp lamp) {
                const bool placed = lamp.range > 0.0F;
                const float3 offset = placed ? float3(lamp.place) - point : float3(lamp.place);
                const float square = metal::length_squared(offset);
                const float window = metal::saturate(1.0F - safe_div(square, lamp.range * lamp.range));
                const float arriving = placed ? window * window / metal::max(1.0F, square) : 1.0F;
                const float trail = placed ? metal::min(metal::sqrt(square), lamp.shadow_distance) : lamp.shadow_distance;
                const float3 way = safe_normalize(offset);
                const float3 lobe = arriving > 0.0F ? reflectance.evaluate(way, lamp.angular_radius).value : float3(0.0F);
                const float seen = !metal::any(lobe > 0.0F) ? 0.0F : trail > 0.0F ? unhidden(way, lamp.angular_radius, trail) : 1.0F;
                return seen > 0.0F ? seen * arriving * metal::mix(1.0F, grazing * grazing, lamp.rim) * float3(lamp.radiance) * lobe : float3(0.0F);
            };
            const float3 added = fold(Steps<uint(relighting_most_lamps)>(record.lamps), float3(0.0F), [&](const uint index, const float3 sum) {
                return metal::any(float3(lamps[index].radiance) > 0.0F) ? sum + lamp_light(lamps[index]) : sum;
            });
            return (1.0F - metal::smoothstep(0.65F * limit, limit, gap)) * original.a * added;
        };
        return float4(kept + (record.lamps != 0U && gap < limit ? lit() : float3(0.0F)), original.a);
    };
    const float center = original.a > 0.0F ? read_depth(at) : INFINITY;
    output.write(metal::isfinite(center) ? relit(center) : original, id);
}
