#include "rhino/interactive/lists.h"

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

auto keeps(const List& live, const Rows& next) -> bool {
    const auto compatible = [&shown = *live.rows, &next](std::uint32_t held) {
        const auto dragged = [held](const Rows& rows) { return drag_slice(rows, held, rows.motions, &rhino_drag::motions); };
        return held < next.parts.size() && shown.parts[held].input.kind == next.parts[held].input.kind && identical(shown.parts[held].step, next.parts[held].step)
               && identical(shown.parts[held].scroll, next.parts[held].scroll) && shown.facts[held].writes == next.facts[held].writes && std::ranges::equal(dragged(shown), dragged(next), alike);
    };
    const auto compatible_component = [&shown = live.rows->components, &next](std::uint32_t held) {
        const rhino_component& before = shown[held];
        const rhino_component& after = next.components[held];
        return before.flags == after.flags && before.rest.count == after.rest.count && identical(before.range, after.range) && identical(before.soft, after.soft)
               && identical(before.increment, after.increment) && identical(before.origin, after.origin);
    };
    const auto edit = live.editing.lock();
    const auto pressed = live.interaction.held();
    const bool kept = !edit || (live.values.size() == next.values.size() && std::ranges::all_of(edit->parts, compatible) && std::ranges::all_of(edit->components, compatible_component));
    const auto stable = [&](std::uint32_t held) { return compatible(held) && live.rows->facts[held].drawn == next.facts[held].drawn; };
    return kept && (!pressed || (edit && edit->parts.contains(*pressed)) || stable(*pressed));
}

auto successor_of(const List& live, const std::shared_ptr<const Rows>& rows) -> List_snapshot {
    const auto remaining = [count = rows->parts.size()](std::optional<std::uint32_t> part) { return part < count ? part : std::nullopt; };
    const auto resized = [count = rows->parts.size()](auto states) {
        states.resize(count);
        return states;
    };
    const auto value_of = [&live, edit = live.editing.lock(), shaped = live.values.size() == rows->values.size(),
                              keyframed = magic_enum::enum_flags_test(rows->presence, rhino_presence_flags_keyframed)](std::uint32_t component, double given) {
        const Value fresh{.current = given, .initial = given, .requested = given, .from = given};
        const bool writes = edit && edit->components.contains(component);
        const Value& shown = writes || shaped ? live.values[component] : fresh;
        const Value& kept = writes || (!keyframed && identical(shown.requested, given)) ? shown : fresh;
        Value successor = kept;
        successor.initial = writes ? shown.initial : given;
        return successor;
    };
    auto values = std::views::zip_transform(value_of, indices_of(rows->values), rows->values) | std::ranges::to<std::vector>();
    auto changes = resized(live.changes);
    const double longest = rows->longest_transition;
    const auto latest = [](std::ranges::input_range auto times) static { return std::ranges::fold_left(times, Clock::time_point{}, std::ranges::max); };
    const auto settled = std::max(latest(values | std::views::transform([longest](const Value& value) { return Clock::after(value.changed, std::max(longest, value.duration)); })),
        latest(changes | std::views::transform([longest](const Change& change) { return Clock::after(change.at, longest); })));
    return {
        .rows = rows,
        .values = std::move(values),
        .changes = std::move(changes),
        .marked = resized(live.marked),
        .revision = live.revision + 1U,
        .defined = live.defined + 1U,
        .settled = settled,
        .interaction = {
            .pointer = live.interaction.pointer,
            .station = live.interaction.station,
            .modifiers = live.interaction.modifiers,
            .hovered = remaining(live.interaction.hovered),
            .hover_viewport = live.interaction.hover_viewport,
            .focused = remaining(live.interaction.focused),
            .pressed = live.interaction.pressed
        }
    };
}

auto departure_of(List& live, const Rows& next, Clock::time_point now) -> std::optional<Departure> {
    const Rows& shown = *live.rows;
    const std::flat_set<std::uint64_t> staying{std::from_range, next.facts | std::views::transform(&Part_facts::drawn)};
    const auto leave_of = [&shown](std::uint32_t part) { return shown.style_spans[shown.parts[part].style].leave; };
    auto parts = indices_of(shown.parts) | std::views::filter([&](std::uint32_t part) { return leave_of(part) > 0.0 && !staying.contains(shown.facts[part].drawn); }) | std::ranges::to<std::vector>();
    const auto drawn = [](const Evaluation& held) static { return !held.complete && held.frame.has_value(); };
    const auto departed = [&] {
        auto evaluations = std::exchange(live.evaluations, {});
        std::erase_if(evaluations, std::not_fn(drawn));
        List_snapshot snapshot = static_cast<const List_snapshot&>(live);
        snapshot.left = now;
        const double longest = std::ranges::fold_left(parts | std::views::transform(leave_of), 0.0, std::ranges::max);
        return Departure{.snapshot = std::move(snapshot), .evaluations = std::move(evaluations), .parts = std::move(parts), .until = Clock::after(now, longest)};
    };
    return parts.empty() || !std::ranges::any_of(live.evaluations, drawn) ? std::nullopt : std::optional{departed()};
}

