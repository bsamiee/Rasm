#include <metal_stdlib>

#include "graphics/effects/environment/stars.h"
#include "graphics/effects/particles/populations.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/sampling.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/stars.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void star_instrument_spread(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    constant star_instrument& instrument [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 extent = float2(texture_extent(output));
    const float2 texel = 2.0F * instrument.field / extent;
    const Pupil pupil(instrument);
    const Steps<star_instrument_samples * star_instrument_samples> taps(instrument.samples * instrument.samples);
    const auto sequence = sample_sequence(position, 0U, 0U, taps.count);
    const float3 total = fold(taps, float3(0.0F), [&](const uint index, const float3 held) {
        const float2 direction = (float2(position) + sequence(index).square - 0.5F * extent) * texel;
        const float3 wavelengths = float3(instrument.wavelength) * (1.0F + instrument.bandwidth * (sequence(index, 1U).square.x - 0.5F));
        return held + float3(pupil.energy(direction, wavelengths.x), pupil.energy(direction, wavelengths.y), pupil.energy(direction, wavelengths.z));
    });
    output.write(float4(total * (texel.x * texel.y / float(taps.count)), 0.0F), position);
}

[[kernel]] void star_instrument_reach(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> spread [[texture(1)]]) {
    const uint2 position = grid_position();
    const int side = int(spread.get_width());
    constexpr uint widest = uint(star_instrument_rings) + 1U;
    const int middle = side / 2;
    const uint span = metal::min(uint(middle) + 1U, widest);
    const auto brightest = [&] {
        return fold(Steps<widest * widest>(span * span), 0.0F, [&](const uint index, const float held) {
            const int2 away(int(index % span), int(index / span));
            const auto level = [&](const int across, const int down) {
                const float3 light = spread.read(uint2(metal::min(middle + int2(across, down), side - 1))).rgb;
                return metal::max3(light.r, light.g, light.b);
            };
            const auto beside = [&] { return metal::max(metal::max(level(away.x, away.y), level(-away.x, away.y)), metal::max(level(away.x, -away.y), level(-away.x, -away.y))); };
            return metal::max(away.x, away.y) >= int(position.x) ? metal::max(held, beside()) : held;
        });
    };
    output.write(float4(spread.read(position).rgb, position.y == 0U && int(position.x) < side / 2 ? brightest() : 0.0F), position);
}

INSTANTIATE_STAGE("star_cull", object, element_cull, Star_drawing);
INSTANTIATE_STAGE("star_quads", mesh, element_quads, Star_drawing);

[[fragment]] auto star_fragment(const Drawn_element drawn [[stage_in]],
    metal::texture2d<float, metal::access::read> colors [[texture(0)]],
    const device population_element* const elements [[buffer(0)]],
    constant Star_drawing& drawing [[buffer(1)]]) -> float4 {
    const metal_star_parameters stars = drawing.stars;
    const population_element element = elements[drawn.index];
    const Scattered star = scattered(element);
    const float pixel = pixel_length(drawing.frame);
    const float2 smear = star_smear(stars, star.site, element.depth, element.scale);
    const auto tint = [&](const float draw) { return star_palette(colors.get_width(), draw, [&](const uint entry) { return colors.read(uint2(entry, 0U)).rgb; }); };
    return float4(star_radiance(stars, star, drawn.place - star.site, smear, star_reach(stars, star.size, star.gain, pixel), pixel, tint), 0.0F);
}
