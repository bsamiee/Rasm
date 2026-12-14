#include "graphics/shading/blend.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/perceptual.h"
#include "graphics/shading/sampling.h"
#include "viewport/marks.h"
#include "viewport/viewport.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

constant bool labeled_isolines [[function_constant(0)]];

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PRINT]

template <typename Plate>
static inline auto print_layers(const float2 paper, const float2 footprint, const float spacing, const float scale, const Plate& plate) -> float {
    const float lod = metal::fast::log2(metal::max(scale * spacing, 1e-7F));
    const float pitch = metal::fast::exp2(metal::floor(lod));
    return metal::mix(plate(paper / pitch, footprint / pitch), plate(paper / (2.0F * pitch), footprint / (2.0F * pitch)), metal::smoothstep(0.0F, 1.0F, metal::fract(lod)));
}

static inline auto paper_sample(const metal::texture2d<float, metal::access::read> positions, const uint2 pixel, const float3 world, const float3 normal, const float angle) -> float4 {
    const float3 major = metal::abs(normal);
    const bool drop_x = major.x >= metal::max(major.y, major.z);
    const bool drop_y = major.y >= major.z;
    const metal::float2x2 turn = rotation(angle);
    const auto project = [&](const float3 point) { return turn * (drop_x ? point.yz : drop_y ? point.xz : point.xy); };
    const float2 dx = project(viewport::surface_delta(positions, pixel, world, int2(1, 0)));
    const float2 dy = project(viewport::surface_delta(positions, pixel, world, int2(0, 1)));
    return float4(project(world), metal::abs(dx) + metal::abs(dy));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void viewport_surface_hatch(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const metal::texture2d<float, metal::access::read> shade [[texture(3)]],
    const constant shader_surface_print& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const float4 world = positions.read(p);
    const auto ink = [&]() {
        const float4 style = settings.style;
        const float shade_coverage = 1.0F - metal::saturate(straight_luma(shade.read(p)));
        const float4 paper = paper_sample(positions, p, world.xyz, normals.read(p).xyz, style.y);
        const float scale = metal::max(metal::min(paper.z, paper.w), metal::max(paper.z, paper.w) * 0.2F);
        const auto marks = [=](const float2 point, const float2 footprint) {
            const float across_line = point.y + style.z * gradient_noise(float2(point.x * 0.5F, metal::floor(point.y + 0.5F)), 19U);
            const float cross_line = point.x + style.z * gradient_noise(float2(metal::floor(point.x + 0.5F), point.y * 0.5F), 43U);
            const float width = shade_coverage * 0.43F;
            const float first = viewport::line_coverage(viewport::periodic_distance(across_line), footprint.y, 2.0F * width / metal::max(footprint.y, 1e-6F));
            const float cross_width = width * metal::smoothstep(style.w, style.w + 0.2F, shade_coverage);
            const float second = viewport::line_coverage(viewport::periodic_distance(cross_line), footprint.x, 2.0F * cross_width / metal::max(footprint.x, 1e-6F));
            return 1.0F - (1.0F - first) * (1.0F - second);
        };
        const float coverage = print_layers(paper.xy, paper.zw, style.x, scale, marks);
        return blend_normal_premul(viewport::with_coverage(settings.paper, world.w), viewport::with_coverage(settings.ink, coverage * world.w));
    };
    output.write(world.w > 0.0F ? ink() : float4(0.0F), p);
}

[[kernel]] void viewport_surface_dots(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const metal::texture2d<float, metal::access::read> shade [[texture(3)]],
    const constant shader_surface_print& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const float4 world = positions.read(p);
    const auto ink = [&]() {
        const float4 style = settings.style;
        const float level = metal::saturate((0.5F - straight_luma(shade.read(p))) * style.z + 0.5F);
        const float4 paper = paper_sample(positions, p, world.xyz, normals.read(p).xyz, style.y);
        const float scale = metal::max(metal::min(paper.z, paper.w), metal::max(paper.z, paper.w) * 0.1F);
        const auto marks = [=](const float2 point, const float2 footprint) {
            const float2 cell = point - metal::round(point);
            const float distance = metal::fast::length(cell);
            const float radius = style.w * metal::fast::sqrt(level);
            const float edge = metal::min(0.5F, metal::max(footprint.x, footprint.y));
            const float disk = field_coverage(distance - radius, metal::max(edge, 1e-6F));
            return level > 0.0F ? metal::mix(disk, metal::saturate(M_PI_F * radius * radius), metal::smoothstep(0.2F, 0.5F, edge)) : 0.0F;
        };
        return blend_normal_premul(viewport::with_coverage(settings.paper, world.w), viewport::with_coverage(settings.ink, print_layers(paper.xy, paper.zw, style.x, scale, marks) * world.w));
    };
    output.write(world.w > 0.0F ? ink() : float4(0.0F), p);
}

[[kernel]] void viewport_reference_grid(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const constant shader_reference_grid& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const shader_view_camera view = settings.camera;
    const shader_view_plane grid = settings.plane;
    const float4 style = settings.style;
    const float4 surface = positions.read(p);
    const uint2 size = texture_extent(positions);
    const auto ray_at = [&](const float2 offset) { return viewport::view_ray(view, size, viewport::sample_position(p) + offset); };
    const viewport::Ray center = ray_at(0.0F);
    const float distance = viewport::plane_hit(grid, center);
    const float3 point = center.origin + center.direction * distance;
    const bool visible = distance > 0.0F && metal::isfinite(distance) && distance < style.w && viewport::view_depth(view, point) <= viewport::positive_depth(view, surface);
    const auto mark = [&]() {
        const auto uv_at = [&](const viewport::Ray ray) { return viewport::plane_uv(grid, ray.origin + ray.direction * viewport::plane_hit(grid, ray)); };
        const float2 center_uv = viewport::plane_uv(grid, point);
        const float2 footprint = metal::abs(uv_at(ray_at(float2(1.0F, 0.0F))) - center_uv) + metal::abs(uv_at(ray_at(float2(0.0F, 1.0F))) - center_uv);
        const float ratio = metal::max(metal::max(footprint.x, footprint.y) * 4.0F / style.x, 1.0F);
        const float hierarchy = metal::fast::log2(ratio) / metal::fast::log2(style.y);
        const float spacing = style.x * metal::fast::exp2(metal::floor(hierarchy) * metal::fast::log2(style.y));
        const auto tier = [&](const float interval, const float scale) {
            const float2 delta = center_uv / interval;
            return metal::max(viewport::line_coverage(viewport::periodic_distance(delta.x) * interval, footprint.x, style.z * scale),
                viewport::line_coverage(viewport::periodic_distance(delta.y) * interval, footprint.y, style.z * scale));
        };
        const float level = metal::smoothstep(0.0F, 1.0F, metal::fract(hierarchy));
        const float minor = metal::mix(tier(spacing, 1.0F), tier(spacing * style.y, 1.0F), level);
        const float major = metal::mix(tier(spacing * style.y, 1.4F), tier(spacing * style.y * style.y, 1.4F), level);
        const float fade = 1.0F - metal::smoothstep(0.4F * style.w, style.w, distance);
        const float4 lines = blend_normal_premul(viewport::with_coverage(settings.minor, minor), viewport::with_coverage(settings.major, major));
        const float4 x_axis = viewport::with_coverage(settings.horizontal, viewport::line_coverage(metal::abs(center_uv.y), footprint.y, 1.4F * style.z));
        const float4 y_axis = viewport::with_coverage(settings.vertical, viewport::line_coverage(metal::abs(center_uv.x), footprint.x, 1.4F * style.z));
        return fade * blend_normal_premul(blend_normal_premul(lines, x_axis), y_axis);
    };
    output.write(visible ? mark() : float4(0.0F), p);
}

[[kernel]] void viewport_isoline_band(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> scalar [[texture(1)]],
    const metal::texture2d<float, metal::access::read> ramp [[texture(2)]],
    const metal::texture2d<float, metal::access::read> label_mask [[texture(3), function_constant(labeled_isolines)]],
    const constant shader_isoline_band& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const auto [interval, index_step, width, band_mix] = settings.style;
    const auto [lo, hi] = settings.range;
    const float origin = settings.origin;
    const uint channel = settings.channel;
    const float value = scalar.read(p)[channel];
    const float2 slopes = float2(clamped(scalar, int2(p) + int2(1, 0))[channel] - clamped(scalar, int2(p) - int2(1, 0))[channel],
        clamped(scalar, int2(p) + int2(0, 1))[channel] - clamped(scalar, int2(p) - int2(0, 1))[channel]);
    const float level = (value - origin) / interval;
    const float footprint = metal::dot(metal::abs(slopes), float2(0.5F / interval));
    const float marks = viewport::isoline(level, footprint, width, index_step);
    const float gap = labeled_isolines ? label_mask.read(p).r : 0.0F;
    const float mapped = metal::mix(value, origin + (metal::floor(level) + 0.5F) * interval, band_mix);
    const float4 color = ramp_sample(ramp, 0U, ramp.get_width(), 0.0F, metal::saturate((mapped - lo) / (hi - lo)));
    output.write(metal::isfinite(value) ? blend_normal_premul(premultiply(color), viewport::with_coverage(settings.ink, marks * (1.0F - metal::saturate(gap)))) : float4(0.0F), p);
}

[[kernel]] void viewport_matcap_shade(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const metal::texture2d<float, metal::access::sample> material [[texture(3)]],
    const metal::texture2d<float, metal::access::read> object_tint [[texture(4)]],
    const constant shader_view_style& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    constexpr metal::sampler smooth_sample(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const shader_view_camera view = settings.camera;
    const uint2 size = texture_extent(positions);
    const float4 world = positions.read(p);
    const auto shade = [&]() {
        const float3 gaze = -viewport::view_ray(view, size, viewport::sample_position(p)).direction;
        const float3 right = viewport::unit(viewport::unproject(view, size, float3(float(size.x), 0.0F, 0.0F)) - viewport::unproject(view, size, float3(0.0F)));
        const float3 tangent = viewport::unit(right - gaze * metal::dot(right, gaze));
        const float3 normal = viewport::unit(normals.read(p).xyz);
        const float2 normal_xy = rotation(settings.style.x) * float2(metal::dot(normal, tangent), -metal::dot(normal, metal::cross(gaze, tangent)));
        return viewport::with_coverage(material.sample(smooth_sample, 0.5F * normal_xy + 0.5F) * object_tint.read(p), world.w);
    };
    output.write(world.w > 0.0F ? shade() : float4(0.0F), p);
}

[[kernel]] void viewport_surface_angle_map(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const metal::texture2d<float, metal::access::read> ramp [[texture(3)]],
    const constant shader_angle_map& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const float4 world = positions.read(p);
    const uint2 size = texture_extent(positions);
    const float4 style = settings.style;
    const float3 axis = settings.axis.xyz;
    const float3 north = settings.north.xyz;
    const float mode = settings.north.w;
    const auto measure = [&](const uint2 at, const float3 center) {
        const float3 original = viewport::unit(normals.read(at).xyz);
        const auto face = [&]() {
            const float3 derived = viewport::unit(metal::cross(viewport::surface_delta(positions, at, center, int2(1, 0)), viewport::surface_delta(positions, at, center, int2(0, 1))));
            return metal::length_squared(derived) < 0.5F ? original : metal::dot(original, derived) < 0.0F ? -derived : derived;
        };
        const float3 normal = settings.axis.w > 0.0F ? face() : original;
        const float cosine = metal::dot(normal, axis);
        const auto aspect = [&]() {
            const float3 flat = viewport::unit(normal - cosine * axis);
            return metal::fract(metal::precise::atan2(metal::dot(flat, metal::cross(axis, north)), metal::dot(flat, north)) / (2.0F * M_PI_F) + 1.0F) * (2.0F * M_PI_F);
        };
        const float polar = metal::precise::acos(metal::clamp(cosine, -1.0F, 1.0F));
        return mode == 1.0F ? aspect() : mode == 2.0F ? M_PI_2_F - polar : polar;
    };
    const auto shade = [&]() {
        const float angle = measure(p, world.xyz);
        const auto adjacent = [&](const uint2 direction) {
            const uint2 index = metal::min(p + direction, size - 1U);
            const float4 neighbor = positions.read(index);
            const auto difference = [&]() {
                const float delta = metal::abs(measure(index, neighbor.xyz) - angle);
                return mode == 1.0F ? metal::min(delta, 2.0F * M_PI_F - delta) : delta;
            };
            return neighbor.w > 0.0F ? difference() : 0.0F;
        };
        const float slope = (adjacent(uint2(1U, 0U)) + adjacent(uint2(0U, 1U))) / (style.y - style.x);
        const float level = metal::saturate((angle - style.x) / (style.y - style.x)) * style.w;
        const float index = metal::floor(level + 0.5F);
        const float edge = metal::clamp(slope * style.w, 1e-5F, 0.5F);
        const float band = metal::clamp(index - 1.0F + metal::smoothstep(-edge, edge, level - index), 0.0F, style.w - 1.0F);
        return viewport::with_coverage(ramp_sample(ramp, 0U, ramp.get_width(), 0.0F, band / (style.w - 1.0F)), world.w * style.z);
    };
    output.write(world.w > 0.0F ? shade() : float4(0.0F), p);
}

[[kernel]] void viewport_cool_warm_shade(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const metal::texture2d<float, metal::access::read> object [[texture(3)]],
    const constant shader_cool_warm& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const float4 world = positions.read(p);
    const auto shade = [&]() {
        const float3 incoming = -viewport::view_ray(settings.camera, texture_extent(positions), viewport::sample_position(p)).direction;
        const float3 normal = viewport::unit(normals.read(p).xyz);
        const float3 light = settings.light.xyz;
        const float4 material = unpremultiply(object.read(p));
        const float3 tint = metal::max(oklab_to_rgb(metal::mix(rgb_to_oklab(settings.cool.rgb), rgb_to_oklab(settings.warm.rgb), 0.5F + 0.5F * metal::dot(normal, light))), 0.0F);
        const float highlight = settings.light.w * metal::fast::powr(metal::saturate(metal::dot(normal, viewport::unit(light + incoming))), settings.cool.w);
        return viewport::with_coverage(float4(metal::mix(tint, tint * material.rgb, settings.warm.w) + highlight, material.a), world.w);
    };
    output.write(world.w > 0.0F ? shade() : float4(0.0F), p);
}

[[kernel]] void viewport_reflection_lines(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const constant shader_reflection_lines& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const shader_view_camera view = settings.camera;
    const uint2 size = texture_extent(positions);
    const float4 world = positions.read(p);
    const auto stripe = [&]() {
        const auto phase = [&](const int2 pixel) {
            const float3 ray = viewport::view_ray(view, size, float2(pixel) + 0.5F).direction;
            const float3 direction = metal::reflect(ray, viewport::unit(clamped(normals, pixel).xyz));
            return metal::dot(direction, settings.axis.xyz) * settings.axis.w;
        };
        const float center = phase(int2(p));
        const float width = metal::abs(phase(int2(p) + int2(1, 0)) - center) + metal::abs(phase(int2(p) + int2(0, 1)) - center);
        const float softness = metal::max(settings.dark.w, metal::min(0.5F, width));
        const float mark = metal::smoothstep(0.25F - softness, 0.25F + softness, viewport::periodic_distance(center));
        return viewport::with_coverage(float4(metal::mix(settings.dark.rgb, settings.light.rgb, mark), settings.light.w), world.w);
    };
    output.write(world.w > 0.0F ? stripe() : float4(0.0F), p);
}
