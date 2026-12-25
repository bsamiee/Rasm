#include <metal_stdlib>

#include "graphics/imaging/painting/watercolor.h"
#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/hash.h"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float thinnest_light = 1e-5F;

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void watercolor(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> pigment [[texture(1)]],
    metal::texture2d<float> paper [[texture(2)]],
    metal::texture2d<float, metal::access::read> numbers [[texture(3), function_constant(region_numbers)]],
    metal::texture2d<uint, metal::access::read> labels [[texture(3), function_constant(region_labels)]],
    const constant Watercolor& record [[buffer(0)]]) {
    constexpr metal::sampler tiled(metal::coord::normalized, metal::address::repeat, metal::filter::linear);
    const uint2 id = grid_position();
    const float2 at = shading::sample_position(id);
    const Region_mask regions{numbers, labels};
    const uint owner = regions(int2(id));
    const float4 center = pigment.read(id);
    const auto wave = [&](const uint index) { return gradient_noise(at / record.scale, branch(record.seed, index)); };
    const float2 wander = record.bleed > 0.0F ? record.bleed * float2(wave(0U), wave(1U)) : float2(0.0F);
    const auto sample = [&](const float2 point) { return regions.sampled(pigment, owner, point, center); };
    const float4 paint = unpremultiply(sample(at + wander));
    const auto ends = [&](const auto... step) { return (... || (regions(int2(id) + step) != owner)); };
    const auto edge = [&] {
        const auto lightness = [&](const float2 point) { return metal::dot(unpremultiply_translucent(sample(point)).rgb, float3(record.luminance)); };
        const bool border = Region_mask::bound() && ends(int2(1, 0), int2(0, 1), int2(-1, 0), int2(0, -1));
        return border ? 1.0F : metal::smoothstep(record.edge_least, record.edge_most, metal::length(central_difference(lightness, at + wander, 1.0F)));
    };
    const auto valley = [&] {
        const float2 extent = float2(texture_extent(pigment));
        const float2 place = rotation(record.paper_angle) * (at - 0.5F * extent) / extent + 0.5F;
        return paper.sample(tiled, place * record.paper_repeat).r - 0.5F;
    };
    const float gathered = record.edge_darkening > 0.0F || record.bloom > 0.0F ? edge() * (record.edge_darkening + record.bloom * wave(2U)) : 0.0F;
    const float density = metal::max(0.0F, 1.0F + gathered + (record.granulation > 0.0F ? record.granulation * valley() : 0.0F));
    const float3 light = metal::powr(metal::clamp(paint.rgb, thinnest_light, 1.0F), float3(density)) + metal::max(paint.rgb - 1.0F, 0.0F);
    output.write(float4(light * paint.a, paint.a), id);
}
