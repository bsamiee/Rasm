#include "graphics/imaging/color/composite.h"
#include "graphics/shading/color.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/sampling.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

// --- [MASKS]

auto keyed(const Mask_parameters mask, const float4 stored) -> float {
    const float3 straight = unpremultiply_translucent(stored).rgb;
    const auto level = [&] { return metal::dot(float3(mask.luminance), straight); };
    switch (mask.key) {
    case mask_key_code_alpha:
        return metal::saturate(stored.a);
    case mask_key_code_lightness:
        return metal::saturate(level() * stored.a);
    case mask_key_code_luminance: {
        const float value = level();
        return float(stored.a > 0.0F && value >= mask.levels.x && value <= mask.levels.y);
    }
    case mask_key_code_clipping:
        return float(stored.a > 0.0F && metal::any(straight < mask.levels.x || straight >= mask.levels.y));
    }
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void composited(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> backdrop [[texture(1)]],
    metal::texture2d<float, metal::access::read> layer [[texture(2)]],
    const device uchar* steps [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const Composited_parameters parameters = *reinterpret_cast<const device Composited_parameters*>(steps);
    const uint2 position = grid_position(within, origin);
    const float4 under = backdrop.read(position);
    const float4 over = texel(layer, int2(position), metal_wrap_mode_code_black, metal_wrap_mode_code_black);
    const auto coverage = [&] {
        const float2 uv = (float2(position) + 0.5F) / float2(texture_extent(backdrop));
        const auto merged = [&](const auto& self, const float held, const device uchar* const record, const uint remaining) -> float {
            const Mask_parameters mask = parameters_of<Mask_parameters>(record);
            const auto sample = [&] { return bilinear(mask.matte, uv * float2(texture_extent(mask.matte)), metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp); };
            const float level = keyed(mask, metal::is_null_texture(mask.matte) ? under : sample());
            const float key = mask.inverted != 0U ? 1.0F - level : level;
            const float base = remaining == parameters.masks ? float(mask.operation != mask_operation_code_add) : held;
            const float weight = float3(metal::max(base, key), metal::max(base - key, 0.0F), base * key)[mask.operation];
            return remaining > 1U ? self(self, weight, next_record(record), remaining - 1U) : weight;
        };
        return parameters.masks == 0U ? 1.0F : merged(merged, 1.0F, step_after<Composited_parameters>(steps), parameters.masks);
    };
    const float opacity = parameters.opacity != 0.0F && metal::any(over != 0.0F) ? parameters.opacity * coverage() : 0.0F;
    const auto composed = [&] {
        const bool dissolve = parameters.mode == blending_mode_code_dissolve;
        const auto scattered = [&] { return unit_draws(int4(int2(position), 0, 0), 0U).x < opacity * over.a ? 1.0F / over.a : 0.0F; };
        const float amount = dissolve ? scattered() : opacity;
        const float alpha = amount != 0.0F ? amount * over.a : 0.0F;
        const float2 factors = porter_duff_factors(parameters.alpha, alpha, under.a);
        const auto blended = [&] {
            const float3 mixed = over.a * blend(parameters.mode, unpremultiply_translucent(under).rgb, unpremultiply_translucent(over).rgb);
            return under.a == 1.0F ? mixed : metal::mix(over.rgb, mixed, under.a);
        };
        const bool overlap = under.a != 0.0F && over.a != 0.0F && parameters.mode != blending_mode_code_normal && !dissolve;
        const float4 source = amount != 0.0F && factors.x != 0.0F ? (amount * factors.x) * float4(overlap ? blended() : over.rgb, over.a) : float4(0.0F);
        const float4 total = source + (factors.y != 0.0F ? factors.y * under : float4(0.0F));
        return float4(total.rgb, metal::min(total.a, 1.0F));
    };
    const bool emission = parameters.mode == blending_mode_code_add && parameters.alpha == pixel_alpha_composition_mode_code_src_atop;
    output.write(emission ? float4(opacity != 0.0F ? under.rgb + opacity * over.rgb : under.rgb, under.a) : composed(), position);
}
