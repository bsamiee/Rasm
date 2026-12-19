#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/materials/field.h"

static inline auto interval_share(const float2 local, const float2 span, const float2 extent) -> float2 {
    const float2 overlap = metal::min(local + 0.5F * span, extent) - metal::max(local - 0.5F * span, -extent);
    return metal::saturate(safe_div(overlap, span, float2(metal::abs(local) <= extent)));
}

struct Arris {
    float2 extent;
    float radius;

    auto area() const -> float { return 4.0F * extent.x * extent.y - (4.0F - M_PI_F) * radius * radius; }

    auto coverage(const float2 filled, const float2 core, const float border, const float width) const -> float {
        const float rectangle = filled.x * filled.y;
        const float2 strip = metal::max(filled - core, 0.0F);
        const float corners = strip.x * strip.y;
        const float removed = metal::clamp(rectangle - field_coverage(border, width), 0.0F, corners);
        return rectangle - metal::mix((1.0F - M_PI_F / 4.0F) * corners, removed, detail_weight(safe_div(width, radius)));
    }

    auto clipped(const float2 local, const float2 span, const float border, const float width) const -> float {
        return metal::all(extent > 0.0F) ? coverage(interval_share(local, span, extent), interval_share(local, span, extent - radius), border, width) : 0.0F;
    }

    auto decay(const float reach) const -> float {
        const float shorter = metal::min(extent.x, extent.y);
        return 4.0F * metal::abs(extent.x - extent.y) * reach * lost(shorter / reach) + 8.0F * moment(shorter, reach) - 2.0F * (4.0F - M_PI_F) * moment(radius, reach);
    }

    static auto lost(const float x) -> float { return x < 0.1F ? x * (1.0F - x * (0.5F - x * (1.0F / 6.0F - x / 24.0F))) : 1.0F - metal::exp(-x); }

    static auto moment(const float extent, const float reach) -> float {
        const float x = extent / reach;
        return x < 0.1F ? extent * extent * (0.5F - x * (1.0F / 6.0F - x * (1.0F / 24.0F - x / 120.0F))) : reach * (extent - reach * lost(x));
    }

    static auto edge(const float border, const float band, const float reach) -> float {
        const float nearest = metal::max(-border - 0.5F * band, 0.0F);
        const float range = metal::clamp(0.5F * band - border, 0.0F, band);
        return metal::fast::exp(-nearest / reach) * safe_div(reach * lost(range / reach), band, float(border <= 0.0F));
    }
};

static inline auto mix_joint_roughness(const float face, const float mortar, const float exposed) -> float {
    return metal::fast::sqrt(metal::mix(face * face, mortar * mortar, metal::saturate(exposed)));
}

enum class Bond : uint { running, flemish, herringbone, patterned };

struct Brick {
    float2 local;
    float2 half_size;
    float2 id;
    float minimum_run;
};

struct Masonry_sample {
    float coverage;
    float tone;
    float fracture;
    float height;

    auto operator+(const Masonry_sample other) const -> Masonry_sample { return {coverage + other.coverage, tone + other.tone, fracture + other.fracture, height + other.height}; }

    auto operator*(const float weight) const -> Masonry_sample { return {weight * coverage, weight * tone, weight * fracture, weight * height}; }
};

template <Bond Layout>
struct Masonry {
    shader_masonry record;

