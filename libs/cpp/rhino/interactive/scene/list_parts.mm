#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <flat_set>
#include <functional>
#include <limits>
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

// --- [MODELS] --------------------------------------------------------------------------

struct Stack {
    std::size_t current;
    std::size_t deepest;
};

struct Reads {
    std::flat_set<std::uint32_t> parts;
    std::flat_set<std::uint32_t> components;
};

struct Edge {
    std::uint32_t source;
    std::uint32_t reader;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PROGRAMS]

auto operand_in(const Rows& rows, const rasm_rhino_operation& operation) -> std::expected<Operand, Refusal> {
    return require(std::to_underlying(operation.kind) < magic_enum::enum_count<rasm_rhino_operation_kind>(), Refusal::invalid).and_then([&] {
        const Operand operand = operand_of(operation.kind);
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
        return stack.and_then([&rows, &operation](Stack held) { return operand_in(rows, operation).and_then(std::bind_front(advance, held)); });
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
    std::vector<std::uint32_t> parts;
    std::vector<std::uint32_t> components;
    const auto named = [](std::span<const rasm_rhino_operation> program, Operand operand) {
        return program
               | std::views::filter([operand](const rasm_rhino_operation& operation) { return operand_of(operation.kind) == operand; })
               | std::views::transform(&rasm_rhino_operation::component);
    };
    const Scalar_walk walk{std::cref(rows), [&](const rasm_rhino_scalar& scalar) {
                               const std::span<const rasm_rhino_operation> program = slice(rows.operations, scalar.program);
                               parts.append_range(named(program, Operand::placed));
                               components.append_range(named(program, Operand::component));
                           }};
    (walk(nodes), ...);
    return {.parts = std::flat_set<std::uint32_t>{std::move(parts)}, .components = std::flat_set<std::uint32_t>{std::move(components)}};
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
    auto edges = parts
                 | std::views::transform([placements](std::uint32_t reader) {
                       return placements[reader].parts | std::views::transform([reader](std::uint32_t source) { return Edge{.source = source, .reader = reader}; });
                   })
                 | std::views::join
                 | std::ranges::to<std::vector>();
    std::ranges::stable_sort(edges, {}, &Edge::source);
    auto waiting = placements | std::views::transform([](const Reads& placement) static { return placement.parts.size(); }) | std::ranges::to<std::vector>();
    const auto ready = std::views::filter([&waiting](std::uint32_t part) { return waiting[part] == 0U; });
    auto order = parts | ready | std::ranges::to<std::vector>();
    order.reserve(placements.size());
    const auto pending = std::views::iota(0UZ) | std::views::take_while([&order](std::size_t next) { return next < order.size(); });
    std::ranges::for_each(pending, [&](std::size_t next) {
        const auto readers = std::ranges::equal_range(edges, order[next], {}, &Edge::source) | std::views::transform(&Edge::reader);
        std::ranges::for_each(readers, [&waiting](std::uint32_t reader) { --waiting[reader]; });
        order.append_range(readers | ready);
    });
    return require(order.size() == placements.size(), Refusal::invalid).transform([&order] { return std::move(order); });
}

auto reads_of(std::size_t components, std::span<const Reads> placements, std::span<const Reads> drawings, std::span<const std::uint32_t> order) -> std::vector<std::vector<std::uint32_t>> {
    constexpr std::size_t width = std::numeric_limits<std::uint64_t>::digits;
    const std::size_t words = (components + width - 1U) / width;
    std::vector<std::uint64_t> moving(words * placements.size());
    const auto row_of = [&moving, words](std::uint32_t part) { return std::span{moving}.subspan(part * words, words); };
    const auto merge = [&row_of](std::span<std::uint64_t> held, const Reads& reads) {
        std::ranges::for_each(reads.components, [held](std::uint32_t component) { held[component / width] |= std::uint64_t{1} << (component % width); });
        std::ranges::for_each(reads.parts, [&row_of, held](std::uint32_t source) { std::ranges::transform(held, row_of(source), held.begin(), std::bit_or{}); });
    };
    std::ranges::for_each(order, [&](std::uint32_t part) { merge(row_of(part), placements[part]); });
    return indices_of(drawings) | std::views::transform([&](std::uint32_t part) {
        std::vector<std::uint64_t> read{std::from_range, row_of(part)};
        merge(read, drawings[part]);
        return std::views::indices(words)
               | std::views::filter([&read](std::size_t word) { return read[word] != 0U; })
               | std::views::transform([&read](std::size_t word) {
                     return std::views::indices(width)
                            | std::views::filter([bits = read[word]](std::size_t bit) { return (bits >> bit & 1U) != 0U; })
                            | std::views::transform([word](std::size_t bit) { return static_cast<std::uint32_t>((word * width) + bit); });
                 })
               | std::views::join
               | std::ranges::to<std::vector>();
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
        rows.owners.resize(rows.primitives.size());
        std::ranges::for_each(holding, [&rows, &range](std::uint32_t part) { std::ranges::fill(slice(rows.owners, range(part)), part); });
        return std::move(rows);
    });
}

// --- [REFRESHING]

auto primitives_where(const Rows& rows, rasm_rhino_range range, auto test) -> std::vector<std::uint32_t> {
    return indices_of(range) | std::views::filter([&rows, &test](std::uint32_t primitive) { return rows.primitives[primitive].shape.visit(test); }) | std::ranges::to<std::vector>();
}

auto is_fixed(const rasm_rhino_part& part) -> bool {
    const std::array placing{part.origin.x, part.origin.y, part.origin.z, part.repeat_offset.x, part.repeat_offset.y, part.repeat_offset.z, part.repeat_rotation};
    return part.motions.count == 0U && (part.frame_kind == rasm_rhino_frame_kind_model || part.frame_kind == rasm_rhino_frame_kind_screen)
           && std::ranges::all_of(placing, [](const rasm_rhino_scalar& scalar) static { return scalar.program.count == 0U; });
}

auto with_refreshes(Rows rows, std::span<const Reads> placements, std::span<const Reads> drawings, std::vector<std::uint32_t> order) -> Rows {
    const auto screen = [&rows](std::uint32_t part) { return rows.parts[part].frame_kind == rasm_rhino_frame_kind_screen; };
    const auto turns = [&rows](std::uint32_t part) { return rows.parts[part].frame_kind == rasm_rhino_frame_kind_facing || rows.parts[part].frame_kind == rasm_rhino_frame_kind_sized; };
    const auto fades = [&rows](std::uint32_t part) {
        return std::ranges::any_of(
            std::array{0U, rows.alternate}, [&rows, style = rows.parts[part].style](std::uint32_t theme) { return std::bit_cast<ON_Interval>(rows.styles[style + theme].fade).IsIncreasing(); });
    };
    std::vector<bool> carried(rows.parts.size());
    const auto reaches = [&](std::uint32_t part, const Reads& reads) {
        return std::ranges::any_of(reads.parts, [&](std::uint32_t source) { return carried[source] || (screen(part) && !screen(source)); });
    };
    std::ranges::for_each(order, [&](std::uint32_t part) { carried[part] = reaches(part, placements[part]); });
    const auto follows = [&](std::uint32_t part) { return carried[part] || turns(part); };
    const auto redraws = [&](std::uint32_t primitive) {
        const std::uint32_t part = rows.owners[primitive];
        return !drawings[part].parts.empty() && (follows(part) || reaches(part, drawings[part]));
    };
    const auto varies = [&rows](std::uint32_t primitive) {
        std::size_t programmed = 0U;
        const Scalar_walk walk{std::cref(rows), [&programmed](const rasm_rhino_scalar& scalar) { programmed += scalar.program.count; }};
        walk(rows.primitives[primitive]);
        return programmed != 0U;
    };
    const auto every = indices_of(rows.parts) | std::ranges::to<std::vector>();
    const auto built = primitives_where(rows,
        {.first = 0U, .count = static_cast<std::uint32_t>(rows.primitives.size())},
        Overloaded{
            [](const One_of<rasm_rhino_place, rasm_rhino_image, rasm_rhino_uuid, rasm_rhino_label> auto&) static { return false; },
            [](const auto&) static { return true; },
        });
    const auto varying = built | std::views::filter(varies) | std::ranges::to<std::vector>();
    rows.valued = {
        .frames = order | std::views::filter([&rows](std::uint32_t part) { return !is_fixed(rows.parts[part]); }) | std::ranges::to<std::vector>(),
        .presences = every,
        .primitives = varying,
    };
    rows.viewed = {
        .frames = order | std::views::filter(follows) | std::ranges::to<std::vector>(),
        .presences = every | std::views::filter([&](std::uint32_t part) { return follows(part) || fades(part); }) | std::ranges::to<std::vector>(),
        .primitives = varying | std::views::filter(redraws) | std::ranges::to<std::vector>(),
    };
    rows.defined = {.frames = std::move(order), .presences = every, .primitives = built};
    rows.rulers = primitives_where(rows,
        {.first = 0U, .count = static_cast<std::uint32_t>(rows.primitives.size())},
        Overloaded{
            [](const rasm_rhino_ruler&) static { return true; },
            [](const auto&) static { return false; },
        });
    rows.referencing = std::ranges::any_of(rows.primitives, [](const Primitive& primitive) static { return as<rasm_rhino_uuid>(primitive).has_value(); });
    return rows;
}

// --- [FACTS]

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
            .points = primitives_where(rows, part.primitives, Overloaded{[](const rasm_rhino_place&) static { return true; }, [](const auto&) static { return false; }}),
            .strokes = primitives_where(rows, part.primitives, Overloaded{[](const rasm_rhino_place&) static { return false; }, [](const auto&) static { return true; }}),
            .repeated = primitives_where(
                rows, part.primitives, Overloaded{[](const One_of<rasm_rhino_place, rasm_rhino_label, rasm_rhino_ruler> auto&) static { return false; }, [](const auto&) static { return true; }}),
            .projection = stated,
            .in_cell = in_cell,
            .locked = locked,
            .responsive = input.kind != rasm_rhino_input_kind_passive || part.step.count != 0U || part.tooltip.count != 0U || part.secondary.count != 0U,
        };
    });
}

