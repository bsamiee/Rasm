#include "rhino/interactive/lists.h"

#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <optional>
#include <random>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "bench/results.hpp"
#include "bench/runner.hpp"
#include "rhino/session/library.h"
#include "rhino/values/errors.h"
#include "rhino/values/geometry.h"
#include "rhino/values/identities.h"
#include "scene.hpp"

namespace bench::interactive {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr double lift = 12.5;
constexpr double value_shift = 1.25;
constexpr std::uint32_t shared_program_count = 16U;

// --- [TYPES] ---------------------------------------------------------------------------

struct Bounds_pair {
    ON_BoundingBox updated;
    ON_BoundingBox restored;
};

struct Shared_program {
    std::uint32_t current;
    std::uint32_t initial;
    double scale;

    auto instructions() const -> std::array<rhino_operation, 7> {
        return {
            operation(rhino_operation_kind_component, current),
            operation(rhino_operation_kind_initial, initial),
            operation(rhino_operation_kind_add),
            constant(scale),
            operation(rhino_operation_kind_multiply),
            operation(rhino_operation_kind_requested, current),
            operation(rhino_operation_kind_minimum)
        };
    }

    auto coordinate(std::span<const double> values) const -> double { return std::fmin((values[current] + values[initial]) * scale, values[current]); }
};

struct Values_case {
    Display_list fixture;
    std::vector<double> targets;
    std::ranges::minmax_result<double> expected_updated;
    std::ranges::minmax_result<double> expected_restored;
};

struct Placement_tree {
    static constexpr double root = 1.0;

    std::vector<std::uint32_t> components;
    bool reversed;
    std::optional<double> factor{};

    auto part_at(std::uint32_t level_order) const -> std::uint32_t { return reversed ? static_cast<std::uint32_t>(components.size()) - 1U - level_order : level_order; }

    auto parent_of(std::uint32_t part) const -> std::uint32_t { return part_at((part_at(part) - 1U) / 2U); }

    auto encode(Display_list& list) const -> void {
        const auto multiply = factor.transform([](double scale) static { return std::array{constant(scale), operation(rhino_operation_kind_multiply)}; });
        const auto tail = multiply.transform([](const auto& operations) static -> std::span<const rhino_operation> { return operations; }).value_or(std::span<const rhino_operation>{});
        const auto child = [&](std::uint32_t part) {
            const std::array sum{operation(rhino_operation_kind_placed, parent_of(part)), operation(rhino_operation_kind_component, components[part]), operation(rhino_operation_kind_add)};
            return list.append_program(std::views::concat(sum, tail));
        };
        const auto root_part = part_at(0U);
        std::ranges::for_each(std::views::indices(static_cast<std::uint32_t>(components.size())),
            [&](std::uint32_t part) { list.parts[part].origin.x.program = part == root_part ? list.append_program(std::array{constant(root)}) : child(part); });
    }

