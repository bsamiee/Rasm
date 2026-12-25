#include "graphics/effects/viewport_operations.h"
#include "graphics/shading/blend.h"
#include "graphics/shading/lines.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/perceptual.h"
#include "graphics/shading/sampling.h"

// --- [VALUES] --------------------------------------------------------------------------

constant bool labeled_isolines [[function_constant(0)]];
constant bool print_dots [[function_constant(1)]];

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void viewport_surface_print(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const metal::texture2d<float, metal::access::read> shade [[texture(3)]],
    const constant shader_surface_print& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const auto mark = print_dots ? metal_surface_mark_code_dots : metal_surface_mark_code_hatch;
    const auto light = [&] { return straight_luma(shade.read(p)); };
    const float2 tone = print_dots ? float2(metal::max(settings.contrast, 0.0F), metal::clamp(settings.maximum_radius, 0.0F, M_SQRT1_2_F))
                                   : float2(metal::clamp(settings.wobble, 0.0F, 0.45F), metal::saturate(settings.cross_threshold));
    const float4 style(metal::max(settings.spacing, 1.0F), settings.angle, tone);
    const float2 cross(metal::clamp(settings.line_share, 0.0F, 0.5F), metal::max(settings.cross_softness, 0.0F));
    output.write(shading::surface_print<metal_hatch_filter_code_stroke>(positions, normals, p, light, true, mark, style, cross, settings.paper, settings.ink, settings.projection), p);
}

