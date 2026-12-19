#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "effect.h"
#include "graphics/effects/procedural.h"
#include "graphics/imaging/procedural/patterns.h"
#include "graphics/imaging/procedural/shapes.h"
#include "graphics/imaging/procedural/textures.h"
#include "graphics/shading/blend.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/optics.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/stars.h"
#include "surface.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto veiled(const half4 base, const float3 color, const float opacity) -> half4 { return blend_normal_premul(base, premultiply(half4(metal::saturate(float4(color, opacity))))); }

// --- [BACKDROPS]

template <bool Sampled>
struct Starfield {
    shader_starfield record;

    template <typename Tint>
    auto sample_sky(const Layer_site at, const metal_star_parameters stars, const float2 point, const float side, const Tint tint, const metal::false_type) const -> float4 {
        const Site site = at.site;
        const auto read = scatter_reader(record.stars, at.place(), [&](const float2 position) { return at.clamped(position); });
        const float3 light = star_light(stars, point, site.pixel / side, read, tint, record.jitter, record.variation, record.rotation, record.ray_width);
        const float density_cover = record.nebula > 0.0F || record.dust > 0.0F ? covered(record.stars.density, at.place(), [&] { return at.center(); }) : 0.0F;
        return float4(light, density_cover);
    }

    template <typename Tint>
    auto sample_sky(const Layer_site at, const metal_star_parameters stars, const float2 point, const float side, const Tint tint, const metal::true_type) const -> float4 {
        const Site site = at.site;
        const Sampled_scatter_reader cached{site.image, site.extent(), side, record.margin * side / site.extent()};
        const float3 light = star_light(stars, point, site.pixel / side, cached, tint, record.jitter, record.variation, record.rotation, record.ray_width);
        const float density_cover = record.nebula > 0.0F || record.dust > 0.0F ? cached.sample(point).x : 0.0F;
        return float4(light, density_cover);
    }

    auto operator()(const Layer_site at) const -> half4 {
        const Site site = at.site;
        const float side = metal::min(site.extent().x, site.extent().y);
        const float2 point = site.centered() / side;
        const metal_star_parameters stars{record.stars.elements, packed_float2(record.streak), record.flight, record.halo, record.spikes, record.points, record.twinkle, record.rate};
        const uint last = record.palette_count - 1U;
        const auto color = [&](const uint index) __attribute__((always_inline)) { return site.linear(site.colors[index]).rgb; };
        const auto tint = [&](const float draw) __attribute__((always_inline)) {
            const float share = draw < record.warm ? 0.5F * (1.0F + safe_div(draw, record.warm)) : 0.5F * safe_div(draw - record.warm, 1.0F - record.warm);
            const float position = metal::saturate(share) * float(last);
            const uint left = metal::min(uint(position), last);
            return metal::mix(color(left), color(metal::min(left + 1U, last)), metal::fract(position));
        };
        const float4 sampled = sample_sky(at, stars, point, side, tint, metal::bool_constant<Sampled>{});
        const auto sky = [&] {
            const auto cloud = [&](const uint lane) { return noise_sample(record.clouds, float4(point, 0.0F, 0.0F), branch(seeded(stars.elements.seed), lane)).value; };
            const float body = metal::saturate(varied(1.0F, stars.elements.density.least, sampled.w));
            const float glow = record.nebula > 0.0F && record.density > 0.0F ? smootherstep(1.0F - record.density, 1.0F, cloud(3U)) * record.nebula * body * body : 0.0F;
            const auto dust = [&](const float value) {
                const float2 range = record.dust_range;
                return range.x < range.y ? metal::smoothstep(range.x, range.y, value) : metal::step(range.x, value);
            };
            const float depth = record.dust > 0.0F ? record.dust * body * dust(cloud(4U)) : 0.0F;
            return (sampled.rgb + color(record.palette_count) * glow) * metal::fast::exp(-depth * record.extinction);
        };
        const float4 source = site.linear(at.center());
        return site.shown(float4(source.rgb + source.a * (record.nebula > 0.0F || record.dust > 0.0F ? sky() : sampled.rgb), source.a));
    }
};

