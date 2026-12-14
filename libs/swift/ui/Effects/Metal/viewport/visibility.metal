#include "graphics/shading/filter.h"
#include "graphics/shading/optics.h"
#include "graphics/shading/sampling.h"
#include "viewport/viewport.h"

using namespace viewport;

// --- [CONSTANTS] -----------------------------------------------------------------------

constant bool history_resting [[function_constant(0)]];
constant bool has_history [[function_constant(1)]];

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [OCCLUSION]

static inline auto sectors(const float2 endpoints) -> uint {
    const float2 angles = endpoints / M_PI_F + 0.5F;
    const int2 bins = int2(floor(32.0F * saturate(angles)));
    const int lower = clamp(min(bins.x, bins.y), 0, 31);
    const int upper = clamp(max(bins.x, bins.y), 0, 31);
    return max(angles.x, angles.y) > 0.0F && min(angles.x, angles.y) < 1.0F ? (~0U << uint(lower)) & (~0U >> uint(31 - upper)) : 0U;
}

static inline auto occluded_slice(const texture2d<float, access::read> positions,
    const Camera view,
    const float2 pixel,
    const float3 center,
    const float3 normal,
    const float3 middle,
    const float3 facing,
    const float2 screen_axis,
    const float4 style,
    const float jitter,
    const uint steps) -> float {
    const uint2 size = texture_extent(positions);
    const float3 unprojected_axis = unproject(view, size, float3(pixel + screen_axis, 0.5F)) - middle;
    const float3 slice_axis = unit(unprojected_axis - dot(unprojected_axis, facing) * facing);
    const float radius_pixels = max(1.0F, fast::length(project(view, size, center + slice_axis * style.x).xy - pixel));
    const float normal_angle = precise::atan2(dot(normal, slice_axis), dot(normal, facing));
    const uint hemisphere = abs(normal_angle) < M_PI_F ? sectors(float2(normal_angle - M_PI_2_F, normal_angle + M_PI_2_F)) : 0U;
    const float stride = radius_pixels / float(steps);
    const float radius_squared = style.x * style.x;
    const auto march = [&](const auto& self, const uint index, const uint mask) -> uint {
        const auto sample = [&](const float side) __attribute__((always_inline)) {
            const float distance = max(1.0F + float(index), stride * (float(index) + jitter + 0.5F));
            const float2 point = pixel + screen_axis * side * distance;
            const auto blocked = [&]() __attribute__((always_inline)) {
                const float4 hit = positions.read(uint2(point));
                const float3 delta = hit.xyz - center;
                const float distance_squared = length_squared(delta);
                const float x = dot(delta, slice_axis);
                const float z = dot(delta, facing);
                const auto visibility = [&]() __attribute__((always_inline)) {
                    const float thickness = style.y * (1.0F + fast::sqrt(distance_squared) / style.x);
                    return dot(delta, normal) > thickness * 0.05F ? sectors(fast::atan2(float2(x), float2(z, z - thickness))) : 0U;
                };
                return hit.w > 0.0F && distance_squared < radius_squared ? visibility() : 0U;
            };
            return inside(point, size) ? blocked() : 0U;
        };
        return index < steps ? self(self, index + 1U, mask | sample(-1.0F) | sample(1.0F)) : mask;
    };
    const uint blocked = march(march, 0U, 0U);
    return float(popcount(blocked & hemisphere)) / float(max(1U, popcount(hemisphere)));
}

static inline auto depth_crease(const texture2d<float, access::read> positions, const Camera view, const uint2 p, const float depth, const int radius) -> float {
    const auto difference = [&](const int2 offset) {
        const float d = positive_depth(view, clamped(positions, int2(p) + radius * offset));
        return isfinite(d) ? max(depth - fast::log2(d), 0.0F) : 0.0F;
    };
    return (difference(int2(-1, 0)) + difference(int2(1, 0)) + difference(int2(0, -1)) + difference(int2(0, 1)) + difference(int2(-1, -1)) + difference(int2(-1, 1)) + difference(int2(1, -1))
               + difference(int2(1, 1)))
           * 0.125F;
}

// --- [REFLECTION]