[[kernel]] void viewport_reference_grid(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const constant shader_reference_grid& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const shader_view_camera view = settings.camera;
    const shader_view_plane grid = settings.plane;
    const float unit = metal::max(settings.unit, 1e-6F);
    const float subdivisions = float(metal::max(settings.subdivisions, 2U));
    const float line_width = metal::max(settings.line_width, 0.0F);
    const float reach = metal::max(settings.fade_distance, 1e-4F);
    const float4 surface = positions.read(p);
    const uint2 size = texture_extent(positions);
    const auto ray_at = [&](const float2 offset) { return viewport::view_ray(view, size, shading::sample_position(p) + offset); };
    const shading::Ray_segment center = ray_at(0.0F);
    const float distance = viewport::plane_hit(grid, center);
    const bool intersects = distance > 0.0F && distance < reach;
    const float3 point = intersects ? center.origin + center.direction * distance : grid.origin;
    const bool visible = intersects && viewport::view_depth(view, point) <= viewport::positive_depth(view, surface);
    const auto mark = [&]() {
        const float2 center_uv = viewport::plane_uv(grid, point);
        const auto difference = [&](const float2 axis) {
            const auto delta = [&](const shading::Ray_segment ray, const float travel) { return metal::abs(viewport::plane_uv(grid, ray.origin + ray.direction * travel) - center_uv); };
            const auto reverse = [&] {
                const auto ray = ray_at(-axis);
                const float travel = viewport::plane_hit(grid, ray);
                return travel > 0.0F && metal::isfinite(travel) ? delta(ray, travel) : float2(0.0F);
            };
            const auto ray = ray_at(axis);
            const float travel = viewport::plane_hit(grid, ray);
            return travel > 0.0F && metal::isfinite(travel) ? delta(ray, travel) : reverse();
        };
        const float2 footprint = difference(float2(1.0F, 0.0F)) + difference(float2(0.0F, 1.0F));
        const float ratio = metal::max(metal::max(footprint.x, footprint.y) * 4.0F / unit, 1.0F);
        const float stride = metal::fast::log2(subdivisions);
        const float hierarchy = metal::fast::log2(ratio) / stride;
        const float spacing = unit * metal::fast::exp2(metal::floor(hierarchy) * stride);
        const auto tier = [&](const float interval, const float width) {
            const float2 delta = center_uv / interval;
            return metal::max(
                shading::line_coverage(shading::periodic_distance(delta.x) * interval, footprint.x, width), shading::line_coverage(shading::periodic_distance(delta.y) * interval, footprint.y, width));
        };
        const float level = metal::smoothstep(0.0F, 1.0F, metal::fract(hierarchy));
        const float width = line_width * metal::max(settings.major_width_scale, 0.0F);
        const float major_spacing = spacing * subdivisions;
        const auto crossfade = [&](const float interval, const float across) {
            const float low = tier(interval, across);
            return level > 0.0F ? metal::mix(low, tier(interval * subdivisions, line_width), level) : low;
        };
        const float fade = 1.0F - metal::smoothstep(0.4F * reach, reach, distance);
        const float4 lines = blend_normal_premul(shading::with_coverage(settings.minor, crossfade(spacing, line_width)), shading::with_coverage(settings.major, crossfade(major_spacing, width)));
        const float4 x_axis = shading::with_coverage(settings.horizontal, shading::line_coverage(metal::abs(center_uv.y), footprint.y, width));
        const float4 y_axis = shading::with_coverage(settings.vertical, shading::line_coverage(metal::abs(center_uv.x), footprint.x, width));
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
    const int2 extent = int2(texture_extent(scalar));
    const auto scalar_at = [&](const int2 offset) {
        const int2 point = int2(p) + offset;
        return metal::all(point >= 0 && point < extent) ? float2(scalar.read(uint2(point))[settings.channel], 1.0F) : float2(0.0F);
    };
    const auto gap = [&] { return labeled_isolines ? label_mask.read(p).r : 0.0F; };
    const float line_width = metal::max(settings.line_width, 0.0F);
    const float4 style(metal::max(settings.interval, 1e-6F), float(metal::max(settings.index_every, 1U)), line_width, metal::saturate(settings.fill));
    const float2 range(settings.range.x, metal::max(settings.range.y, settings.range.x + 1e-6F));
    output.write(shading::isoline_band(scalar_at, ramp, style, range, settings.origin, line_width * metal::max(settings.index_width_scale, 0.0F), settings.ink, gap), p);
}

[[kernel]] void viewport_matcap_shade(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const metal::texture2d<float, metal::access::sample> material [[texture(3)]],
    const metal::texture2d<float, metal::access::read> object_tint [[texture(4)]],
    const constant shader_material_capture& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    constexpr metal::sampler smooth_sample(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const shader_view_camera view = settings.camera;
    const uint2 size = texture_extent(positions);
    const float4 world = positions.read(p);
    const auto shade = [&]() {
        const float3 gaze = -viewport::view_ray(view, size, shading::sample_position(p)).direction;
        const float3 right = shading::unit(viewport::unproject(view, size, float3(float(size.x), 0.0F, 0.0F)) - viewport::unproject(view, size, float3(0.0F)));
        const float3 tangent = shading::unit(right - gaze * metal::dot(right, gaze));
        const float3 normal = shading::unit(normals.read(p).xyz);
        const float2 normal_xy = rotation(settings.rotation) * float2(metal::dot(normal, tangent), -metal::dot(normal, metal::cross(gaze, tangent)));
        return material.sample(smooth_sample, 0.5F * normal_xy + 0.5F) * object_tint.read(p) * metal::saturate(world.w);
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
    const float bands = float(metal::max(settings.bands, 2U));
    const float lower = settings.range.x;
    const float span = metal::max(settings.range.y - lower, 1e-6F);
    const float3 axis = settings.axis;
    const float3 north = settings.north;
    const float3 east = metal::cross(axis, north);
    const bool heading = settings.measure == shader_angle_measure_aspect;
    const bool draft = settings.measure == shader_angle_measure_draft;
    const auto measure = [&](const uint2 at, const float3 center) {
        const float3 original = shading::unit(normals.read(at).xyz);
        const auto face = [&]() {
            const float3 derived = shading::unit(metal::cross(shading::surface_delta(positions, at, center, int2(1, 0)), shading::surface_delta(positions, at, center, int2(0, 1))));
            return metal::length_squared(derived) < 0.5F ? original : metal::dot(original, derived) < 0.0F ? -derived : derived;
        };
        const float3 normal = settings.faceted != 0U ? face() : original;
        const float cosine = metal::dot(normal, axis);
        const auto aspect = [&]() {
            const float2 direction(metal::dot(normal, north), metal::dot(normal, east));
            return metal::length_squared(direction) > FLT_EPSILON * FLT_EPSILON ? math_tau * metal::fract(metal::precise::atan2(direction.y, direction.x) / math_tau) : 0.0F;
        };
        const auto inclination = [&]() {
            const float sine = metal::length(metal::cross(normal, axis));
            const float2 rise = draft ? float2(cosine, sine) : float2(sine, cosine);
            return sine > 0.0F || cosine != 0.0F ? metal::precise::atan2(rise.x, rise.y) : (draft ? 0.0F : M_PI_2_F);
        };
        return heading ? aspect() : inclination();
    };
    const auto shade = [&]() {
        const float angle = measure(p, world.xyz);
        const auto adjacent = [&](const uint2 direction) {
            const uint2 index = metal::min(p + direction, size - 1U);
            const float4 neighbor = positions.read(index);
            const auto difference = [&]() {
                const float delta = metal::abs(measure(index, neighbor.xyz) - angle);
                return heading ? metal::min(delta, math_tau - delta) : delta;
            };
            return neighbor.w > 0.0F ? difference() : 0.0F;
        };
        const float slope = (adjacent(uint2(1U, 0U)) + adjacent(uint2(0U, 1U))) / span;
        const float level = metal::saturate((angle - lower) / span) * bands;
        const float index = metal::floor(level + 0.5F);
        const float edge = metal::clamp(slope * bands, 1e-5F, 0.5F);
        const float band = metal::clamp(index - 1.0F + metal::smoothstep(-edge, edge, level - index), 0.0F, bands - 1.0F);
        return shading::with_coverage(ramp_sample(ramp, 0U, ramp.get_width(), 0.0F, band / (bands - 1.0F)), world.w * metal::saturate(settings.opacity));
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
        const float3 incoming = -viewport::view_ray(settings.camera, texture_extent(positions), shading::sample_position(p)).direction;
        const float3 normal = shading::unit(normals.read(p).xyz);
        const float3 light = settings.light;
        const float4 material = unpremultiply(object.read(p));
        const float3 tint = metal::max(oklab_to_rgb(metal::mix(rgb_to_oklab(settings.cool), rgb_to_oklab(settings.warm), 0.5F + 0.5F * metal::dot(normal, light))), 0.0F);
        const float highlight = metal::max(settings.highlight, 0.0F) * metal::fast::powr(metal::saturate(metal::dot(normal, shading::unit(light + incoming))), metal::max(settings.shininess, 1.0F));
        return shading::with_coverage(float4(metal::mix(tint, tint * material.rgb, metal::saturate(settings.material_influence)) + highlight, material.a), world.w);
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
        const auto phase = [&](const uint2 pixel) {
            const float3 ray = viewport::view_ray(view, size, float2(pixel) + 0.5F).direction;
            const float3 direction = metal::reflect(ray, shading::unit(normals.read(pixel).xyz));
            return metal::dot(direction, settings.axis) * float(metal::max(settings.cycles, 1U));
        };
        const float center = phase(p);
        const auto adjacent = [&](const int2 direction) {
            const int2 next = int2(p) + direction;
            const int2 previous = int2(p) - direction;
            const auto covered = [&](const int2 at) { return metal::all(at >= 0 && at < int2(size)) && positions.read(uint2(at)).w > 0.0F; };
            return covered(next) ? phase(uint2(next)) : covered(previous) ? phase(uint2(previous)) : center;
        };
        const float footprint = metal::abs(adjacent(int2(1, 0)) - center) + metal::abs(adjacent(int2(0, 1)) - center);
        const float width = metal::max(2.0F * metal::clamp(settings.softness, 0.0F, 0.5F), footprint);
        const float cycle = metal::fract(center + 0.25F);
        const auto filtered = [&] {
            const auto residual = [](const float edge) {
                const float t = metal::fract(edge);
                return -0.5F * metal::min(t, 1.0F - t);
            };
            const float span = metal::fract(0.5F * width);
            return metal::saturate(0.5F + (residual(cycle + span) - residual(cycle - span)) / width);
        };
        const float mark = width > FLT_EPSILON ? filtered() : metal::step(0.5F, cycle);
        return shading::with_coverage(float4(metal::mix(settings.dark, settings.light, mark), metal::saturate(settings.opacity)), world.w);
    };
    output.write(world.w > 0.0F ? stripe() : float4(0.0F), p);
}
