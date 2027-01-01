#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstdint>
#include <optional>
#include <random>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>

#include "bench/results.hxx"
#include "bench/runner.hxx"
#include "rhino/errors.h"
#include "rhino/geometry.h"
#include "rhino/identities.h"
#include "rhino/session.h"
#include "rhino/widgets/lists/display_lists.h"
#include "rhino_host/evaluated_list.hxx"
#include "rhino_host/library_session.hxx"

#include "scene.hxx"

namespace bench::widgets {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::uint32_t list_components = 64U;
constexpr std::uint32_t shared_programs = 16U;

constexpr double lift = 12.5;
constexpr double value_shift = 1.25;

// --- [TYPES] ---------------------------------------------------------------------------

struct Values_case {
    test::Display_list fixture;
    std::vector<double> targets;
    std::ranges::minmax_result<double> expected_updated;
    std::ranges::minmax_result<double> expected_restored;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto bounds_of(const decltype(test::open_session())::value_type& session, rhino_handle list) -> ON_BoundingBox {
    rhino_bounding_box bounds{};
    return rhino_display_list_bounds_read(session.get(), list, 0U, {}, &bounds) == rhino_status_done ? std::bit_cast<ON_BoundingBox>(bounds) : ON_BoundingBox::EmptyBoundingBox;
}

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr auto operation(rhino_operation_kind kind, std::uint32_t component = 0U) noexcept -> rhino_operation { return {.component = component, .kind = kind}; }

constexpr auto constant(double value) noexcept -> rhino_operation { return {.constant = value, .kind = rhino_operation_kind_constant}; }

struct Placement_tree {
    static constexpr double root = 1.0;

    std::vector<std::uint32_t> components;
    bool reversed;
    std::optional<double> factor{};

    auto part_at(std::uint32_t level_order) const -> std::uint32_t { return reversed ? static_cast<std::uint32_t>(components.size()) - 1U - level_order : level_order; }

    auto parent_of(std::uint32_t part) const -> std::uint32_t { return part_at((part_at(part) - 1U) / 2U); }

