#include "rhino/interactive/lists.h"

#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cstdint>
#include <expected>
#include <flat_set>
#include <functional>
#include <memory>
#include <mutex>
#include <optional>
#include <ranges>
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

namespace rhino::interactive::scene {

// --- [SERVICES] ------------------------------------------------------------------------

Host::~Host() = default;

Scene::Scene(std::shared_ptr<viewport::Displays> viewport_state, std::uint32_t list_serial, std::uint32_t host_serial) noexcept
    : viewport{std::move(viewport_state)}, lists{list_serial}, hosts{host_serial} {}

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [REDEFINITION]

auto alike(const rhino_motion& left, const rhino_motion& right) -> bool { return left.kind == right.kind && left.axes == right.axes && identical(left.components, right.components); }

auto same_scalar(const Rows& rows, const rhino_scalar& from, const rhino_scalar& to) -> bool {
    return identical(from.constant, to.constant) && std::ranges::equal(slice(rows.operations, from.program), slice(rows.operations, to.program), identical<rhino_operation>);
}

auto same_scalars(const Rows& rows, rhino_range from, rhino_range to) -> bool {
    return std::ranges::equal(slice(rows.scalars, from), slice(rows.scalars, to), std::bind_front(same_scalar, std::cref(rows)));
}

auto same_part(const Rows& prior, std::uint32_t from, const Rows& next, std::uint32_t to) -> bool {
    const auto group = [](const Rows& rows, std::uint32_t part) static { return rows.parts[rows.parts[part].group].id; };
    const auto id = next.parts[to].id;
    const auto group_id = group(next, to);
    return id != 0U && prior.parts[from].id == id && group_id != 0U && group(prior, from) == group_id && prior.facts[from].drawn == next.facts[to].drawn;
}

auto same_component(const rhino_component& before, const rhino_component& after) -> bool {
    return before.flags == after.flags && before.rest.count == after.rest.count && identical(before.curve, after.curve) && identical(before.range, after.range) && identical(before.soft, after.soft)
           && identical(before.increment, after.increment) && identical(before.origin, after.origin) && identical(before.whole, after.whole);
}

auto keeps(const List& live, const Rows& next) -> bool {
    const Rows& shown = *live.rows;
    const auto component = [&](std::uint32_t held) {
        const rhino_component& before = shown.components[held];
        return next.component_index(before.id) == held && same_component(before, next.components[held]);
    };
    const auto part = [&](std::uint32_t held) {
        const rhino_part& before = shown.parts[held];
        return next.part_index(before.id) == held && [&] {
            const rhino_part& after = next.parts[held];
            return identical(before.input, after.input) && identical(before.step, after.step) && identical(before.scroll, after.scroll) && shown.facts[held].writes == next.facts[held].writes
                   && std::ranges::all_of(shown.facts[held].writes, component) && std::ranges::all_of(indices_of(before.step), component) && std::ranges::all_of(indices_of(before.scroll), component)
                   && std::ranges::equal(drag_motions(shown, held), drag_motions(next, held), alike);
        }();
    };
    const auto edit = live.editing.lock();
    const auto pressed = live.interaction.held();
    const bool kept = !edit || (live.values.size() == next.values.size() && std::ranges::all_of(edit->parts, part) && std::ranges::all_of(edit->components, component));
    return kept && (!pressed || (edit && edit->parts.contains(*pressed)) || (part(*pressed) && same_part(shown, *pressed, next, *pressed)));
}

auto successor_of(const List& live, const std::shared_ptr<const Rows>& rows) -> List_snapshot {
    const Rows& prior = *live.rows;
    const auto current = [&](std::uint32_t part) { return rows->part_index(prior.parts[part].id); };
    Interaction interaction = live.interaction;
    interaction.hovered = interaction.hovered.and_then(current);
    interaction.hover_viewport = interaction.hovered ? interaction.hover_viewport : 0U;
    interaction.focused = interaction.focused.and_then(current);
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
            changes[part] = same_part(prior, from, *rows, part) ? live.changes[from] : Change{};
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
        .interaction = interaction
    };
}

