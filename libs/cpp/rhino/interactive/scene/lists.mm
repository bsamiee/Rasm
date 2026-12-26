#include "rhino/interactive/lists.h"

#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cstdint>
#include <expected>
#include <flat_set>
#include <functional>
#include <iterator>
#include <list>
#include <memory>
#include <optional>
#include <ranges>
#include <tuple>
#include <utility>
#include <vector>

#include "rhino/interactive/gestures/solvers.hpp"
#include "rhino/interactive/hosts/attachments.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/callbacks.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.h"
#include "rhino/values/identities.h"
#include "rhino/values/registrations.hpp"
#include "rhino/viewport/displays.hpp"
#include "rhino/viewport/views.hpp"

namespace rhino::interactive::scene {

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto host_handles(const Scene& state, rhino_handle list) -> std::vector<rhino_handle> {
    return hosts_of(state, list) | std::views::keys | std::ranges::to<std::vector>();
}

// --- [COMPARISON]

auto alike(const rhino_motion& left, const rhino_motion& right) -> bool { return left.kind == right.kind && left.axes == right.axes && identical(left.components, right.components); }

auto same_scalar(const Rows& prior, const rhino_scalar& from, const Rows& next, const rhino_scalar& to) -> bool {
    return identical(from.constant, to.constant) && same_program(prior, from.program, next, to.program);
}

auto same_scalars(const Rows& prior, rhino_range from, const Rows& next, rhino_range to) -> bool {
    return std::ranges::equal(slice(prior.scalars, from), slice(next.scalars, to), [&](const rhino_scalar& left, const rhino_scalar& right) { return same_scalar(prior, left, next, right); });
}

auto same_place(const Rows& prior, const rhino_place& from, const Rows& next, const rhino_place& to) -> bool {
    return same_scalar(prior, from.x, next, to.x) && same_scalar(prior, from.y, next, to.y) && same_scalar(prior, from.z, next, to.z);
}

auto same_group(const Rows& prior, std::uint32_t from, const Rows& next, std::uint32_t to) -> bool {
    const auto first = prior.parts[from].group;
    const auto second = next.parts[to].group;
    return (first == from && second == to) || next.part_index(prior.parts[first].id) == second;
}

auto same(const Rows& prior, const rhino_rail& from, const Rows& next, const rhino_rail& to) -> bool {
    return from.degree == to.degree && from.flags == to.flags && from.path_flags == to.path_flags && identical(from.curve, to.curve) && same_scalar(prior, from.from, next, to.from)
           && same_scalar(prior, from.to, next, to.to) && same_scalars(prior, from.places, next, to.places)
           && std::ranges::equal(slice(prior.rail_maps, from.mappings),
               slice(next.rail_maps, to.mappings),
               [&](const rhino_rail_map& before, const rhino_rail_map& after) {
                   return identical(before.curve, after.curve) && identical(before.domain, after.domain) && same_scalar(prior, before.from, next, after.from)
                          && same_scalar(prior, before.to, next, after.to);
               })
           && (from.places.count != 0U || prior.geometries[from.geometry] == next.geometries[to.geometry]);
}

auto same(const Rows& prior, const rhino_motion& from, const Rows& next, const rhino_motion& to) -> bool {
    return alike(from, to) && from.flags == to.flags && identical(from.plane, to.plane) && same_place(prior, from.origin, next, to.origin) && same_scalars(prior, from.spans, next, to.spans)
           && (!rides(from) || same(prior, prior.rails[from.rail], next, next.rails[to.rail]));
}

auto same_component(const rhino_component& before, const rhino_component& after) -> bool {
    return before.flags == after.flags && before.rest.count == after.rest.count && identical(before.curve, after.curve) && identical(before.range, after.range) && identical(before.soft, after.soft)
           && identical(before.increment, after.increment) && identical(before.origin, after.origin) && identical(before.whole, after.whole);
}

auto same_constraint(const Rows& prior, const rhino_constraint& from, const Rows& next, const rhino_constraint& to) -> bool {
    const auto same_shape = [&] {
        switch (from.kind) {
        case rhino_constraint_kind_none:
        case rhino_constraint_kind_construction_plane:
        case rhino_constraint_kind_target_plane:
            return true;
        case rhino_constraint_kind_line:
            return identical(from.data.line, to.data.line);
        case rhino_constraint_kind_arc:
            return identical(from.data.arc, to.data.arc);
        case rhino_constraint_kind_circle:
            return identical(from.data.circle, to.data.circle);
        case rhino_constraint_kind_plane:
        case rhino_constraint_kind_virtual_plane:
            return identical(from.data.plane, to.data.plane);
        case rhino_constraint_kind_sphere:
            return identical(from.data.sphere, to.data.sphere);
        case rhino_constraint_kind_cylinder:
            return identical(from.data.cylinder, to.data.cylinder);
        case rhino_constraint_kind_geometry:
            return prior.geometries[from.data.geometry] == next.geometries[to.data.geometry] && identical(from.offset, to.offset) && from.wire_density == to.wire_density && from.face == to.face;
        }
        __builtin_verbose_trap("scene", "constraint outside rhino_constraint_kind");
    };
    return from.kind == to.kind && same_shape();
}

auto same_input(const Rows& prior, std::uint32_t from, const Rows& next, std::uint32_t to) -> bool {
    const auto& first = prior.parts[from];
    const auto& second = next.parts[to];
    const auto scalar = [&](const rhino_scalar& left, const rhino_scalar& right) { return same_scalar(prior, left, next, right); };
    const auto scalars = [&](rhino_range left, rhino_range right) { return same_scalars(prior, left, next, right); };
    const auto motions = [&](rhino_range left, rhino_range right) {
        return std::ranges::equal(slice(prior.motions, left), slice(next.motions, right), [&](const rhino_motion& before, const rhino_motion& after) { return same(prior, before, next, after); });
    };
    const auto joins = [&](rhino_range left, rhino_range right) {
        return std::ranges::equal(slice(prior.joins, left), slice(next.joins, right), [&](const rhino_join& before, const rhino_join& after) {
            return before.component == after.component && scalar(before.when, after.when);
        });
    };
    const auto dragged = [&](const rhino_drag& left, const rhino_drag& right) {
        const auto same_object = [](const rhino_object& object, const rhino_object& other) static { return object.document == other.document && identical(object.id, other.id); };
        const auto snap = [&](const rhino_snap_curve& before, const rhino_snap_curve& after) {
            return before.extent == after.extent && before.flags == after.flags && before.inference == after.inference && same(prior, prior.rails[before.rail], next, next.rails[after.rail]);
        };
        return left.flags == right.flags && left.elevator == right.elevator && key_of(left.pressure) == key_of(right.pressure) && identical(left.draw_bounds, right.draw_bounds)
               && same_object(left.base_object.object, right.base_object.object) && identical(left.base_object.component, right.base_object.component) && same_object(left.excluded, right.excluded)
               && same_constraint(prior, left.constraint, next, right.constraint) && scalars(left.base, right.base) && scalars(left.distance, right.distance)
               && scalars(left.snap_points, right.snap_points) && scalars(left.construction_points, right.construction_points) && motions(left.motions, right.motions) && joins(left.joins, right.joins)
               && std::ranges::equal(slice(prior.snap_curves, left.snap_curves), slice(next.snap_curves, right.snap_curves), snap)
               && std::ranges::equal(slice(prior.objects, left.previews), slice(next.objects, right.previews));
    };
    const auto& left = first.input;
    const auto& right = second.input;
    const auto compatible = [&] {
        switch (left.kind) {
        case rhino_input_kind_passive:
        case rhino_input_kind_press:
            return true;
        case rhino_input_kind_choose:
            return left.component == right.component && identical(left.choice, right.choice);
        case rhino_input_kind_hold:
            return dragged(prior.drags[left.drag], next.drags[right.drag]) && motions(first.motions, second.motions) && first.frame_kind == second.frame_kind && identical(first.frame, second.frame)
                   && same_place(prior, first.origin, next, second.origin) && same_place(prior, first.repeat_offset, next, second.repeat_offset) && scalar(first.repeat, second.repeat)
                   && scalar(first.repeat_rotation, second.repeat_rotation);
        case rhino_input_kind_enclose:
            return joins(left.joins, right.joins) && scalars(left.places, right.places);
        case rhino_input_kind_carry:
            return left.onto == right.onto;
        }
        __builtin_verbose_trap("scene", "input outside rhino_input_kind");
    };
    const bool same_flags = ((first.flags ^ second.flags) & ~std::to_underlying(rhino_part_flags_output)) == 0U;
    return left.kind == right.kind && same_flags && identical(first.viewport, second.viewport) && same_group(prior, from, next, to) && key_of(first.step) == key_of(second.step)
           && key_of(first.scroll) == key_of(second.scroll) && first.click.count == second.click.count && first.secondary.count == second.secondary.count && compatible();
}

}

