#include "graphics/shading/grid.h"
#include "graphics/imaging/present/present.h"
#include "graphics/shading/color.h"
#include "graphics/shading/projections.h"
#include "graphics/shading/sampling.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Present_vertex {
    float4 position [[position]];
    float4 clip_position;
    float2 point;
};

struct Present_sheet {
    metal::interpolant<float2, metal::interpolation::perspective> point;
};

struct Present_clipped_sheet {
    metal::interpolant<float4, metal::interpolation::perspective> clip_position;
    metal::interpolant<float2, metal::interpolation::perspective> point;
};

struct Present_pixel {
    float4 color [[color(0)]];
    uint coverage [[sample_mask]];
};

struct Present_crop {
    float4 bounds;
    float2 middle;
    float2 normal;

    explicit Present_crop(constant Present_uniforms& uniforms)
        : bounds(uniforms.clip),
          middle(0.5F * (float2(uniforms.half_plane.start) + float2(uniforms.half_plane.end))),
          normal((float2(uniforms.half_plane.end) - float2(uniforms.half_plane.start)).yx * float2(1.0F, -1.0F)) {}

    auto distance(const float2 point) const -> float { return metal::dot(normal, point - middle); }

    auto overlaps(const float2 first, const float2 last) const -> bool {
        const float2 lo = metal::max(first, bounds.xy);
        const float2 hi = metal::min(last, bounds.zw);
        return metal::all(lo < hi) && distance(metal::select(lo, hi, normal >= 0.0F)) >= 0.0F;
    }

