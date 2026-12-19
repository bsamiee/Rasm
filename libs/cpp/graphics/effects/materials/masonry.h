#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/materials/field.h"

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

    auto chips(const Masonry_patch inside, const float reach, const float skin, const uint seed) const -> float4 {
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
                    const auto loss = [&](const float threshold) {
                        const float depth = apex - threshold;
                        const float cap = metal::clamp(depth + 0.5F * band, 0.0F, band);
                        return metal::max(depth - 0.5F * band, 0.0F) + 0.5F * cap * safe_div(cap, band);
                    };
                    return float4(field_coverage(-apex, band), loss(0.0F), loss(coat), field_coverage(coat - apex, band)) * float(mark.x < incidence);
                };
                return metal::max(cut(point, window, edge.x, 0U), cut(point.yx, window.yx, edge.y, 1U));
            };
            const auto softened = [&] {
                const float4 upper = 1.0F - float4(edge - point, edge + point);
                const float4 width = float4(window, window);
                const auto moment = [&](const float threshold, const bool volume) {
                    const auto power = [&](const float4 x) { return volume ? x * x * x : x * x; };
                    const auto primitive = [&](const float4 x) {
                        const float4 high = metal::max(x, 0.0F);
                        const float4 low = metal::max(x - 0.5F, 0.0F);
                        return (high * power(high) - low * power(low)) / (volume ? 4.0F : 3.0F);
                    };
                    const float4 center = upper - threshold;
                    const float4 value = power(metal::max(center, 0.0F)) - power(metal::max(center - 0.5F, 0.0F));
                    const float4 filtered = safe_div(primitive(center + 0.5F * width) - primitive(center - 0.5F * width), width, value);
                    return metal::dot(metal::select(filtered, value, width < 0.002F), float4(volume ? 2.0F / 3.0F : 2.0F));
                };
                return incidence / pitch * float4(moment(0.0F, false), moment(0.0F, true), moment(coat, true), moment(coat, false));
            };
            const float4 near = detail > 0.0F ? sharp() : float4(0.0F);
            const float4 far = detail < 1.0F ? softened() : float4(0.0F);
            return metal::mix(far, near, detail) * float4(1.0F, size, size, 1.0F);
        };
        return size > 0.0F && metal::min(nearest.x, nearest.y) < size ? eroded() : float4(0.0F);
    }
};

static inline auto mortar_tool(const Masonry_patch patch, const float2 half_size, const float gap) -> float {
    const auto distance = [&](const float2 x) { return metal::saturate(1.0F - safe_div(half_size - metal::abs(x), float2(gap), float2(1.0F))); };
    const auto primitive = [](const float2 edge) { return edge * edge * (1.0F - edge / 3.0F); };
    const auto integral = [&](const float2 x) { return x - gap * metal::sign(x) * (primitive(distance(x)) - primitive(distance(float2(0.0F)))); };
    const float2 profile = 1.0F - distance(patch.local);
    const float2 filtered = safe_div(integral(patch.local + 0.5F * patch.span) - integral(patch.local - 0.5F * patch.span), patch.span, profile * profile);
    const float2 sides = metal::saturate(metal::select(filtered, profile * profile, patch.span <= 0x1p-10F * half_size));
    return sides.x * sides.y;
}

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

template <Bond Layout>
struct Masonry {
    shader_masonry record;

