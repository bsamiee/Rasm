#include "rhino/widgets/text/labels.hxx"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <random>
#include <ranges>
#include <span>
#include <vector>

#include <benchmark/state.h>

#include "bench/results.hxx"
#include "bench/runner.hxx"
#include "rhino/widgets/drawing/views.hxx"
#include "rhino/widgets/lists/rows.hxx"
#include "rhino/widgets/text/lettering.hxx"

#include "scene.hxx"

namespace bench::widgets {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr int port_width = 1920;
constexpr int port_height = 1080;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto settled(std::span<const rhino::widgets::Candidate> labels, std::span<const rhino::widgets::Cover> covers, const ON_BoundingBox& room) -> bool {
    const auto placed = [](const rhino::widgets::Candidate& label) static { return label.verdict == rhino::widgets::Verdict::accepted; };
    const auto fits = [&](const ON_BoundingBox& box, std::uint32_t part) {
        const auto overlaps = [&](const rhino::widgets::Candidate& other) { return placed(other) && other.part != part && !other.anchor.box.IsDisjoint(box); };
        return room.Includes(box) && std::ranges::none_of(labels, overlaps);
    };
    const auto missed = [&](const rhino::widgets::Candidate& label) {
        return std::ranges::any_of(label.options, [&](const rhino::widgets::Option& option) {
            const auto& box = option.anchor.box;
            return fits(box, label.part) && std::ranges::none_of(covers, [&box](const rhino::widgets::Cover& cover) { return !cover.line.BoundingBox().IsDisjoint(box); });
        });
    };
    return std::ranges::all_of(labels, [&](const rhino::widgets::Candidate& label) { return label.stands ? placed(label) : placed(label) ? fits(label.anchor.box, label.part) : !missed(label); });
}

// --- [FIXTURES] ------------------------------------------------------------------------

auto box_at(ON_2dPoint origin, ON_2dVector size) -> rhino::widgets::Anchor { return {.at = origin, .box = ON_BoundingBox{ON_3dPoint{origin}, ON_3dPoint{origin + size}}}; }

auto options_around(ON_2dPoint origin, ON_2dVector size, std::array<double, 4> costs) -> std::vector<rhino::widgets::Option> {
    const auto gap = size + ON_2dVector{8.0, 8.0};
    const std::array shifts{ON_2dVector::ZeroVector, ON_2dVector{gap.x, 0.0}, ON_2dVector{0.0, gap.y}, -gap};
    return std::views::zip_transform([&](const ON_2dVector& shift, double cost) { return rhino::widgets::Option{.anchor = box_at(origin + shift, size), .cost = cost}; }, shifts, costs)
           | std::ranges::to<std::vector>();
}

auto candidates_of(std::uint32_t count, std::span<const ON_2dPoint> clusters, std::mt19937& engine) -> std::vector<rhino::widgets::Candidate> {
    return generate_rows(count, [&](std::uint32_t index) {
        const ON_2dPoint origin =
            clusters[index % clusters.size()] + ON_2dVector{std::floor(std::uniform_real_distribution<>{-44.0, 44.0}(engine)), std::floor(std::uniform_real_distribution<>{-32.0, 32.0}(engine))};
        const double depth = std::uniform_real_distribution<>{10.0, 60.0}(engine);
        const auto moving = [&](ON_2dVector size, std::array<double, 4> costs, rhino::widgets::Candidate label) {
            label.anchor = box_at(origin, size);
            label.options = options_around(origin, size, costs);
            label.depth = depth;
            label.part = label.primitive = index;
            return label;
        };
        const auto role = index % 8U;
        return role == 0U ? rhino::widgets::
                                Candidate{.anchor = box_at(origin, ON_2dVector{24.0, 24.0}), .depth = depth, .part = index, .primitive = index, .claim = rhino::widgets::Claim::handle, .stands = true}
               : role == 1U ? moving(ON_2dVector{88.0, 24.0}, {0.0, 4.0, 8.0, 12.0}, {.chosen = 0U, .most = 40.0, .priority = 100, .claim = rhino::widgets::Claim::readout})
                            : moving(ON_2dVector{72.0, 20.0}, {0.0, 3.0, 6.0, 10.0}, {.most = 30.0, .priority = static_cast<std::int32_t>(index % 5U), .claim = rhino::widgets::Claim::label});
    });
}

auto covers_of(std::uint32_t count, std::span<const ON_2dPoint> clusters, std::mt19937& engine) -> std::vector<rhino::widgets::Cover> {
    return generate_rows(count * 2U, [&](std::uint32_t index) {
        const ON_2dPoint start =
            clusters[index % clusters.size()] + ON_2dVector{std::floor(std::uniform_real_distribution<>{-80.0, 80.0}(engine)), std::floor(std::uniform_real_distribution<>{-60.0, 60.0}(engine))};
        const ON_2dVector direction = index % 2U == 0U ? ON_2dVector{1.0, 0.0} : ON_2dVector{0.0, 1.0};
        const double span = std::ldexp(64.0, std::uniform_int_distribution<>{0, 2}(engine));
        return rhino::widgets::Cover{.line = ON_Line{ON_3dPoint{start}, ON_3dPoint{start + direction * span}}, .weight = (index % 4U) < 2U ? 0.25 : 0.5};
    });
}

}

// --- [BENCHMARKS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto resolve_candidates(benchmark::State& state) -> void {
    const auto count = static_cast<std::uint32_t>(state.range(0));
    std::mt19937 engine{widget_seed ^ count};
    const std::size_t cluster_count = std::max<std::size_t>(count / 4U, 1UZ);
    const auto clusters = generate_rows(
        cluster_count, [&](std::size_t) { return ON_2dPoint{std::floor(std::uniform_real_distribution<>{120.0, 1800.0}(engine)), std::floor(std::uniform_real_distribution<>{90.0, 970.0}(engine))}; });
    const rhino::widgets::View view{
        .projection = {}, .device = ON_Xform::IdentityTransformation, .local = ON_Xform::IdentityTransformation, .port = ON_4iRect{0, 0, port_width, port_height}, .dpi = 1.0
    };
    const auto initial = candidates_of(count, clusters, engine);
    const auto covers = covers_of(count, clusters, engine);
    auto working = initial;
    const auto slot_of = [](rhino::widgets::Candidate& label) static { return rhino::widgets::Label_slot{.candidate = label, .list = {}}; };
    auto board = working | std::views::transform(slot_of) | std::ranges::to<std::vector>();
    const auto last = measure(
        state,
        [&] {
            rhino::widgets::resolve_candidates(board, covers, {}, view);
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
    const ON_BoundingBox room{ON_3dPoint::Origin, ON_3dPoint{static_cast<double>(port_width), static_cast<double>(port_height), 0.0}};
    verify(state, rhino::widgets::Verdict::accepted, last);
    verify(state, settled(working, covers, room), "a placed label overlaps another, or one was refused beside open space");
}

}
