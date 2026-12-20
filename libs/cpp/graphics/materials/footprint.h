#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/surface.h"

// --- [MODELS] --------------------------------------------------------------------------

struct Chart_footprint {
    float2 center;
    float2 dx;
    float2 dy;

    auto operator/(const float2 pitch) const -> Chart_footprint { return {center / pitch, dx / pitch, dy / pitch}; }

    auto span() const -> float2 { return metal::abs(dx) + metal::abs(dy); }

    auto reach() const -> float { return 0.5F * metal::sqrt(metal::max(metal::length_squared(dx + dy), metal::length_squared(dx - dy))); }

    template <typename State, typename Step>
    auto cells(const float2 padding, const State initial, const Step sample) const -> State {
        const float2 origin = metal::floor(center);
        const float2 local = center - origin;
        const float2 bound = 0.5F * span() + padding;
        const float2 first = metal::floor(local - bound);
        const uint2 count = uint2(metal::floor(local + bound) - first) + 1U;
        return fold(0U, count.x * count.y, 1U, initial, [&](const uint index, const State held) {
            const float2 offset = first + float2(index % count.x, index / count.x);
            return sample(origin + offset, local - offset, held);
        });
    }

    static auto interval(const float2 point, const float2 step, const float2 low, const float2 high) -> float2 {
        const bool2 moving = step != 0.0F;
        const float2 inverse = safe_div(float2(1.0F), step);
        const float2 a = (low - point) * inverse;
        const float2 b = (high - point) * inverse;
        const bool2 inside = (point >= low) & (point <= high);
        const float2 lo = metal::select(float2(0.0F), metal::min(a, b), moving);
        const float2 hi = metal::select(float2(inside), metal::max(a, b), moving);
        const float start = metal::max3(0.0F, lo.x, lo.y);
        const float end = metal::max(start, metal::min3(1.0F, hi.x, hi.y));
        return float2(start, end);
    }

    auto rectangular() const -> bool { return (dx.x == 0.0F && dy.y == 0.0F) || (dx.y == 0.0F && dy.x == 0.0F); }

    auto moments(const float2 low, const float2 high) const -> metal::float2x3 {
#pragma METAL fp math_mode(safe)
        const float2 reach = 0.5F * span();
        const float2 lower = metal::max(-reach, low - center);
        const float2 upper = metal::min(reach, high - center);
        const bool interior = metal::all(-reach >= low - center) && metal::all(reach < high - center);
        const bool exterior = metal::any(reach < low - center) || metal::any(-reach >= high - center);
        const float det = wedge(dx, dy);
        const bool horizontal = metal::length_squared(dx) >= metal::length_squared(dy);
        const float2 along = horizontal ? dx : dy;
        const float major = metal::length(along);
        const auto line = [&] {
            const float2 axis = safe_normalize(along);
            const float narrow = metal::abs(metal::dot(axis, horizontal ? dy : dx));
            const float edge = 0.5F * (major + narrow);
            const float shoulder = 0.5F * (major - narrow);
            const auto band = [&](const float a, const float b, const float wa, const float wb) {
                const float2 clip = interval(axis * a, axis * (b - a), lower, upper);
                const float width = clip.y - clip.x;
                const float mid = 0.5F * (clip.x + clip.y);
                const auto sample = [&](const float t) {
                    const float2 x = center + axis * metal::mix(a, b, t);
                    const float weight = metal::mix(wa, wb, t);
                    return weight * metal::float2x3(float3(1.0F, x.x, x.x * x.x), float3(1.0F, x.y, x.y * x.y));
                };
                const float node = width * (0.5F * metal::rsqrt(3.0F));
                return 0.5F * width * (b - a) * (sample(mid - node) + sample(mid + node));
            };
            return (band(-edge, -shoulder, 0.0F, 1.0F) + band(-shoulder, shoulder, 1.0F, 1.0F) + band(shoulder, edge, 1.0F, 0.0F)) / major;
        };
        const auto polygon = [&] {
            const float2 pivot = 0.5F * (lower + upper);
            const float2 dy_ccw = metal::copysign(1.0F, det) * dy;
            const metal::float2x2 inverse(float2(dy_ccw.y, -dx.y) / metal::abs(det), float2(-dy_ccw.x, dx.x) / metal::abs(det));
            const auto integral = [](const float2 a, const float2 b) {
                const float2 sum = a + b;
                const float2 square = a * a + b * b;
                const float2 outward(b.y - a.y, a.x - b.x);
                return metal::float2x3(outward.x * float3(0.5F * sum.x, (square.x + a.x * b.x) / 6.0F, sum.x * square.x / 12.0F),
                    outward.y * float3(0.5F * sum.y, (square.y + a.y * b.y) / 6.0F, sum.y * square.y / 12.0F));
            };
            const auto edge = [&](const float2 a, const float2 b, const bool box) {
                const float2 step = b - a;
                const auto inside = [&] { return metal::all(metal::abs(a + b) < 2.0F * reach) ? interval(inverse * a, inverse * step, float2(-0.5F), float2(0.5F)) : float2(0.0F); };
                const float2 clip = box ? inside() : interval(a, step, lower, upper);
                return integral(metal::fma(float2(clip.x), step, a - pivot), metal::fma(float2(clip.y), step, a - pivot));
            };
            const auto boundary = [&](const float2 a, const float2 b, const float2 c, const float2 d, const bool box) { return edge(a, b, box) + edge(b, c, box) + edge(c, d, box) + edge(d, a, box); };
            const float2 diagonal = 0.5F * (dx + dy_ccw);
            const float2 opposite = 0.5F * (dx - dy_ccw);
            const auto pixel = boundary(-diagonal, opposite, diagonal, -opposite, false);
            const auto cell = boundary(lower, float2(upper.x, lower.y), upper, float2(lower.x, upper.y), true);
            const auto local = (pixel + cell) / metal::abs(det);
            const auto shifted = [](const float3 m, const float c) { return float3(m.x, m.y + c * m.x, m.z + c * (2.0F * m.y + c * m.x)); };
            const float2 midpoint = center + pivot;
            return metal::float2x3(shifted(local[0], midpoint.x), shifted(local[1], midpoint.y));
        };
        const float2 delta = center * center + (dx * dx + dy * dy) / 12.0F;
        const metal::float2x3 direct(float3(1.0F, center.x, delta.x), float3(1.0F, center.y, delta.y));
        const auto box = [&] {
            const float2 width = upper - lower;
            const float2 middle = center + 0.5F * (lower + upper);
            const float2 measure = safe_div(width, 2.0F * reach, float2(1.0F));
            const float2 square = middle * middle + width * width / 12.0F;
            return (measure.x * measure.y) * metal::float2x3(float3(1.0F, middle.x, square.x), float3(1.0F, middle.y, square.y));
        };
        const auto skewed = [&] { return metal::abs(det) <= metal::sqrt(FLT_EPSILON) * major * metal::min(major, 1.0F) ? line() : polygon(); };
        return exterior ? metal::float2x3(0.0F) : interior ? direct : rectangular() ? box() : skewed();
    }

