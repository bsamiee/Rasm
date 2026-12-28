#include "graphics/effects/viewport_operations.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/fields/lines.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/color/perceptual.h"
#include "graphics/shading/textures.h"

// --- [VALUES] --------------------------------------------------------------------------

constant bool labeled_isolines [[function_constant(0)]];
constant bool print_dots [[function_constant(1)]];

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void viewport_surface_print(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const metal::texture2d<float, metal::access::read> shade [[texture(3)]],
    const constant metal_surface_marks& marks [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const auto mark = print_dots ? metal_surface_mark_code_dots : metal_surface_mark_code_hatch;
    const auto light = [&] { return straight_luma(shade.read(p)); };
    output.write(shading::surface_print<metal_hatch_filter_code_stroke>(positions, normals, p, light, true, mark, marks), p);
}

[[kernel]] void viewport_reference_grid(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const constant shader_reference_grid& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const viewport::View view = viewport::View::from(settings.camera);
    const shader_view_plane grid = settings.plane;
    const float finest = metal::max(settings.spacing, 1e-6F);
    const float subdivisions = metal::max(settings.subdivisions, 2.0F);
    const float4 surface = positions.read(p);
    const auto ray_at = [&](const float2 offset) { return view.ray(shading::sample_position(p) + offset); };
    const shading::Ray_segment center = ray_at(0.0F);
    const float distance = viewport::plane_hit(grid, center);
    const bool intersects = distance > 0.0F && distance < settings.reach;
    const float3 point = intersects ? center.origin + center.direction * distance : grid.origin;
    const bool visible = intersects && view.distance(point) <= view.distance(surface);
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
        const float ratio = metal::max(metal::max(footprint.x, footprint.y) * 4.0F / finest, 1.0F);
        const float stride = metal::fast::log2(subdivisions);
        const float hierarchy = metal::fast::log2(ratio) / stride;
        const float spacing = finest * metal::fast::exp2(metal::floor(hierarchy) * stride);
        const auto tier = [&](const float interval, const float width) {
            const float2 delta = center_uv / interval;
            return metal::max(
                shading::line_coverage(shading::periodic_distance(delta.x) * interval, footprint.x, width), shading::line_coverage(shading::periodic_distance(delta.y) * interval, footprint.y, width));
        };
        const float level = metal::smoothstep(0.0F, 1.0F, metal::fract(hierarchy));
        const float width = settings.major_width;
        const float major_spacing = spacing * subdivisions;
        const auto crossfade = [&](const float interval, const float line_width) { return metal::mix(tier(interval, line_width), tier(interval * subdivisions, line_width), level); };
        const float fade = 1.0F - metal::smoothstep(0.4F * settings.reach, settings.reach, distance);
        const float4 lines =
            blend_normal_premul(shading::with_coverage(settings.minor, crossfade(spacing, settings.minor_width)), shading::with_coverage(settings.major, crossfade(major_spacing, width)));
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
    output.write(shading::isoline_band(scalar_at, ramp, settings.lines, gap), p);
}

[[kernel]] void viewport_matcap_shade(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const metal::texture2d<float, metal::access::sample> material [[texture(3)]],
    const metal::texture2d<float, metal::access::read> object_tint [[texture(4)]],
    const constant shader_material_capture& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    constexpr metal::sampler smooth_sample(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const viewport::View view = viewport::View::from(settings.camera);
    const float4 world = positions.read(p);
    const auto shade = [&]() {
        const float3 gaze = -view.ray(shading::sample_position(p)).direction;
        const float3 tangent = safe_normalize(view.right - gaze * metal::dot(view.right, gaze));
        const float3 normal = safe_normalize(normals.read(p).xyz);
        const float2 normal_xy = rotation(settings.rotation) * float2(metal::dot(normal, tangent), -metal::dot(normal, metal::cross(gaze, tangent)));
        return material.sample(smooth_sample, 0.5F * normal_xy + 0.5F) * object_tint.read(p) * metal::saturate(world.w);
    };
    output.write(world.w > 0.0F ? shade() : float4(0.0F), p);
}

[[kernel]] void viewport_surface_angle(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const constant shader_surface_angle& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const float4 world = positions.read(p);
    const auto measured = [&] {
        const float3 drawn = safe_normalize(normals.read(p).xyz);
        const auto faced = [&] {
            const float3 across = shading::surface_delta(positions, p, world.xyz, int2(1, 0));
            const float3 derived = safe_normalize(metal::cross(across, shading::surface_delta(positions, p, world.xyz, int2(0, 1))));
            return metal::any(derived != 0.0F) ? metal::copysign(1.0F, metal::dot(drawn, derived)) * derived : drawn;
        };
        const float3 normal = settings.faceted != 0U ? faced() : drawn;
        const bool around = metal::any(settings.north != 0.0F);
        const float2 inclined(metal::dot(normal, settings.axis), metal::length(metal::cross(normal, settings.axis)));
        const float2 turned(metal::dot(normal, settings.north), metal::dot(normal, metal::cross(settings.axis, settings.north)));
        const float2 direction = metal::select(inclined, turned, around);
        const float angle = metal::precise::atan2(direction.y, direction.x);
        const bool defined = metal::length_squared(direction) > FLT_EPSILON * FLT_EPSILON;
        return around ? math_tau * metal::fract(metal::select(0.0F, angle, defined) / math_tau) : settings.offset + settings.sense * metal::select(M_PI_2_F, angle, defined);
    };
    output.write(world.w > 0.0F ? float4(measured(), world.w, 0.0F, 0.0F) : float4(0.0F), p);
}

[[kernel]] void viewport_angle_bands(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> angles [[texture(1)]],
    const metal::texture2d<float, metal::access::read> ramp [[texture(2)]],
    const constant shader_angle_bands& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const float2 center = angles.read(p).xy;
    const auto adjacent = [&](const int2 offset) {
        const float2 neighbor = clamped(angles, int2(p), offset).xy;
        const float turn = metal::abs(neighbor.x - center.x);
        return metal::select(0.0F, metal::min(turn, settings.period - turn), neighbor.y > 0.0F);
    };
    const float bands = metal::max(settings.bands, 2.0F);
    const float scale = bands / metal::max(settings.upper - settings.lower, 1e-6F);
    const float level = metal::clamp((center.x - settings.lower) * scale, 0.0F, bands);
    const float edge = metal::clamp((adjacent(int2(1, 0)) + adjacent(int2(0, 1))) * scale, 1e-5F, 0.5F);
    const float nearest = metal::floor(level + 0.5F);
    const float band = metal::clamp(nearest - 1.0F + metal::smoothstep(-edge, edge, level - nearest), 0.0F, bands - 1.0F);
    output.write(center.y > 0.0F ? shading::with_coverage(ramp_sample(ramp, 0U, ramp.get_width(), 0.0F, band / (bands - 1.0F)), center.y * settings.opacity) : float4(0.0F), p);
}

[[kernel]] void viewport_cool_warm_shade(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const metal::texture2d<float, metal::access::read> object [[texture(3)]],
    const constant shader_cool_warm& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const float4 world = positions.read(p);
    const auto shade = [&]() {
        const float3 incoming = -viewport::View::from(settings.camera).ray(shading::sample_position(p)).direction;
        const float3 normal = safe_normalize(normals.read(p).xyz);
        const float4 material = unpremultiply(object.read(p));
        const float3 tint = metal::max(oklab_to_rgb(metal::mix(rgb_to_oklab(settings.cool), rgb_to_oklab(settings.warm), 0.5F + 0.5F * metal::dot(normal, settings.light))), 0.0F);
        const float highlight = settings.highlight * metal::fast::powr(metal::saturate(metal::dot(normal, safe_normalize(settings.light + incoming))), metal::max(settings.shininess, 1.0F));
        return shading::with_coverage(float4(metal::mix(tint, tint * material.rgb, settings.material) + highlight, material.a), world.w);
    };
    output.write(world.w > 0.0F ? shade() : float4(0.0F), p);
}

[[kernel]] void viewport_reflection_lines(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const constant shader_reflection_lines& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const viewport::View view = viewport::View::from(settings.camera);
    const uint2 size = texture_extent(positions);
    const float4 world = positions.read(p);
    const auto stripe = [&]() {
        const auto phase = [&](const uint2 pixel) {
            const float3 ray = view.ray(shading::sample_position(pixel)).direction;
            const float3 direction = metal::reflect(ray, safe_normalize(normals.read(pixel).xyz));
            return metal::dot(direction, settings.axis) * settings.cycles;
        };
        const float center = phase(p);
        const auto adjacent = [&](const int2 direction) {
            const int2 next = int2(p) + direction;
            const int2 previous = int2(p) - direction;
            const auto covered = [&](const int2 at) { return metal::all(at >= 0 && at < int2(size)) && positions.read(uint2(at)).w > 0.0F; };
            return covered(next) ? phase(uint2(next)) : covered(previous) ? phase(uint2(previous)) : center;
        };
        const float footprint = metal::abs(adjacent(int2(1, 0)) - center) + metal::abs(adjacent(int2(0, 1)) - center);
        const float mark = shading::strip_coverage(center - 0.5F, metal::max(2.0F * settings.softness, footprint), 0.5F);
        return shading::with_coverage(float4(metal::mix(settings.dark, settings.light, mark), settings.opacity), world.w);
    };
    output.write(world.w > 0.0F ? stripe() : float4(0.0F), p);
}
