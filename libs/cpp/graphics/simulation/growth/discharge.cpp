#include "discharge.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <compare>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <numbers>
#include <numeric>
#include <optional>
#include <queue>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/traversal.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/fields/branches.h"
#include "graphics/shading/fields/paths.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/vectors.h"
#include "ground.h"
#include "ground.hpp"
#include "trees.hpp"

namespace graphics::simulation {

namespace {

using data::outcomes::iterate;
using scheduling::within;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto crowded = 0.75F;
constexpr auto unreached = std::numeric_limits<float>::infinity();

enum class Use : std::uint32_t { turn, lift, pick };

// --- [TYPES] ---------------------------------------------------------------------------

struct Site {
    simd_float3 place;
    std::uint32_t from;
    float crowding;
    float way;
    float openness;
};

class Passage {
public:
    Passage() = default;

    Passage(const Ground& ground, std::span<const simd_float3> targets)
        : ways_(ground.stated() && !targets.empty() ? ground.cells() : 0UZ, unreached) {
        std::vector<bool> settled(ways_.size());
        std::priority_queue<Front, std::vector<Front>, std::greater<>> fronts;
        const auto offer = [&](std::size_t row, float way) {
            const bool shorter = way < ways_[row];
            ways_[row] = shorter ? way : ways_[row];
            std::ranges::for_each(std::views::indices(shorter ? 1 : 0), [&](int) { fronts.push({.way = way, .row = row}); });
        };
        const auto open_rows = [&](simd_int3 cell, std::int32_t reach, const auto& visit) {
            const auto span = (2 * reach) + 1;
            std::ranges::for_each(std::views::indices(span * span * span), [&](std::int32_t index) {
                const auto next = cell + simd_make_int3((index % span) - reach, (index / span % span) - reach, (index / (span * span)) - reach);
                const auto row = ground.openness(next) > 0.0F ? ground.row(next) : std::nullopt;
                std::ranges::for_each(std::views::repeat(row.value_or(0UZ), row ? 1 : 0), [&](std::size_t found) { visit(found, next); });
            });
        };
        const auto settled_way = [&](simd_int3 cell) { return ground.row(cell).transform([&](std::size_t row) { return settled[row] ? ways_[row] : unreached; }).value_or(unreached); };
        const auto solved = [&](simd_int3 cell, float slowness) {
            struct Sum {
                float weight{};
                float first{};
                float second{};
                float way{unreached};
            };
            auto sides = std::array{0UZ, 1UZ, 2UZ} | std::views::transform([&](std::size_t axis) {
                const auto unit = simd_make_int3(axis == 0U ? 1 : 0, axis == 1U ? 1 : 0, axis == 2U ? 1 : 0);
                return std::pair{ground.flat() && axis == 2U ? unreached : std::min(settled_way(cell - unit), settled_way(cell + unit)), 1.0F / (ground.pitch(axis) * ground.pitch(axis))};
            }) | std::ranges::to<std::vector>();
            std::ranges::sort(sides);
            return std::ranges::fold_left(sides, Sum{}, [&](const Sum& held, const auto& side) {
                const auto [way, weight] = side;
                const auto shifted = [&] {
                    const Sum next{.weight = held.weight + weight, .first = held.first + (weight * way), .second = held.second + (weight * way * way)};
                    const auto root = std::max((next.first * next.first) - (next.weight * (next.second - (slowness * slowness))), 0.0F);
                    return Sum{.weight = next.weight, .first = next.first, .second = next.second, .way = (next.first + std::sqrt(root)) / next.weight};
                };
                return way < held.way ? shifted() : held;
            }).way;
        };
        std::ranges::for_each(targets | std::views::take(ways_.empty() ? 0UZ : targets.size()),
            [&](simd_float3 target) { open_rows(ground.cell(target), 1, [&](std::size_t row, simd_int3 cell) { offer(row, simd_length(ground.middle(cell) - target)); }); });
        const auto march = [&] {
            const auto front = fronts.top();
            fronts.pop();
            const bool first = !settled[front.row];
            settled[front.row] = true;
            const auto cell = ground.cell(front.row);
            std::ranges::for_each(std::views::indices(first ? 6 : 0), [&](std::int32_t side) {
                const auto turn = side % 2 == 0 ? 1 : -1;
                const auto next = cell + simd_make_int3(side / 2 == 0 ? turn : 0, side / 2 == 1 ? turn : 0, side / 2 == 2 ? turn : 0);
                open_rows(next, 0, [&](std::size_t row, simd_int3 at) { offer(row, settled[row] ? unreached : solved(at, 1.0F / ground.openness(at))); });
            });
        };
        iterate(fronts.size(), [&](std::size_t left) -> std::optional<std::size_t> {
            std::ranges::for_each(std::views::indices(std::min(left, 1UZ)), [&](std::size_t) { march(); });
            return fronts.empty() ? std::nullopt : std::optional{fronts.size()};
        });
    }

