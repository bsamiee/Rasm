#include "graphics/effects/viewport_operations.h"
#include "graphics/shading/medium.h"
#include "graphics/shading/optics.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

constant bool history_resting [[function_constant(0)]];
constant bool has_history [[function_constant(1)]];

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [OCCLUSION]

static inline auto depth_crease(const metal::texture2d<float, metal::access::read> positions, const shader_view_camera view, const uint2 p, const float depth, const int radius) -> float {
    const auto difference = [&](const int2 offset) {
        const float d = viewport::positive_depth(view, clamped(positions, int2(p) + radius * offset));
        return metal::isfinite(d) ? metal::max(depth - metal::fast::log2(d), 0.0F) : 0.0F;
    };
    const float4 axial(difference(int2(-1, 0)), difference(int2(1, 0)), difference(int2(0, -1)), difference(int2(0, 1)));
    const float4 diagonal(difference(int2(-1, -1)), difference(int2(-1, 1)), difference(int2(1, -1)), difference(int2(1, 1)));
    return metal::dot(axial + diagonal, 0.125F);
}

// --- [REFLECTION]

static inline auto trace_reflection(const metal::texture2d<float, metal::access::read> pyramid, const shader_view_camera view, const shading::Ray_segment ray, const uint2 source, const float4 trace)
    -> float4 {
    const uint2 size = texture_extent(pyramid);
    const uint max_mip = pyramid.get_num_mip_levels() - 1U;
    const float4 clip_start = view.projection * float4(ray.origin, 1.0F);
    const float4 clip_travel = view.projection * float4(ray.direction, 0.0F);
    const float2 depths(viewport::view_depth(view, ray.origin), metal::dot(ray.direction, view.forward));
    const float2 direction = (clip_travel.xy * clip_start.w - clip_start.xy * clip_travel.w) * float2(1.0F, -1.0F);
    const float2 toward = metal::select(float2(-INFINITY), float2(INFINITY), direction >= 0.0F);
    const float4 result = fold(
        0U,
        uint(trace.z) * 2U,
        1U,
        float4(0.0F),
        [&](const uint, const float4 held) {
            const float distance = held.x;
            const uint mip = uint(held.y);
            const float4 clip = clip_start + distance * clip_travel;
            const float4 projected = shading::on_screen(clip, size);
            const float2 pixel = metal::select(projected.xy, metal::nextafter(projected.xy, toward), direction != 0.0F);
            const bool active = distance < trace.x && clip.w > 0.0F && clip.z >= 0.0F && clip.z <= clip.w && shading::inside_extent(pixel, size);
            const uint2 level_extent = metal::max(uint2(1U), size >> mip);
            const uint2 cell = metal::min((active ? uint2(pixel) : uint2(0U)) >> mip, level_extent - 1U);
            const float nearest = active ? pyramid.read(cell, mip).r : INFINITY;
            const auto cell_exit = [&] {
                const uint2 last = metal::select((cell + 1U) << mip, size, cell + 1U == level_extent);
                const float2 wall = shading::clip_to_ndc(float2(metal::select(cell << mip, last, direction > 0.0F)), float2(size));
                const float2 delta = safe_div(wall * clip.w - clip.xy, clip_travel.xy - wall * clip_travel.w, float2(INFINITY));
                const float2 forward = metal::select(float2(INFINITY), delta, direction != 0.0F && delta >= 0.0F);
                const float near_exit = clip_travel.z < 0.0F ? -clip.z / clip_travel.z : INFINITY;
                const float far_exit = clip_travel.z > clip_travel.w ? (clip.w - clip.z) / (clip_travel.z - clip_travel.w) : INFINITY;
                return metal::min(trace.x, distance + metal::min(metal::min(forward.x, forward.y), metal::min(near_exit, far_exit)));
            };
            const float exit = active ? cell_exit() : distance;
            const float2 path = metal::fma(float2(depths.y), float2(distance, exit), float2(depths.x));
            const bool behind = active && metal::isfinite(nearest) && metal::max(path.x, path.y) >= nearest;
            const bool hit = behind && mip == 0U && metal::any(cell != source) && metal::min(path.x, path.y) <= nearest + trace.y;
            const auto intersection = [&] {
                const float edge = metal::clamp(path.x, nearest, nearest + trace.y);
                const float travel = metal::clamp(distance + safe_div(edge - path.x, depths.y), distance, exit);
                const float2 at = shading::on_screen(clip_start + travel * clip_travel, size).xy;
                return float4(at, travel, 1.0F);
            };
            const bool refine = behind && mip > 0U;
            const uint next_mip = refine ? mip - 1U : metal::min(mip + 1U, max_mip);
            const float next_distance = refine ? distance : metal::nextafter(exit, INFINITY);
            return hit ? intersection() : active ? float4(next_distance, float(next_mip), 0.0F, 0.0F) : float4(0.0F, 0.0F, 0.0F, -1.0F);
        },
        [](const float4 held) { return held.w == 0.0F; });
    return result.w > 0.0F ? result : float4(0.0F);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void viewport_ambient_occlusion(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const constant shader_occlusion& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const shader_view_camera view = settings.camera;
    const uint2 size = texture_extent(positions);
    const auto unproject = [&](const float2 pixel, const float depth) { return viewport::unproject(view, size, float3(pixel, depth)); };
    const auto project = [&](const float3 world) { return viewport::project(view, size, world).xy; };
    output.write(float4(shading::ambient_occlusion(positions, normals, p, settings.style, uint(settings.sampling.y), as_type<uint>(settings.sampling.x), unproject, project)), p);
}

[[kernel]] void viewport_occlusion_filter(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> occlusion [[texture(1)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(2)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(3)]],
    const constant float4& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    output.write(float4(shading::filtered_occlusion(occlusion, positions, normals, p, settings)), p);
}

[[kernel]] void viewport_cavity_shade(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const metal::texture2d<float, metal::access::read> color [[texture(3)]],
    const constant shader_view_style& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const shader_view_camera view = settings.camera;
    const float4 style = settings.style;
    const float4 center = positions.read(p);
    const float4 base = color.read(p);
    const auto shade = [&]() {
        const int radius = int(style.z);
        const float depth = viewport::view_depth(view, center.xyz);
        const float3 normal = shading::unit(normals.read(p).xyz);
        const auto feature = [&](const int2 axis) {
            const auto sample = [&](const int2 direction) {
                const int2 at = int2(p) + radius * direction;
                const float4 point = clamped(positions, at);
                const float difference = depth - viewport::positive_depth(view, point);
                const float gap = difference > 0.0F && difference < style.w ? difference / style.w : 0.0F;
                const bool adjacent = point.w > 0.0F && metal::abs(difference) < style.w;
                const float response = adjacent ? metal::dot(shading::unit(clamped(normals, at).xyz) - normal, shading::unit(point.xyz - center.xyz)) : 0.0F;
                return float2(response, gap);
            };
            return sample(axis) + sample(-axis);
        };
        const float2 measured = feature(int2(1, 0)) + feature(int2(0, 1));
        const float ridge = metal::saturate(0.5F * metal::max(measured.x, 0.0F) * style.x);
        const float valley = metal::saturate((0.5F * metal::max(-measured.x, 0.0F) + 0.25F * measured.y) * style.y);
        return float4(metal::mix(base.rgb * (1.0F - valley), float3(base.a), ridge), base.a);
    };
    output.write(center.w > 0.0F ? shade() : base, p);
}

[[kernel]] void viewport_eye_dome_shade(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> color [[texture(2)]],
    const constant shader_view_style& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const shader_view_camera view = settings.camera;
    const float4 base = color.read(p);
    const float center = viewport::positive_depth(view, positions.read(p));
    const float4 style = settings.style;
    const auto shade = [&]() {
        const float depth = metal::fast::log2(center);
        const float foreground = style.w < 1.0F || style.y == style.z ? depth_crease(positions, view, p, depth, int(style.y)) : 0.0F;
        const float surround = style.w > 0.0F && style.y != style.z ? depth_crease(positions, view, p, depth, int(style.z)) : foreground;
        const float gain = metal::fast::exp2(-style.x * metal::mix(foreground, surround, style.w));
        return float4(gain * base.rgb, base.a);
    };
    output.write(style.x > 0.0F && metal::isfinite(center) ? shade() : base, p);
}

[[kernel]] void viewport_contact_shadow(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const constant shader_contact_shadow& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const shader_view_camera view = settings.camera;
    const float4 center = positions.read(p);
    const float3 light = settings.light.xyz;
    const float3 normal = shading::unit(normals.read(p).xyz);
    const float4 style = settings.style;
    const uint2 size = texture_extent(positions);
    const auto depth = [&](const float3 point) { return viewport::view_depth(view, point); };
    const auto project = [&](const float3 point) {
        const float4 projected = viewport::project(view, size, point);
        const bool origin = metal::all(metal::floor(projected.xy) == float2(p));
        return float4(projected.xy, depth(point), origin ? 0.0F : projected.w);
    };
    const float3 start = center.xyz + normal * settings.light.w;
    const float jitter = shading::random_pixel(p, settings.seed).x;
    const auto shadow = [&]() { return shading::contact_occlusion(positions, start, light * style.x, style.y, style.z, uint(style.w), jitter, project, depth); };
    output.write(float4(center.w > 0.0F && metal::dot(normal, light) > 0.0F ? shadow() : 0.0F), p);
}

[[kernel]] void viewport_occluded_ghost(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> scene [[texture(1)]],
    const metal::texture2d<float, metal::access::read> selected [[texture(2)]],
    const constant shader_occluded_ghost& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const shader_view_camera view = settings.camera;
    const float4 part = selected.read(p);
    const float depth = viewport::positive_depth(view, scene.read(p));
    const float part_depth = viewport::positive_depth(view, part);
    const float relative = (part_depth - depth) / metal::max(depth, 1e-5F);
    const float4 style = settings.style;
    const auto marked = [&]() {
        const float2 point = shading::sample_position(p) / style.y;
        const float dotted = metal::saturate(0.5F + (style.z - metal::fast::length(point - metal::round(point))) * style.y);
        const auto edge = [&](const int2 axis) { return clamped(selected, int2(p) + axis * int(style.w)).w; };
        return part.w * metal::max(dotted, 1.0F - metal::min(metal::min(edge(int2(1, 0)), edge(int2(-1, 0))), metal::min(edge(int2(0, 1)), edge(int2(0, -1)))));
    };
    const float coverage = metal::isfinite(depth) && metal::isfinite(part_depth) && relative > style.x ? marked() : 0.0F;
    output.write(shading::with_coverage(settings.tint, coverage), p);
}

[[kernel]] void viewport_history_resolve(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> current [[texture(1)]],
    const metal::texture2d<float, metal::access::read> world [[texture(2)]],
    const metal::texture2d<float, metal::access::read> previous [[texture(3), function_constant(has_history)]],
    const metal::texture2d<float, metal::access::read> previous_world [[texture(4), function_constant(has_history)]],
    const constant shader_view_history& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const float4 present = current.read(p);
    const uint2 size = texture_extent(current);
    const auto restore = [&]() {
        const float4 position = world.read(p);
        const float4 clip = settings.previous * float4(position.xyz, 1.0F);
        const float2 prior = history_resting ? shading::sample_position(p) : shading::ndc_to_pixel(clip.xy / clip.w, float2(size));
        const auto history = [&]() {
            const float limit = settings.settings.x;
            const auto matches = [&](const int2 at) {
                const float4 stored_position = clamped(previous_world, at);
                return stored_position.w > 0.0F && metal::distance_squared(position.xyz, stored_position.xyz) < limit * limit;
            };
            const auto sample_history = [&] {
                const float2 sample = prior - 0.5F;
                const float2 base = metal::floor(sample);
                const int2 first = int2(base);
                const float2 weight = sample - base;
                const int2 right = first + int2(1, 0);
                const int2 bottom = first + int2(0, 1);
                const int2 corner = first + int2(1);
                const bool4 compatible(matches(first), matches(right), matches(bottom), matches(corner));
                const float4 weights =
                    metal::select(float4(0.0F), float4((1.0F - weight.x) * (1.0F - weight.y), weight.x * (1.0F - weight.y), (1.0F - weight.x) * weight.y, weight.x * weight.y), compatible);
                const float total = metal::dot(weights, 1.0F);
                const auto read = [&](const int2 at, const float w) { return w > 0.0F ? w * clamped(previous, at) : float4(0.0F); };
                return total > 0.0F ? (read(first, weights.x) + read(right, weights.y) + read(bottom, weights.z) + read(corner, weights.w)) / total : present;
            };
            const bool valid_sample = !history_resting || matches(int2(p));
            const auto blend = [&]() {
                const float4 historic = history_resting ? previous.read(p) : sample_history();
                const auto bounded = [&]() {
                    const auto tap = [&](const int index) { return clamped(current, int2(p) + int2(index % 3 - 1, index / 3 - 1)); };
                    const metal::array<float4, 9> neighborhood{tap(0), tap(1), tap(2), tap(3), present, tap(5), tap(6), tap(7), tap(8)};
                    const auto bound = [&](const auto reduce) {
                        return reduce(reduce(reduce(neighborhood[0], neighborhood[1]), reduce(neighborhood[2], neighborhood[3])),
                            reduce(reduce(neighborhood[4], neighborhood[5]), reduce(neighborhood[6], reduce(neighborhood[7], neighborhood[8]))));
                    };
                    const float4 lo = bound([](const float4 a, const float4 b) { return metal::min(a, b); });
                    const float4 hi = bound([](const float4 a, const float4 b) { return metal::max(a, b); });
                    return metal::clamp(historic, lo, hi);
                };
                return metal::mix(history_resting ? historic : bounded(), present, settings.settings.y);
            };
            return valid_sample ? blend() : present;
        };
        return position.w > 0.0F && (history_resting || (clip.w > 0.0F && clip.z >= 0.0F && clip.z <= clip.w)) && shading::inside_extent(prior, size) ? history() : present;
    };
    output.write(has_history ? restore() : present, p);
}

[[kernel]] void viewport_depth_base(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const constant shader_view_camera& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    output.write(float4(viewport::positive_depth(settings, positions.read(p))), p);
}

[[kernel]] void viewport_depth_reduction(
    const metal::texture2d<float, metal::access::write> output [[texture(0)]], const metal::texture2d<float, metal::access::read> previous [[texture(1)]], const uint2 p [[thread_position_in_grid]]) {
    const uint2 source_size = texture_extent(previous);
    const uint2 target_size = texture_extent(output);
    const uint2 first = p * source_size / target_size;
    const uint2 last = (p + 1U) * source_size / target_size - 1U;
    const auto quad = [&] {
        constexpr metal::sampler edge(metal::coord::pixel, metal::address::clamp_to_edge);
        const auto [upper_left, upper_right] = previous.block_read<2, 1>(edge, int2(first));
        const auto [lower_left, lower_right] = previous.block_read<2, 1>(edge, int2(first), int2(0, 1));
        return metal::min(metal::min(upper_left.r, upper_right.r), metal::min(lower_left.r, lower_right.r));
    };
    const auto tail = [&] {
        const auto tap = [&](const uint x, const uint y) { return previous.read(metal::min(first + uint2(x, y), last)).r; };
        const auto row = [&](const uint y) { return metal::min3(tap(0U, y), tap(1U, y), tap(2U, y)); };
        return metal::min3(row(0U), row(1U), row(2U));
    };
    output.write(float4(metal::all(source_size == 2U * target_size) ? quad() : tail()), p);
}

[[kernel]] void viewport_ground_reflection(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const metal::texture2d<float, metal::access::read> depth_pyramid [[texture(3)]],
    const metal::texture2d<float, metal::access::sample> color_pyramid [[texture(4)]],
    const constant shader_ground_reflection& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    constexpr metal::sampler blurred(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear, metal::mip_filter::linear);
    const shader_view_camera view = settings.camera;
    const shader_view_plane ground = settings.plane;
    const float4 surface = positions.read(p);
    const float4 trace = settings.trace;
    const float4 appearance = settings.appearance;
    const uint2 size = texture_extent(positions);
    const float3 orientation = metal::cross(ground.across, ground.up);
    const float3 normal = shading::unit(normals.read(p).xyz);
    const bool floor = surface.w > 0.0F && metal::abs(metal::dot(surface.xyz - ground.origin, orientation)) < appearance.x && metal::length_squared(normal) > 0.5F
                       && metal::abs(metal::dot(normal, orientation)) >= settings.normal_alignment;
    const float4 environment = premultiply(settings.environment);
    const auto reflected = [&]() {
        const float3 incident = viewport::view_ray(view, size, shading::sample_position(p)).direction;
        const shading::Ray_segment ray = {shading::lifted(surface.xyz, normal, appearance.y), metal::reflect(incident, normal)};
        const float4 hit = trace_reflection(depth_pyramid, view, ray, p, trace);
        const auto shade = [&]() {
            const float2 uv = hit.xy / float2(size);
            const float margin = metal::min(metal::min(uv.x, uv.y), 1.0F - metal::max(uv.x, uv.y));
            const float edge = appearance.w > 0.0F ? metal::smoothstep(0.0F, appearance.w, margin) : 1.0F;
            const float mip = metal::fast::log2(1.0F + appearance.z * hit.z / trace.y);
            const float4 color = color_pyramid.sample(blurred, uv, metal::level(mip));
            const float fade = settings.distance_fade_start < 1.0F ? 1.0F - metal::smoothstep(settings.distance_fade_start, 1.0F, hit.z / trace.x) : 1.0F;
            return metal::mix(environment, color, edge * fade);
        };
        const float4 reflection = hit.w > 0.0F ? shade() : environment;
        const float facing = metal::saturate(-metal::dot(incident, normal));
        const float fresnel = fresnel_schlick(facing, trace.w);
        return reflection * (fresnel * surface.w);
    };
    output.write(floor ? reflected() : float4(0.0F), p);
}
