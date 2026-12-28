#pragma once

#include <Eigen/Core>
#include <Eigen/Geometry>
#include <Eigen/LU>
#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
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
    std::vector<std::uint32_t> mirrored;

    auto stated(std::uint32_t triangle) const -> std::uint32_t { return numbers[triangle] | mirrored[numbers[triangle]]; }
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

struct Accuracy {
    float error;
    std::uint32_t stride;
};

struct Ball {
    Eigen::Vector3f center;
    Eigen::Vector3f facing;
    float radius;
};

struct Block {
    std::uint32_t x;
    std::uint32_t y;
    std::uint32_t side;

    auto holds(std::uint32_t column, std::uint32_t row) const -> bool { return column >= x && column < x + side && row >= y && row < y + side; }
};

struct Continued {
    std::size_t place;
    std::uint32_t chart;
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

    auto lies_within(const Eigen::Vector2f& texel) const -> bool {
        return texel.x() >= 0.0F && texel.x() < static_cast<float>(raster.width) && texel.y() >= 0.0F && texel.y() < static_cast<float>(raster.height);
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
    auto windows(const std::function<bool(std::size_t, const geometry::meshes::Cell_reach&)>& changed) const -> std::vector<mesh_window>;
};

namespace geometry::meshes {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto shared_part(const mesh_window& first, const mesh_window& second) -> mesh_window;

template <std::invocable<std::uint32_t, std::uint32_t> Visit>
auto each_texel(const mesh_window& window, const Visit& visit) -> void {
    std::ranges::for_each(std::views::iota(window.y, window.y + window.height),
        [&](std::uint32_t row) { std::ranges::for_each(std::views::iota(window.x, window.x + window.width), [&](std::uint32_t column) { std::invoke(visit, column, row); }); });
}

// --- [REFINING]

inline auto stride_of(float width, float pitch) -> std::uint32_t {
    constexpr auto most = 64.0F;
    return width > 0.0F && pitch > 0.0F ? std::bit_floor(static_cast<std::uint32_t>(std::clamp(width / pitch, 1.0F, most))) : static_cast<std::uint32_t>(most);
}

inline auto rays_for(float error) -> std::uint32_t {
    constexpr auto least = 16.0F;
    constexpr auto most = 65536.0F;
    return static_cast<std::uint32_t>(std::clamp(std::ceil(std::pow(std::max(error, std::numeric_limits<float>::min()), -4.0F / 3.0F)), least, most));
}

template <std::invocable<const Block&, const std::vector<std::uint32_t>&> Visit>
auto parted(const Block& block, std::uint32_t side, std::span<const std::uint32_t> members, std::uint32_t across, const Visit& visit) -> void {
    const auto count = block.side / side;
    std::ranges::for_each(std::views::indices(count * count), [&](std::uint32_t index) {
        const Block part{.x = block.x + index % count * side, .y = block.y + index / count * side, .side = side};
        const auto inside = members | std::views::filter([&](std::uint32_t place) { return part.holds(place % across, place / across); }) | std::ranges::to<std::vector>();
        std::ranges::for_each(std::views::single(part) | std::views::take(inside.empty() ? 0 : 1), [&](const Block& held) { std::invoke(visit, held, inside); });
    });
}

template <int Lanes, typename Measure, typename Settle>
auto refined(const Shape& shape, const Patch& patch, const Accuracy& accuracy, const Measure& measure, const Settle& settle) -> std::vector<Eigen::Vector<float, Lanes>> {
    constexpr std::uint32_t largest = 64U;
    constexpr auto most_range = 8.0F;
    constexpr auto ridge = 1.0e-3F;
    const auto across = patch.window.width;
    std::vector<std::optional<Eigen::Vector<float, Lanes>>> known(patch.sites.size());
    std::vector<Eigen::Vector<float, Lanes>> values(patch.sites.size(), Eigen::Vector<float, Lanes>::Zero());
    const auto texel = [&](std::uint32_t place) -> Eigen::Vector2f { return {static_cast<float>(place % across), static_cast<float>(place / across)}; };
    const auto sampled = [&](std::uint32_t place) -> Eigen::Vector<float, Lanes> {
        const auto taken = [&] { return std::optional<Eigen::Vector<float, Lanes>>{std::invoke(measure, patch.sites[place].triangle, weights_of(patch.sites[place]))}; };
        known[place] = known[place].or_else(taken);
        return *known[place];
    };
    const auto solve = [&](this const auto& self, const Block& block, std::span<const std::uint32_t> members) -> void {
        const auto side = static_cast<float>(block.side);
        const Eigen::Vector2f origin{static_cast<float>(block.x), static_cast<float>(block.y)};
        const auto lattice = [&](std::uint32_t corner) -> Eigen::Vector2f { return origin + side * Eigen::Vector2f{static_cast<float>(corner % 2U), static_cast<float>(corner / 2U)}; };
        const auto own = [&](std::uint32_t corner) -> std::optional<std::uint32_t> {
            const auto column = block.x + corner % 2U * block.side;
            const auto row = block.y + corner / 2U * block.side;
            const bool inside = column < across && row < patch.window.height && patch.regions[row * across + column] == patch.regions[members.front()];
            return inside ? std::optional{row * across + column} : std::nullopt;
        };
        const auto nearest = [&](const Eigen::Vector2f& target) { return *std::ranges::min_element(members, {}, [&](std::uint32_t place) { return (texel(place) - target).squaredNorm(); }); };
        const auto probe = [&](std::uint32_t corner) {
            const auto held = own(corner);
            return held ? *held : nearest(lattice(corner));
        };
        const auto shares = [&](const Eigen::Vector2f& at) -> Eigen::Vector4f {
            const Eigen::Vector2f share = (at - origin) / side;
            return {(1.0F - share.x()) * (1.0F - share.y()), share.x() * (1.0F - share.y()), (1.0F - share.x()) * share.y(), share.x() * share.y()};
        };
        const std::array probes{probe(0U), probe(1U), probe(2U), probe(3U), nearest(origin + Eigen::Vector2f::Constant(0.5F * side))};
        const auto joined = [&] -> std::optional<Eigen::Matrix<float, Lanes, 4>> {
            Eigen::Matrix<float, Lanes, 5> found;
            Eigen::Matrix<float, 2, 5> places;
            Eigen::Matrix<float, 4, 5> weights;
            std::ranges::for_each(std::views::indices(5), [&](int index) {
                const auto place = probes[static_cast<std::size_t>(index)];
                found.col(index) = sampled(place);
                places.col(index) = texel(place);
                weights.col(index) = shares(texel(place));
            });
            const Eigen::Vector<float, Lanes> level = found.rowwise().mean();
            const Eigen::Vector2f middle = places.rowwise().mean();
            const Eigen::Matrix<float, 2, 5> away = places.colwise() - middle;
            const Eigen::Matrix2f spread = away * away.transpose() + ridge * side * side * Eigen::Matrix2f::Identity();
            const Eigen::Matrix<float, Lanes, 2> plane = (found.colwise() - level) * away.transpose() * spread.inverse();
            Eigen::Matrix<float, Lanes, 4> corners;
            std::ranges::for_each(std::views::indices(4U), [&](std::uint32_t corner) {
                corners.col(corner) = own(corner) ? Eigen::Vector<float, Lanes>{found.col(corner)} : Eigen::Vector<float, Lanes>{level + plane * (lattice(corner) - middle)};
            });
            const bool holds =
                (corners * weights - found).cwiseAbs().maxCoeff() <= accuracy.error && (found.rowwise().maxCoeff() - found.rowwise().minCoeff()).maxCoeff() <= most_range * accuracy.error;
            return holds ? std::optional{corners} : std::nullopt;
        };
        const auto level = [](const Eigen::Vector<float, Lanes>& value) static -> Eigen::Matrix<float, Lanes, 4> { return value.template replicate<1, 4>(); };
        const auto around = [&] {
            const auto place = [&](std::uint32_t at) -> Eigen::Vector3f { return shape.corners(patch.sites[at].triangle) * weights_of(patch.sites[at]); };
            const auto box = std::ranges::fold_left(probes, Eigen::AlignedBox3f{}, [&](Eigen::AlignedBox3f held, std::uint32_t at) { return held.extend(place(at)); });
            return Ball{.center = box.center(), .facing = shape.edges().normals[patch.sites[probes.back()].triangle], .radius = 0.625F * box.sizes().norm()};
        };
        const std::optional<Eigen::Vector<float, Lanes>> settled = std::invoke(settle, around());
        const std::optional<Eigen::Matrix<float, Lanes, 4>> fit = settled                         ? settled.transform(level)
                                                                  : block.side == 1U              ? std::optional{level(sampled(members.front()))}
                                                                  : block.side <= accuracy.stride ? joined()
                                                                                                  : std::nullopt;
        std::ranges::for_each(
            fit, [&](const Eigen::Matrix<float, Lanes, 4>& corners) { std::ranges::for_each(members, [&](std::uint32_t place) { values[place] = corners * shares(texel(place)); }); });
        parted(block, std::max(block.side / 2U, 1U), members.first(fit ? 0UZ : members.size()), across, self);
    };
    const auto shown = [&](std::uint32_t place) { return patch.regions[place] != 0U && place % across < patch.width && place / across < patch.height; };
    auto drawn = std::views::indices(static_cast<std::uint32_t>(patch.sites.size())) | std::views::filter(shown) | std::ranges::to<std::vector>();
    std::ranges::stable_sort(drawn, {}, [&](std::uint32_t place) { return patch.regions[place]; });
    parted({.x = 0U, .y = 0U, .side = cell_side}, largest, drawn, across, [&](const Block& block, const std::vector<std::uint32_t>& members) {
        const auto same = [&](std::uint32_t first, std::uint32_t second) { return patch.regions[first] == patch.regions[second]; };
        std::ranges::for_each(members | std::views::chunk_by(same), [&](const auto& region) { solve(block, std::span<const std::uint32_t>{region}); });
    });
    return values;
}

template <std::invocable<std::size_t, std::size_t> Visit>
auto over(const Patch& patch, const mesh_window& window, const Visit& visit) -> void {
    each_texel(shared_part({.x = patch.window.x, .y = patch.window.y, .width = patch.width, .height = patch.height}, window), [&](std::uint32_t column, std::uint32_t row) {
        std::invoke(visit, std::size_t{row - window.y} * window.width + (column - window.x), std::size_t{row - patch.window.y} * patch.window.width + (column - patch.window.x));
    });
}

template <int Lanes, std::invocable<std::size_t, std::uint32_t, const Eigen::Vector3f&> Measure, typename Settle, typename Write>
auto mapped(const mesh_atlas& atlas, const mesh_window& window, std::span<const Accuracy> layers, const Progress& progress, const Measure& measure, const Settle& settle, const Write& write)
    -> mesh_status {
    const auto cells = atlas.cells(window);
    return each(cells.size(), 1UZ, progress, [&](std::size_t index) {
        const auto patch = atlas.patch(cells[index]);
        std::ranges::for_each(std::views::indices(layers.size()), [&](std::size_t layer) {
            const auto values = refined<Lanes>(
                *atlas.shape,
                patch,
                layers[layer],
                [&](std::uint32_t triangle, const Eigen::Vector3f& weights) -> Eigen::Vector<float, Lanes> { return std::invoke(measure, layer, triangle, weights); },
                [&](const Ball& ball) -> std::optional<Eigen::Vector<float, Lanes>> { return std::invoke(settle, layer, ball); });
            over(patch, window, [&](std::size_t place, std::size_t texel) {
                std::invoke(write, layer * window.width * window.height + place, patch.regions[texel] != 0U ? std::optional{values[texel]} : std::nullopt);
            });
        });
    });
}

}
