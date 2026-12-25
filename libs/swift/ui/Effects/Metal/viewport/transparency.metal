#include "graphics/effects/viewport_operations.h"
#include "graphics/shading/blend.h"
#include "graphics/shading/fields.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint glass_layer_count = 4U;

// --- [TYPES] ---------------------------------------------------------------------------

struct Glass_vertex {
    float4 position [[position]];
    float planes [[clip_distance]][2];
    float4 color [[user(color)]];
};

struct Glass_varying {
    float4 position [[position]];
    float4 color [[user(color)]];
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

template <uint... Slot>
static inline auto empty_layers(metal::integer_sequence<uint, Slot...>) -> Glass_store {
    return {{{}, {(static_cast<void>(Slot), 2.0F)...}, float4(0.0F), 0.0F}};
}

template <uint... Slot>
static inline auto insert(const Glass_layers previous, const float4 color, const float depth, const float falloff, metal::integer_sequence<uint, Slot...>) -> Glass_store {
    const uint rank = (... + uint(previous.depths[Slot] <= depth));
    const auto layered = [rank](const auto& values, const auto incoming, const auto at) {
        constexpr uint slot = decltype(at)::value;
        constexpr uint back = slot == 0U ? slot : slot - 1U;
        return rank == slot ? incoming : rank < slot ? values[back] : values[slot];
    };
    constexpr uint last = sizeof...(Slot) - 1U;
    const bool displaces = rank <= last;
    const float4 tail = displaces ? float4(previous.colors[last]) : color;
    const float tail_depth = metal::min(displaces ? previous.depths[last] : depth, 1.0F);
    const float weight = 1.0F / (1.0F + falloff * tail_depth);
    const float extinction = tail.a < 0x1p-12F ? tail.a * (1.0F + 0.5F * tail.a) : -metal::log(metal::max(1.0F - tail.a, 0x1p-16F));
    const float optical = metal::min(previous.optical + extinction, 32.0F);
    const float4 weighted = metal::min(previous.weighted + tail * weight, FLT_MAX);
    const half4 retained = half4(metal::min(color, float(metal::numeric_limits<half>::max())));
    return {{{layered(previous.colors, retained, metal::integral_constant<uint, Slot>{})...}, {layered(previous.depths, depth, metal::integral_constant<uint, Slot>{})...}, weighted, optical}};
}

static inline auto composite(const Glass_layers, const float4 tail, metal::integer_sequence<uint>) -> float4 { return tail; }

template <uint Nearest, uint... Behind>
static inline auto composite(const Glass_layers layers, const float4 tail, metal::integer_sequence<uint, Nearest, Behind...>) -> float4 {
    return blend_normal_premul(composite(layers, tail, metal::integer_sequence<uint, Behind...>{}), float4(layers.colors[Nearest]));
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[fragment]] Glass_store viewport_glass_initialize() { return empty_layers(metal::make_integer_sequence<uint, glass_layer_count>{}); }

[[vertex]] Glass_vertex viewport_glass_vertex(const uint index [[vertex_id]], const constant shader_glass_layers& settings [[buffer(0)]], const device shader_mesh_vertex* geometry [[buffer(1)]]) {
    const float4 clip = viewport::View::from(settings.camera).projection * float4(float3(geometry[index].position), 1.0F);
    return {viewport::brought_forward(clip, settings.depth_bias), {clip.z, clip.w - clip.z}, float4(geometry[index].color)};
}

[[fragment]] Glass_store viewport_glass_accumulate(const Glass_varying in [[stage_in]],
    const Glass_layers previous [[imageblock_data]],
    const constant shader_glass_layers& settings [[buffer(0)]]) {
    const float4 color = metal::clamp(in.color * settings.tint, float4(0.0F), float4(FLT_MAX, FLT_MAX, FLT_MAX, 1.0F));
    const float depth = in.position.z + settings.depth_bias;
    return color.a > 0.0F ? insert(previous, premultiply(color), depth, settings.tail_depth_falloff, metal::make_integer_sequence<uint, glass_layer_count>{}) : Glass_store{previous};
}

[[fragment]] float4 viewport_glass_resolve(const Glass_layers layers [[imageblock_data]], const constant shader_glass_layers& settings [[buffer(0)]]) {
    const float alpha = optical_coverage(layers.optical) * settings.tail_opacity;
    const float3 radiance = layers.weighted.w > 0.0F && alpha > 0.0F ? layers.weighted.rgb / layers.weighted.w * alpha : float3(0.0F);
    return composite(layers, float4(radiance, alpha), metal::make_integer_sequence<uint, glass_layer_count>{});
}
