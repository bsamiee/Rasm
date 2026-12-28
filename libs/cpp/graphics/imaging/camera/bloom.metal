#include <metal_stdlib>

#include "bloom.h"
#include "graphics/imaging/filters/downsampling.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "lens.h"

// --- [VALUES] --------------------------------------------------------------------------

namespace {

constexpr metal::sampler linear_clamp(metal::coord::pixel, metal::filter::linear, metal::address::clamp_to_edge);
constexpr metal::sampler linear_zero(metal::coord::normalized, metal::filter::linear, metal::address::clamp_to_zero);
constexpr constant uint ghost_limit = 64U;

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [HIGHLIGHTS]

[[stitchable]] auto bright_pass(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 { return float4(parameters_of<Bright_pass_parameters>(step)(color), 0.0F); }

[[kernel]] void glare_source(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float, metal::access::read> coverage [[texture(2)]],
    constant Glare_source& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const Glare_source record = parameters;
    const float share = metal::is_null_texture(coverage) ? 1.0F : coverage.read(position).r;
    const float3 light = share > 0.0F ? share * record.bright(display_decoded_premultiplied(picture.read(position), record.encoding)) : float3(0.0F);
    output.write(float4(light, record.opacity * metal::saturate(metal::max3(light.r, light.g, light.b))), position);
}

[[kernel]] void glare_join(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float, metal::access::read> spread [[texture(2)]],
    metal::texture2d<float, metal::access::read> source [[texture(3)]],
    metal::texture2d<float, metal::access::read> green [[texture(4)]],
    metal::texture2d<float, metal::access::read> blue [[texture(5)]],
    constant Glare_join& parameters [[buffer(0)]],
    constant float4& tint [[buffer(1)]]) {
    const uint2 position = grid_position();
    const Glare_join record = parameters;
    const float4 light = spread.read(position);
    const float4 layered(light.r, metal::is_null_texture(green) ? light.g : green.read(position).g, metal::is_null_texture(blue) ? light.b : blue.read(position).b, light.a);
    const float3 emitted = record.core > 0.0F ? source.read(position).rgb : float3(0.0F);
    output.write(display_encoded_premultiplied(record(display_decoded_premultiplied(picture.read(position), record.source), layered, emitted, tint), record.destination), position);
}

// --- [PYRAMID]

[[kernel]] void bloom_downsample(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::sample> finer [[texture(1)]], constant Bloom_downsample& record [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 scale = float2(texture_extent(finer)) / float2(texture_extent(output));
    const bool2 reduced = scale != 1.0F;
    const auto tap = [&](const float2 at, const float weight) { return weight * metal::float2x4(finer.sample(linear_clamp, at), float4(1.0F)); };
    const auto response = [&](const float4 color) { return record.weighted != 0U ? 1.0F / (1.0F + metal::max(0.0F, metal::max3(color.r, color.g, color.b))) : 1.0F; };
    const auto averaged = [&] { return restrained_mean(tap, (float2(position) + 0.5F) * scale, metal::select(float2(0.0F), 0.5F * scale, reduced), response); };
    output.write(metal::any(reduced) ? averaged() : finer.read(position), position);
}

[[kernel]] void bloom_merge(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> fine [[texture(1)]],
    metal::texture2d<float, metal::access::sample> coarse [[texture(2)]],
    constant Bloom_merge& record [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 scale = float2(texture_extent(coarse)) / float2(texture_extent(output));
    const float4 kept = record.weight < 1.0F ? fine.read(position) : float4(0.0F);
    const auto spread = [&] { return float4(float3(record.tint), 1.0F) * cubic_bspline_pixel(coarse, (float2(position) + 0.5F) * scale, scale != 1.0F); };
    output.write(record.weight > 0.0F ? metal::mix(kept, spread(), record.weight) : kept, position);
}

// --- [LENS_GHOSTS]

[[kernel]] void ghost_copies(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> narrow [[texture(1)]],
    metal::texture2d<float, metal::access::sample> wide [[texture(2)]],
    constant Ghost_copies& record [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 extent = float2(texture_extent(output));
    const float2 offset = pixel_offset(position, extent);
    const float2 detail = float2(metal::max(texture_extent(narrow), texture_extent(wide))) / extent;
    const Steps<ghost_limit> steps(float(record.count));
    const float3 light = fold(steps, float3(0.0F), [&](const uint copy, const float3 held) {
        const float place = float(copy) / float(metal::max(steps.count, 2U) - 1U);
        const float size = metal::mix(record.first, record.last, place);
        const float2 edge = 0.5F * extent * metal::abs(size);
        const float2 low = metal::max(offset - 0.5F, -edge);
        const float2 high = metal::min(offset + 0.5F, edge);
        const float2 area = metal::max(high - low, 0.0F);
        const auto sample_ghost = [&](const float2 centered, const float shift) {
            const float2 at = metal::fma(centered, float2(1.0F + shift), 0.5F);
            return metal::mix(place < 1.0F ? narrow.sample(linear_zero, at).rgb : float3(0.0F), place > 0.0F ? wide.sample(linear_zero, at).rgb : float3(0.0F), place);
        };
        const auto ghost_response = [&](const float2 centered) {
            const float fade = 1.0F - metal::length_squared(2.0F * centered);
            const auto dispersed = [&] { return float3(sample_ghost(centered, -record.shift).r, sample_ghost(centered, 0.0F).g, sample_ghost(centered, record.shift).b); };
            return fade > 0.0F ? fade * (record.shift == 0.0F ? sample_ghost(centered, 0.0F) : dispersed()) : float3(0.0F);
        };
        const auto integrate_ghost = [&] {
            const float2 footprint = area / metal::abs(size);
            const float2 texels = footprint * detail * (1.0F + metal::abs(record.shift));
            const float2 unresolved = footprint * metal::sqrt(1.0F - 1.0F / metal::max(texels * texels, 1.0F)) / extent;
            const float2 middle = 0.5F * (low + high) / (size * extent);
            const float3 coating = metal::select(float3(1.0F - record.modulation), float3(1.0F), copy % 3U == uint3(0U, 1U, 2U));
            return coating * (metal::any(unresolved > 0.0F) ? box_average(ghost_response, middle, unresolved) : ghost_response(middle)) * (area.x * area.y);
        };
        return metal::all(area > 0.0F) ? held + integrate_ghost() : held;
    });
    output.write(float4(light / float(metal::max(steps.count, 1U)), 0.0F), position);
}