auto same(const Rows& rows, const rhino_motion& left, const rhino_motion& right) -> bool { return same(rows, left, rows, right); }

auto same(const Rows& rows, const rhino_rail& from, const rhino_rail& to) -> bool { return same(rows, from, rows, to); }

// --- [REDEFINITION]

namespace {

auto keeps(const List& live, const Rows& next) -> bool {
    const Rows& shown = *live.rows;
    const auto component = [&](std::uint32_t held) {
        const rhino_component& before = shown.components[held];
        const auto compatible = [&](std::uint32_t to) {
            const rhino_component& after = next.components[to];
            const rhino_format& previous = shown.formats[before.format];
            const rhino_format& current = next.formats[after.format];
            return to == held && same_component(before, after) && previous.kind == current.kind && previous.dimension == current.dimension && previous.angle == current.angle
                   && identical(previous.factor, current.factor) && same_scalars(shown, before.rest, next, after.rest)
                   && std::ranges::equal(slice(shown.landmarks, before.landmarks), slice(next.landmarks, after.landmarks), identical<double>, &rhino_landmark::at, &rhino_landmark::at);
        };
        return next.component_index(before.id).transform(compatible).value_or(false);
    };
    const auto part = [&](std::uint32_t held) {
        const rhino_part& before = shown.parts[held];
        const auto& written = shown.facts[held].writes;
        return next.part_index(before.id)
            .transform([&](std::uint32_t to) {
                return same_input(shown, held, next, to) && written == next.facts[to].writes
                       && std::ranges::all_of(std::views::concat(std::span{written}, indices_of(before.step), indices_of(before.scroll)), component);
            })
            .value_or(false);
    };
    const auto edit = live.editing.lock();
    const auto pressed = live.interaction.held();
    const bool same_columns = live.values.size() == next.values.size();
    const bool kept = !edit
                      || (same_columns && std::ranges::all_of(edit->parts, part) && std::ranges::all_of(edit->components, component)
                          && std::ranges::equal(shown.components, next.components, {}, &rhino_component::id, &rhino_component::id));
    const bool captured = edit || pressed;
    constexpr auto admission = rhino_presence_flags_hidden | rhino_presence_flags_disabled;
    return live.read_depth() == 0U && (!captured || (shown.presence & admission) == (next.presence & admission)) && kept && (!pressed || (edit && edit->parts.contains(*pressed)) || part(*pressed));
}

auto successor_of(const List& live, const std::shared_ptr<const Rows>& rows) -> List_snapshot {
    const Rows& prior = *live.rows;
    const auto edit = live.editing.lock();
    const bool keyframed = magic_enum::enum_flags_test(rows->presence, rhino_presence_flags_keyframed);
    const auto value_of = [&](const rhino_component& component, double given) {
        return prior.component_index(component.id)
            .transform([&](std::uint32_t index) {
                const Value& shown = live.values[index];
                const bool writes = edit && edit->components.contains(index);
                Value next = writes || (!keyframed && identical(shown.requested, given) && same_component(prior.components[index], component)) ? shown : Value{}.rested(given);
                next.initial = writes ? shown.initial : given;
                return shown.external ? shown.accepted(given) : next;
            })
            .value_or(Value{}.rested(given));
    };
    auto values = std::views::zip_transform(value_of, rows->components, rows->values) | std::ranges::to<std::vector>();
    std::vector<Change> changes(rows->parts.size());
    std::vector<Mark_state> marked(rows->parts.size());
    std::ranges::for_each(indices_of(rows->parts), [&](std::uint32_t part) {
        std::ranges::for_each(prior.part_index(rows->parts[part].id), [&](std::uint32_t from) {
            marked[part] = live.marked[from];
            changes[part] = same_group(prior, from, *rows, part) ? live.changes[from] : Change{};
        });
    });
    const double longest = rows->longest_transition;
    const auto latest = [](std::ranges::input_range auto times) static { return std::ranges::fold_left(times, Clock::time_point{}, std::ranges::max); };
    const auto settled = std::max(latest(values | std::views::transform([longest](const Value& value) { return Clock::after(value.changed, std::max(longest, value.duration)); })),
        latest(changes | std::views::transform([longest](const Change& change) { return Clock::after(change.at, longest); })));
    return {
        .rows = rows,
        .values = std::move(values),
        .changes = std::move(changes),
        .marked = std::move(marked),
        .revision = live.revision + 1U,
        .defined = live.defined + 1U,
        .settled = settled,
        .interaction = live.interaction
    };
}

auto departure_of(const List& live, const Rows& next, Clock::time_point now) -> std::optional<Departure> {
    const bool drawn = std::ranges::any_of(live.evaluations, [](const Evaluation& held) static { return static_cast<bool>(held.published); });
    const auto departed = [&] -> std::optional<Departure> {
        const Rows& shown = *live.rows;
        auto anonymous = indices_of(next.parts) | std::views::filter([&](std::uint32_t part) { return next.parts[part].id == 0U; }) | std::views::transform([&](std::uint32_t part) {
            return next.facts[part].drawn;
        }) | std::ranges::to<std::flat_multiset<std::uint64_t>>();
        const auto stays = [&](std::uint32_t part) {
            const auto id = shown.parts[part].id;
            const auto digest = shown.facts[part].drawn;
            const auto match = [&] {
                const auto found = anonymous.find(digest);
                const auto prior = found != anonymous.end() ? std::optional{found} : std::nullopt;
                std::ranges::for_each(prior, [&](const auto& one) { anonymous.erase(one); });
                return prior.has_value();
            };
            return id == 0U ? match() : next.part_index(id).transform([&](std::uint32_t to) { return next.facts[to].drawn == digest; }).value_or(false);
        };
        double longest{};
        std::vector<std::uint32_t> parts;
        std::ranges::for_each(indices_of(shown.parts), [&](std::uint32_t part) {
            const auto leave = [&] { return std::ranges::max(themes_of(shown, shown.parts[part]) | std::views::transform([&](const rhino_style& style) { return spans_of(shown, style).leave; })); };
            const double seconds = stays(part) ? 0.0 : leave();
            parts.append_range(seconds > 0.0 ? std::optional{part} : std::nullopt);
            longest = std::max(longest, seconds);
        });
        return parts.empty() ? std::nullopt : std::optional{Departure{.evaluations = {}, .parts = std::move(parts), .until = Clock::after(now, longest)}};
    };
    return drawn ? departed() : std::nullopt;
}

auto notify_redefinition(List& list, Clock::time_point now, bool observed = false) -> void {
    values::contain([&] {
        const auto generation = list.defined;
        const auto state = lock_scene(list.state);
        const auto current = [&] { return state && list.current(generation) && list.registration.active() && state->lists.find(list.handle); };
        const bool observing = observed || magic_enum::enum_flags_test(list.rows->presence, rhino_presence_flags_observe);
        const auto retire = [&](rhino_display_event_kind kind, std::optional<std::uint32_t>& part, unsigned int& serial) -> std::optional<gestures::Event> {
            const auto review = [&] -> std::optional<gestures::Event> {
                const auto view = values::borrowed<const CRhinoViewport>(CRhinoViewport::FromRuntimeSerialNumber(serial));
                const auto last = std::ranges::find(list.evaluations, serial, &Evaluation::viewport);
                const auto eligible = [&] {
                    const auto& row = list.rows->parts[*part];
                    const auto shown = [&] {
                        const auto sample = shown_in(list, *view, now);
                        return sample && evaluate(Reader{list, *sample, *part}, row.shown) > 0.0;
                    };
                    const bool same_view = last == list.evaluations.end() || (last->view.id == view->ViewportId() && last->view.document == view->DocumentRuntimeSerialNumber());
                    return list.rows->facts[*part].responsive && (kind != rhino_display_event_kind_focused || row.input.kind != rhino_input_kind_passive) && !list.marked[*part].hidden
                           && !is_disabled(list, *part) && same_view && belongs_to(row, view->ViewportId())
                           && magic_enum::enum_flags_test(presentation(list, *view).flags, rhino_display_presentation_flags_live)
                           && (row.shown.program.count == 0U ? row.shown.constant > 0.0 : shown());
                };
                const auto release = [&] -> std::optional<gestures::Event> {
                    part.reset();
                    serial = 0U;
                    list.measurements.clear();
                    return !observing                       ? std::nullopt
                           : last == list.evaluations.end() ? std::optional{gestures::Event::in(kind, view)}
                                                            : std::optional{gestures::Event{.object = {.document = last->view.document, .id = {}}, .kind = kind, .viewport = last->view.id}};
                };
                return part && view && values::contain(false, eligible) ? std::nullopt : release();
            };
            return part || serial != 0U ? list.read(now, review) : std::nullopt;
        };
        auto& interaction = list.interaction;
        const auto hover = retire(rhino_display_event_kind_hovered, interaction.hovered, interaction.hover_viewport);
        const auto focus = retire(rhino_display_event_kind_focused, interaction.focused, interaction.focus_viewport);
        const auto due = [&](const std::optional<gestures::Event>& event [[clang::lifetimebound]], const std::optional<std::uint32_t>& part) {
            return event && !part && current() ? std::optional<const gestures::Event&>{*event} : std::nullopt;
        };
        const auto standing = [&] { return values::require(current(), values::Rhino_error::mismatched); };
        const auto notify = [&list](const gestures::Event& event) { gestures::notify(list, event); };
        return standing()
            .transform([&] {
                notify({.kind = rhino_display_event_kind_adopted, .definition = generation});
                std::ranges::for_each(due(hover, interaction.hovered), notify);
                std::ranges::for_each(due(focus, interaction.focused), notify);
            })
            .and_then(standing)
            .transform([&] { return host_handles(*state, list.handle); })
            .and_then([&](const std::vector<rhino_handle>& attached) {
                std::ranges::for_each(attached | std::views::take_while([&](rhino_handle) { return current(); }), [&](rhino_handle handle) {
                    return state->hosts.copy(handle).transform([now](const std::shared_ptr<Host>& host) { host->redefined(now); });
                });
                return values::require(!attached.empty() && current(), values::Rhino_error::missing);
            })
            .transform([&list] { redraw(list); });
    });
}

auto adopt(List& list, List_snapshot next, Clock::time_point now) -> void {
    const Rows& rows = *next.rows;
    const Rows& prior = *list.rows;
    auto edit = list.editing.lock();
    const auto mapped = [&](std::uint32_t part) { return rows.part_index(prior.parts[part].id); };
    next.interaction.hovered = list.interaction.hovered.and_then(mapped);
    next.interaction.focused = list.interaction.focused.and_then(mapped);
    next.interaction.pressed = next.interaction.pressed.and_then(
        [&](const Press& held) { return mapped(held.part).transform([&](std::uint32_t part) { return Press{.part = part, .faulted = held.faulted, .hold = held.hold}; }); });
    auto parts = edit ? edit->parts | std::views::transform(mapped) | std::views::join | std::ranges::to<std::flat_multiset<std::uint32_t>>() : std::flat_multiset<std::uint32_t>{};
    const bool hidden = magic_enum::enum_flags_test(rows.presence, rhino_presence_flags_hidden);
    auto departure = hidden ? std::nullopt : departure_of(list, rows, now);
    std::ranges::for_each(indices_of(rows.primitives), [&](std::uint32_t primitive) {
        std::ranges::for_each(as<rhino_burst>(rows.primitives[primitive]), [&](const rhino_burst& burst) {
            const auto owner = rows.owners[primitive];
            const auto started = list.rows->part_index(rows.parts[owner].id).and_then([&](std::uint32_t previous) -> std::optional<Clock::time_point> {
                const auto found = list.bursts.find({previous, burst.seed});
                return found == list.bursts.end() ? std::nullopt : std::optional{found->second};
            });
            const auto start = started.value_or(now);
            next.bursts.try_emplace(std::array{owner, burst.seed}, start);
            next.settled = std::max(next.settled, Clock::after(start, burst.span));
        });
    });
    const auto continuing = [&](std::uint32_t part) {
        return mapped(part).and_then([&](std::uint32_t to) { return same_group(prior, part, rows, to) && prior.facts[part].drawn == rows.facts[to].drawn ? std::optional{to} : std::nullopt; });
    };
    const auto choice = [&](const auto& held) -> std::optional<std::pair<Candidate_key, std::uint32_t>> {
        const auto& [key, option] = held;
        return continuing(key.part).and_then([&](std::uint32_t to) -> std::optional<std::pair<Candidate_key, std::uint32_t>> {
            const auto previous = prior.parts[key.part].primitives;
            const auto current = rows.parts[to].primitives;
            const bool readout = key.claim == Claim::readout;
            const auto primitive = readout ? key.primitive : current.first + (key.primitive - previous.first);
            return readout || (contains(previous, key.primitive) && contains(current, primitive))
                       ? std::optional{std::pair{Candidate_key{.claim = key.claim, .part = to, .primitive = primitive, .run = key.run}, option}}
                       : std::nullopt;
        });
    };
    const auto pair = [&](const std::array<std::uint32_t, 2>& place) {
        return mapped(place.front()).and_then([&](std::uint32_t first) { return mapped(place.back()).transform([&](std::uint32_t last) { return std::array{first, last}; }); });
    };
    const auto unchanged = [&](std::uint32_t primitive) {
        const auto part = prior.owners[primitive];
        return continuing(part)
            .transform([&](std::uint32_t to) { return rows.parts[to].primitives.first == prior.parts[part].primitives.first && contains(rows.parts[to].primitives, primitive); })
            .value_or(false);
    };
    decltype(list.evaluations) entering;
    const auto published = [](const auto& position) static { return static_cast<bool>(position->published); };
    std::vector<std::tuple<std::list<Evaluation>::iterator, std::list<Evaluation>::iterator, std::shared_ptr<const List_snapshot>>> prepared;
    std::ranges::for_each(std::views::iota(list.evaluations.begin(), list.evaluations.end()) | std::views::filter(published), [&](auto position) {
        const Evaluation& held = *position;
        Evaluation& warm = entering.emplace_back();
        warm.viewport = held.viewport;
        warm.view.document = held.view.document;
        warm.view.id = held.view.id;
        const auto prior_choices = held.choices();
        std::ranges::for_each(prior_choices | std::views::transform(choice) | std::views::join, [&](const auto& picked) { warm.chosen.insert(picked); });
        std::ranges::for_each(held.taken | std::views::transform(pair) | std::views::join | std::views::filter([&](const auto& place) { return rows.places.contains(place); }),
            [&](const auto& place) { warm.taken.insert(place); });
        const auto left = [&] {
            List_snapshot frozen = *held.published;
            frozen.left = now;
            return std::make_shared<const List_snapshot>(std::move(frozen));
        };
        prepared.emplace_back(position, std::prev(entering.end()), departure ? left() : nullptr);
    });
    list.departures.reserve(list.departures.size() + static_cast<std::size_t>(departure.has_value()));
    std::erase_if(list.departures, [now, hidden](const Departure& held) { return hidden || held.until <= now; });
    std::ranges::for_each(prepared, [&](auto& saved) {
        auto& [position, warm, left] = saved;
        Evaluation& held = *position;
        held.bounds.reset();
        held.apertures.clear();
        held.prepared.reset();
        held.published = std::move(left);
        const auto retire = [&] { departure->evaluations.splice(departure->evaluations.end(), list.evaluations, position); };
        const auto reuse = [&] {
            held.frame.reset();
            held.chosen.swap(warm->chosen);
            held.taken.swap(warm->taken);
            held.candidates.clear();
            std::ranges::for_each(indices_of(held.built) | std::views::filter(std::not_fn(unchanged)), [&](std::uint32_t primitive) { held.built[primitive] = {}; });
            entering.splice(entering.erase(warm), list.evaluations, position);
        };
        departure ? retire() : reuse();
    });
    list.evaluations.swap(entering);
    std::ranges::for_each(departure, [&](Departure& held) { list.departures.push_back(std::move(held)); });
    list.measurements.clear();
    const bool observed = magic_enum::enum_flags_test(prior.presence, rhino_presence_flags_observe);
    std::ranges::for_each(values::borrowed(edit.get()), [&](Active_edit& active) { active.parts.swap(parts); });
    edit.reset();
    list.pending.reset();
    static_cast<List_snapshot&>(list) = std::move(next);
    notify_redefinition(list, now, observed);
}

}

