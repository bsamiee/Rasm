#pragma once

#include "graphics/shading/fields.h"
#include "graphics/shading/noise.h"
#include "materials/finish_lighting.h"

// --- [TYPES] -----------------------------------------------------------------------------

enum class Finish_kind : uint {
    paper,
    timber,
    stone,
    concrete,
    masonry,
    weave,
    liquid,
    flake,
    glaze,
    terrazzo,
    machined,
    lit,
    film,
};

// --- [MODELS] ----------------------------------------------------------------------------

struct Material_field {
    float4 control;
    float4 first;
    float4 second;
    float4 third;
    float4 base;
    float4 detail;
    float4 accent;
    float4 finish;
    Surface_words words;
    uint seed;

    auto payload(const uint index) const -> float4 { return words[12U + uint(words[10].y) * 2U + index]; }

    auto drawn(const float2 cell, const uint stream) const -> float4 { return unit_draws(lattice_split(float4(cell, 0.0F, 0.0F)).cell, branch(seed, stream)); }

    auto built(const float4 color, const float height, const float2 grain, const float roughness, const float anisotropy_weight = 1.0F) const -> Surface_material {
        return {color, height, grain, metal::saturate(roughness), finish.y, finish.z, anisotropy_weight};
    }
};

// --- [OPERATIONS] ------------------------------------------------------------------------

static inline auto paper_fibers(const float2 point, const float footprint, const float4 controls, const uint seed) -> float {
    const float2 material = point / controls.x;
    const float fibers = gradient_noise(2, float4(material * float2(0.35F, 4.5F), 0.0F, 0.0F), seed) * controls.z;
    const float tooth = gradient_noise(2, float4(material * 2.3F, 0.0F, 0.0F), branch(seed, 1U)) * controls.y;
    const float laid = metal::fast::cospi(2.0F * point.y / controls.w) * metal::saturate(1.0F - 2.0F * footprint / controls.w);
    return (fibers + tooth) * metal::saturate(1.0F - footprint * 4.5F / controls.x) + 0.2F * controls.z * laid;
}

static inline auto paper_stock(const Material_field field, const Surface_location at) -> Surface_material {
    const uint count = uint(field.second.x);
    const auto crease = [&](const auto& self, const float total, const uint index) -> float {
        const float4 fold = field.payload(index);
        const float distance = metal::abs(metal::dot(at.point.xy - fold.xy, bearing(fold.z)));
        const float profile = fold.w * metal::fast::exp(-distance / metal::max(field.first.x * 5.0F, at.footprint()));
        const float next = total + profile;
        return index + 1U < count ? self(self, next, index + 1U) : next;
    };
    const float fold = count > 0U ? crease(crease, 0.0F, 0U) : 0.0F;
    const float grain = paper_fibers(at.point.xy, at.footprint(), field.first, field.seed);
    return field.built(field.base * float4(float3(1.0F + 0.06F * grain - 0.08F * fold), 1.0F), (grain + fold) * (0.13F * field.first.x), float2(1.0F, 0.0F), field.finish.x);
}

