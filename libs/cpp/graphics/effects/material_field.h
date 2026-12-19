#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/material.h"
#include "graphics/effects/surface.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/noise.h"

// --- [TYPES] ---------------------------------------------------------------------------

enum class Bond : uint { running, flemish, herringbone, patterned };

enum class Machining : uint { linear, circular, crossed };

// --- [MODELS] --------------------------------------------------------------------------

struct Surface_material {
    float4 color;
    float4 features;
    float height;
    float2 orientation;
    float roughness;
    float metalness;
    float sheen;
    float anisotropy_weight;
};

struct Material_field {
    shader_surface_finish finish;
    const device uchar* payload;

    template <typename T>
    auto items() const -> const device T* {
        return reinterpret_cast<const device T*>(payload);
    }

    auto drawn(const float2 cell, const uint stream) const -> float4 { return white(cell, branch(finish.seed, stream)); }

    auto built(const float4 color,
        const float height,
        const float roughness,
        const float4 features = float4(0.0F),
        const float2 orientation = float2(1.0F, 0.0F),
        const float anisotropy_weight = 1.0F,
        const float conductor_coverage = 0.0F) const -> Surface_material {
        return {color, features, height, orientation, metal::saturate(roughness), metal::mix(finish.metalness, 1.0F, conductor_coverage), finish.sheen, anisotropy_weight};
    }
};

template <typename Pattern>
static inline auto material_payload(const device Pattern& pattern) -> const device uchar* {
    return step_after<Pattern>(reinterpret_cast<const device uchar*>(&pattern));
}

// --- [PATTERNS] --------------------------------------------------------------------------

static inline auto cell_index(const float cell, const uint period) -> uint { return uint(wrapped_index(metal_wrap_mode_code_periodic, int(cell), int(period))); }

static inline auto axial_moment(const float2 direction) -> float2 { return float2(direction.x * direction.x - direction.y * direction.y, 2.0F * direction.x * direction.y); }

static inline auto planar_width(const Surface_location at, const float2 scale = float2(1.0F)) -> float {
    return Surface_location{at.point, float3(at.dx.xy * scale, 0.0F), float3(at.dy.xy * scale, 0.0F)}.footprint();
}

static inline auto harmonic(const Surface_location at, const float phase, const float3 frequency) -> float2 {
    const float2 span = metal::min(metal::abs(at.differential(frequency)), 0.5F);
    const float2 window = (1.0F - metal::smoothstep(float2(0.25F), float2(0.5F), span)) * safe_div(metal::sinpi(span), M_PI_F * span, float2(1.0F));
    const float response = window.x * window.y;
    return float2(response * metal::cospi(2.0F * phase), response);
}

struct Paper {
    shader_paper record;

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const device shader_paper_fold* const folds = field.items<shader_paper_fold>();
        const auto crease = [&](const uint index, const float accumulated) {
            const shader_paper_fold profile = folds[index];
            const float2 normal = bearing(profile.angle);
            const float distance = metal::abs(metal::dot(at.point.xy - profile.center, normal));
            const float width = metal::length(at.differential(float3(normal, 0.0F)));
            return accumulated + profile.relief * metal::fast::exp(-distance / metal::max(record.scale * 5.0F, width));
        };
        const float folded = fold(0U, record.folds, 1U, 0.0F, crease);
        const auto textured = [&](const float2 frequency, const uint seed, const float strength) {
            const float2 scale = frequency / record.scale;
            const float resolved = metal::saturate(1.0F - planar_width(at, scale));
            return resolved > 0.0F ? strength * resolved * gradient_noise(at.point.xy * scale, seed) : 0.0F;
        };
        const float fibers = textured(float2(0.35F, 4.5F), field.finish.seed, record.fiber);
        const float tooth = textured(float2(2.3F), branch(field.finish.seed, 1U), record.tooth);
        const float laid = harmonic(at, at.point.y / record.laid, float3(0.0F, 1.0F / record.laid, 0.0F)).x;
        const float grain = fibers + tooth + 0.2F * record.fiber * laid;
        return field.built(
            record.tint * float4(float3(1.0F + 0.06F * grain - 0.08F * folded), 1.0F), (grain + folded) * (0.13F * record.scale), field.finish.roughness, float4(fibers, tooth, laid, folded));
    }
};

