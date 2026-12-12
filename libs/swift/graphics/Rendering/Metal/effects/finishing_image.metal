#include "../materials/finish_lighting.h"
#include "../viewport/viewport.h"
#include "graphics/shading/filter.h"
#include "graphics/shading/finishing.h"
#include "graphics/shading/sampling.h"

using namespace finishing;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr sampler linear_pixel(coord::pixel, address::clamp_to_edge, filter::linear);
constexpr sampler linear_uv(coord::normalized, address::clamp_to_edge, filter::linear);
constexpr sampler nearest_pixel(coord::pixel, address::clamp_to_edge, filter::nearest);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [GEOMETRY]

template <typename Texture>
static inline auto dimensions(const Texture image) -> float2 {
    return float2(image.get_width(), image.get_height());
}

static inline auto relief_gradient(const texture2d<float, access::sample> relief, const float2 p, const bool normal) -> float2 {
    const auto height = [&](const float2 at) { return relief.sample(linear_pixel, at).r; };
    return normal ? relief.sample(linear_pixel, p).rg * 2.0F - 1.0F : 0.5F * central_difference(height, p, 1.0F);
}

static inline auto depth_sample(const texture2d<float, access::sample> depth, const float2 p) -> float { return depth.sample(nearest_pixel, p).r; }

static inline auto depth_sample(const depth2d<float, access::sample> depth, const float2 p) -> float { return depth.sample(nearest_pixel, p); }

template <typename Depth>
[[gnu::always_inline]] static inline auto relight_addition(const Depth depth,
    const viewport::Camera camera,
    const float4 options,
    const float2 pixel,
    const float3 point,
    const Surface_lighting surface,
    const constant float4* const lights,
    const uint count) -> float3 {
    const uint2 size = viewport::extent(depth);
    const auto direct = [&](const auto& self, const float3 accumulated, const uint index) -> float3 {
        const auto contribution = [&] {
            const float4 source = lights[3U * index];
            const float4 radiation = lights[3U * index + 1U];
            const float2 controls = lights[3U * index + 2U].xy;
            const float3 towards = source.w > 0.0F ? source.xyz - point : source.xyz;
            const float distance = length(towards);
            const float3 direction = towards / max(distance, FLT_MIN);
            const float square = length_squared(towards);
            const float reach = source.w > 0.0F ? powr(saturate(1.0F - square / (source.w * source.w)), 2.0F) / max(1.0F, square) : 1.0F;
            const float trail = source.w > 0.0F ? min(distance, controls.x) : controls.x;
            const auto blocked = [&](const auto step) {
                const float fraction = float(step) / 8.0F;
                const float4 projected = viewport::project(camera, size, point + direction * (trail * fraction * fraction));
                const auto behind = [&] {
                    const float sampled = depth_sample(depth, projected.xy);
                    const float signed_delta = (projected.z - sampled) * options.z;
                    return abs(sampled - options.y) > FLT_EPSILON && signed_delta > options.w && signed_delta < options.x;
                };
                return projected.w > 0.0F && projected.z > 0.0F && projected.z < 1.0F && viewport::inside(projected.xy, size) && length_squared(projected.xy - pixel) > 1.0F && behind();
            };
            const float visibility = trail > 0.0F && (blocked(1U) || blocked(2U) || blocked(3U) || blocked(4U) || blocked(5U) || blocked(6U) || blocked(7U) || blocked(8U)) ? 0.0F : 1.0F;
            const float facing = saturate(dot(surface.normal, surface.view));
            const float rim = (1.0F - facing) * (1.0F - facing);
            return reach * visibility * radiation.rgb * mix(1.0F, rim, controls.y) * lit_lobe(surface, float4(direction, radiation.w));
        };
        return index < count ? self(self, accumulated + contribution(), index + 1U) : accumulated;
    };
    return direct(direct, float3(0.0F), 0U);
}

