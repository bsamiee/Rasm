#include "metal/shaders/color/blend.h"
#include "metal/shaders/shared/hash.h"
#include "metal/shaders/shared/shader_types.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

// --- [PORTER_DUFF]

auto shares(const PixelAlphaCompositionModeCode mode, const float source, const float backdrop) -> float2 {
    switch (mode) {
    case PixelAlphaCompositionModeCodeSrcOver:
        return float2(1.0F, 1.0F - source);
    case PixelAlphaCompositionModeCodeSrc:
        return float2(1.0F, 0.0F);
    case PixelAlphaCompositionModeCodeSrcAtop:
        return float2(backdrop, 1.0F - source);
    case PixelAlphaCompositionModeCodeSrcIn:
        return float2(backdrop, 0.0F);
    case PixelAlphaCompositionModeCodeSrcOut:
        return float2(1.0F - backdrop, 0.0F);
    case PixelAlphaCompositionModeCodeDest:
        return float2(0.0F, 1.0F);
    case PixelAlphaCompositionModeCodeDestAtop:
        return float2(1.0F - backdrop, source);
    case PixelAlphaCompositionModeCodeDestOver:
        return float2(1.0F - backdrop, 1.0F);
    case PixelAlphaCompositionModeCodeDestIn:
        return float2(0.0F, source);
    case PixelAlphaCompositionModeCodeDestOut:
        return float2(0.0F, 1.0F - source);
    case PixelAlphaCompositionModeCodeClear:
        return float2(0.0F);
    case PixelAlphaCompositionModeCodeXor:
        return float2(1.0F - backdrop, 1.0F - source);
    case PixelAlphaCompositionModeCodePlus:
        return float2(1.0F);
    }
}

// --- [MASKS]

auto started(const MaskOperationCode operation) -> float {
    switch (operation) {
    case MaskOperationCodeAdd:
        return 0.0F;
    case MaskOperationCodeSubtract:
        return 1.0F;
    case MaskOperationCodeMultiply:
        return 1.0F;
    }
}

auto joined(const MaskOperationCode operation, const float mask, const float key) -> float {
    switch (operation) {
    case MaskOperationCodeAdd:
        return metal::max(mask, key);
    case MaskOperationCodeSubtract:
        return metal::max(mask - key, 0.0F);
    case MaskOperationCodeMultiply:
        return mask * key;
    }
}

auto keyed(const device MaskParameters& mask, const float4 stored) -> float {
    switch (mask.Key) {
    case MaskKeyCodeAlpha:
        return metal::saturate(stored.a);
    case MaskKeyCodeLightness:
        return stored.a == 0.0F ? 0.0F : metal::saturate(metal::dot(float3(mask.Luminance), stored.rgb) * (stored.a > 0.0F && stored.a < 1.0F ? 1.0F : stored.a));
    case MaskKeyCodeLuminance: {
        const float4 straight = unassociated(stored);
        const float level = metal::dot(float3(mask.Luminance), straight.rgb);
        return straight.a > 0.0F && level >= mask.Levels.x && level <= mask.Levels.y ? 1.0F : 0.0F;
    }
    case MaskKeyCodeClipping: {
        const float4 straight = unassociated(stored);
        return straight.a > 0.0F && (metal::min3(straight.r, straight.g, straight.b) < mask.Levels.x || metal::max3(straight.r, straight.g, straight.b) >= mask.Levels.y) ? 1.0F : 0.0F;
    }
    }
}

auto matte(const TableTexture texture, const float4 backdrop, const uint2 position) -> float4 {
    return metal::is_null_texture(texture) ? backdrop : position.x < texture.get_width() && position.y < texture.get_height() ? texture.read(position) : float4(0.0F);
}

auto weight(const device CompositedParameters& parameters, const float4 backdrop, const uint2 position) -> float {
    const device uchar* record = records_after(parameters);
    float masked = 1.0F;
    for (uint index = 0; index < parameters.Masks; ++index) {
        const device MaskParameters& mask = parameters_of<MaskParameters>(record);
        const float key = keyed(mask, matte(mask.Matte, backdrop, position));
        masked = joined(mask.Operation, index == 0 ? started(mask.Operation) : masked, mask.Inverted != 0 ? 1.0F - key : key);
        record = next_record(record);
    }
    return masked;
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void composited(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                           metal::texture2d<float, metal::access::read> backdrop [[texture(1)]],
                           metal::texture2d<float, metal::access::read> layer [[texture(2)]],
                           const device CompositedParameters& parameters [[buffer(0)]],
                           constant GridOrigin& origin [[buffer(1)]],
                           const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const float4 under = backdrop.read(position);
    const bool covered = position.x < layer.get_width() && position.y < layer.get_height();
    const float4 over = covered ? layer.read(position) : float4(0.0F);
    const float coverage = over.a != 0.0F && parameters.Opacity != 0.0F ? parameters.Opacity * weight(parameters, under, position) : 0.0F;
    const float amount = parameters.Mode == BlendingModeCodeDissolve && coverage != 0.0F ? (uniforms(int4(int2(position), 0, 0), 0U).x < coverage * over.a ? 1.0F / over.a : 0.0F) : coverage;
    const float2 factors = shares(parameters.Alpha, amount == 0.0F ? 0.0F : amount * over.a, under.a);
    const float source_factor = amount == 0.0F || factors.x == 0.0F ? 0.0F : amount * factors.x;
    const bool overlap = source_factor != 0.0F && under.a != 0.0F && parameters.Mode != BlendingModeCodeNormal && parameters.Mode != BlendingModeCodeDissolve;
    const float3 mixed = overlap ? over.a * blend(parameters.Mode, unassociated(under).rgb, unassociated(over).rgb) : float3(0.0F);
    const float3 source = !overlap ? over.rgb : under.a == 1.0F ? mixed : (1.0F - under.a) * over.rgb + under.a * mixed;
    const float3 color = source_factor != 0.0F ? source_factor * source : float3(0.0F);
    const bool has_destination = factors.y != 0.0F && under.a != 0.0F;
    const float3 destination = has_destination ? factors.y * under.rgb : float3(0.0F);
    const float alpha = (source_factor == 0.0F ? 0.0F : source_factor * over.a) + (has_destination ? factors.y * under.a : 0.0F);
    output.write(float4(color + destination, metal::min(alpha, 1.0F)), position);
}