auto departure_of(const List& live, const Rows& next, Clock::time_point now) -> std::optional<Departure> {
    const bool drawn = std::ranges::any_of(live.evaluations, [](const Evaluation& held) static { return !held.complete && held.frame.has_value(); });
    const auto departed = [&] -> std::optional<Departure> {
        const Rows& shown = *live.rows;
        const std::flat_set<std::uint64_t> anonymous{std::from_range, indices_of(next.parts) | std::views::filter([&](std::uint32_t part) {
                                                         return next.parts[part].id == 0U;
                                                     }) | std::views::transform([&](std::uint32_t part) { return next.facts[part].drawn; })};
        const auto stays = [&](std::uint32_t part) {
            const auto id = shown.parts[part].id;
            const auto digest = shown.facts[part].drawn;
            return id == 0U ? anonymous.contains(digest) : next.part_index(id).transform([&](std::uint32_t to) { return next.facts[to].drawn == digest; }).value_or(false);
        };
        double longest{};
        std::vector<std::uint32_t> parts;
        std::ranges::for_each(indices_of(shown.parts) | std::views::filter(std::not_fn(stays)), [&](std::uint32_t part) {
            const double seconds = std::ranges::max(themes_of(shown, shown.parts[part].style) | std::views::transform([&](const rhino_style& style) { return spans_of(shown, style).leave; }));
            parts.append_range(seconds > 0.0 ? std::optional{part} : std::nullopt);
            longest = std::max(longest, seconds);
        });
        return parts.empty() ? std::nullopt : std::optional{Departure{.snapshot = live, .evaluations = {}, .parts = std::move(parts), .until = Clock::after(now, longest)}};
    };
    return drawn ? departed() : std::nullopt;
}

auto adopt(List& list, List_snapshot next, Clock::time_point now) -> void {
    const Rows& rows = *next.rows;
    const bool hidden = magic_enum::enum_flags_test(rows.presence, rhino_presence_flags_hidden);
    auto departure = hidden ? std::nullopt : departure_of(list, rows, now);
    std::ranges::for_each(indices_of(rows.primitives), [&](std::uint32_t primitive) {
        std::ranges::for_each(as<rhino_burst>(rows.primitives[primitive]), [&](const rhino_burst& burst) {
            const auto owner = rows.owners[primitive];
            const auto started = list.rows->part_index(rows.parts[owner].id).and_then([&](std::uint32_t prior) -> std::optional<Clock::time_point> {
                const auto found = list.bursts.find({prior, burst.seed});
                return found == list.bursts.end() ? std::nullopt : std::optional{found->second};
            });
            const auto start = started.value_or(now);
            next.bursts.try_emplace(std::array{owner, burst.seed}, start);
            next.settled = std::max(next.settled, Clock::after(start, burst.span));
        });
    });
    const auto retained =
        indices_of(rows.parts) | std::views::transform([&](std::uint32_t part) { return part < list.rows->parts.size() && same_part(*list.rows, part, rows, part); }) | std::ranges::to<std::vector>();
    list.departures.reserve(list.departures.size() + static_cast<std::size_t>(departure.has_value()));
    std::erase_if(list.departures, [now, hidden](const Departure& held) { return hidden || held.until <= now; });
    std::ranges::for_each(departure, [&](Departure& held) {
        held.snapshot.left = now;
        held.evaluations.swap(list.evaluations);
        std::erase_if(held.evaluations, [](const Evaluation& evaluation) static { return evaluation.complete || !evaluation.frame; });
        list.departures.push_back(std::move(held));
    });
    std::erase_if(list.evaluations, [&rows](const Evaluation& held) {
        return held.placements.size() != rows.parts.size() || held.memos.size() != rows.programs.size() || held.built.size() != rows.primitives.size() || held.tracks.size() != rows.rails.size()
               || held.stack.size() < rows.stack;
    });
    const auto changed = [&](std::uint32_t part) { return !retained[part]; };
    std::ranges::for_each(list.evaluations, [&](Evaluation& held) {
        std::ranges::for_each(indices_of(held.placements) | std::views::filter(changed), [&](std::uint32_t part) {
            held.placements[part] = {};
            held.readouts[part].reset();
        });
        const auto rebuilt = [&](std::uint32_t primitive) { return rows.owners[primitive] != list.rows->owners[primitive] || changed(rows.owners[primitive]); };
        std::ranges::for_each(indices_of(held.built) | std::views::filter(rebuilt), [&](std::uint32_t primitive) { held.built[primitive] = {}; });
        std::erase_if(held.taken, [&](const auto& place) { return std::ranges::any_of(place, changed); });
        std::erase_if(
            held.candidates, [&](const Candidate& candidate) { return changed(candidate.part) || !identical(rows.parts[candidate.part].primitives, list.rows->parts[candidate.part].primitives); });
        held.ghosted.clear();
        held.surface_order.clear();
        held.staged.clear();
        held.covers.clear();
        held.labeled.reset();
        held.bounds.reset();
        held.frame.reset();
        held.sighted.reset();
    });
    const bool redefined = list.defined != 0U;
    list.pending.reset();
    static_cast<List_snapshot&>(list) = std::move(next);
    std::ranges::for_each(redefined ? std::optional{list.defined} : std::nullopt, [&](std::uint64_t generation) {
        values::contain([&] {
            gestures::notify(list, {.kind = rhino_display_event_kind_adopted});
            const auto state = list.state.lock();
            const auto still_current = [&] { return state && list.defined == generation && state->lists.find(list.handle).has_value(); };
            const auto attached = still_current() ? hosts_of(*state, list.handle) | std::views::keys | std::ranges::to<std::vector>() : std::vector<rhino_handle>{};
            std::ranges::for_each(attached | std::views::take_while([&](rhino_handle) { return still_current(); }), [&](rhino_handle handle) {
                const auto host = state->hosts.find(handle);
                std::ranges::for_each(host ? std::optional{host->get()} : std::nullopt, [&](const std::shared_ptr<Host>& held) { held->redefined(now); });
            });
            std::ranges::for_each(!attached.empty() && still_current() ? values::borrowed(&list) : std::nullopt, [](const List& shown) static { redraw(shown); });
        });
    });
}

