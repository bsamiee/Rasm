#include <benchmark/state.h>
#include <benchmark/types.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <random>
#include <ranges>
#include <span>

#include "bench/results.hpp"
#include "bench/runner.hpp"
#include "rhino/interactive/gestures/solvers.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/geometry.h"
#include "rhino/values/identities.h"
#include "scene.hpp"

namespace bench::interactive {

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Attract_probe {
    std::array<double, 2> trial;
    ON_3dPoint pointer;
    std::uint32_t landmark;
};

}

// --- [BENCHMARKS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto attract(benchmark::State& state, Drag_coupling coupling) -> void {
    constexpr std::size_t samples = 64UZ;
    constexpr std::uint32_t part = 0U;
    constexpr std::uint32_t component = 0U;
    constexpr double pixels_per_unit = 2.0;
    const auto count = static_cast<std::uint32_t>(state.range(0));
    const bool coupled = coupling == Drag_coupling::coupled;
    const std::uint32_t component_count = coupled ? 2U : 1U;
    std::mt19937 engine{interactive_seed ^ count};
    auto fixture = display_list_of(1U, component_count, engine, [](std::uint32_t) static { return marker_of(); });

    const double radius = fixture.styles[fixture.parts[part].style].pickbox_radius / pixels_per_unit;
    const double pitch = 4.0 * radius;
    const double gap = pitch - radius;
    fixture.landmarks = generate_rows(count, [pitch, radius](std::uint32_t index) {
        const auto [pair, side] = std::div(static_cast<long long>(index), 2LL);
        return rhino_landmark{.at = pitch * static_cast<double>(pair) + radius * static_cast<double>(side), .name = {}};
    });
    const ON_Interval limit{fixture.landmarks.front().at - gap, fixture.landmarks.back().at + gap};
    std::ranges::for_each(fixture.components, [range = std::bit_cast<rhino_interval>(limit)](rhino_component& row) { row.range = range; });
    fixture.components[component].landmarks = {.first = 0U, .count = count};
    fixture.motions = {rhino_motion{
        .plane = rhino::values::plane_record(ON_Plane::World_xy),
        .origin = {},
        .spans = {},
        .components = {.first = 0U, .count = component_count},
        .rail = 0U,
        .axes = (1U << component_count) - 1U,
        .kind = rhino_motion_kind_translate,
        .flags = rhino_motion_flags_none
    }};
    fixture.drags.front().motions = fixture.parts[part].motions = {.first = 0U, .count = static_cast<std::uint32_t>(fixture.motions.size())};

    with_scene_list(state, fixture, [&](rhino::interactive::scene::List& held) {
        auto& evaluation = rhino::interactive::scene::viewless(held, rhino::interactive::scene::Clock::time_point{});
        evaluation.screen = ON_Xform::DiagonalTransformation(pixels_per_unit, pixels_per_unit, 1.0);
        const rhino::interactive::scene::Reader reader{held, evaluation, part};
        const auto motions = rhino::interactive::gestures::carriers_of(reader.rows(), part);
        auto drag = rhino::interactive::gestures::Drag{};
        drag.base = rhino::interactive::scene::base_of(held, evaluation);
        drag.inverse = rhino::interactive::gestures::placement_of(reader, motions, fixture.values).Inverse();
        drag.start = reader.placement().frame.origin;
        drag.part = part;
        drag.primary = component;
        const rhino::interactive::scene::Reader base{drag.base.snapshot, drag.base.evaluation, drag.part};
        const ON_3dPoint anchor = drag.inverse * drag.start;

        std::array<Attract_probe, samples> probes{};
        std::ranges::for_each(std::views::indices(probes.size()), [&](std::size_t index) {
            const auto target = std::uniform_int_distribution<std::uint32_t>{0U, count - 1U}(engine);
            const bool snaps = (index / 2U) % 2U != 0U;
            const double away = target % 2U == 0U ? -1.0 : 1.0;
            const double offset = away * (snaps ? -radius / 4.0 : gap / 2.0);
            const double cross = coupled ? radius * (1.0 + static_cast<double>(index) / static_cast<double>(samples)) * (index % 2U == 0U ? -1.0 : 1.0) : 0.0;
            const std::array trial{fixture.landmarks[target].at + offset, cross};
            probes[index] = {.trial = trial, .pointer = anchor + ON_3dVector{trial[0], trial[1], 0.0}, .landmark = snaps ? target : count};
        });
        const auto snap = [&](const Attract_probe& probe) {
            auto trial = probe.trial;
            drag.sampled = probe.pointer;
            return rhino::interactive::gestures::attract(reader, base, drag, component, std::span{trial}.first(component_count), limit)
                .and_then(&rhino::interactive::gestures::Magnet::landmark)
                .value_or(count);
        };
        const auto& warm = probes.back();
        verify(state, warm.landmark, snap(warm));

        std::array<std::uint32_t, samples> captured{};
        const auto measured = measure_batch(state, static_cast<benchmark::IterationCount>(probes.size()), [&] {
            std::ranges::for_each(std::views::indices(probes.size()), [&](std::size_t index) { captured[index] = snap(probes[index]); });
            return std::span<const std::uint32_t>{captured};
        });
        std::array<std::uint32_t, samples> expected{};
        std::ranges::transform(probes, expected.begin(), &Attract_probe::landmark);
        record_digest(state, digest(expected));
        verify(state, std::ranges::equal(expected, measured), "magnet attraction disagreed with landmark snap radius");
        processed(state, count, count * sizeof(rhino_landmark));
    });
}

}
