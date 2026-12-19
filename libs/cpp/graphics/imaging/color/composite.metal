#include "graphics/imaging/color/composite.h"
#include "graphics/imaging/grid.h"
#include "graphics/shading/blend.h"
#include "graphics/shading/color.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/sampling.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

// --- [MASKS]

auto keyed(const Mask_parameters mask, const float4 stored) -> float {
    const auto straight = [&] { return unpremultiply_translucent(stored).rgb; };
    switch (mask.key) {
    case mask_key_code_alpha:
        return metal::saturate(stored.a);
    case mask_key_code_lightness: {
        const float scale = stored.a > 0.0F && stored.a < 1.0F ? 1.0F : stored.a;
        return metal::saturate(metal::dot(float3(mask.luminance), stored.rgb) * scale);
    }
    case mask_key_code_luminance: {
        const float value = metal::dot(float3(mask.luminance), straight());
        return float(stored.a > 0.0F && value >= mask.levels.x && value <= mask.levels.y);
    }
    case mask_key_code_clipping: {
        const float3 signal = straight();
        return float(stored.a > 0.0F && metal::any(signal < mask.levels.x || signal >= mask.levels.y));
    }
    }
}

auto combined(const Mask_operation_code operation, const float base, const float key) -> float {
    switch (operation) {
    case mask_operation_code_add:
        return metal::max(base, key);
    case mask_operation_code_subtract:
        return metal::max(base - key, 0.0F);
    case mask_operation_code_multiply:
        return base * key;
    }
}

auto preserves_emission(const Pixel_alpha_composition_mode_code alpha) -> bool {
    switch (alpha) {
    case pixel_alpha_composition_mode_code_src:
    case pixel_alpha_composition_mode_code_dest:
    case pixel_alpha_composition_mode_code_dest_in:
    case pixel_alpha_composition_mode_code_dest_out:
    case pixel_alpha_composition_mode_code_plus:
        return true;
    case pixel_alpha_composition_mode_code_src_over:
    case pixel_alpha_composition_mode_code_src_atop:
    case pixel_alpha_composition_mode_code_src_in:
    case pixel_alpha_composition_mode_code_src_out:
    case pixel_alpha_composition_mode_code_dest_atop:
    case pixel_alpha_composition_mode_code_dest_over:
    case pixel_alpha_composition_mode_code_clear:
    case pixel_alpha_composition_mode_code_xor:
        return false;
    }
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void composited(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> backdrop [[texture(1)]],
    metal::texture2d<float, metal::access::read> layer [[texture(2)]],
    const device uchar* steps [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]]) {
    const Composited_parameters parameters = *reinterpret_cast<const device Composited_parameters*>(steps);
    const uint2 position = grid_position(origin);
    const float4 under = backdrop.read(position);
    const float4 over = texel(layer, int2(position), metal_wrap_mode_code_black, metal_wrap_mode_code_black);
    const bool emission = parameters.mode == blending_mode_code_add && parameters.alpha == pixel_alpha_composition_mode_code_src_atop;
    const bool keep_emission = emission || preserves_emission(parameters.alpha);
    const float4 backdrop_color = under.a > 0.0F || keep_emission ? under : float4(0.0F);
    const float4 layer_color = over.a > 0.0F || keep_emission ? over : float4(0.0F);
    const auto coverage = [&] {
        const float2 uv = (float2(position) + 0.5F) / float2(texture_extent(backdrop));
        const auto merged = [&](const auto& self, const float held, const device uchar* const record, const uint remaining) -> float {
            const Mask_parameters mask = parameters_of<Mask_parameters>(record);
            constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
            const float level = keyed(mask, metal::is_null_texture(mask.matte) ? under : mask.matte.sample(linear, uv));
            const float key = mask.inverted != 0U ? 1.0F - level : level;
            const float base = remaining == parameters.masks ? float(mask.operation != mask_operation_code_add) : held;
            const float weight = combined(mask.operation, base, key);
            return remaining > 1U ? self(self, weight, next_record(record), remaining - 1U) : weight;
        };
        return parameters.masks == 0U ? 1.0F : merged(merged, 1.0F, step_after<Composited_parameters>(steps), parameters.masks);
    };
    const float opacity = parameters.opacity != 0.0F && metal::any(layer_color != 0.0F) ? parameters.opacity * coverage() : 0.0F;
    const auto composed = [&] {
        const bool dissolve = parameters.mode == blending_mode_code_dissolve;
        const auto scattered = [&] { return unit_draws(int4(int2(position), 0, 0), 0U).x < opacity * layer_color.a ? 1.0F / layer_color.a : 0.0F; };
        const float amount = dissolve ? scattered() : opacity;
        const float alpha = amount != 0.0F ? amount * layer_color.a : 0.0F;
        const float2 factors = porter_duff_factors(parameters.alpha, alpha, backdrop_color.a);
        const auto blended = [&] {
            const float3 mixed = layer_color.a * blend(parameters.mode, unpremultiply_translucent(backdrop_color).rgb, unpremultiply_translucent(layer_color).rgb);
            return backdrop_color.a == 1.0F ? mixed : metal::mix(layer_color.rgb, mixed, backdrop_color.a);
        };
        const bool overlap = backdrop_color.a != 0.0F && layer_color.a != 0.0F && parameters.mode != blending_mode_code_normal && !dissolve;
        const float4 source = amount != 0.0F && factors.x != 0.0F ? (amount * factors.x) * float4(overlap ? blended() : layer_color.rgb, layer_color.a) : float4(0.0F);
        const float4 total = source + (factors.y != 0.0F ? factors.y * backdrop_color : float4(0.0F));
        return float4(total.rgb, metal::min(total.a, 1.0F));
    };
    output.write(emission ? float4(opacity != 0.0F ? under.rgb + opacity * layer_color.rgb : under.rgb, under.a) : composed(), position);
}
