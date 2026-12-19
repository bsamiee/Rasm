#pragma once

#include "graphics/effects/lighting.h"
#include "graphics/shading/brdf.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/noise.h"
#include "materials/finish_lighting.h"

// --- [TYPES] ---------------------------------------------------------------------------

enum class Bond : uint { running, flemish, herringbone, patterned };

enum class Machining : uint { linear, circular, crossed };

// --- [MODELS] --------------------------------------------------------------------------

struct Material_field {
    shader_surface_finish finish;
    const device uchar* payload;

    auto lights() const -> const device shader_finish_light* { return reinterpret_cast<const device shader_finish_light*>(payload); }

    template <typename T>
    auto items() const -> const device T* {
        return reinterpret_cast<const device T*>(lights() + finish.lights);
    }

    auto drawn(const float2 cell, const uint stream) const -> float4 { return white(cell, branch(finish.seed, stream)); }

    auto built(const float4 color, const float height, const float2 grain, const float roughness, const float anisotropy_weight = 1.0F) const -> Surface_material {
        return {color, height, grain, metal::saturate(roughness), finish.metalness, finish.sheen, anisotropy_weight};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto finish_color(const Surface_material sample, const float3 normal, const float variance, const Material_field field) -> float3 {
    const shader_surface_finish finish = field.finish;
    const float3 across = float3(sample.grain, 0.0F);
    const float3 projected = across - normal * metal::dot(across, normal);
    const float3 fallback = metal::cross(normal, float3(0.0F, 1.0F, 0.0F));
    const float3 tangent = safe_normalize(metal::length_squared(projected) > 1e-6F ? projected : fallback);
    const float3 base = sample.color.rgb;
    const float3 view(0.0F, 0.0F, 1.0F);
    const float roughness = metal::saturate(metal::fast::sqrt(sample.roughness * sample.roughness + finish.roughness_from_slope * variance));
    const auto lobes = shading::make_brdf_lobes(normal,
        tangent,
        view,
        {.base_color = packed_float3(base),
            .roughness = roughness,
            .metalness = sample.metalness,
            .anisotropy = finish.anisotropy * sample.anisotropy_weight,
            .clear_coat = finish.clear_coat,
            .coat_roughness = finish.coat_roughness,
            .sheen = sample.sheen,
            .film_thickness = finish.film.thickness,
            .film_ior = finish.film.refractive_index,
            .substrate_ior = finish.film.substrate_index,
            .film_strength = finish.film.strength},
        finish.dielectric_f0);
    const float fresnel = fresnel_schlick(metal::saturate(metal::dot(view, normal)), finish.dielectric_f0);
    const float3 specular = metal::mix(float3(fresnel), base, sample.metalness);
    const metal::float3x3 colors(finish.sky.rgb * finish.sky.a, finish.horizon.rgb * finish.horizon.a, finish.strip.rgb * finish.strip.a);
    const float3 environment = studio_environment(metal::reflect(-view, normal), float2(roughness, finish.environment), colors);
    const float3 ambient = base * ((1.0F - sample.metalness) * finish.environment) + environment * specular;
    const device shader_finish_light* const lights = field.lights();
    const auto lit = [&](const auto& self, const float3 sum, const uint index) -> float3 {
        return index < finish.lights ? self(self, sum + shading::evaluate_brdf_lobe(lobes, lights[index].direction) * lights[index].color.rgb, index + 1U) : sum;
    };
    return lit(lit, ambient, 0U);
}

template <typename Pattern>
static inline auto pattern_color(const Pattern, const Surface_material surface, const float3 normal, const float variance, const Material_field field, const float4) -> float3 {
    return finish_color(surface, normal, variance, field);
}

// --- [PATTERNS]

struct Paper {
    shader_paper record;

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const device shader_paper_fold* const folds = field.items<shader_paper_fold>();
        const auto creased = [&](const auto& self, const float total, const uint index) -> float {
            const auto profile = [&] {
                const float distance = metal::abs(metal::dot(at.point.xy - folds[index].center, bearing(folds[index].angle)));
                return folds[index].relief * metal::fast::exp(-distance / metal::max(record.scale * 5.0F, at.footprint()));
            };
            return index < record.folds ? self(self, total + profile(), index + 1U) : total;
        };
        const float fold = creased(creased, 0.0F, 0U);
        const float2 material = at.point.xy / record.scale;
        const float fibers = gradient_noise(material * float2(0.35F, 4.5F), field.finish.seed) * record.fiber;
        const float tooth = gradient_noise(material * 2.3F, branch(field.finish.seed, 1U)) * record.tooth;
        const float laid = metal::fast::cospi(2.0F * at.point.y / record.laid) * metal::saturate(1.0F - 2.0F * at.footprint() / record.laid);
        const float grain = (fibers + tooth) * metal::saturate(1.0F - at.footprint() * 4.5F / record.scale) + 0.2F * record.fiber * laid;
        return field.built(record.tint * float4(float3(1.0F + 0.06F * grain - 0.08F * fold), 1.0F), (grain + fold) * (0.13F * record.scale), float2(1.0F, 0.0F), field.finish.roughness);
    }
};

struct Timber {
    shader_timber record;

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const float2 board = at.point.xy / record.board;
        const float2 base = metal::floor(board);
        const float2 tile = board - base;
        const float4 draw = field.drawn(base, 1U);
        const float3 cut = float3(rotation(record.cut_angle) * (tile * record.board), at.point.z) + float3(draw.xy * 0.18F, 0.014F + 0.19F * draw.z);
        const float3 trunk = cut.xzy / record.ring_spacing;
        const float warp = fbm(trunk * float3(0.08F, 0.37F, 0.37F), {2.0F, 0.55F, 2.2F}, field.finish.seed);
        const float ring = metal::fast::length(trunk.yz + float2(warp, 0.55F * warp) * record.fiber_distortion) + 0.04F * trunk.x;
        const float resolution = metal::saturate(1.0F - 2.0F * at.footprint() / record.ring_spacing);
        const float growth = metal::mix(0.5F, 0.5F - 0.5F * metal::fast::cospi(2.0F * ring), resolution);
        const float latewood = metal::smoothstep(1.0F - record.latewood_fraction, 1.0F, growth);
        const float rays = record.ray_visibility * metal::fast::powr(metal::abs(gradient_noise(trunk * float3(0.6F, 9.0F, 1.5F), branch(field.finish.seed, 1U))), 3.0F);
        const float pores = record.pore_depth * metal::smoothstep(0.31F, 0.58F, gradient_noise(trunk * float3(0.4F, 2.0F, 7.0F), branch(field.finish.seed, 2U)));
        const float2 inner = (0.5F - metal::abs(tile - 0.5F)) * record.board;
        const float joint = metal::smoothstep(0.0F, metal::max(at.footprint(), 1e-6F), metal::min(inner.x, inner.y) - record.joint);
        const float contrast = metal::saturate(latewood * record.contrast + 0.34F * rays + 0.5F * pores + 0.16F * (draw.w - 0.5F));
        const float4 surface = metal::mix(metal::mix(record.earlywood, record.latewood, contrast), record.patina, metal::saturate(record.age * (0.3F + rays)));
        return field.built(
            metal::mix(record.patina, surface, joint), record.joint * joint - record.ring_spacing * 0.19F * (pores + latewood), bearing(record.cut_angle), field.finish.roughness + 0.23F * latewood);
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
        return field.built(metal::mix(marl, record.vein, line), record.vein_scale * 0.003F * (cloud - line), float2(1.0F, 0.0F), field.finish.roughness + 0.12F * line);
    }
};