auto settle(List& list, Clock::time_point now) -> void {
    const auto next = list.pending;
    auto successor = next && keeps(list, *next) ? std::optional{successor_of(list, next)} : std::nullopt;
    std::ranges::for_each(successor, [&list, now](List_snapshot& snapshot) { adopt(list, std::move(snapshot), now); });
}

auto define(List& list, Rows rows, Clock::time_point now) -> void {
    auto next = std::make_shared<const Rows>(std::move(rows));
    const auto defer = [&] { list.pending = std::move(next); };
    keeps(list, *next) ? adopt(list, successor_of(list, next), now) : defer();
}

// --- [EVALUATION_CACHE]

auto List::evaluation(unsigned int serial, bool full) & [[clang::lifetimebound]] -> std::optional<Evaluation&> {
    const auto found = std::ranges::find_last_if(evaluations,
        [this, serial, full](const Evaluation& held) { return held.viewport == serial && held.complete == full && (serial == 0U || full || (held.published && held.published->defined == defined)); });
    return found.empty() ? std::nullopt : std::optional<Evaluation&>{found.front()};
}

auto List::discard_pipeline_evaluations(unsigned int serial) -> void {
    const auto discard = [serial](const Evaluation& evaluation) { return evaluation.frame && evaluation.frame->pipeline == serial; };
    const auto remove = [&] {
        std::erase_if(evaluations, discard);
        std::erase_if(measurements, discard);
        std::ranges::for_each(departures, [&](Departure& departure) { std::erase_if(departure.evaluations, discard); });
        std::erase_if(departures, [](const Departure& departure) static { return departure.evaluations.empty(); });
    };
    read_depth() == 0U ? remove() : readers.retired_pipelines_.push_back(serial);
}