static inline auto timber_grain(const Material_field field, const Surface_location at) -> Surface_material {
    const float2 board = at.point.xy / field.first.xy;
    const float2 id = metal::floor(board);
    const float2 tile = metal::fract(board);
    const float4 draw = field.drawn(id, 1U);
    const float3 cut = float3(rotation(field.second.x) * (tile * field.first.xy), at.point.z) + float3(draw.xy * 0.18F, 0.014F + 0.19F * draw.z);
    const float3 trunk = cut.xzy / field.second.y;
    const float warp = fbm(3, float4(trunk * float3(0.08F, 0.37F, 0.37F), 0.0F), {2.0F, 0.55F, 2.2F}, field.seed);
    const float ring = metal::fast::length(trunk.yz + float2(warp, 0.55F * warp) * field.third.y) + 0.04F * trunk.x;
    const float resolution = metal::saturate(1.0F - 2.0F * at.footprint() / field.second.y);
    const float growth = metal::mix(0.5F, 0.5F - 0.5F * metal::fast::cospi(2.0F * ring), resolution);
    const float latewood = metal::smoothstep(1.0F - field.third.x, 1.0F, growth);
    const float rays = field.third.w * metal::fast::powr(metal::abs(gradient_noise(3, float4(trunk * float3(0.6F, 9.0F, 1.5F), 0.0F), branch(field.seed, 1U))), 3.0F);
    const float pores = field.third.z * metal::smoothstep(0.31F, 0.58F, gradient_noise(3, float4(trunk * float3(0.4F, 2.0F, 7.0F), 0.0F), branch(field.seed, 2U)));
    const float joint =
        metal::smoothstep(0.0F, metal::max(at.footprint(), 1e-6F), metal::min((0.5F - metal::abs(tile.x - 0.5F)) * field.first.x, (0.5F - metal::abs(tile.y - 0.5F)) * field.first.y) - field.first.z);
    const float contrast = metal::saturate(latewood * field.second.z + 0.34F * rays + 0.5F * pores + 0.16F * (draw.w - 0.5F));
    const float4 surface = metal::mix(metal::mix(field.base, field.detail, contrast), field.accent, metal::saturate(field.second.w * (0.3F + rays)));
    return field.built(metal::mix(field.accent, surface, joint), field.first.z * joint - field.second.y * 0.19F * (pores + latewood), bearing(field.second.x), field.finish.x + 0.23F * latewood);
}

static inline auto veined_stone(const Material_field field, const Surface_location at) -> Surface_material {
    const float2 panel = at.point.xy / field.second.xy;
    const float2 id = metal::floor(panel);
    const float2 local = metal::fract(panel);
    const float mirrored = field.second.z > 0.5F ? 1.0F - metal::abs(2.0F * metal::fract(panel.x * 0.5F) - 1.0F) : local.x;
    const float2 partition = float2(field.second.z > 0.5F ? metal::floor(id.x * 0.5F) : id.x, id.y);
    const float4 variation = field.drawn(partition, 1U);
    const float4 stone = float4(float2(mirrored, local.y) * field.second.xy, at.point.z, 0.0F) / field.first.x + 13.0F * float4(variation.xyz, 0.0F);
    const float cloud = fbm(3, stone * 0.53F, {2.0F, 0.51F, 2.02F}, branch(field.seed, 1U));
    const float bend = fbm(3, stone + float4(2.6F * cloud, 0.0F, 0.0F, 0.0F), {2.0F, 0.48F, 2.11F}, branch(field.seed, 2U));
    const float4 distorted = stone + float4(1.6F * bend, 2.1F * cloud, 0.7F * bend, 0.0F);
    const float wide = ridged_folded(3, distorted, {1.0F, 0.38F, 2.3F}, 1.0F, 0.6F, branch(field.seed, 3U));
    const float fine = ridged_folded(3, distorted * 3.13F, {1.0F, 0.4F, 2.1F}, 1.0F, 0.7F, branch(field.seed, 4U));
    const float resolved = metal::saturate(1.0F - 6.0F * at.footprint() / field.first.x);
    const float line = metal::fast::powr(metal::saturate(0.75F * wide + 0.25F * fine), field.first.y) * resolved;
    const float4 marl = metal::mix(field.base, field.detail, metal::saturate(0.5F + 0.8F * cloud));
    return field.built(metal::mix(marl, field.accent, line), field.first.x * 0.003F * (cloud - line), float2(1.0F, 0.0F), field.finish.x + 0.12F * line);
}

