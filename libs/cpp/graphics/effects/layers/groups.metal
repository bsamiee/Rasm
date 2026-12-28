#include <metal_stdlib>

#include "body.h"
#include "graphics/effects/effect.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/primitives.h"
#include "groups.h"
#include "styles.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Group_vertex {
    float4 position [[position]];
    float2 point;
    uint group [[flat]];
};

struct Even_layer {
    float4 color;

    auto sample(const float2) const -> float4 { return color; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] static inline auto softened(const Layer_site<Even_layer> at, const float2, const metal::float2x2) -> float4 { return at.site.linear(at.layer.color); }

template <typename Record>
[[gnu::always_inline]] static inline auto laid(const device uchar* const row, const Site place, const float4 beneath) -> float4 {
    const Record record = *reinterpret_cast<const device Record*>(row);
    const Site site = with<&Site::payload>(place, step_after<Record>(row));
    return stored(site, drawn(record, Layer_site<Even_layer>{site, {beneath}}));
}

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
    const device uchar* const rows [[buffer(2)]],
    const device half4* const colors [[buffer(3)]]) -> float4 {
    const effect_layer_group group = groups[in.group];
    const Site place{group.rectangle, in.point, canvas.pixel, canvas.encoding, image, float4(0.0F), colors + group.first_color};
    const float4 body = (group.parts & effect_layer_parts_body) != 0U ? laid<effect_layer_body>(rows + group.body, place, float4(0.0F)) : float4(0.0F);
    return group.opacity * ((group.parts & effect_layer_parts_styles) != 0U ? laid<effect_layer_styles>(rows + group.styles, place, body) : body);
}
