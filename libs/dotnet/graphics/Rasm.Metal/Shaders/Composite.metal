#include <Blend.h>
#include <Hash.h>
#include <ShaderTypes.h>

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

// --- [PORTER_DUFF]

auto shares(const PixelAlphaCompositionModeCode mode, const float source, const float backdrop) -> float2 {
    switch (mode) {
    case PixelAlphaCompositionModeCodeSrcOver:
        return float2(1.0f, 1.0f - source);
    case PixelAlphaCompositionModeCodeSrc:
        return float2(1.0f, 0.0f);
    case PixelAlphaCompositionModeCodeSrcAtop:
        return float2(backdrop, 1.0f - source);
    case PixelAlphaCompositionModeCodeSrcIn:
        return float2(backdrop, 0.0f);
    case PixelAlphaCompositionModeCodeSrcOut:
        return float2(1.0f - backdrop, 0.0f);
    case PixelAlphaCompositionModeCodeDest:
        return float2(0.0f, 1.0f);
    case PixelAlphaCompositionModeCodeDestAtop:
        return float2(1.0f - backdrop, source);
    case PixelAlphaCompositionModeCodeDestOver:
        return float2(1.0f - backdrop, 1.0f);
    case PixelAlphaCompositionModeCodeDestIn:
        return float2(0.0f, source);
    case PixelAlphaCompositionModeCodeDestOut:
        return float2(0.0f, 1.0f - source);
    case PixelAlphaCompositionModeCodeClear:
        return float2(0.0f);
    case PixelAlphaCompositionModeCodeXor:
        return float2(1.0f - backdrop, 1.0f - source);
    case PixelAlphaCompositionModeCodePlus:
        return float2(1.0f);
    }
}

// --- [MASKS]

auto started(const MaskOperationCode operation) -> float {
    switch (operation) {
    case MaskOperationCodeAdd:
        return 0.0f;
    case MaskOperationCodeSubtract:
        return 1.0f;
    case MaskOperationCodeMultiply:
        return 1.0f;
    }
}

auto joined(const MaskOperationCode operation, const float mask, const float key) -> float {
    switch (operation) {
    case MaskOperationCodeAdd:
        return metal::max(mask, key);
    case MaskOperationCodeSubtract:
        return metal::max(mask - key, 0.0f);
    case MaskOperationCodeMultiply:
        return mask * key;
    }
}

auto keyed(const device MaskParameters& mask, const float4 stored) -> float {
    const float4 straight = unassociated(stored);
    switch (mask.Key) {
    case MaskKeyCodeAlpha:
        return metal::saturate(straight.a);
    case MaskKeyCodeLightness:
        return metal::saturate(metal::dot(float3(mask.Luminance), straight.rgb) * straight.a);
    case MaskKeyCodeLuminance: {
        const float level = metal::dot(float3(mask.Luminance), straight.rgb);
        return straight.a > 0.0f && level >= mask.Levels.x && level <= mask.Levels.y ? 1.0f : 0.0f;
    }
    case MaskKeyCodeClipping:
        return straight.a > 0.0f && (metal::min3(straight.r, straight.g, straight.b) < mask.Levels.x || metal::max3(straight.r, straight.g, straight.b) >= mask.Levels.y) ? 1.0f : 0.0f;
    }
}

auto matte(const TableTexture texture, const float4 backdrop, const uint2 position) -> float4 {
    return metal::is_null_texture(texture) ? backdrop : position.x < texture.get_width() && position.y < texture.get_height() ? texture.read(position) : float4(0.0f);
}

auto weight(const device CompositedParameters& parameters, const float4 backdrop, const uint2 position) -> float {
    const device uchar* record = records_after(parameters);
    float masked = 1.0f;
    for (uint index = 0; index < parameters.Masks; ++index) {
        const device MaskParameters& mask = parameters_of<MaskParameters>(record);
        const float key = keyed(mask, matte(mask.Matte, backdrop, position));
        masked = joined(mask.Operation, index == 0 ? started(mask.Operation) : masked, mask.Inverted != 0 ? 1.0f - key : key);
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
    const float4 over = covered ? layer.read(position) : float4(0.0f);
    const float coverage = covered ? parameters.Opacity * weight(parameters, under, position) : 0.0f;
    const float amount = parameters.Mode != BlendingModeCodeDissolve ? coverage : uniforms(int4(int2(position), 0, 0), 0u).x < coverage * over.a ? 1.0f / over.a : 0.0f;
    const float2 factors = shares(parameters.Alpha, amount * over.a, under.a);
    const float3 middle = parameters.Mode == BlendingModeCodeNormal ? over.rgb : over.a * blend(parameters.Mode, unassociated(under).rgb, unassociated(over).rgb);
    output.write(float4(amount * factors.x * ((1.0f - under.a) * over.rgb + under.a * middle) + factors.y * under.rgb, metal::min(factors.x * amount * over.a + factors.y * under.a, 1.0f)), position);
}
