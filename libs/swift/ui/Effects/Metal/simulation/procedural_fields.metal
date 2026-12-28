#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "color/views.h"
#include "graphics/effects/particles/populations.h"
#include "graphics/effects/procedural.h"
#include "graphics/imaging/filters/distance_transform.h"
#include "graphics/imaging/patterns/density.h"
#include "graphics/imaging/procedural/atmosphere.h"
#include "graphics/imaging/procedural/flames.h"
#include "graphics/imaging/procedural/patterns.h"
#include "graphics/imaging/procedural/shapes.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "view.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint starfield_most_visits = 544U;
constexpr constant uint population_most_visits = 448U;

// --- [OPERATIONS] ----------------------------------------------------------------------

struct Starfield {
    shader_starfield record;

    template <typename Layer>
    [[gnu::always_inline]] auto operator()(const Layer_site<Layer> at) const -> float4 {
        const Site site = at;
        const Starfield_layer sky = record.sky;
        const auto color = [&](const float2 position) { return at.clamped(position); };
        const auto read = [&](const thread shader_scatter_coverage& coverage)
                              __attribute__((always_inline)) { return scatter_reader({coverage.density, coverage.size, coverage.gain, coverage.attractor, {}}, site, color); };
        const auto palette = [&](const uint index) __attribute__((always_inline)) { return site.linear(site.colors[index]).rgb; };
        const float3 light = starfield_radiance<starfield_most_visits>(sky, site.centered() / site.side(), site.pixel / site.side(), record.colors, read(record.stars), read(record.clusters), palette);
        const float4 source = site.linear(at.center());
        return site.shown(float4((1.0F - sky.dimming) * source.rgb + source.a * light, source.a));
    }
};

struct Lightning {
    shader_lightning record;

    template <int Levels, typename Node, typename Radius>
    auto segments(const float2 point, const float2 start, const float2 direction, const float length, const float support, const Node node, const Radius radius) const -> Shape_sample<float> {
        constexpr int count = 1 << Levels;
        const float2 delta = point - start;
        const float along = metal::dot(delta, direction);
        const float sway = record.path.displacement * length * float(metal::min(Levels, record.path.depth));
        const auto visited = [&] {
            const float2 interval = metal::saturate((along + float2(-support, support)) / length) * float(count);
            const int2 indices = metal::min(int2(interval), count - 1);
            struct Stroke {
                float2 endpoint;
                float width;
                Shape_sample<float> nearest;
            };
            const auto sweep = [&](const uint step, const Stroke held) {
                const int index = indices.x + int(step) + 1;
                const float2 next = node(index);
                const float width = radius(index);
                const Shape_sample<float> sample = shape_sample(capsule(held.endpoint, next, held.width, width), point);
                return Stroke{next, width, bolt_nearer(held.nearest, sample)};
            };
            const Stroke first{node(indices.x), radius(indices.x), shape_empty()};
            return fold(Steps<uint(count)>(uint(indices.y - indices.x) + 1U), first, sweep).nearest;
        };
        return length > 0.0F && along >= -support && along <= length + support && metal::abs(wedge(delta, direction)) <= support + sway ? visited() : shape_empty();
    }

    auto field(const float2 point, const float pixel) const -> Shape_sample<float> {
        const Bolt_path path = record.path;
        const float length = 2.0F * path.length;
        const float support = record.support + 0.5F * pixel;
        const Shape_sample<float> trunk = segments<bolt_limit_levels>(
            point,
            float2(0.0F, path.length),
            float2(0.0F, -1.0F),
            length,
            support,
            [&](const int index) { return bolt_channel(path, index); },
            [&](const int index) { return bolt_trunk_radius(path, index); });
        const auto forked = [&](const int index) {
            const Bolt_subfork branch = bolt_subfork(path, index);
            const auto trace = [&] {
                return segments<bolt_limit_forks>(
                    point,
                    branch.start,
                    branch.direction,
                    branch.reach,
                    support,
                    [&](const int node) { return bolt_vertex<bolt_limit_forks>(path, int2(node, index), branch.start, branch.direction, branch.reach); },
                    [&](const int node) { return bolt_branch_radius(path, branch.scale, node); });
            };
            const float sway = path.displacement * float(metal::min(int(bolt_limit_forks), path.depth));
            return branch.active && metal::abs(point.y - branch.start.y) <= branch.reach * (1.0F + sway) + support ? trace() : shape_empty();
        };
        const auto branches = [&](const uint index, const Shape_sample<float> held) { return bolt_nearer(held, forked(int(index) + 1)); };
        return path.taper > 0.0F && path.chance > 0.0F && length > 0.0F ? fold(Steps<(1U << bolt_limit_levels) - 1U>(record.branches), trunk, branches) : trunk;
    }

    auto paint(const float4 base, const float4 core, const float4 corona, const Shape_sample<float> found, const float pixel) const -> float4 {
        const float faded = 1.0F - metal::smoothstep(0.75F * record.support, record.support, metal::max(found.distance, 0.0F));
        const float glow = record.field.gain * faded * bolt_corona(found, record.field.reach);
        const float channel = metal::min(metal::saturate(found.width / pixel), shape_coverage(found.distance, pixel));
        const float3 light = record.radiance * (core.rgb * metal::max(channel, metal::saturate(glow)) + corona.rgb * glow);
        return float4(base.rgb * record.flash + light, metal::max(base.a, metal::saturate(metal::max3(light.r, light.g, light.b))));
    }

