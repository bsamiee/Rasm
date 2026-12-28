#include <metal_stdlib>

#include "bodies.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "layers.h"
#include "sections.h"
#include "view.h"

// --- [VALUES] --------------------------------------------------------------------------

constant bool notched [[function_constant(viewport_section_constant_notched)]];

// --- [TYPES] ---------------------------------------------------------------------------

struct Layer_varying {
    float4 position [[position]];
    float3 world [[user(world)]];
    float3 normal [[user(normal)]];
    float4 color [[user(color)]];
    uint body [[flat, user(body)]];
};

struct Layer {
    half4 color;
    float reach;

    auto depth() const -> float { return metal::abs(reach); }

    auto found() const -> bool { return reach != 0.0F; }
};

struct Held_layers {
    uint4 nearer [[color(1)]];
    uint4 farther [[color(2)]];
    float4 reaches [[color(3)]];
    float4 mixed [[color(4)]];
    float density [[color(5)]];

    auto at(const uint place) const -> Layer {
        const uint4 pair = place < 2U ? nearer : farther;
        return {as_type<half4>(place % 2U == 0U ? pair.xy : pair.zw), reaches[place]};
    }

    auto with_layer(const Layer layer, constant viewport_layers& layers) const -> Held_layers {
        constexpr float densest = 16.0F;
        const uint ordered = metal::min(layers.ordered, uint(viewport_most_layers));
        const uint4 places(0U, 1U, 2U, 3U);
        const uint rank = uint(metal::dot(float4(reaches != 0.0F && metal::abs(reaches) <= layer.depth() && places < ordered), float4(1.0F)));
        const auto placed = [&](const uint place) { return place >= ordered || place < rank ? at(place) : place == rank ? layer : at(place - 1U); };
        const Layer first = placed(0U);
        const Layer second = placed(1U);
        const Layer third = placed(2U);
        const Layer fourth = placed(3U);
        const Layer spare = rank < ordered ? at(ordered - 1U) : layer;
        const float taken = spare.found() ? metal::min(-log1p(-float(spare.color.a)), densest) : 0.0F;
        const float weight = taken / (1.0F + layers.falloff * spare.depth());
        return {
            uint4(as_type<uint2>(first.color), as_type<uint2>(second.color)),
            uint4(as_type<uint2>(third.color), as_type<uint2>(fourth.color)),
            float4(first.reach, second.reach, third.reach, fourth.reach),
            mixed + weight * float4(float3(spare.color.rgb), 1.0F),
            density + taken
        };
    }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[fragment]] Held_layers viewport_layers_gather(const Layer_varying in [[stage_in]],
    const uint triangle [[primitive_id]],
    const bool clockwise [[front_facing]],
    const Held_layers held,
    constant viewport_section& section [[buffer(0)]],
    const device viewport_body* const bodies [[buffer(1)]],
    constant viewport_layers& layers [[buffer(2)]],
    const device packed_float4* const colors [[buffer(3)]],
    const metal::texture2d<float, metal::access::read> scene [[texture(0)]]) {
    const viewport::View view = viewport::View::from(section.camera);
    const Ray ray = view.ray(in.position.xy);
    const device viewport_body& body = bodies[in.body];
    const viewport_identity identity = viewport::identity_of(body, triangle);
    const float4 color = float4(layers.tint) * in.color * (identity.material < layers.colors ? float4(colors[identity.material]) : float4(1.0F));
    const float edge = metal::powr(1.0F - metal::saturate(metal::abs(metal::dot(safe_normalize(in.normal), ray.direction))), metal::max(layers.rim, FLT_MIN));
    const shading_camera_depth coding = section.camera.depth;
    const float shown = metal::is_null_texture(scene) ? INFINITY : coding(scene.read(uint2(in.position.xy)).r);
    const float behind = view.distance(in.world) * (1.0F - layers.bias) - shown;
    const float unseen = layers.hidden * (metal::isfinite(layers.fade) ? metal::saturate(1.0F - behind / layers.fade) : 1.0F);
    const float kept = (identity.object - layers.focus < layers.focused ? 1.0F : layers.others) * (behind > 0.0F ? unseen : 1.0F);
    const float opacity = metal::saturate(color.a * metal::mix(layers.facing, 1.0F, edge) * kept);
    const bool outside = clockwise == viewport::Placement::of(body).mirrored;
    const float reach = metal::max(metal::dot(in.world - ray.origin, ray.direction), FLT_MIN);
    const Layer layer{half4(float4(color.rgb, opacity)), outside ? reach : -reach};
    const bool removed = notched && viewport::taken(section, in.world, true);
    return opacity > 0.0F && !removed ? held.with_layer(layer, layers) : held;
}

[[fragment]] float4 viewport_layers_resolve(const float4 behind [[color(0)]], const Held_layers held, constant viewport_layers& layers [[buffer(2)]]) {
    const float3 mixed = held.mixed.w > 0.0F ? held.mixed.rgb / held.mixed.w : float3(0.0F);
    const float4 rest = premultiply(float4(mixed, -expm1(-held.density) * layers.rest));
    return fold(Steps<viewport_most_layers>(), source_over(behind, rest), [&](const uint index, const float4 through) {
        const uint place = viewport_most_layers - 1U - index;
        const Layer layer = held.at(place);
        const float next = place + 1U < viewport_most_layers ? held.at(place + 1U).depth() : 0.0F;
        const float thickness = layer.reach > 0.0F ? metal::max(next - layer.depth(), 0.0F) : 0.0F;
        const auto stained = [&] { return through.rgb * metal::exp(metal::log(metal::clamp(float3(layer.color.rgb), 0x1p-16F, 1.0F)) * metal::min(thickness / layers.stain, FLT_MAX)); };
        return layer.found() ? source_over(float4(thickness > 0.0F ? stained() : through.rgb, through.a), premultiply(float4(layer.color))) : through;
    });
}
