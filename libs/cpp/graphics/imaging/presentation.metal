#include "graphics/shading/camera.h"
#include "graphics/shading/color/perceptual.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"
#include "presentation.h"

// --- [VALUES] --------------------------------------------------------------------------

constant uint stated_alpha [[function_constant(present_constant_alpha)]];

// --- [TYPES] ---------------------------------------------------------------------------

struct Present_vertex {
    float4 position [[position]];
    float4 clip_position;
    float2 point;
};

struct Present_sheet {
    float4 position [[position]];
    metal::interpolant<float2, metal::interpolation::perspective> point;
};

struct Present_sectioned_sheet {
    float4 position [[position]];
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
        const uint2 stored(node.x, flip ? grid.y - node.y : node.y);
        return metal::min(narrow ? stored * extent / grid : uint2(ulong2(stored) * ulong2(extent) / ulong2(grid)), extent - 1U);
    };
    const uint4 span(texel(cell), texel(cell + 1U));
    return float4(depth.read(span.xy).r, depth.read(span.zy).r, depth.read(span.xw).r, depth.read(span.zw).r);
}

auto quad_slot(const uint id) -> uint {
    const uint turn = id % 6U;
    return turn < 3U ? turn : 6U - turn;
}

auto slot_corner(const uint slot) -> bool2 { return bool2((uint2(slot) >> uint2(0U, 1U)) & 1U); }

auto sectioned(const float4 position, constant float4* const planes, const uint count) -> bool {
    return fold(Steps<present_most_sections>(count), false, [&](const uint index, const bool) { return metal::dot(position, planes[index]) > 0.0F; }, [](const bool cut) { return !cut; });
}

// --- [COLOR]

auto transfer_only(const metal_pixel_encoding stored) -> metal_pixel_encoding {
    return {transferred(stored.encoding) ? metal_display_encoding_srgb : metal_display_encoding_linear_srgb, stored.alpha};
}

auto rolled_off(const float3 light, const float source, const float peak) -> float3 {
#pragma METAL fp math_mode(safe)
    const float share = peak / source;
    const float knee = peak * share;
    const float high = metal::max3(light.r, light.g, light.b);
    const float above = metal::min(high, source) - knee;
    return high > knee ? (light / high) * (knee + above / (1.0F + above / (peak - knee * share))) : light;
}

auto signal_of(const float3 light, const Present_color color) -> float3 {
    const float peak = color.peak();
    const auto fitted = [&] {
        const float3 finite = metal::min(light, FLT_MAX);
        const float3 rolled = color.source_peak > peak ? rolled_off(finite, color.source_peak, peak) : finite;
        return within_gamut(rolled, gamut_of(color.source.encoding), gamut_of(color.destination.encoding), peak);
    };
    const float3 shown = peak > 0.0F ? fitted() : gamut_converted(light, color.source.encoding, color.destination.encoding);
    return transferred(color.destination.encoding) ? srgb_encoded(shown) : shown;
}

auto target_alpha(const Present_color color) -> metal_pixel_alpha { return is_function_constant_defined(stated_alpha) ? metal_pixel_alpha(stated_alpha) : color.destination.alpha; }

auto mapped_color(const float4 light, const Present_color color, const float opacity, const uint2 at, const bool straight = false) -> float4 {
    const auto alpha = target_alpha(color);
    const bool opaque = alpha == metal_pixel_alpha_opaque;
    const bool apart = alpha == metal_pixel_alpha_straight;
    const bool encoded = transferred(color.destination.encoding);
    const bool associated = !straight && !opaque && (apart || encoded || color.peak() > 0.0F);
    const float held = associated ? translucency(light.a) : 1.0F;
    const float weight = opaque || apart ? 1.0F : opacity * held;
    const float covered = opaque ? 1.0F : opacity * light.a;
    const float4 code(weight * signal_of(light.rgb * (opaque ? opacity : 1.0F / held), color), apart ? 1.0F : covered);
    const auto decode = [&](const float3 stored) { return encoded ? srgb_decoded(stored / weight) : stored; };
    const float4 shown = color.levels > 0.0F ? quantized_associated(code, color.levels, sample_sequence(at, color.frame, 0U).triple(0U) - 0.5F, decode) : code;
    return float4(shown.rgb, apart ? covered : shown.a);
}

auto converted(const float4 stored, const Present_color color, const uint2 at) -> float4 {
    const auto transfer = transfer_only(color.source);
    const bool straight = transfer.alpha == metal_pixel_alpha_straight && target_alpha(color) == metal_pixel_alpha_straight;
    const bool unchanged = color.source.encoding == color.destination.encoding && transfer.alpha == target_alpha(color) && color.peak() <= 0.0F;
    const auto light = [&] { return straight ? float4(display_decoded(stored.rgb, transfer.encoding), stored.a) : display_decoded(stored, transfer); };
    return unchanged ? float4(stored.rgb, transfer.alpha == metal_pixel_alpha_opaque ? 1.0F : stored.a) : mapped_color(light(), color, 1.0F, at, straight);
}

// --- [TEXTURE_ACCESS]

auto sample_image(const metal::texture2d<float> source, const float2 at, constant Present_uniforms& uniforms, const uint2 pixel) -> float4 {
    constexpr metal::sampler linear(metal::filter::linear, metal::address::clamp_to_edge);
    const Present_color color = uniforms.color;
    const auto shown = [&] {
        const auto transfer = transfer_only(color.source);
        const auto decode = [&](const float4 stored) { return display_decoded(stored, transfer); };
        const bool texels = uniforms.software_linear != 0U || transferred(transfer.encoding) || transfer.alpha == metal_pixel_alpha_straight;
        const float4 light = texels ? bilinear(source, at * float2(texture_extent(source)), metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp, float2(0.0F), decode)
                                    : decode(source.sample(linear, at, metal::level(0.0F)));
        return mapped_color(light, color, uniforms.opacity, pixel);
    };
    return uniforms.opacity > 0.0F ? shown() : float4(0.0F, 0.0F, 0.0F, float(target_alpha(color) == metal_pixel_alpha_opaque));
}

