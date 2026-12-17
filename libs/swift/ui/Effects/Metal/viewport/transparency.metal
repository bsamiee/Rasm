#include "graphics/effects/viewport_operations.h"
#include "graphics/shading/blend.h"

// --- [MODELS] --------------------------------------------------------------------------

struct Glass_vertex {
    float4 position [[position]];
    float4 color;
};

struct Glass_layers {
    half4 colors [[raster_order_group(0)]][4];
    ushort depths [[raster_order_group(0)]][4];
    uint radiance [[raster_order_group(0)]];
    half2 density [[raster_order_group(0)]];
};

struct Glass_store {
    Glass_layers values [[imageblock_data]];
};

struct Glass_layer {
    float4 color;
    ushort depth;
};

struct Glass_insertion {
    Glass_layer above;
    Glass_layer below;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr constant ushort glass_empty_depth = 65535U;

static inline auto pack_glass_depth(const float depth) -> ushort { return ushort(metal::rint(metal::saturate(depth) * 65534.0F)); }

static inline auto unpack_radiance(const uint value) -> float3 {
    const float4 rgbe = metal::unpack_unorm4x8_to_float(value);
    return rgbe.rgb * metal::ldexp(1.0F, int(metal::rint(rgbe.w * 255.0F)) - 128);
}

static inline auto pack_radiance(const float3 sum) -> uint {
    const float3 bounded = metal::min(sum, float(metal::numeric_limits<half>::max()));
    const float peak = metal::max(FLT_MIN, metal::max(bounded.x, metal::max(bounded.y, bounded.z)));
    const int exponent = metal::ilogb(peak) + 1;
    return metal::pack_float_to_unorm4x8(float4(bounded * metal::ldexp(1.0F, -exponent), float(exponent + 128) / 255.0F));
}

static inline auto insert(const Glass_layer incoming, const Glass_layers layers, const uint slot) -> Glass_insertion {
    const Glass_layer previous = {float4(layers.colors[slot]), layers.depths[slot]};
    return incoming.depth < previous.depth ? Glass_insertion{incoming, previous} : Glass_insertion{previous, incoming};
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[vertex]] Glass_vertex viewport_glass_vertex(const uint index [[vertex_id]], const constant shader_glass_layers& settings [[buffer(0)]], const device float4* geometry [[buffer(1)]]) {
    return {settings.camera.projection * float4(geometry[index * 3U].xyz, 1.0F), geometry[index * 3U + 2U]};
}

[[fragment]] Glass_store viewport_glass_initialize() {
    return {{{half4(0.0H), half4(0.0H), half4(0.0H), half4(0.0H)}, {glass_empty_depth, glass_empty_depth, glass_empty_depth, glass_empty_depth}, 0U, half2(0.0H)}};
}

[[fragment]] Glass_store viewport_glass_accumulate(const Glass_vertex in [[stage_in]],
    const Glass_layers previous [[imageblock_data]],
    const constant shader_glass_layers& settings [[buffer(0)]],
    const metal::texture2d<float, metal::access::read> scene [[texture(0)]]) {
    const float nearest = viewport::scene_depth(settings.camera.projection, scene.read(uint2(in.position.xy)));
    const float4 color = metal::clamp(in.color * settings.tint, float4(0.0F), float4(FLT_MAX, FLT_MAX, FLT_MAX, 1.0F));
    const bool visible = color.a > 0.0F && in.position.z <= nearest + settings.bias.x;
    const auto accumulate = [&]() -> Glass_store {
        const Glass_layer incoming = {premultiply(color), pack_glass_depth(in.position.z)};
        const Glass_insertion a = insert(incoming, previous, 0U);
        const Glass_insertion b = insert(a.below, previous, 1U);
        const Glass_insertion c = insert(b.below, previous, 2U);
        const Glass_insertion d = insert(c.below, previous, 3U);
        const float4 tail = d.below.color;
        const float tail_depth = float(metal::min(d.below.depth, ushort(65534U))) / 65534.0F;
        const float weight = 1.0F / (1.0F + 4.0F * tail_depth);
        const float optical = -metal::fast::log2(metal::max(1.0F - tail.a, 0x1p-16F));
        const uint radiance = tail.a > 0.0F ? pack_radiance(unpack_radiance(previous.radiance) + tail.rgb * weight) : previous.radiance;
        const float2 bounds(float(metal::numeric_limits<half>::max()), 32.0F);
        const half2 density = half2(metal::min(float2(previous.density) + float2(tail.a * weight, optical), bounds));
        return {{{half4(a.above.color), half4(b.above.color), half4(c.above.color), half4(d.above.color)}, {a.above.depth, b.above.depth, c.above.depth, d.above.depth}, radiance, density}};
    };
    return visible ? accumulate() : Glass_store{previous};
}

[[fragment]] float4 viewport_glass_resolve(const Glass_layers layers [[imageblock_data]]) {
    const float alpha = 1.0F - metal::fast::exp2(-float(layers.density.y));
    const float3 mean = unpack_radiance(layers.radiance) / metal::max(float(layers.density.x), FLT_MIN);
    const float4 tail = float4(mean * alpha, alpha);
    return blend_normal_premul(
        blend_normal_premul(blend_normal_premul(blend_normal_premul(tail, float4(layers.colors[3])), float4(layers.colors[2])), float4(layers.colors[1])), float4(layers.colors[0]));
}
