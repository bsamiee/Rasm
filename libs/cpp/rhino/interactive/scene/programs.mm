#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <flat_set>
#include <functional>
#include <limits>
#include <ranges>
#include <span>
#include <utility>

#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/identities.h"

namespace rhino::interactive::scene {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

enum class Operand : std::uint8_t { leaf, component, placed, part, binary };

struct Step {
    rhino_operation_kind kind;
    Operand operand;
    auto (*run)(const Reader& reader, std::span<double> stack, std::size_t top, const rhino_operation& operation) noexcept [[clang::nonallocating]] -> std::size_t;
};

struct Stack {
    std::size_t current;
    std::size_t deepest;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COORDINATES]

auto along(const ON_Xform& xform, const std::array<double, coordinates>& point, std::size_t axis) noexcept [[clang::nonallocating]] -> double {
    const auto rows = std::bit_cast<std::array<std::array<double, 4>, 4>>(xform.m_xform);
    const auto row = [&rows, &point](std::size_t index) noexcept {
        const auto [first, second, third, offset] = rows[index];
        return (first * point[0]) + (second * point[1]) + (third * point[2]) + offset;
    };
    return row(axis) / row(coordinates);
}

auto transformed(const ON_Xform& xform, const std::array<double, coordinates>& point) noexcept [[clang::nonallocating]] -> std::array<double, coordinates> {
    return {along(xform, point, 0U), along(xform, point, 1U), along(xform, point, 2U)};
}

auto placement_of(const Reader& reader, const rhino_operation& operation) noexcept [[clang::nonallocating]] -> const Placement& { return reader.evaluation().placements[operation.component]; }

auto origin_of(const Placement& placement) noexcept [[clang::nonallocating]] -> std::array<double, coordinates> { return std::bit_cast<std::array<double, coordinates>>(placement.frame.origin); }

// --- [STEPS]

template <auto Read>
auto push(const Reader& reader, std::span<double> stack, std::size_t top, const rhino_operation& operation) noexcept [[clang::nonallocating]] -> std::size_t {
    stack[top] = static_cast<double>(Read(reader, operation));
    return top + 1U;
}

template <auto Combine>
auto fold(const Reader&, std::span<double> stack, std::size_t top, const rhino_operation&) noexcept [[clang::nonallocating]] -> std::size_t {
    stack[top - 2U] = static_cast<double>(Combine(stack[top - 2U], stack[top - 1U]));
    return top - 1U;
}

auto proximity(const Reader& reader, std::span<double> stack, std::size_t top, const rhino_operation& operation) noexcept [[clang::nonallocating]] -> std::size_t {
    const auto& evaluation = reader.evaluation();
    const auto pointer = reader.pointer();
    const Placement& placement = placement_of(reader, operation);
    const std::size_t first = top - operation.second;
    const auto distance = [&] noexcept {
        const auto at = operation.second == 0U ? origin_of(placement) : transformed(placement.frame.sized, {stack[first], stack[first + 1U], stack[first + 2U]});
        return std::hypot(along(evaluation.screen, at, 0U) - pointer->x / evaluation.dpi, along(evaluation.screen, at, 1U) - pointer->y / evaluation.dpi);
    };
    stack[first] = pointer ? distance() : std::numeric_limits<double>::max();
    return first + 1U;
}

auto in_state(const Reader& reader, const rhino_operation& operation) noexcept [[clang::nonallocating]] -> double {
    const auto state = placement_of(reader, operation).state;
    const auto group = reader.rows().parts[operation.component].group;
    const auto& interaction = reader.list().interaction;
    return operation.second == 0U ? static_cast<double>(state)
                                  : static_cast<double>(operation.second == 1U + rhino_style_state_hover     ? in_group(reader.rows(), group, interaction.hovered)
                                                        : operation.second == 1U + rhino_style_state_focused ? in_group(reader.rows(), group, interaction.focused)
                                                                                                             : operation.second == 1U + std::to_underlying(state));
}

auto state_weight(const Reader& reader, const rhino_operation& operation) noexcept [[clang::nonallocating]] -> double {
    const Placement& part = placement_of(reader, operation);
    const auto weight = [&](rhino_style_state state) { return (operation.second & (1U << std::to_underlying(state))) != 0U ? 1.0 : 0.0; };
    return std::lerp(weight(part.previous_state), weight(part.state), part.entry);
}

auto screen_axis(const Reader& reader, const rhino_operation& operation) noexcept [[clang::nonallocating]] -> double {
    const auto& evaluation = reader.evaluation();
    const double depth = along(evaluation.screen, origin_of(reader.placement()), 2U);
    return along(reader.placement().frame.inverse, transformed(evaluation.unproject, {operation.constant, operation.ordinate, depth}), operation.axis);
}

auto viewport_point(const Reader& reader, const rhino_operation& operation) noexcept [[clang::nonallocating]] -> double {
    const ON_4iRect& port = reader.evaluation().view.port;
    const auto [first, last] = operation.axis == 0U ? std::minmax(port.left, port.right) : std::minmax(port.top, port.bottom);
    return std::lerp(static_cast<double>(first), static_cast<double>(last), operation.constant) / reader.evaluation().dpi;
}

template <rhino_operation_kind Kind, Operand Named, auto Read>
constexpr Step pushed{.kind = Kind, .operand = Named, .run = &push<Read>};

template <rhino_operation_kind Kind, auto Combine>
constexpr Step folded{.kind = Kind, .operand = Operand::binary, .run = &fold<Combine>};

constexpr std::array steps{
    pushed<rhino_operation_kind_constant, Operand::leaf, [](const Reader&, const rhino_operation& operation) static noexcept { return operation.constant; }>,
    pushed<rhino_operation_kind_component, Operand::component, [](const Reader& reader, const rhino_operation& operation) static noexcept { return reader.value(operation.component); }>,
    pushed<rhino_operation_kind_initial, Operand::component, [](const Reader& reader, const rhino_operation& operation) static noexcept { return reader.list().values[operation.component].initial; }>,
    pushed<rhino_operation_kind_requested, Operand::component, [](const Reader& reader, const rhino_operation& read) static noexcept { return reader.list().values[read.component].requested; }>,
    pushed<rhino_operation_kind_placed,
        Operand::placed,
        [](const Reader& reader, const auto& read) static noexcept { return along(reader.placement().frame.inverse, origin_of(placement_of(reader, read)), read.axis); }>,
    pushed<rhino_operation_kind_point_at, Operand::placed, [](const Reader& reader, const rhino_operation& operation) static noexcept { return placement_of(reader, operation).frame.point; }>,
    pushed<rhino_operation_kind_state, Operand::part, in_state>,
    pushed<rhino_operation_kind_seen, Operand::part, [](const Reader& reader, const rhino_operation& operation) static noexcept { return placement_of(reader, operation).seen; }>,
    pushed<rhino_operation_kind_modifier,
        Operand::leaf,
        [](const Reader& reader, const rhino_operation& operation) static noexcept {
            return operation.component != 0U && (reader.list().interaction.modifiers & operation.component) == operation.component;
        }>,
    pushed<rhino_operation_kind_point_size, Operand::leaf, [](const Reader& reader, const rhino_operation&) static noexcept { return reader.evaluation().view.point_size; }>,
    folded<rhino_operation_kind_add, std::plus{}>,
    folded<rhino_operation_kind_subtract, std::minus{}>,
    folded<rhino_operation_kind_multiply, std::multiplies{}>,
    folded<rhino_operation_kind_divide, std::divides{}>,
    folded<rhino_operation_kind_power, [](double left, double right) static noexcept { return std::pow(left, right); }>,
    folded<rhino_operation_kind_logarithm, [](double left, double right) static noexcept { return std::log(left) / std::log(right); }>,
    folded<rhino_operation_kind_minimum, [](double left, double right) static noexcept { return std::fmin(left, right); }>,
    folded<rhino_operation_kind_maximum, [](double left, double right) static noexcept { return std::fmax(left, right); }>,
    folded<rhino_operation_kind_less, std::less{}>,
    folded<rhino_operation_kind_equal, equal>,
    folded<rhino_operation_kind_cosine, [](double left, double right) static noexcept { return left * std::cos(right); }>,
    folded<rhino_operation_kind_sine, [](double left, double right) static noexcept { return left * std::sin(right); }>,
    folded<rhino_operation_kind_arctangent, [](double left, double right) static noexcept { return std::atan2(left, right); }>,
    pushed<rhino_operation_kind_screen, Operand::leaf, screen_axis>,
    Step{.kind = rhino_operation_kind_proximity, .operand = Operand::placed, .run = &proximity},
    pushed<rhino_operation_kind_taken,
        Operand::part,
        [](const Reader& reader, const rhino_operation& read) static noexcept { return reader.evaluation().taken.contains({read.component, read.second}); }>,
    pushed<rhino_operation_kind_projected,
        Operand::placed,
        [](const Reader& reader, const auto& read) static noexcept { return along(reader.evaluation().screen, origin_of(placement_of(reader, read)), read.axis); }>,
    pushed<rhino_operation_kind_viewport_point, Operand::leaf, viewport_point>,
    pushed<rhino_operation_kind_state_weight, Operand::part, state_weight>
};
static_assert(indexed(steps, &Step::kind));

auto operand_of(rhino_operation_kind kind) noexcept -> Operand { return steps[std::to_underlying(kind)].operand; }

auto run(const Reader& reader, rhino_range program) noexcept [[clang::nonallocating]] -> double {
    const std::span<double> stack{reader.evaluation().stack};
    const std::size_t depth = std::ranges::fold_left(slice(reader.rows().operations, program), std::size_t{0}, [&reader, stack](std::size_t top, const rhino_operation& operation) noexcept {
        return steps[std::to_underlying(operation.kind)].run(reader, stack, top, operation);
    });
    return stack[depth - 1U];
}

// --- [MEASURING]

auto advance(const Rows& rows, const rhino_operation& operation, Stack stack) -> std::expected<Stack, values::Rhino_error> {
    return values::require(std::to_underlying(operation.kind) < steps.size(), values::Rhino_error::invalid).and_then([&] {
        const Operand operand = operand_of(operation.kind);
        const bool parted = operand == Operand::placed || operand == Operand::part;
        const bool paired = operation.kind != rhino_operation_kind_taken || operation.second < rows.parts.size();
        const bool named = parted ? operation.component < rows.parts.size() && paired : operand != Operand::component || operation.component < rows.components.size();
        const bool framed = operand == Operand::placed || operation.kind == rhino_operation_kind_screen;
        const bool valid =
            operation.kind == rhino_operation_kind_viewport_point ? operation.axis < 2U && operation.constant >= 0.0 && operation.constant <= 1.0 : !framed || operation.axis < coordinates;
        const bool offset = operation.kind != rhino_operation_kind_proximity || operation.second == 0U || operation.second == coordinates;
        const std::size_t inputs = operation.kind == rhino_operation_kind_proximity ? operation.second : operand == Operand::binary ? pair : 0U;
        return values::all(values::require(valid && offset, values::Rhino_error::invalid),
            values::require(named, values::Rhino_error::out_of_range),
            values::require(stack.current >= inputs, values::Rhino_error::invalid))
            .transform([=] {
                const std::size_t current = stack.current - inputs + 1U;
                return Stack{.current = current, .deepest = std::max(stack.deepest, current)};
            });
    });
}

}

