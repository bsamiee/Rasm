#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <magic_enum/magic_enum_flags.hpp>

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
#include "rhino/core/handles.hpp"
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

constexpr auto operand_of(rasm_rhino_operation_kind kind) noexcept -> std::optional<Operand> {
    switch (kind) {
    case rasm_rhino_operation_kind_constant:
    case rasm_rhino_operation_kind_modifier:
    case rasm_rhino_operation_kind_point_size:
        return Operand::leaf;
    case rasm_rhino_operation_kind_component:
    case rasm_rhino_operation_kind_initial:
    case rasm_rhino_operation_kind_requested:
        return Operand::component;
    case rasm_rhino_operation_kind_placed:
        return Operand::placed;
    case rasm_rhino_operation_kind_state:
        return Operand::state;
    case rasm_rhino_operation_kind_add:
    case rasm_rhino_operation_kind_subtract:
    case rasm_rhino_operation_kind_multiply:
    case rasm_rhino_operation_kind_divide:
    case rasm_rhino_operation_kind_power:
    case rasm_rhino_operation_kind_logarithm:
    case rasm_rhino_operation_kind_minimum:
    case rasm_rhino_operation_kind_maximum:
    case rasm_rhino_operation_kind_less:
    case rasm_rhino_operation_kind_equal:
    case rasm_rhino_operation_kind_cosine:
    case rasm_rhino_operation_kind_sine:
    case rasm_rhino_operation_kind_arctangent:
        return Operand::binary;
    }
    return std::nullopt;
}

auto operand_of(const Rows& rows, const rasm_rhino_operation& operation) -> std::expected<Operand, Refusal> {
    const auto within = [](std::size_t size, std::uint32_t index) { return require(index < size, Refusal::out_of_range); };
    const auto names = [&operation, &within](std::size_t pool, Operand named) { return within(pool, operation.component).transform([named] { return named; }); };
    const auto checked = [&rows, &operation, &names](Operand classified) -> std::expected<Operand, Refusal> {
        switch (classified) {
        case Operand::leaf:
        case Operand::binary:
            return classified;
        case Operand::component:
            return names(rows.components.size(), classified);
        case Operand::placed:
            return require(operation.axis < coordinates, Refusal::invalid).and_then([&rows, &names, classified] { return names(rows.parts.size(), classified); });
        case Operand::state:
            return names(rows.parts.size(), classified);
        }
        unreachable_enumerator();
    };
    const std::optional<Operand> operand = operand_of(operation.kind);
    return operand ? checked(*operand) : std::unexpected{Refusal::invalid};
}

auto advance(Stack stack, Operand operand) -> std::expected<Stack, Refusal> {
    return operand != Operand::binary ? std::expected<Stack, Refusal>{Stack{.current = stack.current + 1U, .deepest = std::max(stack.deepest, stack.current + 1U)}}
           : stack.current < pair     ? std::unexpected{Refusal::invalid}
                                      : std::expected<Stack, Refusal>{Stack{.current = stack.current - 1U, .deepest = stack.deepest}};
}

auto depth_of(const Rows& rows, const rasm_rhino_scalar& scalar) -> std::expected<std::size_t, Refusal> {
    const auto step = [&rows](std::expected<Stack, Refusal> stack, const rasm_rhino_operation& operation) {
        return stack.and_then([&rows, &operation](Stack held) { return operand_of(rows, operation).and_then(std::bind_front(advance, held)); });
    };
    return require(holds(rows.operations.size(), scalar.program), Refusal::out_of_range)
        .and_then([&rows, &scalar, &step] { return std::ranges::fold_left(slice(rows.operations, scalar.program), std::expected<Stack, Refusal>{Stack{}}, step); })
        .and_then([&scalar](Stack stack) { return require(stack.current == std::min<std::size_t>(scalar.program.count, 1U), Refusal::invalid).transform([stack] { return stack.deepest; }); });
}

