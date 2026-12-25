#include <metal_stdlib>

#include "effect.h"
#include "graphics/effects/surface.h"
#include "graphics/shading/sampling.h"
#include "materials/finish_lighting.h"

// --- [VALUES] --------------------------------------------------------------------------

constant uint material_channels [[function_constant(0)]];
constexpr constant uint tile_threads = 256U;

// --- [TYPES] ---------------------------------------------------------------------------

enum class Placement : uint { planar, projected, layered };

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Pattern>
struct Material_view {
    Pattern pattern;

    auto operator()(const Site at) const -> half4 {
        const float4 straight = unpremultiply(at.linear(at.color));
        const auto finished = [&] {
            const Illuminated_field field{pattern.record.finish, at.payload, straight.rgb};
            const float scale = field.finish.scale;
            const Surface_location place{
                float3((at.position - at.bounds.xy) * scale, 0.0F) + field.finish.origin.xyz, float3(metal::dfdx(at.position) * scale, 0.0F), float3(metal::dfdy(at.position) * scale, 0.0F)
            };
            const auto sample = sampled_material(pattern, field.material(), place, straight);
            const auto surface = surface_of(sample);
            const auto derivative = [](const float height) { return float2(metal::dfdx(height), metal::dfdy(height)); };
            const auto sampled = [&] { return metal::float2x2(derivative(surface.heights.x), derivative(surface.heights.y)); };
            const auto axes = surface_axes(place);
            const auto frame = surface_frame(axes, field.studio().view.xyz);
            const auto relief = surface_relief(place, frame, field.finish.relief_strength * material_differentials(pattern, place, surface, sampled));
            const float3 lit = pattern_color(pattern, sample, relief, field, place, place);
            return straight.a > 0.0F ? at.shown(layered_material(straight, lit, surface.coverage, surface.surface.opacity)) : at.color;
        };
        return metal::quad_any(straight.a > 0.0F) ? finished() : at.color;
    }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

template <typename Pattern, Placement Mode>
[[kernel]] [[max_total_threads_per_threadgroup(tile_threads)]] void material(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> positions [[texture(2)]],
    metal::texture2d<uint, metal::access::read> charts [[texture(3)]],
    constant shader_effect_frame& frame [[buffer(0)]],
    const device Pattern& pattern [[buffer(1)]],
    const uint2 pixel [[thread_position_in_grid]],
    const uint2 local [[thread_position_in_threadgroup]],
    const uint2 extent [[threads_per_threadgroup]],
    const uint slot [[thread_index_in_threadgroup]]) {
    threadgroup float2 heights[tile_threads];
    const bool shaded = material_channels == shader_material_channels_lit;
    const bool normal = material_channels == shader_material_channels_normal;
    const Illuminated_field field{pattern.record.finish, step_after(pattern)};
    constexpr bool projected = Mode == Placement::projected;
    const Material_field material_field = field.material(shaded, projected ? 1.0F / field.finish.projected_scale : 1.0F);
    const metal_display_encoding encoding = frame.encoding;
    const bool sourced = !metal::is_null_texture(source);
    const auto located = [&](const uint2 at) -> Traced_location {
        const auto place = projected ? traced(positions, charts, at, field.finish) : material_plane(field.finish.origin.xyz, field.finish.scale * frame.pixel, at);
        const auto read = [&] {
            const float4 stored = clamped(source, int2(at));
            return Mode == Placement::layered ? float4(display_decoded(unpremultiply(stored).rgb, encoding), stored.a) : stored;
        };
        const bool2 forward = at + 1U < texture_extent(output);
        const int2 row_step = metal::select(-int2(at > 0U), int2(1), forward);
        return {place.at, place.geometry, sourced && place.coverage > 0.0F ? read() : place.source, place.coverage, !projected && sourced ? row_step : place.neighbor};
    };
    const auto surfaced = [&](const Traced_location place) {
        const auto sample = [&] { return sampled_material(pattern, material_field, place.at, place.source); };
        return place.coverage > 0.0F ? sample() : decltype(sample()){};
    };
    const Traced_location place = located(pixel);
    const auto sample = surfaced(place);
    const auto here = surface_of(sample);
    const bool bumps = (shaded || normal) && !metal::is_same_v<Pattern, Thin_film> && field.finish.relief_strength > 0.0F;
    const auto axes = projected ? surface_axes(place.geometry) : metal::float3x3(1.0F);
    const bool metric = metal::any(axes[2] != 0.0F);
    const auto sampled = [&]() -> metal::float2x2 {
        const float2 center = here.heights;
        heights[slot] = center;
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        const auto difference = [&](const uint axis) {
            const int direction = place.neighbor[axis];
            const auto joined = [&] {
                const uint cell = uint(int(local[axis]) + direction);
                const uint2 adjacent = uint2(int2(pixel) + direction * int2(axis == 0U, axis == 1U));
                const int stride = axis == 0U ? 1 : int(extent.x);
                const float2 height = cell < extent[axis] ? heights[uint(int(slot) + direction * stride)] : surface_of(surfaced(located(adjacent))).heights;
                return float(direction) * (height - center);
            };
            return direction != 0 ? joined() : float2(0.0F);
        };
        return metal::transpose(metal::float2x2(difference(0U), difference(1U)));
    };
    const auto frame_axes = surface_frame(axes, shaded ? field.studio().view.xyz : float3(0.0F));
    const auto rise = bumps ? material_differentials(pattern, place.at, here, sampled) : metal::float2x2(0.0F);
    const auto change = metric ? field.finish.relief_strength * rise : metal::float2x2(0.0F);
    const auto rendered = [&]() -> float4 {
        const float opacity = here.coverage * here.surface.opacity * place.coverage * material_source_coverage(pattern, place.source);
        switch (shader_material_channels(material_channels)) {
        case shader_material_channels_lit: {
            const Illuminated_field lighting{field.finish, field.payload, Mode == Placement::layered ? place.source.rgb : float3(0.0F)};
            const float3 lit = pattern_color(pattern, sample, surface_relief(place.geometry, frame_axes, change), lighting, place.at, place.geometry);
            return Mode == Placement::layered ? display_encoded_premultiplied(layered_material(place.source, lit, here.coverage, here.surface.opacity), encoding)
                                              : premultiply(float4(display_encoded(lit, encoding), opacity));
        }
        case shader_material_channels_properties:
            return float4(here.heights.x * material_field.meters_per_unit, here.surface.roughness, here.surface.conductor.a, opacity);
        case shader_material_channels_normal: {
            const auto fallback = [&] {
                const float4 inverse = safe_normalize(field.finish.projection) * float4(-1.0F, -1.0F, -1.0F, 1.0F);
                return rotated(metal_packed_quaternion(inverse), frame_axes[2]);
            };
            const float coat = metal::is_same_v<Pattern, Metal_flake> ? 1.0F : metal::saturate(field.finish.surface.coat.a);
            const float2 exterior = change * float2(1.0F - coat, coat);
            return float4(projected && !metric ? fallback() : surface_relief(place.geometry, frame_axes, metal::float2x2(exterior, exterior)).substrate, opacity);
        }
        case shader_material_channels_base:
            return float4(display_encoded(here.surface.base.rgb, encoding), opacity);
        }
    };
    output.write(place.coverage > 0.0F ? rendered() : float4(0.0F), pixel);
}

#define INSTANTIATE_MATERIAL(name, pattern) \
    INSTANTIATE_EFFECT(name, half4, Material_view<pattern>); \
    INSTANTIATE_KERNEL("planar_" name, material, pattern, Placement::planar); \
    INSTANTIATE_KERNEL("projected_" name, material, pattern, Placement::projected); \
    INSTANTIATE_KERNEL("layered_" name, material, pattern, Placement::layered)

INSTANTIATE_PATTERNS(INSTANTIATE_MATERIAL);

[[kernel]] void relief_map(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> base [[texture(1)]],
    metal::texture2d<float, metal::access::read> geometry [[texture(2)]],
    const device shader_relief_map& record [[buffer(0)]],
    const device uchar* const payload [[buffer(1)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    const Illuminated_field field{record.finish, payload};
    const float4 stored = geometry.read(pixel);
    const int2 origin = int2(pixel);
    const int2 before = -metal::min(origin, 1);
    const int2 after = metal::min(int2(texture_extent(geometry)) - 1 - origin, 1);
    const int2 left = metal::select(after, before, before != 0);
    const int2 right = metal::select(before, after, after != 0);
    const auto fit = [&](const auto sample, const auto quadrant) {
        const float3 west = sample(int2(left.x, 0));
        const float3 east = sample(int2(right.x, 0));
        const float3 north = sample(int2(0, left.y));
        const float3 south = sample(int2(0, right.y));
        const auto quarter = [&](const int2 step, const float3 x, const float3 y) { return quadrant(step, x, y, sample(step) - x - y); };
        const float4 a = quarter(left, west, north);
        const float4 b = quarter(int2(right.x, left.y), east, north);
        const float4 c = quarter(int2(left.x, right.y), west, south);
        const float4 d = quarter(right, east, south);
        const float3 mean = 0.25F * (a.xyz + b.xyz + c.xyz + d.xyz);
        const auto spread = [&](const float4 moment) { return moment.w + metal::length_squared(moment.xyz - mean); };
        return float4(mean, 0.25F * (spread(a) + spread(b) + spread(c) + spread(d)));
    };
    const auto height_filter = [&] {
        const float scale = record.height * field.finish.relief_strength / field.finish.scale;
        const auto sample = [&](const int2 step) { return float3(scale * (clamped(geometry, origin + step).x - stored.x), 0.0F, 0.0F); };
        const auto moments = fit(sample, [](const int2 step, const float3 x, const float3 y, const float3 xy) {
            const float2 slope = -float2(step) * (float2(x.x, y.x) + 0.25F * xy.x);
            return float4(slope, 0.0F, xy.x * xy.x / 24.0F);
        });
        return float4(safe_normalize(float3(moments.xy, 1.0F)), moments.w);
    };
    const auto normal_filter = [&] {
        const float3 normal = metal::any(stored.xyz != 0.0F) ? safe_normalize(stored.xyz) : float3(0.0F, 0.0F, 1.0F);
        const auto sample = [&](const int2 step) {
            const float3 value = clamped(geometry, origin + step).xyz;
            const float3 offset = metal::any(value != 0.0F) ? safe_normalize(value) - normal : float3(0.0F);
            return offset - normal * metal::dot(normal, offset);
        };
        const auto moments = fit(sample, [](const int2, const float3 x, const float3 y, const float3 xy) {
            const float3 across = x + 0.25F * xy;
            const float3 down = y + 0.25F * xy;
            const float spread = (metal::length_squared(across) + metal::length_squared(down) + metal::length_squared(xy) / 48.0F) / 48.0F;
            return float4(0.25F * (x + down), spread);
        });
        return float4(safe_normalize(normal + moments.xyz), moments.w);
    };
    const float4 filtered = record.normals != 0U ? normal_filter() : height_filter();
    const Surface_relief relief{metal::float3x3(1.0F), filtered.xyz, filtered.xyz};
    const float4 source = unpremultiply(base.read(pixel));
    const float4 color = float4(display_decoded(source.rgb, record.source), source.a);
    const float variance = 0.5F * field.studio().roughness_from_slope * filtered.w;
    auto surface = field.material().built(color, stored.x, variance_roughness(field.finish.surface.roughness, variance));
    surface.surface.coat_roughness = metal::saturate(variance_roughness(surface.surface.coat_roughness, variance));
    const float3 lit = metal::mix(color.rgb, finish_color(surface, relief, field, surface.surface.anisotropy), surface.surface.opacity);
    output.write(premultiply(float4(display_encoded(lit, record.destination), color.a)), pixel);
}

[[kernel]] void film_map(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> base [[texture(1)]],
    metal::texture2d<float, metal::access::read> thickness_and_cosine [[texture(2)]],
    constant shader_film_map& record [[buffer(0)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    const float4 source = unpremultiply(base.read(pixel));
    const float2 field = thickness_and_cosine.read(pixel).xy;
    const shader_finish_film film = record.film;
    const float3 mixed = film_color(display_decoded(source.rgb, record.source), field.y, {film.thickness * field.x, film.refractive_index, film.substrate_index, film.strength});
    output.write(premultiply(float4(display_encoded(mixed, record.destination), source.a)), pixel);
}
