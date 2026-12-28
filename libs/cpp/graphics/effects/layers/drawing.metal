#include <metal_stdlib>

#include "backgrounds.h"
#include "body.h"
#include "drawing.h"
#include "finishes.h"
#include "graphics/effects/effect.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "indicators.h"
#include "ink.h"
#include "tube.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Group_vertex {
    float4 position [[position]];
    float2 point;
    uint group [[flat]];
};

struct Placed_layer {
    metal::texture2d<float> picture;
    float4 rectangle;
    float share;
    float pixel;
    metal_wrap_mode_code across;
    metal_wrap_mode_code down;

    auto covers(const float2 at) const -> float2 { return metal::saturate(0.5F + metal::min(at - rectangle.xy, rectangle.xy + rectangle.zw - at) / pixel); }

    auto read(const float2 at, const metal_wrap_mode_code beside, const metal_wrap_mode_code below) const -> float4 {
        const float2 size = float2(texture_extent(picture));
        const float2 texels = pixel * size / rectangle.zw;
        const float2 point = (at - rectangle.xy) / rectangle.zw * size;
        const auto gathered = [&] { return anisotropic(picture, point, metal::float2x2(float2(texels.x, 0.0F), float2(0.0F, texels.y)), beside, below); };
        return metal::all(texels <= 1.0F) ? trilinear(picture, point, 0.0F, beside, below) : gathered();
    }

    auto sample(const float2 at) const -> float4 {
        const float2 shown = covers(at);
        return share > 0.0F ? share * shown.x * shown.y * read(at, metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp) : float4(0.0F);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto held(const Site, const Placed_layer layer, const float2 at) -> float4 {
    const auto beyond = [&](const metal_wrap_mode_code wrap) { return wrap == metal_wrap_mode_code_black ? metal_wrap_mode_code_clamp : wrap; };
    const float2 shown = metal::select(float2(1.0F), layer.covers(at), bool2(layer.across == metal_wrap_mode_code_black, layer.down == metal_wrap_mode_code_black));
    return layer.share > 0.0F ? layer.share * shown.x * shown.y * layer.read(at, beyond(layer.across), beyond(layer.down)) : float4(0.0F);
}

[[gnu::always_inline]] static inline auto softened(const Layer_site<Placed_layer> at, const float2 place, const metal::float2x2 spread) -> float4 {
    return at.layer.share > 0.0F ? blurs::gathered(at.clamped_linear(), place, spread, at.site.reads, at.site.draw()) : float4(0.0F);
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [EFFECTS]

INSTANTIATE_EFFECT(effect_layer_body);
INSTANTIATE_EFFECT(effect_layer_styles);
INSTANTIATE_EFFECT(effect_layer_finish);
INSTANTIATE_EFFECT(effect_layer_sweep);
INSTANTIATE_EFFECT(effect_layer_tube);
INSTANTIATE_EFFECT(effect_layer_bleed);
INSTANTIATE_EFFECT(effect_background_points);
INSTANTIATE_EFFECT(effect_background_ornament);
INSTANTIATE_EFFECT(imaging_density_picture);
INSTANTIATE_EFFECT(effect_background_studio);
INSTANTIATE_EFFECT(effect_background_curtains);
INSTANTIATE_EFFECT(effect_background_silk);
INSTANTIATE_EFFECT(effect_background_strands);
INSTANTIATE_EFFECT(effect_background_ridges);
INSTANTIATE_EFFECT(effect_scrim);
INSTANTIATE_EFFECT(effect_loupe);
INSTANTIATE_EFFECT(effect_level);
INSTANTIATE_EFFECT(effect_front);
INSTANTIATE_EFFECT(effect_orb);
INSTANTIATE_EFFECT(effect_spotlight);

// --- [GROUPS]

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
    const metal::texture2d<float> picture [[texture(1)]],
    constant effect_layer_canvas& canvas [[buffer(0)]],
    const device effect_layer_group* const groups [[buffer(1)]],
    const device uchar* const bodies [[buffer(2)]],
    const device half4* const colors [[buffer(3)]]) -> float4 {
    const effect_layer_group group = groups[in.group];
    const device auto* const record = reinterpret_cast<const device effect_layer_body*>(bodies + group.body);
    const effect_layer_body body = *record;
    const Site site{group.rectangle, in.point, canvas.pixel, canvas.encoding, image, float4(0.0F), colors + group.first_color, step_after<effect_layer_body>(record)};
    const auto held = [&] { return edge_of(body.outline, site, site.items<effect_layer_region>(), body.regions).contour.area(float2(site.pixel)); };
    const Placed_layer layer{picture, group.rectangle, metal::is_null_texture(picture) ? 0.0F : held(), canvas.pixel, group.across, group.down};
    return group.opacity * stored(site, drawn(body, layered(site, layer)));
}
