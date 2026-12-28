#pragma once

#include <Eigen/Core>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <optional>
#include <span>
#include <vector>

#include "atlas.h"
#include "scene.hpp"

// --- [TYPES] ---------------------------------------------------------------------------

namespace geometry::meshes {

struct Crossing {
    std::size_t from;
    std::size_t to;
};

}

struct mesh_atlas {
    std::shared_ptr<const geometry::meshes::Shape> shape;
    mesh_raster raster;
    std::vector<std::uint32_t> charts;
    std::vector<std::uint32_t> drawn;
    std::vector<std::size_t> starts;
    std::vector<std::uint32_t> borders;
    float pitch;
    std::unique_ptr<geometry::meshes::Deferred<std::vector<geometry::meshes::Crossing>>> crossings;

    auto texels(std::uint32_t triangle) const -> Eigen::Matrix<float, 2, 3>;
    auto steps(std::uint32_t triangle) const -> Eigen::Matrix<float, 3, 2>;
    auto sites(const mesh_window& window, std::uint32_t body, std::span<mesh_site> sites, std::span<std::uint32_t> numbers) const -> mesh_status;
    auto traced(const mesh_window& window, std::uint32_t reach, std::span<mesh_continuation> continuations) const -> mesh_status;
    auto continued(const mesh_window& window, std::uint32_t reach, std::span<mesh_continuation> continuations) const -> mesh_status;

private:
    auto border_crossings() const -> std::vector<geometry::meshes::Crossing>;

    auto landing(const mesh_continuation& continuation) const -> std::optional<std::size_t>;
};

namespace geometry::meshes {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr std::uint32_t band_rows = 32U;

}
