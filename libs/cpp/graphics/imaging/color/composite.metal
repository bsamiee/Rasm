#include "composite.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto keyed(const Mask_parameters mask, const float4 stored) -> float {
    const float3 weights(mask.luminance);
    const float3 straight = unpremultiply_translucent(stored).rgb;
    const float value = metal::dot(weights, straight);
    const bool banded = value >= mask.levels.x && value <= mask.levels.y;
    const bool clipped = metal::any(straight < mask.levels.x || straight >= mask.levels.y);
    const float3 covered = stored.a > 0.0F ? float3(metal::saturate(metal::dot(weights, stored.rgb)), float(banded), float(clipped)) : float3(0.0F);
    const float level = float4(metal::saturate(stored.a), covered)[metal::min(mask.key, mask_key_code_clipping)];
    return mask.inverted != 0U ? 1.0F - level : level;
}

auto combined(const Mask_operation_code operation, const float base, const float key) -> float {
    return float3(metal::max(base, key), metal::max(base - key, 0.0F), base * key)[metal::min(operation, mask_operation_code_multiply)];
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
        return Mask_stack{combined(mask.operation, held.coverage, level), next_record(held.record)};
    }).coverage;
}

auto layer_at(const Composited_parameters parameters, const metal_table_texture layer, const uint2 position) -> Light_layer {
    const auto read = [&](const metal_table_texture image, const float4 beyond) { return metal::all(position < texture_extent(image)) ? image.read(position) : beyond; };
    const float4 stored = read(layer, float4(0.0F));
    const auto tinted = [&] {
        const float3 through = read(parameters.transmission, float4(1.0F)).rgb;
        return Light_layer{stored.rgb, float4(through, metal::dot(through, float3(parameters.blending.luminance))), stored.a};
    };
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

[[fragment]] auto placed_layers(const float4 at [[position]], const float4 held [[color(0)]], const device Placed_layer* layers [[buffer(0)]], constant uint& count [[buffer(1)]]) -> float4 {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear, metal::mip_filter::linear);
    return fold(Steps<composited_limit_layers>(count), held, [&](const uint index, const float4 under) {
        const Placed_layer layer = layers[index];
        const metal::float3x2 frame = transform(layer.frame);
        const float2 place = frame * float3(at.xy, 1.0F);
        const float2 pixels = float2(texture_extent(layer.picture));
        const float2 shown = float2(layer.crop_size) * pixels;
        const float texel = metal::length(float2(metal::length(frame[0]), metal::length(frame[1]))) * M_SQRT1_2_F;
        const float covered = shape_coverage(rounded_box(0.5F * shown, layer.corner)(place.x, place.y).distance, texel);
        const auto laid = [&] {
            const float4 light = layer.picture.sample(linear, float2(layer.crop_middle) + place / pixels, metal::level(metal::log2(metal::max(texel, 1.0F))));
            return composite(layer.blending, layer.alpha, under, packed_layer(light), layer.opacity * covered, [&] { return dissolve_threshold(uint2(at.xy), layer.seed); });
        };
        return covered > 0.0F ? laid() : under;
    });
}
