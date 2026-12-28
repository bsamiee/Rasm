#include <magic_enum/magic_enum_flags.hpp>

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

#include "data/outcomes/overloaded.hpp"
#include "data/outcomes/traversal.hpp"
#include "rhino/arguments.hpp"
#include "rhino/enumerations.hpp"
#include "rhino/errors.hpp"
#include "rhino/identities.h"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/motion/motions.hpp"
#include "rhino/widgets/motion/scalars.hpp"
#include "rhino/widgets/text/lettering.hpp"
#include "rows.hpp"

using data::outcomes::each;
using data::outcomes::Overloaded;

namespace rhino::widgets {

// --- [VALUES] --------------------------------------------------------------------------

namespace {

constexpr auto where = [](auto test) static { return std::views::filter(std::move(test)) | std::ranges::to<std::vector>(); };

// --- [TYPES] ---------------------------------------------------------------------------

struct Part_reads {
    Program_reads frame;
    Program_reads presence;
    Program_reads lettering;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

}

// --- [READS]

namespace {

auto reads_in(const Rows& rows, const Programs& programs, const auto&... nodes) -> Program_reads {
    Program_reads reads{};
    Scalar_walk{rows, [&](const rhino_scalar& scalar) {
                    const Program_reads& source = programs.reads.at(std::bit_cast<std::uint64_t>(scalar.program));
                    reads.parts.insert_range(std::sorted_unique, source.parts);
                    reads.components.insert_range(std::sorted_unique, source.components);
                    reads.sights = reads.sights || source.sights;
                    reads.measures = reads.measures || source.measures;
                    reads.varies = reads.varies || source.varies;
                }}(nodes...);
    return reads;
}

auto components_of(std::span<const rhino_motion> motions) {
    return motions | std::views::transform([](const rhino_motion& motion) static { return indices_of(motion.components); }) | std::views::join;
}

auto components_of(std::span<const rhino_join> joins) { return joins | std::views::transform(&rhino_join::component); }

auto part_reads(const Rows& rows, const Programs& programs, const rhino_part& part) -> Part_reads {
    const std::span<const rhino_motion> motions = slice(rows.motions, part.motions);
    const auto labels = slice(rows.primitives, part.primitives) | std::views::transform([&rows](const Primitive& primitive) {
        return as<rhino_ruler>(primitive).transform([&rows](const rhino_ruler& ruler) { return themes_of(rows, ruler.label_style); });
    });
    Program_reads frame = reads_in(rows, programs, part.origin, part.repeat_offset, part.repeat_rotation, motions);
    frame.components.insert_range(components_of(motions));
    return {
        .frame = std::move(frame),
        .presence = reads_in(rows, programs, part.shown, part.repeat, themes_of(rows, part.style)),
        .lettering = reads_in(rows, programs, labels, themes_of(rows, part.readout_style), slice(rows.readout_runs, part.readout))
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

auto reads_of(const Rows& rows, std::span<const Part_reads> parts, std::span<const Program_reads> primitives, std::span<const std::uint32_t> order) -> std::vector<std::vector<std::uint32_t>> {
    std::vector<std::flat_set<std::uint32_t>> frames(parts.size());
    const auto merge = [&frames](std::flat_set<std::uint32_t>& held, const Program_reads& reads) {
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

}

// --- [REFRESHES]

namespace {

auto with_refreshes(Rows rows, const Programs& programs, std::span<const Part_reads> parts, std::span<const Program_reads> primitives, std::vector<std::uint32_t> order) -> Rows {
    const auto every = indices_of(rows.parts) | std::ranges::to<std::vector>();
    std::vector<bool> moving(parts.size());
    const auto follows = [&moving](const Program_reads& reads) { return reads.measures || std::ranges::any_of(reads.parts, [&moving](std::uint32_t source) -> bool { return moving[source]; }); };
    std::ranges::for_each(order, [&](std::uint32_t part) { moving[part] = follows(parts[part].frame); });
    const auto turns = [&](std::uint32_t part) { return moving[part] || rows.parts[part].frame_kind == rhino_frame_kind_facing || rows.parts[part].frame_kind == rhino_frame_kind_sized; };
    const auto reframes = [&](std::uint32_t part) { return turns(part) || programs.measured.contains(part); };
    const auto fades = [&rows](std::uint32_t part) {
        return std::ranges::any_of(themes_of(rows, rows.parts[part].style), [](const rhino_style& style) static { return std::bit_cast<ON_Interval>(style.fade).IsIncreasing(); });
    };
    const auto nears = [&rows](std::uint32_t part) { return std::ranges::contains(themes_of(rows, rows.parts[part]), rhino_reveal_near, &rhino_style::reveal); };
    const auto crowds = [&rows](std::uint32_t part) { return rows.parts[rows.parts[part].group].rank != 0U; };
    const bool crowding = std::ranges::any_of(every, [&](std::uint32_t part) { return rows.parts[part].rank != 0U && parts[part].presence.sights; });
    rows.valued = {.frames = order | where([&](std::uint32_t part) { return reframes(part) || rows.parts[part].motions.count != 0U || parts[part].frame.varies; }), .presences = every};
    rows.viewed = {
        .frames = order | where(reframes), .presences = every | where([&](std::uint32_t part) { return turns(part) || fades(part) || nears(part) || crowds(part) || follows(parts[part].presence); })
    };
    rows.sighting = {.presences = every | where([&](std::uint32_t part) { return parts[part].presence.sights || (crowding && crowds(part)); })};
    rows.ranked = every | where([&rows](std::uint32_t part) { return rows.parts[part].rank != 0U; });
    rows.defined = {.frames = std::move(order), .presences = every};
    rows.rulers.clear();
    rows.pictures.clear();
    rows.referencing = false;
    std::ranges::for_each(indices_of(rows.primitives), [&](std::uint32_t index) {
        const auto& primitive = rows.primitives[index];
        const auto& read = primitives[index];
        const auto ruler = as<rhino_ruler>(primitive);
        const bool build = !is_shape<rhino_uuid, rhino_field, rhino_picture>(primitive);
        const bool varying = build && read.varies;
        const auto chosen = [index](bool included) { return included ? std::optional{index} : std::nullopt; };
        rows.defined.primitives.append_range(chosen(build));
        rows.valued.primitives.append_range(chosen(varying));
        rows.viewed.primitives.append_range(chosen(varying && (follows(read) || (!read.parts.empty() && turns(rows.owners[index])))));
        rows.sighting.primitives.append_range(chosen(varying && read.sights));
        rows.rulers.append_range(chosen(ruler.has_value()));
        rows.pictures.append_range(chosen(is_shape<rhino_picture>(primitive)));
        rows.referencing = rows.referencing || is_shape<rhino_uuid>(primitive);
        rows.tracks_pointer = rows.tracks_pointer || is_shape<rhino_field, rhino_inset>(primitive) || (ruler && (ruler->reach > 0.0 || ruler->major_reach > 0.0 || ruler->minor_reach > 0.0));
    });
    rows.nearby = rows.tracks_pointer ? std::vector<std::uint32_t>{} : every | where(nears);
    return rows;
}

}

// --- [FACTS]

namespace {

template <typename Row>
constexpr auto words_of(const Row& row) noexcept {
    return std::bit_cast<std::array<std::uint64_t, sizeof(Row) / sizeof(std::uint64_t)>>(row);
}

auto drawn_of(const Rows& rows, const Programs& programs, const rhino_part& part) -> std::uint64_t {
    std::uint64_t digest = std::to_underlying(part.frame_kind);
    const Overloaded word{
        [](double value) static { return std::bit_cast<std::uint64_t>(value); },
        [](float value) static -> std::uint64_t { return std::bit_cast<std::uint32_t>(value); },
        [](auto value) static { return static_cast<std::uint64_t>(value); }
    };
    const auto add = [&](auto... values) { digest = std::ranges::fold_left(std::array{word(values)...}, digest, mixed); };
    const auto form = [&](const auto& row) { digest = std::ranges::fold_left(words_of(row), digest, mixed); };
    const auto geometry = [&](std::uint32_t index) { add(rows.geometries[index].content()); };
    const auto rail = [&](const rhino_rail& track) {
        add(track.path.degree,
            track.by_length,
            track.path.flags,
            track.curve.kind,
            track.curve.parameter,
            track.mappings.count,
            track.path.places.count,
            track.path.places.count == 0U ? rows.geometries[track.geometry].content() : 0U);
        std::ranges::for_each(slice(rows.rail_maps, track.mappings), [&](const rhino_rail_map& map) { add(map.curve.kind, map.curve.parameter, map.domain.t0, map.domain.t1); });
    };
    const Scalar_walk walk{rows, [&](const rhino_scalar& scalar) { add(scalar.constant, programs.reads.at(std::bit_cast<std::uint64_t>(scalar.program)).digest); }};
    const auto text = [&](rhino_range range) { add(text_of(rows, range).DataCRC(0U)); };
    const auto label_runs = [&](rhino_range range) {
        std::ranges::for_each(slice(rows.readout_runs, range), [&](const rhino_readout_run& run) {
            add(run.kind, run.field.count);
            text(run.text);
        });
    };
    const auto placements = [&](rhino_range range) {
        std::ranges::for_each(slice(rows.label_places, range), [&](const rhino_label_place& place) { add(place.offset.x, place.offset.y, place.cost, place.horizontal, place.vertical); });
    };
    const auto sources = [&](rhino_range objects, rhino_range detached) {
        std::ranges::for_each(slice(rows.objects, objects), form);
        std::ranges::for_each(slice(rows.inset_geometry, detached), geometry);
    };
    const Overloaded shape_of{
        [&](const rhino_geometry_primitive& shape) {
            add(shape.display, shape.pattern, shape.lighting, shape.gloss, shape.feature_angle);
            geometry(shape.geometry);
            text(shape.texture);
        },
        [](const rhino_place&) static {},
        [&](const rhino_picture& shape) { add(shape.projection); },
        [&](const rhino_sector& shape) {
            form(shape.plane);
            add(shape.start_arrow, shape.end_arrow);
        },
        [&](const rhino_path& shape) { add(shape.curve.degree, shape.curve.flags, shape.start_arrow, shape.end_arrow, shape.screen_rectangle, shape.curve.places.count, shape.samples.count); },
        [&](const rhino_ruler& shape) {
            form(shape.plane);
            form(shape.across);
            add(shape.flags,
                shape.spacing,
                shape.tick_spacing,
                shape.major,
                shape.medium,
                shape.minor,
                shape.reach,
                shape.length,
                shape.strength,
                shape.minor_width,
                shape.major_reach,
                shape.minor_reach);
            rail(rows.rails[shape.rail]);
            std::ranges::for_each(slice(rows.graduations, shape.graduations), [&](const rhino_graduation& stop) { add(stop.step, stop.marks.count); });
        },
        [&](const values::One_of<rhino_shape, rhino_uuid> auto& shape) { form(shape); },
        [&](const rhino_label& shape) {
            add(shape.leads, shape.priority, shape.most);
            placements(shape.places);
            label_runs(shape.readout);
            std::ranges::for_each(slice(rows.rails, shape.rail), rail);
        },
        [&](const rhino_image& shape) { add(shape.image.pool, shape.image.index, shape.image.generation); },
        [&](const rhino_field& shape) {
            form(shape.plane);
            add(shape.left, shape.bottom, shape.right, shape.top, std::bit_cast<std::uintptr_t>(shape.program));
        },
        [&](const rhino_burst& shape) { add(shape.seed, shape.span, shape.count); },
        [&](const rhino_inset& shape) {
            add(shape.flags, shape.filter, shape.sample.x, shape.sample.y, std::bit_cast<std::uintptr_t>(shape.texture), shape.image.pool, shape.image.index, shape.image.generation);
            form(shape.viewport);
            form(shape.mode);
            placements(shape.places);
            add(shape.clip != 0U, shape.clip == 0U ? 0U : rows.geometries[shape.clip - 1U].content());
            sources(shape.objects, shape.geometry);
            std::ranges::for_each(slice(rows.inset_layers, shape.layers), [&](const rhino_inset_layer& layer) {
                form(layer.mode);
                add(layer.ink.argb);
                sources(layer.objects, layer.geometry);
            });
        }
    };
    form(part.frame);
    form(part.viewport);
    const auto motions = slice(rows.motions, part.motions);
    walk(part.origin, part.repeat, part.repeat_offset, part.repeat_rotation, motions);
    std::ranges::for_each(motions, [&](const rhino_motion& motion) {
        form(motion.plane);
        add(motion.kind, motion.axes, motion.flags, motion.components.count);
        std::ranges::for_each(indices_of(motion.components), [&](std::uint32_t index) {
            const auto id = rows.components[index].id;
            add(id != 0U, id == 0U ? index : id);
        });
        std::ranges::for_each(rail_of(rows, motion), rail);
    });
    std::ranges::for_each(slice(rows.primitives, part.primitives), [&](const Primitive& primitive) {
        add(primitive.shape.index(), primitive.hatch_pitch, primitive.hatch_angle);
        primitive.shape.visit(shape_of);
        std::ranges::for_each(slice(rows.gradients, primitive.fill), [&](const rhino_gradient& gradient) {
            add(gradient.type, gradient.stops.count);
            std::ranges::for_each(slice(rows.stops, gradient.stops), [&](const rhino_stop& stop) { add(stop.color.argb); });
        });
        walk(primitive);
    });
    return digest;
}

auto facts_of(const Rows& rows, const Programs& programs, std::uint32_t index, std::vector<std::uint32_t> reads) -> Part_facts {
    const rhino_part& part = rows.parts[index];
    const rhino_input& input = part.input;
    const rhino_range chosen = input.kind == rhino_input_kind_choose ? rhino_range{.first = input.component, .count = 1U} : rhino_range{};
    std::flat_set<std::uint32_t> writes{std::from_range, indices_of(chosen)};
    writes.insert_range(components_of(drag_motions(rows, index)));
    writes.insert_range(components_of(slice(rows.joins, input.kind == rhino_input_kind_enclose ? input.joins : rhino_range{})));
    const bool locked = std::ranges::any_of(writes, [&rows](std::uint32_t component) { return is_locked(rows, component); });
    writes.insert_range(components_of(drag_slice(rows, index, rows.joins, &rhino_drag::joins)));
    writes.insert_range(drag_of(rows, index).transform([](const rhino_drag& drag) { return indices_of(drag.pressure); }).value_or(indices_of(rhino_range{})));
    Part_facts facts{
        .reads = std::move(reads),
        .writes = std::move(writes).extract(),
        .drawn = drawn_of(rows, programs, part),
        .locked = locked,
        .responsive = input.kind != rhino_input_kind_passive || part.step.count != 0U || part.scroll.count != 0U || part.tooltip.count != 0U || part.secondary.count != 0U
    };
    std::ranges::for_each(indices_of(part.primitives), [&](std::uint32_t at) {
        const auto& primitive = rows.primitives[at];
        const bool point = is_shape<rhino_place>(primitive);
        (point ? facts.points : facts.strokes).push_back(at);
        facts.repeated.append_range(!point && !is_shape<rhino_label, rhino_ruler, rhino_picture>(primitive) ? std::optional{at} : std::nullopt);
        facts.field = facts.field || is_shape<rhino_field>(primitive);
        facts.picture = facts.picture || is_shape<rhino_picture>(primitive);
    });
    return facts;
}

}

// --- [PREPARATION]

namespace {

auto own_primitives(Rows rows) -> std::expected<Rows, Refusal> {
    const auto unowned = static_cast<std::uint32_t>(rows.parts.size());
    rows.owners.assign(rows.primitives.size(), unowned);
    return each(indices_of(rows.parts), [&](std::uint32_t part) {
        return each(indices_of(rows.parts[part].primitives), [&](std::uint32_t at) {
            return values::require(std::exchange(rows.owners[at], part) == unowned, values::Rhino_error::invalid).transform_error(refused_in(rhino_display_pool_primitives, at));
        });
    }).and_then([&] {
        const auto missing = std::ranges::find(rows.owners, unowned);
        return values::require(missing == rows.owners.end(), values::Rhino_error::invalid)
            .transform_error(refused_in(rhino_display_pool_primitives, static_cast<std::uint32_t>(missing - rows.owners.begin())))
            .transform([&] { return std::move(rows); });
    });
}

auto order_parts(Rows rows, const Programs& programs) -> std::expected<Rows, Refusal> {
    const auto parts = rows.parts | std::views::transform(std::bind_front(part_reads, std::cref(rows), std::cref(programs))) | std::ranges::to<std::vector>();
    const auto primitives = rows.primitives | std::views::transform([&](const Primitive& primitive) { return reads_in(rows, programs, primitive); }) | std::ranges::to<std::vector>();
    const auto sighting = std::ranges::find_if(parts, [](const Part_reads& part) static { return part.frame.sights; });
    return values::require(sighting == parts.end(), values::Rhino_error::invalid)
        .transform_error(refused_in(rhino_display_pool_parts, static_cast<std::uint32_t>(std::ranges::distance(parts.begin(), sighting))))
        .and_then([&] { return order_of(parts); })
        .transform([&](std::vector<std::uint32_t> order) {
            auto reads = reads_of(rows, parts, primitives, order);
            rows.facts =
                std::views::zip_transform(
                    [&](std::uint32_t index, std::vector<std::uint32_t> read) { return facts_of(rows, programs, index, std::move(read)); }, indices_of(rows.parts), reads | std::views::as_rvalue)
                | std::ranges::to<std::vector>();
            std::optional<std::uint32_t> menu;
            std::ranges::for_each(indices_of(rows.parts), [&](std::uint32_t part) {
                const auto& row = rows.parts[part];
                rows.facts[row.group].members.push_back(part);
                menu = menu_backdrop(row) ? std::optional{part} : magic_enum::enum_flags_test(row.flags, rhino_part_flags_menu) ? menu : std::nullopt;
                rows.facts[part].menu = menu;
            });
            return with_refreshes(std::move(rows), programs, parts, primitives, std::move(order));
        });
}

}

auto prepare_list_parts(Rows rows) -> std::expected<Rows, Refusal> {
    return own_primitives(std::move(rows)).and_then([](Rows owned) { return measure_programs(owned).and_then([&](const Programs& programs) { return order_parts(std::move(owned), programs); }); });
}

}
