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

struct Continued {
    std::size_t place;
    std::uint32_t chart;
    mesh_site site;
    mesh_continuation row;
    Eigen::Matrix<float, 3, 2> ways;
};

struct Drawn {
    mesh_window window;
    std::vector<mesh_site> sites;
    std::vector<Continued> continued;

    auto point(std::size_t place, const Placed& body [[clang::lifetimebound]]) const -> std::optional<Surface_point>;
};

struct Patch {
    Drawn drawn;
    std::uint32_t width;
    std::uint32_t height;
    std::vector<std::uint64_t> regions;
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

struct Atlas {
    std::shared_ptr<const Shape> shape;
    std::shared_ptr<const Charts> charts;
    mesh_raster raster;
    float pitch;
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

    auto shows(std::uint32_t triangle) const -> bool;
    auto texels(std::uint32_t triangle) const -> Eigen::Matrix<float, 2, 3>;
    auto steps(std::uint32_t triangle) const -> Eigen::Matrix<float, 3, 2>;
    auto cell(std::size_t index) const -> mesh_window;
    auto cells(const mesh_window& window) const -> std::vector<std::size_t>;
    auto draw(std::size_t index, const mesh_window& window, std::uint32_t body, std::span<mesh_site> sites) const -> void;
    auto drawn_part(std::size_t index, const mesh_window& window, std::uint32_t body) const -> Drawn;
    auto patch(std::size_t index) const -> Patch;
    auto beyond(const mesh_window& window, std::uint32_t reach, std::uint32_t body, std::span<const mesh_site> sites) const -> std::vector<Continued>;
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

