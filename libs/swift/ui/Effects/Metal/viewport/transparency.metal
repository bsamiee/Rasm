#include "graphics/effects/viewport_operations.h"
#include "graphics/shading/blend.h"

// --- [MODELS] --------------------------------------------------------------------------

constexpr constant uint glass_layer_count = 4U;

struct Glass_vertex {
    float4 position [[position]];
    float4 color;
};

struct Glass_layers {
    half4 colors [[raster_order_group(0)]][glass_layer_count];
    ushort depths [[raster_order_group(0)]][glass_layer_count];
    uint radiance [[raster_order_group(0)]];
    half2 density [[raster_order_group(0)]];
};

struct Glass_store {
    Glass_layers values [[imageblock_data]];
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr constant ushort glass_empty_depth = metal::numeric_limits<ushort>::max();
constexpr constant float glass_depth_scale = float(glass_empty_depth - 1U);
constexpr constant float glass_radiance_limit = float(metal::numeric_limits<half>::max());

static inline auto unpack_radiance(const uint value) -> float3 {
    const float4 rgbe = metal::unpack_unorm4x8_to_float(value);
    return rgbe.rgb * metal::ldexp(1.0F, int(metal::rint(rgbe.w * 255.0F)) - 128);
}

static inline auto pack_radiance(const float3 sum) -> uint {
    const float3 bounded = metal::min(sum, glass_radiance_limit);
    const float peak = metal::max(FLT_MIN, metal::max(bounded.x, metal::max(bounded.y, bounded.z)));
    const int exponent = metal::ilogb(peak) + 1;
    return metal::pack_float_to_unorm4x8(float4(bounded * metal::ldexp(1.0F, -exponent), float(exponent + 128) / 255.0F));
}

template <uint... Slot>
static inline auto empty_layers(metal::integer_sequence<uint, Slot...>) -> Glass_store {
    return {{{}, {(static_cast<void>(Slot), glass_empty_depth)...}, 0U, half2(0.0H)}};
}

template <uint... Slot>
static inline auto insert(const Glass_layers previous, const float4 color, const float depth, const float falloff, metal::integer_sequence<uint, Slot...>) -> Glass_store {
    const ushort quantized = ushort(metal::rint(metal::saturate(depth) * glass_depth_scale));
    const uint rank = (... + uint(previous.depths[Slot] <= quantized));
    const auto layered = [rank](const auto& values, const auto incoming, const auto at) {
        constexpr uint slot = decltype(at)::value;
        constexpr uint back = slot == 0U ? slot : slot - 1U;
        return rank == slot ? incoming : rank < slot ? values[back] : values[slot];
    };
    constexpr uint last = sizeof...(Slot) - 1U;
    const bool displaces = rank <= last;
    const float4 tail = displaces ? float4(previous.colors[last]) : color;
    const float tail_depth = metal::min(float(displaces ? previous.depths[last] : quantized), glass_depth_scale) / glass_depth_scale;
    const float weight = 1.0F / (1.0F + falloff * tail_depth);
    const float optical = -metal::fast::log2(metal::max(1.0F - tail.a, 0x1p-16F));
    const uint radiance = tail.a > 0.0F ? pack_radiance(unpack_radiance(previous.radiance) + tail.rgb * weight) : previous.radiance;
    const half2 density = half2(metal::min(float2(previous.density) + float2(tail.a * weight, optical), float2(glass_radiance_limit, 32.0F)));
    const half4 retained = half4(metal::min(color, glass_radiance_limit));
    return {{{layered(previous.colors, retained, metal::integral_constant<uint, Slot>{})...}, {layered(previous.depths, quantized, metal::integral_constant<uint, Slot>{})...}, radiance, density}};
}

static inline auto composite(const Glass_layers, const float4 tail, metal::integer_sequence<uint>) -> float4 { return tail; }

template <uint Nearest, uint... Behind>
static inline auto composite(const Glass_layers layers, const float4 tail, metal::integer_sequence<uint, Nearest, Behind...>) -> float4 {
    return blend_normal_premul(composite(layers, tail, metal::integer_sequence<uint, Behind...>{}), float4(layers.colors[Nearest]));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[vertex]] Glass_vertex viewport_glass_vertex(const uint index [[vertex_id]], const constant shader_glass_layers& settings [[buffer(0)]], const device float4* geometry [[buffer(1)]]) {
    return {settings.camera.projection * float4(geometry[index * 3U].xyz, 1.0F), geometry[index * 3U + 2U]};
}

[[fragment]] Glass_store viewport_glass_initialize() { return empty_layers(metal::make_integer_sequence<uint, glass_layer_count>{}); }

[[fragment]] Glass_store viewport_glass_accumulate(const Glass_vertex in [[stage_in]],
    const Glass_layers previous [[imageblock_data]],
    const constant shader_glass_layers& settings [[buffer(0)]],
    const metal::texture2d<float, metal::access::read> scene [[texture(0)]]) {
    const float nearest = shading::scene_depth(settings.camera.projection, scene.read(uint2(in.position.xy)));
    const float4 color = metal::clamp(in.color * settings.tint, float4(0.0F), float4(FLT_MAX, FLT_MAX, FLT_MAX, 1.0F));
    const bool visible = color.a > 0.0F && in.position.z <= nearest + settings.depth_bias;
    return visible ? insert(previous, premultiply(color), in.position.z, settings.tail_depth_falloff, metal::make_integer_sequence<uint, glass_layer_count>{}) : Glass_store{previous};
}

[[fragment]] float4 viewport_glass_resolve(const Glass_layers layers [[imageblock_data]], const constant shader_glass_layers& settings [[buffer(0)]]) {
    const float weight = float(layers.density.x);
    const float alpha = (1.0F - metal::fast::exp2(-float(layers.density.y))) * settings.tail_opacity;
    const float3 radiance = weight > 0.0F && alpha > 0.0F ? unpack_radiance(layers.radiance) / weight * alpha : float3(0.0F);
    return composite(layers, float4(radiance, alpha), metal::make_integer_sequence<uint, glass_layer_count>{});
}
