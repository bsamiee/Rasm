#include "graphics/imaging/present/present.h"
#include "graphics/shading/primitives.h"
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

auto oriented(const float2 corner, constant Present_uniforms& uniforms) -> float2 {
    return float2(corner.x, uniforms.flipped != 0U ? 1.0F - corner.y : corner.y);
}

auto clipped_vertex(const float4 position, const float2 point, constant Present_uniforms& uniforms) -> Present_vertex {
    const float2 start = float2(uniforms.half_plane.start);
    const float2 along = float2(uniforms.half_plane.end) - start;
    const float4 bounds = float4(uniforms.clip);
    const float4 edges = float4(point - bounds.xy, bounds.zw - point);
    return {position, oriented(point, uniforms), {metal::dot(float2(along.y, -along.x), point - start), edges.x, edges.y, edges.z, edges.w}};
}

auto inside(const float2 point, constant Present_uniforms& uniforms) -> bool {
    const float4 bounds = float4(uniforms.clip);
    const float2 start = float2(uniforms.half_plane.start);
    const float2 along = float2(uniforms.half_plane.end) - start;
    return metal::all(point >= bounds.xy && point < bounds.zw)
        && (metal::all(along == 0.0F) || metal::dot(float2(along.y, -along.x), point - start) > 0.0F);
}

auto discarded() -> float4 {
    metal::discard_fragment();
    return float4(0.0F);
}

auto sampled_image(const float2 at, const metal::texture2d<float> source, constant Present_uniforms& uniforms) -> float4 {
    constexpr metal::sampler linear(metal::filter::linear, metal::address::clamp_to_edge);
    const auto sample = [&] {
        return uniforms.software_linear != 0U ? bilinear(source, at * float2(texture_extent(source)), metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp)
                                              : source.sample(linear, at, metal::level(0.0F));
    };
    return uniforms.opacity == 0.0F ? float4(0.0F) : uniforms.opacity * sample();
}

auto mapped_premultiplied(const float4 linear, constant Present_color& color) -> float4 {
    const auto transform = [&](const float3 light) {
        const float3 output = wide_gamut(color.destination.encoding) ? srgb_to_display_p3 * light : light;
        const float peak = color.destination_peak;
        const auto compressed = [&] {
            const float high = metal::max3(output.r, output.g, output.b);
            const float knee = peak * (peak / color.source_peak);
            const auto roll = [&] {
                const float rise = peak - knee;
                const float ratio = (metal::min(high, color.source_peak) - knee) / rise;
                const float bend = 1.0F - rise / (color.source_peak - knee);
                return output * ((knee + rise * ratio / (1.0F + ratio * bend)) / high);
            };
            return high > knee && peak > knee ? roll() : output;
        };
        const float3 mapped = peak <= 0.0F ? output : color.source_peak > peak ? compressed() : metal::clamp(output, 0.0F, peak);
        return transferred(color.destination.encoding) ? srgb_encoded(mapped) : mapped;
    };
    switch (color.destination.alpha) {
    case metal_pixel_alpha_premultiplied:
        return color.destination_peak <= 0.0F && !transferred(color.destination.encoding) ? float4(transform(linear.rgb), linear.a) : map_unpremultiplied(linear, transform);
    case metal_pixel_alpha_straight:
        return float4(transform(unpremultiply(linear).rgb), linear.a);
    case metal_pixel_alpha_opaque:
        return float4(transform(linear.rgb), 1.0F);
    }
}

auto sampled_color(const float2 at, const metal::texture2d<float> source, constant Present_uniforms& uniforms, constant Present_color& color) -> float4 {
    const auto decode = [&color](const float4 stored) { return display_decoded(stored, color.source); };
    const auto sample = [&] {
        constexpr metal::sampler linear(metal::filter::linear, metal::address::clamp_to_edge);
        const bool needs_texels = uniforms.software_linear != 0U || transferred(color.source.encoding) || color.source.alpha == metal_pixel_alpha_straight;
        return needs_texels ? bilinear(source, at * float2(texture_extent(source)), metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp, float2(0.0F), decode)
                            : decode(source.sample(linear, at, metal::level(0.0F)));
    };
    return mapped_premultiplied(uniforms.opacity == 0.0F ? float4(0.0F) : uniforms.opacity * sample(), color);
}

}

[[stitchable]] auto world_position(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const World_position_parameters parameters = parameters_of<World_position_parameters>(step);
    const auto placed = [&] {
        const float3 point = world_point(parameters.camera, float2(position) + 0.5F, color.r);
        const float3 transformed = (transform(parameters.axes) * float4(point, 1.0F)).xyz;
        return metal::all(metal::isfinite(transformed)) ? float4(transformed, 1.0F) : float4(0.0F);
    };
    return surface_depth(color.r) ? placed() : float4(0.0F);
}

[[stitchable]] auto reciprocal(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return float4(float3(1.0F / color.r), 1.0F); }

// --- [COMPOSITION] ---------------------------------------------------------------------