    auto brick(const Material_field field, const float2 point) const -> Brick {
        const float2 grid = point / record.module;
        const float row = metal::floor(grid.y);
        const float offset = metal::fract(row * record.stagger);
        const auto running = [&](const float shift, const float width) -> Brick {
            const float2 unit = record.module * float2(width, 1.0F);
            const float x = point.x / unit.x + shift;
            return {(float2(metal::fract(x), metal::fract(grid.y)) - 0.5F) * unit, 0.5F * unit, float2(metal::floor(x), row), unit.x};
        };
        switch (Layout) {
        case Bond::running:
            return running(offset, 1.0F);
        case Bond::flemish: {
            const float run = (grid.x + offset) / 1.5F;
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

    auto faced(const Brick unit, const float2 span, const uint seed, const float2 direction, const bool mean) const -> float4 {
        const float2 extent = metal::max(unit.half_size - record.mortar_width, 0.0F);
        const Arris shape{extent, metal::min(record.arris, metal::min(extent.x, extent.y))};
        const Masonry_patch patch{unit.local, span};
        const float coverage = shape.coverage(patch);
        const auto inside = patch.clipped(extent);
        const float2 axis = Layout == Bond::herringbone && unit.half_size.y > unit.half_size.x ? float2(-direction.y, direction.x) : direction;
        const auto cut = shape.chips(inside, record.spall, 0.0F, branch(seed, 1U));
        const float bevel = shape.radius > 0.0F ? metal::min(record.depth, shape.radius) * shape.lip(inside, shape.radius) : 0.0F;
        const float relief = record.face_relief;
        const auto drag = [&] {
            const float2 across(-axis.y, axis.x);
            const float2 pitch = record.face_pitch * float2(metal::max(record.face_stretch, 1.0F), 1.0F);
            const float2 reach = float2(metal::dot(metal::abs(axis), span), metal::dot(metal::abs(across), span)) / pitch;
            return filtered_gradient(float2(metal::dot(axis, inside.local), metal::dot(across, inside.local)) / pitch, metal::max(reach.x, reach.y), branch(seed, 2U));
        };
        const float dragged = !mean && relief > 0.0F && record.face_pitch > 0.0F && coverage > 0.0F ? drag() : 0.0F;
        const float4 firing = mean ? float4(0.5F) : white(0.0F, seed);
        const float gradient = metal::dot(firing.yz - 0.5F, safe_div(inside.local, unit.half_size));
        const float skin = firing.x + firing.x * (1.0F - firing.x) * (gradient + dragged);
        const float fractured = metal::saturate(cut.x);
        const float shade = metal::mix(metal::saturate(skin), metal::mix(0.5F, firing.x, 0.5F), fractured);
        const float tool = record.mortar_crown == 0.0F ? 0.0F : metal::max(mortar_tool(patch, unit.half_size, record.mortar_width) - coverage, 0.0F);
        const float height = coverage * (record.depth - bevel + relief * dragged - cut.y) + tool * record.mortar_crown;
        return float4(coverage, coverage * shade, coverage * fractured, height);
    }

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const float2 point = at.point.xy - record.origin;
        const float2 span = planar_span(at);
        const float2 half_module = 0.5F * record.module;
        const float2 direction = bearing(record.face_angle);
        const Brick center = brick(field, point);
        const auto mean = [&](const float2 size, const float y, const float band) {
            return faced({float2(0.0F, y), size, float2(0.0F), size.x}, float2(2.0F * size.x, band), field.finish.seed, direction, true);
        };
        const auto course_mean = [&](const Brick unit, const float y, const float band, const float level) {
            switch (Layout) {
            case Bond::flemish:
                return (2.0F * mean(half_module, y, band) + mean(half_module * float2(0.5F, 1.0F), y, band)) / 3.0F;
            case Bond::herringbone: {
                const float2 horizontal(metal::max(unit.half_size.x, unit.half_size.y), 0.5F * record.module.y);
                const float local = (metal::fract(level / record.module.y) - 0.5F) * record.module.y;
                return 0.5F * (mean(horizontal, local, band) + mean(horizontal.yx, 0.0F, 2.0F * horizontal.x));
            }
            case Bond::running:
            case Bond::patterned:
                return mean(unit.half_size, y, band);
            }
        };
        const auto row = [&](const float y, const float band) {
            const float left = point.x - 0.5F * span.x;
            const Brick first = brick(field, float2(left, y));
            const float resolved = detail_weight(span.x / first.minimum_run);
            const auto fine = [&] {
                return masonry_split(point.x, span.x, left + first.half_size.x - first.local.x, 0.0F, [&](const float x, const float width) {
                    const Brick unit = brick(field, float2(x, y));
                    return faced(unit, float2(width, band), hashed(lattice_split(unit.id).cell, field.finish.seed).x, direction, false);
                });
            };
            const float4 near = resolved > 0.0F ? resolved * fine() : float4(0.0F);
            const float4 far = resolved < 1.0F ? (1.0F - resolved) * course_mean(first, first.local.y, band, y) : float4(0.0F);
            return near + far;
        };
        const auto averaged = [&] {
            const auto course = [&](const uint i, const float4 total) { return total + mean(half_module * float2(field.items<shader_masonry_course>()[i].brick_width, 1.0F), 0.0F, record.module.y); };
            return Layout == Bond::patterned ? fold(0U, record.courses, 1U, float4(0.0F), course) / float(record.courses) : course_mean(center, 0.0F, record.module.y, half_module.y);
        };
        const float y = point.y - 0.5F * span.y;
        const float resolved = detail_weight(span.y / record.module.y);
        const float4 near = resolved > 0.0F ? resolved * masonry_split(point.y, span.y, (metal::floor(y / record.module.y) + 1.0F) * record.module.y, 0.0F, row) : float4(0.0F);
        const float4 far = resolved < 1.0F ? (1.0F - resolved) * averaged() : float4(0.0F);
        const float4 face = near + far;
        const float mortar = metal::saturate(1.0F - face.x);
        const float sand = 0.25F * record.mortar_width;
        const float grain = sand > 0.0F && mortar > 0.0F ? filtered_gradient(point / sand, metal::max(span.x, span.y) / sand, branch(field.finish.seed, 3U)) : 0.0F;
        const float pitch = record.face_pitch;
        const float slope = safe_div(record.face_relief, pitch);
        const float retained = detail_weight(safe_div(planar_width(at), pitch));
        const float rough = variance_roughness(field.finish.roughness, face.z + face.x * (1.0F - retained * retained) * slope * slope);
        const float4 color = mortar * record.mortar + (face.x - face.y) * record.light + face.y * record.dark;
        const float height = face.w + mortar * grain * (0.5F * sand) * record.mortar_roughness;
        return field.built(color,
            height,
            mix_joint_roughness(rough, record.mortar_roughness, mortar),
            float4(face.x, record.arris + record.spall * safe_div(face.z, face.x), safe_div(face.y, face.x, 0.5F), resolved * detail_weight(span.x / center.minimum_run)));
    }
};

struct Ceramic {
    shader_ceramic record;

    auto cracks(const uint seed, const Masonry_patch patch, const float footprint) const -> float {
        const float pitch = record.crackle_scale;
        const float width = metal::max(patch.span.x, patch.span.y);
        const float fraction = metal::saturate(record.crackle_width / pitch);
        const float mean = fraction * (2.0F - fraction);
        const float2 visible(detail_weight(footprint / pitch), detail_weight(2.0F * footprint / pitch));
        const auto network = [&] {
            const float2 point = patch.local / pitch;
            const float turn = filtered_gradient(point, width / pitch, branch(seed, 1U));
            const float2 fissured = point + float2(0.125F, -0.125F) * turn;
            const Noise_sample parent = edge_distance(fissured, 0.82F, seed);
            const auto branch_line = [&] {
                const uint child = hashed(lattice_split(parent.site.xy).cell, branch(seed, 2U)).x;
                const float distance = edge_distance(2.0F * (fissured - parent.site.xy), 0.72F, child).value * (0.5F * pitch);
                return field_stroke(distance, 0.5F * record.crackle_width, width);
            };
            return float2(field_stroke(parent.value * pitch, record.crackle_width, width), visible.y > 0.0F ? branch_line() : 0.0F);
        };
        const float2 line = metal::mix(float2(mean), visible.x > 0.0F ? network() : float2(0.0F), visible);
        return metal::saturate(record.crackle) * (line.x + 0.5F * (1.0F - line.x) * line.y);
    }

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const float2 span = planar_span(at);
        const float2 period = span / record.tile;
        const float2 phase = at.point.xy / record.tile;
        const float2 extent = metal::max(0.5F * record.tile - record.joint, 0.0F);
        const Arris shape{extent, metal::min(record.arris, metal::min(extent.x, extent.y))};
        const auto sample = [&](const float2 point, const float2 window) {
            const float2 tile = point / record.tile;
            const Masonry_patch patch{(metal::fract(tile) - 0.5F) * record.tile, window};
            const float fill = shape.coverage(patch);
            const auto enamel = [&] {
                const auto inside = patch.clipped(extent);
                const uint seed = hashed(lattice_split(tile).cell, field.finish.seed).x;
                const float pool = record.pool_reach > 0.0F && record.pooling > 0.0F ? shape.lip(inside, record.pool_reach) : 0.0F;
                const float edge = shape.radius > 0.0F ? shape.lip(inside, shape.radius) : 0.0F;
                const float thickness = record.glaze_thickness * (1.0F + record.pooling * pool);
                const float4 chip = shape.chips(inside, record.spall, thickness, branch(seed, 3U));
                const float footprint = metal::max(span.x, span.y);
                const float fissure = record.crackle > 0.0F && record.crackle_width > 0.0F ? cracks(seed, inside, footprint) * (1.0F - metal::saturate(chip.x)) : 0.0F;
                const float exposed = metal::saturate(chip.w + fissure * float(record.crackle_depth >= thickness));
                const float glazed = 1.0F - exposed;
                const float fissure_body = metal::max(record.crackle_depth - thickness, 0.0F);
                const float body = record.depth - metal::min(record.depth, shape.radius) * edge - chip.z - fissure * fissure_body;
                const float remaining = metal::max(0.0F, thickness - (chip.y - chip.z) - fissure * metal::min(record.crackle_depth, thickness));
                const float3 transmittance = metal::fast::exp(-metal::max(record.absorption.rgb, 0.0F) * safe_div(remaining, record.glaze_thickness * glazed));
                const float3 pigment = glazed * record.glaze.rgb * transmittance + exposed * record.body.rgb;
                const float slope = safe_div(metal::min(record.crackle_depth, thickness), record.crackle_width);
                const float spread = fissure * (1.0F - detail_weight(safe_div(footprint, record.crackle_width))) * slope * slope;
                return metal::float3x4(float4(1.0F, pool, fissure, glazed), float4(body, body + remaining, spread, 0.0F), float4(pigment, glazed * record.glaze.a + exposed * record.body.a));
            };
            return fill > 0.0F ? enamel() * fill : metal::float3x4(0.0F);
        };
        const float2 boundary = (metal::floor(phase - 0.5F * period) + 1.0F) * record.tile;
        const auto face = masonry_split(at.point.y, span.y, boundary.y, record.tile.y, [&](const float y, const float sy) {
            return masonry_split(at.point.x, span.x, boundary.x, record.tile.x, [&](const float x, const float sx) { return sample(float2(x, y), float2(sx, sy)); });
        });
        const float4 color = face[2] + (1.0F - face[0].x) * record.mortar;
        const float rough = mix_joint_roughness(record.body_roughness, record.mortar_roughness, 1.0F - face[0].x);
        const float border = shape.border((metal::fract(phase) - 0.5F) * record.tile);
        auto material = field.built(color, face[1].x, rough, float4(face[0].xyz, border), float2(1.0F, 0.0F), 1.0F, 0.0F, face[0].w);
        material.coat_height = face[1].y;
        material.coat_roughness = metal::saturate(variance_roughness(record.glaze_roughness, face[1].z));
        return material;
    }
};

#endif
