#include "metal/shaders/compute/color/composite.h"
#include "metal/shaders/shared/hash.h"
#include "metal/shaders/shared/sampling.h"
#include "metal/shaders/shared/shader_types.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

// --- [PORTER_DUFF]

auto shares(const Pixel_alpha_composition_mode_code mode, const float source, const float backdrop) -> float2 {
    constexpr ulong codes = (0b11'01UL << (4U * pixel_alpha_composition_mode_code_src_over))
                            | (0b00'01UL << (4U * pixel_alpha_composition_mode_code_src))
                            | (0b11'10UL << (4U * pixel_alpha_composition_mode_code_src_atop))
                            | (0b00'10UL << (4U * pixel_alpha_composition_mode_code_src_in))
                            | (0b00'11UL << (4U * pixel_alpha_composition_mode_code_src_out))
                            | (0b01'00UL << (4U * pixel_alpha_composition_mode_code_dest))
                            | (0b10'11UL << (4U * pixel_alpha_composition_mode_code_dest_atop))
                            | (0b01'11UL << (4U * pixel_alpha_composition_mode_code_dest_over))
                            | (0b10'00UL << (4U * pixel_alpha_composition_mode_code_dest_in))
                            | (0b11'00UL << (4U * pixel_alpha_composition_mode_code_dest_out))
                            | (0b00'00UL << (4U * pixel_alpha_composition_mode_code_clear))
                            | (0b11'11UL << (4U * pixel_alpha_composition_mode_code_xor))
                            | (0b01'01UL << (4U * pixel_alpha_composition_mode_code_plus));
    const uint2 code = (uint2(uint(codes >> (4U * mode))) >> uint2(0U, 2U)) & 3U;
    const float2 covered = metal::select(float2(0.0F), float2(backdrop, source), code > 1U);
    return metal::select(covered, 1.0F - covered, bool2(code & 1U));
}

// --- [MASKS]

auto keyed(const Mask_parameters mask, const float4 stored) -> float {
    const float3 straight = unassociated(stored).rgb;
    const float2 levels = float2(metal::dot(float3(mask.luminance), stored.rgb), metal::dot(float3(mask.luminance), straight));
    const float lightness = levels.x * metal::select(stored.a, 1.0F, stored.a > 0.0F && stored.a < 1.0F);
    const bool within = levels.y >= mask.levels.x && levels.y <= mask.levels.y;
    const bool clipped = metal::any(bool2(metal::min3(straight.r, straight.g, straight.b) < mask.levels.x, metal::max3(straight.r, straight.g, straight.b) >= mask.levels.y));
    return metal::saturate(float4(stored.a, lightness, float2(within, clipped) * float(stored.a > 0.0F))[mask.key]);
}

auto weight(const device uchar* const steps, const float4 backdrop, const uint2 position) -> float {
    const uint masks = reinterpret_cast<const device Composited_parameters*>(steps)->masks;
    const device uchar* const first = step_after<Composited_parameters>(steps);
    const auto joined = [=](const float masked, const Mask_parameters mask) {
        const float held = keyed(mask, metal::is_null_texture(mask.matte) ? backdrop : texel(mask.matte, int2(position), rasm_metal_wrap_mode_code_black, rasm_metal_wrap_mode_code_black));
        const float key = metal::select(held, 1.0F - held, mask.inverted != 0U);
        return float3(metal::max(masked, key), metal::max(masked - key, 0.0F), masked * key)[mask.operation];
    };
    const auto merged = [=](const auto& self, const float masked, const device uchar* const record, const uint remaining) -> float {
        return remaining > 0U ? self(self, joined(masked, parameters_of<Mask_parameters>(record)), next_record(record), remaining - 1U) : masked;
    };
    return merged(merged, float(masks == 0U || parameters_of<Mask_parameters>(first).operation != mask_operation_code_add), first, masks);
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
    const uint2 position = grid_position(within, origin);
    const float4 under = backdrop.read(position);
    const float4 over = texel(layer, int2(position), rasm_metal_wrap_mode_code_black, rasm_metal_wrap_mode_code_black);
    const auto scaled = [](const float factor, const auto value) { return factor != 0.0F ? factor * value : decltype(factor * value)(0.0F); };
    const float coverage = over.a != 0.0F && parameters.opacity != 0.0F ? parameters.opacity * weight(steps, under, position) : 0.0F;
    const float amount = parameters.mode == blending_mode_code_dissolve ? metal::select(0.0F, 1.0F / over.a, unit_draws(hashed(int4(int2(position), 0, 0), 0U)).x < coverage * over.a) : coverage;
    const float2 factors = shares(parameters.alpha, scaled(amount, over.a), under.a);
    const float source_factor = scaled(amount, factors.x);
    const auto blended = [&] {
        const float3 mixed = over.a * blend(parameters.mode, unassociated(under).rgb, unassociated(over).rgb);
        return metal::select((1.0F - under.a) * over.rgb + under.a * mixed, mixed, bool3(under.a == 1.0F));
    };
    const bool overlap = source_factor != 0.0F && under.a != 0.0F && parameters.mode != blending_mode_code_normal && parameters.mode != blending_mode_code_dissolve;
    const float4 total = scaled(source_factor, float4(overlap ? blended() : over.rgb, over.a)) + scaled(metal::select(0.0F, factors.y, under.a != 0.0F), under);
    output.write(float4(total.rgb, metal::min(total.a, 1.0F)), position);
}
