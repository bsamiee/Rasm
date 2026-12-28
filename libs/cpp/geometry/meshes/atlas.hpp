#pragma once

#include <Eigen/Core>
#include <Eigen/Geometry>
#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <variant>
#include <vector>

#include "atlas.h"
#include "data/outcomes/overloaded.hpp"
#include "data/outcomes/traversal.hpp"
#include "scene.hpp"

namespace geometry::meshes {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr std::uint32_t cell_side = 64U;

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

struct Continued {
    std::size_t place;
    std::uint32_t chart;
    mesh_site site;
    mesh_continuation row;
    Eigen::Matrix<float, 3, 2> ways;
};

struct Place {
    mesh_site site;
    std::uint32_t chart;
    std::optional<Surface_point> point;
};

struct Patch {
    mesh_window window;
    std::vector<mesh_site> sites;
    std::vector<std::uint64_t> regions;
    std::vector<Continued> continued;

    auto point(std::size_t texel, const Placed& body [[clang::lifetimebound]]) const -> std::optional<Surface_point>;
};

struct Accuracy {
    float error;
    float width;
};

struct Ball {
    Eigen::Vector3f center;
    Eigen::Vector3f facing;
    float radius;
};

struct Unsettled {
    static constexpr auto operator()(std::size_t, const Shape&, const Ball&) -> std::nullopt_t { return std::nullopt; }
};

struct Atlas {
    std::shared_ptr<const Shape> shape;
    std::shared_ptr<const Charts> charts;
    mesh_raster raster{};
    float pitch{};
    Bins drawn;
    Bins borders;
    Deferred<std::vector<Crossing>> crossings;
    Deferred<std::vector<std::uint8_t>> overlaid;
    Deferred<std::vector<std::optional<Cell_reach>>> reaches;

    auto columns() const -> std::uint32_t { return (raster.width + cell_side - 1U) / cell_side; }

    auto rows() const -> std::uint32_t { return (raster.height + cell_side - 1U) / cell_side; }

    auto whole() const -> mesh_window { return {.x = 0U, .y = 0U, .width = raster.width, .height = raster.height}; }

    auto contains(const mesh_window& window) const -> bool {
        return window.x <= raster.width && window.width <= raster.width - window.x && window.y <= raster.height && window.height <= raster.height - window.y;
    }

    auto lies_within(const Eigen::Vector2f& texel) const -> bool {
        return texel.x() >= 0.0F && texel.x() < static_cast<float>(raster.width) && texel.y() >= 0.0F && texel.y() < static_cast<float>(raster.height);
    }

    auto lies_on(const Scene& scene, std::uint32_t body) const -> bool { return body < scene.bodies.size() && scene.bodies[body].shape == shape; }

    auto shows(std::uint32_t triangle) const -> bool { return raster.slot == absent || shape->slot(triangle) == raster.slot; }

    auto texels(std::uint32_t triangle) const -> Eigen::Matrix<float, 2, 3> {
        const Eigen::Vector2f scale{static_cast<float>(raster.width), -static_cast<float>(raster.height)};
        return scale.asDiagonal() * (shape->mapped(triangle).colwise() - Eigen::Vector2f{raster.corner.x, raster.corner.y + 1.0F});
    }

    auto steps(std::uint32_t triangle) const -> Eigen::Matrix<float, 3, 2> {
        const auto [scaled, determinant] = shape->rates(triangle, texels(triangle));
        return determinant != 0.0F ? Eigen::Matrix<float, 3, 2>{scaled / determinant} : Eigen::Matrix<float, 3, 2>::Zero();
    }

    auto cell(std::size_t index) const -> mesh_window {
        const auto column = static_cast<std::uint32_t>(index % columns()) * cell_side;
        const auto row = static_cast<std::uint32_t>(index / columns()) * cell_side;
        return {.x = column, .y = row, .width = std::min(cell_side, raster.width - column), .height = std::min(cell_side, raster.height - row)};
    }