struct Concrete {
    shader_concrete record;

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const float2 local = metal::fract(at.point.xy / record.panel);
        const float2 border = metal::min(local, 1.0F - local) * record.panel;
        const float2 pore = at.point.xy / record.pore_pitch;
        const float2 pore_cell = metal::floor(pore);
        const float4 draw = field.drawn(pore_cell, 7U);
        const float2 offset = pore - pore_cell - metal::mix(float2(0.22F), float2(0.78F), draw.xy);
        const float pore_radius = 0.06F + 0.13F * draw.z;
        const float band = metal::max(at.footprint(), 1e-6F);
        const float porosity = draw.w <= record.pore_density ? field_coverage((metal::fast::length(offset) - pore_radius) * record.pore_pitch, band) : 0.0F;
        const float2 holes = metal::max(record.ties, 1.0F);
        const float2 hole_at = (metal::fract(local * holes) - 0.5F) * record.panel / holes;
        const float tie = record.tie_radius > 0.0F && metal::all(record.ties > 0.0F) ? field_coverage(metal::fast::length(hole_at) - record.tie_radius, band) : 0.0F;
        const float board = at.point.y / record.board_width;
        const float boardline = field_coverage((metal::abs(metal::fract(board + 0.5F) - 0.5F) - 0.03F) * record.board_width, band) * record.board_relief;
        const float joint = field_coverage(metal::min(border.x, border.y) - record.joint_width, band);
        const float2 flow = bearing(record.stain_angle);
        const float2 streak = float2(metal::dot(at.point.xy, flow), metal::dot(at.point.xy, float2(-flow.y, flow.x))) / record.board_width;
        const float stain = metal::saturate(0.5F + 1.25F * fbm(streak * float2(0.12F, 2.2F), {2.0F, 0.57F, 2.11F}, branch(field.finish.seed, 8U)));
        const float aggregate = gradient_noise(at.point.xy / metal::max(record.pore_pitch * 0.45F, band), branch(field.finish.seed, 9U)) * 0.06F;
        const float mark = metal::max3(0.62F * tie, 0.52F * joint, 0.35F * porosity + 0.18F * boardline);
        const float4 base_tone = metal::mix(record.base, record.stain, stain * record.stain_strength) * float4(float3(1.0F + aggregate), 1.0F);
        const float4 color = metal::mix(base_tone, record.recess, mark);
        const float height = -0.35F * record.tie_radius * tie - record.joint_width * (0.7F * joint + 0.22F * boardline) - record.pore_pitch * (0.09F * porosity - 0.04F * aggregate);
        return field.built(color, height, flow, field.finish.roughness);
    }
};