    auto contains(const float2 point) const -> bool {
        const float side = distance(point);
        const bool owns_edge = normal.x > 0.0F || (normal.x == 0.0F && normal.y >= 0.0F);
        const bool2 inside = (point >= bounds.xy || bounds.xy <= 0.0F) && (point < bounds.zw || bounds.zw >= 1.0F);
        return metal::all(inside) && (side > 0.0F || (side == 0.0F && owns_edge));
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

// --- [GEOMETRY]

auto cell_depths(const metal::texture2d<float, metal::access::read> depth, const uint2 grid, const uint2 cell, const bool flip) -> float4 {
    const uint2 extent = texture_extent(depth);
    const bool narrow = metal::all(metal::mulhi(grid, extent) == 0U);
    const auto texel = [&](const uint2 node) {
        const uint2 addressed = uint2(node.x, flip ? grid.y - node.y : node.y);
        const uint2 index = narrow ? (addressed * extent) / grid : uint2((ulong2(addressed) * ulong2(extent)) / ulong2(grid));
        return metal::min(index, extent - 1U);
    };
    const uint2 first = texel(cell);
    const uint2 last = texel(cell + 1U);
    const bool2 distinct = first != last;
    const float origin = depth.read(first).r;
    const float across = distinct.x ? depth.read(uint2(last.x, first.y)).r : origin;
    const float down = distinct.y ? depth.read(uint2(first.x, last.y)).r : origin;
    const float opposite = distinct.x && distinct.y ? depth.read(last).r : distinct.x ? across : down;
    return float4(origin, across, down, opposite);
}

auto quad_slot(const uint id) -> uint {
    const uint turn = id % 6U;
    return turn < 3U ? turn : 6U - turn;
}

auto slot_corner(const uint slot) -> bool2 { return bool2((uint2(slot) >> uint2(0U, 1U)) & 1U); }

auto sectioned(const float4 position, constant float4* const planes, const uint count) -> bool {
    return fold(0U, count, 1U, false, [&](const uint index, const bool) { return metal::dot(position, planes[index]) > 0.0F; }, [](const bool cut) { return !cut; });
}

template <typename Sheet, typename Color, typename... Held>
auto cropped(const thread Sheet& sheet, constant Present_uniforms& uniforms, const Color color, const Held... held) -> Present_pixel {
    const Present_crop crop(uniforms);
    const uint coverage = fold(0U, metal::get_num_samples(), 1U, 0U, [&](const uint index, const uint mask) {
        return mask | (uint(crop.contains(sheet.point.interpolate_at_sample(index)) && (... && held(index))) << index);
    });
    const auto shaded = [&] {
        const float2 point = sheet.point.interpolate_at_center();
        return color(float2(point.x, uniforms.flipped != 0U ? 1.0F - point.y : point.y));
    };
    return {coverage != 0U ? shaded() : float4(0.0F), coverage};
}

// --- [COLOR]

auto transfer_only(const metal_pixel_encoding stored) -> metal_pixel_encoding {
    return {transferred(stored.encoding) ? metal_display_encoding_srgb : metal_display_encoding_linear_srgb, stored.alpha};
}

auto rolled_highlights(const float3 light, const float source, const float peak) -> float3 {
#pragma METAL fp math_mode(safe)
    const float high = metal::max3(light.r, light.g, light.b);
    const float knee = peak * (peak / source);
    const auto shoulder = [&] {
        const float clipped = metal::min(high, source);
        const float rise = peak - knee;
        const float above = clipped - knee;
        const float remainder = (source - clipped) / (source - knee);
        const float output = metal::fma(above / metal::fma(remainder, rise, above), rise, knee);
        return high >= 1.0F ? (light / high) * output : light * (output / high);
    };
    return high > knee && peak > knee ? shoulder() : light;
}

auto mapped_color(const float4 linear, const Present_color color, const float opacity, const bool straight = false) -> float4 {
    const bool encode = transferred(color.destination.encoding);
    const float peak = color.destination_peak;
    const auto transform_light = [&](const float3 light) {
        const bool source_wide = wide_gamut(color.source.encoding);
        const bool target_wide = wide_gamut(color.destination.encoding);
        const float3 gamut = source_wide == target_wide ? light : source_wide ? display_p3_to_srgb * light : srgb_to_display_p3 * light;
        const float3 mapped = peak <= 0.0F ? gamut : color.source_peak > peak ? rolled_highlights(gamut, color.source_peak, peak) : metal::clamp(gamut, 0.0F, peak);
        return encode ? srgb_encoded(mapped) : mapped;
    };
    switch (color.destination.alpha) {
    case metal_pixel_alpha_premultiplied:
        return opacity * (peak > 0.0F || encode ? map_unpremultiplied(linear, transform_light) : float4(transform_light(linear.rgb), linear.a));
    case metal_pixel_alpha_straight:
        return float4(transform_light(straight ? linear.rgb : unpremultiply(linear).rgb), opacity * linear.a);
    case metal_pixel_alpha_opaque:
        return float4(transform_light(opacity * linear.rgb), 1.0F);
    }
}

auto converted(const float4 stored, const Present_color color) -> float4 {
    const auto transfer = transfer_only(color.source);
    const bool straight = transfer.alpha == metal_pixel_alpha_straight && color.destination.alpha == metal_pixel_alpha_straight;
    const bool identity =
        color.source.encoding == color.destination.encoding && color.source.alpha == color.destination.alpha && color.destination.alpha != metal_pixel_alpha_opaque && color.destination_peak <= 0.0F;
    const auto convert = [&] {
        const float4 linear = straight ? float4(display_decoded(stored.rgb, transfer.encoding), stored.a) : display_decoded(stored, transfer);
        return mapped_color(linear, color, 1.0F, straight);
    };
    return identity ? stored : convert();
}

// --- [TEXTURE_ACCESS]

template <typename Decode>
auto sample_image(const metal::texture2d<float> source, const float2 at, const bool software, const Decode decode) -> float4 {
    constexpr metal::sampler linear(metal::filter::linear, metal::address::clamp_to_edge);
    return software ? bilinear(source, at * float2(texture_extent(source)), metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp, float2(0.0F), decode)
                    : decode(source.sample(linear, at, metal::level(0.0F)));
}

auto sample_image(const metal::texture2d<float> source, const float2 at, constant Present_uniforms& uniforms) -> float4 {
    return uniforms.opacity > 0.0F ? sample_image(source, at, uniforms.software_linear != 0U, [](const float4 pixel) { return pixel; }) * uniforms.opacity : float4(0.0F);
}

auto sample_image(const metal::texture2d<float> source, const float2 at, constant Present_uniforms& uniforms, constant Present_color& color) -> float4 {
    const auto shown = [&] {
        const auto transfer = transfer_only(color.source);
        const bool texels = uniforms.software_linear != 0U || transferred(transfer.encoding) || transfer.alpha == metal_pixel_alpha_straight;
        return mapped_color(sample_image(source, at, texels, [transfer](const float4 stored) { return display_decoded(stored, transfer); }), color, uniforms.opacity);
    };
    return uniforms.opacity > 0.0F ? shown() : float4(0.0F, 0.0F, 0.0F, float(color.destination.alpha == metal_pixel_alpha_opaque));
}

template <typename Target, typename Source, typename Map, typename... Slice>
void transfer_pixel(const Target output, const Source source, const uint2 position, const Map map, const Slice... slice) {
    const uint2 extent = metal::min(texture_extent(output), texture_extent(source));
    const bool covered = metal::all(position < extent) && (... && (slice < metal::min(source.get_array_size(), output.get_array_size())));
    each(0U, uint(covered), 1U, [&](const uint) { output.write(map(source.read(position, slice...)), position, slice...); });
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [PRESENTATION]

[[vertex]] Present_vertex present_vertex(const uint id [[vertex_id]]) {
    const float2 corner = float2((id << 1U) & 2U, id & 2U);
    const float4 clip(metal::fma(corner, float2(2.0F, -2.0F), float2(-1.0F, 1.0F)), 0.0F, 1.0F);
    return {clip, clip, corner};
}

[[vertex]] Present_vertex present_placed_vertex(constant float4& destination [[buffer(1)]], const uint id [[vertex_id]]) {
    const bool2 corner = slot_corner(quad_slot(id));
    const float4 clip(metal::select(destination.xy, destination.zw, corner), 0.0F, 1.0F);
    return {clip, clip, float2(corner)};
}

[[vertex]] Present_vertex present_projected_vertex(
    constant Present_projected_uniforms& uniforms [[buffer(0)]], metal::texture2d<float, metal::access::read> depth [[texture(0)]], const uint id [[vertex_id]]) {
    const bool conformed = uniforms.worn != 0U;
    const uint2 declared = conformed ? uint2(uniforms.columns, uniforms.rows) : uint2(1U);
    const uint2 grid = metal::max(declared, 1U);
    const uint cell = id / 6U;
    const uint2 origin = uint2(cell % grid.x, cell / grid.x);
    const Present_crop crop(uniforms.presentation);
    const float2 low = float2(origin) / float2(grid);
    const float2 high = float2(origin + 1U) / float2(grid);
    const uint index = quad_slot(id);
    const auto corner = [&](const uint slot) { return metal::select(low, high, slot_corner(slot)); };
    const float4 outside(0.0F, 0.0F, 2.0F, 1.0F);
    const auto projected = [&] {
        const float4 distances = conformed ? cell_depths(depth, grid, origin, uniforms.presentation.flipped != 0U) : float4(uniforms.sheet_depth);
        const auto connected = [&] {
            const float2 least = metal::min(distances.xy, distances.zw);
            const float2 most = metal::max(distances.xy, distances.zw);
            const float span = metal::max(most.x, most.y) - metal::min(least.x, least.y);
            return metal::all(distances > 0.0F && distances < depth_background_limit) && span <= uniforms.silhouette_threshold;
        };
        const auto placed = [&] {
            const metal_projection_parameters lens = uniforms.camera.lens;
            const auto to_clip = transform(uniforms.world_to_clip);
            const auto project = [&](const uint slot) { return to_clip * float4(world_point(uniforms.camera, corner(slot) * extent_of(lens), distances[slot]), 1.0F); };
            const float4 clip = project(index);
            const bool bounded = distorting(lens) || lens.kind == metal_projection_code_equidistant || lens.kind == metal_projection_code_equisolid || lens.kind == metal_projection_code_panini;
            const uint tip = id % 6U < 3U ? 0U : 3U;
            const bool visible = present(clip) && (!bounded || ((index == tip || present(project(tip))) && (index == 1U || present(project(1U))) && (index == 2U || present(project(2U)))));
            return visible ? clip : outside;
        };
        return (conformed ? connected() : uniforms.sheet_depth > 0.0F && metal::isfinite(uniforms.sheet_depth)) ? placed() : outside;
    };
    const bool covered = metal::all(origin < declared) && crop.overlaps(low, high);
    const float4 clip = covered ? projected() : outside;
    return {clip, clip, corner(index)};
}

[[fragment]] Present_pixel present_fragment(const Present_sheet in [[stage_in]], const metal::texture2d<float> source [[texture(0)]], constant Present_uniforms& uniforms [[buffer(0)]]) {
    return cropped(in, uniforms, [&](const float2 at) { return sample_image(source, at, uniforms); });
}

[[fragment]] Present_pixel present_projected_fragment(
    const Present_sheet in [[stage_in]], const metal::texture2d<float> source [[texture(0)]], constant Present_projected_uniforms& uniforms [[buffer(0)]]) {
    return cropped(in, uniforms.presentation, [&](const float2 at) { return sample_image(source, at, uniforms.presentation); });
}

[[fragment]] Present_pixel present_color_fragment(
    const Present_sheet in [[stage_in]], const metal::texture2d<float> source [[texture(0)]], constant Present_uniforms& uniforms [[buffer(0)]], constant Present_color& color [[buffer(1)]]) {
    return cropped(in, uniforms, [&](const float2 at) { return sample_image(source, at, uniforms, color); });
}

[[fragment]] Present_pixel present_projected_color_fragment(const Present_sheet in [[stage_in]],
    const metal::texture2d<float> source [[texture(0)]],
    constant Present_projected_uniforms& uniforms [[buffer(0)]],
    constant Present_color& color [[buffer(1)]]) {
    return cropped(in, uniforms.presentation, [&](const float2 at) { return sample_image(source, at, uniforms.presentation, color); });
}

[[fragment]] Present_pixel present_projected_clipped_fragment(const Present_clipped_sheet in [[stage_in]],
    const metal::texture2d<float> source [[texture(0)]],
    constant Present_projected_uniforms& uniforms [[buffer(0)]],
    constant float4* planes [[buffer(2)]],
    constant uint& count [[buffer(3)]]) {
    return cropped(
        in,
        uniforms.presentation,
        [&](const float2 at) { return sample_image(source, at, uniforms.presentation); },
        [&](const uint index) { return !sectioned(in.clip_position.interpolate_at_sample(index), planes, count); });
}

[[fragment]] Present_pixel present_projected_clipped_color_fragment(const Present_clipped_sheet in [[stage_in]],
    const metal::texture2d<float> source [[texture(0)]],
    constant Present_projected_uniforms& uniforms [[buffer(0)]],
    constant Present_color& color [[buffer(1)]],
    constant float4* planes [[buffer(2)]],
    constant uint& count [[buffer(3)]]) {
    return cropped(
        in,
        uniforms.presentation,
        [&](const float2 at) { return sample_image(source, at, uniforms.presentation, color); },
        [&](const uint index) { return !sectioned(in.clip_position.interpolate_at_sample(index), planes, count); });
}

// --- [PIXEL_TRANSFER]

[[kernel]] void present_copy(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> source [[texture(1)]]) {
    transfer_pixel(output, source, grid_position(), [](const float4 pixel) { return pixel; });
}

[[kernel]] void present_copy_array(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::read> source [[texture(1)]]) {
    const uint3 position = grid_index();
    transfer_pixel(output, source, position.xy, [](const float4 pixel) { return pixel; }, position.z);
}

[[kernel]] void present_convert(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> source [[texture(1)]], constant Present_color& color [[buffer(0)]]) {
    transfer_pixel(output, source, grid_position(), [&](const float4 pixel) { return converted(pixel, color); });
}

[[kernel]] void present_convert_array(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::read> source [[texture(1)]],
    constant Present_color& color [[buffer(0)]]) {
    const uint3 position = grid_index();
    transfer_pixel(output, source, position.xy, [&](const float4 pixel) { return converted(pixel, color); }, position.z);
}

[[stitchable]] auto pixel_conversion(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 { return converted(color, parameters_of<Present_color>(step)); }

// --- [GEOMETRY_BUFFERS]

[[stitchable]] auto world_position(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const auto placed = [&] {
        const auto parameters = parameters_of<World_position_parameters>(step);
        const float3 point = world_point(parameters.camera, shading::sample_position(position), color.r);
        const float3 world = (transform(parameters.axes) * float4(point, 1.0F)).xyz;
        return present(world) ? float4(world, 1.0F) : float4(0.0F);
    };
    return surface_depth(color.r) ? placed() : float4(0.0F);
}

[[stitchable]] auto reciprocal(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return float4(float3(1.0F / color.r), 1.0F); }

[[kernel]] void depth_meters(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> distances [[texture(1)]], constant Depth_meters& parameters [[buffer(0)]]) {
    transfer_pixel(output, distances, grid_position(), [&](const float4 pixel) { return float4(float3(surface_depth(pixel.r) ? pixel.r * parameters.meters : INFINITY), 1.0F); });
}

[[kernel]] void unit_normals(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> sums [[texture(1)]]) {
    transfer_pixel(output, sums, grid_position(), [](const float4 pixel) {
        const float3 magnitude = metal::abs(pixel.rgb);
        const float scale = metal::max3(magnitude.x, magnitude.y, magnitude.z);
        const auto normal = [&] { return metal::normalize(metal::precise::ldexp(pixel.rgb, int3(-metal::precise::ilogb(scale)))); };
        return float4(scale > 0.0F && present(pixel.rgb) ? normal() : float3(0.0F), 1.0F);
    });
}