template <typename Depth>
[[gnu::always_inline]] static inline auto relit(const metal::texture2d<float, metal::access::read> source,
    const Depth depth,
    const metal::texture2d<float, metal::access::read> normal,
    const metal::texture2d<float, metal::access::read> albedo,
    const constant float4* const words,
    const uint2 id) -> float4 {
    const auto camera = viewport::camera(words);
    const float4 depth_options = words[10];
    const float4 material = words[11];
    const float2 at = viewport::sample_position(id);
    const float4 original = source.read(id);
    const float center = depth_sample(depth, at);
    const auto illuminate = [&] {
        const auto filtered_depth = [&](const float2 p) {
            const float value = depth_sample(depth, p);
            return float2(value, abs(value - depth_options.y) > FLT_EPSILON ? abs(value - center) : INFINITY);
        };
        const float2 north = filtered_depth(at - float2(0.0F, 1.0F));
        const float2 south = filtered_depth(at + float2(0.0F, 1.0F));
        const float2 west = filtered_depth(at - float2(1.0F, 0.0F));
        const float2 east = filtered_depth(at + float2(1.0F, 0.0F));
        const float2 nearest = float2(min(west.y, east.y), min(north.y, south.y));
        const float2 farthest = float2(max(west.y, east.y), max(north.y, south.y));
        const auto shade = [&] {
            const uint2 size = viewport::extent(depth);
            const auto point_at = [&](const float2 p, const float d) { return viewport::unproject(camera, size, float3(p, d)); };
            const float3 point = point_at(at, center);
            const float3 view = -depth_options.z * viewport::view_ray(camera, size, at).direction;
            const auto derived = [&] {
                const float3 dx = west.y < east.y ? point - point_at(at - float2(1.0F, 0.0F), west.x) : point_at(at + float2(1.0F, 0.0F), east.x) - point;
                const float3 dy = north.y < south.y ? point - point_at(at - float2(0.0F, 1.0F), north.x) : point_at(at + float2(0.0F, 1.0F), south.x) - point;
                return safe_normalize(cross(dy, dx));
            };
            const float3 axis = material.y > 0.0F ? safe_normalize(normal.read(id).xyz) : derived();
            const float3 facing = dot(axis, view) < 0.0F ? -axis : axis;
            const float3 estimated = unpremultiply(original).rgb / max(words[12].x, FLT_MIN);
            const float3 base = clamp(material.z > 0.0F ? unpremultiply(albedo.read(id)).rgb : estimated, 0.0F, 1.0F);
            const Surface_lighting surface{facing, viewport::across(facing), base, view, material.x, 0.0F, 0.0F, 0.0F, 1.0F, 0.0F, 0.0F, 1.0F, 1.0F, 0.0F};
            const float3 lighting = relight_addition(depth, camera, depth_options, at, point, surface, words + 13, uint(material.w));
            const float jump = max(farthest.x, farthest.y);
            const float edge = 1.0F - smoothstep(0.5F * depth_options.x, depth_options.x, jump);
            return float4(original.rgb + edge * lighting * original.a, original.a);
        };
        return all(nearest < depth_options.x) ? shade() : original;
    };
    return original.a > 0.0F && abs(center - depth_options.y) > FLT_EPSILON ? illuminate() : original;
}