static inline auto trace_reflection(const texture2d<float, access::read> pyramid, const Camera view, const Ray ray, const float4 trace) -> float4 {
    const uint2 size = texture_extent(pyramid);
    const uint max_mip = min(pyramid.get_num_mip_levels() - 1U, 5U);
    const float4 clip_start = view.projection * float4(ray.origin, 1.0F);
    const float4 clip_travel = view.projection * float4(ray.direction, 0.0F);
    const float2 depths(view_depth(view, ray.origin), dot(ray.direction, view.forward));
    const float min_step = trace.x / trace.z;
    const auto march = [&](const auto& self, const float2 range, const uint mip, const uint remaining) -> float4 {
        const float4 projected = on_screen(clip_start + clip_travel * range.y, size);
        const bool active = remaining > 0U && range.y < trace.x && projected.w > 0.0F && projected.z >= 0.0F && projected.z <= 1.0F && inside(projected.xy, size);
        const auto nearest_depth = [&]() {
            const uint2 cell = uint2(projected.xy) >> mip;
            const uint2 level_extent = max(uint2(1U), size >> mip);
            return pyramid.read(min(cell, level_extent - 1U), mip).r;
        };
        const float nearest = active ? nearest_depth() : INFINITY;
        const float separation = depths.x + depths.y * range.y - nearest;
        const bool behind = isfinite(nearest) && separation >= 0.0F;
        const bool hit = behind && mip == 0U && separation < trace.y;
        const float step_size = min_step * float(1U << mip);
        const bool refine = behind && mip > 0U;
        const uint next_mip = refine ? mip - 1U : min(mip + 1U, max_mip);
        const float next_end = range.y + min_step * float(1U << next_mip);
        const float refined = max(range.x + min_step, range.y - 0.5F * step_size);
        const float2 next_range = refine ? float2(range.x, refined) : float2(range.y, next_end);
        return hit ? float4(projected.xy, range.y, 1.0F) : active ? self(self, next_range, next_mip, remaining - 1U) : float4(0.0F);
    };
    return march(march, float2(0.0F, min_step), 0U, uint(trace.z) * 2U);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void viewport_ambient_occlusion(const texture2d<float, access::write> output [[texture(0)]],
    const texture2d<float, access::read> positions [[texture(1)]],
    const texture2d<float, access::read> normals [[texture(2)]],
    const constant float4* settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const Camera view = camera(settings);
    const float4 center = positions.read(p);
    const auto shade = [&]() {
        const float3 normal = unit(normals.read(p).xyz);
        const float4 style = settings[10];
        const float2 jitter = random_pixel(p, as_type<uint>(settings[11].x));
        const uint slices = uint(style.w);
        const uint steps = uint(settings[11].y);
        const uint2 size = texture_extent(positions);
        const float2 pixel = sample_position(p);
        const float3 middle = unproject(view, size, float3(pixel, 0.5F));
        const float3 facing = unit(unproject(view, size, float3(pixel, 0.0F)) - middle);
        const auto sum = [&](const auto& self, const uint slice, const float held) -> float {
            const float angle = (float(slice) + jitter.x) / float(slices);
            const float2 axis = float2(fast::cospi(angle), fast::sinpi(angle));
            return slice < slices ? self(self, slice + 1U, held + occluded_slice(positions, view, pixel, center.xyz, normal, middle, facing, axis, style, jitter.y, steps)) : held;
        };
        return saturate(sum(sum, 0U, 0.0F) * style.z / float(slices));
    };
    output.write(float4(center.w > 0.0F ? shade() : 0.0F), p);
}

[[kernel]] void viewport_occlusion_filter(const texture2d<float, access::write> output [[texture(0)]],
    const texture2d<float, access::read> occlusion [[texture(1)]],
    const texture2d<float, access::read> positions [[texture(2)]],
    const texture2d<float, access::read> normals [[texture(3)]],
    const constant float4* settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const float4 center = positions.read(p);
    const float3 normal = unit(normals.read(p).xyz);
    const auto tap = [&](const int index) __attribute__((always_inline)) {
        const int2 delta = int2(index % 3 - 1, index / 3 - 1);
        const int2 point = int2(p) + delta * int(settings[0].z);
        const float4 neighbor = clamped(positions, point);
        const float spread = gaussian_weight(length_squared(neighbor.xyz - center.xyz), settings[0].x);
        const float similar = fast::powr(saturate(dot(unit(clamped(normals, point).xyz), normal)), settings[0].y);
        const float weight = spread * similar * step(1e-6F, neighbor.w) * float((2 - abs(delta.x)) * (2 - abs(delta.y)));
        return float2(clamped(occlusion, point).r, 1.0F) * weight;
    };
    const auto sum = [&](const auto... index) { return (... + tap(index)); };
    const auto filtered = [&]() {
        const float2 result = sum(0, 1, 2, 3, 4, 5, 6, 7, 8);
        return result.x / max(result.y, FLT_MIN);
    };
    output.write(float4(center.w > 0.0F ? filtered() : 0.0F), p);
}

[[kernel]] void viewport_cavity_shade(const texture2d<float, access::write> output [[texture(0)]],
    const texture2d<float, access::read> positions [[texture(1)]],
    const texture2d<float, access::read> normals [[texture(2)]],
    const texture2d<float, access::read> color [[texture(3)]],
    const constant float4* settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const Camera view = camera(settings);
    const float4 style = settings[10];
    const float4 center = positions.read(p);
    const float4 base = color.read(p);
    const auto shade = [&]() {
        const int radius = int(style.z);
        const int2 pixel = int2(p);
        const auto bend = [&](const int2 axis) {
            const float3 positive = clamped(normals, pixel + radius * axis).xyz;
            const float3 negative = clamped(normals, pixel - radius * axis).xyz;
            const float3 tangent = unit(surface_delta(positions, p, center.xyz, axis));
            return dot(positive - negative, tangent);
        };
        const float curvature = 0.5F * (bend(int2(1, 0)) + bend(int2(0, 1)));
        const float depth = view_depth(view, center.xyz);
        const auto disparity = [&](const int2 axis) {
            const float neighbor = positive_depth(view, clamped(positions, pixel + radius * axis));
            const float difference = depth - neighbor;
            return difference > 0.0F && difference < style.w ? difference / style.w : 0.0F;
        };
        const float cavity = 0.25F * (disparity(int2(1, 0)) + disparity(int2(-1, 0)) + disparity(int2(0, 1)) + disparity(int2(0, -1)));
        const float ridge = saturate(max(curvature, 0.0F) * style.x);
        const float valley = saturate((max(-curvature, 0.0F) + cavity) * style.y);
        return float4(mix(base.rgb * (1.0F - valley), float3(base.a), ridge), base.a);
    };
    output.write(center.w > 0.0F ? shade() : base, p);
}

[[kernel]] void viewport_eye_dome_shade(const texture2d<float, access::write> output [[texture(0)]],
    const texture2d<float, access::read> positions [[texture(1)]],
    const texture2d<float, access::read> color [[texture(2)]],
    const constant float4* settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const Camera view = camera(settings);
    const float4 base = color.read(p);
    const float center = positive_depth(view, positions.read(p));
    const float4 style = settings[10];
    const auto shade = [&]() {
        const float depth = fast::log2(center);
        const float foreground = depth_crease(positions, view, p, depth, int(style.y));
        const float surround = depth_crease(positions, view, p, depth, int(style.z));
        const float gain = fast::exp2(-style.x * mix(foreground, surround, style.w));
        return float4(gain * base.rgb, base.a);
    };
    output.write(isfinite(center) ? shade() : base, p);
}

[[kernel]] void viewport_contact_shadow(const texture2d<float, access::write> output [[texture(0)]],
    const texture2d<float, access::read> positions [[texture(1)]],
    const texture2d<float, access::read> normals [[texture(2)]],
    const constant float4* settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const Camera view = camera(settings);
    const float4 center = positions.read(p);
    const float3 light = settings[10].xyz;
    const float3 normal = unit(normals.read(p).xyz);
    const float4 style = settings[11];
    const uint2 size = texture_extent(positions);
    const auto visibility = [&]() {
        const uint steps = uint(style.w);
        const float3 start = center.xyz + normal * settings[10].w;
        const float4 clip_start = view.projection * float4(start, 1.0F);
        const float4 clip_travel = view.projection * float4(light * style.x, 0.0F);
        const float2 depths(view_depth(view, start), dot(light, view.forward) * style.x);
        const float dither = random_pixel(p, as_type<uint>(settings[12].x)).x;
        const auto march = [&](const auto& self, const uint index, const float held) -> float {
            const auto tap = [&]() {
                const float fraction = (float(index) + dither) / float(steps);
                const float4 projected = on_screen(clip_start + clip_travel * fraction, size);
                const auto visible = [&]() {
                    const float4 neighbor = positions.read(uint2(projected.xy));
                    const float delta = depths.x + depths.y * fraction - positive_depth(view, neighbor);
                    const float within = smoothstep(0.0F, 0.15F * style.y, delta) * (1.0F - smoothstep(0.6F * style.y, style.y, delta));
                    return max(held, within * (1.0F - smoothstep(style.z, 1.0F, fraction)));
                };
                return projected.w > 0.0F && inside(projected.xy, size) ? visible() : held;
            };
            return index <= steps && held < 0.999F ? self(self, index + 1U, tap()) : held;
        };
        return march(march, 1U, 0.0F);
    };
    output.write(float4(center.w > 0.0F && dot(normal, light) > 0.0F ? visibility() : 0.0F), p);
}

[[kernel]] void viewport_occluded_ghost(const texture2d<float, access::write> output [[texture(0)]],
    const texture2d<float, access::read> scene [[texture(1)]],
    const texture2d<float, access::read> selected [[texture(2)]],
    const constant float4* settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const Camera view = camera(settings);
    const float4 part = selected.read(p);
    const float depth = positive_depth(view, scene.read(p));
    const float part_depth = positive_depth(view, part);
    const float relative = (part_depth - depth) / max(depth, 1e-5F);
    const float4 style = settings[10];
    const auto marked = [&]() {
        const float2 point = sample_position(p) / style.y;
        const float dotted = saturate(0.5F + (style.z - fast::length(point - round(point))) * style.y);
        const auto edge = [&](const int2 axis) { return clamped(selected, int2(p) + axis * int(style.w)).w; };
        return part.w * max(dotted, 1.0F - min(min(edge(int2(1, 0)), edge(int2(-1, 0))), min(edge(int2(0, 1)), edge(int2(0, -1)))));
    };
    const float coverage = isfinite(depth) && isfinite(part_depth) && relative > style.x ? marked() : 0.0F;
    output.write(with_coverage(settings[11], coverage), p);
}

[[kernel]] void viewport_history_resolve(const texture2d<float, access::write> output [[texture(0)]],
    const texture2d<float, access::read> current [[texture(1)]],
    const texture2d<float, access::read> world [[texture(2)]],
    const texture2d<float, access::read> previous [[texture(3), function_constant(has_history)]],
    const texture2d<float, access::read> previous_world [[texture(4), function_constant(has_history)]],
    const constant float4* settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const float4 present = current.read(p);
    const uint2 size = texture_extent(current);
    const auto restore = [&]() {
        const float4 position = world.read(p);
        const float4 clip = load_matrix(settings + 10) * float4(position.xyz, 1.0F);
        const float2 prior = history_resting ? sample_position(p) : ndc_to_pixel(clip.xy / clip.w, float2(size));
        const auto history = [&]() {
            const float4 stored_position = previous_world.read(uint2(prior));
            const float limit = settings[14].x;
            const bool valid_sample = stored_position.w > 0.0F && distance_squared(position.xyz, stored_position.xyz) < limit * limit;
            const auto blend = [&]() {
                const auto filtered = [&]() {
                    const float2 sample = prior - 0.5F;
                    const int2 first = int2(floor(sample));
                    const float2 weights = fract(sample);
                    const float4 row_a = mix(clamped(previous, first), clamped(previous, first + int2(1, 0)), weights.x);
                    const float4 row_b = mix(clamped(previous, first + int2(0, 1)), clamped(previous, first + int2(1, 1)), weights.x);
                    return mix(row_a, row_b, weights.y);
                };
                const float4 historic = history_resting ? previous.read(p) : filtered();
                const auto bounded = [&]() {
                    const auto tap = [&](const int index) { return clamped(current, int2(p) + int2(index % 3 - 1, index / 3 - 1)); };
                    const array<float4, 9> neighborhood{tap(0), tap(1), tap(2), tap(3), tap(4), tap(5), tap(6), tap(7), tap(8)};
                    const auto bound = [&](const auto reduce) {
                        return reduce(reduce(reduce(neighborhood[0], neighborhood[1]), reduce(neighborhood[2], neighborhood[3])),
                            reduce(reduce(neighborhood[4], neighborhood[5]), reduce(neighborhood[6], reduce(neighborhood[7], neighborhood[8]))));
                    };
                    const float4 lo = bound([](const float4 a, const float4 b) { return min(a, b); });
                    const float4 hi = bound([](const float4 a, const float4 b) { return max(a, b); });
                    return clamp(historic, lo, hi);
                };
                return mix(history_resting ? historic : bounded(), present, settings[14].y);
            };
            return valid_sample ? blend() : present;
        };
        return position.w > 0.0F && (history_resting || clip.w > 0.0F) && inside(prior, size) ? history() : present;
    };
    output.write(has_history ? restore() : present, p);
}

[[kernel]] void viewport_depth_base(const texture2d<float, access::write> output [[texture(0)]],
    const texture2d<float, access::read> positions [[texture(1)]],
    const constant float4* settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    output.write(float4(positive_depth(camera(settings), positions.read(p))), p);
}

[[kernel]] void viewport_depth_reduction(
    const texture2d<float, access::write> output [[texture(0)]], const texture2d<float, access::read> previous [[texture(1)]], const uint2 p [[thread_position_in_grid]]) {
    const uint2 source_size = texture_extent(previous);
    const uint2 target_size = texture_extent(output);
    const uint2 first = p * source_size / target_size;
    const uint2 last = (p + 1U) * source_size / target_size - 1U;
    const auto tap = [&](const int x, const int y) { return previous.read(min(first + uint2(uint(x), uint(y)), last)).r; };
    const float quad = min(min(tap(0, 0), tap(1, 0)), min(tap(0, 1), tap(1, 1)));
    const auto rim = [&]() { return min(min3(tap(2, 0), tap(2, 1), tap(2, 2)), min(tap(0, 2), tap(1, 2))); };
    output.write(float4(all(source_size == 2U * target_size) ? quad : min(quad, rim())), p);
}

[[kernel]] void viewport_ground_reflection(const texture2d<float, access::write> output [[texture(0)]],
    const texture2d<float, access::read> positions [[texture(1)]],
    const texture2d<float, access::read> normals [[texture(2)]],
    const texture2d<float, access::read> depth_pyramid [[texture(3)]],
    const texture2d<float, access::sample> color_pyramid [[texture(4)]],
    const constant float4* settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    constexpr sampler blurred(coord::normalized, address::clamp_to_edge, filter::linear, mip_filter::linear);
    const Camera view = camera(settings);
    const Plane ground = plane(settings + 10);
    const float4 surface = positions.read(p);
    const float4 trace = settings[13];
    const float4 appearance = settings[14];
    const uint2 size = texture_extent(positions);
    const float3 orientation = cross(ground.across, ground.up);
    const float3 normal = unit(normals.read(p).xyz);
    const bool floor = surface.w > 0.0F && abs(dot(surface.xyz - ground.origin, orientation)) < appearance.x && abs(dot(normal, orientation)) > 0.75F;
    const auto reflected = [&]() {
        const float3 incident = view_ray(view, size, sample_position(p)).direction;
        const Ray ray = {surface.xyz + normal * appearance.y, reflect(incident, normal)};
        const float4 hit = trace_reflection(depth_pyramid, view, ray, trace);
        const auto shade = [&]() {
            const float2 uv = hit.xy / float2(size);
            const float margin = min(min(uv.x, uv.y), 1.0F - max(uv.x, uv.y));
            const float edge = smoothstep(0.0F, appearance.w, margin);
            const float mip = fast::log2(1.0F + appearance.z * hit.z / trace.y);
            const float4 color = color_pyramid.sample(blurred, uv, level(mip));
            return mix(premultiply(settings[15]), color, edge * (1.0F - smoothstep(0.75F * trace.x, trace.x, hit.z)));
        };
        const float4 reflection = hit.w > 0.0F ? shade() : premultiply(settings[15]);
        const float facing = saturate(-dot(incident, normal));
        const float fresnel = fresnel_schlick(facing, trace.w);
        return reflection * (fresnel * surface.w);
    };
    output.write(floor ? reflected() : float4(0.0F), p);
}