auto scalars_of(const rasm_rhino_place& place) { return std::array{place.x, place.y, place.z}; }

auto scalars_of(const rasm_rhino_stop& stop) { return std::array{stop.position}; }

auto scalars_of(const rasm_rhino_gradient& gradient) { return std::array{gradient.from.x, gradient.from.y, gradient.from.z, gradient.to.x, gradient.to.y, gradient.to.z, gradient.repeat}; }

auto scalars_of(const rasm_rhino_state_style& surface) {
    return std::array{
        surface.fill.at,
        surface.stroke.at,
        surface.ink.at,
        surface.halo.at,
        surface.width,
        surface.opacity,
        surface.extent,
        surface.inner,
        surface.corner,
        surface.font_size,
    };
}

auto scalars_of(const rasm_rhino_style& style) -> std::vector<rasm_rhino_scalar> {
    std::vector<rasm_rhino_scalar> held =
        style.states | std::views::transform([](const rasm_rhino_state_style& surface) { return scalars_of(surface); }) | std::views::join | std::ranges::to<std::vector>();
    held.push_back(style.preview.at);
    return held;
}

auto scalars_of(const rasm_rhino_readout_run& run) { return std::array{run.value}; }

auto scalars_of(const rasm_rhino_rail& rail) { return std::array{rail.from, rail.to}; }

auto scalars_of(const rasm_rhino_join& join) { return std::array{join.when}; }

auto scalars_of(const rasm_rhino_motion& motion) { return scalars_of(motion.origin); }

auto scalars_of(const Primitive& primitive) -> std::vector<rasm_rhino_scalar> {
    return primitive.shape.visit(Overloaded{
        [](const rasm_rhino_geometry_primitive&) -> std::vector<rasm_rhino_scalar> { return {}; },
        [](const rasm_rhino_path&) -> std::vector<rasm_rhino_scalar> { return {}; },
        [](const rasm_rhino_shape&) -> std::vector<rasm_rhino_scalar> { return {}; },
        [](const rasm_rhino_uuid&) -> std::vector<rasm_rhino_scalar> { return {}; },
        [](const rasm_rhino_place& point) -> std::vector<rasm_rhino_scalar> { return {std::from_range, scalars_of(point)}; },
        [](const rasm_rhino_sector& sector) -> std::vector<rasm_rhino_scalar> { return {sector.origin.x, sector.origin.y, sector.origin.z, sector.inner, sector.outer, sector.from, sector.to}; },
        [](const rasm_rhino_ruler& ruler) -> std::vector<rasm_rhino_scalar> { return {ruler.drawn_from, ruler.drawn_to}; },
        [](const rasm_rhino_label& label) -> std::vector<rasm_rhino_scalar> { return {std::from_range, scalars_of(label.at)}; },
        [](const rasm_rhino_image& image) -> std::vector<rasm_rhino_scalar> { return {image.at.x, image.at.y, image.at.z, image.width, image.height}; },
    });
}

auto scalars_of(const rasm_rhino_part& part) {
    return std::array{part.origin.x, part.origin.y, part.origin.z, part.repeat_offset.x, part.repeat_offset.y, part.repeat_offset.z, part.shown, part.repeat, part.repeat_rotation};
}

auto scalars_of(const rasm_rhino_cell& cell) { return std::array{cell.shown, cell.extent}; }

template <typename... Pools>
auto every_scalar(const std::vector<rasm_rhino_scalar>& scalars, const Pools&... pools) -> std::vector<rasm_rhino_scalar> {
    std::vector<rasm_rhino_scalar> every{std::from_range, scalars};
    (every.append_range(pools | std::views::transform([](const auto& row) { return scalars_of(row); }) | std::views::join), ...);
    return every;
}

