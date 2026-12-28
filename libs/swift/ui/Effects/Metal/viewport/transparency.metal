#include "graphics/effects/viewport.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/viewport/view.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint glass_layer_count = 4U;

// --- [TYPES] ---------------------------------------------------------------------------

struct Glass_vertex {
    float4 position [[position]];
    float planes [[clip_distance]][2];
    float4 color [[user(color)]];
    float depth [[user(clip_depth)]];
};

struct Glass_varying {
    float4 position [[position]];
    float4 color [[user(color)]];
    float depth [[user(clip_depth)]];
};

struct Glass_layers {
    half4 colors [[raster_order_group(0)]][glass_layer_count];
    float depths [[raster_order_group(0)]][glass_layer_count];
    float4 weighted [[raster_order_group(0)]];
    float optical [[raster_order_group(0)]];
};

struct Glass_store {
    Glass_layers values [[imageblock_data]];
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto glass_color(const float4 color, const float4 tint) -> float4 { return premultiply(metal::clamp(color * tint, float4(0.0F), float4(FLT_MAX, FLT_MAX, FLT_MAX, 1.0F))); }

template <uint... Slot>
static inline auto empty_layers(metal::integer_sequence<uint, Slot...>) -> Glass_store {
    return {{{}, {(static_cast<void>(Slot), 2.0F)...}, float4(0.0F), 0.0F}};
}

template <uint... Slot>
static inline auto insert(const Glass_layers previous, const float4 color, const float depth, const constant shader_glass_layers& settings, metal::integer_sequence<uint, Slot...>) -> Glass_store {
    const uint rank = (... + uint(previous.depths[Slot] <= depth));
    const auto layered = [rank](const auto& values, const auto incoming, const auto at) {
        constexpr uint slot = decltype(at)::value;
        constexpr uint back = slot == 0U ? slot : slot - 1U;
        return rank == slot ? incoming : rank < slot ? values[back] : values[slot];
    };
    constexpr uint last = sizeof...(Slot) - 1U;
    const bool displaces = rank <= last;
    const float4 tail = glass_color(displaces ? float4(previous.colors[last]) : color, settings.tint);
    const float tail_depth = metal::saturate((displaces ? previous.depths[last] : depth) + (1.0F - settings.camera.depth.empty));
    const float weight = 1.0F / (1.0F + settings.tail_depth_falloff * tail_depth);
    const float extinction = tail.a < 0x1p-12F ? tail.a * (1.0F + 0.5F * tail.a) : -metal::log(metal::max(1.0F - tail.a, 0x1p-16F));
    const float optical = metal::min(previous.optical + extinction, 32.0F);
    const float4 weighted = metal::min(previous.weighted + tail * weight, FLT_MAX);
    return {{{layered(previous.colors, half4(color), metal::integral_constant<uint, Slot>{})...}, {layered(previous.depths, depth, metal::integral_constant<uint, Slot>{})...}, weighted, optical}};
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[fragment]] Glass_store viewport_glass_initialize() { return empty_layers(metal::make_integer_sequence<uint, glass_layer_count>{}); }

[[vertex]] Glass_vertex viewport_glass_vertex(const uint index [[vertex_id]], const constant shader_glass_layers& settings [[buffer(0)]], const device shader_mesh_vertex* geometry [[buffer(1)]]) {
    const float4 clip = viewport::View::from(settings.camera).projection * float4(float3(geometry[index].position), 1.0F);
    return {viewport::brought_forward(clip, settings.camera.depth, settings.depth_bias), {clip.z, clip.w - clip.z}, float4(geometry[index].color), clip.z};
}

[[fragment, early_fragment_tests]] Glass_store viewport_glass_accumulate(
    const Glass_varying in [[stage_in]], const Glass_layers previous [[imageblock_data]], const constant shader_glass_layers& settings [[buffer(0)]]) {
    const float depth = viewport::depth_delta(settings.camera.depth, metal::saturate(in.depth * in.position.w));
    return in.color.a * settings.tint.a > 0.0F ? insert(previous, in.color, depth, settings, metal::make_integer_sequence<uint, glass_layer_count>{}) : Glass_store{previous};
}

[[fragment]] float4 viewport_glass_resolve(const Glass_layers layers [[imageblock_data]], const constant shader_glass_layers& settings [[buffer(0)]]) {
    const float alpha = -expm1(-layers.optical) * settings.tail_opacity;
    const float3 radiance = layers.weighted.w > 0.0F && alpha > 0.0F ? layers.weighted.rgb / layers.weighted.w * alpha : float3(0.0F);
    return fold(Steps<glass_layer_count>(), float4(radiance, alpha), [&](const uint index, const float4 behind) {
        return blend_normal_premul(behind, glass_color(float4(layers.colors[glass_layer_count - index - 1U]), settings.tint));
    });
}