static inline auto cast_concrete(const Material_field field, const Surface_location at) -> Surface_material {
    const float2 panel = at.point.xy / field.first.xy;
    const float2 local = metal::fract(panel);
    const float2 border = metal::min(local, 1.0F - local) * field.first.xy;
    const float pore_pitch = field.second.w;
    const float2 pore = at.point.xy / pore_pitch;
    const float4 draw = field.drawn(metal::floor(pore), 7U);
    const float2 offset = metal::fract(pore) - metal::mix(float2(0.22F), float2(0.78F), draw.xy);
    const float pore_radius = 0.06F + 0.13F * draw.z;
    const float band = metal::max(at.footprint(), 1e-6F);
    const float porosity = metal::select(0.0F, field_coverage((metal::fast::length(offset) - pore_radius) * pore_pitch, band), draw.w <= field.second.z);
    const float2 holes = metal::max(field.second.xy, 1.0F);
    const float2 hole_at = (metal::fract(local * holes) - 0.5F) * field.first.xy / holes;
    const float tie = field.first.w > 0.0F && metal::all(field.second.xy > 0.0F) ? field_coverage(metal::fast::length(hole_at) - field.first.w, band) : 0.0F;
    const float board = at.point.y / field.first.z;
    const float boardline = field_coverage((metal::abs(metal::fract(board + 0.5F) - 0.5F) - 0.03F) * field.first.z, band) * field.third.x;
    const float joint = field_coverage(metal::min(border.x, border.y) - field.third.y, band);
    const float2 flow = bearing(field.third.z);
    const float2 streak = float2(metal::dot(at.point.xy, flow), metal::dot(at.point.xy, float2(-flow.y, flow.x))) / field.first.z;
    const float stain = metal::saturate(0.5F + 1.25F * fbm(2, float4(streak * float2(0.12F, 2.2F), 0.0F, 0.0F), {2.0F, 0.57F, 2.11F}, branch(field.seed, 8U)));
    const float mark = metal::max3(tie, joint, 0.4F * porosity + 0.22F * boardline);
    const float4 color = metal::mix(metal::mix(field.base, field.detail, stain * field.third.w), field.accent, mark);
    return field.built(color, -0.42F * field.first.w * tie - field.third.y * (joint + 0.24F * boardline) - pore_pitch * 0.11F * porosity, flow, field.finish.x);
}

static inline auto masonry_bond(const Material_field field, const Surface_location at) -> Surface_material {
    const float2 point = at.point.xy - field.second.xy;
    const uint bond = uint(field.second.z);
    const float row = metal::floor(point.y / field.first.y);
    const float4 course = bond == 3U ? field.payload(uint(metal::fract(row / field.third.x) * field.third.x)) : float4(metal::fract(row * field.second.w), 1.0F, 0.0F, 0.0F);
    const float2 unit = field.first.xy * float2(course.y, 1.0F);
    const float2 running = point / unit;
    const float shift = course.x;
    const float flemish = metal::fract((running.x + shift) / 1.5F) * 1.5F;
    const bool brick = flemish <= 1.0F;
    const float2 module = bond == 1U ? float2(brick ? flemish : flemish - 1.0F, metal::fract(running.y)) : metal::fract(running + float2(shift, 0.0F));
    const float2 size = float2(bond == 1U && !brick ? unit.x * 0.5F : unit.x, unit.y);
    const float2 long_id = float2(bond == 1U ? 2.0F * metal::floor((running.x + shift) / 1.5F) + float(!brick) : metal::floor(running.x + shift), row);
    const float cells = metal::max(2.0F, metal::round(unit.x / unit.y));
    const float2 grid = point / unit.y;
    const float2 cell = metal::floor(grid);
    const float parity = 2.0F * cells * metal::fract((cell.x + cell.y) / (2.0F * cells));
    const bool horizontal = parity < cells;
    const float2 near = horizontal ? float2(parity + metal::fract(grid.x), metal::fract(grid.y)) : float2(metal::fract(grid.x), parity - cells + metal::fract(grid.y));
    const float2 herringbone_size = unit.y * (horizontal ? float2(cells, 1.0F) : float2(1.0F, cells));
    const float2 herringbone_id = cell - (horizontal ? float2(parity, 0.0F) : float2(0.0F, parity - cells));
    const float2 half_size = 0.5F * (bond == 2U ? herringbone_size : size);
    const float2 local = (bond == 2U ? near * unit.y : module * unit) - half_size;
    const float4 draw = field.drawn(bond == 2U ? herringbone_id : long_id, 1U);
    const float wear = field.first.z * (0.4F + 0.45F * draw.x + 0.25F * gradient_noise(2, float4(local / (field.first.z * 3.0F), 0.0F, 0.0F), field.seed));
    const float distance = field_box(local, metal::max(half_size - field.first.z, 0.0F), wear).distance;
    const float coverage = field_coverage(distance, metal::max(at.footprint(), 1e-6F));
    const float close = 1.0F - metal::smoothstep(0.21F, 0.75F, at.footprint() / metal::min(unit.x, unit.y));
    const float4 glaze = metal::mix(field.base, field.detail, metal::mix(0.5F, draw.y, close));
    const float4 average = metal::mix(0.5F * (field.base + field.detail), field.accent, metal::saturate(2.0F * field.first.z * (1.0F / unit.x + 1.0F / unit.y)));
    return field.built(metal::mix(average, metal::mix(field.accent, glaze, coverage), close), field.first.w * coverage * close, float2(1.0F, 0.0F), field.finish.x);
}