auto programs_of(const Rows& rows, std::span<const rasm_rhino_scalar> scalars) -> std::flat_map<std::uint64_t, Program_slot> {
    std::vector<rasm_rhino_range> ranges =
        scalars | std::views::transform(&rasm_rhino_scalar::program) | std::views::filter([](rasm_rhino_range range) { return range.count != 0U; }) | std::ranges::to<std::vector>();
    std::ranges::sort(ranges, {}, program_key);
    const auto [first, last] = std::ranges::unique(ranges, {}, program_key);
    ranges.erase(first, last);
    std::vector<std::uint64_t> keys = ranges | std::views::transform(program_key) | std::ranges::to<std::vector>();
    std::vector<Program_slot> slots = std::views::zip(std::views::iota(0U), ranges)
                                      | std::views::transform([&rows](const auto entry) {
                                            const auto [slot, range] = entry;
                                            return Program_slot{
                                                .slot = slot,
                                                .relative = std::ranges::contains(slice(rows.operations, range), rasm_rhino_operation_kind_placed, &rasm_rhino_operation::kind),
                                            };
                                        })
                                      | std::ranges::to<std::vector>();
    return {std::sorted_unique, std::move(keys), std::move(slots)};
}

auto measure_programs(Rows rows) -> std::expected<Rows, Refusal> {
    const std::vector<rasm_rhino_scalar> every =
        every_scalar(rows.scalars, rows.stops, rows.gradients, rows.styles, rows.readout_runs, rows.rails, rows.motions, rows.joins, rows.primitives, rows.parts, rows.cells);
    return std::ranges::fold_left(every,
                                  std::expected<std::size_t, Refusal>{0U},
                                  [&rows](std::expected<std::size_t, Refusal> deepest, const rasm_rhino_scalar& scalar) {
                                      return deepest.and_then(
                                          [&rows, &scalar](std::size_t held) { return depth_of(rows, scalar).transform([held](std::size_t depth) { return std::max(held, depth); }); });
                                  })
        .transform([&rows, &every](std::size_t deepest) {
            rows.stack = deepest;
            rows.programs = programs_of(rows, every);
            return std::move(rows);
        });
}

// --- [PARTS]

auto reach(const Rows& rows, const rasm_rhino_stop& stop) -> std::vector<rasm_rhino_scalar> {
    std::vector<rasm_rhino_scalar> held{stop.position};
    held.append_range(slice(rows.scalars, stop.color_components));
    return held;
}

auto reach(const Rows& rows, const rasm_rhino_paint& paint) -> std::vector<rasm_rhino_scalar> {
    std::vector<rasm_rhino_scalar> held{paint.at};
    held.append_range(slice(rows.scalars, paint.color_components));
    held.append_range(slice(rows.stops, paint.stops) | std::views::transform([&rows](const rasm_rhino_stop& stop) { return reach(rows, stop); }) | std::views::join);
    return held;
}

auto reach(const Rows& rows, const rasm_rhino_state_style& surface) -> std::vector<rasm_rhino_scalar> {
    std::vector<rasm_rhino_scalar> held{std::from_range, scalars_of(surface)};
    held.append_range(
        std::array{surface.fill, surface.stroke, surface.ink, surface.halo} | std::views::transform([&rows](const rasm_rhino_paint& paint) { return reach(rows, paint); }) | std::views::join);
    return held;
}

auto reach(const Rows& rows, const rasm_rhino_style& style) -> std::vector<rasm_rhino_scalar> {
    std::vector<rasm_rhino_scalar> held = reach(rows, style.preview);
    held.append_range(style.states | std::views::transform([&rows](const rasm_rhino_state_style& surface) { return reach(rows, surface); }) | std::views::join);
    return held;
}

auto reach(const Rows& rows, const rasm_rhino_gradient& gradient) -> std::vector<rasm_rhino_scalar> {
    std::vector<rasm_rhino_scalar> held{std::from_range, scalars_of(gradient)};
    held.append_range(slice(rows.stops, gradient.stops) | std::views::transform([&rows](const rasm_rhino_stop& stop) { return reach(rows, stop); }) | std::views::join);
    return held;
}