struct Brick {
    float2 local;
    float2 half_size;
    float2 id;
    float2 unit;
};

static inline auto brick_run(const shader_masonry record, const float2 point, const float row, const float shift, const float width) -> Brick {
    const float2 unit = record.module * float2(width, 1.0F);
    const float2 running = point / unit + float2(shift, 0.0F);
    return {(metal::fract(running) - 0.5F) * unit, 0.5F * unit, float2(metal::floor(running.x), row), unit};
}

static inline auto brick_flemish(const shader_masonry record, const float2 point, const float row) -> Brick {
    const float2 unit = record.module;
    const float run = (point.x / unit.x + metal::fract(row * record.stagger)) / 1.5F;
    const float along = metal::fract(run) * 1.5F;
    const bool stretcher = along <= 1.0F;
    const float2 half_size = 0.5F * float2(stretcher ? unit.x : unit.x * 0.5F, unit.y);
    return {float2(stretcher ? along : along - 1.0F, metal::fract(point.y / unit.y)) * unit - half_size, half_size, float2(2.0F * metal::floor(run) + float(!stretcher), row), unit};
}

static inline auto brick_herringbone(const shader_masonry record, const float2 point) -> Brick {
    const float2 unit = record.module;
    const float cells = metal::max(2.0F, metal::round(unit.x / unit.y));
    const float2 grid = point / unit.y;
    const float2 cell = metal::floor(grid);
    const float2 frac_grid = grid - cell;
    const float parity = 2.0F * cells * metal::fract((cell.x + cell.y) / (2.0F * cells));
    const bool horizontal = parity < cells;
    const float2 near = horizontal ? float2(parity + frac_grid.x, frac_grid.y) : float2(frac_grid.x, parity - cells + frac_grid.y);
    const float2 half_size = 0.5F * unit.y * (horizontal ? float2(cells, 1.0F) : float2(1.0F, cells));
    return {near * unit.y - half_size, half_size, cell - (horizontal ? float2(parity, 0.0F) : float2(0.0F, parity - cells)), unit};
}

template <Bond Layout>
struct Masonry {
    shader_masonry record;

