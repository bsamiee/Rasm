#include "graphics/effects/finishing_operations.h"
#include "graphics/imaging/finish/restoration.h"
#include "graphics/imaging/grid.h"
#include "graphics/shading/sampling.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr metal::sampler restoration_pixel(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
constexpr metal::sampler restoration_uv(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void deband(const metal::texture2d<float, metal::access::write> output [[texture(0)]], const metal::texture2d<float> source [[texture(1)]], const constant Deband& settings [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const auto tap = [&](const float2 point) { return source.sample(restoration_pixel, point); };
    const float2 center = float2(pixel) + 0.5F;
    const float4 original = tap(center);
    const bool active = original.a > 0.0F && (settings.radius > 0.0F || settings.dither != 0.0F);
    output.write(active ? finishing::deband(tap, center, int2(pixel), settings) : original, pixel);
}

[[kernel]] void antialias(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float> source [[texture(1)]],
    const metal::texture2d<float> protection [[texture(2)]],
    const constant Antialias& settings [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const float2 texel = 1.0F / float2(texture_extent(output));
    output.write(finishing::edge_antialias([&](const float2 point) { return source.sample(restoration_pixel, point); },
                     [&](const float2 point) { return protection.sample(restoration_uv, point * texel).r; },
                     [&](const float3 rgb) { return metal::dot(settings.encoded != 0U ? rgb : srgb_encoded(rgb), float3(settings.luminance)); },
                     float2(pixel) + 0.5F,
                     1.0F,
                     settings),
        pixel);
}

[[kernel]] void gain_encode(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float> standard [[texture(1)]],
    const metal::texture2d<float> alternate [[texture(2)]],
    const constant Gain_encode& settings [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const float2 uv = (float2(pixel) + 0.5F) / float2(texture_extent(output));
    const float3 luminance = settings.luminance;
    const float4 gain = finishing::gain_encoded(standard.sample(restoration_uv, uv), alternate.sample(restoration_uv, uv), settings, [&](const float3 rgb) {
        return metal::any(luminance != 0.0F) ? float3(metal::dot(rgb, luminance)) : rgb;
    });
    output.write(gain, pixel);
}

[[kernel]] void gain_decode(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float> standard [[texture(1)]],
    const metal::texture2d<float> gain [[texture(2)]],
    const constant Gain_decode& settings [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const float2 uv = (float2(pixel) + 0.5F) / float2(texture_extent(output));
    const float4 color = standard.sample(restoration_uv, uv);
    const auto decoded = [&] {
        const float3 sampled = unpremultiply(gain.sample(restoration_uv, uv)).rgb;
        return finishing::gain_applied(color, gain_channels(sampled, settings.channels), settings);
    };
    output.write(settings.weight > 0.0F && color.a > 0.0F ? decoded() : color, pixel);
}

[[kernel]] void light_leak(const metal::texture2d<float, metal::access::write> output [[texture(0)]], const constant Light_leak& settings [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const float2 extent = float2(texture_extent(output));
    const float exposure = finishing::light_leak((float2(pixel) + 0.5F) / extent, extent.x / extent.y, settings.light);
    output.write(float4(float3(settings.color) * exposure, 1.0F), pixel);
}

[[kernel]] void engraving(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> source [[texture(1)]],
    const metal::texture2d<float, metal::access::read> palette [[texture(2)]],
    const metal::texture2d<float> relief [[texture(3)]],
    const constant Engraving& settings [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const float2 point = float2(pixel) + 0.5F;
    const float2 texel = 1.0F / float2(texture_extent(output));
    const float4 color = source.read(pixel);
    const auto printed = [&] {
        const float2 bend = engraving_relief(point, settings, [&](const float2 at) { return relief.sample(restoration_uv, at * texel); });
        return finishing::line_engraving(color, point, bend, 1.0F, palette.read(uint2(0U, 0U)), palette.read(uint2(1U, 0U)), settings);
    };
    output.write(color.a > 0.0F ? printed() : color, pixel);
}
