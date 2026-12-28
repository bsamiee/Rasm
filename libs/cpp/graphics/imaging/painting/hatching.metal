#include <metal_stdlib>

#include "graphics/imaging/analysis/stripes.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/textures.h"
#include "hatching.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr metal::sampler relief_uv(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_hatching(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float> relief [[texture(2)]],
    metal::array<metal::texture2d<float, metal::access::read>, hatch_most_layers> stripes [[texture(3)]],
    metal::array<metal::texture2d<float, metal::access::read>, hatch_most_layers> waves [[texture(19)]],
    metal::texture2d<float, metal::access::read> outlines [[texture(35)]],
    const constant Hatching& record [[buffer(0)]],
    const constant Hatch_layer* const layers [[buffer(1)]]) {
    const uint2 position = grid_position();
    const float2 point = shading::sample_position(position);
    const float2 pixel = 1.0F / float2(texture_extent(output));
    const float4 color = source.read(position);
    const auto drawn = [&] {
        const float darkness = 1.0F - metal::saturate(luminance(color, float3(record.luminance)));
        const float2 shift = relief_shift(point, record, [&](const float2 at) { return relief.sample(relief_uv, at * pixel); });
        const auto rows = [&](const uint index, const Hatch_layer layer) {
            const auto followed = [&] { return solved_rows(stripes[index], waves[index], point * pixel, pixel, layer.stagger, Outline_marks{outlines}); };
            const Solved_rows found = metal::is_null_texture(stripes[index]) ? straight_hatching(record, layer, point, 1.0F).rows : followed();
            const float2 moved(metal::dot(found.place.along, shift), metal::dot(found.place.across, shift));
            return Hatched_rows<Stripe_numbers>{found, {stripes[index], waves[index], found.place, moved, point * pixel, pixel, layer.stagger}};
        };
        const float ink = hatched(record, [&](const uint index) { return Hatch_layer(layers[index]); }, rows, shift, darkness);
        return metal::mix(float4(record.paper), float4(record.ink), ink) * color.a;
    };
    output.write(color.a > 0.0F ? drawn() : color, position);
}
