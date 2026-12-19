#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/materials/grains.h"

struct Masonry_patch {
    float2 local;
    float2 span;

    auto clipped(const float2 extent) const -> Masonry_patch {
        const float2 lower = metal::clamp(local - 0.5F * span, -extent, extent);
        const float2 upper = metal::clamp(local + 0.5F * span, -extent, extent);
        return {0.5F * (lower + upper), upper - lower};
    }

    auto share(const float2 extent) const -> float2 { return safe_div(clipped(extent).span, span, float2(metal::abs(local) <= extent)); }
};

template <typename Sample>
static inline auto masonry_split(const float center, const float span, const float boundary, const float period, const Sample sample) {
    const float lower = center - 0.5F * span;
    const float first = metal::clamp(boundary - lower, 0.0F, span);
    const float whole = period * metal::floor(safe_div(span - first, period));
    const float last = metal::max(span - first - whole, 0.0F);
    const auto empty = decltype(sample(center, span))(0.0F);
    const float head = safe_div(first, span, 1.0F);
    const auto left = head > 0.0F ? sample(lower + 0.5F * first, first) * head : empty;
    const auto middle = whole > 0.0F ? sample(boundary + 0.5F * period, period) * (whole / span) : empty;
    const auto right = last > 0.0F ? sample(center + 0.5F * (first + whole), last) * (last / span) : empty;
    return left + middle + right;
}

struct Arris {
    float2 extent;
    float radius;

    auto border(const float2 local) const -> float { return rounded_box(local, extent, radius); }

    auto coverage(const Masonry_patch patch) const -> float {
        const float2 fill = patch.share(extent);
        const float2 strips = fill - patch.share(extent - radius);
        const float rectangle = fill.x * fill.y;
        const float corners = strips.x * strips.y;
        const float width = metal::max(patch.span.x, patch.span.y);
        const float cut = metal::clamp(rectangle - field_coverage(border(patch.local), width), 0.0F, corners);
        return float(metal::all(extent > 0.0F)) * (rectangle - metal::mix((1.0F - M_PI_F / 4.0F) * corners, cut, detail_weight(safe_div(width, radius))));
    }

    auto lip(const Masonry_patch inside, const float reach) const -> float {
        const float2 width = inside.span / reach;
        const float2 outer = metal::max(extent - 0.5F * inside.span, 0.0F);
        const float2 mean = safe_div(1.0F - metal::fast::exp(-width), width, float2(1.0F));
        const float2 stable = metal::select(mean, 1.0F - width * (0.5F - width / 6.0F), width < 0.01F);
        const float2 sides = stable * (metal::fast::exp(-(outer - inside.local) / reach) + metal::fast::exp(-(outer + inside.local) / reach)) - metal::fast::exp(-2.0F * extent / reach);
        const float2 flat = metal::saturate(sides);
        const float rounded = metal::fast::exp(metal::min(border(inside.local), 0.0F) / reach);
        return metal::mix(flat.x + flat.y * (1.0F - flat.x), rounded, detail_weight(safe_div(metal::max(inside.span.x, inside.span.y), radius)) * float(radius > 0.0F));
    }

