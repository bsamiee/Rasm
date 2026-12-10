#include "metal/shaders/compute/color/composite.h"
#include "metal/shaders/shared/hash.h"
#include "metal/shaders/shared/shader_types.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

// --- [PORTER_DUFF]

auto shares(const Pixel_alpha_composition_mode_code mode, const float source, const float backdrop) -> float2 {
    switch (mode) {
    case pixel_alpha_composition_mode_code_src_over:
        return float2(1.0F, 1.0F - source);
    case pixel_alpha_composition_mode_code_src:
        return float2(1.0F, 0.0F);
    case pixel_alpha_composition_mode_code_src_atop:
        return float2(backdrop, 1.0F - source);
    case pixel_alpha_composition_mode_code_src_in:
        return float2(backdrop, 0.0F);
    case pixel_alpha_composition_mode_code_src_out:
        return float2(1.0F - backdrop, 0.0F);
    case pixel_alpha_composition_mode_code_dest:
        return float2(0.0F, 1.0F);
    case pixel_alpha_composition_mode_code_dest_atop:
        return float2(1.0F - backdrop, source);
    case pixel_alpha_composition_mode_code_dest_over:
        return float2(1.0F - backdrop, 1.0F);
    case pixel_alpha_composition_mode_code_dest_in:
        return float2(0.0F, source);
    case pixel_alpha_composition_mode_code_dest_out:
        return float2(0.0F, 1.0F - source);
    case pixel_alpha_composition_mode_code_clear:
        return float2(0.0F);
    case pixel_alpha_composition_mode_code_xor:
        return float2(1.0F - backdrop, 1.0F - source);
    case pixel_alpha_composition_mode_code_plus:
        return float2(1.0F);
    }
}

// --- [MASKS]

auto started(const Mask_operation_code operation) -> float {
    switch (operation) {
    case mask_operation_code_add:
        return 0.0F;
    case mask_operation_code_subtract:
        return 1.0F;
    case mask_operation_code_multiply:
        return 1.0F;
    }
}

auto joined(const Mask_operation_code operation, const float mask, const float key) -> float {
    switch (operation) {
    case mask_operation_code_add:
        return metal::max(mask, key);
    case mask_operation_code_subtract:
        return metal::max(mask - key, 0.0F);
    case mask_operation_code_multiply:
        return mask * key;
    }
}

auto keyed(const Mask_parameters mask, const float4 stored) -> float {
    switch (mask.key) {
    case mask_key_code_alpha:
        return metal::saturate(stored.a);
    case mask_key_code_lightness:
        return stored.a == 0.0F ? 0.0F : metal::saturate(metal::dot(float3(mask.luminance), stored.rgb) * (stored.a > 0.0F && stored.a < 1.0F ? 1.0F : stored.a));
    case mask_key_code_luminance: {
        const float4 straight = unassociated(stored);
        const float level = metal::dot(float3(mask.luminance), straight.rgb);
        return straight.a > 0.0F && level >= mask.levels.x && level <= mask.levels.y ? 1.0F : 0.0F;
    }
    case mask_key_code_clipping: {
        const float4 straight = unassociated(stored);
        return straight.a > 0.0F && (metal::min3(straight.r, straight.g, straight.b) < mask.levels.x || metal::max3(straight.r, straight.g, straight.b) >= mask.levels.y) ? 1.0F : 0.0F;
    }
    }
}

auto matte(const rasm_metal_table_texture texture, const float4 backdrop, const uint2 position) -> float4 {
    return metal::is_null_texture(texture) ? backdrop : position.x < texture.get_width() && position.y < texture.get_height() ? texture.read(position) : float4(0.0F);
}

auto weight(const Composited_parameters parameters, const device uchar* record, const float4 backdrop, const uint2 position) -> float {
    float masked = 1.0F;
    for (uint index = 0; index < parameters.masks; ++index) {
        const Mask_parameters mask = parameters_of<Mask_parameters>(record);
        const float key = keyed(mask, matte(mask.matte, backdrop, position));
        masked = joined(mask.operation, index == 0 ? started(mask.operation) : masked, mask.inverted != 0 ? 1.0F - key : key);
        record = next_record(record);
    }
    return masked;
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void composited(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                           metal::texture2d<float, metal::access::read> backdrop [[texture(1)]],
                           metal::texture2d<float, metal::access::read> layer [[texture(2)]],
                           const device uchar* steps [[buffer(0)]],
                           constant rasm_metal_grid_origin& origin [[buffer(1)]],
                           const uint2 within [[thread_position_in_grid]]) {
    const Composited_parameters parameters = *reinterpret_cast<const device Composited_parameters*>(steps);
    const device uchar* const masks = steps + (sizeof(Composited_parameters) + sizeof(rasm_metal_step_header) - 1U) / sizeof(rasm_metal_step_header) * sizeof(rasm_metal_step_header);
    const uint2 position = grid_position(within, origin);
    const float4 under = backdrop.read(position);
    const bool covered = position.x < layer.get_width() && position.y < layer.get_height();
    const float4 over = covered ? layer.read(position) : float4(0.0F);
    const float coverage = over.a != 0.0F && parameters.opacity != 0.0F ? parameters.opacity * weight(parameters, masks, under, position) : 0.0F;
    const float amount = parameters.mode == blending_mode_code_dissolve && coverage != 0.0F ? (uniforms(int4(int2(position), 0, 0), 0U).x < coverage * over.a ? 1.0F / over.a : 0.0F) : coverage;
    const float2 factors = shares(parameters.alpha, amount == 0.0F ? 0.0F : amount * over.a, under.a);
    const float source_factor = amount == 0.0F || factors.x == 0.0F ? 0.0F : amount * factors.x;
    const bool overlap = source_factor != 0.0F && under.a != 0.0F && parameters.mode != blending_mode_code_normal && parameters.mode != blending_mode_code_dissolve;
    const float3 mixed = overlap ? over.a * blend(parameters.mode, unassociated(under).rgb, unassociated(over).rgb) : float3(0.0F);
    const float3 source = !overlap ? over.rgb : under.a == 1.0F ? mixed : (1.0F - under.a) * over.rgb + under.a * mixed;
    const float3 color = source_factor != 0.0F ? source_factor * source : float3(0.0F);
    const bool has_destination = factors.y != 0.0F && under.a != 0.0F;
    const float3 destination = has_destination ? factors.y * under.rgb : float3(0.0F);
    const float alpha = (source_factor == 0.0F ? 0.0F : source_factor * over.a) + (has_destination ? factors.y * under.a : 0.0F);
    output.write(float4(color + destination, metal::min(alpha, 1.0F)), position);
}
