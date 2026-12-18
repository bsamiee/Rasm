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
    return (difference(int2(-1, 0)) + difference(int2(1, 0)) + difference(int2(0, -1)) + difference(int2(0, 1)) + difference(int2(-1, -1)) + difference(int2(-1, 1)) + difference(int2(1, -1))
               + difference(int2(1, 1)))
           * 0.125F;
}

// --- [REFLECTION]

static inline auto trace_reflection(const metal::texture2d<float, metal::access::read> pyramid, const shader_view_camera view, const shading::Ray_segment ray, const float4 trace) -> float4 {
    const uint2 size = texture_extent(pyramid);
    const uint max_mip = metal::min(pyramid.get_num_mip_levels() - 1U, 5U);
    const float4 clip_start = view.projection * float4(ray.origin, 1.0F);
    const float4 clip_travel = view.projection * float4(ray.direction, 0.0F);
    const float2 depths(viewport::view_depth(view, ray.origin), metal::dot(ray.direction, view.forward));
    const float min_step = trace.x / trace.z;
    const auto march = [&](const auto& self, const float2 range, const uint mip, const uint remaining) -> float4 {
        const float4 projected = shading::on_screen(clip_start + clip_travel * range.y, size);
        const bool active = remaining > 0U && range.y < trace.x && projected.w > 0.0F && projected.z >= 0.0F && projected.z <= 1.0F && shading::inside_extent(projected.xy, size);
        const auto nearest_depth = [&]() {
            const uint2 cell = uint2(projected.xy) >> mip;
            const uint2 level_extent = metal::max(uint2(1U), size >> mip);
            return pyramid.read(metal::min(cell, level_extent - 1U), mip).r;
        };
        const float nearest = active ? nearest_depth() : INFINITY;
        const float separation = depths.x + depths.y * range.y - nearest;
        const bool behind = metal::isfinite(nearest) && separation >= 0.0F;
        const bool hit = behind && mip == 0U && separation < trace.y;
        const float step_size = min_step * float(1U << mip);
        const bool refine = behind && mip > 0U;
        const uint next_mip = refine ? mip - 1U : metal::min(mip + 1U, max_mip);
        const float next_end = range.y + min_step * float(1U << next_mip);
        const float refined = metal::max(range.x + min_step, range.y - 0.5F * step_size);
        const float2 next_range = refine ? float2(range.x, refined) : float2(range.y, next_end);
        return hit ? float4(projected.xy, range.y, 1.0F) : active ? self(self, next_range, next_mip, remaining - 1U) : float4(0.0F);
    };
    return march(march, float2(0.0F, min_step), 0U, uint(trace.z) * 2U);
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
        const int2 pixel = int2(p);
        const auto bend = [&](const int2 axis) {
            const float3 positive = clamped(normals, pixel + radius * axis).xyz;
            const float3 negative = clamped(normals, pixel - radius * axis).xyz;
            const float3 tangent = shading::unit(shading::surface_delta(positions, p, center.xyz, axis));
            return metal::dot(positive - negative, tangent);
        };
        const float curvature = 0.5F * (bend(int2(1, 0)) + bend(int2(0, 1)));
        const float depth = viewport::view_depth(view, center.xyz);
        const auto disparity = [&](const int2 axis) {
            const float neighbor = viewport::positive_depth(view, clamped(positions, pixel + radius * axis));
            const float difference = depth - neighbor;
            return difference > 0.0F && difference < style.w ? difference / style.w : 0.0F;
        };
        const float cavity = 0.25F * (disparity(int2(1, 0)) + disparity(int2(-1, 0)) + disparity(int2(0, 1)) + disparity(int2(0, -1)));
        const float ridge = metal::saturate(metal::max(curvature, 0.0F) * style.x);
        const float valley = metal::saturate((metal::max(-curvature, 0.0F) + cavity) * style.y);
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
        const float foreground = depth_crease(positions, view, p, depth, int(style.y));
        const float surround = depth_crease(positions, view, p, depth, int(style.z));
        const float gain = metal::fast::exp2(-style.x * metal::mix(foreground, surround, style.w));
        return float4(gain * base.rgb, base.a);
    };
    output.write(metal::isfinite(center) ? shade() : base, p);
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
            const float4 stored_position = previous_world.read(uint2(prior));
            const float limit = settings.settings.x;
            const bool valid_sample = stored_position.w > 0.0F && metal::distance_squared(position.xyz, stored_position.xyz) < limit * limit;
            const auto blend = [&]() {
                const auto filtered = [&]() {
                    const float2 sample = prior - 0.5F;
                    const float2 base = metal::floor(sample);
                    const int2 first = int2(base);
                    const float2 weights = sample - base;
                    const float4 row_a = metal::mix(clamped(previous, first), clamped(previous, first + int2(1, 0)), weights.x);
                    const float4 row_b = metal::mix(clamped(previous, first + int2(0, 1)), clamped(previous, first + int2(1, 1)), weights.x);
                    return metal::mix(row_a, row_b, weights.y);
                };
                const float4 historic = history_resting ? previous.read(p) : filtered();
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
        return position.w > 0.0F && (history_resting || clip.w > 0.0F) && shading::inside_extent(prior, size) ? history() : present;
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
    const auto tap = [&](const int x, const int y) { return previous.read(metal::min(first + uint2(uint(x), uint(y)), last)).r; };
    const float quad = metal::min(metal::min(tap(0, 0), tap(1, 0)), metal::min(tap(0, 1), tap(1, 1)));
    const auto rim = [&]() { return metal::min(metal::min3(tap(2, 0), tap(2, 1), tap(2, 2)), metal::min(tap(0, 2), tap(1, 2))); };
    output.write(float4(metal::all(source_size == 2U * target_size) ? quad : metal::min(quad, rim())), p);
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
    const bool floor = surface.w > 0.0F && metal::abs(metal::dot(surface.xyz - ground.origin, orientation)) < appearance.x && metal::abs(metal::dot(normal, orientation)) > 0.75F;
    const auto reflected = [&]() {
        const float3 incident = viewport::view_ray(view, size, shading::sample_position(p)).direction;
        const shading::Ray_segment ray = {surface.xyz + normal * appearance.y, metal::reflect(incident, normal)};
        const float4 hit = trace_reflection(depth_pyramid, view, ray, trace);
        const auto shade = [&]() {
            const float2 uv = hit.xy / float2(size);
            const float margin = metal::min(metal::min(uv.x, uv.y), 1.0F - metal::max(uv.x, uv.y));
            const float edge = metal::smoothstep(0.0F, appearance.w, margin);
            const float mip = metal::fast::log2(1.0F + appearance.z * hit.z / trace.y);
            const float4 color = color_pyramid.sample(blurred, uv, metal::level(mip));
            return metal::mix(premultiply(settings.environment), color, edge * (1.0F - metal::smoothstep(0.75F * trace.x, trace.x, hit.z)));
        };
        const float4 reflection = hit.w > 0.0F ? shade() : premultiply(settings.environment);
        const float facing = metal::saturate(-metal::dot(incident, normal));
        const float fresnel = fresnel_schlick(facing, trace.w);
        return reflection * (fresnel * surface.w);
    };
    output.write(floor ? reflected() : float4(0.0F), p);
}