    auto cells(const mesh_window& window) const -> std::vector<std::size_t>;
    auto draw(std::size_t index, const mesh_window& window, std::uint32_t body, std::span<mesh_site> sites) const -> void;
    auto beyond(const mesh_window& window, std::uint32_t reach, std::uint32_t body, std::span<const mesh_site> sites) const -> std::vector<Continued>;
    auto patch(const mesh_window& window, std::uint32_t body, std::uint32_t reach) const -> Patch;
    auto place(const Patch& patch, std::size_t texel, const Placed& body [[clang::lifetimebound]]) const -> Place;
    auto continued(const mesh_window& window, std::uint32_t reach, const Progress& progress) const -> std::expected<std::vector<mesh_continuation>, mesh_status>;
    auto windows(const std::function<bool(std::size_t, const Cell_reach&)>& changed, const Progress& progress) const -> std::expected<std::vector<mesh_window>, mesh_status>;
};

}

struct mesh_atlas : geometry::meshes::Atlas {};

namespace geometry::meshes {

struct Listed_places {
    std::reference_wrapper<const Scene> scene;
    std::span<const mesh_site> sites;
};

struct Charted_places {
    std::reference_wrapper<const Atlas> atlas;
    Placed body;
    std::uint32_t index;
    mesh_window window;
};

struct Places {
    std::variant<Listed_places, Charted_places> held;
    std::size_t count;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto places_of(const mesh_places& places [[clang::lifetimebound]], bool surrounded, std::optional<const Scene&> around [[clang::lifetimebound]] = {}) -> std::expected<Places, mesh_status>;

// --- [WINDOWS]

auto shared_part(const mesh_window& first, const mesh_window& second) -> mesh_window;

inline auto holds(const mesh_window& window, std::uint32_t column, std::uint32_t row) -> bool {
    return column >= window.x && column - window.x < window.width && row >= window.y && row - window.y < window.height;
}

inline auto index_in(const mesh_window& window, std::uint32_t column, std::uint32_t row) -> std::size_t { return std::size_t{row - window.y} * window.width + (column - window.x); }

template <std::invocable<std::uint32_t, std::uint32_t> Visit>
auto each_texel(const mesh_window& window, const Visit& visit) -> void {
    std::ranges::for_each(std::views::iota(window.y, window.y + window.height),
        [&](std::uint32_t row) { std::ranges::for_each(std::views::iota(window.x, window.x + window.width), [&](std::uint32_t column) { std::invoke(visit, column, row); }); });
}

// --- [REFINING]

inline auto rays_for(float error) -> std::uint32_t {
    constexpr auto least = 16.0F;
    constexpr auto most = 65536.0F;
    return static_cast<std::uint32_t>(std::clamp(std::ceil(std::pow(std::max(error, std::numeric_limits<float>::min()), -4.0F / 3.0F)), least, most));
}

inline auto stride_of(float width, float pitch) -> std::uint32_t {
    constexpr auto most = static_cast<float>(cell_side);
    return width > 0.0F && pitch > 0.0F ? std::bit_floor(static_cast<std::uint32_t>(std::clamp(width / pitch, 1.0F, most))) : cell_side;
}

template <int Lanes, std::invocable<const Surface_point&> Measure, std::invocable<const Shape&, const Ball&> Settle>
auto refined(const Placed& body, const Patch& patch, const mesh_window& wanted, float error, std::uint32_t stride, const Measure& measure, const Settle& settle)
    -> std::vector<Eigen::Vector<float, Lanes>> {
    struct Part {
        mesh_window block;
        std::vector<std::uint32_t> members;
    };

    constexpr mesh_window cell{.x = 0U, .y = 0U, .width = cell_side, .height = cell_side};
    constexpr auto most_range = 8.0F;
    constexpr auto ridge = 1.0e-3F;
    const Shape& shape = *body.shape;
    const auto across = patch.window.width;
    std::vector<std::optional<Eigen::Vector<float, Lanes>>> known(patch.sites.size());
    std::vector<Eigen::Vector<float, Lanes>> values(patch.sites.size(), Eigen::Vector<float, Lanes>::Zero());
    const auto region = [&](std::uint32_t place) { return patch.regions[place]; };
    const auto texel = [&](std::uint32_t place) -> Eigen::Vector2f { return Eigen::Vector2<std::uint32_t>{place % across, place / across}.cast<float>(); };
    const auto inside = [&](const mesh_window& block) { return [&, block](std::uint32_t place) { return holds(block, place % across, place / across); }; };
    const auto asked = [&](const auto& members) { return std::ranges::any_of(members, inside(wanted)); };
    const auto sampled = [&](std::uint32_t place) -> Eigen::Vector<float, Lanes> {
        const auto taken = [&] { return patch.point(place, body).transform([&](const Surface_point& at) -> Eigen::Vector<float, Lanes> { return std::invoke(measure, at); }); };
        known[place] = known[place].or_else(taken);
        return *known[place];
    };
    const auto solve = [&](this const auto& self, const mesh_window& block, std::span<const std::uint32_t> members) -> void {
        const auto side = static_cast<float>(block.width);
        const Eigen::Vector2f origin{static_cast<float>(block.x), static_cast<float>(block.y)};
        const auto lattice = [&](std::uint32_t corner) -> Eigen::Vector2f { return origin + side * Eigen::Vector2<std::uint32_t>{corner % 2U, corner / 2U}.cast<float>(); };
        const auto own = [&](std::uint32_t corner) -> std::optional<std::uint32_t> {
            const auto column = block.x + corner % 2U * block.width;
            const auto row = block.y + corner / 2U * block.height;
            const bool same = column < across && row < patch.window.height && region(row * across + column) == region(members.front());
            return same ? std::optional{row * across + column} : std::nullopt;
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
            const bool fits = (corners * weights - found).cwiseAbs().maxCoeff() <= error && (found.rowwise().maxCoeff() - found.rowwise().minCoeff()).maxCoeff() <= most_range * error;
            return fits ? std::optional{corners} : std::nullopt;
        };
        const auto level = [](const Eigen::Vector<float, Lanes>& value) static -> Eigen::Matrix<float, Lanes, 4> { return value.template replicate<1, 4>(); };
        const auto around = [&] {
            const auto place = [&](std::uint32_t at) -> Eigen::Vector3f { return shape.corners(patch.sites[at].triangle) * weights_of(patch.sites[at]); };
            const auto box = std::ranges::fold_left(probes, Eigen::AlignedBox3f{}, [&](Eigen::AlignedBox3f held, std::uint32_t at) { return held.extend(place(at)); });
            return Ball{.center = box.center(), .facing = shape.edges().normals[patch.sites[probes.back()].triangle], .radius = 0.625F * box.sizes().norm()};
        };
        const std::optional<Eigen::Vector<float, Lanes>> settled = std::invoke(settle, shape, around());
        const std::optional<Eigen::Matrix<float, Lanes, 4>> fit = settled                 ? settled.transform(level)
                                                                  : block.width == 1U     ? std::optional{level(sampled(members.front()))}
                                                                  : block.width <= stride ? joined()
                                                                                          : std::nullopt;
        std::ranges::for_each(
            fit, [&](const Eigen::Matrix<float, Lanes, 4>& corners) { std::ranges::for_each(members, [&](std::uint32_t place) { values[place] = corners * shares(texel(place)); }); });
        const auto half = block.width / 2U;
        const auto quarter = [&](std::uint32_t corner) {
            const mesh_window part{.x = block.x + corner % 2U * half, .y = block.y + corner / 2U * half, .width = half, .height = half};
            return Part{.block = part, .members = members | std::views::filter(inside(part)) | std::ranges::to<std::vector>()};
        };
        const auto parts = std::views::indices(fit ? 0U : 4U) | std::views::transform(quarter) | std::ranges::to<std::vector>();
        std::ranges::for_each(parts | std::views::filter([&](const Part& part) { return asked(part.members); }), [&](const Part& part) { self(part.block, part.members); });
    };
    auto drawn = std::views::indices(static_cast<std::uint32_t>(patch.sites.size())) | std::views::filter(inside(cell)) | std::views::filter([&](std::uint32_t place) {
        return region(place) != 0U;
    }) | std::ranges::to<std::vector>();
    std::ranges::stable_sort(drawn, {}, region);
    std::ranges::for_each(drawn | std::views::chunk_by([&](std::uint32_t first, std::uint32_t second) { return region(first) == region(second); }) | std::views::filter(asked),
        [&](const auto& members) { solve(cell, std::span<const std::uint32_t>{members}); });
    return values;
}

// --- [PLACES]

template <typename Prepare>
auto each_shape(const Places& places, const Progress& progress, const Prepare& prepare) -> std::expected<void, mesh_status> {
    return places.held.visit(data::outcomes::Overloaded{
        [&](const Listed_places& held) {
            const auto& bodies = held.scene.get().bodies;
            std::vector<std::uint8_t> named(bodies.size() + 1UZ);
            std::ranges::for_each(held.sites, [&](const mesh_site& site) { named[std::min<std::size_t>(site.body, bodies.size())] = 1U; });
            const auto asked = std::views::indices(bodies.size()) | std::views::filter([&](std::size_t body) { return named[body] != 0U; }) | std::ranges::to<std::vector>();
            return data::outcomes::each(asked, [&](std::size_t body) { return std::invoke(prepare, *bodies[body].shape, progress.part(1.0 / static_cast<double>(asked.size()))); });
        },
        [&](const Charted_places& held) { return std::invoke(prepare, *held.body.shape, progress); }
    });
}

template <std::invocable<std::size_t, const Place&> Visit>
auto each_place(const Places& places, const Progress& progress, const Visit& visit) -> std::expected<void, mesh_status> {
    return places.held.visit(data::outcomes::Overloaded{
        [&](const Listed_places& held) {
            return each(held.sites.size(), sites_per_task, progress, [&](std::size_t index) {
                std::invoke(visit, index, Place{.site = held.sites[index], .chart = 0U, .point = held.scene.get().at(held.sites[index])});
            });
        },
        [&](const Charted_places& held) {
            const Atlas& atlas = held.atlas;
            const auto cells = atlas.cells(held.window);
            return each(cells.size(), 1UZ, progress, [&](std::size_t index) {
                const auto patch = atlas.patch(shared_part(atlas.cell(cells[index]), held.window), held.index, atlas.raster.reach);
                each_texel(patch.window,
                    [&](std::uint32_t column, std::uint32_t row) { std::invoke(visit, index_in(held.window, column, row), atlas.place(patch, index_in(patch.window, column, row), held.body)); });
            });
        }
    });
}

template <int Lanes, std::invocable<std::size_t, const Surface_point&> Measure, typename Write, std::invocable<std::size_t, const Shape&, const Ball&> Settle = Unsettled>
auto measured(const Places& places, std::span<const Accuracy> layers, const Progress& progress, const Measure& measure, const Write& write, const Settle& settle = {})
    -> std::expected<void, mesh_status> {
    const auto measured_at = [&](std::size_t layer) { return [&, layer](const Surface_point& at) -> Eigen::Vector<float, Lanes> { return std::invoke(measure, layer, at); }; };
    return places.held.visit(data::outcomes::Overloaded{
        [&](const Listed_places&) {
            return each_place(places, progress, [&](std::size_t index, const Place& at) {
                std::ranges::for_each(std::views::indices(layers.size()), [&](std::size_t layer) { std::invoke(write, layer * places.count + index, at.point.transform(measured_at(layer))); });
            });
        },
        [&](const Charted_places& held) {
            const Atlas& atlas = held.atlas;
            const auto cells = atlas.cells(held.window);
            return each(cells.size(), 1UZ, progress, [&](std::size_t index) {
                const auto own = atlas.cell(cells[index]);
                const auto wanted = shared_part(own, held.window);
                const auto patch = atlas.patch(shared_part({.x = own.x, .y = own.y, .width = own.width + 1U, .height = own.height + 1U}, atlas.whole()), 0U, atlas.raster.reach);
                std::ranges::for_each(std::views::indices(layers.size()), [&](std::size_t layer) {
                    const auto values = refined<Lanes>(held.body,
                        patch,
                        {.x = wanted.x - own.x, .y = wanted.y - own.y, .width = wanted.width, .height = wanted.height},
                        layers[layer].error,
                        stride_of(layers[layer].width, atlas.pitch),
                        measured_at(layer),
                        [&](const Shape& shape, const Ball& ball) -> std::optional<Eigen::Vector<float, Lanes>> { return std::invoke(settle, layer, shape, ball); });
                    each_texel(wanted, [&](std::uint32_t column, std::uint32_t row) {
                        const auto texel = index_in(patch.window, column, row);
                        std::invoke(write, layer * places.count + index_in(held.window, column, row), patch.regions[texel] != 0U ? std::optional{values[texel]} : std::nullopt);
                    });
                });
            });
        }
    });
}

}