auto decode(const Scene& state, const rhino_display_list& spec, std::optional<const Rows&> prior, std::optional<rhino_refused_row&> detail) -> std::expected<Rows, values::Rhino_error> {
    return validate_list_rows(state.viewport->drawings, spec, prior).and_then(prepare_list_parts).transform_error([detail](const Refusal& refusal) {
        std::ranges::for_each(detail, [&](rhino_refused_row& row) { row = {.status = values::status_of(refusal.error), .pool = refusal.pool, .row = refusal.row}; });
        return refusal.error;
    });
}

// --- [VIEWS]

auto redraw_views(const auto& request) -> void {
    CRhinoViewIterator views{CRhinoDoc::NullRuntimeSerialNumber};
    while (auto* view = views.Next()) {
        std::ranges::for_each(request(*view), [view](unsigned int mode) { view->Redraw(mode); });
    }
}

auto page_hint(const CRhinoView& view, const auto& request) -> std::optional<unsigned int> {
    CRhinoViewportIterator ports{view.DocumentRuntimeSerialNumber(), view.RuntimeSerialNumber()};
    std::optional<unsigned int> hint;
    while (const auto* port = ports.Next()) {
        const auto next = request(*port);
        hint = next && (!hint || *next < *hint) ? next : hint;
    }
    return hint;
}

}

// --- [REDRAWS]

auto redraw_hint(const Scene& state, const List& list, const CRhinoViewport& view) -> std::optional<unsigned int> {
    const auto shows = [&view](const auto& host) { return host->shows(view); };
    const auto overlaid = [](const auto& host) static { return host->overlaid(); };
    const auto reads_depth = [&](const rhino_part& part) {
        return belongs_to(part, view.ViewportId())
               && std::ranges::any_of(themes_of(*list.rows, part.style), [](const rhino_style& style) static { return (style.flags & (rhino_style_flags_visible | rhino_style_flags_xray)) != 0U; });
    };
    return std::ranges::fold_left_first(hosts_of(state, list.handle) | std::views::values | std::views::filter(shows) | std::views::transform(overlaid), std::logical_and{})
        .transform([&](bool all_overlays) { return all_overlays && !std::ranges::any_of(list.rows->parts, reads_depth) ? CRhinoView::refresh_display_hint : CRhinoView::regenerate_display_hint; });
}

auto redraw(const List& list) -> void {
    const auto state = list.state.lock();
    const bool hosted = state && !std::ranges::empty(hosts_of(*state, list.handle));
    const auto hint_of = [&](const CRhinoViewport& port) -> std::optional<unsigned int> {
        const auto drawn = [&port](const Evaluation& held) { return held.viewport == port.RuntimeSerialNumber(); };
        return hosted ? redraw_hint(*state, list, port) : std::ranges::any_of(list.evaluations, drawn) ? std::optional<unsigned int>{CRhinoView::regenerate_display_hint} : std::nullopt;
    };
    redraw_views([&](CRhinoView& view) { return view.IsPageView() ? page_hint(view, hint_of) : hint_of(view.ActiveViewport()); });
}

auto redraw(const Host& host) -> void {
    const unsigned int hint = host.overlaid() ? CRhinoView::refresh_display_hint : CRhinoView::regenerate_display_hint;
    const auto shown = [&](const CRhinoViewport& viewport) { return host.shows(viewport) ? std::optional{hint} : std::nullopt; };
    redraw_views([&](CRhinoView& view) { return shown(view.ActiveViewport()).or_else([&] { return view.IsPageView() ? page_hint(view, shown) : std::nullopt; }); });
}

// --- [DECODING]

