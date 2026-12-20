#pragma once

#ifdef __METAL_VERSION__

#include "graphics/materials/grains.h"
#include "graphics/materials/profiles.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

struct Rectangular_patch {
    float2 local;
    float2 span;

    auto clipped(const float2 extent) const -> Rectangular_patch {
        const float2 reach = 0.5F * span;
        const float2 lower = metal::clamp(-extent - local, -reach, reach);
        const float2 upper = metal::clamp(extent - local, -reach, reach);
        return {local + 0.5F * (lower + upper), upper - lower};
    }

    auto share(const float2 extent) const -> float2 { return safe_div(clipped(extent).span, span, float2(metal::abs(local) <= extent)); }
};

struct Arris {
    float2 extent;
    float radius;

    auto border(const float2 local) const -> float { return rounded_box(local, extent, radius); }

    auto coverage(const Rectangular_patch patch) const -> float {
        const float2 fill = patch.share(extent);
        const float rectangle = fill.x * fill.y;
        const auto curved = [&] {
            const float2 half_size(0.5F * radius);
            const auto corner = [&](const float2 side) {
                const Rectangular_patch square{side * patch.local - extent + half_size, patch.span};
                const auto inside = square.clipped(half_size);
                const float2 strip = square.share(half_size);
                const auto kept = [&] { return disc_moments(inside.local + half_size, float2(inside.span.x, 0.0F), float2(0.0F, inside.span.y), radius).area; };
                return metal::all(strip > 0.0F) ? strip.x * strip.y * (1.0F - kept()) : 0.0F;
            };
            const float removed = corner(float2(1.0F)) + corner(float2(-1.0F)) + corner(float2(1.0F, -1.0F)) + corner(float2(-1.0F, 1.0F));
            return metal::fdim(rectangle, removed);
        };
        const bool corner = radius > 0.0F && metal::all(metal::abs(patch.local) + 0.5F * patch.span > extent - radius);
        return rectangle > 0.0F && metal::all(extent > 0.0F) ? corner ? curved() : rectangle : 0.0F;
    }

    auto lip(const Rectangular_patch inside, const float reach) const -> float {
        const float2 width = inside.span / reach;
        const float2 outer = metal::max(extent - 0.5F * inside.span, 0.0F);
        const float2 mean = safe_div(1.0F - metal::precise::exp(-width), width, float2(1.0F));
        const float2 stable = metal::select(mean, 1.0F - width * (0.5F - width / 6.0F), width < 0.01F);
        const float2 sides = stable * (metal::fast::exp(-(outer - inside.local) / reach) + metal::fast::exp(-(outer + inside.local) / reach)) - metal::fast::exp(-2.0F * extent / reach);
        const float2 flat = metal::saturate(sides);
        const float rounded = metal::fast::exp(metal::min(border(inside.local), 0.0F) / reach);
        return metal::mix(flat.x + flat.y * (1.0F - flat.x), rounded, detail_weight(safe_div(metal::max(inside.span.x, inside.span.y), radius)) * float(radius > 0.0F));
    }

    auto chips(const Rectangular_patch patch, const float depth, const float skin, const uint seed, const bool mean = false) const -> float4 {
        const float short_side = metal::min(extent.x, extent.y);
        const float pitch = 1.6F * short_side;
        const float size = metal::min(depth, 0.45F * short_side);
        const float2 inset = extent - metal::abs(patch.local);
        const auto moments = [&](const float center, const float2 steps) { return float4(box_positive(center, steps).xy, box_positive(center - skin, steps).yx); };
        const auto fracture = [&] {
            const auto edge = [&](const float along, const float distance, const float2 span, const uint key) {
                const float lane = along / pitch;
                const float4 site = white(lane, branch(seed, key));
                const float skew = site.w - 0.5F;
                const float offset = (metal::fract(lane) - 0.5F - 0.18F * (site.y - 0.5F)) * pitch + skew * distance;
                const float taper = 0.9F + 0.65F * site.y;
                const float cut = size * (0.30F + 0.55F * site.z) - distance - taper * metal::abs(offset);
                return moments(cut, span * float2(1.0F + taper * skew * metal::sign(offset), taper)) * float(site.x < 0.19F);
            };
            const uint quadrant = uint(patch.local.x < 0.0F) + 2U * uint(patch.local.y < 0.0F);
            const float4 mark = white(0.0F, branch(seed, 4U + quadrant));
            const float2 plane = 0.65F + 0.8F * mark.yz;
            const float corner = size * (0.50F + 0.50F * mark.w) - metal::dot(inset, plane);
            const float4 breakage = moments(corner, plane * patch.span) * float(mark.x < 0.16F);
            return metal::max3(breakage, edge(patch.local.y, inset.x, patch.span, quadrant & 1U), edge(patch.local.x, inset.y, patch.span.yx, 2U + (quadrant >> 1U)));
        };
        const auto average = [&] {
            const float4 distance = float4(extent - patch.local, extent + patch.local);
            const float4 width = float4(patch.span, patch.span);
            const auto edge = [&](const float threshold) {
                const float4 center = 0.575F * size - distance - threshold;
                const float4 low = metal::max(center - 0.5F * width, 0.0F);
                const float4 high = metal::max(center + 0.5F * width, 0.0F);
                const float4 coverage = safe_div(high - low, width, float4(center > 0.0F));
                const float4 length = 0.5F * coverage * (high + low);
                const float4 volume = coverage * (high * high + high * low + low * low) / 3.0F;
                const float4 ones(1.0F);
                return float2(metal::dot(length, ones), metal::dot(volume, ones)) * (0.19F / (1.225F * pitch));
            };
            const float2 all = edge(0.0F);
            const float2 below = edge(skin);
            const auto corner = [&](const float2 side) { return moments(0.75F * size - extent.x - extent.y + metal::dot(side, patch.local), patch.span); };
            const float4 corners = 0.16F * (corner(float2(1.0F)) + corner(float2(-1.0F)) + corner(float2(1.0F, -1.0F)) + corner(float2(-1.0F, 1.0F)));
            return float4(2.0F * all.x, all.y, below.y, 2.0F * below.x) + corners;
        };
        const auto eroded = [&] {
            const float resolved = mean ? 0.0F : detail_weight(safe_div(metal::max(patch.span.x, patch.span.y), size));
            return metal::clamp(crossfade(resolved, fracture, average), 0.0F, float4(1.0F, size, size, 1.0F));
        };
        return size > 0.0F && metal::any(inset - 0.5F * patch.span < size / 0.65F) ? eroded() : float4(0.0F);
    }
};

template <typename Sample, typename Average>
static inline auto periodic_cells(const float center, const float span, const float offset, const float step, const Sample sample, const Average average) {
    const auto integral = [&] {
#pragma METAL fp math_mode(safe)
        const float start = metal::fract(offset / step) - 0.5F * span / step;
        const float first = metal::floor(start);
        const uint count = uint(metal::ceil(start + span / step) - first);
        const auto segment = [&](const uint i, const auto sum) {
            const float2 ends = metal::clamp((first + float2(i, i + 1U) - start) * step, 0.0F, span);
            const float width = ends.y - ends.x;
            return width > 0.0F ? sum + (width / span) * sample(center + 0.5F * (ends.x + ends.y - span), width) : sum;
        };
        return count > 1U ? fold(0U, count, 1U, decltype(average())(0.0F), segment) : sample(center, span);
    };
    return crossfade(detail_weight(0.25F * span / step), integral, average);
}

#endif