auto reach(const Rows& rows, const rasm_rhino_rail& rail) -> std::vector<rasm_rhino_scalar> {
    std::vector<rasm_rhino_scalar> held{std::from_range, scalars_of(rail)};
    held.append_range(slice(rows.scalars, rail.places));
    return held;
}

auto reach(const Rows& rows, const rasm_rhino_motion& motion) -> std::vector<rasm_rhino_scalar> {
    std::vector<rasm_rhino_scalar> held{std::from_range, scalars_of(motion)};
    held.append_range(slice(rows.scalars, motion.spans));
    held.append_range(motion.kind == rasm_rhino_motion_kind_along ? reach(rows, rows.rails[motion.rail]) : std::vector<rasm_rhino_scalar>{});
    return held;
}

auto style_scalars(const Rows& rows, std::uint32_t style) -> std::vector<rasm_rhino_scalar> {
    std::vector<rasm_rhino_scalar> held = reach(rows, rows.styles[style]);
    held.append_range(rows.alternate == 0U ? std::vector<rasm_rhino_scalar>{} : reach(rows, rows.styles[style + rows.alternate]));
    return held;
}

auto reach(const Rows& rows, const Primitive& primitive) -> std::vector<rasm_rhino_scalar> {
    std::vector<rasm_rhino_scalar> held = scalars_of(primitive);
    held.append_range(slice(rows.gradients, primitive.fill) | std::views::transform([&rows](const rasm_rhino_gradient& gradient) { return reach(rows, gradient); }) | std::views::join);
    primitive.shape.visit(Overloaded{
        [&rows, &held](const rasm_rhino_path& path) {
            held.append_range(std::array{path.places, path.samples, path.spans} | std::views::transform([&rows](rasm_rhino_range range) { return slice(rows.scalars, range); }) | std::views::join);
        },
        [&rows, &held](const rasm_rhino_ruler& ruler) {
            held.append_range(reach(rows, rows.rails[ruler.rail]));
            held.append_range(slice(rows.graduations, ruler.graduations)
                              | std::views::transform([&rows](const rasm_rhino_graduation& graduation) { return slice(rows.scalars, graduation.marks); })
                              | std::views::join);
            held.append_range(style_scalars(rows, ruler.label_style));
        },
        [&rows, &held](const rasm_rhino_label& label) {
            held.append_range(slice(rows.scalars, label.along));
            held.append_range(slice(rows.readout_runs, label.readout) | std::views::transform(&rasm_rhino_readout_run::value));
        },
        [](const auto&) {},
    });
    return held;
}

auto reads_in(const Rows& rows, std::span<const rasm_rhino_scalar> scalars) -> Reads {
    const auto operands = [&rows, scalars](Operand operand) {
        return scalars
               | std::views::transform([&rows](const rasm_rhino_scalar& scalar) { return slice(rows.operations, scalar.program); })
               | std::views::join
               | std::views::filter([operand](const rasm_rhino_operation& operation) { return operand_of(operation.kind) == operand; })
               | std::views::transform(&rasm_rhino_operation::component);
    };
    return Reads{.parts = operands(Operand::placed) | std::ranges::to<std::vector>(), .components = std::flat_set<std::uint32_t>{std::from_range, operands(Operand::component)}};
}

auto check_panel_styles(Rows rows) -> std::expected<Rows, Refusal> {
    const auto unplaced = [&rows](std::uint32_t style) { return reads_in(rows, style_scalars(rows, style)).parts.empty(); };
    return require(std::ranges::all_of(rows.panels, unplaced, &rasm_rhino_panel::style) && std::ranges::all_of(rows.cells, unplaced, &rasm_rhino_cell::style), Refusal::invalid).transform([&rows] {
        return std::move(rows);
    });
}

