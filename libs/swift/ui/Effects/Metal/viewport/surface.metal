#include "graphics/effects/viewport.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/lines.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/textures.h"
#include "graphics/viewport/view.h"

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
    const viewport_plane grid = settings.plane;
    const float finest = metal::max(settings.spacing, 1e-6F);
    const float subdivisions = metal::max(settings.subdivisions, 2.0F);
    const float4 surface = positions.read(p);
    const auto ray_at = [&](const float2 offset) { return view.ray(shading::sample_position(p) + offset); };
    const shading::Ray_segment center = ray_at(0.0F);
    const float distance = grid.hit(center);
    const bool intersects = distance > 0.0F && distance < settings.reach;
    const float3 point = intersects ? center.origin + center.direction * distance : float3(grid.origin);
    const bool visible = intersects && view.distance(point) <= view.distance(surface);
    const auto mark = [&]() {
        const float2 center_uv = grid.place(point);
        const auto difference = [&](const float2 axis) {
            const auto delta = [&](const shading::Ray_segment ray, const float travel) { return metal::abs(grid.place(ray.origin + ray.direction * travel) - center_uv); };
            const auto reverse = [&] {
                const auto ray = ray_at(-axis);
                const float travel = grid.hit(ray);
                return travel > 0.0F && metal::isfinite(travel) ? delta(ray, travel) : float2(0.0F);
            };
            const auto ray = ray_at(axis);
            const float travel = grid.hit(ray);
            return travel > 0.0F && metal::isfinite(travel) ? delta(ray, travel) : reverse();
        };
        const float2 footprint = difference(float2(1.0F, 0.0F)) + difference(float2(0.0F, 1.0F));
        const float ratio = metal::max(metal::max(footprint.x, footprint.y) * 4.0F / finest, 1.0F);
        const float stride = metal::fast::log2(subdivisions);
        const float hierarchy = metal::fast::log2(ratio) / stride;
        const float spacing = finest * metal::fast::exp2(metal::floor(hierarchy) * stride);
        const auto tier = [&](const float interval, const float width) {
            const float2 delta = center_uv / interval;
            return metal::max(outline_coverage(shading::periodic_distance(delta.x) * interval, width * footprint.x, footprint.x),
                outline_coverage(shading::periodic_distance(delta.y) * interval, width * footprint.y, footprint.y));
        };
        const float level = metal::smoothstep(0.0F, 1.0F, metal::fract(hierarchy));
        const float width = settings.major_width;
        const float major_spacing = spacing * subdivisions;
        const auto crossfade = [&](const float interval, const float line_width) { return metal::mix(tier(interval, line_width), tier(interval * subdivisions, line_width), level); };
        const float fade = 1.0F - metal::smoothstep(0.4F * settings.reach, settings.reach, distance);
        const float4 lines =
            blend_normal_premul(shading::with_coverage(settings.minor, crossfade(spacing, settings.minor_width)), shading::with_coverage(settings.major, crossfade(major_spacing, width)));
        const float4 x_axis = shading::with_coverage(settings.horizontal, outline_coverage(metal::abs(center_uv.y), width * footprint.y, footprint.y));
        const float4 y_axis = shading::with_coverage(settings.vertical, outline_coverage(metal::abs(center_uv.x), width * footprint.x, footprint.x));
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
