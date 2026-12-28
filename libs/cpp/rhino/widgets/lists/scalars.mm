#include "scalars.hpp"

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
#include <optional>
#include <ranges>
#include <span>
#include <type_traits>
#include <utility>

#include "data/outcomes/requirements.hpp"
#include "data/outcomes/traversal.hpp"
#include "display_lists.h"
#include "display_lists.hpp"
#include "evaluations.hpp"
#include "rhino/errors.hpp"
#include "rhino/identities.h"
#include "rows.hpp"

using data::outcomes::all;
using data::outcomes::each;
using data::outcomes::require;

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

enum class Operand : std::uint8_t { leaf, component, placed, part, binary };

struct Observation {
    bool measures{};
    bool sights{};
    bool per_reader{};
    bool pointer{};
    bool pins{};

    auto operator|(Observation other) const noexcept -> Observation {
        return {
            .measures = measures || other.measures, .sights = sights || other.sights, .per_reader = per_reader || other.per_reader, .pointer = pointer || other.pointer, .pins = pins || other.pins
        };
    }
};

struct Measurement {
    std::size_t current{};
    std::size_t deepest{};
    std::uint64_t digest{};
    Observation observation{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

struct Step {
    rhino_operation_kind kind;
    Operand operand;
    auto (*run)(const Reader& reader, std::span<double> stack, std::size_t top, const rhino_operation& operation) noexcept [[clang::nonallocating]] -> std::size_t;
    Observation observation{};
};

// --- [COORDINATES]

auto row_at(std::span<const double, coordinates + 1U> row, const std::array<double, coordinates>& point) noexcept [[clang::nonallocating]] -> double {
    const auto& [x, y, z] = point;
    return (row[0] * x) + (row[1] * y) + (row[2] * z) + row.back();
}

auto along(const ON_Xform& xform, const std::array<double, coordinates>& point, std::size_t axis) noexcept [[clang::nonallocating]] -> double {
    const std::span rows{xform.m_xform};
    return row_at(rows[axis], point) / row_at(rows[coordinates], point);
}

auto transformed(const ON_Xform& xform, const std::array<double, coordinates>& point) noexcept [[clang::nonallocating]] -> std::array<double, coordinates> {
    const auto& [across, up, depth, weights] = xform.m_xform;
    const double weight = row_at(weights, point);
    return {row_at(across, point) / weight, row_at(up, point) / weight, row_at(depth, point) / weight};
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
    const auto pointer = evaluation.complete ? std::nullopt : reader.pointer();
    const Placement& placement = placement_of(reader, operation);
    const std::size_t first = top - operation.second;
    const auto distance = [&] noexcept {
        const auto at = operation.second == 0U ? origin_of(placement) : transformed(placement.frame.sized, {stack[first], stack[first + 1U], stack[first + 2U]});
        return std::hypot(along(evaluation.screen, at, 0U) - pointer->x / evaluation.dpi, along(evaluation.screen, at, 1U) - pointer->y / evaluation.dpi);
    };
    stack[first] = pointer ? distance() : std::numeric_limits<double>::max();
    return first + 1U;
}

auto in_group_of(const Rows& rows, std::uint32_t part, std::optional<std::uint32_t> target) noexcept [[clang::nonallocating]] -> bool {
    const std::uint32_t group = rows.parts[part].group;
    return target == group || in_group(rows, group, target);
}

auto hovered_in(const Reader& reader, std::uint32_t part) noexcept [[clang::nonallocating]] -> bool {
    const Evaluation& evaluation = reader.evaluation();
    return !evaluation.complete && evaluation.placements[part].state != rhino_style_state_disabled && in_group_of(reader.rows(), part, reader.list().interaction.hovered);
}

auto focused_in(const Reader& reader, std::uint32_t part) noexcept [[clang::nonallocating]] -> bool {
    const Evaluation& evaluation = reader.evaluation();
    const Interaction& interaction = reader.list().interaction;
    return !evaluation.complete && evaluation.placements[part].state != rhino_style_state_disabled && (interaction.focus_viewport == 0U || interaction.focus_viewport == evaluation.viewport)
           && in_group_of(reader.rows(), part, interaction.focused);
}

auto in_state(const Reader& reader, const rhino_operation& operation) noexcept [[clang::nonallocating]] -> double {
    const std::uint32_t asked = operation.second - 1U;
    const bool hover = asked == rhino_style_state_hover;
    const bool focus = asked == rhino_style_state_focused;
    const bool stands = !hover && !focus && asked == std::to_underlying(placement_of(reader, operation).state);
    return static_cast<double>(stands || (hover && hovered_in(reader, operation.component)) || (focus && focused_in(reader, operation.component)));
}

auto state_weight(const Reader& reader, const rhino_operation& operation) noexcept [[clang::nonallocating]] -> double {
    const Placement& part = placement_of(reader, operation);
    const auto has = [mask = operation.second](rhino_style_state state) noexcept { return (mask & (1U << std::to_underlying(state))) != 0U; };
    const auto weight = [&has](rhino_style_state state) noexcept { return has(state) ? 1.0 : 0.0; };
    const bool focused = has(rhino_style_state_focused) && focused_in(reader, operation.component);
    const bool hovered = has(rhino_style_state_hover) && part.state == rhino_style_state_selected && hovered_in(reader, operation.component);
    return focused || hovered ? 1.0 : std::lerp(weight(part.previous_state), weight(part.state), part.entry);
}

auto share_axis(const Reader& reader, const rhino_operation& operation, double depth) noexcept [[clang::nonallocating]] -> double {
    return along(reader.inverse(), transformed(reader.evaluation().unproject, {operation.constant, operation.ordinate, depth}), operation.axis);
}

auto screen_axis(const Reader& reader, const rhino_operation& operation) noexcept [[clang::nonallocating]] -> double {
    return share_axis(reader, operation, along(reader.evaluation().screen, origin_of(reader.placement()), 2U));
}

auto viewport_place(const Reader& reader, const rhino_operation& operation) noexcept [[clang::nonallocating]] -> double { return share_axis(reader, operation, reader.evaluation().pinned_depth); }

auto viewport_point(const Reader& reader, const rhino_operation& operation) noexcept [[clang::nonallocating]] -> double {
    const ON_4iRect& port = reader.evaluation().view.port;
    const auto [first, last] = operation.axis == 0U ? std::minmax(port.left, port.right) : std::minmax(port.top, port.bottom);
    return std::lerp(static_cast<double>(first), static_cast<double>(last), operation.constant) / reader.evaluation().dpi;
}

template <rhino_operation_kind Kind, Operand Named, auto Read, Observation Observed = {}>
constexpr Step pushed{.kind = Kind, .operand = Named, .run = &push<Read>, .observation = Observed};

template <rhino_operation_kind Kind, auto Combine>
constexpr Step folded{.kind = Kind, .operand = Operand::binary, .run = &fold<Combine>};

constexpr std::array steps{
    pushed<rhino_operation_kind_constant, Operand::leaf, [](const Reader&, const rhino_operation& operation) static noexcept { return operation.constant; }>,
    pushed<rhino_operation_kind_component, Operand::component, [](const Reader& reader, const rhino_operation& operation) static noexcept { return reader.value(operation.component); }>,
    pushed<rhino_operation_kind_initial, Operand::component, [](const Reader& reader, const rhino_operation& operation) static noexcept { return reader.list().values[operation.component].initial; }>,
    pushed<rhino_operation_kind_requested, Operand::component, [](const Reader& reader, const rhino_operation& read) static noexcept { return reader.list().values[read.component].requested; }>,
    pushed<rhino_operation_kind_placed,
        Operand::placed,
        [](const Reader& reader, const auto& read) static noexcept { return along(reader.inverse(), origin_of(placement_of(reader, read)), read.axis); },
        Observation{.per_reader = true}>,
    pushed<rhino_operation_kind_point_at,
        Operand::placed,
        [](const Reader& reader, const rhino_operation& operation) static noexcept { return placement_of(reader, operation).frame.point; },
        Observation{.measures = true}>,
    pushed<rhino_operation_kind_state, Operand::part, in_state>,
    pushed<rhino_operation_kind_seen,
        Operand::part,
        [](const Reader& reader, const rhino_operation& operation) static noexcept { return placement_of(reader, operation).seen; },
        Observation{.sights = true}>,
    pushed<rhino_operation_kind_modifier,
        Operand::leaf,
        [](const Reader& reader, const rhino_operation& operation) static noexcept {
            return !reader.evaluation().complete && operation.component != 0U && (reader.list().interaction.modifiers & operation.component) == operation.component;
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
    pushed<rhino_operation_kind_screen, Operand::leaf, screen_axis, Observation{.measures = true, .per_reader = true}>,
    Step{.kind = rhino_operation_kind_proximity, .operand = Operand::placed, .run = &proximity, .observation = {.measures = true, .pointer = true}},
    pushed<rhino_operation_kind_taken,
        Operand::part,
        [](const Reader& reader, const rhino_operation& read) static noexcept { return reader.evaluation().taken.contains({read.component, read.second}); },
        Observation{.sights = true}>,
    pushed<rhino_operation_kind_projected,
        Operand::placed,
        [](const Reader& reader, const auto& read) static noexcept { return along(reader.evaluation().screen, origin_of(placement_of(reader, read)), read.axis); },
        Observation{.measures = true}>,
    pushed<rhino_operation_kind_viewport_point, Operand::leaf, viewport_point, Observation{.measures = true}>,
    pushed<rhino_operation_kind_state_weight, Operand::part, state_weight>,
    pushed<rhino_operation_kind_viewport_place, Operand::leaf, viewport_place, Observation{.measures = true, .per_reader = true, .pins = true}>
};

static_assert(indexed(steps, &Step::kind));

auto step_of(const rhino_operation& operation) noexcept [[clang::nonallocating]] -> const Step& { return steps[std::to_underlying(operation.kind)]; }

auto addresses_part(Operand operand) noexcept -> bool { return operand == Operand::placed || operand == Operand::part; }

// --- [PROGRAMS]

auto words_of(const Rows& rows, const rhino_operation& operation) {
    const Step& step = step_of(operation);
    const auto reference = [](const auto& pool, std::uint32_t index) static {
        const std::uint64_t id = pool[index].id;
        return std::array{id, id == 0U ? std::uint64_t{index} : std::uint64_t{}};
    };
    const auto [first_id, first_index] = step.operand == Operand::component ? reference(rows.components, operation.component)
                                         : addresses_part(step.operand)     ? reference(rows.parts, operation.component)
                                                                            : std::array<std::uint64_t, 2>{0U, operation.component};
    const auto [second_id, second_index] = operation.kind == rhino_operation_kind_taken ? reference(rows.parts, operation.second) : std::array<std::uint64_t, 2>{0U, operation.second};
    return std::array{
        std::bit_cast<std::uint64_t>(operation.constant),
        std::bit_cast<std::uint64_t>(operation.ordinate),
        std::uint64_t{operation.axis},
        std::uint64_t{std::to_underlying(operation.kind)},
        first_id,
        first_index,
        second_id,
        second_index
    };
}

auto advance(const Rows& rows, const rhino_operation& operation, const Measurement& held) -> std::expected<Measurement, values::Rhino_error> {
    return require(std::to_underlying(operation.kind) < steps.size(), values::Rhino_error::invalid).and_then([&] {
        const Step& step = step_of(operation);
        const Operand operand = step.operand;
        const bool parted = addresses_part(operand);
        const bool paired = operation.kind != rhino_operation_kind_taken || operation.second < rows.parts.size();
        const bool named = parted ? operation.component < rows.parts.size() && paired : operand != Operand::component || operation.component < rows.components.size();
        const bool pinned = operation.kind == rhino_operation_kind_viewport_place;
        const bool framed = operand == Operand::placed || operation.kind == rhino_operation_kind_screen || pinned;
        const auto shares = [](double value) static { return value >= 0.0 && value <= 1.0; };
        const auto states = static_cast<std::uint32_t>(std::extent_v<decltype(rhino_style::states)>);
        const bool valid = operation.kind == rhino_operation_kind_viewport_point ? operation.axis < 2U && shares(operation.constant)
                                                                                 : (!framed || operation.axis < coordinates) && (!pinned || (shares(operation.constant) && shares(operation.ordinate)));
        const bool offset = operation.kind != rhino_operation_kind_proximity || operation.second == 0U || operation.second == coordinates;
        const bool stated = (operation.kind != rhino_operation_kind_state || (operation.second >= 1U && operation.second <= states))
                            && (operation.kind != rhino_operation_kind_state_weight || (operation.second >> states) == 0U);
        const std::size_t inputs = operation.kind == rhino_operation_kind_proximity ? operation.second : operand == Operand::binary ? pair : 0U;
        return all(require(valid && offset && stated, values::Rhino_error::invalid), require(named, values::Rhino_error::out_of_range), require(held.current >= inputs, values::Rhino_error::invalid))
            .transform([&] {
                const std::size_t current = held.current - inputs + 1U;
                return Measurement{
                    .current = current,
                    .deepest = std::max(held.deepest, current),
                    .digest = std::ranges::fold_left(words_of(rows, operation), held.digest, mixed),
                    .observation = held.observation | step.observation
                };
            });
    });
}

}

auto same_program(const Rows& before, rhino_range left, const Rows& after, rhino_range right) -> bool {
    const auto words = [](const Rows& rows, rhino_range range) static {
        return slice(rows.operations, range) | std::views::transform([&rows](const rhino_operation& operation) { return words_of(rows, operation); });
    };
    return std::ranges::equal(words(before, left), words(after, right));
}

auto measure_programs(Rows& rows) -> std::expected<Programs, Refusal> {
    Programs programs{};
    rows.programs.clear();
    rows.stack = 0U;
    rows.tracks_pointer = false;
    const Scalar_walk walk{rows, [&programs](const rhino_scalar& scalar) { programs.reads.try_emplace(std::bit_cast<std::uint64_t>(scalar.program)); }};
    walk(rows.scalars, rows.stops, rows.gradients, rows.styles, rows.readout_runs, rows.tracks, rows.motions, rows.joins, rows.primitives, rows.parts);
    return each(programs.reads, [&](auto& entry) {
        auto& [key, reads] = entry;
        const auto program = std::bit_cast<rhino_range>(key);
        const auto reason = refused_in(rhino_display_pool_operations, program.first);
        const auto step = [&rows](const Measurement& held, const rhino_operation& operation) { return advance(rows, operation, held); };
        const auto accept = [&](const Measurement& measurement) {
            const auto components = [operations = slice(rows.operations, program)](Operand operand) {
                return operations
                       | std::views::filter([operand](const rhino_operation& operation) { return step_of(operation).operand == operand; })
                       | std::views::transform(&rhino_operation::component)
                       | std::ranges::to<std::flat_set<std::uint32_t>>();
            };
            reads = Program_reads{
                .parts = components(Operand::placed),
                .components = components(Operand::component),
                .digest = measurement.digest,
                .sights = measurement.observation.sights,
                .measures = measurement.observation.measures,
                .pins = measurement.observation.pins,
                .varies = program.count != 0U
            };
            rows.stack = std::max(rows.stack, measurement.deepest);
            rows.tracks_pointer = rows.tracks_pointer || measurement.observation.pointer;
        };
        return require(holds(rows.operations.size(), program), values::Rhino_error::out_of_range)
            .transform_error(reason)
            .and_then([&] { return data::outcomes::fold(slice(rows.operations, program), Measurement{}, step, reason); })
            .and_then([&](const Measurement& measurement) {
                return require(measurement.current == std::min(program.count, 1U), values::Rhino_error::invalid).transform_error(reason).transform([&] { accept(measurement); });
            });
    }).transform([&] {
        const auto operations_of = [&rows](std::uint64_t key) { return slice(rows.operations, std::bit_cast<rhino_range>(key)); };
        const auto shared = [&operations_of](std::uint64_t key) {
            const auto operations = operations_of(key);
            return operations.size() > 1U && std::ranges::none_of(operations, [](const rhino_operation& operation) static { return step_of(operation).observation.per_reader; });
        };
        const auto reading = [&](rhino_operation_kind kind) {
            return programs.reads | std::views::keys | std::views::transform(operations_of) | std::views::join | std::views::filter([kind](const rhino_operation& operation) {
                return operation.kind == kind;
            });
        };
        const auto parts = [&reading](rhino_operation_kind kind) { return reading(kind) | std::views::transform(&rhino_operation::component) | std::ranges::to<std::flat_set<std::uint32_t>>(); };
        std::ranges::for_each(programs.reads | std::views::keys | std::views::filter(shared), [&rows](std::uint64_t key) { rows.programs.insert(key); });
        programs.measured = parts(rhino_operation_kind_point_at);
        rows.sighted = parts(rhino_operation_kind_seen).extract();
        rows.places = reading(rhino_operation_kind_taken)
                      | std::views::transform([](const rhino_operation& operation) static { return std::array{operation.component, operation.second}; })
                      | std::ranges::to<std::flat_set<std::array<std::uint32_t, 2>>>();
        rows.anchors = std::flat_set<std::uint32_t>{std::from_range, rows.places | std::views::join}.extract();
        return std::move(programs);
    });
}

// --- [EVALUATION]

namespace {

auto run(const Reader& reader, rhino_range program) noexcept [[clang::nonallocating]] -> double {
    const std::span<double> stack{reader.evaluation().stack};
    const std::size_t depth = std::ranges::fold_left(slice(reader.rows().operations, program), std::size_t{0}, [&reader, stack](std::size_t top, const rhino_operation& operation) noexcept {
        return step_of(operation).run(reader, stack, top, operation);
    });
    return stack[depth - 1U];
}

}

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