    auto brick(const Material_field field, const float2 point) const -> Brick {
        const float2 grid = point / record.module;
        const float2 cell = metal::floor(grid);
        const float offset = metal::fract(cell.y * record.stagger);
        const auto running = [&](const float shift, const float width) -> Brick {
            const float2 unit = record.module * float2(width, 1.0F);
            const float x = point.x / unit.x + shift;
            const float2 local = float2(metal::fract(x), grid.y - cell.y) - 0.5F;
            return {local * unit, 0.5F * unit, float2(metal::floor(x), cell.y), unit.x};
        };
        switch (Layout) {
        case Bond::running:
            return running(offset, 1.0F);
        case Bond::flemish: {
            const float run = (grid.x + offset) / 1.5F;
            const float along = metal::fract(run) * 1.5F;
            const bool header = along >= 1.0F;
            const float2 half_size = 0.5F * record.module * float2(1.0F - 0.5F * float(header), 1.0F);
            return {float2(along - float(header), grid.y - cell.y) * record.module - half_size, half_size, float2(2.0F * metal::floor(run) + float(header), cell.y), 0.5F * record.module.x};
        }
        case Bond::herringbone: {
            const float count = metal::max(2.0F, metal::round(record.module.x / record.module.y));
            const float2 square = point / record.module.y;
            const float2 site = metal::floor(square);
            const float parity = float(cell_index(site.x + site.y, 2U * uint(count)));
            const bool horizontal = parity < count;
            const float2 advance = horizontal ? float2(parity, 0.0F) : float2(0.0F, parity - count);
            const float2 half_size = 0.5F * record.module.y * (horizontal ? float2(count, 1.0F) : float2(1.0F, count));
            return {(square - site + advance) * record.module.y - half_size, half_size, site - advance, record.module.y};
        }
        case Bond::patterned: {
            const auto course = field.items<shader_masonry_course>()[cell_index(cell.y, record.courses)];
            return running(course.offset, course.brick_width);
        }
        }
    }

    auto arris(const float2 half_size) const -> Arris {
        const float2 extent = metal::max(half_size - record.mortar_width, 0.0F);
        return {extent, metal::clamp(record.arris, 0.0F, metal::min(extent.x, extent.y))};
    }

    auto chip_radius(const Arris shape) const -> float { return metal::clamp(record.spall, 0.0F, 0.5F * metal::min(shape.extent.x, shape.extent.y)); }

    auto fractured(const Material_field field, const Brick unit, const Arris shape, const float span) const -> float {
        const float radius = chip_radius(shape);
        const float pitch = 4.0F * radius;
        const float along = metal::min(shape.extent.x - metal::abs(unit.local.x), shape.extent.y - metal::abs(unit.local.y));
        const float weight = detail_weight(safe_div(span, pitch));
        const auto scaled = [&] {
            const uint seed = hashed(lattice_split(unit.id).cell, field.finish.seed).x;
            const auto chip = [&](const float tangent, const float normal, const float lip, const uint axis) {
                const float cell = metal::floor(tangent / pitch);
                const float4 mark = white(cell, branch(seed, 2U * axis + uint(normal < 0.0F)));
                const float offset = (metal::fract(tangent / pitch) - (0.25F + 0.5F * mark.y)) * pitch;
                const float tip = radius * (0.5F + 0.5F * mark.z) - metal::abs(offset);
                return float(mark.x < 0.25F) * metal::saturate((tip - metal::max(lip - metal::abs(normal), 0.0F)) / radius);
            };
            return metal::max(chip(unit.local.y, unit.local.x, shape.extent.x, 0U), chip(unit.local.x, unit.local.y, shape.extent.y, 1U));
        };
        const float detail = radius > 0.0F && along < radius && weight > 0.0F ? scaled() : 0.0F;
        const float mean = safe_div((5.0F / 128.0F) * (shape.extent.x + shape.extent.y) * radius, shape.area());
        return metal::mix(mean, detail, weight);
    }

    auto average(const float2 half_size) const -> Masonry_sample {
        const Arris shape = arris(half_size);
        const float area = 4.0F * half_size.x * half_size.y;
        const float coverage = shape.area() / area;
        const float gap = metal::min(record.mortar_width, metal::min(half_size.x, half_size.y));
        const float corner = (4.0F - M_PI_F) * shape.radius * shape.radius;
        const float profile = safe_div(gap, record.mortar_width);
        const float tool = (corner + 4.0F * gap * profile * profile * ((half_size.x + half_size.y) / 3.0F - 0.5F * gap)) / area;
        const float fracture = (5.0F / 128.0F) * (shape.extent.x + shape.extent.y) * chip_radius(shape) / area;
        const float bevel = shape.radius > 0.0F ? metal::min(record.depth, shape.radius) * shape.decay(shape.radius) / area : 0.0F;
        return {coverage, 0.5F * coverage, fracture, record.depth * coverage - bevel + record.mortar_crown * tool - metal::min(record.depth, record.spall) * fracture};
    }