auto adopt(List& list, List_snapshot next, Clock::time_point now) -> void {
    const Rows& rows = *next.rows;
    const bool hidden = magic_enum::enum_flags_test(rows.presence, rhino_presence_flags_hidden);
    std::erase_if(list.departures, [now, hidden](const Departure& held) { return hidden || held.until <= now; });
    list.departures.append_range((hidden ? std::nullopt : departure_of(list, rows, now)) | std::views::as_rvalue);
    std::erase_if(list.evaluations, [&rows](const Evaluation& held) {
        return held.placements.size() != rows.parts.size() || held.memos.size() != rows.programs.size() || held.built.size() != rows.primitives.size() || held.tracks.size() != rows.rails.size()
               || held.stack.size() < rows.stack;
    });
    std::ranges::for_each(list.evaluations, &Evaluation::forget);
    std::ranges::for_each(rows.primitives, [&](const Primitive& primitive) {
        std::ranges::for_each(as<rhino_burst>(primitive), [&](const rhino_burst& burst) {
            const auto found = list.bursts.find(burst.seed);
            const auto start = found == list.bursts.end() ? now : found->second;
            next.bursts.try_emplace(burst.seed, start);
            next.settled = std::max(next.settled, Clock::after(start, burst.span));
        });
    });
    const bool replacing = list.defined != 0U;
    static_cast<List_snapshot&>(list) = std::move(next);
    const auto adoption = replacing ? std::optional{gestures::Event{.kind = rhino_display_event_kind_adopted}} : std::nullopt;
    std::ranges::for_each(adoption, [&list](const gestures::Event& event) { gestures::notify(list, event); });
    const std::shared_ptr<const Scene> state = list.state.lock();
    std::ranges::for_each(values::borrowed(state.get()), [&](const Scene& held) {
        auto attached = hosts_of(held, list.handle) | std::views::values;
        std::ranges::for_each(attached, [now](const std::shared_ptr<Host>& host) { host->redefined(now); });
        replacing && !std::ranges::empty(attached) ? redraw(list) : static_cast<void>(0);
    });
}

auto decode(const Scene& state, const rhino_display_list& spec, std::optional<const Rows&> prior) -> std::expected<Rows, Refusal> {
    return validate_list_rows(state.viewport->drawings, spec, prior).and_then(prepare_list_parts);
}

}

// --- [REDRAWS]

auto redraw_hint(const Scene& state, const List& list, const CRhinoViewport& view) -> std::optional<unsigned int> {
    const auto shows = [&view](const auto& host) { return host->shows(view); };
    const auto overlaid = [](const auto& host) static { return host->overlaid(); };
    const auto reads_depth = [&](const rhino_part& part) {
        constexpr auto tested = rhino_style_flags_visible | rhino_style_flags_xray;
        return (list.rows->styles[part.style].flags & tested) != 0U && belongs_to(part, view.ViewportId());
    };
    return std::ranges::fold_left_first(hosts_of(state, list.handle) | std::views::values | std::views::filter(shows) | std::views::transform(overlaid), std::logical_and{})
        .transform([&](bool all_overlays) {
            return all_overlays && !std::ranges::any_of(list.rows->parts, reads_depth) ? CRhinoView::refresh_display_hint : CRhinoView::regenerate_display_hint;
        });
}

auto redraw(const List& list) -> void {
    const auto state = list.state.lock();
    const bool hosted = state && !std::ranges::empty(hosts_of(*state, list.handle));
    const auto parent = [](const Evaluation& evaluation) {
        return values::borrowed(CRhinoViewport::FromRuntimeSerialNumber(evaluation.viewport)).and_then([](const CRhinoViewport& viewport) { return values::borrowed(viewport.ParentView()); });
    };
    const auto submitted = [&](CRhinoView& view) {
        const auto bound = [&] {
            const auto viewport = [](const Evaluation& evaluation) static { return values::borrowed(CRhinoViewport::FromRuntimeSerialNumber(evaluation.viewport)); };
            const auto belongs = [&view](const CRhinoViewport& port) { return port.ParentView() == &view; };
            auto targets = std::views::concat(std::array{&view.ActiveViewport(), &view.MainViewport()},
                list.evaluations | std::views::transform(viewport) | std::views::join | std::views::filter(belongs) | std::views::transform([](CRhinoViewport& port) { return &port; }));
            return std::ranges::fold_left(std::move(targets) | std::views::transform([&](const CRhinoViewport* port) { return redraw_hint(*state, list, *port); }) | std::views::join,
                std::optional<unsigned int>{}, [](std::optional<unsigned int> prior, unsigned int next) {
                    return prior == CRhinoView::regenerate_display_hint ? prior : std::optional{next};
                });
        };
        const auto hint = hosted ? bound() : std::optional<unsigned int>{CRhinoView::regenerate_display_hint};
        std::ranges::for_each(hint, [&view](unsigned int mode) { view.Redraw(mode); });
    };
    const auto bound = [&] {
        ON_SimpleArray<unsigned int> serials;
        CRhinoView::GetViewList(CRhinoDoc::NullRuntimeSerialNumber, serials);
        std::ranges::for_each(serials | std::views::transform([](unsigned int serial) { return values::borrowed(CRhinoView::FromRuntimeSerialNumber(serial)); }) | std::views::join, submitted);
    };
    const auto drawn = [&] {
        std::flat_set<CRhinoView*> views{std::from_range, list.evaluations | std::views::transform(parent) | std::views::join | std::views::transform([](CRhinoView& view) { return &view; })};
        std::ranges::for_each(views, [&](CRhinoView* view) { submitted(*view); });
    };
    hosted ? bound() : drawn();
}