struct Timber {
    shader_timber record;

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const float2 board = at.point.xy / record.board;
        const float2 base = metal::floor(board);
        const float2 tile = board - base;
        const float4 draw = field.drawn(base, 1U);
        const auto turn = rotation(record.cut_angle);
        const float3 cut = float3(turn * (tile * record.board), at.point.z) + float3(draw.xy * 0.18F, 0.014F + 0.19F * draw.z);
        const float3 trunk = cut.xzy / record.ring_spacing;
        const float warp = fbm(trunk * float3(0.08F, 0.37F, 0.37F), {2.0F, 0.55F, 2.2F}, field.finish.seed);
        const float2 radial = trunk.yz + float2(warp, 0.55F * warp) * record.fiber_distortion;
        const float2 normal = safe_normalize(radial);
        const float3 frequency(metal::transpose(turn) * float2(0.04F, normal.y), normal.x);
        const float growth = 0.5F - 0.5F * harmonic(at, metal::fast::length(radial) + 0.04F * trunk.x, frequency / record.ring_spacing).x;
        const float latewood = metal::smoothstep(1.0F - record.latewood_fraction, 1.0F, growth);
        const float rays = record.ray_visibility * metal::fast::powr(metal::abs(gradient_noise(trunk * float3(0.6F, 9.0F, 1.5F), branch(field.finish.seed, 1U))), 3.0F);
        const float pores = record.pore_depth * metal::smoothstep(0.31F, 0.58F, gradient_noise(trunk * float3(0.4F, 2.0F, 7.0F), branch(field.finish.seed, 2U)));
        const float2 inner = (0.5F - metal::abs(tile - 0.5F)) * record.board;
        const float joint = metal::smoothstep(0.0F, metal::max(at.footprint(), 1e-6F), metal::min(inner.x, inner.y) - record.joint);
        const float contrast = metal::saturate(latewood * record.contrast + 0.34F * rays + 0.5F * pores + 0.16F * (draw.w - 0.5F));
        const float4 surface = metal::mix(metal::mix(record.earlywood, record.latewood, contrast), record.patina, metal::saturate(record.age * (0.3F + rays)));
        return field.built(metal::mix(record.patina, surface, joint),
            record.joint * joint - record.ring_spacing * 0.19F * (pores + latewood),
            field.finish.roughness + 0.23F * latewood,
            float4(latewood, rays, pores, 1.0F - joint),
            axial_moment(float2(turn[0].x, turn[1].x)));
    }
};

struct Stone {
    shader_stone record;

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        constexpr metal_fractal_code ridged = metal_fractal_code_ridged_multifractal;
        const uint seed = field.finish.seed;
        const float2 panel = at.point.xy / record.slab;
        const float2 id = metal::floor(panel);
        const float2 local = panel - id;
        const bool matched = record.bookmatched != 0U;
        const float mirrored = matched ? 1.0F - metal::abs(2.0F * metal::fract(panel.x * 0.5F) - 1.0F) : local.x;
        const float4 variation = field.drawn(float2(matched ? metal::floor(id.x * 0.5F) : id.x, id.y), 1U);
        const float3 stone = float3(float2(mirrored, local.y) * record.slab, at.point.z) / record.vein_scale + 13.0F * variation.xyz;
        const float cloud = fbm(stone * 0.53F, {2.0F, 0.51F, 2.02F}, branch(seed, 1U));
        const float bend = fbm(stone + float3(2.6F * cloud, 0.0F, 0.0F), {2.0F, 0.48F, 2.11F}, branch(seed, 2U));
        const float3 distorted = stone + float3(1.6F * bend, 2.1F * cloud, 0.7F * bend);
        const float wide = fractal(distorted, {1.0F, 0.38F, 2.3F}, {ridged, 1.0F, 0.6F}, branch(seed, 3U));
        const float fine = fractal(distorted * 3.13F, {1.0F, 0.4F, 2.1F}, {ridged, 1.0F, 0.7F}, branch(seed, 4U));
        const float resolved = metal::saturate(1.0F - 6.0F * at.footprint() / record.vein_scale);
        const float line = metal::fast::powr(metal::saturate(0.75F * wide + 0.25F * fine), record.sharpness) * resolved;
        const float4 marl = metal::mix(record.ground, record.cloud, metal::saturate(0.5F + 0.8F * cloud));
        return field.built(
            metal::mix(marl, record.vein, line), record.vein_scale * 0.003F * (cloud - line), field.finish.roughness + 0.12F * line, float4(line, cloud, wide * resolved, fine * resolved));
    }
};