    auto faced(const Material_field field, const Brick unit, const float2 span) const -> Masonry_sample {
        const Arris shape = arris(unit.half_size);
        const float border = rounded_box(unit.local, shape.extent, shape.radius);
        const float width = metal::max(span.x, span.y);
        const float coverage = shape.clipped(unit.local, span, border, width);
        const float2 from_seam = unit.half_size - metal::abs(unit.local);
        const float tool = metal::saturate(safe_div(metal::min(from_seam.x, from_seam.y), record.mortar_width));
        const float fracture = coverage > 0.0F && record.spall > 0.0F ? coverage * fractured(field, unit, shape, width) : 0.0F;
        const float bevel = shape.radius > 0.0F ? metal::min(record.depth, shape.radius) * metal::clamp(Arris::edge(border, width, shape.radius), 0.0F, coverage) : 0.0F;
        const float shade = metal::mix(coverage * field.drawn(unit.id, 1U).y, 0.5F * coverage, safe_div(fracture, coverage));
        const float height = record.depth * coverage - bevel - metal::min(record.depth, record.spall) * fracture + record.mortar_crown * (1.0F - coverage) * tool * tool;
        return {coverage, shade, fracture, height};
    }

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const float2 point = at.point.xy - record.origin;
        const float2 span = planar_span(at);
        const float2 lower = point - 0.5F * span;
        const float2 upper = point + 0.5F * span;
        const Brick center = brick(field, point);
        const float vertically_resolved = detail_weight(span.y / record.module.y);
        const float2 half_module = 0.5F * record.module;
        const auto row_average = [&](const float2 half_size) {
            return Layout == Bond::flemish ? (average(half_module) * 2.0F + average(half_module * float2(0.5F, 1.0F))) * (1.0F / 3.0F) : average(half_size);
        };
        const auto coarse = [&] {
            const auto course = [&](const uint i, const Masonry_sample sum) { return sum + average(half_module * float2(field.items<shader_masonry_course>()[i].brick_width, 1.0F)); };
            return Layout == Bond::patterned ? fold(0U, record.courses, 1U, Masonry_sample{}, course) * (1.0F / float(record.courses)) : row_average(center.half_size);
        };
        const auto fine = [&] {
            const auto row = [&](const float index) -> Masonry_sample {
                const float bottom = metal::max(lower.y, index * record.module.y);
                const float top = metal::min(upper.y, (index + 1.0F) * record.module.y);
                const float band = top - bottom;
                const float y_weight = safe_div(band, span.y, 1.0F);
                const float y = bottom + 0.5F * band;
                const Brick left = brick(field, float2(lower.x, y));
                const float resolved = detail_weight(span.x / left.minimum_run);
                const auto units = [&] {
                    const auto sample = [&](const Brick unit, const float anchor) {
                        const float start = metal::max(lower.x - anchor + unit.local.x, -unit.half_size.x);
                        const float end = metal::min(upper.x - anchor + unit.local.x, unit.half_size.x);
                        const float length = metal::max(end - start, 0.0F);
                        const float weight = safe_div(length, span.x, 1.0F);
                        const Brick clipped{float2(start + 0.5F * length, unit.local.y), unit.half_size, unit.id, unit.minimum_run};
                        return weight > 0.0F ? faced(field, clipped, float2(length, band)) * weight : Masonry_sample{};
                    };
                    const Brick right = brick(field, float2(upper.x, y));
                    return sample(left, lower.x) + (metal::any(left.id != right.id) ? sample(right, upper.x) : Masonry_sample{});
                };
                const Masonry_sample local = resolved > 0.0F ? units() * resolved : Masonry_sample{};
                const Masonry_sample distant = resolved < 1.0F ? row_average(left.half_size) * (1.0F - resolved) : Masonry_sample{};
                return (local + distant) * y_weight;
            };
            const float low = metal::floor(lower.y / record.module.y);
            const float high = metal::floor(upper.y / record.module.y);
            return row(low) + (high != low && upper.y > high * record.module.y ? row(high) : Masonry_sample{});
        };
        const Masonry_sample a = vertically_resolved > 0.0F ? fine() * vertically_resolved : Masonry_sample{};
        const Masonry_sample b = vertically_resolved < 1.0F ? coarse() * (1.0F - vertically_resolved) : Masonry_sample{};
        const Masonry_sample brick = a + b;
        const float mortar = metal::saturate(1.0F - brick.coverage);
        const float grain = 0.25F * record.mortar_width;
        const float grit = grain > 0.0F && mortar > 0.0F && record.mortar_roughness > 0.0F ? filtered_gradient(point / grain, metal::max(span.x, span.y) / grain, branch(field.finish.seed, 3U)) : 0.0F;
        const float height = brick.height + mortar * grit * metal::min(record.depth, 0.5F * grain) * record.mortar_roughness;
        const float4 color = mortar * record.mortar + (brick.coverage - brick.tone) * record.light + brick.tone * record.dark;
        const float rough = mix_joint_roughness(field.finish.roughness, record.mortar_roughness, mortar + brick.fracture);
        const float resolved = vertically_resolved * detail_weight(span.x / center.minimum_run);
        return field.built(color, height, rough, float4(brick.coverage, record.arris + record.spall * safe_div(brick.fracture, brick.coverage), safe_div(brick.tone, brick.coverage, 0.5F), resolved));
    }
};