template <typename Sheet, typename... Held>
auto presented(const thread Sheet& sheet, const metal::texture2d<float> source, constant Present_uniforms& uniforms, const Held... held) -> Present_pixel {
    const Present_crop crop(uniforms);
    const uint coverage = fold(Steps<present_most_samples>(metal::get_num_samples()), 0U, [&](const uint index, const uint mask) {
        return mask | (uint(crop.contains(sheet.point.interpolate_at_sample(index)) && (... && held(index))) << index);
    });
    const auto shaded = [&] {
        const float2 point = sheet.point.interpolate_at_center();
        return sample_image(source, float2(point.x, uniforms.flipped != 0U ? 1.0F - point.y : point.y), uniforms, uint2(sheet.position.xy));
    };
    return {coverage != 0U ? shaded() : float4(0.0F), coverage};
}

template <typename Source, typename Move>
void moved_through(const metal::texture2d_array<float, metal::access::write> output, const Source source, const uint slice, const Move moved) {
    moved(output, source, slice);
}

template <typename Source, typename Move>
void moved_through(const metal::texture2d<float, metal::access::write> output, const Source source, const uint, const Move moved) {
    moved(output, source);
}

template <typename Target, typename Source, typename Map>
void transfer_pixel(const Target output, const Source source, const Map map) {
    const uint3 at = grid_index();
    const auto moved = [&](const auto into, const auto from, const auto... slice) {
        const bool covered = metal::all(at.xy < metal::min(texture_extent(into), texture_extent(from))) && (... && (slice < metal::min(into.get_array_size(), from.get_array_size())));
        each(Steps<1U>(uint(covered)), [&](const uint) { into.write(map(from.read(at.xy, slice...), at.xy), at.xy, slice...); });
    };
    moved_through(output, source, at.z, moved);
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
    const uint2 grid = conformed ? metal::max(uint2(uniforms.columns, uniforms.rows), 1U) : uint2(1U);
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
            const auto whole = [&] { return present(project(id % 6U < 3U ? 0U : 3U)) && present(project(1U)) && present(project(2U)); };
            return (bounded ? whole() : present(clip)) ? clip : outside;
        };
        return (conformed ? connected() : uniforms.sheet_depth > 0.0F && metal::isfinite(uniforms.sheet_depth)) ? placed() : outside;
    };
    const float4 clip = crop.overlaps(low, high) ? projected() : outside;
    return {clip, clip, corner(index)};
}

[[fragment]] Present_pixel present_fragment(const Present_sheet in [[stage_in]], const metal::texture2d<float> source [[texture(0)]], constant Present_uniforms& uniforms [[buffer(0)]]) {
    return presented(in, source, uniforms);
}

[[fragment]] Present_pixel present_sectioned_fragment(
    const Present_sectioned_sheet in [[stage_in]], const metal::texture2d<float> source [[texture(0)]], constant Present_uniforms& uniforms [[buffer(0)]], constant float4* planes [[buffer(1)]]) {
    return presented(in, source, uniforms, [&](const uint index) { return !sectioned(in.clip_position.interpolate_at_sample(index), planes, uniforms.sections); });
}

// --- [PIXEL_TRANSFER]

template <typename Target, typename Source>
[[kernel]] void present_copy(Target output [[texture(0)]], Source source [[texture(1)]]) {
    transfer_pixel(output, source, [](const float4 pixel, const uint2) { return pixel; });
}

INSTANTIATE_KERNEL("present_copy", present_copy, metal::texture2d<float, metal::access::write>, metal::texture2d<float, metal::access::read>);
INSTANTIATE_KERNEL("present_copy_array", present_copy, metal::texture2d_array<float, metal::access::write>, metal::texture2d_array<float, metal::access::read>);

template <typename Target, typename Source>
[[kernel]] void present_convert(Target output [[texture(0)]], Source source [[texture(1)]], constant Present_color& color [[buffer(0)]]) {
    transfer_pixel(output, source, [&](const float4 pixel, const uint2 at) { return converted(pixel, color, at); });
}

INSTANTIATE_KERNEL("present_convert", present_convert, metal::texture2d<float, metal::access::write>, metal::texture2d<float, metal::access::read>);
INSTANTIATE_KERNEL("present_convert_array", present_convert, metal::texture2d_array<float, metal::access::write>, metal::texture2d_array<float, metal::access::read>);

[[stitchable]] auto pixel_conversion(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    return converted(color, parameters_of<Present_color>(step), position);
}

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

[[kernel]] void depth_meters(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> depth [[texture(1)]], constant metal_depth_coding& coding [[buffer(0)]]) {
    transfer_pixel(output, depth, [&](const float4 pixel, const uint2) { return float4(float3(metal_depth_coding(coding)(pixel.r)), 1.0F); });
}

[[kernel]] void unit_normals(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> sums [[texture(1)]]) {
    transfer_pixel(output, sums, [](const float4 pixel, const uint2) {
        const float3 magnitude = metal::abs(pixel.rgb);
        return float4(safe_normalize(pixel.rgb / metal::max3(magnitude.x, magnitude.y, magnitude.z)), 1.0F);
    });
}
