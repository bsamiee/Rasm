#include <metal_stdlib>

#include "graphics/effects/finishing.h"
#include "graphics/shading/color.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/sampling.h"
#include "materials/finish_lighting.h"
#include "viewport/viewport.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr metal::sampler image_linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
constexpr metal::sampler image_nearest(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::nearest);

// --- [MODELS] --------------------------------------------------------------------------

template <typename Depth>
struct Depth_field {
    Depth texture;
    shader_depth_range range;

    auto extent() const -> uint2 { return texture_extent(texture); }

    auto operator()(const float2 at) const -> float { return float4(texture.sample(image_nearest, at)).x; }

    auto covers(const float depth) const -> bool { return metal::abs(depth - range.clear) > FLT_EPSILON; }
};

template <typename Depth>
struct Relight_frame {
    viewport::Camera camera;
    float3 point;
    Depth_field<Depth> depth;
    float2 pixel;
    float shadow_bias;
    float facing;

    auto shadowed(const float3 direction, const float trail) const -> bool {
        const uint2 size = depth.extent();
        const auto blocked = [&](const uint step) {
            const float fraction = float(step) / 8.0F;
            const float4 projected = viewport::project(camera, size, point + direction * (trail * fraction * fraction));
            const auto behind = [&] {
                const float sampled = depth(projected.xy);
                const float separation = (projected.z - sampled) * depth.range.direction;
                return depth.covers(sampled) && separation > shadow_bias && separation < depth.range.discontinuity;
            };
            return projected.w > 0.0F && projected.z > 0.0F && projected.z < 1.0F && viewport::inside(projected.xy, size) && metal::length_squared(projected.xy - pixel) > 1.0F && behind();
        };
        return trail > 0.0F && (blocked(1U) || blocked(2U) || blocked(3U) || blocked(4U) || blocked(5U) || blocked(6U) || blocked(7U) || blocked(8U));
    }

    auto lit(const Surface_lobes surface, const constant shader_relight_source& light) const -> float3 {
        const float range = light.location.w;
        const bool positioned = range > 0.0F;
        const float3 towards = positioned ? light.location.xyz - point : light.location.xyz;
        const float square = metal::length_squared(towards);
        const float distance = metal::sqrt(square);
        const float3 direction = towards / metal::max(distance, FLT_MIN);
        const float window = metal::saturate(1.0F - square / (range * range));
        const float reach = positioned ? window * window / metal::max(1.0F, square) : 1.0F;
        const float trail = positioned ? metal::min(distance, light.shadow_distance) : light.shadow_distance;
        const float3 lobe = reach > 0.0F ? lit_lobe(surface, float4(direction, light.angular_radius)) : float3(0.0F);
        const float rim = metal::mix(1.0F, (1.0F - facing) * (1.0F - facing), light.rim);
        return metal::any(lobe > 0.0F) && !shadowed(direction, trail) ? reach * rim * light.radiance * lobe : float3(0.0F);
    }
};

// --- [COMPOSITION] ---------------------------------------------------------------------

// --- [DEPTH_RELIGHT]

