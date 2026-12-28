#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "statistics.h"

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto inside(const Sample_region region, const uint2 position) -> bool {
    const int2 at = int2(position);
    return metal::all(at >= int2(region.left, region.top) && at < int2(region.right, region.bottom));
}

auto covered_color(const float4 texel, const uint stored) -> float4 {
    const float4 color = stored != 0U ? unpremultiply(texel) : texel;
    return color.a > 0.0F && present(color) ? color : float4(0.0F);
}

auto sampled(const metal::texture2d<float, metal::access::read> source, const Sample_region region, const uint2 position, const uint stored = 0U) -> float4 {
    return inside(region, position) && metal::all(position < texture_extent(source)) ? covered_color(source.read(position), stored) : float4(0.0F);
}

auto measured(const metal::texture2d<float, metal::access::read> source, const uint2 position, const Luminance_samples parameters) -> float4 {
    const float4 color = sampled(source, parameters.region, position, parameters.stored);
    const float level = parameters.greatest != 0U ? channel_range(color.rgb).y : metal::dot(color.rgb, float3(parameters.weights));
    const float value = parameters.logarithmic != 0U ? metal::log2(metal::max(level, parameters.floor)) : level;
    return color.a > 0.0F && metal::isfinite(level) ? float4(float3(value), 1.0F) : float4(float3(parameters.uncovered), 0.0F);
}

auto measured(const metal::texture2d<float, metal::access::read> source, const uint2 position, const Color_samples parameters) -> float4 {
    const float4 color = sampled(source, parameters.region, position, parameters.stored);
    return float4(parameters.chroma != 0U ? float3(chroma(color.rgb), 0.0F, 0.0F) : color.rgb, float(color.a > 0.0F));
}

auto measured(const metal::texture2d<float, metal::access::read> source, const uint2 position, const Chromatic_band band) -> float4 {
    const float4 color = sampled(source, band.region, position);
    const float2 level = metal::max(float2(metal::dot(color.rgb, float3(band.luminance)), chroma(color.rgb)), 0.0F);
    const float2 exponent(band.luminance_power, band.chroma_power);
    const float2 power = metal::select(metal::powr(level, exponent), float2(1.0F), exponent == 0.0F);
    const float weight = color.a > 0.0F ? metal::max(metal::fma(band.gain, power.x * power.y, band.offset), 0.0F) : 0.0F;
    const float4 sample = weight * float4(color.rgb, 1.0F);
    return present(sample) ? sample : float4(0.0F);
}

auto measured(const metal::texture2d<float, metal::access::read> values, const uint2, const Reduced_value parameters) -> float4 {
    const float4 first = values.read(uint2(0U));
    const auto greatest = [&] { return values.read(uint2(1U, 0U)); };
    switch (parameters.reduced) {
    case reduction_mean:
        return first.a > 0.0F ? float4(first.rgb / first.a, first.a) : float4(0.0F);
    case reduction_minimum:
        return float4(first.rgb, greatest().a);
    case reduction_maximum:
        return greatest();
    }
}

auto measured(const metal::texture2d<float, metal::access::read> source, const uint2 position, const Clipping_samples parameters) -> float4 {
    const float4 color = covered_color(source.read(position), parameters.stored);
    const bool3 hit = metal::select(color.rgb < parameters.level, color.rgb >= parameters.level, bool3(parameters.above));
    return color.a > 0.0F ? float4(float3(hit), float(parameters.tallied == 0U || metal::any(hit))) : float4(0.0F);
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [COLOR_MEASUREMENTS]

template <typename Parameters>
[[kernel]] void measured_texels(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> source [[texture(1)]], constant Parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    output.write(measured(source, position, parameters), position);
}

INSTANTIATE("luminance_samples", kernel, measured_texels, Luminance_samples);
INSTANTIATE("color_samples", kernel, measured_texels, Color_samples);
INSTANTIATE("chromatic_band", kernel, measured_texels, Chromatic_band);
INSTANTIATE("clipping_samples", kernel, measured_texels, Clipping_samples);
INSTANTIATE("reduced_value", kernel, measured_texels, Reduced_value);

[[kernel]] void difference_samples(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> reference [[texture(2)]],
    constant Color_samples& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 color = sampled(source, parameters.region, position, parameters.stored);
    const float4 other = sampled(reference, parameters.region, position, parameters.stored);
    const float3 delta = metal::abs(color.rgb - other.rgb);
    const float sum = delta.r + delta.g + delta.b;
    const bool covered = color.a > 0.0F && other.a > 0.0F && metal::isfinite(sum);
    output.write(covered ? float4(channel_range(delta).y, sum, 0.0F, 1.0F) : float4(0.0F), position);
}

// --- [EXPOSURE_METERING]

[[kernel]] void metering_samples(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> levels [[texture(1)]],
    metal::texture2d<float, metal::access::read> bounds [[texture(2)]],
    constant Metering_samples& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 level = levels.read(position);
    const bool kept = level.a > 0.0F && level.x >= bounds.read(uint2(0U)).x && level.x <= bounds.read(uint2(1U, 0U)).x;
    const float weight = kept ? metal::select(parameters.border, 1.0F, inside(parameters.center, position)) : 0.0F;
    output.write(weight * float4(float3(metal::log2(metal::max(level.x, parameters.floor))), 1.0F), position);
}

[[kernel]] void exposure_adapted(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> measured [[texture(1)]],
    metal::texture2d<float, metal::access::read> previous [[texture(2)]],
    constant Exposure_adaptation& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 seen = measured.read(position);
    const float4 held = previous.read(position);
    const float wanted = metal::clamp(seen.x, parameters.least, parameters.most);
    const float seconds = wanted > held.x ? parameters.brightening : parameters.darkening;
    const bool carried = held.a > 0.0F && metal::isfinite(held.x) && parameters.elapsed > 0.0F && seconds > 0.0F;
    const float level = carried ? metal::mix(wanted, held.x, metal::exp(-parameters.elapsed / seconds)) : wanted;
    output.write(seen.a > 0.0F ? float4(float3(level), 1.0F) : held, position);
}
