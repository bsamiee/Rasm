#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <flat_set>
#include <functional>
#include <iterator>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/geometry.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/identities.h"

namespace rhino::interactive::scene {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Reads {
    std::flat_set<std::uint32_t> parts;
    std::flat_set<std::uint32_t> components;
    bool sights;
    bool measures;
    bool varies;
};

struct Part_reads {
    Reads frame;
    Reads presence;
    Reads lettering;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [READS]

constexpr auto where = [](auto test) static { return std::views::filter(std::move(test)) | std::ranges::to<std::vector>(); };

constexpr auto measures_view(const rhino_operation& operation) -> bool {
    return operation.kind == rhino_operation_kind_proximity || operation.kind == rhino_operation_kind_point_at || operation.kind == rhino_operation_kind_screen
           || operation.kind == rhino_operation_kind_projected || operation.kind == rhino_operation_kind_viewport_point;
}

auto reads_in(const Rows& rows, const auto&... nodes) -> Reads {
    Reads reads{};
    const auto references = [&reads](Operand operand) -> std::optional<std::flat_set<std::uint32_t>&> {
        switch (operand) {
        case Operand::placed:
            return reads.parts;
        case Operand::component:
            return reads.components;
        case Operand::leaf:
        case Operand::part:
        case Operand::binary:
            return std::nullopt;
        }
        __builtin_verbose_trap("scene", "unrecognized operand");
    };
    const auto collect = [&](const rhino_operation& operation) {
        reads.varies = true;
        reads.measures = reads.measures || measures_view(operation);
        reads.sights = reads.sights || operation.kind == rhino_operation_kind_seen || operation.kind == rhino_operation_kind_taken;
        std::ranges::for_each(references(operand_of(operation.kind)), [&](auto& indices) { indices.insert(operation.component); });
    };
    const Scalar_walk walk{rows, [&](const rhino_scalar& scalar) { std::ranges::for_each(slice(rows.operations, scalar.program), collect); }};
    walk(nodes...);
    return reads;
}

auto components_of(std::span<const rhino_motion> motions) {
    return motions | std::views::transform([](const rhino_motion& motion) static { return indices_of(motion.components); }) | std::views::join;
}

auto components_of(std::span<const rhino_join> joins) { return joins | std::views::transform(&rhino_join::component); }

auto part_reads(const Rows& rows, const rhino_part& part) -> Part_reads {
    const std::span<const rhino_motion> motions = slice(rows.motions, part.motions);
    const auto labels = slice(rows.primitives, part.primitives) | std::views::transform([&rows](const Primitive& primitive) {
        return as<rhino_ruler>(primitive).transform([&rows](const rhino_ruler& ruler) { return themes_of(rows, ruler.label_style); });
    });
    Reads frame = reads_in(rows, part.origin, part.repeat_offset, part.repeat_rotation, motions);
    frame.components.insert_range(components_of(motions));
    return {
        .frame = std::move(frame),
        .presence = reads_in(rows, part.shown, part.repeat, themes_of(rows, part.style)),
        .lettering = reads_in(rows, labels, themes_of(rows, part.readout_style), slice(rows.readout_runs, part.readout))
    };
}

auto order_of(std::span<const Part_reads> parts) -> std::expected<std::vector<std::uint32_t>, Refusal> {
    std::vector<std::vector<std::uint32_t>> readers(parts.size());
    std::ranges::for_each(indices_of(parts), [&](std::uint32_t reader) { std::ranges::for_each(parts[reader].frame.parts, [&](std::uint32_t source) { readers[source].push_back(reader); }); });
    auto waiting = parts | std::views::transform([](const Part_reads& part) static { return part.frame.parts.size(); }) | std::ranges::to<std::vector>();
    const auto ready = std::views::filter([&waiting](std::uint32_t part) { return waiting[part] == 0U; });
    auto order = indices_of(parts) | ready | std::ranges::to<std::vector>();
    order.reserve(parts.size());
    const auto pending = indices_of(parts) | std::views::take_while([&order](std::uint32_t next) { return next < order.size(); });
    std::ranges::for_each(pending, [&](std::uint32_t next) {
        const auto& dependents = readers[order[next]];
        std::ranges::for_each(dependents, [&waiting](std::uint32_t reader) { --waiting[reader]; });
        order.append_range(dependents | ready);
    });
    const auto looped = static_cast<std::uint32_t>(std::ranges::distance(waiting.begin(), std::ranges::find_if(waiting, [](std::size_t reads) static { return reads != 0U; })));
    return values::require(order.size() == parts.size(), values::Rhino_error::circular).transform([&order] { return std::move(order); }).transform_error(refused_in(rhino_display_pool_parts, looped));
}

auto reads_of(const Rows& rows, std::span<const Part_reads> parts, std::span<const Reads> primitives, std::span<const std::uint32_t> order) -> std::vector<std::vector<std::uint32_t>> {
    std::vector<std::flat_set<std::uint32_t>> frames(parts.size());
    const auto merge = [&frames](std::flat_set<std::uint32_t>& held, const Reads& reads) {
        held.insert_range(std::sorted_unique, reads.components);
        std::ranges::for_each(reads.parts, [&](std::uint32_t source) { held.insert_range(std::sorted_unique, frames[source]); });
    };
    std::ranges::for_each(order, [&](std::uint32_t part) { merge(frames[part], parts[part].frame); });
    return indices_of(parts) | std::views::transform([&](std::uint32_t part) {
        auto read = frames[part];
        merge(read, parts[part].presence);
        merge(read, parts[part].lettering);
        std::ranges::for_each(slice(primitives, rows.parts[part].primitives), std::bind_front(merge, std::ref(read)));
        return std::move(read).extract();
    }) | std::ranges::to<std::vector>();
}

auto own_primitives(Rows rows) -> std::expected<Rows, Refusal> {
    const auto range = [&rows](std::uint32_t part) { return rows.parts[part].primitives; };
    std::vector<std::uint32_t> holding = indices_of(rows.parts) | where([&range](std::uint32_t part) { return range(part).count != 0U; });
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

auto primitives_where(const Rows& rows, auto indices, auto test) -> std::vector<std::uint32_t> {
    return indices | where([&rows, test](std::uint32_t primitive) { return test(rows.primitives[primitive]); });
}

auto with_refreshes(Rows rows, std::span<const Part_reads> parts, std::span<const Reads> primitives, std::vector<std::uint32_t> order) -> Rows {
    const auto every = indices_of(rows.parts) | std::ranges::to<std::vector>();
    const std::flat_set<std::uint32_t> measured{std::from_range, rows.operations | std::views::filter([](const rhino_operation& operation) static {
                                                    return operation.kind == rhino_operation_kind_point_at;
                                                }) | std::views::transform(&rhino_operation::component)};
    std::vector<bool> moving(parts.size());
    const auto follows = [&moving](const Reads& reads) { return reads.measures || std::ranges::any_of(reads.parts, [&moving](std::uint32_t source) -> bool { return moving[source]; }); };
    std::ranges::for_each(order, [&](std::uint32_t part) { moving[part] = follows(parts[part].frame); });
    const auto turns = [&](std::uint32_t part) { return moving[part] || rows.parts[part].frame_kind == rhino_frame_kind_facing || rows.parts[part].frame_kind == rhino_frame_kind_sized; };
    const auto reframes = [&](std::uint32_t part) { return turns(part) || measured.contains(part); };
    const auto fades = [&rows](std::uint32_t part) {
        return std::ranges::any_of(themes_of(rows, rows.parts[part].style), [](const rhino_style& style) static { return std::bit_cast<ON_Interval>(style.fade).IsIncreasing(); });
    };
    const auto nears = [&rows](std::uint32_t part) { return std::ranges::contains(themes_of(rows, rows.parts[part]), rhino_reveal_near, &rhino_style::reveal); };
    const auto crowds = [&rows](std::uint32_t part) { return rows.parts[rows.parts[part].group].rank != 0U; };
    const bool crowding = std::ranges::any_of(every, [&](std::uint32_t part) { return rows.parts[part].rank != 0U && parts[part].presence.sights; });
    const auto redraws = [&](std::uint32_t primitive) { return follows(primitives[primitive]) || (!primitives[primitive].parts.empty() && turns(rows.owners[primitive])); };
    const auto built = primitives_where(rows, indices_of(rows.primitives), std::not_fn(is_shape<rhino_place, rhino_image, rhino_uuid, rhino_label, rhino_field, rhino_burst, rhino_inset>));
    const auto varying = built | where([primitives](std::uint32_t primitive) { return primitives[primitive].varies; });
    rows.valued = {
        .frames = order | where([&](std::uint32_t part) { return reframes(part) || rows.parts[part].motions.count != 0U || parts[part].frame.varies; }), .presences = every, .primitives = varying
    };
    rows.viewed = {
        .frames = order | where(reframes),
        .presences = every | where([&](std::uint32_t part) { return turns(part) || fades(part) || nears(part) || crowds(part) || follows(parts[part].presence); }),
        .primitives = varying | where(redraws)
    };
    rows.sighting = {
        .presences = every | where([&](std::uint32_t part) { return parts[part].presence.sights || (crowding && crowds(part)); }),
        .primitives = varying | where([primitives](std::uint32_t primitive) { return primitives[primitive].sights; })
    };
    rows.ranked = every | where([&rows](std::uint32_t part) { return rows.parts[part].rank != 0U; });
    rows.defined = {.frames = std::move(order), .presences = every, .primitives = built};
    rows.tracks_pointer = std::ranges::contains(rows.operations, rhino_operation_kind_proximity, &rhino_operation::kind) || std::ranges::any_of(rows.primitives, [](const Primitive& primitive) static {
        return is_shape<rhino_field, rhino_inset>(primitive)
               || as<rhino_ruler>(primitive).transform([](const rhino_ruler& ruler) static { return ruler.reach > 0.0 || ruler.major_reach > 0.0 || ruler.minor_reach > 0.0; }).value_or(false);
    });
    rows.nearby = rows.tracks_pointer ? std::vector<std::uint32_t>{} : every | where(nears);
    rows.rulers = primitives_where(rows, indices_of(rows.primitives), is_shape<rhino_ruler>);
    rows.referencing = std::ranges::any_of(rows.primitives, is_shape<rhino_uuid>);
    return rows;
}

// --- [FACTS]

template <typename Row>
constexpr auto words_of(const Row& row) noexcept {
    return std::bit_cast<std::array<std::uint64_t, sizeof(Row) / sizeof(std::uint64_t)>>(row);
}

auto drawn_of(const Rows& rows, const rhino_part& part) -> std::uint64_t {
    const auto folded = [](std::uint64_t digest, std::ranges::input_range auto&& words) static { return std::ranges::fold_left(words, digest, mixed); };
    std::uint64_t digest = folded(folded(std::to_underlying(part.frame_kind), words_of(part.frame)), words_of(part.viewport));
    const auto geometry = [&](std::uint32_t index) { return mixed(digest, std::hash<Geometry::variant>{}(rows.geometries[index])); };
    const auto rail = [&](const rhino_rail& track) {
        digest = folded(digest, words_of(track));
        digest = track.places.count == 0U ? geometry(track.geometry) : digest;
    };
    const Scalar_walk walk{rows, [&](const rhino_scalar& scalar) {
                               digest = folded(mixed(digest, std::bit_cast<std::uint64_t>(scalar.constant)),
                                   slice(rows.operations, scalar.program) | std::views::transform(words_of<rhino_operation>) | std::views::join);
                           }};
    const auto motions = slice(rows.motions, part.motions);
    walk(part.origin, part.repeat, part.repeat_offset, part.repeat_rotation, motions);
    std::ranges::for_each(motions, [&](const rhino_motion& motion) {
        digest = folded(digest, words_of(motion));
        std::ranges::for_each(slice(rows.rails, rides(motion) ? rhino_range{.first = motion.rail, .count = 1U} : rhino_range{}), rail);
    });
    std::ranges::for_each(slice(rows.primitives, part.primitives), [&](const Primitive& primitive) {
        digest = primitive.shape.visit([&](const auto& shape) { return folded(mixed(digest, primitive.shape.index()), words_of(shape)); });
        digest = as<rhino_geometry_primitive>(primitive).transform([&](const rhino_geometry_primitive& shape) { return geometry(shape.geometry); }).value_or(digest);
        std::ranges::for_each(as<rhino_ruler>(primitive), [&](const rhino_ruler& ruler) { rail(rows.rails[ruler.rail]); });
        std::ranges::for_each(as<rhino_label>(primitive), [&](const rhino_label& label) { std::ranges::for_each(slice(rows.rails, label.rail), rail); });
        walk(primitive);
    });
    return digest;
}

auto facts_of(const Rows& rows, std::uint32_t index, std::vector<std::uint32_t> reads) -> Part_facts {
    const rhino_part& part = rows.parts[index];
    const rhino_input& input = part.input;
    const rhino_range chosen = input.kind == rhino_input_kind_choose ? rhino_range{.first = input.component, .count = 1U} : rhino_range{};
    std::flat_set<std::uint32_t> writes{std::from_range, indices_of(chosen)};
    writes.insert_range(components_of(drag_motions(rows, index)));
    writes.insert_range(components_of(slice(rows.joins, input.kind == rhino_input_kind_enclose ? input.joins : rhino_range{})));
    const bool locked = std::ranges::any_of(writes, [&rows](std::uint32_t component) { return is_locked(rows, component); });
    writes.insert_range(components_of(drag_slice(rows, index, rows.joins, &rhino_drag::joins)));
    writes.insert_range(drag_of(rows, index).transform([](const rhino_drag& drag) { return indices_of(drag.pressure); }).value_or(indices_of(rhino_range{})));
    return {
        .reads = std::move(reads),
        .writes = std::move(writes).extract(),
        .points = primitives_where(rows, indices_of(part.primitives), is_shape<rhino_place>),
        .strokes = primitives_where(rows, indices_of(part.primitives), std::not_fn(is_shape<rhino_place>)),
        .repeated = primitives_where(rows, indices_of(part.primitives), std::not_fn(is_shape<rhino_place, rhino_label, rhino_ruler>)),
        .drawn = drawn_of(rows, part),
        .locked = locked,
        .responsive = input.kind != rhino_input_kind_passive || part.step.count != 0U || part.scroll.count != 0U || part.tooltip.count != 0U || part.secondary.count != 0U,
        .field = std::ranges::any_of(slice(rows.primitives, part.primitives), is_shape<rhino_field>)
    };
}

auto order_parts(Rows rows) -> std::expected<Rows, Refusal> {
    const auto parts = rows.parts | std::views::transform(std::bind_front(part_reads, std::cref(rows))) | std::ranges::to<std::vector>();
    const auto primitives = rows.primitives | std::views::transform([&rows](const Primitive& primitive) { return reads_in(rows, primitive); }) | std::ranges::to<std::vector>();
    const auto sighting = std::ranges::find_if(parts, [](const Part_reads& part) static { return part.frame.sights; });
    return values::require(sighting == parts.end(), values::Rhino_error::invalid)
        .transform_error(refused_in(rhino_display_pool_parts, static_cast<std::uint32_t>(std::ranges::distance(parts.begin(), sighting))))
        .and_then([&] { return order_of(parts); })
        .transform([&](std::vector<std::uint32_t> order) {
            auto reads = reads_of(rows, parts, primitives, order);
            rows.facts = std::views::zip_transform(
                             [&rows](std::uint32_t index, std::vector<std::uint32_t> read) { return facts_of(rows, index, std::move(read)); }, indices_of(rows.parts), reads | std::views::as_rvalue)
                         | std::ranges::to<std::vector>();
            std::ranges::for_each(indices_of(rows.parts), [&rows](std::uint32_t part) { rows.facts[rows.parts[part].group].members.push_back(part); });
            return with_refreshes(std::move(rows), parts, primitives, std::move(order));
        });
}

}

auto prepare_list_parts(Rows rows) -> std::expected<Rows, Refusal> { return own_primitives(std::move(rows)).and_then(measure_programs).and_then(order_parts); }

}
