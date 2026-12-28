#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <optional>
#include <random>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>
#include <vector>

#include "bench/results.hpp"
#include "bench/runner.hpp"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/screens.hpp"
#include "scene.hpp"

namespace bench::interactive {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr int port_width = 1920;
constexpr int port_height = 1080;
constexpr std::uint32_t no_option = std::numeric_limits<std::uint32_t>::max();

// --- [TYPES] ---------------------------------------------------------------------------

struct Decision {
    std::uint32_t verdict;
    std::uint32_t chosen;
};

static_assert(sizeof(Decision) == 2U * sizeof(std::uint32_t));

struct Offer {
    std::reference_wrapper<const ON_BoundingBox> box;
    std::optional<std::uint32_t> option;
    double score;
    bool clear;
    bool affordable;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto reference_resolve(std::span<const rhino::interactive::scene::Candidate> initial, std::span<const rhino::interactive::scene::Cover> covers, const rhino::interactive::scene::View& view)
    -> std::vector<Decision> {
    const auto [left, right] = std::ranges::minmax({view.port.left, view.port.right});
    const auto [top, bottom] = std::ranges::minmax({view.port.top, view.port.bottom});
    const ON_BoundingBox room{ON_3dPoint{static_cast<double>(left), static_cast<double>(top), 0.0}, ON_3dPoint{static_cast<double>(right), static_cast<double>(bottom), 0.0}};
    auto order = std::views::indices(initial.size()) | std::ranges::to<std::vector>();
    std::ranges::stable_sort(order, {}, [&](std::size_t index) {
        const auto& candidate = initial[index];
        return std::tuple{
            candidate.claim != rhino::interactive::scene::Claim::handle, !candidate.stands, -std::int64_t{candidate.priority}, candidate.depth, candidate.part, candidate.primitive, candidate.run
        };
    });
    const auto covered = [&](const ON_BoundingBox& box) {
        return std::ranges::fold_left(covers, 0.0, [&box](double sum, const rhino::interactive::scene::Cover& cover) {
            ON_Interval chord;
            const bool met = ON_Intersect(box, cover.line, 0.0, &chord);
            const auto clipped = [&] { return std::fabs(std::clamp(chord.Max(), 0.0, 1.0) - std::clamp(chord.Min(), 0.0, 1.0)); };
            return sum + (met ? cover.weight * cover.line.Length() * clipped() : 0.0);
        }) / view.dpi;
    };
    std::vector<ON_BoundingBox> occupied;
    occupied.reserve(initial.size());
    std::vector<Decision> decisions(initial.size());
    std::ranges::for_each(order, [&](std::size_t index) {
        const rhino::interactive::scene::Candidate& candidate = initial[index];
        const auto bid = [&](const ON_BoundingBox& box, double base, std::optional<std::uint32_t> option, double bias) {
            const double cost = base + covered(box);
            const bool fits = room.Includes(box) && std::ranges::none_of(occupied, [&box](const ON_BoundingBox& held) { return !held.IsDisjoint(box); });
            return Offer{.box = box, .option = option, .score = cost - bias, .clear = fits, .affordable = std::isfinite(cost) && cost <= candidate.most};
        };
        const auto cheapest = [&] {
            const auto by_price = [&](std::uint32_t option) {
                const auto& terms = candidate.options[option];
                const double retained = candidate.chosen == option ? terms.anchor.box.Diagonal().y / view.dpi : 0.0;
                return bid(terms.anchor.box, terms.cost, option, retained);
            };
            auto offers = rhino::interactive::scene::indices_of(candidate.options) | std::views::transform(by_price);
            return std::ranges::min(offers, {}, [&](const Offer& offer) { return std::tuple{!offer.clear, !candidate.stands && !offer.affordable, offer.score}; });
        };
        const auto picked = candidate.options.empty() ? bid(candidate.anchor.box, 0.0, candidate.chosen, 0.0) : cheapest();
        const bool takes = candidate.stands || (picked.clear && picked.affordable);
        occupied.append_range(takes ? std::optional<const ON_BoundingBox&>{picked.box.get()} : std::nullopt);
        decisions[index] = {
            .verdict = std::to_underlying(takes ? rhino::interactive::scene::Verdict::accepted : rhino::interactive::scene::Verdict::refused), .chosen = picked.option.value_or(no_option)
        };
    });
    return decisions;
}

// --- [FIXTURES] ------------------------------------------------------------------------

auto box_at(ON_2dPoint origin, ON_2dVector size) -> rhino::interactive::scene::Anchor { return {.at = origin, .box = ON_BoundingBox{ON_3dPoint{origin}, ON_3dPoint{origin + size}}}; }

auto options_around(ON_2dPoint origin, ON_2dVector size, std::array<double, 4> costs) -> std::vector<rhino::interactive::scene::Option> {
    const auto gap = size + ON_2dVector{8.0, 8.0};
    const std::array shifts{ON_2dVector::ZeroVector, ON_2dVector{gap.x, 0.0}, ON_2dVector{0.0, gap.y}, -gap};
    return std::views::zip_transform([&](const ON_2dVector& shift, double cost) { return rhino::interactive::scene::Option{.anchor = box_at(origin + shift, size), .cost = cost}; }, shifts, costs)
           | std::ranges::to<std::vector>();
}

auto candidates_of(std::uint32_t count, std::span<const ON_2dPoint> clusters, std::mt19937& engine) -> std::vector<rhino::interactive::scene::Candidate> {
    return generate_rows(count, [&](std::uint32_t index) {
        const ON_2dPoint origin =
            clusters[index % clusters.size()] + ON_2dVector{std::floor(std::uniform_real_distribution<>{-44.0, 44.0}(engine)), std::floor(std::uniform_real_distribution<>{-32.0, 32.0}(engine))};
        const double depth = std::uniform_real_distribution<>{10.0, 60.0}(engine);
        const bool pinned = index % 8U == 0U;
        const bool readout = index % 8U == 1U;
        const ON_2dVector size = pinned ? ON_2dVector{24.0, 24.0} : readout ? ON_2dVector{88.0, 24.0} : ON_2dVector{72.0, 20.0};
        const std::array costs = readout ? std::array{0.0, 4.0, 8.0, 12.0} : std::array{0.0, 3.0, 6.0, 10.0};
        return rhino::interactive::scene::Candidate{
            .anchor = box_at(origin, size),
            .options = pinned ? std::vector<rhino::interactive::scene::Option>{} : options_around(origin, size, costs),
            .chosen = readout ? std::optional{0U} : std::nullopt,
            .most = pinned    ? std::numeric_limits<double>::infinity()
                    : readout ? 40.0
                              : 30.0,
            .depth = depth,
            .part = index,
            .primitive = index,
            .priority = pinned    ? 0
                        : readout ? 100
                                  : static_cast<std::int32_t>(index % 5U),
            .claim = pinned    ? rhino::interactive::scene::Claim::handle
                     : readout ? rhino::interactive::scene::Claim::readout
                               : rhino::interactive::scene::Claim::label,
            .verdict = rhino::interactive::scene::Verdict::pending,
            .stands = pinned
        };
    });
}

auto covers_of(std::uint32_t count, std::span<const ON_2dPoint> clusters, std::mt19937& engine) -> std::vector<rhino::interactive::scene::Cover> {
    return generate_rows(count * 2U, [&](std::uint32_t index) {
        const ON_2dPoint start =
            clusters[index % clusters.size()] + ON_2dVector{std::floor(std::uniform_real_distribution<>{-80.0, 80.0}(engine)), std::floor(std::uniform_real_distribution<>{-60.0, 60.0}(engine))};
        const ON_2dVector direction = index % 2U == 0U ? ON_2dVector{1.0, 0.0} : ON_2dVector{0.0, 1.0};
        const double span = std::ldexp(64.0, std::uniform_int_distribution<>{0, 2}(engine));
        return rhino::interactive::scene::Cover{.line = ON_Line{ON_3dPoint{start}, ON_3dPoint{start + direction * span}}, .weight = (index % 4U) < 2U ? 0.25 : 0.5};
    });
}

}

// --- [BENCHMARKS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto resolve_candidates(benchmark::State& state) -> void {
    const auto count = static_cast<std::uint32_t>(state.range(0));
    std::mt19937 engine{interactive_seed ^ count};
    const std::size_t cluster_count = std::max<std::size_t>(count / 4U, 1UZ);
    const auto clusters = generate_rows(
        cluster_count, [&](std::size_t) { return ON_2dPoint{std::floor(std::uniform_real_distribution<>{120.0, 1800.0}(engine)), std::floor(std::uniform_real_distribution<>{90.0, 970.0}(engine))}; });
    const rhino::interactive::scene::View view{
        .projection = {}, .device = ON_Xform::IdentityTransformation, .local = ON_Xform::IdentityTransformation, .port = ON_4iRect{0, 0, port_width, port_height}, .dpi = 1.0
    };
    const auto initial = candidates_of(count, clusters, engine);
    const auto covers = covers_of(count, clusters, engine);
    auto working = initial;
    const auto slot_of = [](rhino::interactive::scene::Candidate& label) static { return rhino::interactive::scene::Label_slot{.candidate = label, .list = {}}; };
    auto board = working | std::views::transform(slot_of) | std::ranges::to<std::vector>();
    const auto last = measure(
        state,
        [&] {
            rhino::interactive::scene::resolve_candidates(board, covers, {}, view);
            return working.front().verdict;
        },
        [&] {
            std::ranges::for_each(std::views::indices(static_cast<std::size_t>(count)), [&](std::size_t index) {
                working[index].anchor = initial[index].anchor;
                working[index].chosen = initial[index].chosen;
                working[index].verdict = initial[index].verdict;
                board[index] = slot_of(working[index]);
            });
        });
    const std::vector<Decision> expected = reference_resolve(initial, covers, view);
    const auto actual = working | std::views::transform([](const rhino::interactive::scene::Candidate& held) static noexcept {
        return Decision{.verdict = std::to_underlying(held.verdict), .chosen = held.chosen.value_or(no_option)};
    }) | std::ranges::to<std::vector>();
    verify(state, last == static_cast<rhino::interactive::scene::Verdict>(expected.front().verdict), "resolve_candidates disagreed with brute-force declutter");
    verify(state, digest(expected), digest(actual));
    processed(state, count, (count * sizeof(rhino::interactive::scene::Candidate)) + (covers.size() * sizeof(rhino::interactive::scene::Cover)));
}

}