static inline auto disc_integral(const float2 delta, const float radius, const float aperture) -> float2 {
    const float distance = metal::length(delta);
    const float edge = distance - radius;
    const auto intersected = [&] {
        const auto segment = [](const float cosine, const float sine) {
            const float angle = metal::precise::atan2(sine, cosine);
            const float square = angle * angle;
            return angle < 0.25F ? angle * square * (2.0F / 3.0F - square * (2.0F / 15.0F - square * (4.0F / 315.0F))) : angle - cosine * sine;
        };
        const float ratio = radius / aperture;
        const float cut = metal::clamp(0.5F * (edge / aperture * (1.0F + radius / distance) + aperture / distance), -1.0F, 1.0F);
        const float chord = metal::sqrt((1.0F - cut) * (1.0F + cut));
        const float aperture_segment = segment(cut, chord);
        const float disc_segment = ratio * (ratio * segment((distance - cut * aperture) / radius, chord / ratio));
        return float2(metal::saturate((disc_segment + aperture_segment) * M_1_PI_F), aperture_segment * M_1_PI_F);
    };
    const auto enclosed = [&] {
        const float ratio = radius / aperture;
        return float2(ratio * ratio, 0.0F);
    };
    return edge >= aperture || radius <= 0.0F ? float2(0.0F) : edge <= -aperture ? float2(1.0F) : distance + radius <= aperture ? enclosed() : intersected();
}

static inline auto uniform_mean_square(const float2 range) -> float { return (metal::dot(range, range) + range.x * range.y) / 3.0F; }

template <typename Value, typename Sample, uint... Tap>
static inline auto disc_population(const float2 point, const float aperture, const Value average, const Sample sample, metal::integer_sequence<uint, Tap...>) -> Value {
    const float resolved = 1.0F - metal::smoothstep(0.5F, 1.0F, aperture);
    const auto gathered = [&] {
        const float2 cell = metal::floor(point);
        const float2 local = point - cell;
        const auto tap = [&](const uint index) {
            const float2 offset = float2(index % 3U, index / 3U) - 1.0F;
            const float2 position = local - offset;
            const float2 outside = metal::max(metal::max(-position, position - 1.0F), 0.0F);
            return metal::length_squared(outside) <= aperture * aperture ? sample(cell + offset, position) : Value{};
        };
        return (... + tap(Tap));
    };
    return resolved > 0.0F ? gathered() * resolved + average * (1.0F - resolved) : average;
}

template <typename Value, typename Sample>
static inline auto disc_population(const float2 point, const float aperture, const Value average, const Sample sample) -> Value {
    return disc_population(point, aperture, average, sample, metal::make_integer_sequence<uint, 9>{});
}