    auto chips(const Masonry_patch inside, const float reach, const float skin, const uint seed, const float slope = 0.0F) const -> float4 {
        const float size = metal::min(reach, 0.5F * metal::min(extent.x, extent.y));
        const float2 nearest = extent - metal::abs(inside.local) - 0.5F * inside.span;
        const auto eroded = [&] {
            constexpr float incidence = 0.25F;
            constexpr float pitch = 4.0F;
            const float2 window = inside.span / size;
            const float2 point = inside.local / size;
            const float2 edge = extent / size;
            const float coat = skin / size;
            const float detail = detail_weight(metal::max(window.x, window.y) / pitch);
            const auto sharp = [&] {
                const auto cut = [&](const float2 local, const float2 span, const float lip, const uint axis) {
                    const float lane = local.y / pitch;
                    const float4 mark = white(lane, branch(seed, 2U * axis + uint(local.x < 0.0F)));
                    const float inset = metal::max(lip - metal::abs(local.x), 0.0F);
                    const float skew = mark.w - 0.5F;
                    const float tangent = (metal::fract(lane) - 0.5F) * pitch - (mark.y - 0.5F) + skew * inset;
                    const float apex = 0.5F + 0.5F * mark.z - inset - metal::abs(tangent);
                    const float band = (1.0F + metal::abs(skew)) * span.x + span.y;
                    const auto loss = [](const float depth, const float width) {
                        const float cap = metal::clamp(depth + 0.5F * width, 0.0F, width);
                        return metal::max(depth - 0.5F * width, 0.0F) + 0.5F * cap * safe_div(cap, width);
                    };
                    const float exposed = apex - coat - slope * inset;
                    const float exposed_band = band + slope * span.x;
                    return float4(field_coverage(-apex, band), loss(apex, band), loss(exposed, exposed_band), field_coverage(-exposed, exposed_band)) * float(mark.x < incidence);
                };
                return metal::max(cut(point, window, edge.x, 0U), cut(point.yx, window.yx, edge.y, 1U));
            };
            const auto softened = [&] {
                const float4 distance = float4(edge - point, edge + point);
                const auto moment = [&](const float threshold, const float rate, const bool volume) {
                    const float4 width = rate * float4(window, window);
                    const auto power = [&](const float4 x) { return volume ? x * x * x : x * x; };
                    const auto primitive = [&](const float4 x) {
                        const float4 high = metal::max(x, 0.0F);
                        const float4 low = metal::max(x - 0.5F, 0.0F);
                        return (high * power(high) - low * power(low)) / (volume ? 4.0F : 3.0F);
                    };
                    const float4 center = (1.0F - threshold) - rate * distance;
                    const float4 value = power(metal::max(center, 0.0F)) - power(metal::max(center - 0.5F, 0.0F));
                    const float4 filtered = safe_div(primitive(center + 0.5F * width) - primitive(center - 0.5F * width), width, value);
                    return metal::dot(metal::select(filtered, value, width < 0.002F), float4(volume ? 2.0F / 3.0F : 2.0F));
                };
                return incidence / pitch * float4(moment(0.0F, 1.0F, false), moment(0.0F, 1.0F, true), moment(coat, 1.0F + slope, true), moment(coat, 1.0F + slope, false));
            };
            const float4 near = detail > 0.0F ? sharp() : float4(0.0F);
            const float4 far = detail < 1.0F ? softened() : float4(0.0F);
            return metal::mix(far, near, detail) * float4(1.0F, size, size, 1.0F);
        };
        return size > 0.0F && metal::min(nearest.x, nearest.y) < size ? eroded() : float4(0.0F);
    }
};

static inline auto mortar_tool(const Masonry_patch patch, const float2 half_size, const float gap, const float crown) -> float {
    const float draw = metal::min(metal::abs(crown), gap);
    const float bend = safe_div(draw * draw, gap * gap + draw * draw);
    const auto distance = [&](const float2 x) { return metal::saturate(safe_div(half_size - metal::abs(x), float2(gap), float2(1.0F))); };
    const auto primitive = [&](const float2 t) { return t * (1.0F - t * t * ((1.0F - bend) / 3.0F + bend / 5.0F * t * t)); };
    const auto integral = [&](const float2 x) { return x - gap * metal::sign(x) * (primitive(distance(float2(0.0F))) - primitive(distance(x))); };
    const float2 q = distance(patch.local);
    const float2 profile = q * q * (1.0F - bend * (1.0F - q * q));
    const float2 filtered = safe_div(integral(patch.local + 0.5F * patch.span) - integral(patch.local - 0.5F * patch.span), patch.span, profile);
    const float2 sides = metal::saturate(metal::select(filtered, profile, patch.span <= 0x1p-10F * half_size));
    return crown * (1.0F - sides.x * sides.y);
}

static inline auto mix_joint_roughness(const float face, const float mortar, const float exposed) -> float {
    return metal::fast::sqrt(metal::mix(face * face, mortar * mortar, metal::saturate(exposed)));
}

enum class Bond : uint { running, flemish, herringbone, patterned };