auto same(const Rows& rows, const rhino_motion& left, const rhino_motion& right) -> bool {
    const auto origin = [](const rhino_motion& motion) { return std::array{motion.origin.x, motion.origin.y, motion.origin.z}; };
    return alike(left, right) && left.flags == right.flags && identical(left.plane, right.plane) && std::ranges::equal(origin(left), origin(right), std::bind_front(same_scalar, std::cref(rows)))
           && same_scalars(rows, left.spans, right.spans) && (!rides(left) || same(rows, rows.rails[left.rail], rows.rails[right.rail]));
}

auto same(const Rows& rows, const rhino_rail& from, const rhino_rail& to) -> bool {
    return from.degree == to.degree && from.flags == to.flags && from.path_flags == to.path_flags && identical(from.curve, to.curve) && same_scalar(rows, from.from, to.from)
           && same_scalar(rows, from.to, to.to) && same_scalars(rows, from.places, to.places) && (from.places.count != 0U || rows.geometries[from.geometry] == rows.geometries[to.geometry]);
}

// --- [LIFETIME]

auto settle(List& list, Clock::time_point now) -> void {
    const auto ready = values::borrowed(list.pending && keeps(list, *list.pending) ? &list.pending : nullptr);
    std::ranges::for_each(ready, [&](const std::shared_ptr<const Rows>& rows) { adopt(list, successor_of(list, rows), now); });
}

auto define(List& list, Rows rows, Clock::time_point now) -> void {
    const auto next = std::make_shared<const Rows>(std::move(rows));
    if (keeps(list, *next)) {
        adopt(list, successor_of(list, next), now);
    } else {
        list.pending = next;
    }
}

auto access_of(const std::weak_ptr<Scene>& display, rhino_handle list) -> std::optional<List_access> {
    const std::shared_ptr<Scene> state = display.lock();
    return values::borrowed(state.get()).and_then([&state, list](const Scene& held) {
        return held.lists.find(list).transform([&state](const std::shared_ptr<List>& found) { return std::optional{List_access{.state = state, .list = found}}; }).value_or(std::nullopt);
    });
}

auto add_list(Scene& state, const rhino_display_list& spec, rhino_display_callbacks callbacks, Clock::time_point now, std::optional<rhino_refused_row&> detail)
    -> std::expected<rhino_handle, values::Rhino_error> {
    return decode(state, spec, std::nullopt, detail).and_then([&state, callbacks, now](Rows rows) {
        std::call_once(state.conducted, [&state] { state.conduit = hosts::conduit_of(state); });
        return state.lists.add([&state, &rows, callbacks, now](rhino_handle added) -> std::expected<std::shared_ptr<List>, values::Rhino_error> {
            auto made = std::make_shared<List>(values::Registration{callbacks}, state.weak_from_this(), added, std::make_shared<const Rows>());
            define(*made, std::move(rows), now);
            made->registration.adopt();
            return made;
        });
    });
}

auto define_list(Scene& state, rhino_handle handle, const rhino_display_list& spec, Clock::time_point now, std::optional<rhino_refused_row&> detail) -> std::expected<void, values::Rhino_error> {
    return state.lists.find(handle).and_then([&](const std::shared_ptr<List>& found) {
        return decode(state, spec, *(found->pending ? found->pending : found->rows), detail).transform([&target = *found, now](Rows rows) { define(target, std::move(rows), now); });
    });
}

auto read_list_bounds(Scene& state, rhino_handle handle, Clock::time_point now) -> std::expected<rhino_bounding_box, values::Rhino_error> {
    return state.lists.find(handle).transform([now](const std::shared_ptr<List>& held_list) { return std::bit_cast<rhino_bounding_box>(bounds_of(*held_list, std::nullopt, now)); });
}

auto release(Scene& state, rhino_handle handle) -> std::expected<void, values::Rhino_error> {
    const auto refresh = [](const auto& retired) {
        values::Protected_region::end(retired);
        values::contain([&] {
            const values::Protected_region region;
            redraw(*retired);
        });
    };
    const auto release_hosts = [&] {
        const values::Protected_region region;
        return values::each(hosts_of(state, handle) | std::views::keys, [&state](rhino_handle key) { return state.hosts.take(key).transform(values::Protected_region::end); });
    };
    return state.lists.take(handle)
        .and_then([&](const std::shared_ptr<List>& list) {
            const auto retired = release_hosts();
            refresh(list);
            return retired;
        })
        .or_else([&](values::Rhino_error error) -> std::expected<void, values::Rhino_error> {
            return error == values::Rhino_error::mismatched ? state.hosts.take(handle).transform(refresh) : std::unexpected{error};
        });
}

}
