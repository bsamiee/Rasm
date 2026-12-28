#include <metal_stdlib>

#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"
#include "stars.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void star_instrument_spread(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant star_instrument& instrument [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 extent = float2(texture_extent(output));
    const float2 texel = 2.0F * instrument.field / extent;
    const Pupil pupil = Pupil::of(instrument);
    const Steps<star_instrument_samples * star_instrument_samples> taps(instrument.samples * instrument.samples);
    const auto sequence = sample_sequence(position, 0U, 0U, taps.count);
    const float3 total = fold(taps, float3(0.0F), [&](const uint index, const float3 held) {
        const float2 direction = (float2(position) + sequence(index).square - 0.5F * extent) * texel;
        const float3 wavelengths = float3(instrument.wavelength) * (1.0F + instrument.bandwidth * (sequence(index, 1U).square.x - 0.5F));
        return held + pupil.energy(direction, wavelengths);
    });
    output.write(float4(total * (texel.x * texel.y / float(taps.count)), 0.0F), position);
}

[[kernel]] void star_instrument_reach(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> spread [[texture(1)]]) {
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