static inline auto masonry_grit(const float2 point, const float aperture, const uint seed) -> float4 {
    constexpr float2 sizes(0.10F, 0.34F);
    const float area = M_PI_F * uniform_mean_square(sizes);
    const auto grain = [&](const float2 cell, const float2 local) {
        const float4 mark = white(cell, seed);
        const float radius = metal::mix(sizes.x, sizes.y, mark.z);
        const float2 center = radius + (1.0F - 2.0F * radius) * mark.xy;
        const float3 bowl = disc_bowl(local - center, radius, aperture);
        const bool pore = mark.w < 0.5F;
        const float polarity = metal::select(1.0F, -1.0F, pore);
        return float4(polarity * bowl.y * float2(1.0F, radius), bowl.z, float(pore) * bowl.x);
    };
    return disc_population(point, aperture, float4(0.0F, 0.0F, area, 0.5F * area), grain);
}

template <typename Sample, typename Average>
static inline auto masonry_filter(const float center, const float span, const float edge, const float step, const Sample sample, const Average average) -> metal::float3x4 {
    const float resolved = detail_weight(0.25F * span / step);
    const auto integral = [&] {
        const float lower = center - 0.5F * span;
        const float upper = center + 0.5F * span;
        const float2 cells = metal::floor((float2(lower, upper) - edge) / step);
        const auto segment = [&](const uint i, const metal::float3x4 sum) {
            const float start = edge + (cells.x + float(i)) * step;
            const float left = metal::clamp(start, lower, upper);
            const float right = metal::clamp(start + step, left, upper);
            const float weight = safe_div(right - left, span, 1.0F);
            return weight > 0.0F ? sum + weight * sample(0.5F * (left + right), right - left) : sum;
        };
        return fold(0U, 1U + uint(cells.y - cells.x), 1U, metal::float3x4(0.0F), segment);
    };
    const auto near = resolved > 0.0F ? resolved * integral() : metal::float3x4(0.0F);
    return resolved < 1.0F ? near + (1.0F - resolved) * average() : near;
}