template <typename Depth>
[[kernel]] void depth_relight(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    Depth texture [[texture(2)]],
    metal::texture2d<float, metal::access::read> normals [[texture(3)]],
    metal::texture2d<float, metal::access::read> albedo [[texture(4)]],
    const constant float4* const view [[buffer(0)]],
    constant shader_relight& record [[buffer(1)]],
    const constant shader_relight_source* const lights [[buffer(2)]],
    const uint2 id [[thread_position_in_grid]]) {
    const Depth_field<Depth> depth{texture, record.depth};
    const float2 at = viewport::sample_position(id);
    const float4 original = source.read(id);
    const float center = depth(at);
    const auto illuminated = [&] {
        const auto neighbor = [&](const float2 step) {
            const float value = depth(at + step);
            return float2(value, depth.covers(value) ? metal::abs(value - center) : INFINITY);
        };
        const float2 x(1.0F, 0.0F);
        const float2 west = neighbor(-x);
        const float2 east = neighbor(x);
        const float2 north = neighbor(-x.yx);
        const float2 south = neighbor(x.yx);
        const float2 nearest = float2(metal::min(west.y, east.y), metal::min(north.y, south.y));
        const auto shaded = [&] {
            const viewport::Camera camera = viewport::camera(view);
            const uint2 size = depth.extent();
            const auto point_at = [&](const float2 step, const float value) { return viewport::unproject(camera, size, float3(at + step, value)); };
            const float3 point = point_at(float2(0.0F), center);
            const float3 facing_view = -record.depth.direction * viewport::view_ray(camera, size, at).direction;
            const auto derived = [&] {
                const float3 across = west.y < east.y ? point - point_at(-x, west.x) : point_at(x, east.x) - point;
                const float3 down = north.y < south.y ? point - point_at(-x.yx, north.x) : point_at(x.yx, south.x) - point;
                return metal::cross(down, across);
            };
            const float3 axis = safe_normalize(metal::is_null_texture(normals) ? derived() : normals.read(id).xyz);
            const float3 normal = metal::dot(axis, facing_view) < 0.0F ? -axis : axis;
            const float3 base = metal::is_null_texture(albedo) ? unpremultiply(original).rgb / metal::max(record.prior_illumination, FLT_MIN) : unpremultiply(albedo.read(id)).rgb;
            const Surface_lobes surface =
                surface_lobes({normal, viewport::across(normal), metal::saturate(base), facing_view, record.roughness, 0.0F, 0.0F, 0.0F, 1.0F, 0.0F, float4(0.0F, 1.0F, 1.0F, 0.0F)});
            const Relight_frame<Depth> frame{camera, point, depth, at, record.shadow_bias, metal::saturate(metal::dot(normal, facing_view))};
            const auto gathered = [&](const auto& self, const float3 sum, const uint index) -> float3 {
                return index < record.lights ? self(self, sum + frame.lit(surface, lights[index]), index + 1U) : sum;
            };
            const float jump = metal::max(metal::max(west.y, east.y), metal::max(north.y, south.y));
            const float edge = 1.0F - metal::smoothstep(0.5F * record.depth.discontinuity, record.depth.discontinuity, jump);
            return float4(original.rgb + edge * gathered(gathered, float3(0.0F), 0U) * original.a, original.a);
        };
        return metal::all(nearest < record.depth.discontinuity) ? shaded() : original;
    };
    output.write(original.a > 0.0F && depth.covers(center) ? illuminated() : original, id);
}

template [[host_name("depth_relight")]] [[kernel]] decltype(depth_relight<metal::texture2d<float>>) depth_relight<metal::texture2d<float>>;
template [[host_name("native_depth_relight")]] [[kernel]] decltype(depth_relight<metal::depth2d<float>>) depth_relight<metal::depth2d<float>>;

// --- [CAMERA_MOTION_BLUR]

template <typename Depth>
[[kernel]] void camera_velocity(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    Depth texture [[texture(1)]],
    const constant float4* const view [[buffer(0)]],
    constant shader_camera_blur& record [[buffer(1)]],
    const uint2 id [[thread_position_in_grid]]) {
    const Depth_field<Depth> depth{texture, record.depth};
    const uint2 size = depth.extent();
    const float2 at = viewport::sample_position(id);
    const float center = depth(at);
    const float4 previous = record.previous * float4(viewport::unproject(viewport::camera(view), size, float3(at, center)), 1.0F);
    const auto motion = [&] {
        const float2 offset = record.shutter * (viewport::ndc_to_pixel(previous.xy / previous.w, float2(size)) - at);
        return offset * metal::min(1.0F, record.reach / metal::max(metal::length(offset), FLT_MIN));
    };
    const bool valid = previous.w > 0.0F && depth.covers(center) && metal::all(metal::isfinite(previous));
    output.write(float4(valid ? motion() : float2(0.0F), float(valid), 0.0F), id);
}

template [[host_name("camera_velocity")]] [[kernel]] decltype(camera_velocity<metal::texture2d<float>>) camera_velocity<metal::texture2d<float>>;
template [[host_name("native_camera_velocity")]] [[kernel]] decltype(camera_velocity<metal::depth2d<float>>) camera_velocity<metal::depth2d<float>>;

template <typename Depth>
[[kernel]] void camera_motion_maximum(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> velocity [[texture(1)]],
    Depth texture [[texture(2)]],
    constant shader_camera_blur& record [[buffer(0)]],
    const uint2 id [[threadgroup_position_in_grid]],
    const uint lane [[thread_index_in_simdgroup]],
    const uint lanes [[threads_per_simdgroup]]) {
    const uint2 extent = texture_extent(velocity);
    const uint2 start = id * record.tile;
    const uint count = record.tile * record.tile;
    const auto texel = [&](const uint step) { return start + uint2(step % record.tile, step / record.tile); };
    const auto fastest = [&](const auto& self, const float4 held, const uint step) -> float4 {
        const auto faster = [&] {
            const uint2 at = texel(step);
            const float4 candidate = metal::all(at < extent) ? float4(velocity.read(at).xyz, float(step)) : float4(0.0F);
            return metal::length_squared(candidate.xy) > metal::length_squared(held.xy) ? candidate : held;
        };
        return step < count ? self(self, faster(), step + lanes) : held;
    };
    const float4 held = fastest(fastest, float4(0.0F), lane);
    const float speed = metal::length_squared(held.xy);
    const uint winner = metal::simd_min(speed == metal::simd_max(speed) ? lane : UINT_MAX);
    const float4 chosen = metal::simd_shuffle(held, ushort(winner));
    const auto publish = [&] {
        output.write(float4(chosen.xy, Depth_field<Depth>{texture, record.depth}(viewport::sample_position(texel(uint(chosen.w)))), chosen.z), id);
        return winner;
    };
    static_cast<void>(lane == winner ? publish() : winner);
}