    auto brick(const Material_field field, const float2 point) const -> Brick {
        const float row = metal::floor(point.y / record.module.y);
        const auto patterned = [&] {
            const shader_masonry_course course = field.items<shader_masonry_course>()[uint(metal::fract(row / float(record.courses)) * float(record.courses))];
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
        const Brick brick = this->brick(field, at.point.xy - record.origin);
        const float4 draw = field.drawn(brick.id, 1U);
        const float wear = record.mortar_width * (0.4F + 0.45F * draw.x + 0.25F * gradient_noise(brick.local / (record.mortar_width * 3.0F), field.finish.seed));
        const float distance = field_box(brick.local, metal::max(brick.half_size - record.mortar_width, 0.0F), wear).distance;
        const float coverage = field_coverage(distance, metal::max(at.footprint(), 1e-6F));
        const float close = 1.0F - metal::smoothstep(0.21F, 0.75F, at.footprint() / metal::min(brick.unit.x, brick.unit.y));
        const float4 glaze = metal::mix(record.light, record.dark, metal::mix(0.5F, draw.y, close));
        const float4 average = metal::mix(0.5F * (record.light + record.dark), record.mortar, metal::saturate(2.0F * record.mortar_width * (1.0F / brick.unit.x + 1.0F / brick.unit.y)));
        return field.built(metal::mix(average, metal::mix(record.mortar, glaze, coverage), close), record.depth * coverage * close, float2(1.0F, 0.0F), field.finish.roughness);
    }
};

struct Fabric {
    shader_fabric record;

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const float2 p = at.point.xy * record.threads;
        const float2 local = metal::fract(p) - 0.5F;
        const float2 size = float2(record.columns, record.rows);
        const uint2 cell = uint2(metal::min(size - 1.0F, metal::floor(size * metal::fract(metal::floor(p) / size))));
        const uint index = cell.y * record.columns + cell.x;
        const bool over = ((record.warp_on_top[index / 32U] >> (index % 32U)) & 1U) != 0U;
        const float2 cylinders = metal::fast::sqrt(metal::max(0.0F, 1.0F - 4.0F * local * local));
        const float resolved = 1.0F - metal::smoothstep(0.26F, 0.65F, at.footprint() * metal::max(record.threads.x, record.threads.y));
        const float slub = gradient_noise(p * float2(0.42F, 5.2F), field.finish.seed);
        const float2 twist = bearing(record.twist * metal::fast::sinpi((over ? p.y : p.x) * 1.55F));
        const float height = record.thread_height * (over ? cylinders.x : cylinders.y) * (1.0F + 0.09F * slub) * resolved;
        const float4 average = metal::mix(record.weft, record.warp, record.warp_share);
        return field.built(metal::mix(average, over ? record.warp : record.weft, resolved), height, over ? twist.yx : twist, field.finish.roughness + (1.0F - resolved) * 0.24F);
    }
};

struct Liquid_metal {
    shader_liquid_metal record;

    auto operator()(const Material_field field, const Surface_location at, const float4 source) const -> Surface_material {
        const bool masked = record.masked != 0U;
        const uint seed = field.finish.seed;
        const float shape = masked ? -record.radius : field_box(at.point.xy - record.center, record.half_extent, record.radius).distance;
        const float phase = field.finish.time * record.speed;
        const float2 p = at.point.xy / record.flow_scale;
        const float2 warp(gradient_noise(float3(p * 1.1F, 0.11F * phase), seed), gradient_noise(float3(p * 1.1F + 4.7F, -0.09F * phase), branch(seed, 1U)));
        const float ripple = fbm(float3(p * 1.85F + 0.65F * warp + float2(phase * 0.35F, 0.2F * phase), 0.17F * phase), {2.0F, 0.52F, 2.1F}, branch(seed, 2U));
        const float span = metal::max(metal::min(record.half_extent.x, record.half_extent.y), record.radius);
        const float cushion = metal::saturate(-shape / metal::max(span, 1e-4F));
        const float dome = metal::fast::sqrt(metal::saturate(1.0F - (1.0F - cushion) * (1.0F - cushion)));
        const float coverage = field_coverage(shape, metal::max(at.footprint(), 1e-6F));
        const float height = record.displacement * (1.8F * dome + (0.35F + 0.65F * dome) * (2.6F * ripple + 0.75F * warp.x));
        return field.built(
            record.tint * float4(1.0F, 1.0F, 1.0F, coverage), masked ? height * metal::smoothstep(0.02F, 0.92F, source.a) : height, float2(1.0F, 0.0F), field.finish.roughness + (1.0F - dome) * 0.14F);
    }
};

