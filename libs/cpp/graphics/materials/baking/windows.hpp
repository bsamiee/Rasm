#pragma once

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <utility>
#include <vector>

#include "graphics/shading/kernel.h"

namespace graphics::materials {

// --- [TYPES] ---------------------------------------------------------------------------

struct Texels {
    std::int64_t x{};
    std::int64_t y{};

    constexpr auto operator[](int axis) const -> std::int64_t { return axis == 0 ? x : y; }

    constexpr auto longest() const -> std::int64_t { return std::max(x, y); }

    constexpr auto operator==(const Texels&) const -> bool = default;

    friend constexpr auto operator+(Texels a, Texels b) -> Texels { return {.x = a.x + b.x, .y = a.y + b.y}; }

    friend constexpr auto operator-(Texels a, Texels b) -> Texels { return {.x = a.x - b.x, .y = a.y - b.y}; }

    friend constexpr auto operator*(Texels a, std::int64_t scale) -> Texels { return {.x = a.x * scale, .y = a.y * scale}; }

    friend constexpr auto operator/(Texels a, std::int64_t scale) -> Texels { return {.x = a.x / scale, .y = a.y / scale}; }
};

struct Window {
    Texels first{};
    Texels size{};

    auto operator==(const Window&) const -> bool = default;

    auto end() const -> Texels { return first + size; }

    auto texels() const -> double { return static_cast<double>(size.x) * static_cast<double>(size.y); }

    auto spans(int axis, Texels extent) const -> bool { return first[axis] == 0 && size[axis] == extent[axis]; }

    auto joined(const Window& other) const -> Window {
        const Texels start{.x = std::min(first.x, other.first.x), .y = std::min(first.y, other.first.y)};
        const Texels stop{.x = std::max(end().x, other.end().x), .y = std::max(end().y, other.end().y)};
        return {.first = start, .size = stop - start};
    }
};

struct Tile {
    metal_grid_origin first;
    std::uint32_t width;
    std::uint32_t height;
    Texels lattice{.x = first.x, .y = first.y};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto remainder_of(std::int64_t value, std::int64_t divisor) -> std::int64_t { return (value % divisor + divisor) % divisor; }

inline auto floor_of(std::int64_t value, std::int64_t step) -> std::int64_t { return value - remainder_of(value, step); }

inline auto segments_of(std::int64_t first, std::int64_t size, std::int64_t length, std::int64_t step) -> std::vector<std::pair<std::int64_t, std::int64_t>> {
    const auto start = floor_of(first, length);
    return std::views::indices(static_cast<std::size_t>((first + size - start + length - 1) / length))
           | std::views::transform([=](std::size_t repeat) {
                 const auto near = std::max(first, start + static_cast<std::int64_t>(repeat) * length);
                 const auto far = std::min(first + size, start + (static_cast<std::int64_t>(repeat) + 1) * length);
                 return std::views::indices(static_cast<std::size_t>((far - near + step - 1) / step)) | std::views::transform([=](std::size_t index) {
                     const auto from = near + static_cast<std::int64_t>(index) * step;
                     return std::pair{from, std::min(step, far - from)};
                 });
             })
           | std::views::join
           | std::ranges::to<std::vector>();
}

inline auto tiles_in(const Window& window, Texels extent, std::int64_t step) -> std::vector<Tile> {
    const auto columns = segments_of(window.first.x, window.size.x, extent.x, step);
    const auto rows = segments_of(window.first.y, window.size.y, extent.y, step);
    return std::views::indices(columns.size() * rows.size()) | std::views::transform([&](std::size_t index) {
        const auto [left, width] = columns[index % columns.size()];
        const auto [top, height] = rows[index / columns.size()];
        return Tile{
            .first = {.x = static_cast<std::uint32_t>(remainder_of(left, extent.x)), .y = static_cast<std::uint32_t>(remainder_of(top, extent.y))},
            .width = static_cast<std::uint32_t>(width),
            .height = static_cast<std::uint32_t>(height),
            .lattice = {.x = left, .y = top}
        };
    }) | std::ranges::to<std::vector>();
}

inline auto parts_of(const Window& window, Texels side) -> std::vector<Window> {
    const auto columns = segments_of(0, window.size.x, window.size.x, side.x);
    const auto rows = segments_of(0, window.size.y, window.size.y, side.y);
    return std::views::indices(columns.size() * rows.size()) | std::views::transform([&](std::size_t index) {
        const auto [left, width] = columns[index % columns.size()];
        const auto [top, height] = rows[index / columns.size()];
        return Window{.first = window.first + Texels{.x = left, .y = top}, .size = {.x = width, .y = height}};
    }) | std::ranges::to<std::vector>();
}

}
