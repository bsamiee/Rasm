#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/surface.h"
#include "graphics/shading/fields.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Chart_footprint {
    struct Coverage {
        float2 mean;
        float2 variation;
        float covariance;
        float area;
    };

    struct Portion {
        Surface_location at;
        float area;
    };

    float2 center;
    float2 dx;
    float2 dy;

    auto span() const -> float2 { return metal::abs(dx) + metal::abs(dy); }

    auto reach() const -> float { return 0.5F * metal::sqrt(metal::max(metal::length_squared(dx + dy), metal::length_squared(dx - dy))); }

    auto rectangular() const -> bool { return (dx.x == 0.0F && dy.y == 0.0F) || (dx.y == 0.0F && dy.x == 0.0F); }

    auto operator/(const float2 pitch) const -> Chart_footprint { return {center / pitch, dx / pitch, dy / pitch}; }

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

    auto coverage(const float2 low, const float2 high) const -> Coverage {
#pragma METAL fp math_mode(safe)
        const float2 reach = 0.5F * span();
        const float2 lower = low - center;
        const float2 upper = high - center;
        const bool interior = metal::all((-reach >= lower) & (reach < upper));
        const bool exterior = metal::any((reach < lower) | (-reach >= upper));
        const auto aligned = [&] {
            const auto strip = [&](const float2 step) {
                const uint axis = uint(step.x == 0.0F);
                const float2 bounds = safe_div(float2(lower[axis], upper[axis]), float2(step[axis]), float2(-0.5F, 0.5F));
                return metal::clamp(float2(metal::min(bounds.x, bounds.y), metal::max(bounds.x, bounds.y)), -0.5F, 0.5F);
            };
            const float2 x = strip(dx);
            const float2 y = strip(dy);
            const float2 width(x.y - x.x, y.y - y.x);
            return Coverage{0.5F * float2(x.x + x.y, y.x + y.y), width * width / 12.0F, 0.0F, width.x * width.y};
        };
        const auto skewed = [&] {
            struct Polygon {
                metal::array<float2, 8> vertices;
                uint count;

                auto adding(const float2 point) const -> Polygon {
                    auto result = *this;
                    result.vertices[count] = point;
                    result.count = count + 1U;
                    return result;
                }
            };
            const auto clip = [&](const uint edge, const Polygon hull) {
                const uint axis = edge / 2U;
                const bool increasing = (edge & 1U) == 0U;
                const float side = increasing ? 1.0F : -1.0F;
                const float2 normal = side * float2(dx[axis], dy[axis]);
                const float line = side * (increasing ? lower[axis] : upper[axis]);
                return fold(0U, hull.count, 1U, Polygon{}, [&](const uint i, const Polygon held) {
                    const float2 a = hull.vertices[i];
                    const float2 b = hull.vertices[(i + 1U) % hull.count];
                    const float first = metal::dot(a, normal) - line;
                    const float last = metal::dot(b, normal) - line;
                    const bool crossed = (first < 0.0F && last > 0.0F) || (first > 0.0F && last < 0.0F);
                    const auto part = crossed ? held.adding(metal::mix(a, b, first / (first - last))) : held;
                    return last >= 0.0F ? part.adding(b) : part;
                });
            };
            const Polygon square{{float2(-0.5F), float2(0.5F, -0.5F), float2(0.5F), float2(-0.5F, 0.5F)}, 4U};
            const auto hull = fold(0U, 4U, 1U, square, clip);
            const auto integrate = [&] {
                const float2 pivot = hull.vertices[0];
                const auto mass = fold(1U, hull.count - 1U, 1U, metal::float2x3(0.0F), [&](const uint i, const metal::float2x3 held) {
                    const float2 a = hull.vertices[i] - pivot;
                    const float2 b = hull.vertices[i + 1U] - pivot;
                    const float2 sum = a + b;
                    const float2 second = a * a + b * b + sum * sum;
                    const float cross = metal::dot(float3(a.x, b.x, sum.x), float3(a.y, b.y, sum.y));
                    return held + (0.5F * metal::fdim(a.x * b.y, a.y * b.x)) * metal::float2x3(float3(sum / 3.0F, 1.0F), float3(second, cross) / 12.0F);
                });
                const float area = mass[0].z;
                const float2 mean = safe_div(mass[0].xy, float2(area));
                const float3 second = safe_div(mass[1], float3(area));
                return Coverage{pivot + mean, metal::fdim(second.xy, mean * mean), second.z - mean.x * mean.y, metal::saturate(area)};
            };
            return hull.count > 2U ? integrate() : Coverage{};
        };
        return exterior ? Coverage{} : interior ? Coverage{float2(0.0F), float2(1.0F / 12.0F), 0.0F, 1.0F} : rectangular() ? aligned() : skewed();
    }

    auto moments(const float2 low, const float2 high) const -> metal::float2x3 {
        const auto portion = coverage(low, high);
        const float2 mean = center + metal::float2x2(dx, dy) * portion.mean;
        const float2 second = mean * mean + dx * dx * portion.variation.x + dy * dy * portion.variation.y + (2.0F * portion.covariance) * dx * dy;
        return portion.area * metal::float2x3(float3(1.0F, mean.x, second.x), float3(1.0F, mean.y, second.y));
    }

    auto clipped(const Surface_location at, const float2 low, const float2 high) const -> Portion {
        const auto portion = coverage(low, high);
        const float x = metal::sqrt(12.0F * portion.variation.x);
        const float shear = safe_div(12.0F * portion.covariance, x);
        const float y = metal::sqrt(metal::max(metal::fma(-shear, shear, 12.0F * portion.variation.y), 0.0F));
        const float3 mean = metal::float2x3(at.dx, at.dy) * portion.mean;
        return {{at.point + mean, x * at.dx + shear * at.dy, y * at.dy}, portion.area};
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
    return (weight > 0.0F ? near() * weight : decltype(near()){}) + (weight < 1.0F ? far() * (1.0F - weight) : decltype(far()){});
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