template <typename Depth>
[[gnu::always_inline]] static inline auto camera_velocity(const Depth depth, const constant float4* const words, const uint2 id) -> float4 {
    const auto current = viewport::camera(words);
    const float4 settings = words[10];
    const uint2 size = viewport::extent(depth);
    const float2 at = viewport::sample_position(id);
    const float center = depth_sample(depth, at);
    const float4 previous = viewport::load_matrix(words + 11) * float4(viewport::unproject(current, size, float3(at, center)), 1.0F);
    const auto motion = [&] {
        const float2 offset = settings.x * (viewport::ndc_to_pixel(previous.xy / previous.w, float2(size)) - at);
        return offset * min(1.0F, settings.y / max(length(offset), FLT_MIN));
    };
    const bool valid = previous.w > 0.0F && abs(center - settings.z) > FLT_EPSILON && all(isfinite(previous));
    return float4(valid ? motion() : float2(0.0F), center, float(valid));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

// --- [INLINE_EQUIVALENTS]

[[kernel]] void finishing_encode_gain(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> standard [[texture(1)]],
    metal::texture2d<float, metal::access::read> alternate [[texture(2)]],
    const constant float4* const settings [[buffer(0)]],
    const uint2 id [[thread_position_in_grid]]) {
    output.write(gain_encoded(standard.read(id), alternate.read(id), gain_map(settings), settings[5].y > 0.0F), id);
}

[[kernel]] void finishing_apply_gain(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> standard [[texture(1)]],
    texture2d<float, access::sample> gain [[texture(2)]],
    const constant float4* const settings [[buffer(0)]],
    const uint2 id [[thread_position_in_grid]]) {
    const float weight = settings[5].x;
    const float4 base = standard.read(id);
    const float3 gain_value = gain.sample(linear_uv, viewport::sample_position(id) / dimensions(output)).rgb;
    const float3 sample = settings[5].y > 0.0F ? float3(gain_value.r) : gain_value;
    output.write(weight > 0.0F ? gain_applied(base, sample, gain_map(settings), weight) : base, id);
}

[[kernel]] void finishing_leak_image(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    const constant float4* const settings [[buffer(0)]],
    const uint2 id [[thread_position_in_grid]]) {
    const float2 size = dimensions(output);
    output.write(leaked(source.read(id), viewport::sample_position(id) / size, size.x / size.y, settings[0], settings[1], as_type<uint>(settings[2].x)), id);
}

[[kernel]] void finishing_deband_image(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    texture2d<float, access::sample> source [[texture(1)]],
    const constant float4& settings [[buffer(0)]],
    const uint2 id [[thread_position_in_grid]]) {
    const auto tap = [&](const float2 at) { return source.sample(linear_pixel, at); };
    output.write(debanded(tap, viewport::sample_position(id), {settings.x, settings.y, settings.z, 1.0F}), id);
}

[[kernel]] void finishing_edge_antialias_image(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    texture2d<float, access::sample> source [[texture(1)]],
    texture2d<float, access::sample> mask [[texture(2)]],
    const constant float4& settings [[buffer(0)]],
    const uint2 id [[thread_position_in_grid]]) {
    const auto tap = [&](const float2 at) { return source.sample(nearest_pixel, at); };
    const auto excluded = [&](const float2 at) { return settings.z > 0.0F ? mask.sample(nearest_pixel, at).r : 0.0F; };
    output.write(edge_antialiased(tap, excluded, viewport::sample_position(id), 1.0F, {settings.x, uint(settings.y), settings.w > 0.0F}), id);
}

[[kernel]] void finishing_engrave_image(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    texture2d<float, access::sample> relief [[texture(2)]],
    const constant float4* const settings [[buffer(0)]],
    const uint2 id [[thread_position_in_grid]]) {
    const Engraving style = engraving(settings[0], settings[1], settings[2]);
    const float2 at = viewport::sample_position(id);
    const float2 shape = settings[3].x > 0.0F ? relief_gradient(relief, at, settings[3].x > 1.0F) : float2(0.0F);
    output.write(engraved(source.read(id), at, shape, 1.0F, style), id);
}

// --- [DEPTH_RELIGHT]

[[kernel]] void finishing_depth_relight(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    texture2d<float, access::sample> depth [[texture(2)]],
    metal::texture2d<float, metal::access::read> normal [[texture(3)]],
    metal::texture2d<float, metal::access::read> albedo [[texture(4)]],
    const constant float4* const words [[buffer(0)]],
    const uint2 id [[thread_position_in_grid]]) {
    output.write(relit(source, depth, normal, albedo, words, id), id);
}

[[kernel]] void finishing_depth_relight_native(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    depth2d<float, access::sample> depth [[texture(2)]],
    metal::texture2d<float, metal::access::read> normal [[texture(3)]],
    metal::texture2d<float, metal::access::read> albedo [[texture(4)]],
    const constant float4* const words [[buffer(0)]],
    const uint2 id [[thread_position_in_grid]]) {
    output.write(relit(source, depth, normal, albedo, words, id), id);
}

// --- [CAMERA_MOTION_BLUR]

[[kernel]] void finishing_camera_velocity(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    texture2d<float, access::sample> depth [[texture(1)]],
    const constant float4* const words [[buffer(0)]],
    const uint2 id [[thread_position_in_grid]]) {
    output.write(camera_velocity(depth, words, id), id);
}

[[kernel]] void finishing_camera_velocity_native(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    depth2d<float, access::sample> depth [[texture(1)]],
    const constant float4* const words [[buffer(0)]],
    const uint2 id [[thread_position_in_grid]]) {
    output.write(camera_velocity(depth, words, id), id);
}

[[kernel]] void finishing_camera_motion_max(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> motion [[texture(1)]], const uint2 id [[thread_position_in_grid]]) {
    const uint2 extent = viewport::extent(motion);
    const uint2 start = id * 8U;
    const auto best = [&](const auto& self, const float4 held, const uint step) -> float4 {
        const uint2 at = start + uint2(step % 8U, step / 8U);
        const float4 candidate = all(at < extent) ? motion.read(at) : float4(0.0F);
        const float4 selected = length_squared(candidate.xy) > length_squared(held.xy) ? candidate : held;
        return step < 63U ? self(self, selected, step + 1U) : selected;
    };
    output.write(best(best, float4(0.0F), 0U), id);
}

[[kernel]] void finishing_camera_motion_blur(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    texture2d<float, access::sample> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> motion [[texture(2)]],
    metal::texture2d<float, metal::access::read> maximum [[texture(3)]],
    const constant float4& settings [[buffer(0)]],
    const uint2 id [[thread_position_in_grid]]) {
    const auto center = motion.read(id);
    const float2 at = viewport::sample_position(id);
    const float4 original = source.sample(nearest_pixel, at);
    const auto blurred = [&] {
        const int2 tile = int2(id / 8U);
        const auto collect = [&](const auto& self, const float2 held, const uint step) -> float2 {
            const float4 candidate = clamped(maximum, tile + int2(int(step % 3U) - 1, int(step / 3U) - 1));
            const float depth_delta = (candidate.z - center.z) * settings.z;
            const bool visible = candidate.w > 0.0F && depth_delta <= settings.y;
            const float2 selected = visible && length_squared(candidate.xy) > length_squared(held) ? candidate.xy : held;
            return step < 8U ? self(self, selected, step + 1U) : selected;
        };
        const float2 strongest = collect(collect, center.xy, 0U);
        const float center_speed = length(center.xy);
        const float divergence = saturate(length(strongest - center.xy) / max(length(strongest), FLT_MIN));
        const float2 streak = mix(strongest, center.xy, divergence * smoothstep(0.25F, 1.5F, center_speed));
        const uint count = min(uint(settings.x), 1U + uint(ceil(length(streak))));
        const auto accumulated = [&](const auto& self, const float4 color, const float total, const uint step) -> float4 {
            const float t = (float(step) + ign_dither(float2(id))) / float(count);
            const float2 p = at + (t - 0.5F) * streak;
            const auto tap = [&] {
                const float4 sampled = clamped(motion, int2(floor(p)));
                const float separation = (sampled.z - center.z) * settings.z;
                const float occlusion = 1.0F - smoothstep(0.25F * settings.y, settings.y, max(separation, 0.0F));
                const float supported = 1.0F - smoothstep(0.5F, 1.5F, length(p - at) - length(sampled.xy) * 0.5F);
                const float coverage = separation < 0.0F ? supported : max(supported, 1.0F - divergence);
                return float(sampled.w > 0.0F) * occlusion * coverage * (1.0F - abs(2.0F * t - 1.0F) * 0.5F);
            };
            const float weight = viewport::inside(p, viewport::extent(output)) ? tap() : 0.0F;
            return step + 1U < count ? self(self, color + source.sample(linear_pixel, p) * weight, total + weight, step + 1U) : (color + source.sample(linear_pixel, p) * weight) / (total + weight);
        };
        return accumulated(accumulated, original, 1.0F, 0U);
    };
    output.write(center.w > 0.0F && settings.x > 1.0F ? blurred() : original, id);
}