static inline auto fabric_weave(const Material_field field, const Surface_location at) -> Surface_material {
    const float2 p = at.point.xy * field.first.xy;
    const float2 local = metal::fract(p) - 0.5F;
    const float2 size = field.second.xy;
    const float2 indices = metal::min(size - 1.0F, metal::floor(size * metal::fract(metal::floor(p) / size)));
    const uint index = uint(indices.y * size.x + indices.x);
    const float over = field.payload(index / 4U)[index % 4U];
    const float2 cylinders = metal::sqrt(metal::max(0.0F, 1.0F - 4.0F * local * local));
    const float resolved = 1.0F - metal::smoothstep(0.26F, 0.65F, at.footprint() * metal::max(field.first.x, field.first.y));
    const float slub = gradient_noise(2, float4(p * float2(0.42F, 5.2F), 0.0F, 0.0F), field.seed);
    const float2 twist = bearing(field.first.z * metal::fast::sinpi((over > 0.5F ? p.y : p.x) * 1.55F));
    const float2 grain = over > 0.5F ? twist.yx : twist;
    const float height = field.first.w * metal::mix(cylinders.y, cylinders.x, over) * (1.0F + 0.09F * slub) * resolved;
    const float4 average = metal::mix(field.base, field.detail, field.second.z);
    const float4 visible = metal::mix(field.base, field.detail, over);
    return field.built(metal::mix(average, visible, resolved), height, grain, field.finish.x + (1.0F - resolved) * 0.24F);
}

static inline auto liquid_metal(const Material_field field, const Surface_location at) -> Surface_material {
    const float2 center = at.point.xy - field.second.xy;
    const float shape = field.third.x > 0.5F ? -field.first.w : field_box(center, field.second.zw, field.first.w).distance;
    const float phase = field.control.w * field.first.x;
    const float bend = gradient_noise(3, float4(at.point.xy / field.first.y, 0.11F * phase, 0.0F), field.seed);
    const float distortion = field.first.z * fbm(3, float4((at.point.xy + float2(phase, 0.2F * phase)) / field.first.y, 0.17F * phase, 0.0F), {1.0F, 0.47F, 2.0F}, branch(field.seed, 2U));
    const float round = metal::smoothstep(0.0F, field.first.w, -shape);
    const float coverage = field_coverage(shape, metal::max(at.footprint(), 1e-6F));
    return field.built(
        field.base * float4(1.0F, 1.0F, 1.0F, coverage), field.first.w * round + round * (distortion + 0.25F * bend * field.first.z), float2(1.0F, 0.0F), field.finish.x + (1.0F - round) * 0.28F);
}