struct Brick {
    float2 local;
    float2 half_size;
    float2 id;
    float minimum_run;
};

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
        const float4 fired = mean ? float4(0.5F) : white(0.0F, seed);
        const float4 laid = mean ? float4(0.5F) : white(0.0F, branch(seed, 1U));
        const float2 inset = gap + 0.5F * metal::min(gap, record.arris) * (laid.xy - 0.5F);
        const float2 extent = metal::max(unit.half_size - inset, 0.0F);
        const float radius = metal::min(record.arris * (0.5F + laid.w), metal::min(extent.x, extent.y));
        const Arris shape{extent, radius};
        const Masonry_patch patch{unit.local, span};
        const float coverage = shape.coverage(patch);
        const auto joint = [&](const Masonry_patch window) { return record.mortar_crown != 0.0F ? mortar_tool(window, unit.half_size, gap, record.mortar_crown) : 0.0F; };
        const auto clay = [&] {
            const auto inside = patch.clipped(extent);
            const float2 axes = Layout == Bond::herringbone && unit.half_size.y > unit.half_size.x ? float2(-direction.y, direction.x) : direction;
            const auto frame = metal::transpose(rotation(axes));
            const float2 place = inside.local / unit.half_size;
            const float2 window = inside.span / unit.half_size;
            const float2 square = place * place + window * window / 12.0F;
            const float2 stretch = float2(metal::max(record.face_stretch, 1.0F), 1.0F);
            const float2 pitch = record.face_pitch * stretch;
            const float2 reach = safe_div(metal::abs(frame * at.dx.xy) + metal::abs(frame * at.dy.xy), pitch);
            const float visible = mean || record.face_pitch <= 0.0F ? 0.0F : detail_weight(metal::max(reach.x, reach.y));
            const float drag = visible > 0.0F ? visible * gradient_noise((frame * inside.local) / pitch, branch(seed, 2U)) : 0.0F;
            const float stock = 2.0F * metal::min(unit.half_size.x, unit.half_size.y);
            const float flash = mean ? 0.0F : filtered_gradient(inside.local / stock, planar_width(at) / stock, branch(seed, 3U));
            const float bias = metal::dot(fired.yz - 0.5F, place);
            const float firing = metal::saturate(fired.x + fired.x * (1.0F - fired.x) * (bias + 2.0F * flash));
            const float relief = record.face_relief;
            const float bow = laid.z - 0.5F + metal::dot(laid.xy - 0.5F, square - 1.0F / 3.0F) + (laid.w - 0.5F) * place.y;
            const float grain_pitch = 0.25F * record.face_pitch;
            const float aperture = metal::sqrt((metal::length_squared(at.dx.xy) + metal::length_squared(at.dy.xy)) / 6.0F);
            const float4 grit = grain_pitch > 0.0F ? masonry_grit(inside.local / grain_pitch, mean ? 1.0F : aperture / grain_pitch, branch(seed, 4U)) : float4(0.0F);
            const float lip = radius > 0.0F ? shape.lip(inside, radius) : 0.0F;
            const float bevel = metal::min(record.depth, radius);
            const float face = record.depth - bevel * lip + relief * (bow + 0.5F * drag + grit.y);
            const float shoulder = metal::max(face - bevel * (1.0F - lip), 0.0F);
            const float margin = metal::min(shape.border(inside.local), 0.0F);
            const float bed = joint(inside) + margin;
            const float above_bed = metal::max(face - bed, 0.0F);
            const float4 chip = shape.chips(inside, record.spall, shoulder, branch(seed, 5U), 1.0F + safe_div(bevel, radius));
            const float exposed = coverage * float(face >= bed);
            const float intact = exposed * (1.0F - metal::saturate(chip.x));
            const float fracture = exposed * metal::saturate(chip.x - chip.w);
            const float fill = intact + fracture;
            const float tint = intact * firing + fracture * 0.5F * firing;
            const float height = coverage * (margin + metal::max(above_bed - metal::max(chip.y - chip.z, 0.0F), 0.0F));
            const float4 pigment = ((fill - tint) * record.light + tint * record.dark) * float4(float3(1.0F + 0.24F * grit.x), 1.0F);
            const float rough = record.finish.roughness + 0.1F * (0.5F - firing) + 0.12F * grit.w;
            const float2 phases = metal::saturate(float2(rough, rough + 0.16F));
            const float2 drag_slope = safe_div(float2(0.5F * relief), pitch);
            const float pore_slope = safe_div(relief, grain_pitch);
            const float variance = (1.0F - visible * visible) * metal::length_squared(drag_slope) + 2.0F * grit.z * pore_slope * pore_slope;
            const float2 alpha = phases * phases;
            const float spread = metal::dot(float2(intact, fracture), alpha * alpha) + fill * variance;
            return metal::float3x4(float4(fill, tint, fracture, height), pigment, float4(spread, fill * axial_moment(axes), 0.0F));
        };
        return (coverage > 0.0F ? clay() : metal::float3x4(0.0F)) + metal::float3x4(float4(0.0F, 0.0F, 0.0F, joint(patch)), float4(0.0F), float4(0.0F));
    }

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const float2 point = at.point.xy - record.origin;
        const float2 span = planar_span(at);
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
            const float across = (length - half_step);
            const float middle = metal::max(0.0F, 2.0F * (length - step));
            const auto vertical = mean(cross.yx, local - across, band, transposed) + mean(cross.yx, local + across, band, transposed);
            const auto inner = metal::max(0.0F, middle / step) * mean(cross.yx, 0.0F, middle, transposed);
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
            return masonry_filter(point.x, span.x, point.x - first.local.x - first.half_size.x, first.minimum_run, face, average);
        };
        const auto averaged = [&] {
            const auto course = [&](const uint i, const metal::float3x4 total) { return total + row((float(i) + 0.5F) * record.module.y, record.module.y, true); };
            const auto period = [&](const uint i, const uint previous) {
                const float phase = float(i) * record.stagger;
                return metal::select(previous, i, metal::abs(phase - metal::rint(phase)) <= metal::abs(phase) * FLT_EPSILON);
            };
            const uint count = Layout == Bond::patterned ? record.courses : fold(1U, 9U, 1U, 0U, period, [](const uint result) { return result == 0U; });
            const auto mean_laid = [&] { return fold(0U, count, 1U, metal::float3x4(0.0F), course) * (1.0F / float(count)); };
            const auto mean_columns = [&] {
                return masonry_filter(
                    point.x,
                    span.x,
                    0.0F,
                    record.module.y,
                    [&](const float x, const float width) { return herringbone_mean(center, x, width, true); },
                    [&] { return herringbone_mean(center, half_module.y, record.module.y, true); });
            };
            return Layout == Bond::herringbone ? mean_columns() : count > 0U ? mean_laid() : course_mean(center, 0.0F, record.module.y, half_module.y);
        };
        const float2 period(center.minimum_run, record.module.y);
        const bool on_unit = metal::all((metal::abs(center.local) + 0.5F * span <= center.half_size) & (span <= period));
        const auto course = [&](const float y, const float height) { return row(y, height, false); };
        const auto laid = on_unit ? sample(center, span) : masonry_filter(point.y, span.y, 0.0F, record.module.y, course, averaged);
        const float4 face = laid[0];
        const float mortar = metal::saturate(1.0F - face.x);
        const float sand = 0.125F * record.mortar_width;
        const float aperture = metal::sqrt((metal::length_squared(at.dx.xy) + metal::length_squared(at.dy.xy)) / 6.0F);
        const float4 grit = sand > 0.0F && mortar > 0.0F ? masonry_grit(point / sand, aperture / sand, branch(field.finish.seed, 6U)) : float4(0.0F);
        const float mortar_rough = metal::saturate(record.mortar_roughness + 0.08F * grit.w);
        const float mortar_alpha = mortar_rough * mortar_rough;
        const float alpha = laid[2].x + mortar * (mortar_alpha * mortar_alpha + 2.0F * grit.z * record.mortar_roughness * record.mortar_roughness);
        const float4 color = laid[1] + mortar * record.mortar * float4(float3(1.0F + 0.3F * grit.x), 1.0F);
        const float height = face.w + mortar * grit.y * sand * record.mortar_roughness;
        return field.built(color,
            height,
            metal::sqrt(metal::sqrt(alpha)),
            float4(face.x,
                record.arris + record.spall * safe_div(face.z, face.x),
                safe_div(face.y, face.x, 0.5F),
                detail_weight(0.25F * span.y / record.module.y) * detail_weight(0.25F * span.x / center.minimum_run)),
            laid[2].yz);
    }
};

