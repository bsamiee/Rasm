#include "rhino/interactive/lists.h"

#include <benchmark/state.h>

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <ranges>
#include <utility>
#include <vector>

#include "bench/deterministic_lcg.hpp"
#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "cases.hpp"
#include "display_lists.hpp"
#include "rhino/core/runtime.h"

namespace rasm::bench::interactive {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr rasm_rhino_transition eased{.seconds = 1.0e6, .x1 = 0.25, .y1 = 0.1, .x2 = 0.25, .y2 = 1.0};
constexpr double lift = 12.5;

// --- [MODELS] --------------------------------------------------------------------------

struct Program_row {
    auto (*origin)(std::uint32_t part, std::uint32_t first, std::uint32_t second) -> std::vector<rasm_rhino_operation>;
    rasm_rhino_frame_kind odd_frame;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto program_of(Program program) -> Program_row {
    switch (program) {
    case Program::arithmetic:
        return {
            .origin =
                [](std::uint32_t part, std::uint32_t first, std::uint32_t second) static {
                    return std::vector{
                        operation(rasm_rhino_operation_kind_component, first),
                        operation(rasm_rhino_operation_kind_initial, second),
                        operation(rasm_rhino_operation_kind_add),
                        constant(0.75 + (0.01 * static_cast<double>(part % 19U))),
                        operation(rasm_rhino_operation_kind_multiply),
                        operation(rasm_rhino_operation_kind_requested, first),
                        operation(rasm_rhino_operation_kind_minimum),
                    };
                },
            .odd_frame = rasm_rhino_frame_kind_model,
        };
    case Program::trig_placed:
        return {
            .origin =
                [](std::uint32_t part, std::uint32_t first, std::uint32_t second) static {
                    return part == 0U ? std::vector{constant(1.0)}
                                      : std::vector{
                                            operation(rasm_rhino_operation_kind_placed, parent_of(part), part % 3U),
                                            operation(rasm_rhino_operation_kind_component, first),
                                            operation(rasm_rhino_operation_kind_cosine),
                                            operation(rasm_rhino_operation_kind_requested, second),
                                            operation(rasm_rhino_operation_kind_initial, first),
                                            operation(rasm_rhino_operation_kind_sine),
                                            operation(rasm_rhino_operation_kind_arctangent),
                                            constant(2.0),
                                            operation(rasm_rhino_operation_kind_component, second),
                                            operation(rasm_rhino_operation_kind_logarithm),
                                            operation(rasm_rhino_operation_kind_add),
                                        };
                },
            .odd_frame = rasm_rhino_frame_kind_screen,
        };
    }
}

auto lifted(Display_list list) -> Display_list {
    std::ranges::for_each(list.parts, [](rasm_rhino_part& part) { part.origin.y.constant += lift; });
    return list;
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto display_list_define(benchmark::State& state) -> void {
    const auto count = static_cast<std::uint32_t>(state.range(0));
    Deterministic_lcg lcg{interactive_seed ^ count};
    const auto fixture = display_list_of(count, list_components, lcg, chained, sector_of);
    const auto moved = lifted(fixture);
    const auto specs = std::pair{fixture.spec(), moved.spec()};
    with_list(state, fixture, [&](auto* session, auto list) {
        const auto original = bounds_of(*session, list);
        const auto defined = measure_batch(state, 2, [&] {
            return rasm_rhino_display_list_define(session, list, &specs.first) == rasm_rhino_status_done && rasm_rhino_display_list_define(session, list, &specs.second) == rasm_rhino_status_done;
        });
        const auto current = bounds_of(*session, list);
        const double tolerance = ON_SQRT_EPSILON * (original.Diagonal().Length() + lift);
        verify_oracle(state,
            defined && original.IsValid() && current.IsValid() && current.m_min.DistanceTo(original.m_min + ON_3dVector{0.0, lift, 0.0}) <= tolerance
                && current.m_max.DistanceTo(original.m_max + ON_3dVector{0.0, lift, 0.0}) <= tolerance,
            "a redefinition with every part lifted did not lift the list extents by the same distance");
        processed(state, count, count * (sizeof(rasm_rhino_part) + sizeof(rasm_rhino_primitive)) + fixture.operations.size() * sizeof(rasm_rhino_operation));
    });
}

[[gnu::aligned(128)]] auto display_list_values_set(benchmark::State& state, Program program) -> void {
    const auto row = program_of(program);
    const auto count = static_cast<std::uint32_t>(state.range(0));
    Deterministic_lcg lcg{interactive_seed ^ count};
    const auto fixture = display_list_of(count, list_components, lcg, row.origin, marker_of, row.odd_frame);
    const auto targets = fixture.values | std::views::transform([](double value) { return value + 0.5; }) | std::ranges::to<std::vector>();
    with_list(state, fixture, [&](auto* session, auto list) {
        const auto initial = bounds_of(*session, list);
        const auto frame = [&](const auto& values) {
            const bool changed = rasm_rhino_display_list_values_set(session, list, 0U, values.data(), values.size(), {}) == rasm_rhino_status_done;
            return changed ? bounds_of(*session, list) : ON_BoundingBox::EmptyBoundingBox;
        };
        const auto last = measure_batch(state, 2, [&] { return std::pair{frame(targets), frame(fixture.values)}; });
        const auto& [updated, restored] = last;
        verify_oracle(state,
            updated.IsValid() && restored.IsValid() && initial.m_min == restored.m_min && initial.m_max == restored.m_max
                && (std::abs(updated.m_min.x - restored.m_min.x) > ON_ZERO_TOLERANCE || std::abs(updated.m_max.x - restored.m_max.x) > ON_ZERO_TOLERANCE),
            "the component program did not change and restore its extents");
        processed(state, count, fixture.operations.size() * sizeof(rasm_rhino_operation));
    });
}

[[gnu::aligned(128)]] auto display_list_bounds_read(benchmark::State& state, Motion motion) -> void {
    const auto count = static_cast<std::uint32_t>(state.range(0));
    Deterministic_lcg lcg{interactive_seed ^ count};
    const auto fixture = display_list_of(count, list_components, lcg, chained, sector_of);
    const auto targets = fixture.values | std::views::transform([&](double) { return 2.0 + (lcg.next_unit() * 6.0); }) | std::ranges::to<std::vector>();
    with_list(state, fixture, [&](auto* session, auto list) {
        const auto before = bounds_of(*session, list);
        const auto transition = motion == Motion::animating ? eased : rasm_rhino_transition{};
        const auto status = rasm_rhino_display_list_values_set(session, list, 0U, targets.data(), targets.size(), transition);
        const auto warmed = bounds_of(*session, list);
        verify_oracle(state, status == rasm_rhino_status_done && before.IsValid() && warmed.IsValid(), "could not prepare sector animation");
        const auto last = measure(state, [&] { return bounds_of(*session, list); });
        const double tolerance = 1.0e-3 * before.Diagonal().Length();
        const auto starting = [&](const ON_BoundingBox& box) { return box.m_min.DistanceTo(before.m_min) <= tolerance && box.m_max.DistanceTo(before.m_max) <= tolerance; };
        verify_oracle(state,
            last.IsValid() && (motion == Motion::animating ? starting(last) : last.m_min == warmed.m_min && last.m_max == warmed.m_max),
            "extents left the transition's start or drifted while settled");
        processed(state, count, count * (sizeof(rasm_rhino_part) + sizeof(rasm_rhino_primitive)));
    });
}

}
