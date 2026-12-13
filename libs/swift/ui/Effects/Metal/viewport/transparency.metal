#include "graphics/shading/blend.h"
#include "viewport/viewport.h"

using namespace viewport;

// --- [MODELS] --------------------------------------------------------------------------

struct Glass_vertex {
    float4 position [[position]];
    float4 color;
};

struct Glass_layers {
    half4 colors [[raster_order_group(0)]][4];
    float depths [[raster_order_group(0)]][4];
    half4 overflow [[raster_order_group(0)]];
    half optical_depth [[raster_order_group(0)]];
};

struct Glass_store {
    Glass_layers values [[imageblock_data]];
};

struct Glass_layer {
    float4 color;
    float depth;
};

struct Glass_insertion {
    Glass_layer above;
    Glass_layer below;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto insert(const Glass_layer incoming, const Glass_layers layers, const uint slot) -> Glass_insertion {
    const Glass_layer previous = {float4(layers.colors[slot]), layers.depths[slot]};
    return incoming.depth < previous.depth ? Glass_insertion{incoming, previous} : Glass_insertion{previous, incoming};
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[vertex]] Glass_vertex viewport_glass_vertex(const uint index [[vertex_id]], const constant float4* settings [[buffer(0)]], const device float4* geometry [[buffer(1)]]) {
    return {load_matrix(settings) * float4(geometry[index * 3U].xyz, 1.0F), geometry[index * 3U + 2U]};
}

[[fragment]] Glass_store viewport_glass_initialize() { return {{{half4(0.0H), half4(0.0H), half4(0.0H), half4(0.0H)}, {INFINITY, INFINITY, INFINITY, INFINITY}, half4(0.0H), 0.0H}}; }

[[fragment]] Glass_store viewport_glass_accumulate(
    const Glass_vertex in [[stage_in]], const Glass_layers previous [[imageblock_data]], const constant float4* settings [[buffer(0)]], const texture2d<float, access::read> scene [[texture(0)]]) {
    const float4 opaque = scene.read(uint2(in.position.xy));
    const float4 clip = load_matrix(settings) * float4(opaque.xyz, 1.0F);
    const float4 tint = settings[10];
    const float4 color = clamp(in.color * tint, float4(0.0F), float4(FLT_MAX, FLT_MAX, FLT_MAX, 1.0F));
    const bool visible = color.a > 0.0F && (opaque.w <= 0.0F || in.position.z <= clip.z / clip.w + settings[11].x);
    const auto accumulate = [&]() -> Glass_store {
        const Glass_layer incoming = {premultiply(color), in.position.z};
        const Glass_insertion a = insert(incoming, previous, 0U);
        const Glass_insertion b = insert(a.below, previous, 1U);
        const Glass_insertion c = insert(b.below, previous, 2U);
        const Glass_insertion d = insert(c.below, previous, 3U);
        const float4 tail = d.below.color;
        const float weight = 1.0F / (1.0F + 4.0F * min(1.0F, d.below.depth));
        const float optical = -fast::log2(max(1.0F - tail.a, 0x1p-16F));
        const half4 overflow = half4(min(float4(previous.overflow) + tail * weight, float4(65504.0F)));
        const half density = half(min(float(previous.optical_depth) + optical, 32.0F));
        return {{{half4(a.above.color), half4(b.above.color), half4(c.above.color), half4(d.above.color)}, {a.above.depth, b.above.depth, c.above.depth, d.above.depth}, overflow, density}};
    };
    return visible ? accumulate() : Glass_store{previous};
}

[[fragment]] float4 viewport_glass_resolve(const Glass_layers layers [[imageblock_data]]) {
    const float alpha = 1.0F - fast::exp2(-float(layers.optical_depth));
    const float3 mean = float3(layers.overflow.rgb) / max(float(layers.overflow.a), FLT_MIN);
    const float4 tail = float4(mean * alpha, alpha);
    return blend_normal_premul(
        blend_normal_premul(blend_normal_premul(blend_normal_premul(tail, float4(layers.colors[3])), float4(layers.colors[2])), float4(layers.colors[1])), float4(layers.colors[0]));
}