struct Ceramic {
    shader_ceramic record;

    struct Fissure {
        float2 normal;
        float gap;
        float incidence;
    };

    struct Network {
        Fissure wall;
        Fissure chord;
        Fissure tip;
    };

    struct Fracture {
        float mouth;
        float stain;
        float recession;
        float bare;
        float clay;
        float variance;

        auto joined(const Fracture later) const -> Fracture {
            const float open = 1.0F - mouth;
            return {
                mouth + open * later.mouth,
                stain + (1.0F - stain) * later.stain,
                recession + open * later.recession,
                bare + open * later.bare,
                clay + open * later.clay,
                variance + open * later.variance
            };
        }
    };

    auto cracks(const uint seed, const Masonry_patch patch, const Surface_location at, const float thickness, const float kiln) const -> Fracture {
        const float drive = metal::saturate(record.crackle * metal::mix(0.76F, 1.24F, kiln));
        const float pitch = record.crackle_scale * metal::exp2(1.4F * (1.0F - drive));
        const float footprint = planar_width(at);
        const float3 resolved = 1.0F - metal::smoothstep(float3(0.25F), float3(1.0F), float3(1.0F, 1.6F, 2.4F) * footprint / pitch);
        const float2 share = safe_div(patch.span, planar_span(at), float2(1.0F));
        const auto band = [&](const float2 n) { return metal::abs(metal::dot(n, share * at.dx.xy)) + metal::abs(metal::dot(n, share * at.dy.xy)); };
        const auto network = [&] {
            constexpr float jitter = 0.65F;
            constexpr float2 shift((1.0F - jitter) * 0.5F);
            const float2 point = patch.local / pitch;
            const float4 warp_x = gradient_noise_slope(float3(point, 0.0F), branch(seed, 1U));
            const float4 warp_y = gradient_noise_slope(float3(point, 0.0F), branch(seed, 2U));
            const float2 warped = point + 0.23F * float2(warp_x.w, warp_y.w) - shift;
            const float2 center = cell_ranked(warped, 2.0F, jitter, seed, [](const Noise_sample first, const Noise_sample) { return first.site.xy; });
            const auto lattice = lattice_split(center);
            const float2 local = warped - center;
            const float4 mark = unit_draws(lattice.cell, branch(seed, 3U));
            const float2 normal = bearing(2.0F * M_PI_F * mark.x);
            const float2 tangent(-normal.y, normal.x);
            const float2 origin = (mark.y - 0.5F) * (1.0F - jitter) * normal;
            struct Cell {
                float2 normal;
                float gap;
                float2 range;
            };
            const auto boundary = [&](const Cell held, const float4 step) {
                const float2 delta = cell_site(lattice.cell, step, 2, jitter, seed).xy - lattice.local.xy;
                const float radius = 0.5F * metal::length(delta);
                const float2 n = safe_normalize(delta);
                const float gap = metal::select(FLT_MAX, radius - metal::dot(local, n), metal::any(step.xy != 0.0F));
                const float along = metal::dot(n, tangent);
                const float cut = safe_div(radius - metal::dot(origin, n), along);
                const float2 range(metal::select(held.range.x, metal::max(held.range.x, cut), along < 0.0F), metal::select(held.range.y, metal::min(held.range.y, cut), along > 0.0F));
                return Cell{metal::select(held.normal, n, gap < held.gap), metal::min(held.gap, gap), range};
            };
            const Cell cell = lattice_fold<5>(Cell{float2(0.0F), FLT_MAX, float2(-2.0F, 2.0F)}, 2, boundary, [](const Cell value) { return value; });
            const auto plane = [&](const float2 n, const float gap, const float incidence) {
                const float2 g = n + 0.23F * (n.x * warp_x.xy + n.y * warp_y.xy);
                const float inverse = metal::fast::rsqrt(metal::length_squared(g) + FLT_MIN);
                return Fissure{g * inverse, gap * pitch * inverse, incidence};
            };
            const auto wall = plane(cell.normal, cell.gap, 1.0F);
            const float length = cell.range.y - cell.range.x;
            const float strain = drive * metal::min(length, 1.0F);
            const float growth = metal::smoothstep(0.42F, 0.62F, strain + 0.36F * (mark.z - 0.5F));
            const auto chord = plane(normal, metal::dot(local - origin, normal), growth);
            const float side = metal::copysign(1.0F, mark.w - 0.5F);
            const float2 junction = origin + tangent * metal::mix(cell.range.x, cell.range.y, 0.2F + 0.6F * metal::fract(2.0F * mark.w));
            const float2 cross = safe_normalize(tangent + (mark.z - 0.5F) * 0.65F * normal);
            const float bounded = field_coverage(-side * chord.gap, band(chord.normal));
            const float late = growth * metal::smoothstep(0.62F, 0.92F, strain) * bounded;
            return Network{wall, chord, plane(cross, metal::dot(local - junction, cross), late)};
        };
        const auto geometry = resolved.x > 0.0F ? network() : Network{};
        const auto stroke = [&](const Fissure trace, const float width, const float depth, const float density, const float visible, const float uptake) {
            const float window = band(trace.normal);
            const float half_width = 0.5F * width;
            const float distance = metal::abs(trace.gap);
            const float optical = width * (1.0F + uptake);
            const float clearing = metal::saturate(1.0F - safe_div(thickness, depth, 1.0F));
            const auto coverage = [&](const float aperture) { return metal::mix(metal::saturate(density * aperture / pitch), trace.incidence * field_stroke(distance, aperture, window), visible); };
            const auto recess = [&](const float radius, const float bottom) {
                const auto falloff = [&](const float x) { return metal::saturate(1.0F - metal::abs(safe_div(x, radius, 1.0F))); };
                const auto integral = [&](const float x) {
                    const float u = metal::clamp(safe_div(x, radius), -1.0F, 1.0F);
                    return radius * u * (1.0F - 0.5F * metal::abs(u));
                };
                const float a = distance - 0.5F * window;
                const float b = distance + 0.5F * window;
                const bool filtered = window > 0x1p-10F * radius;
                const float integrated = filtered ? safe_div(integral(b) - integral(a), window) : falloff(distance);
                const float gradient = filtered ? safe_div(falloff(b) - falloff(a), window) : safe_div(-float(distance < radius), radius);
                return bottom * float2(metal::mix(metal::saturate(density * radius / pitch), trace.incidence * integrated, visible), visible * trace.incidence * gradient);
            };
            const float mouth = coverage(width);
            const float slope = safe_div(depth, half_width);
            const float2 top = recess(half_width, depth);
            return Fracture{
                mouth, uptake * coverage(optical), top.x, coverage(width * clearing), recess(half_width * clearing, depth * clearing).x, metal::max(mouth * slope * slope - top.y * top.y, 0.0F)
            };
        };
        const float width = record.crackle_width;
        const float depth = record.crackle_depth;
        const float first = metal::smoothstep(0.0F, 0.24F, drive);
        const float second = metal::smoothstep(0.35F, 0.78F, drive);
        const float third = metal::smoothstep(0.62F, 0.96F, drive);
        const auto older = stroke(geometry.wall, width, depth, 2.0F, resolved.x, metal::mix(0.22F, 0.58F, kiln));
        const auto younger = stroke(geometry.chord, 0.61F * width, 0.55F * depth, second, resolved.y, 0.24F);
        const auto latest = stroke(geometry.tip, 0.38F * width, 0.28F * depth, 0.55F * third, resolved.z, 0.12F);
        const auto formed = older.joined(younger).joined(latest);
        return {first * formed.mouth, first * formed.stain, first * formed.recession, first * formed.bare, first * formed.clay, first * formed.variance};
    }

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const float2 span = planar_span(at);
        const float2 period = span / record.tile;
        const float2 phase = at.point.xy / record.tile;
        const float2 extent = metal::max(0.5F * record.tile - record.joint, 0.0F);
        const float short_side = metal::min(record.tile.x, record.tile.y);
        const Arris shape{extent, metal::min(record.arris, metal::min(extent.x, extent.y))};
        const auto shoulder = [&](const Masonry_patch patch) { return shape.radius > 0.0F ? shape.lip(patch, shape.radius) : 0.0F; };
        const auto meniscus = [&](const Masonry_patch patch, const float edge) {
            const auto pooled = [&] {
                const float drain = 0.5F * record.pool_reach;
                const float convex = shape.radius <= drain ? edge : shape.lip(patch, drain);
                return metal::max(shape.lip(patch, record.pool_reach) - convex, 0.0F);
            };
            return record.pooling > 0.0F && record.pool_reach > 0.0F ? pooled() : 0.0F;
        };
        const Masonry_patch whole{float2(0.0F), 2.0F * extent};
        const float mean_edge = shoulder(whole);
        const float mean_pool = meniscus(whole, mean_edge);
        const float footprint = planar_width(at);
        const float resolved = detail_weight(footprint / short_side);
        const float grain_pitch = metal::max(3.0F * record.glaze_thickness, 0.35F * record.spall);
        const float grain_weight = detail_weight(safe_div(footprint, grain_pitch));
        const bool glazed = record.glaze_thickness > 0.0F;
        const auto optical = [&](const float depth) { return metal::fast::exp(-metal::max(record.absorption.rgb, 0.0F) * safe_div(depth, record.glaze_thickness)); };
        const auto sample = [&](const float2 point, const float2 window) {
            const float2 tile = point / record.tile;
            const Masonry_patch patch{(metal::fract(tile) - 0.5F) * record.tile, window};
            const float fill = shape.coverage(patch);
            const auto enamel = [&] {
                const auto inside = patch.clipped(extent);
                const uint seed = hashed(lattice_split(tile).cell, field.finish.seed).x;
                const float4 kiln = metal::mix(float4(0.5F), unit_draws(lattice_split(tile).cell, branch(field.finish.seed, 1U)), resolved);
                const float2 local = safe_div(inside.local, extent);
                const float2 reach = safe_div(inside.span, extent);
                const float edge = shoulder(inside);
                const float receive = meniscus(inside, edge);
                const float flow = metal::dot(kiln.yz - 0.5F, local);
                const float pool = receive * (1.0F + (1.0F - receive) * flow);
                const float deposit = 1.0F + (kiln.x - 0.5F) * 0.34F + 0.44F * (mean_edge - edge);
                const float thickness = record.glaze_thickness * metal::max(deposit + record.pooling * (pool - mean_pool), 0.0F);
                const float4 chip = shape.chips(inside, record.spall, thickness, branch(seed, 4U));
                const float chipped = metal::saturate(chip.x);
                const float unchipped = 1.0F - chipped;
                const auto crack = glazed && record.crackle > 0.0F && record.crackle_width > 0.0F ? cracks(seed, inside, at, thickness, kiln.w) : Fracture{};
                const float retained = float(thickness > 0.0F);
                const float exposed_chip = metal::clamp(chip.w, 0.0F, chipped);
                const float film_in_chip = metal::max(chipped * thickness - (chip.y - chip.z), 0.0F);
                const float film_in_crack = metal::max(crack.mouth * thickness - (crack.recession - crack.clay), 0.0F);
                const float flat = retained * unchipped * (1.0F - crack.mouth);
                const float worn = retained * (chipped - exposed_chip);
                const float fractured = retained * metal::max(crack.mouth - crack.bare, 0.0F);
                const float covered = flat + worn + unchipped * fractured;
                const float exposed = 1.0F - covered;
                const float3 transmission = flat * optical(thickness) + worn * optical(safe_div(film_in_chip, worn)) + unchipped * fractured * optical(safe_div(film_in_crack, fractured));
                const float grain = grain_pitch > 0.0F && grain_weight > 0.0F ? grain_weight * gradient_noise(inside.local / grain_pitch, branch(seed, 5U)) : 0.0F;
                const float temper = (kiln.z - 0.5F) * 0.24F + 0.21F * grain;
                const float3 paste = record.body.rgb * (1.0F + temper);
                const float3 glass = record.glaze.rgb * transmission * (1.0F + 0.5F * temper);
                const float stain = unchipped * crack.stain;
                const float stained_body = metal::min(retained * unchipped * crack.bare, stain);
                const float3 pigment = metal::mix(glass, metal::min(glass * 0.43F, covered * paste), stain) + (exposed - 0.57F * stained_body) * paste;
                const float bow = metal::dot(local, local) + metal::dot(reach, reach) / 12.0F - 2.0F / 3.0F;
                const float crown = (kiln.y - 0.5F) * bow * metal::min(0.08F * record.depth, 0.006F * short_side);
                const float base = record.depth + crown - metal::min(record.depth, shape.radius) * edge - chip.z - unchipped * crack.clay;
                const float slope = safe_div(metal::min(0.06F * grain_pitch, 0.12F * record.depth), grain_pitch);
                const float clay_relief = slope * grain_pitch * grain;
                const float film = flat * thickness + film_in_chip + unchipped * film_in_crack;
                const float body = base + clay_relief;
                const float surface = base + film + clay_relief * (exposed + covered * safe_div(grain_pitch, grain_pitch + 6.0F * thickness));
                const float coat_share = metal::max(covered - 0.24F * unchipped * fractured, 0.0F);
                const float wear = metal::saturate(worn + edge * safe_div(record.spall, record.spall + shape.radius)) * 0.2F;
                const float sheen = metal::saturate(record.glaze_roughness * (1.0F - 0.32F * metal::saturate(record.pooling * pool)) + wear);
                const float alpha = sheen * sheen;
                const float spread = coat_share * alpha * alpha + unchipped * crack.variance;
                const float clay_spread = (1.0F - grain_weight * grain_weight) * slope * slope;
                return metal::float3x4(
                    float4(1.0F, pool, unchipped * crack.mouth, coat_share), float4(body, surface, spread, clay_spread), float4(pigment, covered * record.glaze.a + exposed * record.body.a));
            };
            return fill > 0.0F ? enamel() * fill : metal::float3x4(0.0F);
        };
        const float2 boundary = (metal::floor(phase - 0.5F * period) + 1.0F) * record.tile;
        const auto face = masonry_split(at.point.y, span.y, boundary.y, record.tile.y, [&](const float y, const float sy) {
            return masonry_split(at.point.x, span.x, boundary.x, record.tile.x, [&](const float x, const float sx) { return sample(float2(x, y), float2(sx, sy)); });
        });
        const float4 color = face[2] + (1.0F - face[0].x) * record.mortar;
        const float rough = mix_joint_roughness(variance_roughness(record.body_roughness, safe_div(face[1].w, face[0].x)), record.mortar_roughness, 1.0F - face[0].x);
        const float border = shape.border((metal::fract(phase) - 0.5F) * record.tile);
        auto material = field.built(color, face[1].x, rough, float4(face[0].xyz, border), float2(1.0F, 0.0F), 1.0F, 0.0F, face[0].w);
        material.coat_height = face[1].y;
        const float nominal = record.glaze_roughness * record.glaze_roughness;
        material.coat_roughness = metal::saturate(variance_roughness(0.0F, safe_div(face[1].z, face[0].w, nominal * nominal)));
        return material;
    }
};

#endif
