#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <flat_set>
#include <functional>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/core/decoding.hpp"
#include "rhino/core/status.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/model.hpp"

namespace rasm::rhino::scene {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Operand : std::uint8_t {
    leaf,
    component,
    placed,
    state,
    binary,
};

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::uint32_t pair = 2U;

// --- [MODELS] --------------------------------------------------------------------------

struct Stack {
    std::size_t current;
    std::size_t deepest;
};

struct Reads {
    std::vector<std::uint32_t> parts;
    std::flat_set<std::uint32_t> components;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PROGRAMS]

constexpr std::array operands{
    Operand::leaf,
    Operand::component,
    Operand::component,
    Operand::component,
    Operand::placed,
    Operand::state,
    Operand::leaf,
    Operand::leaf,
    Operand::binary,
    Operand::binary,
    Operand::binary,
    Operand::binary,
    Operand::binary,
    Operand::binary,
    Operand::binary,
    Operand::binary,
    Operand::binary,
    Operand::binary,
    Operand::binary,
    Operand::binary,
    Operand::binary,
};
static_assert(operands.size() == magic_enum::enum_count<rasm_rhino_operation_kind>());

auto operand_of(const Rows& rows, const rasm_rhino_operation& operation) -> std::expected<Operand, Refusal> {
    return require(std::to_underlying(operation.kind) < operands.size(), Refusal::invalid).and_then([&] {
        const Operand operand = operands[std::to_underlying(operation.kind)];
        const bool parted = operand == Operand::placed || operand == Operand::state;
        const bool named = parted ? operation.component < rows.parts.size() : operand != Operand::component || operation.component < rows.components.size();
        return require(operand != Operand::placed || operation.axis < coordinates, Refusal::invalid).and_then([named] { return require(named, Refusal::out_of_range); }).transform([operand] {
            return operand;
        });
    });
}

auto advance(Stack stack, Operand operand) -> std::expected<Stack, Refusal> {
    return operand != Operand::binary ? std::expected<Stack, Refusal>{Stack{.current = stack.current + 1U, .deepest = std::max(stack.deepest, stack.current + 1U)}}
           : stack.current < pair     ? std::unexpected{Refusal::invalid}
                                      : std::expected<Stack, Refusal>{Stack{.current = stack.current - 1U, .deepest = stack.deepest}};
}

auto depth_of(const Rows& rows, rasm_rhino_range program) -> std::expected<std::size_t, Refusal> {
    const auto step = [&rows](std::expected<Stack, Refusal> stack, const rasm_rhino_operation& operation) {
        return stack.and_then([&rows, &operation](Stack held) { return operand_of(rows, operation).and_then(std::bind_front(advance, held)); });
    };
    return require(holds(rows.operations.size(), program), Refusal::out_of_range)
        .and_then([&] { return std::ranges::fold_left(slice(rows.operations, program), std::expected<Stack, Refusal>{Stack{}}, step); })
        .and_then([program](Stack stack) { return require(stack.current == std::min(program.count, 1U), Refusal::invalid).transform([stack] { return stack.deepest; }); });
}

auto measure_programs(Rows rows) -> std::expected<Rows, Refusal> {
    std::vector<rasm_rhino_range> programs;
    const Scalar_walk walk{std::cref(rows), [&programs](const rasm_rhino_scalar& scalar) { programs.push_back(scalar.program); }};
    walk(rows.scalars, rows.stops, rows.gradients, rows.styles, rows.readout_runs, rows.rails, rows.motions, rows.joins, rows.primitives, rows.parts, rows.cells);
    std::vector<rasm_rhino_range> measured(rows.operations.size());
    rows.programs.assign(rows.operations.size(), Program::unread);
    const auto known = [&](rasm_rhino_range program) { return holds(measured.size(), program) && (program.count == 0U || identical(measured[last_of(program)], program)); };
    const auto measure = [&](rasm_rhino_range program) {
        return depth_of(rows, program).transform([&, program](std::size_t depth) {
            const bool relative = std::ranges::contains(slice(rows.operations, program), rasm_rhino_operation_kind_placed, &rasm_rhino_operation::kind);
            measured[last_of(program)] = program;
            rows.programs[last_of(program)] = relative ? Program::relative : Program::shared;
            rows.stack = std::max(rows.stack, depth);
        });
    };
    return try_for_each(programs, [&](rasm_rhino_range program) { return known(program) ? std::expected<void, Refusal>{} : measure(program); }).transform([&rows] { return std::move(rows); });
}

// --- [PARTS]

auto reads_in(const Rows& rows, const auto&... nodes) -> Reads {
    Reads reads;
    std::vector<std::uint32_t> components;
    const auto named = [](std::span<const rasm_rhino_operation> program, Operand operand) {
        return program
               | std::views::filter([operand](const rasm_rhino_operation& operation) { return operands[std::to_underlying(operation.kind)] == operand; })
               | std::views::transform(&rasm_rhino_operation::component);
    };
    const Scalar_walk walk{std::cref(rows), [&](const rasm_rhino_scalar& scalar) {
                               const std::span<const rasm_rhino_operation> program = slice(rows.operations, scalar.program);
                               reads.parts.append_range(named(program, Operand::placed));
                               components.append_range(named(program, Operand::component));
                           }};
    (walk(nodes), ...);
    reads.components = std::flat_set<std::uint32_t>{std::move(components)};
    return reads;
}

auto components_of(std::span<const rasm_rhino_motion> motions) {
    return motions | std::views::transform([](const rasm_rhino_motion& motion) static { return indices_of(motion.components); }) | std::views::join;
}

auto components_of(std::span<const rasm_rhino_join> joins) { return joins | std::views::transform(&rasm_rhino_join::component); }

auto check_panel_styles(Rows rows) -> std::expected<Rows, Refusal> {
    const auto unplaced = [&rows](std::uint32_t style) { return reads_in(rows, rows.styles[style], rows.styles[style + rows.alternate]).parts.empty(); };
    return require(std::ranges::all_of(rows.panels, unplaced, &rasm_rhino_panel::style) && std::ranges::all_of(rows.cells, unplaced, &rasm_rhino_cell::style), Refusal::invalid).transform([&rows] {
        return std::move(rows);
    });
}

auto placement_reads(const Rows& rows, const rasm_rhino_part& part) -> Reads {
    const std::span<const rasm_rhino_motion> motions = slice(rows.motions, part.motions);
    Reads reads = reads_in(rows, part, motions, rows.styles[part.style], rows.styles[part.style + rows.alternate]);
    reads.components.insert_range(components_of(motions));
    return reads;
}

auto drawing_reads(const Rows& rows, const rasm_rhino_part& part) -> Reads {
    const std::span<const Primitive> primitives = slice(rows.primitives, part.primitives);
    const auto lettering = primitives | std::views::transform(as<rasm_rhino_ruler>) | std::views::join | std::views::transform([&rows](const rasm_rhino_ruler& ruler) {
        return std::array{rows.styles[ruler.label_style], rows.styles[ruler.label_style + rows.alternate]};
    }) | std::ranges::to<std::vector>();
    return reads_in(rows, primitives, lettering, rows.styles[part.readout_style], rows.styles[part.readout_style + rows.alternate], slice(rows.readout_runs, part.readout));
}

auto check_frames(const Rows& rows, std::span<const Reads> placements, std::span<const Reads> drawings) -> std::expected<void, Refusal> {
    const auto screen = [&rows](std::uint32_t part) { return rows.parts[part].frame_kind == rasm_rhino_frame_kind_screen; };
    return require(std::ranges::all_of(std::views::zip(rows.parts, placements, drawings),
                       [&screen](const auto& reader) {
                           const auto& [part, placement, drawing] = reader;
                           return part.frame_kind == rasm_rhino_frame_kind_screen || (std::ranges::none_of(placement.parts, screen) && std::ranges::none_of(drawing.parts, screen));
                       }),
        Refusal::invalid);
}

auto order_of(std::span<const Reads> placements) -> std::expected<std::vector<std::uint32_t>, Refusal> {
    const auto parts = indices_of(placements);
    std::vector<std::size_t> waiting = placements | std::views::transform([](const Reads& placement) { return placement.parts.size(); }) | std::ranges::to<std::vector>();
    std::vector<std::vector<std::uint32_t>> readers(placements.size());
    std::ranges::for_each(std::views::zip(parts, placements), [&](const auto& entry) {
        const auto [reader, placement] = entry;
        std::ranges::for_each(placement.parts, [&](std::uint32_t source) { readers[source].push_back(reader); });
    });
    std::vector<std::uint32_t> order = parts | std::views::filter([&waiting](std::uint32_t part) { return waiting[part] == 0U; }) | std::ranges::to<std::vector>();
    order.reserve(placements.size());
    const auto pending = std::views::iota(0UZ) | std::views::take_while([&](std::size_t next) { return next < order.size(); });
    std::ranges::for_each(pending, [&](std::size_t next) { std::ranges::copy_if(readers[order[next]], std::back_inserter(order), [&](std::uint32_t reader) { return --waiting[reader] == 0U; }); });
    return require(order.size() == placements.size(), Refusal::invalid).transform([&order] { return std::move(order); });
}

auto reads_of(std::span<const Reads> placements, std::span<const Reads> drawings, std::span<const std::uint32_t> order) -> std::vector<std::vector<std::uint32_t>> {
    std::vector<std::flat_set<std::uint32_t>> moving(placements.size());
    const auto moved = [&moving](std::span<const std::uint32_t> sources) {
        return sources | std::views::transform([&moving](std::uint32_t source) -> const std::flat_set<std::uint32_t>& { return moving[source]; }) | std::views::join;
    };
    std::ranges::for_each(order, [&](std::uint32_t part) {
        std::flat_set<std::uint32_t> components = placements[part].components;
        components.insert_range(moved(placements[part].parts));
        moving[part] = std::move(components);
    });
    return std::views::zip(moving, drawings) | std::views::transform([&moved](const auto& part) {
        const auto& [placing, drawing] = part;
        std::flat_set<std::uint32_t> components = placing;
        components.insert_range(drawing.components);
        components.insert_range(moved(drawing.parts));
        return std::move(components).extract();
    }) | std::ranges::to<std::vector>();
}

auto own_primitives(Rows rows) -> std::expected<Rows, Refusal> {
    const auto range = [&rows](std::uint32_t part) { return rows.parts[part].primitives; };
    std::vector<std::uint32_t> holding = indices_of(rows.parts) | std::views::filter([&range](std::uint32_t part) { return range(part).count != 0U; }) | std::ranges::to<std::vector>();
    std::ranges::sort(holding, {}, [&range](std::uint32_t part) { return range(part).first; });
    const std::optional<std::uint32_t> end = std::ranges::fold_left(holding, std::optional{0U}, [&range](std::optional<std::uint32_t> next, std::uint32_t part) {
        return next.and_then([held = range(part)](std::uint32_t at) { return held.first == at ? std::optional{at + held.count} : std::nullopt; });
    });
    return require(end.transform([&rows](std::uint32_t at) { return std::cmp_equal(at, rows.primitives.size()); }).value_or(false), Refusal::invalid).transform([&rows, &range, &holding] {
        rows.owners = holding | std::views::transform([&range](std::uint32_t part) { return std::views::repeat(part, range(part).count); }) | std::views::join | std::ranges::to<std::vector>();
        return std::move(rows);
    });
}

auto sort_primitives(Rows rows) -> Rows {
    const auto varies = [&rows](std::uint32_t primitive) {
        bool programmed = as<rasm_rhino_label>(rows.primitives[primitive]).has_value();
        const Scalar_walk walk{std::cref(rows), [&programmed](const rasm_rhino_scalar& scalar) { programmed = programmed || scalar.program.count != 0U; }};
        walk(rows.primitives[primitive]);
        return programmed;
    };
    const auto builds = [&rows](std::uint32_t primitive) {
        return rows.primitives[primitive].shape.visit(
            Overloaded{[](const One_of<rasm_rhino_place, rasm_rhino_image, rasm_rhino_uuid> auto&) static { return false; }, [](const auto&) static { return true; }});
    };
    rows.rulers =
        indices_of(rows.primitives) | std::views::filter([&rows](std::uint32_t primitive) { return as<rasm_rhino_ruler>(rows.primitives[primitive]).has_value(); }) | std::ranges::to<std::vector>();
    rows.built = indices_of(rows.primitives) | std::views::filter(builds) | std::ranges::to<std::vector>();
    rows.referencing = std::ranges::any_of(rows.primitives, [](const Primitive& primitive) static { return as<rasm_rhino_uuid>(primitive).has_value(); });
    rows.varying = rows.built | std::views::filter(varies) | std::ranges::to<std::vector>();
    rows.reporting = indices_of(rows.parts) | std::views::filter([&rows](std::uint32_t part) { return rows.parts[part].readout.count != 0U; }) | std::ranges::to<std::vector>();
    return rows;
}

auto is_fixed(const Rows& rows, const rasm_rhino_part& part) -> bool {
    const std::array placing{part.origin.x, part.origin.y, part.origin.z, part.repeat_offset.x, part.repeat_offset.y, part.repeat_offset.z, part.repeat_rotation};
    const auto relative = [&rows](const rasm_rhino_scalar& scalar) { return scalar.program.count != 0U && rows.programs[last_of(scalar.program)] == Program::relative; };
    return part.motions.count == 0U && (part.frame_kind == rasm_rhino_frame_kind_model || part.frame_kind == rasm_rhino_frame_kind_screen)
           && std::ranges::all_of(placing, [](const rasm_rhino_scalar& scalar) static { return scalar.program.count == 0U; }) && std::ranges::none_of(std::array{part.shown, part.repeat}, relative);
}

auto facts_of(const Rows& rows, std::uint32_t index, std::vector<std::uint32_t> reads, bool in_cell) -> std::expected<Part_facts, Refusal> {
    const rasm_rhino_part& part = rows.parts[index];
    const rasm_rhino_input& input = part.input;
    const rasm_rhino_range chosen = input.kind == rasm_rhino_input_kind_choose ? rasm_rhino_range{.first = input.component, .count = 1U} : rasm_rhino_range{};
    std::flat_set<std::uint32_t> writes{std::from_range, indices_of(chosen)};
    writes.insert_range(components_of(drag_slice(rows, index, rows.motions, &rasm_rhino_drag::motions)));
    writes.insert_range(components_of(slice(rows.joins, input.kind == rasm_rhino_input_kind_enclose ? input.joins : rasm_rhino_range{})));
    const bool locked = std::ranges::any_of(writes, [&rows](std::uint32_t component) { return is_locked(rows, component); });
    writes.insert_range(components_of(drag_slice(rows, index, rows.joins, &rasm_rhino_drag::joins)));
    writes.insert_range(drag_of(rows, index).transform([](const rasm_rhino_drag& drag) { return indices_of(drag.pressure); }).value_or(indices_of(rasm_rhino_range{})));
    const auto projection = part.projection.count == 0U
                                ? std::expected<std::optional<const ON_Viewport&>, Refusal>{}
                                : cast<ON_Viewport>(rows.geometries[part.projection.first]).transform([](const ON_Viewport& viewport) { return std::optional<const ON_Viewport&>{viewport}; });
    return projection.transform([&](std::optional<const ON_Viewport&> stated) {
        return Part_facts{
            .reads = std::move(reads),
            .writes = std::move(writes).extract(),
            .projection = stated,
            .in_cell = in_cell,
            .locked = locked,
            .responsive = input.kind != rasm_rhino_input_kind_passive || part.step.count != 0U || part.tooltip.count != 0U || part.secondary.count != 0U,
            .fixed = is_fixed(rows, part),
        };
    });
}

auto order_parts(Rows rows) -> std::expected<Rows, Refusal> {
    const std::vector<Reads> placements = rows.parts | std::views::transform(std::bind_front(placement_reads, std::cref(rows))) | std::ranges::to<std::vector>();
    const std::vector<Reads> drawings = rows.parts | std::views::transform(std::bind_front(drawing_reads, std::cref(rows))) | std::ranges::to<std::vector>();
    return check_frames(rows, placements, drawings)
        .and_then([&placements] { return order_of(placements); })
        .and_then([&rows, &placements, &drawings](std::vector<std::uint32_t> order) {
            std::vector<std::vector<std::uint32_t>> reads = reads_of(placements, drawings, order);
            const std::flat_set<std::uint32_t> celled{std::from_range, rows.cells | std::views::transform([](const rasm_rhino_cell& cell) { return indices_of(cell.parts); }) | std::views::join};
            rows.order = std::move(order);
            return decode_each(indices_of(rows.parts), [&](std::uint32_t index) { return facts_of(rows, index, std::move(reads[index]), celled.contains(index)); });
        })
        .transform([&rows](std::vector<Part_facts> facts) {
            rows.facts = std::move(facts);
            return std::move(rows);
        });
}

}

auto prepare_list_parts(Rows rows) -> std::expected<Rows, Refusal> {
    return own_primitives(std::move(rows)).and_then(measure_programs).and_then(check_panel_styles).and_then(order_parts).transform(sort_primitives);
}

}
