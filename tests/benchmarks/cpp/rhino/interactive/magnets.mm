#include <benchmark/state.h>
#include <benchmark/types.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <optional>
#include <ranges>
#include <utility>
#include <vector>

#include "bench/deterministic_lcg.hpp"
#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "rhino/interactive/gestures/solvers.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/geometry.h"
#include "rhino/values/identities.h"
#include "scene.hpp"

namespace bench::interactive {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::size_t attract_probes = 64UZ;
constexpr double landmark_step = 10.0;
constexpr double snap_offset = 1.0;
constexpr double miss_offset = 5.0;
constexpr double range_low = -1000.0;
constexpr double range_high = 10'000.0;
constexpr std::uint32_t no_landmark = std::numeric_limits<std::uint32_t>::max();

// --- [MODELS] --------------------------------------------------------------------------

struct Attract_probe {
    double other;
    double asked;
    std::uint32_t expected_landmark;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto snapped_component_of(Drag_coupling coupling) noexcept -> std::uint32_t {
    switch (coupling) {
    case Drag_coupling::steady:
        return 0U;
    case Drag_coupling::coupled:
        return 1U;
    }
    std::unreachable();
}

auto magnet_fixture_of(std::uint32_t count, Drag_coupling coupling, Deterministic_lcg& lcg) -> Display_list {
    const std::uint32_t snapped = snapped_component_of(coupling);
    const std::uint32_t component_count = snapped + 1U;
    auto fixture = display_list_of(1U, 2U, lcg, [](std::uint32_t) static { return std::vector<rhino_operation>{}; }, [](std::uint32_t) static { return marker_of(); });
    fixture.parts.front().origin = {.x = scalar(0.0), .y = scalar(0.0), .z = scalar(0.0)};
    fixture.landmarks = std::views::indices(count)
                        | std::views::transform([](std::uint32_t index) static { return rhino_landmark{.at = landmark_step * static_cast<double>(index), .name = {}}; })
                        | std::ranges::to<std::vector>();
    std::ranges::for_each(fixture.components, [](rhino_component& component) static { component.range = std::bit_cast<rhino_interval>(ON_Interval{range_low, range_high}); });
    fixture.components[snapped].landmarks = {.first = 0U, .count = count};
    fixture.motions = {rhino_motion{
        .plane = world_plane(0.0),
        .origin = {},
        .spans = {},
        .components = {.first = 0U, .count = component_count},
        .rail = 0U,
        .axes = (1U << component_count) - 1U,
        .kind = rhino_motion_kind_translate,
        .flags = rhino_motion_flags_none
    }};
    fixture.drags.front().motions = {.first = 0U, .count = 1U};
    return fixture;
}

auto probes_of(std::uint32_t count, Deterministic_lcg& lcg) -> std::array<Attract_probe, attract_probes> {
    std::array<Attract_probe, attract_probes> probes{};
    std::ranges::for_each(std::views::indices(attract_probes), [&](std::size_t index) {
        const auto target = static_cast<std::uint32_t>(lcg.next_index(count));
        const bool snaps = (index % 2UZ) == 0UZ;
        probes[index] = {
            .other = 0.5 * static_cast<double>(index), .asked = (landmark_step * static_cast<double>(target)) + (snaps ? snap_offset : miss_offset), .expected_landmark = snaps ? target : no_landmark
        };
    });
    return probes;
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto attract(benchmark::State& state, Drag_coupling coupling) -> void {
    const auto count = static_cast<std::uint32_t>(state.range(0));
    const std::uint32_t snapped_component = snapped_component_of(coupling);
    Deterministic_lcg lcg{interactive_seed ^ count};
    const auto fixture = magnet_fixture_of(count, coupling, lcg);
    const auto probes = probes_of(count, lcg);
    with_list(state, fixture, [&](rhino_session&, rhino_handle, rhino::interactive::scene::List& held) {
        rhino::interactive::scene::Evaluation& evaluation = rhino::interactive::scene::viewless(held, rhino::interactive::scene::Clock::time_point{});
        evaluation.screen = ON_Xform::DiagonalTransformation(2.0, 2.0, 1.0);
        rhino::interactive::gestures::Drag drag{
            .settings = {},
            .base = rhino::interactive::scene::base_of(held, evaluation),
            .initials = {},
            .workspace = {},
            .motions = {},
            .outer = {},
            .frames = {},
            .order = {},
            .joins = {},
            .candidates = {},
            .anchors = std::nullopt,
            .capture = std::nullopt,
            .inverse = ON_Xform::IdentityTransformation,
            .start = ON_3dPoint::Origin,
            .sampled = ON_3dPoint::Origin,
            .geared = ON_3dPoint::Origin,
            .screen = {},
            .pull = std::nullopt,
            .grid = std::nullopt,
            .part = 0U,
            .primary = snapped_component,
            .clamped = false
        };
        const rhino::interactive::scene::Reader reader{held, evaluation, 0U};
        const rhino::interactive::scene::Reader base_reader{drag.base.snapshot, drag.base.evaluation, 0U};
        const ON_Interval limit{range_low, range_high};
        std::array<double, 2> warm_trial = coupling == Drag_coupling::steady ? std::array{snap_offset, 0.0} : std::array{-1.0, snap_offset};
        const auto warmed = rhino::interactive::gestures::attract(reader, base_reader, drag, snapped_component, warm_trial, limit);
        verify_oracle(state, warmed.has_value() && warmed->landmark == 0U, "warmup magnet attract failed to capture landmark 0");
        std::array<std::uint32_t, attract_probes> snapped{};
        const auto last = measure_batch(state, static_cast<benchmark::IterationCount>(attract_probes), [&] {
            std::ranges::transform(probes, snapped.begin(), [&](Attract_probe probe) {
                std::array<double, 2> trial = coupling == Drag_coupling::steady ? std::array{probe.asked, 0.0} : std::array{probe.other, probe.asked};
                return rhino::interactive::gestures::attract(reader, base_reader, drag, snapped_component, trial, limit)
                    .and_then([](const rhino::interactive::gestures::Magnet& magnet) static noexcept { return magnet.landmark; })
                    .value_or(no_landmark);
            });
            return snapped.back();
        });
        const auto expected = probes | std::views::transform(&Attract_probe::expected_landmark) | std::ranges::to<std::vector>();
        verify_oracle(state, last == expected.back(), "magnet attraction disagreed with landmark snap radius");
        verify_oracle(state, digest(expected), digest(snapped));
        processed(state, count, count * sizeof(rhino_landmark));
    });
}

}