struct Metal_flake {
    shader_metal_flake record;

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const float fine_pitch = record.pitch * 0.42F;
        const float footprint = metal::max(at.footprint() / fine_pitch, 0.001F);
        const float2 p = at.point.xy / fine_pitch;
        const auto flakes = [&](const float level) {
            const float tile_size = metal::fast::exp2(level);
            const float2 q = p / tile_size;
            const float2 cell = metal::floor(q);
            const float4 draw = field.drawn(cell, uint(level) + 11U);
            const float resolved = footprint / tile_size;
            const float area = resolved * resolved;
            const float expected = record.density * area;
            const float count = metal::max(0.0F, metal::round(expected + metal::fast::sqrt(expected) * normal_quantile(draw.x)));
            const float2 delta = q - cell - metal::mix(float2(0.18F), float2(0.82F), draw.yz);
            const float radius = record.flake_radius * (0.65F + 0.55F * draw.w);
            const float cover = field_coverage(metal::fast::length(delta) - radius, metal::max(resolved, 0.002F)) * float(draw.x < record.density);
            const float average = metal::saturate(count / metal::max(1.0F, area)) * radius * radius * M_PI_F;
            const float mask = metal::mix(cover, average, metal::smoothstep(0.45F, 1.4F, resolved));
            const float2 facet = bearing(math_tau * draw.w) * (0.45F + 0.55F * draw.z);
            const float tilt_height = metal::dot(delta, facet) * cover * tile_size;
            return float2(mask, tilt_height);
        };
        const float detent = metal::clamp(metal::fast::log2(metal::max(footprint, 1.0F)), 0.0F, 5.0F);
        const float level = metal::floor(detent);
        const float blend = detent - level;
        const float2 base_layer = flakes(level);
        const float2 sample = blend > 0.0F ? metal::mix(base_layer, flakes(level + 1.0F), blend) : base_layer;
        const float4 direction = field.drawn(metal::floor(p), 2U);
        const float glint_tone = 0.42F + 0.58F * direction.z;
        const float4 flake_color = metal::mix(record.dark, record.light, glint_tone);
        return field.built(metal::mix(record.binder, flake_color, sample.x * 0.72F),
            fine_pitch * (0.12F * sample.x + 0.42F * sample.y),
            bearing(2.0F * M_PI_F * direction.y),
            metal::mix(field.finish.roughness, record.flake_roughness * 0.65F, sample.x));
    }
};

struct Ceramic {
    shader_ceramic record;

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const float2 tile = at.point.xy / record.tile;
        const float2 local = (metal::fract(tile) - 0.5F) * record.tile;
        const float border = field_box(local, record.tile * 0.5F - record.joint, record.joint).distance;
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
        return field.built(
            metal::mix(record.mortar, color, tile_mask), record.depth * (tile_mask - 0.45F * pool) - tile_mask * marks * record.crackle_width, float2(1.0F, 0.0F), field.finish.roughness);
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
        return field.built(float4(chips.rgb + record.binder.rgb * (1.0F - chips.a), record.binder.a), record.chip_relief * chips.a, float2(1.0F, 0.0F), field.finish.roughness);
    }
};

template <Machining Direction>
struct Machined {
    shader_machined record;

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        constexpr bool circular = Direction == Machining::circular;
        const float2 point = at.point.xy - record.center;
        const float radius = metal::fast::length(point);
        const float2 tangent = radius > 0.0F ? point.yx / radius * float2(-1.0F, 1.0F) : float2(1.0F, 0.0F);
        const float fade = circular ? metal::smoothstep(0.0F, record.groove_spacing * 2.0F + at.footprint(), radius) : 1.0F;
        const float2 along = circular ? safe_normalize(metal::mix(float2(1.0F, 0.0F), tangent, fade)) : bearing(-record.angle);
        const float2 p = (circular ? float2(0.0F, radius) : rotation(record.angle) * point) / record.groove_spacing;
        const float groove = Direction == Machining::crossed ? metal::fast::sinpi(2.0F * (p.x + 0.63F * p.y)) * metal::fast::sinpi(2.0F * (p.x - 0.63F * p.y))
                                                             : metal::fast::cospi(2.0F * p.y + 0.16F * gradient_noise(p * float2(0.2F, 0.63F), field.finish.seed));
        const float resolved = metal::saturate(1.0F - 2.0F * at.footprint() / record.groove_spacing);
        return field.built(record.tint, record.groove_depth * groove * resolved, along, field.finish.roughness + 0.26F * (1.0F - resolved), fade);
    }
};

struct Lit {
    shader_lit record;

    auto operator()(const Material_field field, const Surface_location, const float4 source) const -> Surface_material {
        return field.built(record.sourced != 0U ? float4(source.rgb, 1.0F) : record.base, record.relief * rec709_luma(source.rgb), float2(1.0F, 0.0F), field.finish.roughness);
    }
};

struct Thin_film {
    shader_thin_film record;

    auto operator()(const Material_field field, const Surface_location, const float4 source) const -> Surface_material {
        return field.built(record.sourced != 0U ? float4(source.rgb, 1.0F) : record.base, 0.0F, float2(1.0F, 0.0F), field.finish.roughness);
    }
};

static inline auto pattern_color(const Thin_film pattern, const Surface_material surface, const float3, const float, const Material_field field, const float4 source) -> float3 {
    const shader_finish_film film = field.finish.film;
    return film_color(surface.color.rgb, pattern.record.cosine, {film.thickness + pattern.record.variation * rec709_luma(source.rgb), film.refractive_index, film.substrate_index, film.strength});
}
