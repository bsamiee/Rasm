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
    case mask_key_code_lightness:
        return stored.a > 0.0F ? metal::saturate(metal::dot(float3(mask.luminance), stored.rgb)) : 0.0F;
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

auto masked_opacity(const device uchar* const first, const uint count, const float4 backdrop, const float2 uv) -> float {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);

    struct Mask_stack {
        float coverage;
        const device uchar* record;
    };

    const auto keyed_at = [&](const Mask_parameters mask) {
        const float level = keyed(mask, metal::is_null_texture(mask.matte) ? backdrop : mask.matte.sample(linear, uv));
        return mask.inverted != 0U ? 1.0F - level : level;
    };
    const auto masked = [&] {
        const Mask_parameters mask = parameters_of<Mask_parameters>(first);
        const float seed = combined(mask.operation, float(mask.operation != mask_operation_code_add), keyed_at(mask));
        return fold(1U, count, 1U, Mask_stack{seed, next_record(first)}, [&](const uint, const Mask_stack held) {
            const Mask_parameters next = parameters_of<Mask_parameters>(held.record);
            return Mask_stack{combined(next.operation, held.coverage, keyed_at(next)), next_record(held.record)};
        }).coverage;
    };
    return count != 0U ? masked() : 1.0F;
}

auto preserves_emission(const Pixel_alpha_composition_mode_code alpha) -> bool {
    return alpha == pixel_alpha_composition_mode_code_src || alpha == pixel_alpha_composition_mode_code_plus || alpha == pixel_alpha_composition_mode_code_dest
           || alpha == pixel_alpha_composition_mode_code_dest_in || alpha == pixel_alpha_composition_mode_code_dest_out;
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
    const float2 uv = (float2(position) + 0.5F) / float2(texture_extent(backdrop));
    const float opacity =
        parameters.opacity != 0.0F && metal::any(layer_color != 0.0F) ? parameters.opacity * masked_opacity(step_after<Composited_parameters>(steps), parameters.masks, under, uv) : 0.0F;
    const auto composed = [&] {
        const bool dissolve = parameters.mode == blending_mode_code_dissolve;
        const float source_alpha = opacity != 0.0F ? opacity * layer_color.a : 0.0F;
        const bool kept = dissolve && source_alpha > 0.0F && unit_draws(int4(int2(position), 0, 0), 0U).x < source_alpha;
        const float2 factors = porter_duff_factors(parameters.alpha, dissolve ? float(kept) : source_alpha, backdrop_color.a);
        const auto source = [&] { return dissolve ? float4(unpremultiply(layer_color).rgb, 1.0F) : float4(opacity * blend_source(backdrop_color, layer_color, parameters.mode), source_alpha); };
        const float4 contribution = factors.x != 0.0F && (dissolve ? kept : opacity != 0.0F) ? factors.x * source() : float4(0.0F);
        const float4 total = contribution + (factors.y != 0.0F ? factors.y * backdrop_color : float4(0.0F));
        return float4(total.rgb, metal::min(total.a, 1.0F));
    };
    output.write(emission ? float4(opacity != 0.0F ? under.rgb + opacity * layer_color.rgb : under.rgb, under.a) : composed(), position);
}