struct Ceramic {
    shader_ceramic record;

    auto cracks(const Material_field field, const float2 tile, const float2 local, const float width) const -> float {
        const uint seed = hashed(lattice_split(tile).cell, field.finish.seed).x;
        const float pitch = record.crackle_scale;
        const float primary = detail_weight(width / pitch);
        const float secondary = detail_weight(2.0F * width / pitch);
        const auto resolved = [&] {
            const float2 point = local / pitch;
            const float2 turn = float2(filtered_gradient(point, width / pitch, branch(seed, 1U)), filtered_gradient(point, width / pitch, branch(seed, 2U)));
            const float2 fissured = point + 0.125F * turn;
            const Noise_sample parent = edge_distance(fissured, 0.82F, seed);
            const auto divided = [&] {
                const uint cell_seed = hashed(lattice_split(parent.site.xy).cell, branch(seed, 3U)).x;
                const float distance = edge_distance(2.0F * (fissured - parent.site.xy), 0.72F, cell_seed).value * (0.5F * pitch);
                return field_stroke(distance, 0.5F * record.crackle_width, width);
            };
            return float2(field_stroke(parent.value * pitch, record.crackle_width, width), secondary > 0.0F ? divided() : 0.0F);
        };
        const float fraction = metal::saturate(record.crackle_width / pitch);
        const float average = fraction * (2.0F - fraction);
        const float2 line = metal::mix(float2(average), primary > 0.0F ? resolved() : float2(0.0F), float2(primary, secondary));
        return metal::saturate(record.crackle) * (line.x + 0.5F * (1.0F - line.x) * line.y);
    }

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const float2 tile = at.point.xy / record.tile;
        const float2 local = (metal::fract(tile) - 0.5F) * record.tile;
        const float2 half_size = 0.5F * record.tile;
        const float joint = metal::max(record.joint, 0.0F);
        const float2 extent = metal::max(half_size - joint, 0.0F);
        const Arris shape{extent, metal::min(joint, metal::min(extent.x, extent.y))};
        const float border = rounded_box(local, extent, shape.radius);
        const float2 span = planar_span(at);
        const float2 period_span = span / record.tile;
        const float resolved = detail_weight(metal::max(period_span.x, period_span.y));
        const bool pools = record.pool_reach > 0.0F && record.pooling > 0.0F;
        const bool cracked = record.crackle > 0.0F && record.crackle_width > 0.0F;
        const float3 extinction = metal::max(record.absorption.rgb, 0.0F) * record.pooling;
        const float aperture = safe_div(record.crackle_width, record.crackle_width + 2.0F * record.crackle_depth, 1.0F);
        const float shadow = 1.0F - aperture * (1.0F - field.finish.dielectric_f0);
        const auto sampled = [&] {
            const float2 base = metal::floor(tile - 0.5F * period_span);
            const uint2 count = uint2(metal::floor(tile + 0.5F * period_span) > base) + 1U;
            const auto add = [&](const uint i, const metal::float2x4 sum) {
                const float2 id = base + float2(i % count.x, i / count.x);
                const float2 offset = (tile - id - 0.5F) * record.tile;
                const float2 lower = metal::max(offset - 0.5F * span, -half_size);
                const float2 upper = metal::min(offset + 0.5F * span, half_size);
                const float2 window = metal::max(upper - lower, 0.0F);
                const float2 share = safe_div(window, span, float2(1.0F));
                const auto patch = [&] {
                    const float2 center = lower + 0.5F * window;
                    const float distance = rounded_box(center, extent, shape.radius);
                    const float width = metal::max(window.x, window.y);
                    const float coverage = shape.clipped(center, window, distance, width);
                    const auto edge_measure = [&](const float reach) { return metal::min(Arris::edge(distance, width, reach), coverage); };
                    const float pool = pools ? edge_measure(record.pool_reach) : 0.0F;
                    const float edge = shape.radius > 0.0F ? edge_measure(shape.radius) : 0.0F;
                    const float marks = cracked && coverage > 0.0F ? coverage * cracks(field, id, center, width) : 0.0F;
                    const float3 transmitted = (coverage - shadow * marks) * metal::fast::exp(-extinction * safe_div(pool, coverage));
                    return metal::float2x4(float4(coverage, pool, marks, edge), float4(transmitted, 0.0F));
                };
                return share.x * share.y > 0.0F ? sum + patch() * (share.x * share.y) : sum;
            };
            return fold(0U, count.x * count.y, 1U, metal::float2x4(0.0F), add);
        };
        const auto averaged = [&] {
            const auto covered = [&](const float2 inset) { return periodic_band(tile - 0.5F, period_span, 2.0F * inset / record.tile); };
            const float coverage = shape.coverage(covered(extent), covered(extent - shape.radius), border, planar_width(at));
            const auto mean = [&](const float reach) { return metal::clamp(safe_div(shape.decay(reach), shape.area()), 0.0F, 1.0F); };
            const float pool = pools ? coverage * mean(record.pool_reach) : 0.0F;
            const float edge = shape.radius > 0.0F ? coverage * mean(shape.radius) : 0.0F;
            const float crack_fraction = cracked ? cracks(field, tile, local, record.crackle_scale) : 0.0F;
            const float3 transmitted = (coverage + pool * (metal::fast::exp(-extinction) - 1.0F)) * (1.0F - shadow * crack_fraction);
            return metal::float2x4(float4(coverage, pool, coverage * crack_fraction, edge), float4(transmitted, 0.0F));
        };
        const auto fine = resolved > 0.0F ? sampled() * resolved : metal::float2x4(0.0F);
        const auto coarse = resolved < 1.0F ? averaged() * (1.0F - resolved) : metal::float2x4(0.0F);
        const float4 face = fine[0] + coarse[0];
        const float3 transmitted = fine[1].rgb + coarse[1].rgb;
        const float coat = metal::saturate(face.x - face.z);
        const float4 color = float4(record.glaze.rgb * transmitted, record.glaze.a * face.x) + (1.0F - face.x) * record.mortar;
        const float height = record.depth * face.x - metal::min(record.depth, shape.radius) * face.w + record.glaze_thickness * (face.x + record.pooling * face.y) - record.crackle_depth * face.z;
        const float rough = mix_joint_roughness(field.finish.roughness, record.mortar_roughness, 1.0F - coat);
        return field.built(color, height, rough, float4(face.xyz, border), float2(1.0F, 0.0F), 1.0F, 0.0F, coat);
    }
};

#endif