struct Concrete {
    shader_concrete record;

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const float2 local = metal::fract(at.point.xy / record.panel);
        const float2 border = metal::min(local, 1.0F - local) * record.panel;
        const float2 radii(0.06F, 0.19F);
        const float width = planar_width(at);
        const float aperture = (width / record.pore_pitch) * metal::sqrt(M_1_PI_F);
        const auto pore = [&](const float2 id, const float2 point) {
            const float4 draw = field.drawn(id, 7U);
            const float2 center = metal::mix(float2(0.22F), float2(0.78F), draw.xy);
            return draw.w < record.pore_density ? disc_integral(point - center, metal::mix(radii.x, radii.y, draw.z), aperture).x : 0.0F;
        };
        const float mean_porosity = record.pore_density * (M_PI_F * uniform_mean_square(radii));
        const float porosity = mean_porosity > 0.0F ? disc_population(at.point.xy / record.pore_pitch, aperture, mean_porosity, pore) : 0.0F;
        const float band = metal::max(width, 1e-6F);
        const float2 holes = metal::max(record.ties, 1.0F);
        const float2 hole_at = (metal::fract(local * holes) - 0.5F) * record.panel / holes;
        const float tie = record.tie_radius > 0.0F && metal::all(record.ties > 0.0F) ? field_coverage(metal::fast::length(hole_at) - record.tie_radius, band) : 0.0F;
        const float board = at.point.y / record.board_width;
        const float boardline = field_coverage((metal::abs(metal::fract(board + 0.5F) - 0.5F) - 0.03F) * record.board_width, band) * record.board_relief;
        const float joint = field_coverage(metal::min(border.x, border.y) - record.joint_width, band);
        const float2 flow = bearing(record.stain_angle);
        const float2 streak = float2(metal::dot(at.point.xy, flow), metal::dot(at.point.xy, float2(-flow.y, flow.x))) / record.board_width;
        const float stain = metal::saturate(0.5F + 1.25F * fbm(streak * float2(0.12F, 2.2F), {2.0F, 0.57F, 2.11F}, branch(field.finish.seed, 8U)));
        const float aggregate_pitch = record.pore_pitch * 0.45F;
        const float aggregate_resolution = 1.0F - metal::smoothstep(0.5F, 1.0F, width / aggregate_pitch);
        const float aggregate = aggregate_resolution > 0.0F ? 0.06F * aggregate_resolution * gradient_noise(at.point.xy / aggregate_pitch, branch(field.finish.seed, 9U)) : 0.0F;
        const float mark = metal::max3(0.62F * tie, 0.52F * joint, 0.35F * porosity + 0.18F * boardline);
        const float4 base_tone = metal::mix(record.base, record.stain, stain * record.stain_strength) * float4(float3(1.0F + aggregate), 1.0F);
        const float4 color = metal::mix(base_tone, record.recess, mark);
        const float height = -0.35F * record.tie_radius * tie - record.joint_width * (0.7F * joint + 0.22F * boardline) - record.pore_pitch * (0.09F * porosity - 0.04F * aggregate);
        return field.built(color, height, field.finish.roughness, float4(stain, porosity, tie, joint), axial_moment(flow));
    }
};

struct Brick {
    float2 local;
    float2 half_size;
    float2 id;
};

static inline auto brick_run(const shader_masonry record, const float2 point, const float row, const float shift, const float width) -> Brick {
    const float2 unit = record.module * float2(width, 1.0F);
    const float2 running = point / unit + float2(shift, 0.0F);
    return {(metal::fract(running) - 0.5F) * unit, 0.5F * unit, float2(metal::floor(running.x), row)};
}

static inline auto brick_flemish(const shader_masonry record, const float2 point, const float row) -> Brick {
    const float2 unit = record.module;
    const float run = (point.x / unit.x + metal::fract(row * record.stagger)) / 1.5F;
    const float along = metal::fract(run) * 1.5F;
    const bool stretcher = along <= 1.0F;
    const float2 half_size = 0.5F * float2(stretcher ? unit.x : unit.x * 0.5F, unit.y);
    return {float2(stretcher ? along : along - 1.0F, metal::fract(point.y / unit.y)) * unit - half_size, half_size, float2(2.0F * metal::floor(run) + float(!stretcher), row)};
}

static inline auto brick_herringbone(const shader_masonry record, const float2 point) -> Brick {
    const float2 unit = record.module;
    const float cells = metal::max(2.0F, metal::round(unit.x / unit.y));
    const float2 grid = point / unit.y;
    const float2 cell = metal::floor(grid);
    const float2 frac_grid = grid - cell;
    const float parity = float(cell_index(cell.x + cell.y, 2U * uint(cells)));
    const bool horizontal = parity < cells;
    const float2 near = horizontal ? float2(parity + frac_grid.x, frac_grid.y) : float2(frac_grid.x, parity - cells + frac_grid.y);
    const float2 half_size = 0.5F * unit.y * (horizontal ? float2(cells, 1.0F) : float2(1.0F, cells));
    return {near * unit.y - half_size, half_size, cell - (horizontal ? float2(parity, 0.0F) : float2(0.0F, parity - cells))};
}