auto redraw(const Host& host) -> void {
    ON_SimpleArray<unsigned int> serials;
    CRhinoView::GetViewList(CRhinoDoc::NullRuntimeSerialNumber, serials);
    std::ranges::for_each(serials | std::views::transform([](unsigned int serial) {
        return values::borrowed(CRhinoView::FromRuntimeSerialNumber(serial));
    }) | std::views::join | std::views::filter([&](const CRhinoView& view) { return host.shows(view.ActiveViewport()); }),
        [hint = host.overlaid() ? CRhinoView::refresh_display_hint : CRhinoView::regenerate_display_hint](CRhinoView& view) { view.Redraw(hint); });
}

// --- [DECODING]

auto same(const Rows& rows, const rhino_motion& left, const rhino_motion& right) -> bool {
    const auto origin = [](const rhino_motion& motion) { return std::array{motion.origin.x, motion.origin.y, motion.origin.z}; };
    return alike(left, right) && left.flags == right.flags && identical(left.plane, right.plane) && std::ranges::equal(origin(left), origin(right), std::bind_front(same_scalar, std::cref(rows)))
           && same_scalars(rows, left.spans, right.spans) && (!rides(left) || same(rows, rows.rails[left.rail], rows.rails[right.rail]));
}

auto same(const Rows& rows, const rhino_rail& from, const rhino_rail& to) -> bool {
    return from.degree == to.degree && from.flags == to.flags && identical(from.curve, to.curve) && same_scalar(rows, from.from, to.from) && same_scalar(rows, from.to, to.to)
           && same_scalars(rows, from.places, to.places) && (from.places.count != 0U || rows.geometries[from.geometry] == rows.geometries[to.geometry]);
}

// --- [LIFETIME]

auto settle(List& list, Clock::time_point now) -> void {
    auto successor =
        values::borrowed(list.pending.get()).and_then([&list](const Rows& next) { return keeps(list, next) ? std::optional{successor_of(list, std::exchange(list.pending, nullptr))} : std::nullopt; });
    std::ranges::for_each(successor, [&list, now](List_snapshot& next) { adopt(list, std::move(next), now); });
}

auto define(List& list, Rows rows, Clock::time_point now) -> void {
    list.pending = std::make_shared<const Rows>(std::move(rows));
    settle(list, now);
}

auto access_of(const std::weak_ptr<Scene>& display, rhino_handle list) -> std::optional<List_access> {
    const std::shared_ptr<Scene> state = display.lock();
    return values::borrowed(state.get()).and_then([&state, list](const Scene& held) {
        return held.lists.find(list).transform([&state](const std::shared_ptr<List>& found) { return std::optional{List_access{.state = state, .list = found}}; }).value_or(std::nullopt);
    });
}

auto add_list(Scene& state, const rhino_display_list& spec, rhino_display_callbacks callbacks, Clock::time_point now) -> std::expected<rhino_handle, values::Rhino_error> {
    return decode(state, spec, std::nullopt).transform_error(error_of).and_then([&state, callbacks, now](Rows rows) {
        std::call_once(state.conducted, [&state] { state.conduit = hosts::conduit_of(state); });
        return state.lists.add([&state, &rows, callbacks, now](rhino_handle added) -> std::expected<std::shared_ptr<List>, values::Rhino_error> {
            auto made = std::make_shared<List>(values::Registration{callbacks}, state.weak_from_this(), added, std::make_shared<const Rows>());
            define(*made, std::move(rows), now);
            made->registration.adopt();
            return made;
        });
    });
}

auto define_list(Scene& state, rhino_handle handle, const rhino_display_list& spec, Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    return state.lists.find(handle).and_then([&state, &spec, now](const std::shared_ptr<List>& found) {
        return decode(state, spec, *(found->pending ? found->pending : found->rows)).transform_error(error_of).transform([&target = *found, now](Rows rows) { define(target, std::move(rows), now); });
    });
}

auto read_refusal(const Scene& state, const rhino_display_list& spec) -> std::expected<rhino_refused_row, values::Rhino_error> {
    return decode(state, spec, std::nullopt)
        .transform([](const Rows&) static { return rhino_refused_row{}; })
        .or_else([](const Refusal& refusal) static -> std::expected<rhino_refused_row, values::Rhino_error> {
            return rhino_refused_row{.status = static_cast<rhino_status>(refusal.error), .pool = refusal.pool, .row = refusal.row};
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