    auto stated() const -> bool { return !ways_.empty(); }

    auto operator()(const Ground& ground, simd_float3 place) const -> float {
        const auto cell = ground.cell(place);
        return std::ranges::fold_left(std::views::indices(27) | std::views::transform([&](std::int32_t index) {
            const auto next = cell + simd_make_int3((index % 3) - 1, (index / 3 % 3) - 1, (index / 9) - 1);
            return ground.row(next).transform([&](std::size_t row) { return ways_[row] + simd_length(ground.middle(next) - ground.laid(place)); }).value_or(unreached);
        }),
            unreached,
            std::ranges::min);
    }

private:
    struct Front {
        float way;
        std::size_t row;

        auto operator<=>(const Front&) const = default;
    };

    std::vector<float> ways_{};
};

class Leader {
public:
    explicit Leader(const simulation_discharge_scene& scene)
        : asked_{scene.parameters}, ground_{scene.ground, asked_.step}, draws_{asked_.seed} {
#pragma clang unsafe_buffer_usage begin
        const std::span tips{scene.tips, scene.tip_count};
        const std::span targets{scene.targets, scene.target_count};
#pragma clang unsafe_buffer_usage end
        targets_.assign_range(targets | std::views::transform([&](packed_float3 target) { return ground_.laid(placed(target)); }));
        passage_ = Passage{ground_, targets_};
        wanted_ = std::min<std::size_t>(asked_.strikes, targets_.size());
        std::ranges::for_each(
            tips, [&](const simulation_growth_tip& tip) { add({.place = ground_.laid(placed(tip.position)), .distance = 0.0F, .arrival = tip.time}, unit(ground_.laid(placed(tip.heading)))); });
    }

    auto grow() -> std::vector<Grown> {
        const auto goes_on = [&] { return !sites_.empty() && grown_.size() < asked_.most && (wanted_ == 0U || struck_ < wanted_); };
        iterate(goes_on(), [&](bool on) -> std::optional<bool> {
            std::ranges::for_each(std::views::indices(on ? 1 : 0), [&](int) { extend(); });
            return on && goes_on() ? std::optional{true} : std::nullopt;
        });
        return std::move(grown_);
    }

private:
    // --- [FIELD]

    auto screening(float steps) const -> float { return ground_.flat() ? std::log(steps) : -1.0F / steps; }

    auto way(simd_float3 place) const -> float {
        const auto straight = [&] {
            return std::ranges::fold_left(targets_ | std::views::transform([&](simd_float3 target) { return simd_length(ground_.nearest(target - place)); }), unreached, std::ranges::min);
        };
        return targets_.empty() ? 0.0F : passage_.stated() ? passage_(ground_, place) : straight();
    }

    auto level(const Site& site) const -> float { return site.crowding - (asked_.pull * site.way / asked_.step); }

    // --- [STATIONS]

    auto direction(std::uint32_t number, std::uint32_t index) const -> simd_float3 {
        const auto turn = draws_(number, std::to_underlying(Use::turn));
        const auto lift = draws_(number, std::to_underlying(Use::lift));
        const auto count = static_cast<float>(directions());
        const auto place = static_cast<float>(index);
        const auto height = ground_.flat() ? 0.0F : 1.0F - (2.0F * (place + lift) / count);
        const auto angle = 2.0F * std::numbers::pi_v<float> * (ground_.flat() ? (place + turn) / count : (place / std::numbers::phi_v<float>)+turn);
        const auto across = std::sqrt(std::max(1.0F - (height * height), 0.0F));
        return simd_make_float3(across * std::cos(angle), across * std::sin(angle), height);
    }

    auto directions() const -> std::uint32_t { return ground_.flat() ? 6U : 16U; }

    auto steps(simd_float3 from, simd_float3 to) const -> float { return simd_length(ground_.nearest(to - from)) / asked_.step; }

    auto add(Grown station, simd_float3 heading) -> void {
        const auto number = static_cast<std::uint32_t>(grown_.size());
        grown_.push_back(station);
        std::erase_if(sites_, [&](const Site& site) { return steps(station.place, site.place) < crowded; });
        std::ranges::for_each(sites_, [&](Site& site) { site.crowding += screening(steps(station.place, site.place)); });
        const bool in_time = station.arrival + (asked_.step / asked_.speed) <= asked_.duration;
        std::ranges::for_each(std::views::indices(in_time ? directions() : 0U), [&](std::uint32_t index) {
            const auto along = direction(number, index);
            const auto place = station.place + (asked_.step * along);
            const auto apart = [&](const Grown& other) { return steps(other.place, place) >= crowded; };
            const bool free = (simd_length_squared(heading) == 0.0F || simd_dot(along, heading) > 0.0F) && ground_.clear(station.place, asked_.step * along) && std::ranges::all_of(grown_, apart);
            const auto site = [&] {
                const auto crowding = std::ranges::fold_left(grown_ | std::views::transform([&](const Grown& other) { return screening(steps(other.place, place)); }), 0.0F, std::plus{});
                return Site{.place = place, .from = number, .crowding = crowding, .way = way(place), .openness = ground_.openness(place)};
            };
            const auto found = free ? site() : Site{.place = place, .from = number, .crowding = 0.0F, .way = unreached, .openness = 0.0F};
            std::ranges::for_each(std::views::repeat(found, std::isfinite(found.way) ? 1 : 0), [&](const Site& held) { sites_.push_back(held); });
        });
    }