template <Bond Layout>
struct Masonry {
    shader_masonry record;

    auto brick(const Material_field field, const float2 point) const -> Brick {
        const float row = metal::floor(point.y / record.module.y);
        const auto patterned = [&] {
            const shader_masonry_course course = field.items<shader_masonry_course>()[cell_index(row, record.courses)];
            return brick_run(record, point, row, course.offset, course.brick_width);
        };
        switch (Layout) {
        case Bond::running:
            return brick_run(record, point, row, metal::fract(row * record.stagger), 1.0F);
        case Bond::flemish:
            return brick_flemish(record, point, row);
        case Bond::herringbone:
            return brick_herringbone(record, point);
        case Bond::patterned:
            return patterned();
        }
    }

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const Brick tile = brick(field, at.point.xy - record.origin);
        const float width = planar_width(at);
        const float footprint = 0.5F * width / metal::min(tile.half_size.x, tile.half_size.y);
        const float resolved = 1.0F - metal::smoothstep(0.21F, 0.75F, footprint);
        const auto extent = [&](const float2 half_size) { return metal::max(half_size - record.mortar_width, 0.0F); };
        const auto wear = [&](const float draw, const float noise) { return record.mortar_width * (0.4F + 0.45F * draw + 0.25F * noise); };
        const float mean_wear = wear(0.5F, 0.0F);
        const auto radius = [](const float2 inset, const float edge) { return metal::clamp(edge, 0.0F, metal::min(inset.x, inset.y)); };
        const auto detailed = [&] {
            const float4 draw = field.drawn(tile.id, 1U);
            const float2 inset = extent(tile.half_size);
            const float edge = wear(draw.x, gradient_noise(tile.local / (record.mortar_width * 3.0F), field.finish.seed));
            const float coverage = metal::all(inset > 0.0F) ? field_coverage(rounded_box(tile.local, inset, radius(inset, edge)), width) : 0.0F;
            return float3(coverage, edge, draw.y);
        };
        const auto averaged = [&]() -> float3 {
            const auto fraction = [&](const float2 half_size) {
                const float2 inset = extent(half_size);
                const float rounded = radius(inset, mean_wear);
                return (4.0F * inset.x * inset.y - (4.0F - M_PI_F) * rounded * rounded) / (4.0F * half_size.x * half_size.y);
            };
            const auto course = [&](const uint index, const float total) { return total + fraction(0.5F * record.module * float2(field.items<shader_masonry_course>()[index].brick_width, 1.0F)); };
            const float2 module = 0.5F * record.module;
            const auto coverage = [&]() {
                switch (Layout) {
                case Bond::patterned:
                    return fold(0U, record.courses, 1U, 0.0F, course) / float(record.courses);
                case Bond::flemish:
                    return (2.0F * fraction(module) + fraction(module * float2(0.5F, 1.0F))) / 3.0F;
                case Bond::running:
                case Bond::herringbone:
                    return fraction(tile.half_size);
                }
            };
            return float3(coverage(), mean_wear, 0.5F);
        };
        const float3 fine = resolved > 0.0F ? detailed() : float3(0.0F);
        const float3 coarse = resolved < 1.0F ? averaged() : float3(0.0F);
        const float3 features = metal::mix(coarse, fine, resolved);
        const float4 average = metal::mix(record.mortar, 0.5F * (record.light + record.dark), coarse.x);
        const float4 glaze = metal::mix(record.mortar, metal::mix(record.light, record.dark, fine.z), fine.x);
        return field.built(metal::mix(average, glaze, resolved), record.depth * features.x, field.finish.roughness, float4(features, resolved));
    }
};