    struct Portion {
        Surface_location at;
        float area;
    };

    auto clipped(const Surface_location at, const float2 pitch, const float2 low, const float2 high) const -> Portion {
        const auto mass = Chart_footprint{float2(0.0F), dx, dy}.moments(low - center, high - center);
        const float area = metal::saturate(0.5F * (mass[0].x + mass[1].x));
        const float2 offset = safe_div(float2(mass[0].y, mass[1].y), float2(area));
        const float2 square = safe_div(float2(mass[0].z, mass[1].z), float2(area));
        const float2 share = metal::sqrt(metal::saturate(safe_div(12.0F * (square - offset * offset), dx * dx + dy * dy, float2(1.0F))));
        const float3 normal = safe_normalize(metal::cross(safe_normalize(at.dx), safe_normalize(at.dy)));
        const float2 rise = metal::abs(normal.z) > FLT_EPSILON ? -normal.xy / normal.z : float2(0.0F);
        const auto lift = [&](const float2 shift) { return float3(shift, metal::dot(rise, shift)); };
        return {{at.point + lift(offset * pitch), at.dx + lift((share - 1.0F) * at.dx.xy), at.dy + lift((share - 1.0F) * at.dy.xy)}, area};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto chart_footprint(const Surface_location at) -> Chart_footprint { return {at.point.xy, at.dx.xy, at.dy.xy}; }

static inline auto planar_width(const Surface_location at, const float2 scale = float2(1.0F)) -> float { return (at * float3(scale, 0.0F)).footprint(); }

template <typename T>
static inline auto detail_weight(const T span) -> T {
    return 1.0F - metal::smoothstep(T(0.25F), T(1.0F), span);
}

template <typename Near, typename Far>
[[gnu::always_inline]] static inline auto crossfade(const float weight, const Near near, const Far far) {
    return weight <= 0.0F ? far() : weight >= 1.0F ? near() : near() * weight + far() * (1.0F - weight);
}

template <typename Sample>
static inline auto split_footprint(const Surface_location at, const float weight, const Sample sample) {
    const auto split = [&] {
        const float3 dx = 0.5F * at.dx;
        const float3 dy = 0.5F * at.dy;
        const auto tap = [&](const float3 offset) { return sample({at.point + 0.5F * offset, dx, dy}); };
        return 0.25F * (tap(dx + dy) + tap(dx - dy) + tap(dy - dx) + tap(-dx - dy));
    };
    return crossfade(weight, split, [&] { return sample(at); });
}

#endif