auto List::finish_read(Clock::time_point now) noexcept -> void {
    const auto conclude = [&] {
        nested_evaluations.clear();
        std::ranges::for_each(std::exchange(readers.retired_pipelines_, {}), [this](unsigned int serial) { discard_pipeline_evaluations(serial); });
        const auto adopt_pending = [owner = state, key = handle, now, clock = Clock::now] {
            const auto dispatched = std::invoke(clock);
            const values::Protected_region region;
            std::ranges::for_each(access_of(owner, key), [&](const List_access& target) {
                target.list->readers.adoption_queued_ = false;
                settle(*target.list, std::max(now, dispatched));
            });
        };
        return pending && !readers.adoption_queued_ ? std::optional{adopt_pending} : std::nullopt;
    };
    const auto due = --readers.depth_ == 0U ? conclude() : std::nullopt;
    std::ranges::for_each(due, [this](const auto& work) {
        values::contain([&] {
            values::post(work);
            readers.adoption_queued_ = true;
        });
    });
}

// --- [REDRAWS]

namespace {

auto redraw_views(const auto& request) -> void {
    CRhinoViewIterator views{CRhinoDoc::NullRuntimeSerialNumber};
    while (auto* const view = views.Next()) {
        std::ranges::for_each(request(*view), [view](unsigned int mode) { view->Redraw(mode); });
    }
}

auto view_hint(const CRhinoView& view, const auto& request) -> std::optional<unsigned int> {
    const auto main = request(view.Viewport());
    return values::borrowed(CRhinoPageView::FromRuntimeSerialNumber(view.RuntimeSerialNumber()))
        .and_then([&](const CRhinoPageView& page) {
            ON_SimpleArray<CRhinoDetailViewObject*> details;
            page.GetDetailViewObjects(details);
            return std::ranges::fold_left_first(
                details | std::views::transform([&](const CRhinoDetailViewObject* detail) { return request(detail->Viewport()); }) | std::views::join, std::ranges::min);
        })
        .transform([main](unsigned int detail) { return std::min(detail, main.value_or(detail)); })
        .or_else([main] { return main; });
}

auto drawn_on(const Evaluation& held, const CRhinoViewport& port) -> bool {
    return !held.complete && held.viewport == port.RuntimeSerialNumber() && held.view.id == port.ViewportId() && held.view.document == port.DocumentRuntimeSerialNumber()
           && (!held.apertures.empty() || std::ranges::any_of(held.placements, &Placement::visible));
}

}