    auto coordinates(std::span<const double> values) const -> std::vector<double> {
        std::vector<double> xs(components.size());
        xs[part_at(0U)] = root;
        const double scale = factor.value_or(1.0);
        auto children = std::views::indices(static_cast<std::uint32_t>(components.size())) | std::views::drop(1) | std::views::transform([this](std::uint32_t rank) { return part_at(rank); });
        std::ranges::for_each(children, [&](std::uint32_t part) { xs[part] = (xs[parent_of(part)] + values[components[part]]) * scale; });
        return xs;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto bounds_of(rhino_session& session, rhino_handle list) -> ON_BoundingBox {
    rhino_bounding_box bounds{};
    return rhino_display_list_bounds_read(&session, list, &bounds) == rhino_status_done ? std::bit_cast<ON_BoundingBox>(bounds) : ON_BoundingBox::EmptyBoundingBox;
}

// --- [FIXTURES] ------------------------------------------------------------------------

auto value_changes(Display_list fixture, std::invocable<std::span<const double>> auto extents) -> Values_case {
    auto targets = fixture.values | std::views::transform([](double value) static { return value + value_shift; }) | std::ranges::to<std::vector>();
    const auto updated = std::invoke(extents, std::span<const double>{targets});
    const auto restored = std::invoke(extents, std::span<const double>{fixture.values});
    return {.fixture = std::move(fixture), .targets = std::move(targets), .expected_updated = updated, .expected_restored = restored};
}

auto shared_case_of(std::uint32_t count, std::mt19937& engine) -> Values_case {
    const auto slots = generate_rows(shared_program_count, [&](std::uint32_t index) {
        return Shared_program{
            .current = std::uniform_int_distribution<std::uint32_t>{0U, list_components - 1U}(engine),
            .initial = std::uniform_int_distribution<std::uint32_t>{0U, list_components - 1U}(engine),
            .scale = 0.45 + 0.02 * index
        };
    });
    auto fixture = display_list_of(count, list_components, engine, [](std::uint32_t) static { return marker_of(); });
    const auto programs = generate_rows(slots.size(), [&](std::size_t slot) { return fixture.append_program(slots[slot].instructions()); });
    std::ranges::for_each(std::views::enumerate(fixture.parts), [&](auto row) {
        auto [index, part] = row;
        part.origin.x.program = programs[static_cast<std::size_t>(index) % programs.size()];
    });
    return value_changes(std::move(fixture), [&](std::span<const double> values) {
        return std::ranges::minmax(
            std::span{slots}.first(std::min<std::size_t>(count, slots.size())) | std::views::transform([values](const Shared_program& slot) { return slot.coordinate(values); }));
    });
}

auto placement_tree(std::uint32_t count, std::mt19937& engine, bool reversed, std::optional<double> factor = {}) -> Placement_tree {
    return {.components = generate_rows(count, [&](std::uint32_t) { return std::uniform_int_distribution<std::uint32_t>{0U, list_components - 1U}(engine); }), .reversed = reversed, .factor = factor};
}

auto chained_case_of(std::uint32_t count, std::mt19937& engine) -> Values_case {
    const auto tree = placement_tree(count, engine, false, 0.5);
    auto fixture = display_list_of(count, list_components, engine, [](std::uint32_t) static { return marker_of(); });
    tree.encode(fixture);
    return value_changes(std::move(fixture), [&](std::span<const double> values) { return std::ranges::minmax(tree.coordinates(values)); });
}

auto values_case_of(std::uint32_t count, Program_kind kind, std::mt19937& engine) -> Values_case {
    switch (kind) {
    case Program_kind::shared:
        return shared_case_of(count, engine);
    case Program_kind::chained:
        return chained_case_of(count, engine);
    }
    std::unreachable();
}

}

// --- [BENCHMARKS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto display_list_define(benchmark::State& state) -> void {
    const auto count = static_cast<std::uint32_t>(state.range(0));
    std::mt19937 engine{interactive_seed ^ count};
    const auto tree = placement_tree(count, engine, true);
    auto fixture = display_list_of(count, list_components, engine, [&](std::uint32_t) {
        const double outer = std::uniform_real_distribution<>{2.5, 6.5}(engine);
        const double angle = std::uniform_real_distribution<>{0.0, ON_2PI}(engine);
        const double sweep = std::uniform_real_distribution<>{0.5, ON_2PI - 0.1}(engine);
        return sector_of(0.5 * outer, outer, angle, sweep);
    });
    tree.encode(fixture);
    auto lifted = fixture.parts;
    std::ranges::for_each(lifted, [](rhino_part& part) static { part.origin.y.constant += lift; });
    const auto base = fixture.spec();
    auto moved = base;
    std::span{moved.pools}[rhino_display_pool_parts] = {.data = lifted.data(), .count = lifted.size()};
    const double expected_max_z = std::ranges::max(fixture.parts | std::views::transform([](const rhino_part& part) static { return part.origin.z.constant; }));
    with_registered_list(state, fixture, [&](rhino_session& session, rhino_handle list) {
        const auto xs = tree.coordinates(fixture.values);
        const auto expected_max_x = std::ranges::max(std::views::zip_transform(
            [](const rhino_primitive& primitive, double x) static {
                const rhino_sector& sector = primitive.data.sector;
                const ON_Plane plane{ON_3dPoint{x, 0.0, 0.0}, std::bit_cast<ON_3dVector>(sector.plane.xaxis), std::bit_cast<ON_3dVector>(sector.plane.yaxis)};
                const auto end_x = [&](double radius) { return ON_Arc{plane, radius, sector.to.constant}.BoundingBox().Max().x; };
                return std::max(end_x(sector.inner.constant), end_x(sector.outer.constant));
            },
            fixture.primitives,
            xs));
        const auto original = bounds_of(session, list);
        const auto defined = measure_batch(state, 2, [&] {
            return rhino_display_list_define(&session, list, &base, nullptr) == rhino_status_done && rhino_display_list_define(&session, list, &moved, nullptr) == rhino_status_done;
        });
        const auto current = bounds_of(session, list);
        const double tolerance = ON_SQRT_EPSILON * (original.Diagonal().Length() + lift + 1.0);
        verify(state,
            defined && original.IsValid() && current.IsValid() && current.m_min.DistanceTo(original.m_min + ON_3dVector{0.0, lift, 0.0}) <= tolerance
                && current.m_max.DistanceTo(original.m_max + ON_3dVector{0.0, lift, 0.0}) <= tolerance,
            "display-list redefinition did not lift the complete bounds");
        verify(state, expected_max_x, current.m_max.x, tolerance);
        verify(state, expected_max_z, current.m_max.z, tolerance);
        processed(state, count, count * (sizeof(rhino_part) + sizeof(rhino_primitive)) + fixture.operations.size() * sizeof(rhino_operation));
    });
}

[[gnu::aligned(128)]] auto display_list_values_set(benchmark::State& state, Program_kind kind) -> void {
    const auto count = static_cast<std::uint32_t>(state.range(0));
    std::mt19937 engine{interactive_seed ^ count};
    const Values_case scenario = values_case_of(count, kind, engine);
    with_registered_list(state, scenario.fixture, [&](rhino_session& session, rhino_handle list) {
        const auto warmed = bounds_of(session, list);
        verify(state, warmed.IsValid(), "could not evaluate initial display-list bounds");
        const auto frame = [&](std::span<const double> values) {
            const bool changed = rhino_display_list_values_set(&session, list, 0U, values.data(), values.size(), {}, nullptr) == rhino_status_done;
            return changed ? bounds_of(session, list) : ON_BoundingBox::EmptyBoundingBox;
        };
        const Bounds_pair last = measure_batch(state, 2, [&] { return Bounds_pair{.updated = frame(scenario.targets), .restored = frame(scenario.fixture.values)}; });
        const double tolerance = ON_SQRT_EPSILON * (std::fabs(scenario.expected_updated.max) + std::fabs(scenario.expected_restored.min) + 1.0);
        verify(state,
            last.updated.IsValid() && last.restored.IsValid() && std::fabs(last.updated.m_min.x - scenario.expected_updated.min) <= tolerance
                && std::fabs(last.updated.m_max.x - scenario.expected_updated.max) <= tolerance && std::fabs(last.restored.m_min.x - scenario.expected_restored.min) <= tolerance
                && std::fabs(last.restored.m_max.x - scenario.expected_restored.max) <= tolerance && std::fabs(last.updated.m_max.x - last.restored.m_max.x) > ON_ZERO_TOLERANCE,
            "evaluated display-list extents disagree with independent program results");
        verify(state, scenario.expected_updated.max, last.updated.m_max.x, tolerance);
        processed(state, count, count * sizeof(rhino_part));
    });
}

}
