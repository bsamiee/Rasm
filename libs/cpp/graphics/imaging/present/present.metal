#include "graphics/imaging/grid.h"
#include "graphics/imaging/present/present.h"
#include "graphics/shading/color.h"
#include "graphics/shading/projections.h"
#include "graphics/shading/sampling.h"

// --- [MODELS] --------------------------------------------------------------------------

struct Present_vertex {
    float4 position [[position]];
    float2 at;
    float clip_edges [[clip_distance]][5];
};

struct Present_sample {
    float4 position [[position]];
    float2 at;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto oriented(const float2 point, constant Present_uniforms& uniforms) -> float2 {
    return float2(point.x, uniforms.flipped != 0U ? 1.0F - point.y : point.y);
}

auto clipped_vertex(const float4 position, const float2 point, constant Present_uniforms& uniforms) -> Present_vertex {
    const float2 start = float2(uniforms.half_plane.start);
    const float2 along = float2(uniforms.half_plane.end) - start;
    const float4 bounds = float4(uniforms.clip);
    const float4 edges = float4(point - bounds.xy, bounds.zw - point);
    return {position, oriented(point, uniforms), {metal::dot(float2(along.y, -along.x), point - start), edges.x, edges.y, edges.z, edges.w}};
}

template <typename Decode>
auto sample_image(const metal::texture2d<float> source, const float2 at, const bool software, const Decode decode) -> float4 {
    constexpr metal::sampler linear(metal::filter::linear, metal::address::clamp_to_edge);
    return software ? bilinear(source, at * float2(texture_extent(source)), metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp, float2(0.0F), decode)
                    : decode(source.sample(linear, at, metal::level(0.0F)));
}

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
        return (light / high) * output;
    };
    return high > knee && peak > knee ? shoulder() : light;
}

auto mapped_color(const float4 linear, constant Present_color& color, const bool straight = false) -> float4 {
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
        return peak > 0.0F || encode ? map_unpremultiplied(linear, transform_light) : float4(transform_light(linear.rgb), linear.a);
    case metal_pixel_alpha_straight:
        return float4(transform_light(straight ? linear.rgb : unpremultiply(linear).rgb), linear.a);
    case metal_pixel_alpha_opaque:
        return float4(transform_light(linear.rgb), 1.0F);
    }
}

auto sample_image(const metal::texture2d<float> source, const float2 at, constant Present_uniforms& uniforms) -> float4 {
    return uniforms.opacity > 0.0F ? sample_image(source, at, uniforms.software_linear != 0U, [](const float4 pixel) { return pixel; }) * uniforms.opacity : float4(0.0F);
}

auto sample_image(const metal::texture2d<float> source, const float2 at, constant Present_uniforms& uniforms, constant Present_color& color) -> float4 {
    const auto converted = [&] {
        const auto transfer = transfer_only(color.source);
        const bool texels = uniforms.software_linear != 0U || transferred(transfer.encoding) || transfer.alpha == metal_pixel_alpha_straight;
        const float4 sampled = sample_image(source, at, texels, [transfer](const float4 stored) { return display_decoded(stored, transfer); });
        const float4 mapped = mapped_color(sampled, color);
        switch (color.destination.alpha) {
        case metal_pixel_alpha_premultiplied:
            return mapped * uniforms.opacity;
        case metal_pixel_alpha_straight:
            return float4(mapped.rgb, mapped.a * uniforms.opacity);
        case metal_pixel_alpha_opaque:
            return float4(mapped.rgb * uniforms.opacity, mapped.a);
        }
    };
    return uniforms.opacity > 0.0F ? converted() : float4(0.0F, 0.0F, 0.0F, float(color.destination.alpha == metal_pixel_alpha_opaque));
}

template <typename Target, typename Source, typename Map, typename... Slice>
void transfer_pixel(const Target output, const Source source, const uint2 position, const Map map, const Slice... slice) {
    if (metal::all(position < metal::min(texture_extent(output), texture_extent(source)))) {
        output.write(map(source.read(position, slice...)), position, slice...);
    }
}

}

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

// --- [COMPOSITION] ---------------------------------------------------------------------

[[vertex]] Present_vertex present_vertex(constant Present_uniforms& uniforms [[buffer(0)]], const uint id [[vertex_id]]) {
    const float2 corner = float2((id << 1U) & 2U, id & 2U);
    return clipped_vertex(float4(metal::fma(corner, float2(2.0F, -2.0F), float2(-1.0F, 1.0F)), 0.0F, 1.0F), corner, uniforms);
}