    auto count() const -> std::size_t;
    auto stride(float width) const -> std::uint32_t;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto shared_part(const mesh_window& first, const mesh_window& second) -> mesh_window;

auto place_in(const mesh_window& window, const mesh_window& part, std::size_t place) -> std::size_t;

auto places_of(const mesh_places& places [[clang::lifetimebound]], bool surrounded) -> std::expected<Places, mesh_status>;

auto places_of(const mesh_places& places [[clang::lifetimebound]], std::optional<const Scene&> scene [[clang::lifetimebound]], bool surrounded) -> std::expected<Places, mesh_status>;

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

template <int Lanes, std::invocable<const Surface_point&> Measure, std::invocable<const Shape&, const Ball&> Settle>
auto refined(const Placed& body, const Patch& patch, const Accuracy& accuracy, const Measure& measure, const Settle& settle) -> std::vector<Eigen::Vector<float, Lanes>> {
    constexpr std::uint32_t largest = 64U;
    constexpr auto most_range = 8.0F;
    constexpr auto ridge = 1.0e-3F;
    const Shape& shape = *body.shape;
    const auto& sites = patch.drawn.sites;
    const auto across = patch.drawn.window.width;
    std::vector<std::optional<Eigen::Vector<float, Lanes>>> known(sites.size());
    std::vector<Eigen::Vector<float, Lanes>> values(sites.size(), Eigen::Vector<float, Lanes>::Zero());
    const auto texel = [&](std::uint32_t place) -> Eigen::Vector2f { return {static_cast<float>(place % across), static_cast<float>(place / across)}; };
    const auto sampled = [&](std::uint32_t place) -> Eigen::Vector<float, Lanes> {
        const auto taken = [&] { return patch.drawn.point(place, body).transform([&](const Surface_point& at) -> Eigen::Vector<float, Lanes> { return std::invoke(measure, at); }); };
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
            const bool inside = column < across && row < patch.drawn.window.height && patch.regions[row * across + column] == patch.regions[members.front()];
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
            const auto place = [&](std::uint32_t at) -> Eigen::Vector3f { return shape.corners(sites[at].triangle) * weights_of(sites[at]); };
            const auto box = std::ranges::fold_left(probes, Eigen::AlignedBox3f{}, [&](Eigen::AlignedBox3f held, std::uint32_t at) { return held.extend(place(at)); });
            return Ball{.center = box.center(), .facing = shape.edges().normals[sites[probes.back()].triangle], .radius = 0.625F * box.sizes().norm()};
        };
        const std::optional<Eigen::Vector<float, Lanes>> settled = std::invoke(settle, shape, around());
        const std::optional<Eigen::Matrix<float, Lanes, 4>> fit = settled                         ? settled.transform(level)
                                                                  : block.side == 1U              ? std::optional{level(sampled(members.front()))}
                                                                  : block.side <= accuracy.stride ? joined()
                                                                                                  : std::nullopt;
        std::ranges::for_each(
            fit, [&](const Eigen::Matrix<float, Lanes, 4>& corners) { std::ranges::for_each(members, [&](std::uint32_t place) { values[place] = corners * shares(texel(place)); }); });
        parted(block, std::max(block.side / 2U, 1U), members.first(fit ? 0UZ : members.size()), across, self);
    };
    const auto shown = [&](std::uint32_t place) { return patch.regions[place] != 0U && place % across < patch.width && place / across < patch.height; };
    auto drawn = std::views::indices(static_cast<std::uint32_t>(sites.size())) | std::views::filter(shown) | std::ranges::to<std::vector>();
    std::ranges::stable_sort(drawn, {}, [&](std::uint32_t place) { return patch.regions[place]; });
    parted({.x = 0U, .y = 0U, .side = cell_side}, largest, drawn, across, [&](const Block& block, const std::vector<std::uint32_t>& members) {
        const auto same = [&](std::uint32_t first, std::uint32_t second) { return patch.regions[first] == patch.regions[second]; };
        std::ranges::for_each(members | std::views::chunk_by(same), [&](const auto& region) { solve(block, std::span<const std::uint32_t>{region}); });
    });
    return values;
}

template <std::invocable<std::size_t, std::size_t> Visit>
auto over(const Patch& patch, const mesh_window& window, const Visit& visit) -> void {
    const auto& own = patch.drawn.window;
    each_texel(shared_part({.x = own.x, .y = own.y, .width = patch.width, .height = patch.height}, window), [&](std::uint32_t column, std::uint32_t row) {
        std::invoke(visit, std::size_t{row - window.y} * window.width + (column - window.x), std::size_t{row - own.y} * own.width + (column - own.x));
    });
}

// --- [PLACES]

template <typename Prepare>
auto each_shape(const Places& places, const Progress& progress, const Prepare& prepare) -> std::expected<void, mesh_status> {
    return places.held.visit(data::outcomes::Overloaded{
        [&](const Listed_places& held) {
            const auto& bodies = held.scene.get().bodies;
            const auto part = progress.part(1.0 / static_cast<double>(std::max(bodies.size(), 1UZ)));
            return data::outcomes::each(bodies, [&](const Placed& body) { return std::invoke(prepare, *body.shape, part); });
        },
        [&](const Charted_places& held) { return std::invoke(prepare, *held.body.shape, progress); }
    });
}

template <std::invocable<std::size_t, const mesh_site&, const std::optional<Surface_point>&> Visit>
auto each_place(const Places& places, const Progress& progress, const Visit& visit) -> std::expected<void, mesh_status> {
    return places.held.visit(data::outcomes::Overloaded{
        [&](const Listed_places& held) {
            return each(held.sites.size(), sites_per_task, progress, [&](std::size_t index) { std::invoke(visit, index, held.sites[index], held.scene.get().at(held.sites[index])); });
        },
        [&](const Charted_places& held) {
            const Atlas& atlas = held.atlas;
            const auto cells = atlas.cells(held.window);
            return each(cells.size(), 1UZ, progress, [&](std::size_t index) {
                const auto drawn = atlas.drawn_part(cells[index], held.window, held.index);
                std::ranges::for_each(std::views::indices(drawn.sites.size()),
                    [&](std::size_t texel) { std::invoke(visit, place_in(held.window, drawn.window, texel), drawn.sites[texel], drawn.point(texel, held.body)); });
            });
        }
    });
}

template <int Lanes, std::invocable<std::size_t, const Surface_point&> Measure, std::invocable<std::size_t, const Shape&, const Ball&> Settle, typename Write>
auto measured(const Places& places, std::span<const Accuracy> layers, const Progress& progress, const Measure& measure, const Settle& settle, const Write& write) -> std::expected<void, mesh_status> {
    const auto count = places.count();
    return places.held.visit(data::outcomes::Overloaded{
        [&](const Listed_places&) {
            return each_place(places, progress, [&](std::size_t index, const mesh_site&, const std::optional<Surface_point>& point) {
                std::ranges::for_each(std::views::indices(layers.size()), [&](std::size_t layer) {
                    std::invoke(write, layer * count + index, point.transform([&](const Surface_point& at) -> Eigen::Vector<float, Lanes> { return std::invoke(measure, layer, at); }));
                });
            });
        },
        [&](const Charted_places& held) {
            const Atlas& atlas = held.atlas;
            const auto cells = atlas.cells(held.window);
            return each(cells.size(), 1UZ, progress, [&](std::size_t index) {
                const auto patch = atlas.patch(cells[index]);
                std::ranges::for_each(std::views::indices(layers.size()), [&](std::size_t layer) {
                    const auto values = refined<Lanes>(
                        held.body,
                        patch,
                        layers[layer],
                        [&](const Surface_point& at) -> Eigen::Vector<float, Lanes> { return std::invoke(measure, layer, at); },
                        [&](const Shape& shape, const Ball& ball) -> std::optional<Eigen::Vector<float, Lanes>> { return std::invoke(settle, layer, shape, ball); });
                    over(patch, held.window, [&](std::size_t place, std::size_t texel) {
                        std::invoke(write, layer * count + place, patch.regions[texel] != 0U ? std::optional{values[texel]} : std::nullopt);
                    });
                });
            });
        }
    });
}

inline constexpr auto unsettled = [](std::size_t, const Shape&, const Ball&) static { return std::nullopt; };

}