    auto operator()(const Site at) const -> float4 {
        const metal::float3x2 frame = transform(record.field.frame);
        const float pixel = noise_footprint(frame);
        const Shape_sample<float> found = record.path.length > 0.0F && record.path.thickness > 0.0F && record.radiance > 0.0F ? field(frame * float3(at.texel(), 1.0F), pixel) : shape_empty();
        return at.shown(paint(at.linear(at.center()), at.linear(at.colors[0]), at.linear(at.colors[1]), found, pixel));
    }
};

struct Pattern_grid {
    Grid_layer record;

    auto operator()(const Site at) const -> float4 {
        const float4 layer = grid_shade(record, at.ink(0U), at.ink(1U), at.ink(2U), transform(record.frame) * float3(at.texel(), 1.0F));
        return at.shown(blend_normal_premul(at.linear(at.color), layer));
    }
};

struct Shape {
    shader_shape record;

    auto operator()(const Site at) const -> float4 {
        const metal::float3x2 frame = transform(record.style.frame);
        const float2 point = frame * float3(at.texel(), 1.0F);
        const float panel = Rounded_rectangle{float2(record.half_size), float4(record.corner), 1.0F}(point.x, point.y).distance;
        const float disc = metal::length(point - float2(record.disc)) - record.disc_radius;
        const Shape_join<float> joined = Shape_join<float>{record.melting, 0.0F}.joined({panel, float2(0.0F)}, 0.0F).joined({disc, float2(0.0F)}, 1.0F);
        const float4 ink = metal::mix(at.ink(0U), at.ink(1U), joined.mixed());
        const float2 cover = shape_coverages(record.style, Shape_sample<float>{joined.contour().distance, INFINITY}, point, seeded(record.style.seed), noise_footprint(frame));
        return at.shown(blend_normal_premul(at.linear(at.color), shape_paint(cover, float4(ink.rgb, ink.a * record.fill), ink)));
    }
};

struct Population_field {
    shader_population_field record;

    template <typename Layer>
    [[gnu::always_inline]] auto operator()(const Layer_site<Layer> at) const -> float4 {
        const Site site = at;
        const auto read = scatter_reader(record.elements, site, [&](const float2 position) { return at.clamped(position); });
        const auto tint = [&](const float draw) { return metal::mix(site.ink(0U), site.ink(1U), draw); };
        const Sprite stamp{record.sprite, site.payload, site.pixel / site.side()};
        const float4 light = population_light<population_most_visits>({record.elements.elements, record.clusters, record.cluster}, stamp, site.centered() / site.side(), read, tint, site.ink(2U));
        return site.shown(blend_normal_premul(site.linear(at.center()), light));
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
        return amount > 0.0F ? layer.shown(blend_normal_premul(layer.linear(center), amount * layer.linear(layer.colors[0]))) : center;
    }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

INSTANTIATE_NAMED_VIEW("starfield", Starfield);
INSTANTIATE_NAMED_VIEW("imaging_density_step", Layer_view<density_layer<Table_texels>>);
INSTANTIATE_NAMED_VIEW("flame", Layer_view<flame_from<Table_texels>>);
INSTANTIATE_NAMED_VIEW("embers", Layer_view<embers_from<Table_texels>>);
INSTANTIATE_NAMED_VIEW("lightning", Lightning);
INSTANTIATE_NAMED_VIEW("pattern_grid", Pattern_grid);
INSTANTIATE_NAMED_VIEW("shape", Shape);
INSTANTIATE_NAMED_EFFECT("image_shape", Shape);
INSTANTIATE_NAMED_VIEW("population_field", Population_field);
INSTANTIATE_NAMED_VIEW("alpha_outline", Alpha_outline);

[[kernel]] void lightning_field(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> source [[texture(1)]],
    const metal::texture2d<float, metal::access::read> field [[texture(2)]],
    constant shader_effect_frame& frame [[buffer(0)]],
    constant shader_lightning& record [[buffer(1)]],
    const device float4* const palette [[buffer(2)]],
    constant metal_display_encoding& input [[buffer(3)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    const Lightning bolt{record};
    const float4 base = display_decoded_premultiplied(source.read(pixel), input);
    const float2 distance = metal::is_null_texture(field) ? float2(INFINITY, 0.0F) : field.read(pixel).xy;
    const float4 lit = bolt.paint(base, palette[0], palette[1], Shape_sample<float>{distance.x, distance.y}, noise_footprint(transform(record.field.frame)));
    output.write(display_encoded_premultiplied(lit, frame.encoding), pixel);
}

[[kernel]] void alpha_outline_field(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> source [[texture(1)]],
    const metal::texture2d<float, metal::access::read> field [[texture(2)]],
    const metal::texture2d<half> width_image [[texture(3)]],
    constant shader_effect_frame& frame [[buffer(0)]],
    constant shader_alpha_outline& record [[buffer(1)]],
    constant float4& ink [[buffer(2)]],
    constant metal_display_encoding& input [[buffer(3)]],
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
            return outline.stroke(edge, inside ? -distance : distance, [&] { return bilinear(source, at, metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp); });
        };
        return nearest.x >= 0.0F && distance < outline.record.reach + frame.pixel ? marked() : 0.0F;
    };
    const float amount = metal::is_null_texture(field) ? 0.0F : coverage();
    const auto composited = [&] {
        const float4 base = display_decoded_premultiplied(center, input);
        return display_encoded_premultiplied(blend_normal_premul(base, amount * ink), frame.encoding);
    };
    output.write(amount == 0.0F && input == frame.encoding ? center : composited(), pixel);
}
