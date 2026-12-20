#include "rhino/interactive/lists.h"

#include <benchmark/state.h>

#include <algorithm>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "bench/deterministic_lcg.hpp"
#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "rhino/session/display.h"
#include "rhino/session/library.h"
#include "rhino/values/errors.h"
#include "rhino/values/geometry.h"
#include "rhino/values/identities.h"
#include "scene.hpp"

namespace bench::interactive {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr double lift = 12.5;
constexpr double value_shift = 1.25;
constexpr std::uint32_t shared_program_count = 16U;
constexpr std::uint32_t shared_program_length = 7U;

// --- [MODELS] --------------------------------------------------------------------------

struct Define_specs {
    rhino_display_list base;
    rhino_display_list moved;
};

struct Bounds_pair {
    ON_BoundingBox updated;
    ON_BoundingBox restored;
};

struct Extent_x {
    double min;
    double max;
};

struct Shared_slot {
    std::uint32_t first;
    std::uint32_t second;
};

struct Values_case {
    Display_list fixture;
    std::vector<double> targets;
    Extent_x expected_updated;
    Extent_x expected_restored;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto reverse_parent_of(std::uint32_t part, std::uint32_t count) noexcept -> std::uint32_t { return count - 1U - (((count - 2U) - part) / 2U); }

auto bounds_of(const std::unique_ptr<rhino_session, std::constant_wrapper<rhino_close>>& session, rhino_handle list) -> ON_BoundingBox {
    rhino_bounding_box bounds{};
    return rhino_display_list_bounds_read(session.get(), list, &bounds) == rhino_status_done ? std::bit_cast<ON_BoundingBox>(bounds) : ON_BoundingBox::EmptyBoundingBox;
}

auto lifted(Display_list list) -> Display_list {
    std::ranges::for_each(list.parts, [](rhino_part& part) static { part.origin.y.constant += lift; });
    return list;
}

auto shared_scale(std::uint32_t slot) noexcept -> double { return 0.45 + (0.02 * static_cast<double>(slot)); }

auto shifted_values(std::span<const double> values) -> std::vector<double> {
    return values | std::views::transform([](double value) static { return value + value_shift; }) | std::ranges::to<std::vector>();
}

auto expected_shared_x(std::span<const double> values, std::span<const Shared_slot> slots, std::uint32_t count) -> Extent_x {
    auto coords = std::views::indices(count) | std::views::transform([&](std::uint32_t part) {
        const std::uint32_t slot = part % shared_program_count;
        const Shared_slot entry = slots[slot];
        return std::fmin((values[entry.first] + values[entry.second]) * shared_scale(slot), values[entry.first]);
    });
    const auto [low, high] = std::ranges::minmax(coords);
    return {.min = low, .max = high};
}

auto expected_chained_x(std::span<const double> values, std::span<const std::uint32_t> components) -> Extent_x {
    const auto position = [&](this const auto& placed, std::uint32_t part) -> double { return part == 0U ? 1.0 : (placed(parent_of(part)) + values[components[part]]) * 0.5; };
    const auto coords = std::views::indices(std::max(1U, static_cast<std::uint32_t>(components.size()))) | std::views::transform(position);
    const auto [low, high] = std::ranges::minmax(coords);
    return {.min = low, .max = high};
}

auto shared_case_of(std::uint32_t count, Deterministic_lcg& lcg) -> Values_case {
    const auto slots = std::views::indices(shared_program_count) | std::views::transform([&](std::uint32_t) {
        return Shared_slot{.first = static_cast<std::uint32_t>(lcg.next_index(list_components)), .second = static_cast<std::uint32_t>(lcg.next_index(list_components))};
    }) | std::ranges::to<std::vector>();
    auto fixture = display_list_of(count, list_components, lcg, [](std::uint32_t) static { return std::vector<rhino_operation>{}; }, [](std::uint32_t) static { return marker_of(); });
    fixture.operations = std::views::indices(shared_program_count) | std::views::transform([&](std::uint32_t slot) {
        const Shared_slot entry = slots[slot];
        return std::vector{
            operation(rhino_operation_kind_component, entry.first),
            operation(rhino_operation_kind_initial, entry.second),
            operation(rhino_operation_kind_add),
            constant(shared_scale(slot)),
            operation(rhino_operation_kind_multiply),
            operation(rhino_operation_kind_requested, entry.first),
            operation(rhino_operation_kind_minimum)
        };
    }) | std::views::join | std::ranges::to<std::vector>();
    std::ranges::for_each(std::views::indices(count),
        [&](std::uint32_t part) { fixture.parts[part].origin.x = {.constant = 0.0, .program = {.first = (part % shared_program_count) * shared_program_length, .count = shared_program_length}}; });
    auto targets = shifted_values(fixture.values);
    const Extent_x expected_updated = expected_shared_x(targets, slots, count);
    const Extent_x expected_restored = expected_shared_x(fixture.values, slots, count);
    return {.fixture = std::move(fixture), .targets = std::move(targets), .expected_updated = expected_updated, .expected_restored = expected_restored};
}

auto chained_case_of(std::uint32_t count, Deterministic_lcg& lcg) -> Values_case {
    const auto components =
        std::views::indices(count) | std::views::transform([&](std::uint32_t) { return static_cast<std::uint32_t>(lcg.next_index(list_components)); }) | std::ranges::to<std::vector>();
    auto fixture = display_list_of(
        count,
        list_components,
        lcg,
        [&](std::uint32_t part) -> std::vector<rhino_operation> {
            return part == 0U ? std::vector{constant(1.0)}
                              : std::vector{
                                    operation(rhino_operation_kind_placed, parent_of(part)),
                                    operation(rhino_operation_kind_component, components[part]),
                                    operation(rhino_operation_kind_add),
                                    constant(0.5),
                                    operation(rhino_operation_kind_multiply)
                                };
        },
        [](std::uint32_t) static { return marker_of(); });
    auto targets = shifted_values(fixture.values);
    const Extent_x expected_updated = expected_chained_x(targets, components);
    const Extent_x expected_restored = expected_chained_x(fixture.values, components);
    return {.fixture = std::move(fixture), .targets = std::move(targets), .expected_updated = expected_updated, .expected_restored = expected_restored};
}

auto values_case_of(std::uint32_t count, Program_kind kind, Deterministic_lcg& lcg) -> Values_case {
    switch (kind) {
    case Program_kind::shared:
        return shared_case_of(count, lcg);
    case Program_kind::chained:
        return chained_case_of(count, lcg);
    }
    std::unreachable();
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto display_list_define(benchmark::State& state) -> void {
    const auto count = static_cast<std::uint32_t>(state.range(0));
    Deterministic_lcg lcg{interactive_seed ^ count};
    const auto components =
        std::views::indices(count) | std::views::transform([&](std::uint32_t) { return static_cast<std::uint32_t>(lcg.next_index(list_components)); }) | std::ranges::to<std::vector>();
    const auto fixture = display_list_of(
        count,
        list_components,
        lcg,
        [&](std::uint32_t part) -> std::vector<rhino_operation> {
            return part + 1U == count
                       ? std::vector{constant(1.0)}
                       : std::vector{
                             operation(rhino_operation_kind_placed, reverse_parent_of(part, count)), operation(rhino_operation_kind_component, components[part]), operation(rhino_operation_kind_add)
                         };
        },
        [&](std::uint32_t) {
            const double outer = 2.5 + (lcg.next_unit() * 4.0);
            return sector_of(0.5 * outer, outer, lcg.next_unit() * ON_2PI, 0.5 + (lcg.next_unit() * (ON_2PI - 0.6)));
        });
    const auto moved = lifted(fixture);
    const Define_specs specs{.base = fixture.spec(), .moved = moved.spec()};
    const double expected_max_z = std::ranges::max(fixture.parts | std::views::transform([](const rhino_part& part) static { return part.origin.z.constant; }));
    with_registered_list(state, fixture, [&](const auto& session, rhino_handle list) {
        const auto center_x = [&](this const auto& placed, std::uint32_t part) -> double {
            return part + 1U == count ? 1.0 : placed(reverse_parent_of(part, count)) + fixture.values[components[part]];
        };
        const auto expected_max_x = std::ranges::max(std::views::indices(count) | std::views::transform([&](std::uint32_t part) {
            const rhino_sector& sector = fixture.primitives[part].data.sector;
            const ON_Plane plane{ON_3dPoint{center_x(part), 0.0, 0.0}, std::bit_cast<ON_3dVector>(sector.plane.xaxis), std::bit_cast<ON_3dVector>(sector.plane.yaxis)};
            const auto end_x = [&](double radius) { return ON_Arc{plane, radius, sector.to.constant}.BoundingBox().Max().x; };
            return std::max(end_x(sector.inner.constant), end_x(sector.outer.constant));
        }));
        const auto original = bounds_of(session, list);
        const auto defined = measure_batch(state, 2, [&] {
            return rhino_display_list_define(session.get(), list, &specs.base, nullptr) == rhino_status_done
                   && rhino_display_list_define(session.get(), list, &specs.moved, nullptr) == rhino_status_done;
        });
        const auto current = bounds_of(session, list);
        const double tolerance = ON_SQRT_EPSILON * (original.Diagonal().Length() + lift + 1.0);
        verify_oracle(state,
            defined && original.IsValid() && current.IsValid() && current.m_min.DistanceTo(original.m_min + ON_3dVector{0.0, lift, 0.0}) <= tolerance
                && current.m_max.DistanceTo(original.m_max + ON_3dVector{0.0, lift, 0.0}) <= tolerance,
            "display-list redefinition did not lift the complete bounds");
        verify_oracle(state, expected_max_x, current.m_max.x, tolerance);
        verify_oracle(state, expected_max_z, current.m_max.z, tolerance);
        processed(state, count, count * (sizeof(rhino_part) + sizeof(rhino_primitive)) + fixture.operations.size() * sizeof(rhino_operation));
    });
}

[[gnu::aligned(128)]] auto display_list_values_set(benchmark::State& state, Program_kind kind) -> void {
    const auto count = static_cast<std::uint32_t>(state.range(0));
    Deterministic_lcg lcg{interactive_seed ^ count};
    const Values_case scenario = values_case_of(count, kind, lcg);
    with_registered_list(state, scenario.fixture, [&](const auto& session, rhino_handle list) {
        const auto warmed = bounds_of(session, list);
        verify_oracle(state, warmed.IsValid(), "could not evaluate initial display-list bounds");
        const auto frame = [&](const std::vector<double>& values) {
            const bool changed = rhino_display_list_values_set(session.get(), list, 0U, values.data(), values.size(), {}, nullptr) == rhino_status_done;
            return changed ? bounds_of(session, list) : ON_BoundingBox::EmptyBoundingBox;
        };
        const Bounds_pair last = measure_batch(state, 2, [&] { return Bounds_pair{.updated = frame(scenario.targets), .restored = frame(scenario.fixture.values)}; });
        const double tolerance = ON_SQRT_EPSILON * (std::fabs(scenario.expected_updated.max) + std::fabs(scenario.expected_restored.min) + 1.0);
        verify_oracle(state,
            last.updated.IsValid() && last.restored.IsValid() && std::fabs(last.updated.m_min.x - scenario.expected_updated.min) <= tolerance
                && std::fabs(last.updated.m_max.x - scenario.expected_updated.max) <= tolerance && std::fabs(last.restored.m_min.x - scenario.expected_restored.min) <= tolerance
                && std::fabs(last.restored.m_max.x - scenario.expected_restored.max) <= tolerance && std::fabs(last.updated.m_max.x - last.restored.m_max.x) > ON_ZERO_TOLERANCE,
            "evaluated display-list extents disagree with independent program results");
        verify_oracle(state, scenario.expected_updated.max, last.updated.m_max.x, tolerance);
        processed(state, count, count * sizeof(rhino_part));
    });
}

}
