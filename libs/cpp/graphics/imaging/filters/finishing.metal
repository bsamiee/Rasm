#include "finishing.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr metal::sampler linear_uv(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
constexpr metal::sampler linear_pixels(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_antialias_signal(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> source [[texture(1)]], constant Antialias& settings [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    output.write(float4(edge_signal(source.read(pixel), settings), 0.0F, 1.0F), pixel);
}

[[kernel]] void imaging_antialias(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> signal [[texture(2)]],
    metal::texture2d<float> protection [[texture(3)]],
    constant Antialias& settings [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const float2 texel = 1.0F / float2(texture_extent(output));
    const auto texels = [](const auto picture) { return [=](const float2 point) { return clamped(picture, int2(metal::floor(point))); }; };
    const auto held = [&](const float2 point) { return metal::is_null_texture(protection) ? 0.0F : protection.sample(linear_uv, point * texel).r; };
    output.write(antialiased([&](const float2 point) { return texels(signal)(point).xy; }, texels(source), held, shading::sample_position(pixel), 1.0F, settings), pixel);
}

[[kernel]] void imaging_deband(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float> source [[texture(1)]], constant imaging_debanding& settings [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const auto tap = [&](const float2 point) { return transfer_encoded(source.sample(linear_pixels, point), settings.output); };
    output.write(transfer_decoded(debanded(tap, shading::sample_position(pixel), int2(pixel), settings.deband), settings.output), pixel);
}

[[kernel]] void imaging_sharpen(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> input [[texture(1)]],
    constant Adaptive_sharpen_parameters& record [[buffer(0)]]) {
    const uint2 position = grid_position();
    output.write(sharpened_detail(input.read(position), record, [&](const float2 offset) { return input.sample(linear_pixels, shading::sample_position(position) + offset); }), position);
}