auto redraw_hint(const Scene& state, const List& list, const CRhinoViewport& view) -> std::optional<unsigned int> {
    const auto shows = [&view](const auto& host) { return host->shows(view); };
    const auto overlaid = [](const auto& host) static { return host->overlaid(); };
    const auto drawn = std::bind_back(drawn_on, std::cref(view));
    const bool departing = std::ranges::any_of(list.departures | std::views::transform(&Departure::evaluations) | std::views::join, drawn)
                           || std::ranges::any_of(list.evaluations | std::views::filter([](const Evaluation& held) static { return !held.frame; }), drawn);
    const auto targeted = [&](const rhino_part& part) { return belongs_to(part, view.ViewportId()); };
    const bool authored = !magic_enum::enum_flags_test(list.rows->presence, rhino_presence_flags_hidden) && std::ranges::any_of(list.rows->parts, targeted);
    const auto reads_depth = [&](const rhino_part& part) {
        return targeted(part)
               && std::ranges::any_of(themes_of(*list.rows, part.style), [](const rhino_style& style) static { return (style.flags & (rhino_style_flags_visible | rhino_style_flags_xray)) != 0U; });
    };
    const auto attached = [&] {
        return std::ranges::fold_left_first(hosts_of(state, list.handle) | std::views::values | std::views::filter(shows) | std::views::transform(overlaid), std::logical_and{})
            .transform([&](bool overlays) { return overlays && !std::ranges::any_of(list.rows->parts, reads_depth) ? CRhinoView::refresh_display_hint : CRhinoView::regenerate_display_hint; });
    };
    return departing ? std::optional<unsigned int>{CRhinoView::regenerate_display_hint} : authored ? attached() : std::nullopt;
}

