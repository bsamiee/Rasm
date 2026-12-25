#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/materials/field.h"
#include "graphics/effects/materials/joints.h"

// --- [TYPES] ---------------------------------------------------------------------------

enum class Bond : uint { running, flemish, herringbone, patterned };

struct Brick {
    float2 local;
    float2 half_size;
    float2 id;
    float minimum_run;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto mortar_tool(const Chart_footprint patch, const float2 half_size, const float gap, const float crown) -> float {
    const float2 module = 2.0F * half_size;
    const auto chart = patch / module;
    const float2 phase = chart.center + 0.5F;
    const float2 radius = metal::min(gap / module, 0.5F);
    const float bed = Band_profile{radius.y}(phase.y, float2(chart.dx.y, chart.dy.y)).y;
    const float head = Band_profile{radius.x}(phase.x, float2(chart.dx.x, chart.dy.x)).y;
    return crown * (bed + (1.0F - bed) * head);
}

static inline auto masonry_grit(const Chart_footprint footprint, const uint seed, const bool averaged = false) -> float4 {
    constexpr float2 sizes(0.10F, 0.34F);
    const auto grain = [&](const float2 cell, const float2 local) {
        const float4 mark = white(cell, seed);
        const float radius = metal::mix(sizes.x, sizes.y, mark.z);
        const float2 center = radius + (1.0F - 2.0F * radius) * mark.xy;
        const auto disk = disc_moments(local - center, footprint.dx, footprint.dy, radius);
        const float2 bowl = disk.bowl(radius);
        const bool pore = mark.w < 0.5F;
        const float polarity = metal::select(1.0F, -1.0F, pore);
        return float4(polarity * bowl.x * float2(1.0F, radius), bowl.y, float(pore) * disk.area);
    };
    const auto mean = [&] {
        const float area = M_PI_F * uniform_mean_square(sizes);
        return float4(0.0F, 0.0F, area, 0.5F * area);
    };
    return averaged ? mean() : disc_population(footprint, float4(0.0F), grain, mean);
}

template <Bond Layout>
struct Masonry {
    shader_masonry record;

    auto brick(const Material_field field, const float2 point) const -> Brick {
        const float2 grid = point / record.module;
        const float row = metal::floor(grid.y);
        const float offset = metal::fract(period_product(row, record.stagger));
        const auto running = [&](const float shift, const float width) -> Brick {
            const float2 unit = record.module * float2(width, 1.0F);
            const float x = point.x / unit.x - shift;
            return {(float2(metal::fract(x), metal::fract(grid.y)) - 0.5F) * unit, 0.5F * unit, float2(metal::floor(x), row), unit.x};
        };
        switch (Layout) {
        case Bond::running:
            return running(offset, 1.0F);
        case Bond::flemish: {
            const float run = grid.x / 1.5F - offset;
            const float along = metal::fract(run) * 1.5F;
            const float header = float(along >= 1.0F);
            const float2 half_size = 0.5F * record.module * float2(1.0F - 0.5F * header, 1.0F);
            return {float2(along - header, metal::fract(grid.y)) * record.module - half_size, half_size, float2(2.0F * metal::floor(run) + header, row), 0.5F * record.module.x};
        }
        case Bond::herringbone: {
            const float length = metal::max(2.0F, metal::round(record.module.x / record.module.y));
            const float2 square = point / record.module.y;
            const float2 site = metal::floor(square);
            const float phase = float(cell_index(site.x + site.y, 2U * uint(length)));
            const bool across = phase < length;
            const float2 advance = across ? float2(phase, 0.0F) : float2(0.0F, phase - length);
            const float2 half_size = 0.5F * record.module.y * (across ? float2(length, 1.0F) : float2(1.0F, length));
            return {(square - site + advance) * record.module.y - half_size, half_size, site - advance, record.module.y};
        }
        case Bond::patterned: {
            const auto course = field.items<shader_masonry_course>()[cell_index(row, record.courses)];
            return running(course.offset, course.brick_width);
        }
        }
    }