auto placement_reads(const Rows& rows, const rasm_rhino_part& part) -> Reads {
    const std::span<const rasm_rhino_motion> motions = slice(rows.motions, part.motions);
    std::vector<rasm_rhino_scalar> scalars{std::from_range, scalars_of(part)};
    scalars.append_range(motions | std::views::transform([&rows](const rasm_rhino_motion& motion) { return reach(rows, motion); }) | std::views::join);
    scalars.append_range(style_scalars(rows, part.style));
    Reads held = reads_in(rows, scalars);
    held.components.insert_range(motions | std::views::transform([](const rasm_rhino_motion& motion) { return indices_of(motion.components); }) | std::views::join);
    return held;
}

auto drawing_reads(const Rows& rows, const rasm_rhino_part& part) -> Reads {
    std::vector<rasm_rhino_scalar> scalars =
        slice(rows.primitives, part.primitives) | std::views::transform([&rows](const Primitive& primitive) { return reach(rows, primitive); }) | std::views::join | std::ranges::to<std::vector>();
    scalars.append_range(style_scalars(rows, part.readout_style));
    scalars.append_range(slice(rows.readout_runs, part.readout) | std::views::transform(&rasm_rhino_readout_run::value));
    return reads_in(rows, scalars);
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
    for (const auto [reader, placement] : std::views::zip(parts, placements)) {
        for (const std::uint32_t source : placement.parts) {
            readers[source].push_back(reader);
        }
    }
    std::vector<std::uint32_t> order = parts | std::views::filter([&waiting](std::uint32_t part) { return waiting[part] == 0U; }) | std::ranges::to<std::vector>();
    for (std::size_t next = 0U; next < order.size(); ++next) {
        for (const std::uint32_t reader : readers[order[next]]) {
            if (--waiting[reader] == 0U) {
                order.push_back(reader);
            }
        }
    }
    return require(order.size() == placements.size(), Refusal::invalid).transform([&order] { return std::move(order); });
}

auto reads_of(std::span<const Reads> placements, std::span<const Reads> drawings, std::span<const std::uint32_t> order) -> std::vector<std::vector<std::uint32_t>> {
    std::vector<std::flat_set<std::uint32_t>> moving(placements.size());
    const auto moved = [&moving](std::span<const std::uint32_t> sources) {
        return sources | std::views::transform([&moving](std::uint32_t source) -> const std::flat_set<std::uint32_t>& { return moving[source]; }) | std::views::join;
    };
    for (const std::uint32_t part : order) {
        std::flat_set<std::uint32_t> components = placements[part].components;
        components.insert_range(moved(placements[part].parts));
        moving[part] = std::move(components);
    }
    return std::views::zip(moving, drawings)
           | std::views::transform([&moved](const auto& part) {
                 const auto& [placing, drawing] = part;
                 std::flat_set<std::uint32_t> components = placing;
                 components.insert_range(drawing.components);
                 components.insert_range(moved(drawing.parts));
                 return std::move(components).extract();
             })
           | std::ranges::to<std::vector>();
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
        rows.rulers = indices_of(rows.primitives) | std::views::filter([&rows](std::uint32_t primitive) { return as<rasm_rhino_ruler>(rows.primitives[primitive]).has_value(); }) | std::ranges::to<std::vector>();
        return std::move(rows);
    });
}

auto locks(const Rows& rows, const rasm_rhino_input& input) -> bool {
    const auto any = [&rows](rasm_rhino_range components) { return std::ranges::any_of(indices_of(components), std::bind_front(is_locked, std::cref(rows))); };
    switch (input.kind) {
    case rasm_rhino_input_kind_passive:
    case rasm_rhino_input_kind_press:
    case rasm_rhino_input_kind_carry:
        return false;
    case rasm_rhino_input_kind_choose:
        return is_locked(rows, input.component);
    case rasm_rhino_input_kind_hold:
        return std::ranges::any_of(slice(rows.motions, rows.drags[input.drag].motions), [&any](const rasm_rhino_motion& motion) { return any(motion.components); });
    case rasm_rhino_input_kind_enclose:
        return std::ranges::any_of(slice(rows.joins, input.joins), std::bind_front(is_locked, std::cref(rows)), &rasm_rhino_join::component);
    }
    unreachable_enumerator();
}