static inline auto metal_flake(const Material_field field, const Surface_location at) -> Surface_material {
    const float scale = field.first.x;
    const float footprint = metal::max(at.footprint() / scale, 0.001F);
    const float2 p = at.point.xy / scale;
    const float2 cell = metal::floor(p);
    const auto flakes = [&](const float level) {
        const float tile_size = metal::exp2(level);
        const float2 q = p / tile_size;
        const float4 draw = field.drawn(metal::floor(q), uint(level) + 11U);
        const float resolved = footprint / tile_size;
        const float area = resolved * resolved;
        const float expected = field.first.y * area;
        const float count = metal::max(0.0F, metal::round(expected + metal::sqrt(expected) * normal_quantile(draw.x)));
        const float offset = metal::fast::length(metal::fract(q) - metal::mix(float2(0.22F), float2(0.78F), draw.yz));
        const float cover = field_coverage(offset - field.first.z, metal::max(resolved, 0.002F)) * float(draw.x < field.first.y);
        const float average = metal::saturate(count / metal::max(1.0F, area)) * field.first.z * field.first.z * M_PI_F;
        return metal::mix(cover, average, metal::smoothstep(0.45F, 1.4F, resolved));
    };
    const float detent = metal::clamp(metal::log2(metal::max(footprint, 1.0F)), 0.0F, 5.0F);
    const float peak = metal::mix(flakes(metal::floor(detent)), flakes(metal::ceil(detent)), metal::fract(detent));
    const float4 direction = field.drawn(cell, 2U);
    return field.built(
        metal::mix(field.base, metal::mix(field.detail, field.accent, direction.z), peak), 0.2F * scale * peak, bearing(2.0F * M_PI_F * direction.y), metal::mix(field.finish.x, field.first.w, peak));
}

static inline auto ceramic_glaze(const Material_field field, const Surface_location at) -> Surface_material {
    const float2 tile = at.point.xy / field.first.xy;
    const float2 unit = metal::fract(tile);
    const float2 local = (unit - 0.5F) * field.first.xy;
    const float border = field_box(local, field.first.xy * 0.5F - field.first.zz, field.first.z).distance;
    const float band = metal::max(at.footprint(), 1e-6F);
    const float tile_mask = field_coverage(border, band);
    const float pool = metal::fast::exp(metal::min(0.0F, border) / field.first.w) * tile_mask;
    const uint tile_seed = hashed(lattice_split(float4(tile, 0.0F, 0.0F)).cell, field.seed).x;
    const float4 glaze_point = float4(local / field.second.x, 0.0F, 0.0F);
    const float wide = edge_distance(2, glaze_point, 0.89F, tile_seed).value;
    const float fine = edge_distance(2, glaze_point * 2.31F, 0.75F, branch(tile_seed, 2U)).value;
    const float marks = metal::max(field_stroke(wide * field.second.x, field.second.y, band), 0.43F * field_stroke(fine * field.second.x / 2.31F, field.second.y, band));
    const float3 pigment = field.base.rgb * metal::fast::exp(-metal::max(field.detail.rgb, 0.0F) * pool * field.second.z);
    const float4 color = float4(pigment * (1.0F - field.second.w * marks), field.base.a);
    return field.built(metal::mix(field.accent, color, tile_mask), field.first.w * (tile_mask - 0.45F * pool) - tile_mask * marks * field.second.y, float2(1.0F, 0.0F), field.finish.x);
}