struct Fabric {
    shader_fabric record;

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const float2 p = at.point.xy * record.threads;
        const float2 local = metal::fract(p) - 0.5F;
        const float2 cell = metal::floor(p);
        const uint index = cell_index(cell.y, record.rows) * record.columns + cell_index(cell.x, record.columns);
        const bool over = ((record.warp_on_top[index / 32U] >> (index % 32U)) & 1U) != 0U;
        const float2 cylinders = metal::fast::sqrt(metal::max(0.0F, 1.0F - 4.0F * local * local));
        const float resolved = 1.0F - metal::smoothstep(0.26F, 0.65F, planar_width(at, record.threads));
        const float slub = gradient_noise(p * float2(0.42F, 5.2F), field.finish.seed);
        const float2 twist = bearing(record.twist * metal::fast::sinpi((over ? p.y : p.x) * 1.55F));
        const float height = record.thread_height * metal::mix(M_PI_F / 4.0F, (over ? cylinders.x : cylinders.y) * (1.0F + 0.09F * slub), resolved);
        const float4 average = metal::mix(record.weft, record.warp, record.warp_share);
        const float2 orientation = metal::mix(float2(1.0F - 2.0F * record.warp_share, 0.0F), axial_moment(over ? twist.yx : twist), resolved);
        return field.built(metal::mix(average, over ? record.warp : record.weft, resolved),
            height,
            field.finish.roughness + (1.0F - resolved) * 0.24F,
            float4(metal::mix(record.warp_share, float(over), resolved), metal::mix(float2(M_PI_F / 4.0F), cylinders, resolved), slub * resolved),
            orientation);
    }
};

struct Liquid_metal {
    shader_liquid_metal record;

    auto operator()(const Material_field field, const Surface_location at, const float4 source) const -> Surface_material {
        const bool masked = record.masked != 0U;
        const uint seed = field.finish.seed;
        const float shape = masked ? -record.radius : rounded_box(at.point.xy - record.center, record.half_extent, metal::min(record.radius, metal::min(record.half_extent.x, record.half_extent.y)));
        const float phase = field.finish.time * record.speed;
        const float2 p = at.point.xy / record.flow_scale;
        const float2 warp(gradient_noise(float3(p * 1.1F, 0.11F * phase), seed), gradient_noise(float3(p * 1.1F + 4.7F, -0.09F * phase), branch(seed, 1U)));
        const float ripple = fbm(float3(p * 1.85F + 0.65F * warp + float2(phase * 0.35F, 0.2F * phase), 0.17F * phase), {2.0F, 0.52F, 2.1F}, branch(seed, 2U));
        const float span = metal::max(metal::min(record.half_extent.x, record.half_extent.y), record.radius);
        const float cushion = metal::saturate(-shape / metal::max(span, 1e-4F));
        const float dome = metal::fast::sqrt(metal::saturate(1.0F - (1.0F - cushion) * (1.0F - cushion)));
        const float coverage = masked ? 1.0F : field_coverage(shape, planar_width(at));
        const float height = record.displacement * (1.8F * dome + (0.35F + 0.65F * dome) * (2.6F * ripple + 0.75F * warp.x));
        return field.built(record.tint * float4(1.0F, 1.0F, 1.0F, coverage),
            masked ? height * metal::smoothstep(0.02F, 0.92F, source.a) : height,
            field.finish.roughness + (1.0F - dome) * 0.14F,
            float4(coverage, dome, ripple, warp.x));
    }
};

struct Flake_integral {
    float coverage;
    float tint;
    float relief;
    float slope_variance;
    float2 orientation;

    auto operator+(const Flake_integral other) const -> Flake_integral {
        return {coverage + other.coverage, tint + other.tint, relief + other.relief, slope_variance + other.slope_variance, orientation + other.orientation};
    }

    auto operator*(const float weight) const -> Flake_integral { return {coverage * weight, tint * weight, relief * weight, slope_variance * weight, orientation * weight}; }
};