[[kernel]] void starfield_coverage(metal::texture2d<half, metal::access::write> output [[texture(0)]],
    metal::texture2d<half> source [[texture(1)]],
    metal::texture2d<half> density_image [[texture(2)]],
    metal::texture2d<half> size_image [[texture(3)]],
    metal::texture2d<half> gain_image [[texture(4)]],
    constant shader_effect_frame& frame [[buffer(0)]],
    constant shader_starfield& record [[buffer(1)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    const float2 out_extent(output.get_width(), output.get_height());
    const float2 src_extent(source.get_width(), source.get_height());
    const float2 map_uv = (float2(pixel) + 0.5F) / out_extent;
    const float2 margin = record.margin * metal::min(src_extent.x, src_extent.y) / src_extent;
    const float2 uv = map_uv * (1.0F + 2.0F * margin) - margin;
    const float4 bounds(0.0F, 0.0F, src_extent * frame.pixel);
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const auto color = [&] { return source.sample(linear, uv); };
    const auto sample = [&](const metal_varying_parameters value, const shader_coverage field, const metal::texture2d<half> image) {
        return value.least == 1.0F ? 1.0H : half(covered(field, Coverage_place{bounds, uv * bounds.zw, frame.pixel, frame.encoding, image}, color));
    };
    output.write(half4(sample(record.stars.elements.density, record.stars.density, density_image),
                     sample(record.stars.elements.size, record.stars.size, size_image),
                     sample(record.stars.elements.gain, record.stars.gain, gain_image),
                     1.0H),
        pixel);
}

template <bool Sampled>
struct Noise_field {
    shader_noise_field record;

    auto point(const float2 uv, const float2 extent) const -> float2 { return (uv - record.center) * extent / metal::min(extent.x, extent.y) * float2(1.0F, -1.0F); }

    template <typename Ramp>
    auto light(const float2 position, const float2 extent, const Ramp ramp) const -> float4 {
        const float2 orthogonal(-record.axis.y, record.axis.x);
        const bool mist = record.depth > 0.0F;
        const auto noise = record.source;
        const Noise_layer field{
            .noise = noise,
            .warp_basis =
                {.scale_x = noise.scale_x,
                    .scale_y = noise.scale_y,
                    .drift_x = noise.drift_x,
                    .drift_y = noise.drift_y,
                    .evolution = noise.evolution,
                    .octaves = {2.0F, 0.5F, 2.0F},
                    .dimensions = noise.dimensions,
                    .basis = noise.basis,
                    .perlin = noise.perlin},
            .frame = {{packed_float2(record.axis.x, orthogonal.x), packed_float2(record.axis.y, orthogonal.y), packed_float2(0.0F)}},
            .seed = record.seed,
            .warp = mist ? 0.05F : 0.0F,
            .has_extinction = uint(mist),
            .extinction = record.depth,
            .contrast = record.contrast,
            .lighting = packed_float2(-noise.scale_x, noise.scale_y) * metal::rsqrt(2.0F),
            .shadow = mist ? 0.32F : 0.0F,
            .bank = mist ? 0.62F : 0.0F
        };
        const auto glow = [](const float4 color) { return color.rgb; };
        const auto read = [](const metal_varying_parameters number, const float2) __attribute__((always_inline)) { return number.value; };
        return noise_light(field, position, extent, ramp, glow, read);
    }

    template <typename Ramp>
    auto shade(const Site at, const float2 position, const Ramp ramp, const metal::false_type) const -> float4 {
        return light(position, at.extent(), ramp);
    }

    template <typename Ramp>
    auto shade(const Site at, const float2, const Ramp ramp, const metal::true_type) const -> float4 {
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        return premultiply(ramp(float(at.image.sample(linear, at.uv()).x)));
    }

    auto operator()(const Site at) const -> half4 {
        const float2 position = point(at.uv(), at.extent());
        const float region = covered(record.coverage, at.place(), [&] { return at.center(); });
        const float focus = record.falloff > 0.0F ? metal::fast::exp(-record.falloff * metal::length_squared(position)) : 1.0F;
        const auto ramp = [&](const float value) {
            const float level = metal::saturate(value);
            const float stop = level * focus * float(record.colors - 1U);
            const float4 low = unpremultiply(at.linear(at.colors[uint(stop)]));
            const float4 high = unpremultiply(at.linear(at.colors[uint(metal::ceil(stop))]));
            const float4 color = record.depth > 0.0F ? float4(low.rgb, low.a * metal::smoothstep(0.28F, 0.88F, level)) : metal::mix(low, high, metal::fract(stop));
            return float4(color.rgb, color.a * region);
        };
        const float4 layer = shade(at, position, ramp, metal::bool_constant<Sampled>{});
        return record.opacity > 0.0F && layer.a > 0.0F ? at.shown(blend_normal_premul(at.linear(at.color), layer * record.opacity)) : at.color;
    }
};

[[kernel]] void noise_exposure(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant shader_noise_field& record [[buffer(0)]], const uint2 pixel [[thread_position_in_grid]]) {
    const Noise_field<false> field{record};
    const float2 extent(output.get_width(), output.get_height());
    const float2 position = field.point((float2(pixel) + 0.5F) / extent, extent);
    output.write(field.light(position, extent, [](const float signal) { return float4(signal, 0.0F, 0.0F, 1.0F); }), pixel);
}

struct Plasma_bands {
    shader_plasma_bands record;

    auto operator()(const Site at) const -> half4 {
        const float2 point = at.uv() * record.scale;
        const float2 warp = float2(gradient_noise(point + record.drift, record.seed), gradient_noise(point + 13.7F - record.drift, record.seed + 5U));
        const float2 phase = point * record.frequency + warp * record.warp + record.phase;
        const float band = metal::smoothstep(record.threshold - 0.15F, record.threshold + 0.15F, 0.5F + 0.5F * metal::fast::sin(phase.x) * metal::fast::cos(phase.y));
        return veiled(at.color, metal::mix(at.straight(1U).rgb, at.straight(0U).rgb, band), record.opacity);
    }
};

// --- [LIGHTS]

struct Plasma_field {
    shader_plasma_field record;

    auto interference(const float2 uv) const -> half4 {
        const float2 t = uv * record.frequency;
        const float3 angle = record.phase.xyz + float3(0.0F, M_PI_2_F, 0.0F) + float3(t, 0.8F * (t.x + t.y));
        return half4(foil_interference(half(metal::dot(metal::fast::sin(angle), float3(0.18F))), half(record.intensity * 0.1F)), 1.0H);
    }

    auto operator()(const Site at) const -> half4 {
        const float2 uv = at.uv();
        const auto gradient = [&] {
            const float4 waves = float4(uv, uv.x + uv.y, metal::fast::length(uv - 0.5F)) * record.frequency * float4(1.0F, 1.0F, 0.7F, 1.8F) + record.phase;
            const float level = 0.5F + 0.5F * metal::fast::sin(metal::dot(metal::fast::sin(waves), float4(0.85F)));
            return screen_emission(at.color, half3(metal::mix(at.straight(1U).rgb, at.straight(0U).rgb, level) * record.intensity));
        };
        return record.interference <= 0.0F ? gradient() : record.interference >= 1.0F ? interference(uv) : metal::mix(gradient(), interference(uv), half(record.interference));
    }
};

[[kernel]] void field_interference(metal::texture2d<half, metal::access::write> output [[texture(0)]],
    constant shader_plasma_field& field [[buffer(0)]],
    const uint2 pixel [[thread_position_in_grid]],
    const uint2 extent [[threads_per_grid]]) {
    output.write(Plasma_field{field}.interference((float2(pixel) + 0.5F) / float2(extent)), pixel);
}

struct Lightning {
    shader_lightning record;

    template <int Levels, typename Node, typename Radius>
    auto segments(const float2 point, const float2 start, const float2 direction, const float length, const float support, const Node node, const Radius radius) const -> Field_sample {
        constexpr int count = 1 << Levels;
        const float2 delta = point - start;
        const float along = metal::dot(delta, direction);
        const float sway = record.path.displacement * length * float(metal::min(Levels, record.path.depth));
        const auto visited = [&] {
            const float2 interval = metal::saturate((along + float2(-support, support)) / length) * float(count);
            const int2 indices = metal::min(int2(interval), count - 1);
            const auto sweep = [&](const auto& self, const int index, const float2 point_before, const Field_sample held) __attribute__((always_inline)) -> float2 {
                const float2 next = node(index + 1);
                const Field_sample joined = field_union(held, field_capsule(point, point_before, next, radius(index), radius(index + 1)), 0.0F);
                return index < indices.y ? self(self, index + 1, next, joined) : float2(joined.distance, joined.width);
            };
            const float2 nearest = sweep(sweep, indices.x, node(indices.x), field_empty());
            return Field_sample{nearest.x, nearest.y};
        };
        return length > 0.0F && along >= -support && along <= length + support && metal::abs(wedge(delta, direction)) <= support + sway ? visited() : field_empty();
    }

    auto field(const float2 point, const float pixel) const -> Field_sample {
        const Bolt_path path = record.path;
        const float length = 2.0F * path.length;
        const float support = record.support + 0.5F * pixel;
        const Field_sample trunk = segments<bolt_limit_levels>(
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
            return branch.active && metal::abs(point.y - branch.start.y) <= branch.reach * (1.0F + sway) + support ? trace() : field_empty();
        };
        const auto branches = [&](const auto& self, const uint index, const Field_sample held) __attribute__((always_inline)) -> float2 {
            return index <= record.branches ? self(self, index + 1U, field_union(held, forked(int(index)), 0.0F)) : float2(held.distance, held.width);
        };
        const float2 result = path.taper > 0.0F && path.chance > 0.0F && length > 0.0F ? branches(branches, 1U, trunk) : float2(trunk.distance, trunk.width);
        return {result.x, result.y};
    }

    auto paint(const float4 base, const float4 core, const float4 corona, const Field_sample found, const float pixel) const -> float4 {
        const auto halo = [&] {
            const float edge = 1.0F - metal::smoothstep(0.75F * record.support, record.support, metal::max(found.distance, 0.0F));
            return edge * bolt_halo(found.distance, found.width, record.glow_reach, record.glow_gain, record.falloff);
        };
        const float glow = record.glow_reach > 0.0F && found.width > 0.0F && found.distance < record.support ? halo() : 0.0F;
        const float sheath =
            record.glow_reach > 0.0F && found.width > 0.0F && found.distance < record.support ? bolt_sheath(found.distance, found.width, record.glow_reach, record.glow_gain, record.falloff) : 0.0F;
        const float channel = metal::min(metal::saturate(found.width / pixel), field_coverage(found.distance, pixel));
        const float3 light = record.radiance * (core.rgb * metal::max(channel, sheath) + corona.rgb * glow);
        return float4(base.rgb * record.flash + light, metal::max(base.a, metal::saturate(metal::max3(light.r, light.g, light.b))));
    }

    auto operator()(const Site at) const -> half4 {
        const float2 point = transform(record.frame) * float3(at.position - at.bounds.xy, 1.0F);
        const float pixel = at.pixel * record.units_per_point;
        const Field_sample found = record.path.length > 0.0F && record.path.thickness > 0.0F && record.radiance > 0.0F ? field(point, pixel) : field_empty();
        return at.shown(paint(at.linear(at.center()), at.linear(at.colors[0]), at.linear(at.colors[1]), found, pixel));
    }
};

struct Bokeh_field {
    shader_bokeh_field record;

    auto operator()(const Layer_site at) const -> half4 {
        const Site site = at.site;
        const float side = metal::min(site.extent().x, site.extent().y);
        const float pixel = site.pixel / side;
        const float2 point = site.centered() / side;
        const auto read = scatter_reader(record.lights, at.place(), [&](const float2 position) { return at.clamped(position); });
        const auto elements = record.lights.elements;
        const float3 warm = site.linear(site.colors[0U]).rgb;
        const float3 cool = site.linear(site.colors[1U]).rgb;
        const auto outline = iris_outline(record.iris);
        const auto weights = iris_weights(record.iris, record.fringe);
        const float4 source = site.linear(at.center());
        const auto layer = [&](const float4 background, const Scatter_lattice lattice, const float depth, const float range) {
            const float nearest = metal::fast::powr(record.depth, -depth);
            const float farthest = metal::fast::powr(record.depth, -depth - range);
            const auto reach = [&](const float size, const float, const Scatter_lattice) {
                const float blur = record.defocus * metal::max(metal::abs(nearest - record.focus), metal::abs(farthest - record.focus));
                const float radius = size * nearest + blur;
                return (radius * record.iris.circumradius + 0.5F * metal::max(pixel, radius * record.softness)) / metal::min(1.0F, record.iris.squeeze) + record.turbulence;
            };
            const auto emit = [&](const float4 held, const Scattered light, const float2 offset, const Scatter_lattice) {
                const auto swayed = [&] {
                    const float2 position = light.site / record.eddy;
                    const auto wind = [&](const uint lane) { return gradient_noise(float3(position, record.evolution), branch(seeded(elements.seed), lane)); };
                    return offset - record.turbulence * metal::clamp(float2(wind(0U), wind(1U)), -1.0F, 1.0F);
                };
                const float2 delta = record.turbulence > 0.0F ? swayed() : offset;
                const float scale = range > 0.0F ? metal::fast::powr(record.depth, -depth - range * light.draw.y) : nearest;
                const float core = light.size * scale;
                const float radius = core + record.defocus * metal::abs(scale - record.focus);
                const float2 oblique = 2.0F * side * light.site / site.extent() * (record.clipping * radius);
                const float2 edge = outline(delta);
                const auto opening = [&](const float size, const float softness) {
                    const float band = metal::max(size * softness, pixel);
                    const float3 front = weights(edge, size, band).rgb;
                    return record.clipping > 0.0F && metal::any(front > 0.0F) ? metal::min(front, weights(outline(delta - oblique), size, band).rgb) : front;
                };
                const float3 disc = opening(radius, record.softness);
                const float3 rim = record.rim > 0.0F ? metal::max(0.0F, disc - opening(radius * 0.78F, metal::max(record.softness, 0.34F))) : float3(0.0F);
                const float t = light.draw.x;
                const float3 color = metal::mix(warm, cool, t);
                const float share = light.share * safe_div(core * core, radius * radius);
                const float3 flux = color * light.gain * share * (disc + record.rim * rim);
                const float alpha = record.strata > 0U ? metal::saturate(metal::dot(disc, float3(1.0F / 3.0F)) * share * 0.4F) : 0.0F;
                return float4(metal::mix(held.rgb, color * held.a * 0.04F, alpha) + held.a * flux, held.a);
            };
            return scatter_cells(elements, lattice, point, reach, record.strata > 0U ? 0.0F : pixel, read, background, emit);
        };
        const int count = int(metal::max(1U, record.strata));
        const auto painted = [&](const auto& self, const int index, const float4 held) -> float4 {
            const int level = index / count;
            const float middle = (float(level) + 0.5F) / float(elements.levels);
            const float span = record.variation / float(elements.levels);
            const float depth = middle - span * 0.5F + float(index % count) * span / float(count);
            const float cell = elements.spacing * metal::fast::powr(record.depth, -middle) * metal::fast::sqrt(float(count));
            const float2 travel = float2(elements.travel) * metal::fast::powr(record.depth, -depth);
            const float2 shift = metal::floor(travel / cell);
            const Scatter_lattice lattice = record.strata == 0U ? scatter_lattice(elements, level) : Scatter_lattice{travel - shift * cell, int2(shift), cell, 0.0F, 0.0F, 1.0F, index};
            const float4 next = layer(held, lattice, depth, count == 1 ? span : 0.0F);
            return index > 0 ? self(self, index - 1, next) : next;
        };
        return site.shown(elements.levels > 0U ? painted(painted, int(elements.levels) * count - 1, source) : source);
    }
};

// --- [SHAPES]

struct Pattern_grid {
    shader_pattern_grid record;

    auto operator()(const Site at) const -> half4 {
        const float2 extent = at.extent();
        const float side = metal::min(extent.x, extent.y);
        const float spacing = record.spacing * side;
        const float width = (record.pattern == grid_pattern_code_dots ? record.radius : record.stroke) * side;
        const Grid_layer grid{
            {}, record.seed, record.pattern, spacing, spacing * record.aspect, record.offset, record.offset_frequency, record.squash, record.squash_frequency, width, at.pixel, record.color_spread
        };
        const auto ink = [&](const uint index) { return unpremultiply(at.linear(at.colors[index])); };
        const float4 layer = grid_shade(grid, ink(0U), ink(1U), ink(2U), at.centered() * float2(1.0F, -1.0F));
        return at.shown(blend_normal_premul(at.linear(at.color), layer));
    }
};

struct Shape_composer {
    shader_shape_composer record;

    auto operator()(const Layer_site layer) const -> half4 {
        const Site at = layer.site;
        const float2 extent = at.extent();
        const float side = metal::min(extent.x, extent.y);
        const float pixel = at.pixel / side;
        const float2 point = at.centered() / side;
        const float4 near = unpremultiply(at.linear(at.colors[0U]));
        const float4 far = unpremultiply(at.linear(at.colors[1U]));
        const metal_seed_parameters seed{as_type<int>(record.edge_seed), 0U, metal_seed_stream_shapes};
        const Shape_layer style{{}, record.grain, seed, pixel, -0.5F * record.rim, record.rim, record.roughness, 0U, record.frequency};
        const auto paint = [&](const Field_sample field, const float2 place, const float4 tint, const uint key, const Shape_layer brush) {
            const float2 cover = shape_coverages(brush, field, place, key);
            return shape_paint(cover, float4(tint.rgb, tint.a * record.fill), tint);
        };
        const auto composed = [&] {
            const float panel = sdf_continuous_squircle(point, 0.5F * record.panel * extent / side, record.corner);
            const float disc = metal::fast::length(point - (record.center - 0.5F) * extent / side) - record.radius;
            const float2 shape = sdf_smin_cubic_blend(panel, disc, record.smoothing);
            return paint(Field_sample{shape.x, INFINITY}, point, metal::mix(near, far, shape.y), seeded(style.seed), style);
        };
        const auto copied = [&] {
            const auto read = scatter_reader(record.copies, at.place(), [&](const float2 site) { return layer.clamped(site); });
            const auto reach = [](const float radius, const float, const Scatter_lattice) { return radius; };
            return scatter_fold(record.copies.elements, point, reach, pixel, read, float4(0.0F), [&](const float4 held, const Scattered stamp, const float2 offset, const Scatter_lattice) {
                const float scale = stamp.size * (1.0F - record.spread * stamp.draw.x);
                const float2 local = rotation((2.0F * stamp.draw.y - 1.0F) * record.turn) * offset;
                const float2 panel = 0.5F * record.panel * scale;
                const float distance = sdf_continuous_squircle(local, panel, metal::min(record.corner, metal::min(panel.x, panel.y)));
                const float4 ink = metal::mix(near, far, stamp.draw.z);
                const float margin = metal::max(0.0F, stamp.size - metal::length(panel) - pixel);
                const float width = metal::min(record.rim, margin);
                const Shape_layer brush{{}, record.grain, style.seed, pixel, -0.5F * width, width, metal::min(record.roughness, margin - width), 0U, record.frequency};
                const float4 mark = paint(Field_sample{distance, INFINITY}, local, ink, branch(stamp.key, record.edge_seed), brush);
                return blend_normal_premul(held, mark * metal::saturate(stamp.gain * stamp.share));
            });
        };
        const float4 marked = record.copies.elements.levels == 0U ? composed() : copied();
        const half4 base = layer.center();
        return marked.a > 0.0F ? at.shown(blend_normal_premul(at.linear(base), marked)) : base;
    }
};

struct Alpha_outline {
    shader_alpha_outline record;

    template <typename Color>
    auto stroke(const Coverage_place edge, const float distance, const Color color) const -> float {
        const float radius = 0.5F * metal::max(0.0F, varied(record.width, edge, color));
        const float inner = metal::min(record.reach, radius * (1.0F - record.alignment));
        const float outer = metal::min(record.reach, radius * (1.0F + record.alignment));
        return field_stroke(distance - 0.5F * (outer - inner), inner + outer, edge.pixel);
    }

    auto operator()(const Layer_site at) const -> half4 {
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        const auto layer = at.site;
        const auto distance = [&](const float2 position) {
            const float2 uv = (position - layer.bounds.xy) / layer.extent();
            return (2.0F * float(layer.image.sample(linear, uv).a) - 1.0F) * record.range;
        };
        const float d = distance(layer.position);
        const half4 center = at.center();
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

// --- [COMPOSITION] ---------------------------------------------------------------------

// --- [VIEWS]

INSTANTIATE_EFFECT("warp_starfield_nebula", layer_effect, Starfield<false>);
INSTANTIATE_EFFECT("multi_basis_noise_field", color_effect, Noise_field<false>);
INSTANTIATE_EFFECT("plasma_bands", color_effect, Plasma_bands);
INSTANTIATE_EFFECT("plasma_energy_field", color_effect, Plasma_field);
INSTANTIATE_EFFECT("procedural_lightning_bolt", color_effect, Lightning);
INSTANTIATE_EFFECT("bokeh_particle_field", layer_effect, Bokeh_field);
INSTANTIATE_EFFECT("aa_pattern_grid", color_effect, Pattern_grid);
INSTANTIATE_EFFECT("sdf_shape_composer", layer_effect, Shape_composer);
INSTANTIATE_EFFECT("alpha_outline", layer_effect, Alpha_outline);

// --- [TEXTURES]

constant bool sampled_field [[function_constant(0)]];

template <template <bool> class Effect>
[[kernel]] void image_sampled_effect(const metal::texture2d<half, metal::access::write> output [[texture(0)]],
    const metal::texture2d<half> source [[texture(1)]],
    const metal::texture2d<half> image [[texture(2)]],
    const metal::texture2d<half> mask [[texture(3)]],
    constant shader_effect_frame& frame [[buffer(0)]],
    const device Effect<false>* const record [[buffer(1)]],
    const device half4* const colors [[buffer(2)]],
    const device shader_limit* const limit [[buffer(3)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    const uint2 extent(output.get_width(), output.get_height());
    const bool sampled = is_function_constant_defined(sampled_field) && sampled_field;
    output.write(sampled ? image_applied<Effect<true>>(pixel, extent, source, image, mask, frame, record, colors, limit, 0)
                         : image_applied<Effect<false>>(pixel, extent, source, image, mask, frame, record, colors, limit, 0),
        pixel);
}

INSTANTIATE_KERNEL("image_warp_starfield_nebula", image_sampled_effect, Starfield);
INSTANTIATE_KERNEL("image_multi_basis_noise_field", image_sampled_effect, Noise_field);
INSTANTIATE_KERNEL("image_plasma_bands", image_effect, Plasma_bands);
INSTANTIATE_KERNEL("image_plasma_energy_field", image_effect, Plasma_field);
INSTANTIATE_KERNEL("image_procedural_lightning_bolt", image_effect, Lightning);
INSTANTIATE_KERNEL("image_bokeh_particle_field", image_effect, Bokeh_field);
INSTANTIATE_KERNEL("image_aa_pattern_grid", image_effect, Pattern_grid);
INSTANTIATE_KERNEL("image_sdf_shape_composer", image_effect, Shape_composer);
INSTANTIATE_KERNEL("image_alpha_outline", image_effect, Alpha_outline);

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
    const float4 lit = bolt.paint(base, palette[0], palette[1], Field_sample{distance.x, distance.y}, frame.pixel * record.units_per_point);
    output.write(display_encoded_premultiplied(lit, frame.encoding), pixel);
}

[[kernel]] void alpha_outline_field(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> source [[texture(1)]],
    const metal::texture2d<short, metal::access::read> field [[texture(2)]],
    const metal::texture2d<half> width_image [[texture(3)]],
    constant shader_effect_frame& frame [[buffer(0)]],
    constant shader_alpha_outline& record [[buffer(1)]],
    constant float4& ink [[buffer(2)]],
    constant metal_display_encoding& input [[buffer(3)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    const Alpha_outline outline{record};
    const float4 center = source.read(pixel);
    const auto coverage = [&] {
        const short4 seeds = field.read(pixel);
        const bool inside = metal::all(int2(seeds.xy) == int2(pixel));
        const float2 nearest = float2(inside ? seeds.zw : seeds.xy);
        const float2 delta = float2(pixel) - nearest;
        const float length = metal::fast::length(delta);
        const float distance = (length - 0.5F) * frame.pixel;
        const auto marked = [&] {
            const float2 at = nearest + 0.5F + 0.5F * delta / length;
            const float4 bounds(0.0F, 0.0F, float2(texture_extent(source)) * frame.pixel);
            const Coverage_place edge{bounds, at * frame.pixel, frame.pixel, input, width_image};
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