    auto faced(const Brick unit, const float2 span, const Surface_location at, const uint seed, const float2 direction, const bool mean) const -> metal::float3x4 {
        const float gap = 0.5F * record.mortar_width;
        const float4 laid = mean ? float4(0.5F) : white(0.0F, branch(seed, 1U));
        const float2 inset = gap + 0.5F * metal::min(gap, record.arris) * (laid.xy - 0.5F);
        const float2 extent = metal::max(unit.half_size - inset, 0.0F);
        const float radius = metal::min3(record.arris * (0.75F + 0.5F * laid.w), extent.x, extent.y);
        const Arris shape{extent, radius};
        const float2 share = safe_div(span, at.span().xy, float2(1.0F));
        const Surface_location site{
            float3(unit.local, at.point.z), mean ? float3(span.x, 0.0F, 0.0F) : float3(share * at.dx.xy, at.dx.z), mean ? float3(0.0F, span.y, 0.0F) : float3(share * at.dy.xy, at.dy.z)
        };
        const auto footprint = chart_footprint(site);
        const auto portion = footprint.clipped(site, -extent, extent);
        const float coverage = shape.coverage(footprint, portion.area);
        const auto joint = [&](const Chart_footprint window) { return record.mortar_crown != 0.0F ? mortar_tool(window, unit.half_size, gap, record.mortar_crown) : 0.0F; };
        const auto clay = [&] {
            const Rectangular_patch inside{portion.at.point.xy, portion.at.span().xy};
            const float2 axes = Layout == Bond::herringbone && unit.half_size.y > unit.half_size.x ? float2(-direction.y, direction.x) : direction;
            const auto frame = metal::transpose(rotation(axes));
            const float2 place = inside.local / unit.half_size;
            const float2 window = inside.span / unit.half_size;
            const float2 square = place * place + window * window / 12.0F;
            const float stretch = metal::max(record.face_stretch, 1.0F);
            const float thrown = 1.0F - 1.0F / stretch;
            const float2 scale = float2(stretch, 1.0F) * record.face_pitch;
            const float2 reach = safe_div(metal::abs(frame * portion.at.dx.xy) + metal::abs(frame * portion.at.dy.xy), scale);
            const float visible = mean || record.face_pitch <= 0.0F ? 0.0F : detail_weight(metal::max(reach.x, reach.y));
            const float2 tool_point = safe_div(frame * inside.local, scale);
            const float drag = visible > 0.0F ? visible * gradient_noise(tool_point, branch(seed, 2U)) : 0.0F;
            const float length = 3.0F * metal::max(record.module.x, record.module.y);
            const float batch = mean ? 0.5F : white(0.0F, seed).x;
            const float kiln = filtered_gradient((at.point.xy - record.origin) / length, planar_width(at) / length, branch(record.finish.seed, 3U));
            const float firing = metal::saturate(0.5F + 0.62F * (batch - 0.5F) + 0.34F * kiln);
            const float relief = record.face_relief;
            const float bow = laid.z - 0.5F + metal::dot(laid.xy - 0.5F, square - 1.0F / 3.0F) + (laid.w - 0.5F) * place.y;
            const float grain_pitch = 0.25F * record.face_pitch;
            const auto grains = chart_footprint(portion.at);
            const float4 grit = grain_pitch > 0.0F ? masonry_grit(grains / float2(grain_pitch), branch(seed, 4U), mean) : float4(0.0F);
            const float lip = radius > 0.0F ? shape.lip(inside, radius) : 0.0F;
            const float contact = (1.0F - thrown) * lip;
            const float tooling = relief * (0.20F + 0.55F * thrown) * (1.0F - 0.65F * contact);
            const float grit_relief = relief * (0.58F - 0.22F * thrown - 0.28F * contact);
            const float4 chip = shape.chips(inside, record.spall, 0.14F * grain_pitch, branch(seed, 5U), mean);
            const float fracture = coverage * chip.w;
            const float intact = coverage - fracture;
            const float tint = intact * firing + fracture * metal::mix(0.14F, 0.47F, batch);
            const float face = record.depth - radius * lip + relief * bow + grit_relief * grit.y + tooling * drag;
            const float height = coverage * (face - chip.y - joint(grains));
            const float marking = 1.0F + 0.20F * grit.x - 0.095F * contact + 0.12F * thrown * drag;
            const float4 pigment = (premultiply(record.light, coverage - tint) + premultiply(record.dark, tint)) * float4(float3(marking), 1.0F);
            const float rough = record.finish.surface.roughness + 0.1F * (0.5F - firing) + 0.12F * grit.w;
            const float2 phases = metal::saturate(float2(rough - 0.09F * contact, rough + 0.16F));
            const float2 drag_slope = safe_div(float2(tooling), scale);
            const float pore_slope = safe_div(grit_relief, grain_pitch);
            const float variance = (1.0F - visible * visible) * metal::length_squared(drag_slope) + 2.0F * grit.z * pore_slope * pore_slope + chip.x * (1.0F - chip.x);
            const float spread = metal::dot(float2(intact, fracture), roughness_variance(phases)) + coverage * variance;
            return metal::float3x4(float4(coverage, tint, fracture, height), pigment, float4(spread, intact * axial_moment(axes), 0.0F));
        };
        return (coverage > 0.0F ? clay() : metal::float3x4(0.0F)) + metal::float3x4(float4(0.0F, 0.0F, 0.0F, joint(footprint)), float4(0.0F), float4(0.0F));
    }

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const float2 point = at.point.xy - record.origin;
        const float2 span = at.span().xy;
        const float2 half_module = 0.5F * record.module;
        const float2 direction = bearing(record.face_angle);
        const Brick center = brick(field, point);
        const auto sample = [&](const Brick unit, const float2 window) { return faced(unit, window, at, hashed(lattice_split(unit.id).cell, field.finish.seed).x, direction, false); };
        const auto mean = [&](const float2 size, const float y, const float band, const bool transposed = false) {
            const float2 local(0.0F, y);
            const float2 window(2.0F * size.x, band);
            return faced({transposed ? local.yx : local, transposed ? size.yx : size, float2(0.0F), size.x}, transposed ? window.yx : window, at, field.finish.seed, direction, true);
        };
        const auto herringbone_mean = [&](const Brick unit, const float level, const float band, const bool transposed) {
            const float step = record.module.y;
            const float half_step = 0.5F * step;
            const float length = metal::max(unit.half_size.x, unit.half_size.y);
            const float2 cross(length, half_step);
            const float local = (metal::fract(level / step) - 0.5F) * step;
            const float across = length - half_step;
            const float middle = 2.0F * metal::fdim(length, step);
            const auto vertical = mean(cross.yx, local - across, band, transposed) + mean(cross.yx, local + across, band, transposed);
            const auto inner = middle > 0.0F ? (middle / step) * mean(cross.yx, 0.0F, middle, transposed) : metal::float3x4(0.0F);
            return 0.5F * (mean(cross, local, band, transposed) + (vertical + inner) * (half_step / length));
        };
        const auto course_mean = [&](const Brick unit, const float y, const float band, const float level) {
            switch (Layout) {
            case Bond::flemish:
                return (2.0F * mean(half_module, y, band) + mean(half_module * float2(0.5F, 1.0F), y, band)) * (1.0F / 3.0F);
            case Bond::herringbone:
                return herringbone_mean(unit, level, band, false);
            case Bond::running:
            case Bond::patterned:
                return mean(unit.half_size, y, band);
            }
        };
        const auto row = [&](const float y, const float band, const bool mean_stock) {
            const Brick first = brick(field, float2(point.x, y));
            const auto face = [&](const float x, const float width) {
                const Brick unit = brick(field, float2(x, y));
                const float2 window(width, band);
                return mean_stock ? faced(unit, window, at, field.finish.seed, direction, true) : sample(unit, window);
            };
            const auto average = [&] { return course_mean(first, first.local.y, band, y); };
            return periodic_cells(point.x, span.x, first.local.x + first.half_size.x, first.minimum_run, face, average);
        };
        const auto averaged = [&] {
            const auto mean_laid = [&] {
                const float rows = span.y / record.module.y;
                const float start = point.y / record.module.y - 0.5F * rows;
                const float first = metal::floor(start);
                const float offset = start - first;
                const float covered = metal::ceil(rows + offset);
                const float tolerance = metal::max3(span.x, record.mortar_width, center.minimum_run * metal::sqrt(FLT_EPSILON));
                const uint search = uint(metal::min(covered, metal::ceil(center.minimum_run / tolerance)));
                const auto period = [&](const uint i, const uint previous) {
                    const float phase = float(i) * (record.stagger - metal::rint(record.stagger));
                    return metal::select(previous, i, metal::abs(phase - metal::rint(phase)) <= metal::abs(phase) * FLT_EPSILON);
                };
                const uint repeat = Layout == Bond::patterned ? record.courses : fold(1U, search + 1U, 1U, 0U, period, [](const uint result) { return result == 0U; });
                const auto courses = [&] {
                    const uint count = repeat > 0U ? uint(metal::min(float(repeat), covered)) : search;
                    const float cycles = metal::floor(rows / float(count));
                    const float end = offset + metal::fmod(rows, float(count));
                    const auto course = [&](const uint i, const metal::float3x4 sum) {
                        const float width = cycles + metal::saturate(end - float(i)) + metal::saturate(end - float(i + count)) - offset * float(i == 0U);
                        return sum + width * row((first + float(i) + 0.5F) * record.module.y, record.module.y, true);
                    };
                    return fold(0U, count, 1U, metal::float3x4(0.0F), course) * (1.0F / rows);
                };
                return repeat > 0U || float(search) >= covered ? courses() : course_mean(center, 0.0F, record.module.y, half_module.y);
            };
            const auto mean_columns = [&] {
                return periodic_cells(
                    point.x,
                    span.x,
                    point.x,
                    record.module.y,
                    [&](const float x, const float width) { return herringbone_mean(center, x, width, true); },
                    [&] { return herringbone_mean(center, half_module.y, record.module.y, true); });
            };
            const bool full_course = Layout != Bond::patterned && detail_weight(0.25F * span.x / center.minimum_run) == 0.0F;
            return Layout == Bond::herringbone ? mean_columns() : full_course ? course_mean(center, 0.0F, record.module.y, half_module.y) : mean_laid();
        };
        const float2 period(center.minimum_run, record.module.y);
        const bool on_unit = metal::all((metal::abs(center.local) + 0.5F * span <= center.half_size) & (span <= period));
        const auto course = [&](const float y, const float height) { return row(y, height, false); };
        const auto laid = on_unit ? sample(center, span) : periodic_cells(point.y, span.y, point.y, record.module.y, course, averaged);
        const float4 face = laid[0];
        const float mortar = metal::saturate(1.0F - face.x);
        const float sand = metal::min(0.002F, 0.28F * record.mortar_width);
        const Chart_footprint grains{point, at.dx.xy, at.dy.xy};
        const float4 grit = sand > 0.0F && mortar > 0.0F ? masonry_grit(grains / float2(sand), branch(field.finish.seed, 6U)) : float4(0.0F);
        const float mortar_rough = metal::saturate(record.mortar_roughness + 0.08F * grit.w);
        constexpr float grain_slope = 0.25F;
        const float spread = laid[2].x + mortar * (roughness_variance(mortar_rough) + 2.0F * grit.z * grain_slope * grain_slope);
        const float4 color = unpremultiply(laid[1] + premultiply(record.mortar, mortar) * float4(float3(1.0F + 0.3F * grit.x), 1.0F));
        const float height = face.w + mortar * grit.y * sand * grain_slope;
        return field.built(color, height, variance_roughness(spread))
            .marked(float4(face.x,
                record.arris + record.spall * safe_div(face.z, face.x),
                safe_div(face.y, face.x, 0.5F),
                detail_weight(0.25F * span.y / record.module.y) * detail_weight(0.25F * span.x / center.minimum_run)))
            .oriented(laid[2].yz)
            .identified(hashed(lattice_split(center.id).cell, field.finish.seed).x);
    }
};

#endif
