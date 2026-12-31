#pragma once

#include <algorithm>
#include <array>
#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <variant>
#include <vector>

#include <Eigen/Core>
#include <Eigen/Geometry>

#include "data/outcomes/overloaded.hxx"
#include "data/outcomes/traversal.hxx"

#include "scene.hxx"

namespace geometry::meshes {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr std::uint32_t cell_side = 64U;

// --- [TYPES] ---------------------------------------------------------------------------

struct Cell_reach {
    Eigen::AlignedBox3f bounds;
    Eigen::Vector3f facing;
    float spread{};
};

struct Place {
    mesh_site site{};
    std::uint32_t chart{};
    std::optional<Surface_point> point;
};

struct Way {
    std::size_t place{};
    std::uint32_t chart{};
    Eigen::Matrix<float, 3, 2> axes;
};

struct Patch {
    std::vector<mesh_site> sites;
    std::vector<Way> ways;
    std::vector<std::uint64_t> regions;
    mesh_window window{};
    mesh_window wanted{};
    float pitch{};

    auto point(std::size_t texel, const Placed& body [[clang::lifetimebound]]) const -> std::optional<Surface_point>;
};

struct Accuracy {
    float error{};
    float width{};
};

struct Ball {
    Eigen::Vector3f center;
    Eigen::Vector3f facing;
    float radius{};
};

struct Listed_places {
    std::reference_wrapper<const Scene> scene;
    std::span<const mesh_site> sites;
};

struct Charted_places {
    std::reference_wrapper<const mesh_atlas> atlas;
    Placed body;
    mesh_window window{};
    std::uint32_t index{};
};

struct Places {
    std::variant<Listed_places, Charted_places> held;
    std::size_t count{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [WINDOWS]

auto changed_windows(const mesh_atlas& atlas, const std::function<bool(std::span<const std::uint32_t>, const Cell_reach&)>& changed, const Progress& progress)
    -> std::expected<std::vector<mesh_window>, mesh_status>;

inline auto index_in(const mesh_window& window, std::uint32_t column, std::uint32_t row) -> std::size_t { return std::size_t{row - window.y} * window.width + (column - window.x); }

template <std::invocable<std::uint32_t, std::uint32_t> Visit>
auto each_texel(const mesh_window& window, const Visit& visit) -> void {
    std::ranges::for_each(std::views::iota(window.y, window.y + window.height),
        [&](std::uint32_t row) { std::ranges::for_each(std::views::iota(window.x, window.x + window.width), [&](std::uint32_t column) { std::invoke(visit, column, row); }); });
}

// --- [PATCHES]

auto each_patch(const Charted_places& held, bool bordered, const Progress& progress, const std::function<void(const Patch&)>& visit) -> std::expected<void, mesh_status>;
auto atlas_place(const mesh_atlas& atlas, const Patch& patch, std::size_t texel, const Placed& body [[clang::lifetimebound]]) -> Place;

// --- [REFINING]

template <int Lanes, std::invocable<const Surface_point&> Measure, typename Settle>
auto refined(const Placed& body, const Patch& patch, const Accuracy& accuracy, std::size_t layer, const Measure& measure, const Settle& settle) -> std::vector<Eigen::Vector<float, Lanes>> {
    constexpr mesh_window cell{.x = 0U, .y = 0U, .width = cell_side, .height = cell_side};
    constexpr auto most_range = 8.0F;
    constexpr auto ridge = 1.0e-3F;
    const Shape& shape = *body.shape;
    const auto across = patch.window.width;
    const auto stride =
        accuracy.width > 0.0F && patch.pitch > 0.0F ? std::bit_floor(static_cast<std::uint32_t>(std::clamp(accuracy.width / patch.pitch, 1.0F, static_cast<float>(cell_side)))) : cell_side;
    const mesh_window wanted{.x = patch.wanted.x - patch.window.x, .y = patch.wanted.y - patch.window.y, .width = patch.wanted.width, .height = patch.wanted.height};
    std::vector<std::optional<Eigen::Vector<float, Lanes>>> known(patch.sites.size());
    std::vector<Eigen::Vector<float, Lanes>> values(patch.sites.size(), Eigen::Vector<float, Lanes>::Zero());
    const auto region = [&](std::uint32_t place) { return patch.regions[place]; };
    const auto texel = [&](std::uint32_t place) -> Eigen::Vector2f { return Eigen::Vector2<std::uint32_t>{place % across, place / across}.cast<float>(); };
    const auto asked = [&](const auto& members) {
        return std::ranges::any_of(members, [&](std::uint32_t place) {
            const auto column = place % across;
            const auto row = place / across;
            return column >= wanted.x && column - wanted.x < wanted.width && row >= wanted.y && row - wanted.y < wanted.height;
        });
    };
    const auto sampled = [&](std::uint32_t place) -> Eigen::Vector<float, Lanes> {
        const auto taken = [&] { return patch.point(place, body).transform([&](const Surface_point& at) -> Eigen::Vector<float, Lanes> { return std::invoke(measure, at); }); };
        known[place] = known[place].or_else(taken);
        return *known[place];
    };
    const auto solve = [&](this const auto& self, const mesh_window& block, std::span<std::uint32_t> members) -> void {
        const auto side = static_cast<float>(block.width);
        const Eigen::Vector2f origin{static_cast<float>(block.x), static_cast<float>(block.y)};
        const auto lattice = [&](std::uint32_t corner) -> Eigen::Vector2f { return origin + side * Eigen::Vector2<std::uint32_t>{corner % 2U, corner / 2U}.cast<float>(); };
        const auto own = [&](std::uint32_t corner) -> std::optional<std::uint32_t> {
            const auto column = block.x + corner % 2U * block.width;
            const auto row = block.y + corner / 2U * block.height;
            const bool same = column < across && row < patch.window.height && region(row * across + column) == region(members.front());
            return same ? std::optional{row * across + column} : std::nullopt;
        };
        const auto nearest = [&](const Eigen::Vector2f& target) {
            return *std::ranges::min_element(members, {}, [&](std::uint32_t place) { return std::pair{(texel(place) - target).squaredNorm(), place}; });
        };
        const auto shares = [&](const Eigen::Vector2f& at) -> Eigen::Vector4f {
            const Eigen::Vector2f share = (at - origin) / side;
            return {(1.0F - share.x()) * (1.0F - share.y()), share.x() * (1.0F - share.y()), (1.0F - share.x()) * share.y(), share.x() * share.y()};
        };
        std::optional<std::array<std::uint32_t, 5>> cached;
        const auto probes = [&] -> const std::array<std::uint32_t, 5>& {
            const auto probe = [&](std::uint32_t corner) {
                const auto held = own(corner);
                return held ? *held : nearest(lattice(corner));
            };
            return cached ? *cached : cached.emplace(std::array{probe(0U), probe(1U), probe(2U), probe(3U), nearest(origin + Eigen::Vector2f::Constant(0.5F * side))});
        };
        const auto joined = [&] -> std::optional<Eigen::Matrix<float, Lanes, 4>> {
            const auto& places_at = probes();
            Eigen::Matrix<float, Lanes, 5> found;
            Eigen::Matrix<float, 2, 5> places;
            Eigen::Matrix<float, 4, 5> weights;
            std::ranges::for_each(std::views::indices(5), [&](int index) {
                const auto place = places_at[static_cast<std::size_t>(index)];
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
            const bool fits =
                (corners * weights - found).cwiseAbs().maxCoeff() <= accuracy.error && (found.rowwise().maxCoeff() - found.rowwise().minCoeff()).maxCoeff() <= most_range * accuracy.error;
            return fits ? std::optional{corners} : std::nullopt;
        };
        const auto level = [](const Eigen::Vector<float, Lanes>& value) static -> Eigen::Matrix<float, Lanes, 4> { return value.template replicate<1, 4>(); };
        const auto around = [&] {
            const auto& places_at = probes();
            const auto place = [&](std::uint32_t at) -> Eigen::Vector3f { return shape.corners(patch.sites[at].triangle) * weights_of(patch.sites[at]); };
            const auto box = std::ranges::fold_left(places_at, Eigen::AlignedBox3f{}, [&](Eigen::AlignedBox3f held, std::uint32_t at) { return held.extend(place(at)); });
            return Ball{.center = box.center(), .facing = shape.edges().normals[patch.sites[places_at.back()].triangle], .radius = 0.625F * box.sizes().norm()};
        };
        const std::optional<Eigen::Vector<float, Lanes>> settled = std::invoke(settle, layer, shape, around);
        const std::optional<Eigen::Matrix<float, Lanes, 4>> fit = settled                 ? settled.transform(level)
                                                                  : block.width == 1U     ? std::optional{level(sampled(members.front()))}
                                                                  : block.width <= stride ? joined()
                                                                                          : std::nullopt;
        const auto fill = [&](const Eigen::Matrix<float, Lanes, 4>& corners) { std::ranges::for_each(members, [&](std::uint32_t place) { values[place] = corners * shares(texel(place)); }); };
        const auto split = [&] {
            const auto half = block.width / 2U;
            const auto bisect = [](std::span<std::uint32_t> band, const auto& keep) static {
                const auto cut = static_cast<std::size_t>(std::ranges::distance(band.begin(), std::ranges::partition(band, keep).begin()));
                return std::array{band.first(cut), band.subspan(cut)};
            };
            const auto [top, bottom] = bisect(members, [&](std::uint32_t place) { return place / across < block.y + half; });
            const auto left = [&](std::uint32_t place) { return place % across < block.x + half; };
            const auto [top_left, top_right] = bisect(top, left);
            const auto [low_left, low_right] = bisect(bottom, left);
            const std::array parts{top_left, top_right, low_left, low_right};
            std::ranges::for_each(std::views::indices(4U) | std::views::filter([&](std::uint32_t corner) { return !parts[corner].empty() && asked(parts[corner]); }),
                [&](std::uint32_t corner) { self({.x = block.x + corner % 2U * half, .y = block.y + corner / 2U * half, .width = half, .height = half}, parts[corner]); });
        };
        fit ? fill(*fit) : split();
    };
    auto drawn = std::views::indices(static_cast<std::uint32_t>(patch.sites.size()))
                 | std::views::filter([&](std::uint32_t place) { return place % across < cell_side && place / across < cell_side && region(place) != 0U; })
                 | std::ranges::to<std::vector>();
    std::ranges::stable_sort(drawn, {}, region);
    std::ranges::for_each(drawn | std::views::chunk_by([&](std::uint32_t first, std::uint32_t second) { return region(first) == region(second); }) | std::views::filter(asked),
        [&](auto members) { solve(cell, std::span<std::uint32_t>{members}); });
    return values;
}

// --- [PLACES]

auto places_of(const mesh_places& places [[clang::lifetimebound]], bool surrounded, std::optional<const Scene&> around = {}) -> std::expected<Places, mesh_status>;
auto lies_on(const mesh_atlas& atlas, const Scene& scene, std::uint32_t body) -> bool;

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
            return each_patch(held, false, progress, [&](const Patch& patch) {
                each_texel(patch.wanted, [&](std::uint32_t column, std::uint32_t row) {
                    std::invoke(visit, index_in(held.window, column, row), atlas_place(held.atlas, patch, index_in(patch.window, column, row), held.body));
                });
            });
        }
    });
}

struct Unsettled {
    static constexpr auto operator()(std::size_t, const Shape&, const auto&) noexcept -> std::nullopt_t { return std::nullopt; }
};

template <int Lanes, std::invocable<std::size_t, const Surface_point&> Measure, typename Write, typename Settle = Unsettled>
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
            return each_patch(held, true, progress, [&](const Patch& patch) {
                std::ranges::for_each(std::views::indices(layers.size()), [&](std::size_t layer) {
                    const auto values = refined<Lanes>(held.body, patch, layers[layer], layer, measured_at(layer), settle);
                    each_texel(patch.wanted, [&](std::uint32_t column, std::uint32_t row) {
                        const auto texel = index_in(patch.window, column, row);
                        std::invoke(write, layer * places.count + index_in(held.window, column, row), patch.regions[texel] != 0U ? std::optional{values[texel]} : std::nullopt);
                    });
                });
            });
        }
    });
}

template <std::invocable<const Surface_point&> Measure, typename Write>
auto measured(const Places& places, const Accuracy& accuracy, const Progress& progress, const Measure& measure, const Write& write) -> std::expected<void, mesh_status> {
    return measured<1>(
        places,
        std::span{&accuracy, 1UZ},
        progress,
        [&](std::size_t, const Surface_point& at) { return Eigen::Vector<float, 1>{std::invoke(measure, at)}; },
        [&](std::size_t place, const std::optional<Eigen::Vector<float, 1>>& found) {
            std::invoke(write, place, found.transform([](const Eigen::Vector<float, 1>& lane) static { return lane[0]; }));
        });
}

}