auto redraw(const List& list) -> void {
    const auto state = list.state.lock();
    const bool hosted = state && std::ranges::contains(state->hosts.entries() | std::views::values, list.handle, &Host::list);
    const auto hint_of = [&](const CRhinoViewport& port) -> std::optional<unsigned int> {
        const auto drawn = std::bind_back(drawn_on, std::cref(port));
        const auto former = [&] {
            return std::ranges::any_of(list.evaluations, drawn) || std::ranges::any_of(list.departures | std::views::transform(&Departure::evaluations) | std::views::join, drawn);
        };
        return hosted ? redraw_hint(*state, list, port) : former() ? std::optional<unsigned int>{CRhinoView::regenerate_display_hint} : std::nullopt;
    };
    redraw_views([&](const CRhinoView& view) { return view_hint(view, hint_of); });
}

auto redraw(const Host& host) -> void {
    const unsigned int hint = host.overlaid() ? CRhinoView::refresh_display_hint : CRhinoView::regenerate_display_hint;
    const auto shown = [&](const CRhinoViewport& viewport) { return host.attached(viewport) ? std::optional{hint} : std::nullopt; };
    redraw_views([&](const CRhinoView& view) { return view_hint(view, shown); });
}

// --- [LIFETIME]

Host::~Host() = default;

