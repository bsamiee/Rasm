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

#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/identities.h"

namespace rhino::interactive::scene {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr auto skip = [] static noexcept {};

// --- [MODELS] --------------------------------------------------------------------------

struct Stack {
    std::size_t current;
    std::size_t deepest;
};

struct Reads {
    std::flat_set<std::uint32_t> parts;
    std::flat_set<std::uint32_t> components;
    std::flat_set<std::uint32_t> sighted;
    std::flat_set<std::array<std::uint32_t, 2>> places;
    bool measures;
};

struct Edge {
    std::uint32_t source;
    std::uint32_t reader;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PROGRAMS]

auto framed(const rhino_operation& operation) -> bool { return operand_of(operation.kind) == Operand::placed || operation.kind == rhino_operation_kind_screen; }

constexpr auto measures_view(rhino_operation_kind kind) -> bool {
    return kind == rhino_operation_kind_proximity || kind == rhino_operation_kind_point_at || kind == rhino_operation_kind_screen || kind == rhino_operation_kind_projected
           || kind == rhino_operation_kind_viewport_point;
}

auto operand_in(const Rows& rows, const rhino_operation& operation) -> std::expected<Operand, values::Rhino_error> {
    return values::require(std::to_underlying(operation.kind) < magic_enum::enum_count<rhino_operation_kind>(), values::Rhino_error::invalid).and_then([&] {
        const Operand operand = operand_of(operation.kind);
        const bool parted = operand == Operand::placed || operand == Operand::part;
        const bool paired = operation.kind != rhino_operation_kind_taken || operation.second < rows.parts.size();
        const bool named = parted ? operation.component < rows.parts.size() && paired : operand != Operand::component || operation.component < rows.components.size();
        const bool valid =
            operation.kind == rhino_operation_kind_viewport_point ? operation.axis < 2U && operation.constant >= 0.0 && operation.constant <= 1.0 : !framed(operation) || operation.axis < coordinates;
        const bool offset = operation.kind != rhino_operation_kind_proximity || operation.second == 0U || operation.second == coordinates;
        return values::require(valid && offset, values::Rhino_error::invalid).and_then([named] { return values::require(named, values::Rhino_error::out_of_range); }).transform([operand] {
            return operand;
        });
    });
}

auto advance(Stack stack, const rhino_operation& operation, Operand operand) -> std::expected<Stack, values::Rhino_error> {
    const std::size_t inputs = operation.kind == rhino_operation_kind_proximity ? operation.second : operand == Operand::binary ? pair : 0U;
    return values::require(stack.current >= inputs, values::Rhino_error::invalid).transform([=] {
        const std::size_t current = stack.current - inputs + 1U;
        return Stack{.current = current, .deepest = std::max(stack.deepest, current)};
    });
}

auto depth_of(const Rows& rows, rhino_range program) -> std::expected<std::size_t, values::Rhino_error> {
    const auto step = [&rows](std::expected<Stack, values::Rhino_error> stack, const rhino_operation& operation) {
        return stack.and_then([&rows, &operation](Stack held) { return operand_in(rows, operation).and_then(std::bind_front(advance, held, std::cref(operation))); });
    };
    return values::require(holds(rows.operations.size(), program), values::Rhino_error::out_of_range)
        .and_then([&] { return std::ranges::fold_left(slice(rows.operations, program), std::expected<Stack, values::Rhino_error>{Stack{}}, step); })
        .and_then([program](Stack stack) { return values::require(stack.current == std::min(program.count, 1U), values::Rhino_error::invalid).transform([stack] { return stack.deepest; }); });
}

auto measure_programs(Rows rows) -> std::expected<Rows, Refusal> {
    std::vector<rhino_range> programs;
    const Scalar_walk walk{rows, [&programs](const rhino_scalar& scalar) { programs.push_back(scalar.program); }};
    walk(rows.scalars, rows.stops, rows.gradients, rows.styles, rows.readout_runs, rows.rails, rows.motions, rows.joins, rows.primitives, rows.parts);
    std::vector<rhino_range> measured(rows.operations.size());
    rows.programs.assign(rows.operations.size(), Program::unread);
    const auto known = [&](rhino_range program) { return holds(measured.size(), program) && (program.count == 0U || identical(measured[last_of(program)], program)); };
    const auto measure = [&](rhino_range program) {
        return depth_of(rows, program)
            .transform([&, program](std::size_t depth) {
                measured[last_of(program)] = program;
                rows.programs[last_of(program)] = std::ranges::any_of(slice(rows.operations, program), framed) ? Program::relative : Program::shared;
                rows.stack = std::max(rows.stack, depth);
            })
            .transform_error(refused_in(rhino_display_pool_operations, program.first));
    };
    return values::each(programs, [&](rhino_range program) { return known(program) ? std::expected<void, Refusal>{} : measure(program); }).transform([&rows] { return std::move(rows); });
}

// --- [PARTS]

auto reads_in(const Rows& rows, const auto&... nodes) -> Reads {
    std::vector<std::uint32_t> parts;
    std::vector<std::uint32_t> components;
    std::vector<std::uint32_t> sighted;
    std::vector<std::array<std::uint32_t, 2>> places;
    bool measures = false;
    const auto named = [](std::span<const rhino_operation> program, auto test) static { return program | std::views::filter(test) | std::views::transform(&rhino_operation::component); };
    const auto operand = [](Operand held) static { return [held](const rhino_operation& operation) { return operand_of(operation.kind) == held; }; };
    const auto kind = [](rhino_operation_kind held) static { return [held](const rhino_operation& operation) { return operation.kind == held; }; };
    const Scalar_walk walk{rows, [&](const rhino_scalar& scalar) {
                               const std::span<const rhino_operation> program = slice(rows.operations, scalar.program);
                               parts.append_range(named(program, operand(Operand::placed)));
                               components.append_range(named(program, operand(Operand::component)));
                               sighted.append_range(named(program, kind(rhino_operation_kind_seen)));
                               places.append_range(program | std::views::filter(kind(rhino_operation_kind_taken)) | std::views::transform([](const rhino_operation& operation) static {
                                   return std::array{operation.component, operation.second};
                               }));
                               measures = measures || std::ranges::any_of(program, measures_view, &rhino_operation::kind);
                           }};
    (walk(nodes), ...);
    return {
        .parts = std::flat_set<std::uint32_t>{std::move(parts)},
        .components = std::flat_set<std::uint32_t>{std::move(components)},
        .sighted = std::flat_set<std::uint32_t>{std::move(sighted)},
        .places = std::flat_set<std::array<std::uint32_t, 2>>{std::move(places)},
        .measures = measures
    };
}

auto components_of(std::span<const rhino_motion> motions) {
    return motions | std::views::transform([](const rhino_motion& motion) static { return indices_of(motion.components); }) | std::views::join;
}

auto components_of(std::span<const rhino_join> joins) { return joins | std::views::transform(&rhino_join::component); }

auto frame_reads(const Rows& rows, const rhino_part& part) -> Reads {
    const std::span<const rhino_motion> motions = slice(rows.motions, part.motions);
    Reads reads = reads_in(rows, part.origin, part.repeat_offset, part.repeat_rotation, motions);
    reads.components.insert_range(components_of(motions));
    return reads;
}

auto presence_reads(const Rows& rows, const rhino_part& part) -> Reads { return reads_in(rows, part.shown, part.repeat, rows.styles[part.style], rows.styles[part.style + rows.alternate]); }

auto drawing_reads(const Rows& rows, const rhino_part& part) -> Reads {
    const std::span<const Primitive> primitives = slice(rows.primitives, part.primitives);
    const auto lettering = primitives | std::views::transform(as<rhino_ruler>) | std::views::join | std::views::transform([&rows](const rhino_ruler& ruler) {
        return std::array{rows.styles[ruler.label_style], rows.styles[ruler.label_style + rows.alternate]};
    }) | std::ranges::to<std::vector>();
    return reads_in(rows, primitives, lettering, rows.styles[part.readout_style], rows.styles[part.readout_style + rows.alternate], slice(rows.readout_runs, part.readout));
}

auto order_of(std::span<const Reads> frames) -> std::expected<std::vector<std::uint32_t>, Refusal> {
    const auto parts = indices_of(frames);
    auto edges = parts
                 | std::views::transform(
                     [frames](std::uint32_t reader) { return frames[reader].parts | std::views::transform([reader](std::uint32_t source) { return Edge{.source = source, .reader = reader}; }); })
                 | std::views::join
                 | std::ranges::to<std::vector>();
    std::ranges::stable_sort(edges, {}, &Edge::source);
    auto waiting = frames | std::views::transform([](const Reads& frame) static { return frame.parts.size(); }) | std::ranges::to<std::vector>();
    const auto ready = std::views::filter([&waiting](std::uint32_t part) { return waiting[part] == 0U; });
    auto order = parts | ready | std::ranges::to<std::vector>();
    order.reserve(frames.size());
    const auto pending = std::views::iota(0UZ) | std::views::take_while([&order](std::size_t next) { return next < order.size(); });
    std::ranges::for_each(pending, [&](std::size_t next) {
        const auto readers = std::ranges::equal_range(edges, order[next], {}, &Edge::source) | std::views::transform(&Edge::reader);
        std::ranges::for_each(readers, [&waiting](std::uint32_t reader) { --waiting[reader]; });
        order.append_range(readers | ready);
    });
    const auto looped = static_cast<std::uint32_t>(std::ranges::distance(waiting.begin(), std::ranges::find_if(waiting, [](std::size_t reads) static { return reads != 0U; })));
    return values::require(order.size() == frames.size(), values::Rhino_error::circular).transform([&order] { return std::move(order); }).transform_error(refused_in(rhino_display_pool_parts, looped));
}

auto reads_of(std::size_t components, std::span<const Reads> frames, std::span<const Reads> presences, std::span<const Reads> drawings, std::span<const std::uint32_t> order)
    -> std::vector<std::vector<std::uint32_t>> {
    constexpr std::size_t width = std::numeric_limits<std::uint64_t>::digits;
    const std::size_t words = (components + width - 1U) / width;
    std::vector<std::uint64_t> moving(words * frames.size());
    const auto row_of = [&moving, words](std::uint32_t part) { return std::span{moving}.subspan(part * words, words); };
    const auto merge = [&row_of](std::span<std::uint64_t> held, const Reads& reads) {
        std::ranges::for_each(reads.components, [held](std::uint32_t component) { held[component / width] |= std::uint64_t{1} << (component % width); });
        std::ranges::for_each(reads.parts, [&row_of, held](std::uint32_t source) { std::ranges::transform(held, row_of(source), held.begin(), std::bit_or{}); });
    };
    std::ranges::for_each(order, [&](std::uint32_t part) { merge(row_of(part), frames[part]); });
    return indices_of(drawings) | std::views::transform([&](std::uint32_t part) {
        std::vector<std::uint64_t> read{std::from_range, row_of(part)};
        merge(read, presences[part]);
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
    return values::require(end.transform([&rows](std::uint32_t at) { return std::cmp_equal(at, rows.primitives.size()); }).value_or(false), values::Rhino_error::invalid)
        .transform_error(refused_in(rhino_display_pool_primitives))
        .transform([&rows, &range, &holding] {
            rows.owners.resize(rows.primitives.size());
            std::ranges::for_each(holding, [&rows, &range](std::uint32_t part) { std::ranges::fill(slice(rows.owners, range(part)), part); });
            return std::move(rows);
        });
}

// --- [REFRESHING]

auto primitives_where(const Rows& rows, rhino_range range, auto test) -> std::vector<std::uint32_t> {
    return indices_of(range) | std::views::filter([&rows, &test](std::uint32_t primitive) { return rows.primitives[primitive].shape.visit(test); }) | std::ranges::to<std::vector>();
}

auto is_fixed(const rhino_part& part) -> bool {
    const std::array placing{part.origin.x, part.origin.y, part.origin.z, part.repeat_offset.x, part.repeat_offset.y, part.repeat_offset.z, part.repeat_rotation};
    return part.motions.count == 0U && part.frame_kind == rhino_frame_kind_model && std::ranges::all_of(placing, [](const rhino_scalar& scalar) static { return scalar.program.count == 0U; });
}

auto with_refreshes(Rows rows, std::span<const Reads> frames, std::span<const Reads> presences, std::span<const Reads> drawings, std::vector<std::uint32_t> order) -> Rows {
    const auto turns = [&rows](std::uint32_t part) { return rows.parts[part].frame_kind == rhino_frame_kind_facing || rows.parts[part].frame_kind == rhino_frame_kind_sized; };
    const auto fades = [&rows](std::uint32_t part) {
        return std::ranges::any_of(
            std::array{0U, rows.alternate}, [&rows, style = rows.parts[part].style](std::uint32_t theme) { return std::bit_cast<ON_Interval>(rows.styles[style + theme].fade).IsIncreasing(); });
    };
    const auto crowds = [&rows](std::uint32_t part) {
        const rhino_part& group = rows.parts[rows.parts[part].group];
        return group.rank != 0U || rows.styles[rows.parts[part].style].reveal == rhino_reveal_near;
    };
    const auto reads = [&rows](const auto& node, auto matches) {
        bool found = false;
        const Scalar_walk walk{rows, [&](const rhino_scalar& scalar) { found = found || std::ranges::any_of(slice(rows.operations, scalar.program), matches, &rhino_operation::kind); }};
        walk(node);
        return found;
    };
    const std::flat_set<std::uint32_t> measured{std::from_range, rows.operations | std::views::filter([](const rhino_operation& operation) {
                                                    return operation.kind == rhino_operation_kind_point_at;
                                                }) | std::views::transform(&rhino_operation::component)};
    const std::flat_set<std::uint32_t> moving = std::ranges::fold_left(order, std::flat_set<std::uint32_t>{}, [frames](std::flat_set<std::uint32_t> held, std::uint32_t part) {
        const bool moves = frames[part].measures || std::ranges::any_of(frames[part].parts, [&held](std::uint32_t source) { return held.contains(source); });
        const auto add = [&held, part] { held.insert_range(std::views::single(part)); };
        moves ? add() : skip();
        return held;
    });
    const auto redraws = [&](std::uint32_t primitive) {
        const std::uint32_t part = rows.owners[primitive];
        const Reads& drawn = drawings[part];
        return (!drawn.parts.empty() && (turns(part) || moving.contains(part))) || std::ranges::any_of(drawn.parts, [&moving](std::uint32_t source) { return moving.contains(source); })
               || reads(rows.primitives[primitive], measures_view);
    };
    const auto varies = [&rows](std::uint32_t primitive) {
        std::size_t programmed = 0U;
        const Scalar_walk walk{rows, [&programmed](const rhino_scalar& scalar) { programmed += scalar.program.count; }};
        walk(rows.primitives[primitive]);
        return programmed != 0U;
    };
    const auto sights = [presences](std::uint32_t part) { return !presences[part].sighted.empty() || !presences[part].places.empty(); };
    const auto every = indices_of(rows.parts) | std::ranges::to<std::vector>();
    const bool crowding = std::ranges::any_of(every, [&](std::uint32_t part) { return rows.parts[part].rank != 0U && sights(part); });
    const auto built = primitives_where(rows,
        {.first = 0U, .count = static_cast<std::uint32_t>(rows.primitives.size())},
        values::Overloaded{
            [](const values::One_of<rhino_place, rhino_image, rhino_uuid, rhino_label, rhino_field, rhino_burst, rhino_inset> auto&) static { return false; }, [](const auto&) static { return true; }
        });
    const auto varying = built | std::views::filter(varies) | std::ranges::to<std::vector>();
    rows.valued = {
        .frames = order | std::views::filter([&rows](std::uint32_t part) { return !is_fixed(rows.parts[part]); }) | std::ranges::to<std::vector>(), .presences = every, .primitives = varying
    };
    rows.viewed = {
        .frames = order | std::views::filter([&](std::uint32_t part) { return turns(part) || measured.contains(part) || moving.contains(part); }) | std::ranges::to<std::vector>(),
        .presences = every | std::views::filter([&](std::uint32_t part) {
            return turns(part) || fades(part) || crowds(part) || presences[part].measures || moving.contains(part);
        }) | std::ranges::to<std::vector>(),
        .primitives = varying | std::views::filter(redraws) | std::ranges::to<std::vector>()
    };
    rows.sighting = {
        .presences = every | std::views::filter([&](std::uint32_t part) { return sights(part) || (crowding && crowds(part)); }) | std::ranges::to<std::vector>(),
        .primitives = varying | std::views::filter([&](std::uint32_t primitive) {
            return reads(rows.primitives[primitive], [](rhino_operation_kind kind) static { return kind == rhino_operation_kind_seen || kind == rhino_operation_kind_taken; });
        }) | std::ranges::to<std::vector>()
    };
    rows.sighted = std::flat_set<std::uint32_t>{std::from_range, std::array{presences, drawings} | std::views::join | std::views::transform(&Reads::sighted) | std::views::join}.extract();
    rows.places = std::flat_set<std::array<std::uint32_t, 2>>{std::from_range, std::array{presences, drawings} | std::views::join | std::views::transform(&Reads::places) | std::views::join}.extract();
    rows.ranked = every | std::views::filter([&rows](std::uint32_t part) { return rows.parts[part].rank != 0U; }) | std::ranges::to<std::vector>();
    rows.defined = {.frames = std::move(order), .presences = every, .primitives = built};
    rows.tracks_pointer = std::ranges::contains(rows.operations, rhino_operation_kind_proximity, &rhino_operation::kind) || std::ranges::any_of(rows.primitives, [](const Primitive& primitive) {
        return as<rhino_field>(primitive).has_value() || as<rhino_inset>(primitive).has_value()
               || as<rhino_ruler>(primitive).transform([](const rhino_ruler& ruler) { return ruler.reach > 0.0 || ruler.major_reach > 0.0 || ruler.minor_reach > 0.0; }).value_or(false);
    });
    const auto near = [&](std::uint32_t part) {
        const std::uint32_t style = rows.parts[part].style;
        return rows.styles[style].reveal == rhino_reveal_near || rows.styles[style + rows.alternate].reveal == rhino_reveal_near;
    };
    rows.nearby = rows.tracks_pointer ? std::vector<std::uint32_t>{} : every | std::views::filter(near) | std::ranges::to<std::vector>();
    rows.rulers = primitives_where(
        rows, {.first = 0U, .count = static_cast<std::uint32_t>(rows.primitives.size())}, values::Overloaded{[](const rhino_ruler&) static { return true; }, [](const auto&) static { return false; }});
    rows.referencing = std::ranges::any_of(rows.primitives, [](const Primitive& primitive) static { return as<rhino_uuid>(primitive).has_value(); });
    return rows;
}

// --- [FACTS]

template <typename Row>
constexpr auto words_of(const Row& row) noexcept {
    return std::bit_cast<std::array<std::uint64_t, sizeof(Row) / sizeof(std::uint64_t)>>(row);
}

auto drawn_of(const Rows& rows, const rhino_part& part) -> std::uint64_t {
    const auto folded = [](std::uint64_t digest, std::ranges::input_range auto&& words) static { return std::ranges::fold_left(words, digest, mixed); };
    std::uint64_t digest = folded(std::uint64_t{std::to_underlying(part.frame_kind)}, words_of(part.frame));
    const Scalar_walk walk{rows, [&](const rhino_scalar& scalar) {
                               digest = folded(mixed(digest, std::bit_cast<std::uint64_t>(scalar.constant)),
                                   slice(rows.operations, scalar.program) | std::views::transform(words_of<rhino_operation>) | std::views::join);
                           }};
    walk(part.origin);
    std::ranges::for_each(slice(rows.primitives, part.primitives), [&](const Primitive& primitive) {
        digest = mixed(digest, primitive.shape.index());
        walk(primitive);
    });
    return digest;
}

auto facts_of(const Rows& rows, std::uint32_t index, std::vector<std::uint32_t> reads) -> Part_facts {
    const rhino_part& part = rows.parts[index];
    const rhino_input& input = part.input;
    const rhino_range chosen = input.kind == rhino_input_kind_choose ? rhino_range{.first = input.component, .count = 1U} : rhino_range{};
    std::flat_set<std::uint32_t> writes{std::from_range, indices_of(chosen)};
    writes.insert_range(components_of(drag_slice(rows, index, rows.motions, &rhino_drag::motions)));
    writes.insert_range(components_of(slice(rows.joins, input.kind == rhino_input_kind_enclose ? input.joins : rhino_range{})));
    const bool locked = std::ranges::any_of(writes, [&rows](std::uint32_t component) { return is_locked(rows, component); });
    writes.insert_range(components_of(drag_slice(rows, index, rows.joins, &rhino_drag::joins)));
    writes.insert_range(drag_of(rows, index).transform([](const rhino_drag& drag) { return indices_of(drag.pressure); }).value_or(indices_of(rhino_range{})));
    return {
        .reads = std::move(reads),
        .writes = std::move(writes).extract(),
        .points = primitives_where(rows, part.primitives, values::Overloaded{[](const rhino_place&) static { return true; }, [](const auto&) static { return false; }}),
        .strokes = primitives_where(rows, part.primitives, values::Overloaded{[](const rhino_place&) static { return false; }, [](const auto&) static { return true; }}),
        .repeated = primitives_where(
            rows, part.primitives, values::Overloaded{[](const values::One_of<rhino_place, rhino_label, rhino_ruler> auto&) static { return false; }, [](const auto&) static { return true; }}),
        .drawn = drawn_of(rows, part),
        .locked = locked,
        .responsive = input.kind != rhino_input_kind_passive || part.step.count != 0U || part.scroll.count != 0U || part.tooltip.count != 0U || part.secondary.count != 0U,
        .field = std::ranges::any_of(slice(rows.primitives, part.primitives), [](const Primitive& primitive) { return as<rhino_field>(primitive).has_value(); })
    };
}

auto order_parts(Rows rows) -> std::expected<Rows, Refusal> {
    const auto each = [&rows](auto reads) { return rows.parts | std::views::transform(std::bind_front(reads, std::cref(rows))) | std::ranges::to<std::vector>(); };
    const std::vector<Reads> frames = each(frame_reads);
    const std::vector<Reads> presences = each(presence_reads);
    const std::vector<Reads> drawings = each(drawing_reads);
    const auto sighting = std::ranges::find_if(frames, [](const Reads& frame) static { return !frame.sighted.empty() || !frame.places.empty(); });
    return values::require(sighting == frames.end(), values::Rhino_error::invalid)
        .transform_error(refused_in(rhino_display_pool_parts, static_cast<std::uint32_t>(std::ranges::distance(frames.begin(), sighting))))
        .and_then([&] { return order_of(frames); })
        .transform([&](std::vector<std::uint32_t> order) {
            auto reads = reads_of(rows.components.size(), frames, presences, drawings, order);
            rows.facts = std::views::zip_transform(
                             [&rows](std::uint32_t index, std::vector<std::uint32_t> read) { return facts_of(rows, index, std::move(read)); }, indices_of(rows.parts), reads | std::views::as_rvalue)
                         | std::ranges::to<std::vector>();
            std::ranges::for_each(indices_of(rows.parts), [&rows](std::uint32_t part) { rows.facts[rows.parts[part].group].members.push_back(part); });
            return with_refreshes(std::move(rows), frames, presences, drawings, std::move(order));
        });
}

}

auto prepare_list_parts(Rows rows) -> std::expected<Rows, Refusal> { return own_primitives(std::move(rows)).and_then(measure_programs).and_then(order_parts); }

}
