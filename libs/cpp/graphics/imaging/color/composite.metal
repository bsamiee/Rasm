#include "graphics/imaging/color/composite.h"
#include "graphics/shading/blend.h"
#include "graphics/shading/color.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/sampling.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto keyed(const Mask_parameters mask, const float4 stored) -> float {
    const float3 weights(mask.luminance);
    const float3 straight = unpremultiply_translucent(stored).rgb;
    const float value = metal::dot(weights, straight);
    const float covered = float(stored.a > 0.0F);
    switch (mask.key) {
    case mask_key_code_alpha:
        return metal::saturate(stored.a);
    case mask_key_code_lightness:
        return covered * metal::saturate(metal::dot(weights, stored.rgb));
    case mask_key_code_luminance:
        return covered * float(value >= mask.levels.x && value <= mask.levels.y);
    case mask_key_code_clipping:
        return covered * float(metal::any(straight < mask.levels.x || straight >= mask.levels.y));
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

struct Mask_stack {
    float coverage;
    const device uchar* record;
};

auto mask_coverage(const device uchar* const first, const uint count, const float4 backdrop, const float2 uv) -> float {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const float seed = float(count == 0U || parameters_of<Mask_parameters>(first).operation != mask_operation_code_add);
    return fold(Steps<composited_limit_masks>(count), Mask_stack{seed, first}, [&](const uint, const Mask_stack held) {
        const Mask_parameters mask = parameters_of<Mask_parameters>(held.record);
        const float level = keyed(mask, metal::is_null_texture(mask.matte) ? backdrop : mask.matte.sample(linear, uv));
        return Mask_stack{combined(mask.operation, held.coverage, mask.inverted != 0U ? 1.0F - level : level), next_record(held.record)};
    }).coverage;
}

auto layer_at(const Composited_parameters parameters, const metal::texture2d<float, metal::access::read> layer, const uint2 position) -> Light_layer {
    const auto read = [&](const metal_table_texture image, const float4 beyond) { return metal::all(position < texture_extent(image)) ? image.read(position) : beyond; };
    const float4 stored = read(layer, float4(0.0F));
    const auto tinted = [&] { return transmitting_layer(stored.rgb, read(parameters.transmission, float4(1.0F)).rgb, stored.a, float3(parameters.blending.luminance)); };
    return metal::is_null_texture(parameters.transmission) ? packed_layer(stored) : tinted();
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[fragment]] auto composited(const float4 at [[position]],
    const float4 held [[color(0)]],
    metal::texture2d<float, metal::access::read> layer [[texture(1)]],
    const device uchar* steps [[buffer(0)]],
    constant uint2& extent [[buffer(1)]]) -> float4 {
    const Composited_parameters parameters = *reinterpret_cast<const device Composited_parameters*>(steps);
    const uint2 position = uint2(at.xy);
    const float4 under = metal::is_null_texture(parameters.ground) ? held : parameters.ground.read(position);
    const float share = parameters.opacity * mask_coverage(step_after<Composited_parameters>(steps), parameters.masks, under, at.xy / float2(extent));
    return composite(parameters.blending, parameters.alpha, under, layer_at(parameters, layer, position), share, [&] { return dissolve_threshold(position, parameters.seed); });
}
