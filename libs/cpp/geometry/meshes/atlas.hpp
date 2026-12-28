#pragma once

#include <Eigen/Core>
#include <Eigen/Geometry>
#include <algorithm>
#include <array>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <vector>

#include "atlas.h"
#include "scene.hpp"

namespace geometry::meshes {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr std::uint32_t cell_side = 128U;

// --- [TYPES] ---------------------------------------------------------------------------

struct Charts {
    std::vector<std::uint32_t> numbers;
    std::vector<std::uint32_t> regions;
    std::vector<std::array<bool, 3>> joined;
};

struct Crossing {
    std::size_t from;
    std::size_t to;

    auto operator<=>(const Crossing&) const = default;
};

struct Cell_reach {
    Eigen::AlignedBox3f bounds;
    Eigen::Vector3f facing;
    float spread;
};

struct Bins {
    std::vector<std::size_t> starts;
    std::vector<std::uint32_t> items;

    auto of(std::size_t cell) const [[clang::lifetimebound]] -> std::span<const std::uint32_t> { return std::span{items}.subspan(starts[cell], starts[cell + 1UZ] - starts[cell]); }
};

struct Patch {
    mesh_window window;
    std::uint32_t width;
    std::uint32_t height;
    std::vector<mesh_site> sites;
    std::vector<std::uint32_t> regions;
};

struct Continued {
    std::size_t place;
    mesh_site site;
    mesh_continuation row;
};

}

struct mesh_atlas {
    std::shared_ptr<const geometry::meshes::Shape> shape;
    std::shared_ptr<const geometry::meshes::Charts> charts;
    mesh_raster raster;
    float pitch;
    geometry::meshes::Bins drawn;
    geometry::meshes::Bins borders;
    geometry::meshes::Deferred<std::vector<geometry::meshes::Crossing>> crossings;
    geometry::meshes::Deferred<std::vector<std::uint8_t>> overlaid;
    geometry::meshes::Deferred<std::vector<std::optional<geometry::meshes::Cell_reach>>> reaches;

    auto columns() const -> std::uint32_t { return (raster.width + geometry::meshes::cell_side - 1U) / geometry::meshes::cell_side; }

    auto rows() const -> std::uint32_t { return (raster.height + geometry::meshes::cell_side - 1U) / geometry::meshes::cell_side; }

    auto whole() const -> mesh_window { return {.x = 0U, .y = 0U, .width = raster.width, .height = raster.height}; }

    auto contains(const mesh_window& window) const -> bool {
        return window.x <= raster.width && window.width <= raster.width - window.x && window.y <= raster.height && window.height <= raster.height - window.y;
    }

    auto lies_on(const geometry::meshes::Scene& scene, std::uint32_t body) const -> bool { return body < scene.bodies.size() && scene.bodies[body].shape == shape; }

    auto shows(std::uint32_t triangle) const -> bool;
    auto texels(std::uint32_t triangle) const -> Eigen::Matrix<float, 2, 3>;
    auto steps(std::uint32_t triangle) const -> Eigen::Matrix<float, 3, 2>;
    auto cell(std::size_t index) const -> mesh_window;
    auto cells(const mesh_window& window) const -> std::vector<std::size_t>;
    auto draw(std::size_t index, const mesh_window& window, std::uint32_t body, std::span<mesh_site> sites) const -> void;
    auto patch(std::size_t index) const -> geometry::meshes::Patch;
    auto beyond(const mesh_window& window, std::uint32_t reach, std::uint32_t body, std::span<mesh_site> sites) const -> std::vector<geometry::meshes::Continued>;
    auto continued(const mesh_window& window, std::uint32_t reach) const -> std::vector<mesh_continuation>;
    auto reached() const [[clang::lifetimebound]] -> const std::vector<std::optional<geometry::meshes::Cell_reach>>&;
    auto windows(const std::vector<std::size_t>& found) const -> std::vector<mesh_window>;
};

namespace geometry::meshes {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto shared_part(const mesh_window& first, const mesh_window& second) -> mesh_window;

template <std::invocable<std::uint32_t, std::uint32_t> Visit>
auto each_texel(const mesh_window& window, const Visit& visit) -> void {
    std::ranges::for_each(std::views::iota(window.y, window.y + window.height),
        [&](std::uint32_t row) { std::ranges::for_each(std::views::iota(window.x, window.x + window.width), [&](std::uint32_t column) { std::invoke(visit, column, row); }); });
}

}
