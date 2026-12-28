#pragma once

#include <algorithm>
#include <array>
#include <limits>
#include <ranges>
#include <span>

#include "graphics/shading/primitives.h"
#include "paths.h"

namespace graphics::vector {

// --- [TYPES] ---------------------------------------------------------------------------

struct Box {
    double left{std::numeric_limits<double>::infinity()};
    double top{std::numeric_limits<double>::infinity()};
    double right{-std::numeric_limits<double>::infinity()};
    double bottom{-std::numeric_limits<double>::infinity()};

    constexpr Box() = default;

    constexpr Box(double low_x, double low_y, double high_x, double high_y)
        : left{low_x}, top{low_y}, right{high_x}, bottom{high_y} {}

    explicit constexpr Box(const packed_float4& corners)
        : Box{static_cast<double>(corners.x), static_cast<double>(corners.y), static_cast<double>(corners.z), static_cast<double>(corners.w)} {}

    static constexpr auto endless() -> Box {
        constexpr auto most = double{std::numeric_limits<float>::max()};
        return {-most, -most, most, most};
    }

    static auto around(std::span<const vector_curve> curves) -> Box {
        return std::ranges::fold_left(
            curves, Box{}, [](const Box& held, const vector_curve& curve) static { return held.with(curve.start).with(curve.start_control).with(curve.end_control).with(curve.end); });
    }

    constexpr auto empty() const -> bool { return left > right || top > bottom; }

    constexpr auto with(const packed_float2& point) const -> Box {
        const auto x = static_cast<double>(point.x);
        const auto y = static_cast<double>(point.y);
        return joined({x, y, x, y});
    }

    constexpr auto joined(const Box& other) const -> Box { return {std::min(left, other.left), std::min(top, other.top), std::max(right, other.right), std::max(bottom, other.bottom)}; }

    constexpr auto shared(const Box& other) const -> Box { return {std::max(left, other.left), std::max(top, other.top), std::min(right, other.right), std::min(bottom, other.bottom)}; }

    constexpr auto grown(double margin) const -> Box { return {left - margin, top - margin, right + margin, bottom + margin}; }

    constexpr auto packed() const -> packed_float4 {
        const auto held = empty() ? Box{0.0, 0.0, 0.0, 0.0} : shared(endless());
        return {static_cast<float>(held.left), static_cast<float>(held.top), static_cast<float>(held.right), static_cast<float>(held.bottom)};
    }
};

struct Plane {
    std::array<double, 2> across{1.0, 0.0};
    std::array<double, 2> down{0.0, 1.0};
    std::array<double, 2> origin{};

    constexpr Plane() = default;

    constexpr Plane(std::array<double, 2> x, std::array<double, 2> y, std::array<double, 2> at)
        : across{x}, down{y}, origin{at} {}

    explicit constexpr Plane(const metal_packed_float3x2& matrix)
        : across{static_cast<double>(matrix.rows[0].x), static_cast<double>(matrix.rows[0].y)},
          down{static_cast<double>(matrix.rows[1].x), static_cast<double>(matrix.rows[1].y)},
          origin{static_cast<double>(matrix.rows[2].x), static_cast<double>(matrix.rows[2].y)} {}

    constexpr auto turned(double x, double y) const -> std::array<double, 2> { return {across[0] * x + down[0] * y, across[1] * x + down[1] * y}; }

    constexpr auto at(double x, double y) const -> std::array<double, 2> {
        const auto [moved_x, moved_y] = turned(x, y);
        return {moved_x + origin[0], moved_y + origin[1]};
    }

    constexpr auto operator*(const Plane& inner) const -> Plane { return {turned(inner.across[0], inner.across[1]), turned(inner.down[0], inner.down[1]), at(inner.origin[0], inner.origin[1])}; }

    constexpr auto around(const Box& box) const -> Box {
        const auto corners = std::array{at(box.left, box.top), at(box.right, box.top), at(box.left, box.bottom), at(box.right, box.bottom)};
        return box.empty()
                   ? box
                   : std::ranges::fold_left(corners, Box{}, [](const Box& held, const std::array<double, 2>& corner) static { return held.joined({corner[0], corner[1], corner[0], corner[1]}); });
    }

    constexpr auto packed() const -> metal_packed_float3x2 {
        const auto row = [](const std::array<double, 2>& values) static { return packed_float2{static_cast<float>(values[0]), static_cast<float>(values[1])}; };
        return {{row(across), row(down), row(origin)}};
    }
};

}