static inline auto terrazzo_chips(const Material_field field, const Surface_location at) -> Surface_material {
    const auto stones = [&](const float chip, const uint stream) -> float4 {
        const float4 p = float4(at.point.xy / chip, 0.0F, 0.0F);
        const Noise_sample cell = edge_distance(2, p, 0.83F, branch(field.seed, stream));
        const float4 draw = field.drawn(cell.site.xy, stream + 3U);
        const float circle = 0.78F - metal::fast::length(cell.site.xy - p.xy);
        const float edge = smooth_minimum(cell.value, circle, 0.11F);
        const float mask = field_coverage((0.055F + 0.14F * draw.x - edge) * chip, metal::max(at.footprint(), 1e-6F)) * float(draw.y < field.first.z);
        const uint count = uint(field.second.x);
        const uint palette = metal::min(uint(draw.z * float(count)), count - 1U);
        const float4 color = field.payload(palette);
        return float4(color.rgb * (0.86F + 0.23F * draw.w) * mask, mask);
    };
    const float4 fine = stones(field.first.x, 1U);
    const float4 middle = stones(metal::sqrt(field.first.x * field.first.y), 2U);
    const float4 large = stones(field.first.y, 3U);
    const float4 chips = large + (middle + fine * (1.0F - middle.a)) * (1.0F - large.a);
    return field.built(float4(chips.rgb + field.base.rgb * (1.0F - chips.a), field.base.a), field.first.w * chips.a, float2(1.0F, 0.0F), field.finish.x);
}

static inline auto machined_metal(const Material_field field, const Surface_location at) -> Surface_material {
    const float2 point = at.point.xy - field.second.xy;
    const float2 turned = rotation(field.second.z) * point;
    const float radius = metal::fast::length(point);
    const float2 tangent = radius > 0.0F ? point.yx / radius * float2(-1.0F, 1.0F) : float2(1.0F, 0.0F);
    const float fade = metal::smoothstep(0.0F, field.first.x * 2.0F + at.footprint(), radius);
    const float2 along = field.second.w == 1.0F ? safe_normalize(metal::mix(float2(1.0F, 0.0F), tangent, fade)) : bearing(-field.second.z);
    const float2 p = (field.second.w == 1.0F ? float2(0.0F, radius) : turned) / field.first.x;
    const float crossing = metal::fast::sinpi(2.0F * (p.x + 0.63F * p.y)) * metal::fast::sinpi(2.0F * (p.x - 0.63F * p.y));
    const float groove = field.second.w == 2.0F ? crossing : metal::fast::cospi(2.0F * p.y + 0.16F * gradient_noise(2, float4(p * float2(0.2F, 0.63F), 0.0F, 0.0F), field.seed));
    const float resolved = metal::saturate(1.0F - 2.0F * at.footprint() / field.first.x);
    return field.built(field.base, field.first.y * groove * resolved, along, field.finish.x + 0.26F * (1.0F - resolved), field.second.w == 1.0F ? fade : 1.0F);
}

static inline auto material_field(const Surface_words words) -> Material_field {
    const float4 control = words[0];
    return {control, words[1], words[2], words[3], words[4], words[5], words[6], words[7], words, surface_seed(control.yz)};
}

static inline auto sample_material(const Material_field field, const Surface_location at) -> Surface_material {
    switch (static_cast<Finish_kind>(uint(field.control.x))) {
    case Finish_kind::paper:
        return paper_stock(field, at);
    case Finish_kind::timber:
        return timber_grain(field, at);
    case Finish_kind::stone:
        return veined_stone(field, at);
    case Finish_kind::concrete:
        return cast_concrete(field, at);
    case Finish_kind::masonry:
        return masonry_bond(field, at);
    case Finish_kind::weave:
        return fabric_weave(field, at);
    case Finish_kind::liquid:
        return liquid_metal(field, at);
    case Finish_kind::flake:
        return metal_flake(field, at);
    case Finish_kind::glaze:
        return ceramic_glaze(field, at);
    case Finish_kind::terrazzo:
        return terrazzo_chips(field, at);
    case Finish_kind::machined:
        return machined_metal(field, at);
    case Finish_kind::lit:
    case Finish_kind::film:
        return field.built(field.base, 0.0F, float2(1.0F, 0.0F), field.finish.x);
    }
    return field.built(field.base, 0.0F, float2(1.0F, 0.0F), field.finish.x);
}