struct Metal_flake {
    shader_metal_flake record;

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const float2 size_range(0.65F, 1.2F);
        const float2 tilt_range = float2(0.45F, 1.0F) * 0.42F;
        const float2 tint_range(0.42F, 1.0F);
        const float2 radii = metal::min(0.5F / size_range, record.flake_radius) * size_range;
        const float aperture = planar_width(at) * metal::sqrt(M_1_PI_F) / record.pitch;
        const float expected_coverage = record.density * (M_PI_F * uniform_mean_square(radii));
        const Flake_integral average = {expected_coverage, expected_coverage * 0.5F * (tint_range.x + tint_range.y), 0.0F, 0.5F * expected_coverage * uniform_mean_square(tilt_range), float2(0.0F)};
        const auto flake = [&](const float2 id, const float2 point) -> Flake_integral {
            const float4 geometry = field.drawn(id, 11U);
            const float radius = metal::mix(radii.x, radii.y, geometry.z);
            const float2 delta = point - (0.5F + (geometry.xy - 0.5F) * metal::min(0.64F, 1.0F - 2.0F * radius));
            const float2 integral = geometry.w < record.density ? disc_integral(delta, radius, aperture) : float2(0.0F);
            const auto shaded = [&] {
                const float4 facet = field.drawn(id, 12U);
                const float angle = math_tau * facet.x;
                const float2 facet_direction = bearing(angle);
                const float tilt = metal::mix(tilt_range.x, tilt_range.y, facet.y);
                const float tint = metal::mix(tint_range.x, tint_range.y, facet.z);
                const float resolved = radius / metal::max(radius, aperture);
                const float variance = 0.5F * tilt * tilt * (1.0F - resolved * resolved);
                return Flake_integral{integral.x, integral.x * tint, integral.y * tilt * metal::dot(delta, facet_direction), integral.x * variance, integral.x * axial_moment(facet_direction)};
            };
            return integral.x > 0.0F ? shaded() : Flake_integral{};
        };
        const Flake_integral sample = expected_coverage > 0.0F ? disc_population(at.point.xy / record.pitch, aperture, average, flake) : Flake_integral{};
        const float coverage = metal::saturate(sample.coverage);
        const float4 color = metal::mix(record.binder, record.dark, coverage) + sample.tint * (record.light - record.dark);
        const float2 roughnesses(field.finish.roughness, record.flake_roughness);
        const float2 alpha = roughnesses * roughnesses;
        const float roughness = metal::fast::sqrt(metal::fast::sqrt(metal::mix(alpha.x * alpha.x, alpha.y * alpha.y, coverage) + sample.slope_variance));
        const float relief = record.pitch * sample.relief;
        const float4 features(coverage, relief, safe_div(sample.tint, sample.coverage), sample.slope_variance);
        return field.built(color, 0.12F * record.pitch * coverage + relief, roughness, features, sample.orientation, 1.0F, coverage);
    }
};

struct Ceramic {
    shader_ceramic record;

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const float2 tile = at.point.xy / record.tile;
        const float2 local = (metal::fract(tile) - 0.5F) * record.tile;
        const float2 extent = 0.5F * record.tile - record.joint;
        const float radius = metal::max(0.0F, metal::min(record.joint, metal::min(extent.x, extent.y)));
        const float border = rounded_box(local, extent, radius);
        const float band = metal::max(at.footprint(), 1e-6F);
        const float tile_mask = field_coverage(border, band);
        const float pool = metal::fast::exp(metal::min(0.0F, border) / record.depth) * tile_mask;
        const auto crackled = [&] {
            const uint tile_seed = hashed(lattice_split(tile).cell, field.finish.seed).x;
            const float2 point = local / record.crackle_scale;
            const float wide = edge_distance(point, 0.89F, tile_seed).value;
            const float fine = edge_distance(point * 2.31F, 0.75F, branch(tile_seed, 2U)).value;
            return metal::max(field_stroke(wide * record.crackle_scale, record.crackle_width, band), 0.43F * field_stroke(fine * record.crackle_scale / 2.31F, record.crackle_width, band));
        };
        const float marks = tile_mask > 0.0F ? crackled() : 0.0F;
        const float3 pigment = record.glaze.rgb * metal::fast::exp(-metal::max(record.absorption.rgb, 0.0F) * pool * record.pooling);
        const float4 color = float4(pigment * (1.0F - record.crackle * marks), record.glaze.a);
        return field.built(metal::mix(record.mortar, color, tile_mask),
            record.depth * (tile_mask - 0.45F * pool) - tile_mask * marks * record.crackle_width,
            field.finish.roughness,
            float4(tile_mask, pool, marks * tile_mask, border));
    }
};

