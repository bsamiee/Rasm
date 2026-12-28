#include "gain_maps.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr metal::sampler picture_uv(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void gain_encode(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float> standard [[texture(1)]],
    const metal::texture2d<float> alternate [[texture(2)]],
    const constant Gain_encode& settings [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const float2 uv = shading::sample_position(pixel) / float2(texture_extent(output));
    const float3 luminance = settings.luminance;
    const float4 gain = gain_encoded(
        standard.sample(picture_uv, uv), alternate.sample(picture_uv, uv), settings, [&](const float3 rgb) { return metal::any(luminance != 0.0F) ? float3(metal::dot(rgb, luminance)) : rgb; });
    output.write(gain, pixel);
}

[[kernel]] void gain_decode(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float> standard [[texture(1)]],
    const metal::texture2d<float> gain [[texture(2)]],
    const constant Gain_decode& settings [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const float2 uv = shading::sample_position(pixel) / float2(texture_extent(output));
    const float4 color = standard.sample(picture_uv, uv);
    const float4 stored = gain.sample(picture_uv, uv);
    const float4 lit = gain_applied(color, gain_channels(unpremultiply_translucent(stored).rgb, settings.channels), settings);
    output.write(metal::mix(color, lit, metal::saturate(stored.a)), pixel);
}
