#pragma once

#include <Hash.h>
#include <ShaderTypes.h>

// --- [MODELS] --------------------------------------------------------------------------

typedef struct PhosphorMaskParameters {
    float Gap;
    packed_float2 Period;
} PhosphorMaskParameters;

typedef struct RasterParameters {
    int32_t Lines;
    uint32_t Interlaced;
    int64_t Count;
    packed_float2 Beam;
    PhosphorMaskParameters Mask;
    float Pitch;
    float Strength;
    float Depth;
} RasterParameters;

typedef struct SnowParameters {
    int32_t Lines;
    float Length;
    float Amount;
    float Density;
    float Hum;
    float HumPhase;
    packed_float3 Luma;
    SeedParameters Seed;
} SnowParameters;

typedef struct CrossColorParameters {
    TableTexture Lowpass;
    float Subcarrier;
    float Phase;
    float Advance;
    int32_t Lines;
    uint32_t Alternates;
    uint32_t Odd;
    float Amount;
} CrossColorParameters;

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
// --- [LINES]

inline auto scanline(const uint row, const int32_t lines, const uint height) -> uint { return uint(ulong(row) * ulong(lines) / ulong(height)); }

// --- [PHOSPHORS]

inline auto phosphor_primitive(const float3 point, const float cycle, const float3 offset, const float open) -> float3 {
    const float3 cell = metal::floor(point / cycle);
    return cell * open + metal::clamp(point - cell * cycle - offset, float3(0.0f), float3(open));
}

inline auto phosphor_area(const float3 start, const float span, const float cycle, const float3 offset, const float open) -> float3 {
    const float3 at = metal::fmod(start, float3(cycle));
    return phosphor_primitive(at + span, cycle, offset, open) - phosphor_primitive(at, cycle, offset, open);
}

inline auto phosphor_triads(const PhosphorMaskParameters mask, const float2 at, const float span) -> float3 {
    return phosphor_area(float3(at.x), span, mask.Period.x, float3(0.0f, 1.0f, 2.0f) / 3.0f, 1.0f / 3.0f) * phosphor_area(float3(at.y), span, mask.Period.y, float3(0.0f), 1.0f - mask.Gap);
}

inline auto phosphor_coverage(const PhosphorMaskParameters mask, const uint2 position, const float pitch) -> float3 {
    const float span = 1.0f / pitch;
    const float2 at = float2(position) * span;
    return (phosphor_triads(mask, at, span) + phosphor_triads(mask, at + float2(mask.Period) / 2.0f, span)) * 3.0f / (span * span * (1.0f - mask.Gap));
}

// --- [RASTER]

inline auto raster_gain(const device RasterParameters& parameters, const uint2 position, const uint height) -> float3 {
    const float middle = float(height) / 2.0f;
    const float field = float(height) * (parameters.Interlaced != 0u ? 2.0f : 1.0f);
    const float span = float(parameters.Lines) / (field * parameters.Beam.y);
    const float phase = middle * float(parameters.Lines) / field + (parameters.Interlaced != 0u ? float(parameters.Count & 1) / 2.0f : 0.0f);
    const float whole = metal::floor(span);
    const float fraction = span - whole;
    const float sinc = ((int(whole) & 1) == 0 ? 1.0f : -1.0f) * metal::sinpi(metal::min(fraction, 1.0f - fraction)) / (2.0f * M_PI_F * span);
    const float lit = (1.0f - parameters.Depth * (0.5f + metal::cospi(2.0f * ((float(position.y) + 0.5f - middle) * span + phase)) * sinc))
                      / (parameters.Beam.x * parameters.Beam.y * (1.0f - parameters.Depth / 2.0f));
    return lit * metal::mix(float3(1.0f), phosphor_coverage(parameters.Mask, position, parameters.Pitch), float3(parameters.Strength));
}

// --- [SNOW]

inline auto snow_applied(const float4 color, const uint2 position, const uint2 extent, const device SnowParameters& parameters) -> float4 {
    const float along = (float(position.x) + 0.5f) / parameters.Length;
    const float cell = metal::floor(along);
    const float streak =
        uniforms(int4(int(cell), int(scanline(position.y, parameters.Lines, extent.y)), 0, 0), seeded(parameters.Seed)).x < parameters.Density ? parameters.Amount * (1.0f - (along - cell)) : 0.0f;
    const float hum = 1.0f - parameters.Hum * (1.0f + metal::cospi(2.0f * ((float(position.y) + 0.5f) / float(extent.y) + parameters.HumPhase))) / 2.0f;
    const float3 lit = metal::mix(color.rgb, float3(color.a), float3(streak));
    return float4(lit + (hum - 1.0f) * metal::dot(float3(parameters.Luma), lit), color.a);
}

// --- [CROSS_COLOR]

inline auto cross_color_applied(const float4 color, const uint2 position, const uint2 extent, const device CrossColorParameters& parameters) -> float4 {
    const uint line = scanline(position.y, parameters.Lines, extent.y);
    const float turn = metal::fract(parameters.Subcarrier / float(extent.x) * float(position.x)) + metal::fract(parameters.Phase + parameters.Advance * float(line));
    const float leak = parameters.Amount * (color.x - parameters.Lowpass.read(position).x);
    const bool inverted = parameters.Alternates != 0u && (parameters.Odd ^ (line & 1u)) != 0u;
    return float4(color.x, color.y + leak * metal::cospi(2.0f * turn), color.z + (inverted ? -leak : leak) * metal::sinpi(2.0f * turn), color.w);
}
#endif
