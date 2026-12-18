#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <compare>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "bench/deterministic_lcg.hpp"
#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/screens.hpp"
#include "scene.hpp"

namespace bench::interactive {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr int port_width = 1920;
constexpr int port_height = 1080;
constexpr double barred_cost = 1.0e5;
constexpr double settled_bonus = 14.0;
constexpr std::uint32_t no_option = std::numeric_limits<std::uint32_t>::max();

// --- [MODELS] --------------------------------------------------------------------------

struct Decision {
    std::uint32_t verdict;
    std::uint32_t chosen;
};

static_assert(sizeof(Decision) == 2U * sizeof(std::uint32_t));

struct Candidate_rank {
    bool non_handle;
    bool movable;
    std::uint32_t priority_rank;
    double depth;
    std::uint32_t part;
    std::uint32_t primitive;
    std::uint32_t run;

    auto operator<=>(const Candidate_rank&) const = default;
};

struct Priced_option {
    double cost;
    std::uint32_t option;
};

struct Cluster_origin {
    double coord_x;
    double coord_y;
};

struct Board {
    std::vector<ON_BoundingBox> taken;
    std::vector<Decision> decisions;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto box_at(double left, double top, double width, double height) -> rhino::interactive::scene::Anchor {
    return {.at = ON_2dPoint{left, top}, .angle = 0.0, .box = ON_BoundingBox{ON_3dPoint{left, top, 0.0}, ON_3dPoint{left + width, top + height, 0.0}}};
}

auto options_around(double origin_x, double origin_y, double width, double height, std::array<double, 4> costs) -> std::vector<rhino::interactive::scene::Option> {
    const std::array shifts{ON_2dVector{0.0, 0.0}, ON_2dVector{width + 8.0, 0.0}, ON_2dVector{0.0, height + 8.0}, ON_2dVector{-width - 8.0, -height - 8.0}};
    return std::views::zip_transform(
               [&](const ON_2dVector& shift, double cost) { return rhino::interactive::scene::Option{.anchor = box_at(origin_x + shift.x, origin_y + shift.y, width, height), .cost = cost}; },
               shifts,
               costs)
           | std::ranges::to<std::vector>();
}

auto candidates_of(std::uint32_t count, std::span<const Cluster_origin> clusters, Deterministic_lcg& lcg) -> std::vector<rhino::interactive::scene::Candidate> {
    return std::views::indices(count) | std::views::transform([&](std::uint32_t index) {
        const Cluster_origin cluster = clusters[index % clusters.size()];
        const double origin_x = cluster.coord_x + std::floor(lcg.next_signed_unit() * 44.0);
        const double origin_y = cluster.coord_y + std::floor(lcg.next_signed_unit() * 32.0);
        const double depth = 10.0 + (lcg.next_unit() * 50.0);
        const std::uint32_t role = index % 8U;
        const auto handle = [&] {
            return rhino::interactive::scene::Candidate{
                .anchor = box_at(origin_x, origin_y, 24.0, 24.0),
                .options = {},
                .depth = depth,
                .part = index,
                .primitive = index,
                .priority = 0,
                .claim = rhino::interactive::scene::Claim::handle,
                .verdict = rhino::interactive::scene::Verdict::pending,
                .stands = true
            };
        };
        const auto readout = [&] {
            auto options = options_around(origin_x, origin_y, 88.0, 24.0, {0.0, 4.0, 8.0, 12.0});
            const rhino::interactive::scene::Anchor first = options.front().anchor;
            return rhino::interactive::scene::Candidate{
                .anchor = first,
                .options = std::move(options),
                .chosen = 0U,
                .most = 40.0,
                .depth = depth,
                .part = index,
                .primitive = index,
                .priority = 100,
                .claim = rhino::interactive::scene::Claim::readout,
                .verdict = rhino::interactive::scene::Verdict::pending,
                .stands = false
            };
        };
        const auto label = [&] {
            auto options = options_around(origin_x, origin_y, 72.0, 20.0, {0.0, 3.0, 6.0, 10.0});
            const rhino::interactive::scene::Anchor first = options.front().anchor;
            return rhino::interactive::scene::Candidate{
                .anchor = first,
                .options = std::move(options),
                .chosen = std::nullopt,
                .most = 30.0,
                .depth = depth,
                .part = index,
                .primitive = index,
                .priority = static_cast<std::int32_t>(index % 5U),
                .claim = rhino::interactive::scene::Claim::label,
                .verdict = rhino::interactive::scene::Verdict::pending,
                .stands = false
            };
        };
        return role == 0U ? handle() : role == 1U ? readout() : label();
    }) | std::ranges::to<std::vector>();
}

auto covers_of(std::uint32_t count, std::span<const Cluster_origin> clusters, Deterministic_lcg& lcg) -> std::vector<rhino::interactive::scene::Cover> {
    return std::views::indices(count * 2U) | std::views::transform([&](std::uint32_t index) {
        const Cluster_origin cluster = clusters[index % clusters.size()];
        const double start_x = cluster.coord_x + std::floor(lcg.next_signed_unit() * 80.0);
        const double start_y = cluster.coord_y + std::floor(lcg.next_signed_unit() * 60.0);
        const bool horizontal = (index % 2U) == 0U;
        const double span = 64.0 + std::floor(lcg.next_unit() * 128.0);
        return rhino::interactive::scene::Cover{
            .line = ON_Line{ON_3dPoint{start_x, start_y, 0.0}, ON_3dPoint{start_x + (horizontal ? span : 0.0), start_y + (horizontal ? 0.0 : span), 0.0}}, .weight = (index % 4U) < 2U ? 0.25 : 0.5
        };
    }) | std::ranges::to<std::vector>();
}

auto rank_of(const rhino::interactive::scene::Candidate& held) noexcept -> Candidate_rank {
    return {
        .non_handle = held.claim != rhino::interactive::scene::Claim::handle,
        .movable = !held.stands,
        .priority_rank = static_cast<std::uint32_t>(std::int64_t{std::numeric_limits<std::int32_t>::max()} - held.priority),
        .depth = held.depth,
        .part = held.part,
        .primitive = held.primitive,
        .run = held.run
    };
}

auto reference_resolve(std::span<const rhino::interactive::scene::Candidate> initial, std::span<const rhino::interactive::scene::Cover> covers, const rhino::interactive::scene::View& view)
    -> std::vector<Decision> {
    const double beside = 6.0 * view.dpi;
    const double above = 24.0 * view.dpi;
    const ON_BoundingBox room{ON_3dPoint{view.port.left + beside, view.port.top + above, 0.0}, ON_3dPoint{view.port.right - beside, view.port.bottom - above, 0.0}};
    auto order = std::views::indices(initial.size()) | std::ranges::to<std::vector>();
    std::ranges::stable_sort(order, {}, [&](std::size_t index) { return rank_of(initial[index]); });
    const auto covered = [&](const ON_BoundingBox& box) {
        return std::ranges::fold_left(covers, 0.0, [&box](double sum, const rhino::interactive::scene::Cover& cover) {
            double from = 0.0;
            double to = 0.0;
            const bool met = box.Intersection(cover.line, &from, &to);
            return sum + (met ? cover.weight * cover.line.Length() * std::fabs(std::clamp(to, 0.0, 1.0) - std::clamp(from, 0.0, 1.0)) : 0.0);
        }) / view.dpi;
    };
    const auto price = [&](std::span<const ON_BoundingBox> taken, const ON_BoundingBox& box) {
        const bool clear = std::ranges::none_of(taken, [&box](const ON_BoundingBox& held) { return !held.IsDisjoint(box); });
        return (clear && room.Includes(box) ? 0.0 : barred_cost) + covered(box);
    };
    const auto place = [&](Board board, std::size_t index) {
        const rhino::interactive::scene::Candidate& candidate = initial[index];
        const auto cheapest = [&] {
            return std::ranges::min(std::views::indices(static_cast<std::uint32_t>(candidate.options.size())) | std::views::transform([&](std::uint32_t option) {
                return Priced_option{
                    .cost = candidate.options[option].cost + price(board.taken, candidate.options[option].anchor.box) - (candidate.chosen == option ? settled_bonus : 0.0), .option = option
                };
            }),
                {},
                &Priced_option::cost);
        };
        const Priced_option picked = candidate.options.empty() ? Priced_option{.cost = candidate.stands ? 0.0 : price(board.taken, candidate.anchor.box), .option = no_option} : cheapest();
        const ON_BoundingBox box = candidate.options.empty() ? candidate.anchor.box : candidate.options[picked.option].anchor.box;
        const bool takes = candidate.stands || picked.cost <= std::min(candidate.most, 0.5 * barred_cost);
        const std::array next_box{box};
        board.taken.append_range(std::span{next_box}.first(takes ? 1UZ : 0UZ));
        board.decisions[index] = {
            .verdict = std::to_underlying(takes ? rhino::interactive::scene::Verdict::accepted : rhino::interactive::scene::Verdict::refused),
            .chosen = candidate.options.empty() ? candidate.chosen.value_or(no_option) : picked.option
        };
        return board;
    };
    return std::ranges::fold_left(order, Board{.taken = {}, .decisions = std::vector<Decision>(initial.size())}, place).decisions;
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto resolve_candidates(benchmark::State& state) -> void {
    const auto count = static_cast<std::uint32_t>(state.range(0));
    Deterministic_lcg lcg{interactive_seed ^ count};
    const std::size_t cluster_count = std::max<std::size_t>(count / 4U, 1UZ);
    const auto clusters = std::views::indices(cluster_count) | std::views::transform([&](std::size_t) {
        return Cluster_origin{.coord_x = 120.0 + std::floor(lcg.next_unit() * 1680.0), .coord_y = 90.0 + std::floor(lcg.next_unit() * 880.0)};
    }) | std::ranges::to<std::vector>();
    const rhino::interactive::scene::View view{
        .projection = {}, .device = ON_Xform::IdentityTransformation, .local = ON_Xform::IdentityTransformation, .port = ON_4iRect{0, 0, port_width, port_height}, .dpi = 1.0
    };
    const auto initial = candidates_of(count, clusters, lcg);
    const auto covers = covers_of(count, clusters, lcg);
    auto working = initial;
    std::vector<std::reference_wrapper<rhino::interactive::scene::Candidate>> board{working.begin(), working.end()};
    std::vector<Decision> last_decisions(count);
    const auto last = measure(
        state,
        [&] {
            rhino::interactive::scene::resolve_candidates(board, covers, view);
            return working.front().verdict;
        },
        [&] {
            std::ranges::transform(working, last_decisions.begin(), [](const rhino::interactive::scene::Candidate& held) static noexcept {
                return Decision{.verdict = std::to_underlying(held.verdict), .chosen = held.chosen.value_or(no_option)};
            });
            std::ranges::for_each(std::views::indices(static_cast<std::size_t>(count)), [&](std::size_t index) {
                working[index].anchor = initial[index].anchor;
                working[index].chosen = initial[index].chosen;
                working[index].verdict = initial[index].verdict;
                board[index] = working[index];
            });
        });
    const std::vector<Decision> expected = reference_resolve(initial, covers, view);
    verify_oracle(state, last == static_cast<rhino::interactive::scene::Verdict>(expected.front().verdict), "resolve_candidates disagreed with brute-force declutter");
    verify_oracle(state, digest(expected), digest(last_decisions));
    processed(state, count, (count * sizeof(rhino::interactive::scene::Candidate)) + (covers.size() * sizeof(rhino::interactive::scene::Cover)));
}

}