Scene::Scene(std::shared_ptr<viewport::Displays> viewport_state, std::uint32_t list_serial, std::uint32_t host_serial)
    : viewport{std::move(viewport_state)}, lists{list_serial}, hosts{host_serial} {}

auto Scene::open() const noexcept -> bool { return !viewport->closing.stop_requested(); }

// --- [REGISTRATION]

namespace {

auto decode(const Scene& state, const rhino_display_list& spec, std::optional<const Rows&> prior, std::optional<rhino_refused_row&> detail) -> std::expected<Rows, values::Rhino_error> {
    return validate_list_rows(state.viewport->drawings, spec, prior).and_then(prepare_list_parts).transform_error([detail](const Refusal& refusal) {
        std::ranges::for_each(detail, [&](rhino_refused_row& row) { row = {.status = values::status_of(refusal.error), .pool = refusal.pool, .row = refusal.row}; });
        return refusal.error;
    });
}

}

auto lock_scene(const std::weak_ptr<Scene>& display) -> std::shared_ptr<Scene> {
    auto state = display.lock();
    return state && state->open() ? std::move(state) : nullptr;
}

auto access_of(const std::weak_ptr<Scene>& display, rhino_handle list) -> std::optional<List_access> {
    const auto state = lock_scene(display);
    return values::borrowed(state.get()).and_then([&state, list](const Scene& held) {
        return held.lists.find(list).transform([&state](const std::shared_ptr<List>& found) { return std::optional{List_access{.state = state, .list = found}}; }).value_or(std::nullopt);
    });
}

auto add_list(Scene& state, const rhino_display_list& spec, rhino_display_callbacks callbacks, Clock::time_point now, std::optional<rhino_refused_row&> detail)
    -> std::expected<rhino_handle, values::Rhino_error> {
    return decode(state, spec, std::nullopt, detail).and_then([&state, callbacks, now](Rows rows) {
        const auto make = [&](rhino_handle added) {
            auto made = std::make_shared<List>(values::Registration{callbacks, state.viewport->closing}, state.weak_from_this(), added, std::make_shared<const Rows>());
            define(*made, std::move(rows), now);
            return made;
        };
        return hosts::enable_conduit(state)
            .and_then([&] { return values::require(state.open(), values::Rhino_error::missing); })
            .and_then([&] { return state.lists.add(make); })
            .transform([&](rhino_handle added) {
                const auto list = *state.lists.copy(added);
                list->registration.adopt();
                notify_redefinition(*list, now);
                return added;
            });
    });
}

