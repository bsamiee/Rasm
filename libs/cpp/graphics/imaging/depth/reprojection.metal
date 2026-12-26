#include <metal_stdlib>

#include "graphics/imaging/depth/reprojection.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/sampling.h"
#include "graphics/shading/surface_layers.h"
#include "graphics/shading/visibility.h"

#pragma METAL fp math_mode(safe)

// --- [VALUES] --------------------------------------------------------------------------

constant uint depth_buffer [[function_constant(reprojection_constant_depth_buffer)]];
constant uint depth_picture [[function_constant(reprojection_constant_depth_picture)]];

namespace {

constexpr constant float relative_depth_gap = 0.1F;
constexpr constant float relative_shadow_bias = 0.0025F;
constexpr constant float depth_fade_start = 0.65F;
constexpr constant float estimated_normal_roughness = 0.14F;
constexpr constant float minimum_roughness = 0.05F;
constexpr constant float shadow_clearance = 1.5F;
constexpr constant float shadow_growth = 2.0F;
constexpr constant uint shadow_steps = 8U;

// --- [TYPES] ---------------------------------------------------------------------------

struct Depth_reader {
    metal::texture2d<float> picture;
    metal::depth2d<float> buffer;
    metal_depth_coding coding;

    auto operator()(const float2 at) const -> float { return coding(depth_buffer != 0U ? buffer.sample(shading::flow_nearest, at) : picture.sample(shading::flow_nearest, at).x); }
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [RELIGHTING]

[[kernel]] void depth_relight(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float> picture [[texture(2), function_constant(depth_picture)]],
    metal::depth2d<float> buffer [[texture(2), function_constant(depth_buffer)]],
    metal::texture2d<float, metal::access::read> normals [[texture(3)]],
    metal::texture2d<float, metal::access::read> albedo [[texture(4)]],
    const constant Depth_relight& record [[buffer(0)]],
    const constant Relight_lamp* const lamps [[buffer(1)]]) {
    const uint2 id = grid_position();
    const float2 at = shading::sample_position(id);
    const uint2 size = texture_extent(output);
    const float4 original = source.read(id);
    const metal_depth_view view = record.view;
    const Depth_reader read_depth{picture, buffer, view.depth};
    const auto evaluate_relighting = [&](const float center) {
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
            const auto tangent = [&](const float2 step, const float2 depths, const float2 change) {
                const bool before = change.x < change.y;
                const float side = before ? -1.0F : 1.0F;
                const float beyond = before ? depths.x : depths.y;
                return side * (world_point(view, at + side * step, metal::isfinite(beyond) ? beyond : center) - point);
            };
            const float3 stored = sampled_normal(normals, id, record.has_normals != 0U);
            const bool derived = metal::all(stored == 0.0F);
            const float3 axis = derived ? safe_normalize(metal::cross(tangent(right.yx, down, gaps[1]), tangent(right, across, gaps[0]))) : stored;
            const float3 normal = metal::all(axis == 0.0F) ? facing : metal::faceforward(-axis, facing, axis);
            const float4 base = record.has_albedo != 0U ? albedo.read(id) : float4(0.0F);
            const float3 measured = unpremultiply_translucent(original).rgb;
            const float3 color = metal::saturate(base.a > 0.0F ? unpremultiply_translucent(base).rgb : safe_div(measured, float3(record.prior_illumination), measured));
            const float roughness = metal::max(record.roughness, derived ? estimated_normal_roughness : minimum_roughness);
            const auto reflectance = shading::viewed(shading::Base{dielectric_surface(color, roughness), shading::basis(normal)}, {facing});
            const float grazing = 1.0F - metal::saturate(metal::dot(normal, facing));
            const metal_contact_parameters contact{
                .bias = metal::max(record.shadow_bias, relative_shadow_bias * center),
                .thickness = limit,
                .growth = shadow_growth,
                .soft = float2(0.0F),
                .clearance = shadow_clearance,
                .fade = 0.0F,
                .steps = shadow_steps
            };
            const auto is_occluded = [&](const float3 offset, const float trail) {
                const auto blocker = [&](const uint2 texel) {
                    const float distance = read_depth(shading::sample_position(texel));
                    return shading::Blocker{distance, float(metal::isfinite(distance))};
                };
                return trail > 0.0F && shading::contact_occlusion<shadow_steps>(view, size, id, contact, 1.0F, point, trail * safe_normalize(offset), blocker) > 0.0F;
            };
            const auto lamp_light = [&](const Relight_lamp lamp) {
                const bool is_point_source = lamp.range > 0.0F;
                const float3 offset = is_point_source ? float3(lamp.place) - point : float3(lamp.place);
                const float square = metal::length_squared(offset);
                const float window = metal::saturate(1.0F - safe_div(square, lamp.range * lamp.range));
                const float arriving = is_point_source ? window * window / metal::max(1.0F, square) : 1.0F;
                const float trail = is_point_source ? metal::min(metal::sqrt(square), lamp.shadow_distance) : lamp.shadow_distance;
                const float3 lobe = arriving > 0.0F ? reflectance.evaluate(safe_normalize(offset), lamp.angular_radius).value : float3(0.0F);
                const bool arrives = metal::any(lobe > 0.0F) && !is_occluded(offset, trail);
                return arrives ? arriving * metal::mix(1.0F, grazing * grazing, lamp.rim) * float3(lamp.radiance) * lobe : float3(0.0F);
            };
            const float3 illumination = fold(Steps<relight_most_lights>(record.lights), float3(0.0F), [&](const uint index, const float3 sum) {
                return metal::any(float3(lamps[index].radiance) > 0.0F) ? sum + lamp_light(lamps[index]) : sum;
            });
            return float4(original.rgb + (1.0F - metal::smoothstep(depth_fade_start * limit, limit, gap)) * original.a * illumination, original.a);
        };
        return gap < limit ? lit() : original;
    };
    const float center = record.lights != 0U && original.a > 0.0F ? read_depth(at) : INFINITY;
    output.write(metal::isfinite(center) ? evaluate_relighting(center) : original, id);
}

// --- [MOTION_VECTORS]

[[kernel]] void camera_velocity(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> picture [[texture(1), function_constant(depth_picture)]],
    metal::depth2d<float> buffer [[texture(1), function_constant(depth_buffer)]],
    const constant Camera_velocity& record [[buffer(0)]]) {
    const uint2 id = grid_position();
    const float2 at = shading::sample_position(id);
    const float2 steady = at - float2(record.current.jitter);
    const metal_camera_parameters camera = record.current.camera;
    const float center = Depth_reader{picture, buffer, record.current.depth}(at);
    const bool surface = metal::isfinite(center);
    const Projected before = surface ? camera_pixel(record.previous, float4(world_point(camera, steady, center), 1.0F)) : distant(record.previous, world_ray(camera, steady).direction);
    output.write(present(before.point) ? float4(before.point - steady, 1.0F, surface ? before.depth - center : 0.0F) : float4(0.0F), id);
}

[[kernel]] void camera_motion_maximum(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> velocity [[texture(1)]],
    metal::texture2d<float> picture [[texture(2), function_constant(depth_picture)]],
    metal::depth2d<float> buffer [[texture(2), function_constant(depth_buffer)]],
    const constant Camera_blur& blur [[buffer(0)]],
    const uint2 group [[dispatch_threads_per_threadgroup]],
    const uint lane [[thread_index_in_simdgroup]]) {
    const uint2 tile = grid_position() / group;
    const uint side = blur.motion.tile;
    const uint2 extent = texture_extent(velocity);
    const auto texel = [&](const uint index) { return tile * side + uint2(index % side, index / side); };
    const float4 held = fold_share<metal_motion_most_tile * metal_motion_most_tile>(side * side, {lane, metal::simd_sum(1U)}, float4(0.0F), [&](const uint index, const float4 fastest) {
        const uint2 at = texel(index);
        const float4 candidate = metal::all(at < extent) ? float4(velocity.read(at).xyz, float(index)) : float4(0.0F);
        return candidate.z > 0.0F && metal::length_squared(candidate.xy) > metal::length_squared(fastest.xy) ? candidate : fastest;
    });
    const float speed = metal::length_squared(held.xy);
    const float4 fastest = metal::simd_shuffle(held, ushort(metal::simd_min(speed == metal::simd_max(speed) ? lane : UINT_MAX)));
    const auto depth = Depth_reader{picture, buffer, blur.depth};
    metal::simd_is_first() ? output.write(float4(fastest.xy, depth(shading::sample_position(texel(uint(fastest.w)))), fastest.z), tile) : void();
}

// --- [MOTION_BLUR]

[[kernel]] void camera_motion_blur(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> velocity [[texture(2)]],
    metal::texture2d<float, metal::access::read> maximum [[texture(3)]],
    metal::texture2d<float> picture [[texture(4), function_constant(depth_picture)]],
    metal::depth2d<float> buffer [[texture(4), function_constant(depth_buffer)]],
    const constant Camera_blur& blur [[buffer(0)]]) {
    const uint2 id = grid_position();
    const float2 at = shading::sample_position(id);
    const metal_motion_blur motion = blur.motion;
    const shading::Motion_blur_sampler<Depth_reader> moving{source, velocity, maximum, {picture, buffer, blur.depth}, blur.discontinuity, motion.reach, motion.shutter.reach(), motion.tile};
    const auto still = [&] { return source.sample(shading::flow_nearest, at); };
    const auto blurred = [&] {
        const float2 own = moving.clamp_velocity(velocity.read(id).xy);
        const float center_depth = moving.depth(at);
        const float2 other = moving.find_neighbor_velocity(at, own, center_depth);
        const float max_motion_length = metal::max(metal::length(own), metal::length(other));
        const auto integrate_exposure = [&] {
            const Steps<metal_motion_most_taps> steps(uint(metal::clamp(metal::ceil(motion.shutter.exposure / motion.shutter.interval * max_motion_length), 1.0F, float(motion.taps))));
            const float offset = steps.count > 1U ? sample_sequence(id, motion.frame, 0U)(0U).square.x : 0.5F;
            const float2 place = at / float2(texture_extent(velocity));
            const float scale = 1.0F / float(steps.count);
            return fold(steps, float4(0.0F), [&](const uint step, const float4 held) {
                const float moment = motion.shutter((float(step) + offset) * scale, place);
                return metal::fma(moving.sample(at, own, other, moment, center_depth).color, float4(scale), held);
            });
        };
        return max_motion_length > 0.0F ? integrate_exposure() : still();
    };
    output.write(motion.taps > 1U && moving.span > 0.0F && moving.maximum_displacement() > 0.0F ? blurred() : still(), id);
}