// --- [PROGRAMS]

auto measure_programs(Rows& rows) -> std::expected<Programs, Refusal> {
    Programs programs{};
    std::flat_set<std::uint32_t> sighted;
    rows.programs.clear();
    rows.places.clear();
    rows.stack = 0U;
    rows.tracks_pointer = false;
    const Scalar_walk walk{rows, [&programs](const rhino_scalar& scalar) { programs.reads.try_emplace(std::bit_cast<std::uint64_t>(scalar.program)); }};
    walk(rows.scalars, rows.stops, rows.gradients, rows.styles, rows.readout_runs, rows.rails, rows.motions, rows.joins, rows.primitives, rows.parts);
    return values::each(programs.reads, [&](auto& entry) {
        auto& [key, reads] = entry;
        const auto program = std::bit_cast<rhino_range>(key);
        Stack stack{};
        bool relative = false;
        const auto step = [&](std::uint32_t at) {
            const auto& operation = rows.operations[at];
            return advance(rows, operation, stack).transform_error(refused_in(rhino_display_pool_operations, at)).transform([&](Stack above) {
                stack = above;
                const auto kind = operation.kind;
                const auto operand = operand_of(kind);
                const auto component = operation.component;
                const auto named = operand == Operand::placed ? &reads.parts : operand == Operand::component ? &reads.components : nullptr;
                std::ranges::for_each(values::borrowed(named), [component](auto& target) { target.insert(component); });
                relative = relative || operand == Operand::placed || kind == rhino_operation_kind_screen;
                reads.measures = reads.measures || kind == rhino_operation_kind_proximity || kind == rhino_operation_kind_point_at || kind == rhino_operation_kind_screen
                                 || kind == rhino_operation_kind_projected || kind == rhino_operation_kind_viewport_point;
                reads.sights = reads.sights || kind == rhino_operation_kind_seen || kind == rhino_operation_kind_taken;
                const auto measured = kind == rhino_operation_kind_point_at ? &programs.measured : kind == rhino_operation_kind_seen ? &sighted : nullptr;
                std::ranges::for_each(values::borrowed(measured), [component](auto& target) { target.insert(component); });
                std::ranges::for_each(
                    kind == rhino_operation_kind_taken ? std::optional{std::array{component, operation.second}} : std::nullopt, [&](const auto& endpoints) { rows.places.insert(endpoints); });
                reads.digest = std::ranges::fold_left(std::bit_cast<std::array<std::uint64_t, sizeof(operation) / sizeof(std::uint64_t)>>(operation), reads.digest, mixed);
                rows.tracks_pointer = rows.tracks_pointer || kind == rhino_operation_kind_proximity;
            });
        };
        const auto reason = refused_in(rhino_display_pool_operations, program.first);
        return values::require(holds(rows.operations.size(), program), values::Rhino_error::out_of_range)
            .transform_error(reason)
            .and_then([&] { return values::each(indices_of(program), step); })
            .and_then([&] { return values::require(stack.current == std::min(program.count, 1U), values::Rhino_error::invalid).transform_error(reason); })
            .transform([&] {
                rows.stack = std::max(rows.stack, stack.deepest);
                reads.varies = program.count != 0U;
                std::ranges::for_each(program.count > 1U && !relative ? std::optional{key} : std::nullopt, [&](std::uint64_t memo) { rows.programs.insert(memo); });
            });
    }).transform([&] {
        rows.sighted = std::move(sighted).extract();
        rows.anchors = std::flat_set<std::uint32_t>{std::from_range, rows.places | std::views::join}.extract();
        return std::move(programs);
    });
}

// --- [READING]

auto evaluate(const Reader& reader, const rhino_scalar& scalar) noexcept [[clang::nonallocating]] -> double {
    const auto& programs = reader.rows().programs;
    const auto found = scalar.program.count > 1U && reader.source() == Source::current ? programs.find(std::bit_cast<std::uint64_t>(scalar.program)) : programs.end();
    const auto remembered = [&] noexcept {
        Evaluation& evaluation = reader.evaluation();
        Memo& memo = evaluation.memos[static_cast<std::size_t>(found - programs.begin())];
        return (memo.revision == evaluation.revision ? memo : memo = Memo{.value = run(reader, scalar.program), .revision = evaluation.revision}).value;
    };
    return scalar.program.count == 0U ? scalar.constant : found == programs.end() ? run(reader, scalar.program) : remembered();
}

auto place_of(const Reader& reader, const rhino_place& place) -> ON_3dPoint { return ON_3dPoint{evaluate(reader, place.x), evaluate(reader, place.y), evaluate(reader, place.z)}; }

}