    auto encode(test::Display_list& list) const -> void {
        const auto multiply = factor.transform([](double scale) static { return std::array{constant(scale), operation(rhino_operation_kind_multiply)}; });
        const auto child = [&](std::uint32_t part) {
            const std::array sum{operation(rhino_operation_kind_placed, parent_of(part)), operation(rhino_operation_kind_component, components[part]), operation(rhino_operation_kind_add)};
            return list.append_program(std::views::concat(sum, multiply | std::views::join));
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

struct Shared_program {
    std::uint32_t current;
    std::uint32_t initial;
    double scale;

    auto operations() const -> std::array<rhino_operation, 7> {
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

auto placement_tree(std::uint32_t count, std::mt19937& engine, bool reversed, std::optional<double> factor = {}) -> Placement_tree {
    return {.components = generate_rows(count, [&](std::uint32_t) { return std::uniform_int_distribution<std::uint32_t>{0U, list_components - 1U}(engine); }), .reversed = reversed, .factor = factor};
}

auto changed_case_of(test::Display_list fixture, std::invocable<std::span<const double>> auto coordinates) -> Values_case {
    auto targets = fixture.values | std::views::transform([](double value) static { return value + value_shift; }) | std::ranges::to<std::vector>();
    const auto updated = std::ranges::minmax(coordinates(targets));
    const auto restored = std::ranges::minmax(coordinates(fixture.values));
    return {.fixture = std::move(fixture), .targets = std::move(targets), .expected_updated = updated, .expected_restored = restored};
}

auto chained_case_of(std::uint32_t count, std::mt19937& engine) -> Values_case {
    const auto tree = placement_tree(count, engine, false, 0.5);
    auto fixture = display_list_of(count, list_components, engine);
    tree.encode(fixture);
    return changed_case_of(std::move(fixture), [&tree](std::span<const double> values) { return tree.coordinates(values); });
}

auto shared_case_of(std::uint32_t count, std::mt19937& engine) -> Values_case {
    const auto drawn = [&engine] { return std::uniform_int_distribution<std::uint32_t>{0U, list_components - 1U}(engine); };
    const auto programs = generate_rows(shared_programs, [&](std::uint32_t index) { return Shared_program{.current = drawn(), .initial = drawn(), .scale = 0.45 + 0.02 * index}; });
    auto fixture = display_list_of(count, list_components, engine);
    const auto placed = generate_rows(shared_programs, [&](std::uint32_t index) { return fixture.append_program(programs[index].operations()); });
    std::ranges::for_each(std::views::indices(count), [&](std::uint32_t part) { fixture.parts[part].origin.x.program = placed[part % shared_programs]; });
    return changed_case_of(
        std::move(fixture), [&programs](std::span<const double> values) { return programs | std::views::transform([values](const Shared_program& program) { return program.coordinate(values); }); });
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto display_list_define(benchmark::State& state) -> void {
    auto [count, engine] = Workload{state};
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
    with_registered_list(state, fixture, [&](const auto& session, rhino_handle list) {
        const auto xs = tree.coordinates(fixture.values);
        const auto expected_max_x = std::ranges::max(std::views::zip_transform(
            [](const rhino_primitive& primitive, double x) static {
                const rhino_sector& sector = primitive.data.sector;
                const ON_Plane plane{ON_3dPoint{x, 0.0, 0.0}, std::bit_cast<ON_3dVector>(sector.xaxis), std::bit_cast<ON_3dVector>(sector.yaxis)};
                const auto end_x = [&](double radius) { return ON_Arc{plane, radius, sector.to.constant}.BoundingBox().Max().x; };
                return std::max(end_x(sector.inner.constant), end_x(sector.outer.constant));
            },
            fixture.primitives,
            xs));
        const auto original = bounds_of(session, list);
        const auto defined = measure_batch(state, 2, [&] {
            return rhino_display_list_define(session.get(), list, &base, nullptr) == rhino_status_done && rhino_display_list_define(session.get(), list, &moved, nullptr) == rhino_status_done;
        });
        const auto current = bounds_of(session, list);
        const double tolerance = ON_SQRT_EPSILON * (original.Diagonal().Length() + lift + 1.0);
        verify(state,
            defined && original.IsValid() && current.IsValid() && current.m_min.DistanceTo(original.m_min + ON_3dVector{0.0, lift, 0.0}) <= tolerance
                && current.m_max.DistanceTo(original.m_max + ON_3dVector{0.0, lift, 0.0}) <= tolerance,
            "display-list redefinition did not lift the complete bounds");
        verify(state, expected_max_x, current.m_max.x, tolerance);
        verify(state, expected_max_z, current.m_max.z, tolerance);
    });
}

template <auto Scenario>
[[gnu::aligned(128)]] auto display_list_values_set(benchmark::State& state) -> void {
    auto [count, engine] = Workload{state};
    const auto scenario = Scenario(count, engine);
    with_registered_list(state, scenario.fixture, [&](const auto& session, rhino_handle list) {
        const auto warmed = bounds_of(session, list);
        verify(state, warmed.IsValid(), "could not evaluate initial display-list bounds");
        const auto frame = [&](std::span<const double> values) {
            const bool changed = rhino_display_list_values_set(session.get(), list, 0U, values.data(), values.size(), {}) == rhino_status_done;
            return changed ? bounds_of(session, list) : ON_BoundingBox::EmptyBoundingBox;
        };
        const auto [updated, restored] = measure_batch(state, 2, [&] { return std::array{frame(scenario.targets), frame(scenario.fixture.values)}; });
        const double tolerance = ON_SQRT_EPSILON * (std::fabs(scenario.expected_updated.max) + std::fabs(scenario.expected_restored.min) + 1.0);
        const auto matches = [tolerance](const ON_BoundingBox& bounds, std::ranges::minmax_result<double> expected) {
            return bounds.IsValid() && std::fabs(bounds.m_min.x - expected.min) <= tolerance && std::fabs(bounds.m_max.x - expected.max) <= tolerance;
        };
        verify(state,
            matches(updated, scenario.expected_updated) && matches(restored, scenario.expected_restored) && std::fabs(updated.m_max.x - restored.m_max.x) > ON_ZERO_TOLERANCE,
            "evaluated display-list extents disagree with independent program results");
        verify(state, scenario.expected_updated.max, updated.m_max.x, tolerance);
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_lists() -> void {
    benchmark::RegisterBenchmark("widgets/display_list_define", display_list_define)->ArgName("parts")->Arg(1'024);
    benchmark::RegisterBenchmark("widgets/display_list_values_set/chained", display_list_values_set<chained_case_of>)->ArgName("parts")->Arg(1'024);
    benchmark::RegisterBenchmark("widgets/display_list_values_set/shared", display_list_values_set<shared_case_of>)->ArgName("parts")->Arg(1'024);
}

}
