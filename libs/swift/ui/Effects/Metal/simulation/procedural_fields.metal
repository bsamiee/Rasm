#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "callable.h"
#include "graphics/effects/particles/populations.h"
#include "graphics/effects/procedural.h"
#include "graphics/effects/sky/lightning.h"
#include "graphics/imaging/filters/distance_transform.h"
#include "graphics/imaging/patterns/ornament.h"
#include "graphics/imaging/patterns/shapes.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/ornament.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

struct Bolt {
    effect_lightning_drawing record;

    auto operator()(const Site at) const -> float4 {
        const Lightning bolt{record, at.payload};
        const auto through = [&](const float across) { return Ray{float3(at.position - at.bounds.xy + float2(across, 0.0F), 1.0F), float3(0.0F, 0.0F, -1.0F)}; };
        const metal::float2x3 seen = bolt.seen(through(0.0F), through(at.pixel));
        return at.shown(bolt.over(at.linear(at.center()), at.linear(at.colors[0]).rgb * seen[0] + at.linear(at.colors[1]).rgb * seen[1]));
    }
};

struct Pattern_grid {
    imaging_ornament_picture record;

    auto operator()(const Site at) const -> float4 {
        const float4 layer = ornament_painted(record, Ornament::in(at.payload), at.texel(), [&](const uint entry) { return at.ink(entry); });
        return at.shown(source_over(at.linear(at.color), layer));
    }
};

struct Alpha_outline {
    shader_alpha_outline record;

    template <typename Color>
    auto stroke(const Site edge, const float distance, const Color color) const -> float {
        const float radius = 0.5F * metal::max(0.0F, varied(record.width, edge, color));
        const float inner = metal::min(record.reach, radius * (1.0F - record.alignment));
        const float outer = metal::min(record.reach, radius * (1.0F + record.alignment));
        return outline_coverage(distance - 0.5F * (outer - inner), inner + outer, edge.pixel);
    }

    template <typename Layer>
    [[gnu::always_inline]] auto operator()(const Layer_site<Layer> at) const -> float4 {
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        const auto layer = at.site;
        const auto distance = [&](const float2 position) {
            const float2 uv = (position - layer.bounds.xy) / layer.extent();
            return (2.0F * float(layer.image.sample(linear, uv).a) - 1.0F) * record.range;
        };
        const float d = distance(layer.position);
        const float4 center = at.center();
        const auto coverage = [&] {
            const auto edge_point = [&] {
                const float2 step(layer.pixel, 0.0F);
                const float2 gradient =
                    float2(distance(layer.position + step) - distance(layer.position - step), distance(layer.position + step.yx) - distance(layer.position - step.yx)) / (2.0F * layer.pixel);
                const float2 shift = d * gradient / metal::max(metal::length_squared(gradient), 1e-4F);
                const float reach = metal::abs(d);
                return layer.position - metal::clamp(shift, -reach, reach);
            };
            const float2 edge = record.width.coverage.kind == shader_coverage_kind_constant ? layer.position : edge_point();
            return stroke({layer.bounds, edge, layer.pixel, layer.encoding, {}}, d, [&] { return at.clamped(edge); });
        };
        const float amount = metal::abs(d) < metal::min(record.range, record.reach + layer.pixel) ? coverage() : 0.0F;
        return amount > 0.0F ? layer.shown(source_over(layer.linear(center), amount * layer.linear(layer.colors[0]))) : center;
    }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

INSTANTIATE_NAMED_VIEW("lightning", Bolt);
INSTANTIATE_NAMED_EFFECT("image_lightning", Bolt);
INSTANTIATE_NAMED_VIEW("pattern_grid", Pattern_grid);
INSTANTIATE_VIEW(effect_population_layer);
INSTANTIATE_NAMED_VIEW("alpha_outline", Alpha_outline);

[[kernel]] void alpha_outline_field(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> source [[texture(1)]],
    const metal::texture2d<float, metal::access::read> field [[texture(2)]],
    const metal::texture2d<half> width_image [[texture(3)]],
    constant shader_effect_frame& frame [[buffer(0)]],
    constant shader_alpha_outline& record [[buffer(1)]],
    constant float4& ink [[buffer(2)]],
    constant shading_color_encoding& input [[buffer(3)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    const Alpha_outline outline{record};
    const float4 center = source.read(pixel);
    const auto coverage = [&] {
        const int4 seeds = labeled_sites(field.read(pixel));
        const bool inside = metal::all(seeds.xy == int2(pixel));
        const float2 nearest = float2(inside ? seeds.zw : seeds.xy);
        const float2 delta = float2(pixel) - nearest;
        const float length = metal::fast::length(delta);
        const float distance = (length - 0.5F) * frame.pixel;
        const auto marked = [&] {
            const float2 at = nearest + 0.5F + 0.5F * delta / length;
            const float4 bounds(0.0F, 0.0F, float2(texture_extent(source)) * frame.pixel);
            const Site edge{bounds, at * frame.pixel, frame.pixel, input, width_image};
            return outline.stroke(edge, inside ? -distance : distance, [&] { return bilinear(source, at); });
        };
        return nearest.x >= 0.0F && distance < outline.record.reach + frame.pixel ? marked() : 0.0F;
    };
    const float amount = metal::is_null_texture(field) ? 0.0F : coverage();
    const auto composited = [&] {
        const float4 base = display_decoded(center, input);
        return display_encoded(source_over(base, amount * ink), frame.encoding);
    };
    output.write(amount == 0.0F && input == frame.encoding ? center : composited(), pixel);
}