struct Terrazzo {
    shader_terrazzo record;

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const device float4* const palette = field.items<float4>();
        const auto stones = [&](const float chip, const uint stream) -> float4 {
            const float2 p = at.point.xy / chip;
            const Noise_sample cell = edge_distance(p, 0.83F, branch(field.finish.seed, stream));
            const float4 draw = field.drawn(cell.site.xy, stream + 3U);
            const float circle = 0.78F - metal::fast::length(cell.site.xy - p);
            const float edge = smooth_minimum(cell.value, circle, 0.11F);
            const float mask = draw.y < record.density ? field_coverage((0.055F + 0.14F * draw.x - edge) * chip, metal::max(at.footprint(), 1e-6F)) : 0.0F;
            const float4 color = palette[metal::min(uint(draw.z * float(record.chips)), record.chips - 1U)];
            return float4(color.rgb * (0.86F + 0.23F * draw.w) * mask, mask);
        };
        const float4 large = stones(record.largest_chip, 3U);
        const auto behind = [&] {
            const float4 middle = stones(metal::fast::sqrt(record.smallest_chip * record.largest_chip), 2U);
            const float4 fine = middle.a < 1.0F ? stones(record.smallest_chip, 1U) : float4(0.0F);
            return middle + fine * (1.0F - middle.a);
        };
        const float4 chips = large.a < 1.0F ? large + behind() * (1.0F - large.a) : large;
        return field.built(float4(chips.rgb + record.binder.rgb * (1.0F - chips.a), record.binder.a),
            record.chip_relief * chips.a,
            field.finish.roughness,
            float4(chips.a, large.a, chips.a - large.a, 1.0F - chips.a));
    }
};

template <Machining Direction>
struct Machined {
    shader_machined record;

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const float2 point = at.point.xy - record.center;
        const float radius = metal::fast::length(point);
        constexpr bool circular = Direction == Machining::circular;
        const float fade = circular ? metal::smoothstep(0.0F, record.groove_spacing * 2.0F + planar_width(at), radius) : 1.0F;
        const float2 radial = circular ? safe_normalize(point) : bearing(record.angle).yx;
        const float2 along(radial.y, -radial.x);
        const float2 p = float2(circular ? 0.0F : metal::dot(point, along), circular ? radius : metal::dot(point, radial)) / record.groove_spacing;
        const auto wave = [&](const float phase, const float2 direction) { return harmonic(at, phase, float3(direction / record.groove_spacing, 0.0F)); };
        const auto crossed = [&] {
            constexpr float ratio = 2.0F * 0.63F;
            const float2 across = wave(ratio * p.y, ratio * radial);
            const float2 lengthwise = wave(2.0F * p.x, 2.0F * along);
            return 0.5F * float2(across.x - lengthwise.x, across.y + lengthwise.y);
        };
        const auto grooved = [&] { return wave(p.y + 0.08F * gradient_noise(p * float2(0.2F, 0.63F), field.finish.seed), radial); };
        const float2 groove = Direction == Machining::crossed ? crossed() : grooved();
        return field.built(record.tint, record.groove_depth * groove.x, field.finish.roughness + 0.26F * (1.0F - groove.y), float4(groove.x, radius, fade, groove.y), axial_moment(along), fade);
    }
};

struct Lit {
    shader_lit record;

    auto operator()(const Material_field field, const Surface_location, const float4 source) const -> Surface_material {
        return field.built(record.sourced != 0U ? float4(source.rgb, 1.0F) : record.base, record.relief * rec709_luma(source.rgb), field.finish.roughness);
    }
};

struct Thin_film {
    shader_thin_film record;

    auto operator()(const Material_field field, const Surface_location, const float4 source) const -> Surface_material {
        const auto film = field.finish.film;
        const float thickness = metal::max(0.0F, film.thickness + record.variation * rec709_luma(source.rgb));
        return field.built(record.sourced != 0U ? float4(source.rgb, 1.0F) : record.base, 0.0F, field.finish.roughness, float4(thickness, film.refractive_index, film.substrate_index, film.strength));
    }
};

#endif