template [[host_name("camera_motion_maximum")]] [[kernel]] decltype(camera_motion_maximum<metal::texture2d<float>>) camera_motion_maximum<metal::texture2d<float>>;
template [[host_name("native_camera_motion_maximum")]] [[kernel]] decltype(camera_motion_maximum<metal::depth2d<float>>) camera_motion_maximum<metal::depth2d<float>>;

template <typename Depth>
[[kernel]] void camera_motion_blur(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> velocity [[texture(2)]],
    metal::texture2d<float, metal::access::read> maximum [[texture(3)]],
    Depth texture [[texture(4)]],
    constant shader_camera_blur& record [[buffer(0)]],
    const uint2 id [[thread_position_in_grid]]) {
    const Depth_field<Depth> depth{texture, record.depth};
    const float3 center = velocity.read(id).xyz;
    const float2 at = viewport::sample_position(id);
    const float4 original = source.sample(image_nearest, at);
    const auto blurred = [&] {
        const float center_depth = depth(at);
        const int2 tile = int2(id / record.tile);
        const auto strongest_of = [&](const auto& self, const float2 held, const uint step) -> float2 {
            const float4 candidate = clamped(maximum, tile + int2(int(step % 3U) - 1, int(step / 3U) - 1));
            const bool visible = candidate.w > 0.0F && (candidate.z - center_depth) * record.depth.direction <= record.depth.discontinuity;
            const float2 selected = visible && metal::length_squared(candidate.xy) > metal::length_squared(held) ? candidate.xy : held;
            return step < 8U ? self(self, selected, step + 1U) : selected;
        };
        const float2 strongest = strongest_of(strongest_of, center.xy, 0U);
        const float divergence = metal::saturate(metal::length(strongest - center.xy) / metal::max(metal::length(strongest), FLT_MIN));
        const float2 streak = metal::mix(strongest, center.xy, divergence * metal::smoothstep(0.25F, 1.5F, metal::length(center.xy)));
        const uint count = metal::min(record.taps, 1U + uint(metal::ceil(metal::length(streak))));
        const float jitter = ign_dither(float2(id));
        const auto tap = [&](const float2 p, const float t) {
            const float3 sampled = clamped(velocity, int2(metal::floor(p))).xyz;
            const float separation = (depth(p) - center_depth) * record.depth.direction;
            const float occlusion = 1.0F - metal::smoothstep(0.25F * record.depth.discontinuity, record.depth.discontinuity, metal::max(separation, 0.0F));
            const float supported = 1.0F - metal::smoothstep(0.5F, 1.5F, metal::length(p - at) - metal::length(sampled.xy) * 0.5F);
            const float coverage = separation < 0.0F ? supported : metal::max(supported, 1.0F - divergence);
            return sampled.z * occlusion * coverage * (1.0F - metal::abs(2.0F * t - 1.0F) * 0.5F);
        };
        const auto accumulated = [&](const auto& self, const float4 color, const float total, const uint step) -> float4 {
            const float t = (float(step) + jitter) / float(count);
            const float2 p = at + (t - 0.5F) * streak;
            const float weight = viewport::inside(p, texture_extent(output)) ? tap(p, t) : 0.0F;
            const float4 gathered = weight > 0.0F ? color + source.sample(image_linear, p) * weight : color;
            return step + 1U < count ? self(self, gathered, total + weight, step + 1U) : gathered / (total + weight);
        };
        return accumulated(accumulated, original, 1.0F, 0U);
    };
    output.write(center.z > 0.0F && record.taps > 1U ? blurred() : original, id);
}

template [[host_name("camera_motion_blur")]] [[kernel]] decltype(camera_motion_blur<metal::texture2d<float>>) camera_motion_blur<metal::texture2d<float>>;
template [[host_name("native_camera_motion_blur")]] [[kernel]] decltype(camera_motion_blur<metal::depth2d<float>>) camera_motion_blur<metal::depth2d<float>>;
