#include <metal_stdlib>

#include "body.h"
#include "graphics/effects/effect.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/primitives.h"
#include "groups.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Group_vertex {
    float4 position [[position]];
    float2 point;
    uint group [[flat]];
};

struct Clear_layer {
    auto sample(const float2) const -> float4 { return float4(0.0F); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] static inline auto softened(const Layer_site<Clear_layer>, const float2, const metal::float2x2) -> float4 { return float4(0.0F); }

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[vertex]] auto effect_layer_vertex(
    const uint corner [[vertex_id]], const uint index [[instance_id]], constant effect_layer_canvas& canvas [[buffer(0)]], const device effect_layer_group* const groups [[buffer(1)]])
    -> Group_vertex {
    const effect_layer_group group = groups[index];
    const float2 half_size = 0.5F * group.rectangle.zw;
    const float bleed = 2.0F * canvas.pixel;
    const float2 outer = half_size + group.reach + bleed;
    const float2 inner = group.opening < 0.0F ? float2(0.0F) : metal::max(half_size - group.opening - bleed, 0.0F);
    const uint side = (corner >> 1U) & 3U;
    const float2 extent = (corner & 1U) == 0U ? outer : inner;
    const float2 point = group.rectangle.xy + half_size + metal::mix(-extent, extent, quad_corner(side ^ (side >> 1U)));
    const float2 placed = 2.0F * point / float2(canvas.size) - 1.0F;
    return {float4(placed.x, -placed.y, 0.0F, 1.0F), point, index};
}

[[fragment]] auto effect_layer_fragment(const Group_vertex in [[stage_in]],
    const metal::texture2d<half> image [[texture(0)]],
    constant effect_layer_canvas& canvas [[buffer(0)]],
    const device effect_layer_group* const groups [[buffer(1)]],
    const device uchar* const bodies [[buffer(2)]],
    const device half4* const colors [[buffer(3)]]) -> float4 {
    const effect_layer_group group = groups[in.group];
    const device auto* const record = reinterpret_cast<const device effect_layer_body*>(bodies + group.body);
    const effect_layer_body body = *record;
    const Site site{group.rectangle, in.point, canvas.pixel, canvas.encoding, image, float4(0.0F), colors + group.first_color, step_after<effect_layer_body>(record)};
    return group.opacity * stored(site, drawn(body, Layer_site<Clear_layer>{site, {}}));
}