    // --- [STEPS]

    auto picked() const -> std::size_t {
        const auto levels = sites_ | std::views::transform([&](const Site& site) { return level(site); }) | std::ranges::to<std::vector>();
        const auto [least, most] = std::ranges::minmax(levels);
        const auto span = std::max(most - least, std::numeric_limits<float>::min());
        std::vector<double> sums(sites_.size());
        std::transform_inclusive_scan(
            sites_.begin(), sites_.end(), sums.begin(), std::plus{}, [&](const Site& site) { return double{site.openness} * std::pow(double{(level(site) - least) / span}, double{asked_.exponent}); });
        const auto rank = double{draws_(static_cast<std::uint32_t>(grown_.size()), std::to_underlying(Use::pick))} * sums.back();
        const auto found = std::ranges::upper_bound(sums, rank);
        return std::min(static_cast<std::size_t>(std::ranges::distance(sums.begin(), found)), sites_.size() - 1U);
    }

    auto extend() -> void {
        const auto site = sites_[picked()];
        const auto from = grown_[site.from];
        const auto arrived = [&](float length) { return from.arrival + (length / asked_.speed); };
        const Grown station{.place = site.place, .distance = from.distance + asked_.step, .arrival = arrived(asked_.step), .parent = site.from};
        const auto number = static_cast<std::uint32_t>(grown_.size());
        add(station, {});
        const auto met = std::ranges::find_if(targets_, [&](simd_float3 target) {
            const auto left = ground_.nearest(target - station.place);
            return simd_length(left) <= asked_.step && ground_.clear(station.place, left);
        });
        std::ranges::for_each(std::views::repeat(met, met != targets_.end() ? 1 : 0), [&](auto target) {
            const auto left = ground_.nearest(*target - station.place);
            const auto length = simd_length(left);
            grown_.push_back({.place = station.place + left, .distance = station.distance + length, .arrival = station.arrival + (length / asked_.speed), .parent = number, .struck = true});
            targets_.erase(target);
            ++struck_;
            passage_ = struck_ < wanted_ ? Passage{ground_, targets_} : Passage{};
            std::ranges::for_each(sites_, [&](Site& held) { held.way = way(held.place); });
            std::erase_if(sites_, [](const Site& held) static { return !std::isfinite(held.way); });
        });
    }

    simulation_discharge_parameters asked_;
    Ground ground_;
    Draws draws_;
    std::vector<simd_float3> targets_{};
    Passage passage_{};
    std::vector<Grown> grown_{};
    std::vector<Site> sites_{};
    std::size_t wanted_{};
    std::size_t struck_{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto grown(const simulation_discharge_scene& scene) -> std::expected<std::vector<field_branch_station>, scheduling_refusal> {
    constexpr auto least = double{std::numeric_limits<float>::min()};
    constexpr auto unbounded = double{std::numeric_limits<float>::max()};
    const auto& asked = scene.parameters;
    return within("parameters.step", double{asked.step}, least, unbounded)
        .and_then([&] { return bounded(scene.ground, asked.step); })
        .and_then([&] { return within("parameters.speed", double{asked.speed}, least, unbounded); })
        .and_then([&] { return within("parameters.duration", double{asked.duration}, 0.0, std::numeric_limits<double>::infinity()); })
        .and_then([&] { return within("parameters.exponent", double{asked.exponent}, 0.0, 16.0); })
        .and_then([&] { return within("parameters.pull", double{asked.pull}, 0.0, 64.0); })
        .and_then([&] { return within("parameters.least", double{asked.least}, 0.0, unbounded); })
        .and_then([&] { return within("parameters.strikes", asked.strikes, 1.0, double{1U << 16U}); })
        .and_then([&] { return within("parameters.most", asked.most, 1.0, double{1U << 18U}); })
        .and_then([&] { return within("tip_count", static_cast<double>(scene.tip_count), 1.0, double{asked.most}); })
        .and_then([&] { return bounded(asked.girth); })
        .transform([&] { return rowed(Leader{scene}.grow(), asked.girth, asked.least); });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto simulation_discharge_grow(const simulation_discharge_scene* scene, field_branch_station* stations, std::size_t capacity, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::simulation::written([&] { return graphics::simulation::grown(*scene); }, stations, capacity, refusal);
}