auto writes_of(const Rows& rows, const rasm_rhino_input& input) -> std::flat_set<std::uint32_t> {
    const auto joined = [&rows](rasm_rhino_range joins) { return slice(rows.joins, joins) | std::views::transform(&rasm_rhino_join::component); };
    switch (input.kind) {
    case rasm_rhino_input_kind_passive:
    case rasm_rhino_input_kind_press:
    case rasm_rhino_input_kind_carry:
        return {};
    case rasm_rhino_input_kind_choose:
        return {input.component};
    case rasm_rhino_input_kind_enclose:
        return std::flat_set<std::uint32_t>{std::from_range, joined(input.joins)};
    case rasm_rhino_input_kind_hold: {
        const rasm_rhino_drag& drag = rows.drags[input.drag];
        std::flat_set<std::uint32_t> held{std::from_range,
                                          slice(rows.motions, drag.motions) | std::views::transform([](const rasm_rhino_motion& motion) { return indices_of(motion.components); }) | std::views::join};
        held.insert_range(joined(drag.joins));
        held.insert_range(indices_of(drag.pressure));
        return held;
    }
    }
    unreachable_enumerator();
}

auto order_parts(Rows rows) -> std::expected<Rows, Refusal> {
    const std::vector<Reads> placements = rows.parts | std::views::transform(std::bind_front(placement_reads, std::cref(rows))) | std::ranges::to<std::vector>();
    const std::vector<Reads> drawings = rows.parts | std::views::transform(std::bind_front(drawing_reads, std::cref(rows))) | std::ranges::to<std::vector>();
    return check_frames(rows, placements, drawings).and_then([&placements] { return order_of(placements); }).and_then([&rows, &placements, &drawings](std::vector<std::uint32_t> order) {
        const std::vector<std::vector<std::uint32_t>> reads = reads_of(placements, drawings, order);
        const std::flat_set<std::uint32_t> celled{std::from_range, rows.cells | std::views::transform([](const rasm_rhino_cell& cell) { return indices_of(cell.parts); }) | std::views::join};
        rows.order = std::move(order);
        return decode_each(indices_of(rows.parts),
                           [&rows, &reads, &celled](std::uint32_t index) {
                               const rasm_rhino_part& part = rows.parts[index];
                               return (part.projection.count == 0U
                                           ? std::expected<std::optional<ON_Viewport>, Refusal>{}
                                           : cast<ON_Viewport>(rows.geometries[part.projection.first]).transform([](const ON_Viewport& viewport) { return std::optional{viewport}; }))
                                   .transform([&rows, &reads, &celled, &part, index](std::optional<ON_Viewport> projection) {
                                       return Part_facts{
                                           .reads = reads[index],
                                           .writes = writes_of(rows, part.input).extract(),
                                           .projection = std::move(projection),
                                           .in_cell = celled.contains(index),
                                           .locked = locks(rows, part.input),
                                           .responsive = part.input.kind != rasm_rhino_input_kind_passive || part.step.count != 0U || part.tooltip.count != 0U || part.secondary.count != 0U,
                                       };
                                   });
                           })
            .transform([&rows](std::vector<Part_facts> facts) {
                rows.facts = std::move(facts);
                return std::move(rows);
            });
    });
}

}

auto prepare_list_parts(Rows rows) -> std::expected<Rows, Refusal> { return own_primitives(std::move(rows)).and_then(measure_programs).and_then(check_panel_styles).and_then(order_parts); }

}