auto order_parts(Rows rows) -> std::expected<Rows, Refusal> {
    const std::vector<Reads> placements = rows.parts | std::views::transform(std::bind_front(placement_reads, std::cref(rows))) | std::ranges::to<std::vector>();
    const std::vector<Reads> drawings = rows.parts | std::views::transform(std::bind_front(drawing_reads, std::cref(rows))) | std::ranges::to<std::vector>();
    return check_frames(rows, placements, drawings).and_then([&placements] { return order_of(placements); }).and_then([&](std::vector<std::uint32_t> order) {
        auto reads = reads_of(rows.components.size(), placements, drawings, order);
        std::vector<bool> celled(rows.parts.size());
        std::ranges::for_each(
            rows.cells | std::views::transform([](const rasm_rhino_cell& cell) static { return indices_of(cell.parts); }) | std::views::join, [&celled](std::uint32_t part) { celled[part] = true; });
        return decode_each(indices_of(rows.parts), [&](std::uint32_t index) { return facts_of(rows, index, std::move(reads[index]), celled[index]); }).transform([&](std::vector<Part_facts> facts) {
            rows.facts = std::move(facts);
            std::ranges::for_each(indices_of(rows.parts), [&rows](std::uint32_t part) { rows.facts[rows.parts[part].group].members.push_back(part); });
            return with_refreshes(std::move(rows), placements, drawings, std::move(order));
        });
    });
}

}

auto prepare_list_parts(Rows rows) -> std::expected<Rows, Refusal> { return own_primitives(std::move(rows)).and_then(measure_programs).and_then(check_panel_styles).and_then(order_parts); }

}