auto define_list(Scene& state, rhino_handle handle, const rhino_display_list& spec, Clock::time_point now, std::optional<rhino_refused_row&> detail) -> std::expected<void, values::Rhino_error> {
    return state.lists.copy(handle).and_then([&](const std::shared_ptr<List>& found) {
        const auto base = found->pending ? found->pending : found->rows;
        return decode(state, spec, *base, detail).transform([&](Rows rows) { define(*found, std::move(rows), now); });
    });
}

// --- [QUERIES]

auto presentation(const List& list, const CRhinoViewport& view) -> rhino_display_presentation {
    const values::Protected_region region;
    const auto state = lock_scene(list.state);
    const bool attached = state && std::ranges::any_of(hosts_of(*state, list.handle) | std::views::values, [&](const auto& host) { return host->attached(view); });
    const bool present = (list.rows->presence & (rhino_presence_flags_hidden | rhino_presence_flags_disabled)) == 0U;
    const bool authored = std::ranges::any_of(list.rows->parts, [&](const rhino_part& part) { return belongs_to(part, view.ViewportId()); });
    const bool live = attached && present && authored && hosted(*state, list.handle, view, &Host::shows);
    return {
        .definition = list.defined,
        .viewport_serial = view.RuntimeSerialNumber(),
        .flags = values::held_flags(std::array{
            values::Row{.encoded = rhino_display_presentation_flags_attached, .decoded = attached},
            values::Row{.encoded = rhino_display_presentation_flags_live, .decoded = live},
            values::Row{.encoded = rhino_display_presentation_flags_staged, .decoded = static_cast<bool>(list.pending)}
        })
    };
}

auto read_list_bounds(Scene& state, rhino_handle handle, Clock::time_point now) -> std::expected<rhino_bounding_box, values::Rhino_error> {
    return state.lists.copy(handle).transform([now](const std::shared_ptr<List>& list) { return std::bit_cast<rhino_bounding_box>(bounds_of(*list, std::nullopt, now)); });
}

auto read_view_bounds(Scene& state, rhino_handle handle, std::uint32_t document, rhino_uuid id, Clock::time_point now) -> std::expected<rhino_bounding_box, values::Rhino_error> {
    return values::build_from(
        [&](const std::shared_ptr<List>& list, const CRhinoViewport& view) {
            const auto pipeline = screen_pipeline_of(view).and_then([&](const CRhinoDisplayPipeline& target) {
                const auto* const source = target.GeometrySource();
                return values::borrowed(source == nullptr || source->RuntimeSerialNumber() == view.DocumentRuntimeSerialNumber() ? &target : nullptr);
            });
            const bool visible = !std::ranges::contains(state.hosts.entries() | std::views::values, handle, &Host::list) || hosted(state, handle, view, &Host::shows);
            return values::present(visible ? pipeline : std::nullopt, values::Rhino_error::missing).and_then([&](const CRhinoDisplayPipeline& target) {
                const ON_BoundingBox box = bounds_of(*list, target, now);
                return values::require(box.IsValid(), values::Rhino_error::missing).transform([&] { return std::bit_cast<rhino_bounding_box>(box); });
            });
        },
        state.lists.copy(handle),
        viewport::resolve_viewport(document, id));
}

auto read_view_presentation(const Scene& state, rhino_handle handle, std::uint32_t document, rhino_uuid id) -> std::expected<rhino_display_presentation, values::Rhino_error> {
    return values::build_from(
        [](const std::shared_ptr<List>& list, const CRhinoViewport& view) static { return presentation(*list, view); }, state.lists.copy(handle), viewport::resolve_viewport(document, id));
}

// --- [RELEASE]

auto release(Scene& state, rhino_handle handle) -> std::expected<void, values::Rhino_error> {
    const auto retire_and_redraw = [](const auto& retired) {
        values::Protected_region::end(retired);
        values::contain([&] {
            const values::Protected_region region;
            redraw(*retired);
        });
    };
    const auto release_list = [&] {
        const values::Protected_region region;
        return state.lists.find(handle).and_then([&](const auto&) {
            const auto attached = host_handles(state, handle);
            return state.lists.take(handle).transform([&](const std::shared_ptr<List>& list) {
                list->registration.retire();
                list->pending.reset();
                std::ranges::for_each(attached, [&state](rhino_handle host) { return state.hosts.take(host).transform(values::Protected_region::end); });
                retire_and_redraw(list);
            });
        });
    };
    return handle.pool == state.lists.serial() ? release_list() : state.hosts.take(handle).transform(retire_and_redraw);
}

}
