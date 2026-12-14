#include "graphics/shading/blend.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/perceptual.h"
#include "graphics/shading/sampling.h"
#include "viewport/marks.h"
#include "viewport/viewport.h"

using namespace viewport;

// --- [CONSTANTS] -----------------------------------------------------------------------

constant bool labeled_isolines [[function_constant(0)]];

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PRINT]

template <typename Plate>
static inline auto print_layers(const float2 paper, const float2 footprint, const float spacing, const float scale, const Plate& plate) -> float {
    const float lod = fast::log2(max(scale * spacing, 1e-7F));
    const float pitch = fast::exp2(floor(lod));
    return mix(plate(paper / pitch, footprint / pitch), plate(paper / (2.0F * pitch), footprint / (2.0F * pitch)), smoothstep(0.0F, 1.0F, fract(lod)));
}

static inline auto paper_sample(const texture2d<float, access::read> positions, const uint2 pixel, const float3 world, const float3 normal, const float angle) -> float4 {
    const float3 major = abs(normal);
    const bool drop_x = major.x >= max(major.y, major.z);
    const bool drop_y = major.y >= major.z;
    const float2x2 turn = rotation(angle);
    const auto project = [&](const float3 point) { return turn * (drop_x ? point.yz : drop_y ? point.xz : point.xy); };
    const float2 dx = project(surface_delta(positions, pixel, world, int2(1, 0)));
    const float2 dy = project(surface_delta(positions, pixel, world, int2(0, 1)));
    return float4(project(world), abs(dx) + abs(dy));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void viewport_surface_hatch(const texture2d<float, access::write> output [[texture(0)]],
    const texture2d<float, access::read> positions [[texture(1)]],
    const texture2d<float, access::read> normals [[texture(2)]],
    const texture2d<float, access::read> shade [[texture(3)]],
    const constant float4* settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const float4 world = positions.read(p);
    const auto ink = [&]() {
        const float4 style = settings[0];
        const float shade_coverage = 1.0F - saturate(luminance(shade.read(p)));
        const float4 paper = paper_sample(positions, p, world.xyz, normals.read(p).xyz, style.y);
        const float scale = max(min(paper.z, paper.w), max(paper.z, paper.w) * 0.2F);
        const auto marks = [=](const float2 point, const float2 footprint) {
            const float across_line = point.y + style.z * gradient_noise(2, float4(point.x * 0.5F, floor(point.y + 0.5F), 0.0F, 0.0F), 19U);
            const float cross_line = point.x + style.z * gradient_noise(2, float4(floor(point.x + 0.5F), point.y * 0.5F, 0.0F, 0.0F), 43U);
            const float width = shade_coverage * 0.43F;
            const float first = line_coverage(periodic_distance(across_line), footprint.y, 2.0F * width / max(footprint.y, 1e-6F));
            const float cross_width = width * smoothstep(style.w, style.w + 0.2F, shade_coverage);
            const float second = line_coverage(periodic_distance(cross_line), footprint.x, 2.0F * cross_width / max(footprint.x, 1e-6F));
            return 1.0F - (1.0F - first) * (1.0F - second);
        };
        const float coverage = print_layers(paper.xy, paper.zw, style.x, scale, marks);
        return blend_normal_premul(with_coverage(settings[1], world.w), with_coverage(settings[2], coverage * world.w));
    };
    output.write(world.w > 0.0F ? ink() : float4(0.0F), p);
}

[[kernel]] void viewport_surface_dots(const texture2d<float, access::write> output [[texture(0)]],
    const texture2d<float, access::read> positions [[texture(1)]],
    const texture2d<float, access::read> normals [[texture(2)]],
    const texture2d<float, access::read> shade [[texture(3)]],
    const constant float4* settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const float4 world = positions.read(p);
    const auto ink = [&]() {
        const float4 style = settings[0];
        const float level = saturate((0.5F - luminance(shade.read(p))) * style.z + 0.5F);
        const float4 paper = paper_sample(positions, p, world.xyz, normals.read(p).xyz, style.y);
        const float scale = max(min(paper.z, paper.w), max(paper.z, paper.w) * 0.1F);
        const auto marks = [=](const float2 point, const float2 footprint) {
            const float2 cell = point - round(point);
            const float distance = fast::length(cell);
            const float radius = style.w * fast::sqrt(level);
            const float edge = min(0.5F, max(footprint.x, footprint.y));
            const float disk = field_coverage(distance - radius, max(edge, 1e-6F));
            return level > 0.0F ? mix(disk, saturate(M_PI_F * radius * radius), smoothstep(0.2F, 0.5F, edge)) : 0.0F;
        };
        return blend_normal_premul(with_coverage(settings[1], world.w), with_coverage(settings[2], print_layers(paper.xy, paper.zw, style.x, scale, marks) * world.w));
    };
    output.write(world.w > 0.0F ? ink() : float4(0.0F), p);
}

[[kernel]] void viewport_reference_grid(const texture2d<float, access::write> output [[texture(0)]],
    const texture2d<float, access::read> positions [[texture(1)]],
    const constant float4* settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const Camera view = camera(settings);
    const Plane grid = plane(settings + 10);
    const float4 style = settings[13];
    const float4 surface = positions.read(p);
    const uint2 size = texture_extent(positions);
    const auto ray_at = [&](const float2 offset) { return view_ray(view, size, sample_position(p) + offset); };
    const Ray center = ray_at(0.0F);
    const float distance = plane_hit(grid, center);
    const float3 point = center.origin + center.direction * distance;
    const bool visible = distance > 0.0F && isfinite(distance) && distance < style.w && view_depth(view, point) <= positive_depth(view, surface);
    const auto mark = [&]() {
        const auto uv_at = [&](const Ray ray) { return plane_uv(grid, ray.origin + ray.direction * plane_hit(grid, ray)); };
        const float2 center_uv = plane_uv(grid, point);
        const float2 footprint = abs(uv_at(ray_at(float2(1.0F, 0.0F))) - center_uv) + abs(uv_at(ray_at(float2(0.0F, 1.0F))) - center_uv);
        const float ratio = max(max(footprint.x, footprint.y) * 4.0F / style.x, 1.0F);
        const float hierarchy = fast::log2(ratio) / fast::log2(style.y);
        const float spacing = style.x * fast::exp2(floor(hierarchy) * fast::log2(style.y));
        const auto tier = [&](const float interval, const float scale) {
            const float2 delta = center_uv / interval;
            return max(line_coverage(periodic_distance(delta.x) * interval, footprint.x, style.z * scale), line_coverage(periodic_distance(delta.y) * interval, footprint.y, style.z * scale));
        };
        const float level = smoothstep(0.0F, 1.0F, fract(hierarchy));
        const float minor = mix(tier(spacing, 1.0F), tier(spacing * style.y, 1.0F), level);
        const float major = mix(tier(spacing * style.y, 1.4F), tier(spacing * style.y * style.y, 1.4F), level);
        const float fade = 1.0F - smoothstep(0.4F * style.w, style.w, distance);
        const float4 lines = blend_normal_premul(with_coverage(settings[14], minor), with_coverage(settings[15], major));
        const float4 x_axis = with_coverage(settings[16], line_coverage(abs(center_uv.y), footprint.y, 1.4F * style.z));
        const float4 y_axis = with_coverage(settings[17], line_coverage(abs(center_uv.x), footprint.x, 1.4F * style.z));
        return fade * blend_normal_premul(blend_normal_premul(lines, x_axis), y_axis);
    };
    output.write(visible ? mark() : float4(0.0F), p);
}

[[kernel]] void viewport_isoline_band(const texture2d<float, access::write> output [[texture(0)]],
    const texture2d<float, access::read> scalar [[texture(1)]],
    const texture2d<float, access::read> ramp [[texture(2)]],
    const texture2d<float, access::read> label_mask [[texture(3), function_constant(labeled_isolines)]],
    const constant float4* settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const auto [interval, index_step, width, band_mix] = settings[0];
    const auto [lo, hi, origin, axis] = settings[1];
    const uint channel = uint(axis);
    const float value = scalar.read(p)[channel];
    const float2 slopes = float2(clamped(scalar, int2(p) + int2(1, 0))[channel] - clamped(scalar, int2(p) - int2(1, 0))[channel],
        clamped(scalar, int2(p) + int2(0, 1))[channel] - clamped(scalar, int2(p) - int2(0, 1))[channel]);
    const float level = (value - origin) / interval;
    const float footprint = dot(abs(slopes), float2(0.5F / interval));
    const float marks = isoline(level, footprint, width, index_step);
    const float gap = labeled_isolines ? label_mask.read(p).r : 0.0F;
    const float mapped = mix(value, origin + (floor(level) + 0.5F) * interval, band_mix);
    const float4 color = ramp_sample(ramp, 0U, ramp.get_width(), 0.0F, saturate((mapped - lo) / (hi - lo)));
    output.write(isfinite(value) ? blend_normal_premul(premultiply(color), with_coverage(settings[2], marks * (1.0F - saturate(gap)))) : float4(0.0F), p);
}

[[kernel]] void viewport_matcap_shade(const texture2d<float, access::write> output [[texture(0)]],
    const texture2d<float, access::read> positions [[texture(1)]],
    const texture2d<float, access::read> normals [[texture(2)]],
    const texture2d<float, access::sample> material [[texture(3)]],
    const texture2d<float, access::read> object_tint [[texture(4)]],
    const constant float4* settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    constexpr sampler smooth_sample(coord::normalized, address::clamp_to_edge, filter::linear);
    const Camera view = camera(settings);
    const uint2 size = texture_extent(positions);
    const float4 world = positions.read(p);
    const auto shade = [&]() {
        const float3 gaze = -view_ray(view, size, sample_position(p)).direction;
        const float3 right = unit(unproject(view, size, float3(float(size.x), 0.0F, 0.0F)) - unproject(view, size, float3(0.0F)));
        const float3 tangent = unit(right - gaze * dot(right, gaze));
        const float3 normal = unit(normals.read(p).xyz);
        const float2 normal_xy = rotation(settings[10].x) * float2(dot(normal, tangent), -dot(normal, cross(gaze, tangent)));
        return with_coverage(material.sample(smooth_sample, 0.5F * normal_xy + 0.5F) * object_tint.read(p), world.w);
    };
    output.write(world.w > 0.0F ? shade() : float4(0.0F), p);
}

[[kernel]] void viewport_surface_angle_map(const texture2d<float, access::write> output [[texture(0)]],
    const texture2d<float, access::read> positions [[texture(1)]],
    const texture2d<float, access::read> normals [[texture(2)]],
    const texture2d<float, access::read> ramp [[texture(3)]],
    const constant float4* settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const float4 world = positions.read(p);
    const uint2 size = texture_extent(positions);
    const float4 style = settings[1];
    const float3 axis = settings[0].xyz;
    const float3 north = settings[2].xyz;
    const float mode = settings[2].w;
    const auto measure = [&](const uint2 at, const float3 center) {
        const float3 original = unit(normals.read(at).xyz);
        const auto face = [&]() {
            const float3 derived = unit(cross(surface_delta(positions, at, center, int2(1, 0)), surface_delta(positions, at, center, int2(0, 1))));
            return length_squared(derived) < 0.5F ? original : dot(original, derived) < 0.0F ? -derived : derived;
        };
        const float3 normal = settings[0].w > 0.0F ? face() : original;
        const float cosine = dot(normal, axis);
        const auto aspect = [&]() {
            const float3 flat = unit(normal - cosine * axis);
            return fract(precise::atan2(dot(flat, cross(axis, north)), dot(flat, north)) / (2.0F * M_PI_F) + 1.0F) * (2.0F * M_PI_F);
        };
        const float polar = precise::acos(clamp(cosine, -1.0F, 1.0F));
        return mode == 1.0F ? aspect() : mode == 2.0F ? M_PI_2_F - polar : polar;
    };
    const auto shade = [&]() {
        const float angle = measure(p, world.xyz);
        const auto adjacent = [&](const uint2 direction) {
            const uint2 index = min(p + direction, size - 1U);
            const float4 neighbor = positions.read(index);
            const auto difference = [&]() {
                const float delta = abs(measure(index, neighbor.xyz) - angle);
                return mode == 1.0F ? min(delta, 2.0F * M_PI_F - delta) : delta;
            };
            return neighbor.w > 0.0F ? difference() : 0.0F;
        };
        const float slope = (adjacent(uint2(1U, 0U)) + adjacent(uint2(0U, 1U))) / (style.y - style.x);
        const float level = saturate((angle - style.x) / (style.y - style.x)) * style.w;
        const float index = floor(level + 0.5F);
        const float edge = clamp(slope * style.w, 1e-5F, 0.5F);
        const float band = clamp(index - 1.0F + smoothstep(-edge, edge, level - index), 0.0F, style.w - 1.0F);
        return with_coverage(ramp_sample(ramp, 0U, ramp.get_width(), 0.0F, band / (style.w - 1.0F)), world.w * style.z);
    };
    output.write(world.w > 0.0F ? shade() : float4(0.0F), p);
}

[[kernel]] void viewport_cool_warm_shade(const texture2d<float, access::write> output [[texture(0)]],
    const texture2d<float, access::read> positions [[texture(1)]],
    const texture2d<float, access::read> normals [[texture(2)]],
    const texture2d<float, access::read> object [[texture(3)]],
    const constant float4* settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const float4 world = positions.read(p);
    const auto shade = [&]() {
        const float3 incoming = -view_ray(camera(settings), texture_extent(positions), sample_position(p)).direction;
        const float3 normal = unit(normals.read(p).xyz);
        const float3 light = settings[10].xyz;
        const float4 material = unpremultiply(object.read(p));
        const float3 tint = max(oklab_to_rgb(mix(rgb_to_oklab(settings[11].rgb), rgb_to_oklab(settings[12].rgb), 0.5F + 0.5F * dot(normal, light))), 0.0F);
        const float highlight = settings[10].w * fast::powr(saturate(dot(normal, unit(light + incoming))), settings[11].w);
        return with_coverage(float4(mix(tint, tint * material.rgb, settings[12].w) + highlight, material.a), world.w);
    };
    output.write(world.w > 0.0F ? shade() : float4(0.0F), p);
}

[[kernel]] void viewport_reflection_lines(const texture2d<float, access::write> output [[texture(0)]],
    const texture2d<float, access::read> positions [[texture(1)]],
    const texture2d<float, access::read> normals [[texture(2)]],
    const constant float4* settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const Camera view = camera(settings);
    const uint2 size = texture_extent(positions);
    const float4 world = positions.read(p);
    const auto stripe = [&]() {
        const auto phase = [&](const int2 pixel) {
            const float3 ray = view_ray(view, size, float2(pixel) + 0.5F).direction;
            const float3 direction = reflect(ray, unit(clamped(normals, pixel).xyz));
            return dot(direction, settings[10].xyz) * settings[10].w;
        };
        const float center = phase(int2(p));
        const float width = abs(phase(int2(p) + int2(1, 0)) - center) + abs(phase(int2(p) + int2(0, 1)) - center);
        const float softness = max(settings[11].w, min(0.5F, width));
        const float mark = smoothstep(0.25F - softness, 0.25F + softness, periodic_distance(center));
        return with_coverage(float4(mix(settings[11].rgb, settings[12].rgb, mark), settings[12].w), world.w);
    };
    output.write(world.w > 0.0F ? stripe() : float4(0.0F), p);
}