[[vertex]] Present_vertex present_projected_vertex(
    constant Present_projected_uniforms& uniforms [[buffer(0)]], metal::texture2d<float, metal::access::read> depth [[texture(0)]], const uint id [[vertex_id]]) {
    const bool conformed = uniforms.worn != 0U;
    const uint2 grid = conformed ? uint2(uniforms.columns, uniforms.rows) : uint2(1U);
    const uint cell = id / 6U;
    const uint2 origin = uint2(cell % grid.x, cell / grid.x);
    const auto corner = [&](const uint index) { return float2(origin + uint2(index & 1U, index >> 1U)) / float2(grid); };
    const uint turn = id % 6U;
    const uint index = turn < 3U ? turn : 6U - turn;
    const float2 point = corner(index);
    const auto surface = [&] {
        const uint2 extent = texture_extent(depth);
        const auto read = [&](const uint slot) {
            return depth.read(metal::min(uint2(oriented(corner(slot), uniforms.presentation) * float2(extent)), extent - 1U)).r;
        };
        const float4 distances = float4(read(0U), read(1U), read(2U), read(3U));
        const float2 low = metal::min(distances.xy, distances.zw);
        const float2 high = metal::max(distances.xy, distances.zw);
        const float span = metal::max(high.x, high.y) - metal::min(low.x, low.y);
        return present(distances[index], metal::all(distances > 0.0F && distances < depth_background_limit) && span <= uniforms.silhouette_threshold);
    };
    const float distance = conformed ? surface() : uniforms.sheet_depth;
    const auto projected = [&] {
        const float3 world = world_point(uniforms.camera, point * extent_of(uniforms.camera.lens), distance);
        const float4 clip = transform(uniforms.world_to_clip) * float4(world, 1.0F);
        return present(clip) ? clip : float4(0.0F, 0.0F, 2.0F, 1.0F);
    };
    return clipped_vertex(metal::isfinite(distance) ? projected() : float4(0.0F, 0.0F, 2.0F, 1.0F), point, uniforms.presentation);
}

[[fragment]] float4 present_fragment(const Present_sample in [[stage_in]], const metal::texture2d<float> source [[texture(0)]], constant Present_uniforms& uniforms [[buffer(0)]]) {
    return sample_image(source, in.at, uniforms);
}

[[fragment]] float4 present_projected_fragment(const Present_sample in [[stage_in]], const metal::texture2d<float> source [[texture(0)]], constant Present_projected_uniforms& uniforms [[buffer(0)]]) {
    return sample_image(source, in.at, uniforms.presentation);
}

[[fragment]] float4 present_color_fragment(
    const Present_sample in [[stage_in]], const metal::texture2d<float> source [[texture(0)]], constant Present_uniforms& uniforms [[buffer(0)]], constant Present_color& color [[buffer(1)]]) {
    return sample_image(source, in.at, uniforms, color);
}

[[fragment]] float4 present_projected_color_fragment(const Present_sample in [[stage_in]],
    const metal::texture2d<float> source [[texture(0)]],
    constant Present_projected_uniforms& uniforms [[buffer(0)]],
    constant Present_color& color [[buffer(1)]]) {
    return sample_image(source, in.at, uniforms.presentation, color);
}

[[kernel]] void present_copy(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> source [[texture(1)]]) {
    transfer_pixel(output, source, grid_position(), [](const float4 pixel) { return pixel; });
}

[[kernel]] void present_copy_array(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::read> source [[texture(1)]],
    const uint3 position [[thread_position_in_grid]]) {
    if (position.z < metal::min(source.get_array_size(), output.get_array_size())) {
        transfer_pixel(output, source, grid_position(position.xy), [](const float4 pixel) { return pixel; }, position.z);
    }
}

[[kernel]] void present_convert(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> source [[texture(1)]], constant Present_color& color [[buffer(0)]]) {
    transfer_pixel(output, source, grid_position(), [&](const float4 stored) {
        const auto converted = [&] {
            const auto transfer = transfer_only(color.source);
            const bool straight = transfer.alpha == metal_pixel_alpha_straight && color.destination.alpha == metal_pixel_alpha_straight;
            const float4 linear = straight ? float4(display_decoded(stored.rgb, transfer.encoding), stored.a) : display_decoded(stored, transfer);
            return mapped_color(linear, color, straight);
        };
        const bool identity = color.source.encoding == color.destination.encoding && color.source.alpha == color.destination.alpha && color.destination.alpha != metal_pixel_alpha_opaque
                              && color.destination_peak <= 0.0F;
        return identity ? stored : converted();
    });
}

[[kernel]] void depth_meters(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> distances [[texture(1)]], constant Depth_meters& parameters [[buffer(0)]]) {
    transfer_pixel(output, distances, grid_position(), [&](const float4 pixel) {
        return float4(float3(surface_depth(pixel.r) ? pixel.r * parameters.meters : INFINITY), 1.0F);
    });
}

[[kernel]] void unit_normals(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> sums [[texture(1)]]) {
    transfer_pixel(output, sums, grid_position(), [](const float4 pixel) {
        const float3 magnitude = metal::abs(pixel.rgb);
        const float scale = metal::max3(magnitude.x, magnitude.y, magnitude.z);
        return float4(scale > 0.0F && present(pixel.rgb) ? safe_normalize(pixel.rgb / scale) : float3(0.0F), 1.0F);
    });
}