[[vertex]] Present_vertex present_vertex(constant Present_uniforms& uniforms [[buffer(0)]], const uint id [[vertex_id]]) {
    const float2 corner = float2((id << 1U) & 2U, id & 2U);
    return clipped_vertex(float4(metal::fma(corner, float2(2.0F, -2.0F), float2(-1.0F, 1.0F)), 0.0F, 1.0F), corner, uniforms);
}

[[vertex]] Present_sample present_projected_vertex(
    constant Present_projected_uniforms& uniforms [[buffer(0)]], metal::texture2d<float, metal::access::read> depth [[texture(0)]], const uint id [[vertex_id]]) {
    const uint cell = id / 6U;
    const uint2 grid = uniforms.worn != 0U ? uint2(uniforms.columns, uniforms.rows) : uint2(1U);
    const uint2 origin = uint2(cell % grid.x, cell / grid.x);
    const auto corner = [&](const uint index) { return float2(origin + uint2(index & 1U, index >> 1U)) / float2(grid); };
    const uint turn = id % 6U;
    const uint index = turn < 3U ? turn : 6U - turn;
    const float2 point = corner(index);
    const auto sampled = [&] {
        const uint2 extent = texture_extent(depth);
        const auto read = [&](const uint slot) { return depth.read(metal::min(uint2(oriented(corner(slot), uniforms.presentation) * float2(extent)), extent - 1U)).r; };
        const float4 depths = float4(read(0U), read(1U), read(2U), read(3U));
        const float2 low = metal::min(depths.xy, depths.zw);
        const float2 high = metal::max(depths.xy, depths.zw);
        const float jump = metal::max(high.x, high.y) - metal::min(low.x, low.y);
        return present(depths[index], metal::all(depths > 0.0F && depths < depth_background_limit) && jump <= uniforms.silhouette_threshold);
    };
    const float distance = uniforms.worn != 0U ? sampled() : uniforms.sheet_depth;
    const auto projected = [&] {
        const float3 world = world_point(uniforms.camera, point * extent_of(uniforms.camera.lens), distance);
        return transform(uniforms.world_to_clip) * float4(world, 1.0F);
    };
    return {metal::isfinite(distance) ? projected() : float4(NAN), point};
}

[[fragment]] float4 present_fragment(const Present_sample in [[stage_in]], const metal::texture2d<float> source [[texture(0)]], constant Present_uniforms& uniforms [[buffer(0)]]) {
    return sampled_image(in.at, source, uniforms);
}

[[fragment]] float4 present_projected_fragment(
    const Present_sample in [[stage_in]], const metal::texture2d<float> source [[texture(0)]], constant Present_projected_uniforms& uniforms [[buffer(0)]]) {
    const constant Present_uniforms& presentation = uniforms.presentation;
    return inside(in.at, presentation) ? sampled_image(oriented(in.at, presentation), source, presentation) : discarded();
}

[[fragment]] float4 present_color_fragment(const Present_sample in [[stage_in]], const metal::texture2d<float> source [[texture(0)]],
    constant Present_uniforms& uniforms [[buffer(0)]], constant Present_color& color [[buffer(1)]]) {
    return sampled_color(in.at, source, uniforms, color);
}

[[fragment]] float4 present_projected_color_fragment(const Present_sample in [[stage_in]], const metal::texture2d<float> source [[texture(0)]],
    constant Present_projected_uniforms& uniforms [[buffer(0)]], constant Present_color& color [[buffer(1)]]) {
    const constant Present_uniforms& presentation = uniforms.presentation;
    return inside(in.at, presentation) ? sampled_color(oriented(in.at, presentation), source, presentation, color) : discarded();
}

[[kernel]] void present_copy(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> source [[texture(1)]], const uint2 position [[thread_position_in_grid]]) {
    output.write(source.read(position), position);
}

[[kernel]] void present_convert(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> source [[texture(1)]], constant Present_color& color [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float4 stored = source.read(position);
    const bool identity = color.source.encoding == color.destination.encoding && color.source.alpha == color.destination.alpha && color.destination.alpha != metal_pixel_alpha_opaque
        && color.destination_peak <= 0.0F;
    output.write(identity ? stored : mapped_premultiplied(display_decoded(stored, color.source), color), position);
}

[[kernel]] void depth_meters(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> distances [[texture(1)]],
    constant Depth_meters& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const float distance = distances.read(position).r;
    output.write(float4(float3(surface_depth(distance) ? distance * parameters.meters : INFINITY), 1.0F), position);
}

[[kernel]] void unit_normals(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> sums [[texture(1)]], const uint2 position [[thread_position_in_grid]]) {
    const float3 sum = sums.read(position).rgb;
    const float3 magnitude = metal::abs(sum);
    const float scale = metal::max3(magnitude.x, magnitude.y, magnitude.z);
    const float3 normal = scale > 0.0F ? safe_normalize(sum / scale) : float3(0.0F);
    output.write(float4(normal, 1.0F), position);
}
