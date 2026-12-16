#include "rhino/interactive/lists.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <mutex>
#include <optional>
#include <ranges>
#include <utility>
#include <vector>

#include "rhino/interactive/hosts/dispatch.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"
#include "rhino/values/registrations.hpp"
#include "rhino/values/retirement.hpp"
#include "rhino/viewport/state.hpp"

namespace rhino::interactive::scene {

// --- [SERVICES] ------------------------------------------------------------------------

Host::~Host() = default;

Scene::Scene(std::shared_ptr<viewport::State> viewport_state, std::uint32_t list_serial, std::uint32_t host_serial) noexcept
    : viewport{std::move(viewport_state)}, lists{list_serial}, hosts{host_serial} {}

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [REDEFINITION]

auto alike(const rasm_rhino_motion& left, const rasm_rhino_motion& right) -> bool { return left.kind == right.kind && left.axes == right.axes && identical(left.components, right.components); }

auto same_scalar(const Rows& rows, const rasm_rhino_scalar& from, const rasm_rhino_scalar& to) -> bool {
    return identical(from.constant, to.constant) && std::ranges::equal(slice(rows.operations, from.program), slice(rows.operations, to.program), identical<rasm_rhino_operation>);
}

auto same_scalars(const Rows& rows, rasm_rhino_range from, rasm_rhino_range to) -> bool {
    return std::ranges::equal(slice(rows.scalars, from), slice(rows.scalars, to), std::bind_front(same_scalar, std::cref(rows)));
}

auto keeps(const List& live, const Rows& next) -> bool {
    const auto compatible = [&shown = *live.rows, &next](std::uint32_t held) {
        const auto dragged = [held](const Rows& rows) { return drag_slice(rows, held, rows.motions, &rasm_rhino_drag::motions); };
        return held < next.parts.size() && shown.parts[held].input.kind == next.parts[held].input.kind
               && identical(shown.parts[held].step, next.parts[held].step) && identical(shown.parts[held].scroll, next.parts[held].scroll)
               && shown.facts[held].writes == next.facts[held].writes && std::ranges::equal(dragged(shown), dragged(next), alike);
    };
    const auto compatible_component = [&shown = live.rows->components, &next](std::uint32_t held) {
        const rasm_rhino_component& before = shown[held];
        const rasm_rhino_component& after = next.components[held];
        return before.flags == after.flags && before.rest.count == after.rest.count && identical(before.range, after.range) && identical(before.soft, after.soft)
               && identical(before.increment, after.increment) && identical(before.origin, after.origin);
    };
    const auto edit = live.editing.lock();
    const auto pressed = live.interaction.held();
    const bool kept = !edit || (live.values.size() == next.values.size() && std::ranges::all_of(edit->parts, compatible) && std::ranges::all_of(edit->components, compatible_component));
    return kept && (!pressed || (edit && edit->parts.contains(*pressed)) || compatible(*pressed));
}

auto successor_of(const List& live, const std::shared_ptr<const Rows>& rows) -> List_snapshot {
    const auto remaining = [count = rows->parts.size()](std::optional<std::uint32_t> part) { return part < count ? part : std::nullopt; };
    const auto resized = [count = rows->parts.size()](auto states) {
        states.resize(count);
        return states;
    };
    const auto value_of = [&live, shaped = live.values.size() == rows->values.size(), edit = live.editing.lock()](std::uint32_t component, double given) {
        const Value fresh{.current = given, .initial = given, .requested = given, .from = given};
        const bool writes = edit && edit->components.contains(component);
        const Value& shown = writes || shaped ? live.values[component] : fresh;
        const Value& kept = writes || identical(shown.requested, given) ? shown : fresh;
        return Value{.current = kept.current, .initial = writes ? shown.initial : given, .requested = kept.requested, .from = kept.from, .changed = kept.changed, .transition = kept.transition};
    };
    auto values = std::views::zip_transform(value_of, indices_of(rows->values), rows->values) | std::ranges::to<std::vector>();
    auto changes = resized(live.changes);
    const double longest = rows->longest_transition;
    const auto latest = [](std::ranges::input_range auto times) static { return std::ranges::fold_left(times, Clock::time_point{}, std::ranges::max); };
    const auto settled = std::max(latest(values | std::views::transform([longest](const Value& value) { return Clock::after(value.changed, std::max(longest, span_of(value.transition))); })),
        latest(changes | std::views::transform([longest](const Change& change) { return Clock::after(change.at, longest); })));
    return {
        .rows = rows,
        .values = std::move(values),
        .changes = std::move(changes),
        .marked = resized(live.marked),
        .revision = live.revision + 1U,
        .defined = live.defined + 1U,
        .settled = settled,
        .interaction = {.hovered = remaining(live.interaction.hovered), .pressed = live.interaction.pressed, .focused = remaining(live.interaction.focused), .pointer = live.interaction.pointer, .station = live.interaction.station, .modifiers = live.interaction.modifiers}
    };
}

auto adopt(List& list, List_snapshot next) -> void {
    const Rows& rows = *next.rows;
    std::erase_if(list.evaluations, [&rows](const Evaluation& held) {
        return held.placements.size() != rows.parts.size() || held.memos.size() != rows.programs.size() || held.built.size() != rows.primitives.size() || held.tracks.size() != rows.rails.size()
               || held.stack.size() < rows.stack;
    });
    std::ranges::for_each(list.evaluations, &Evaluation::forget);
    static_cast<List_snapshot&>(list) = std::move(next);
    const std::shared_ptr<const Scene> state = list.state.lock();
    std::ranges::for_each(values::borrowed(state.get()), [&list](const Scene& held) { std::ranges::for_each(hosts_of(held, list.handle), [](const auto host) { host.value.get()->redefined(); }); });
}

auto decode(const Scene& state, const rasm_rhino_display_list& spec, std::optional<const Rows&> prior) -> std::expected<Rows, Refusal> {
    return validate_list_rows(state.viewport->drawings, spec, prior).and_then(prepare_list_parts);
}

}

// --- [DECODING]

auto transition_of(const rasm_rhino_transition& transition) -> std::expected<rasm_rhino_transition, values::Rhino_error> {
    const auto unit = [](double value) { return value >= 0.0 && value <= 1.0; };
    const auto physical = [&transition] {
        return std::isnormal(transition.seconds) && std::isfinite(transition.velocity) && transition.rest > 0.0 && transition.rest < 1.0 && std::isfinite(transition.bounce) && transition.bounce > -1.0;
    };
    return values::require(std::isfinite(transition.seconds) && transition.seconds >= 0.0 && unit(transition.x1) && unit(transition.x2) && std::isfinite(transition.y1) && std::isfinite(transition.y2),
        values::Rhino_error::invalid)
        .and_then([&transition] { return values::enumerator_of(transition.easing); })
        .and_then([&](rasm_rhino_easing easing) {
            const bool moving = easing == rasm_rhino_easing_spring || easing == rasm_rhino_easing_decay;
            return values::require(!moving || physical(), values::Rhino_error::invalid).transform([&transition] { return transition; });
        });
}

auto same(const Rows& rows, const rasm_rhino_motion& left, const rasm_rhino_motion& right) -> bool {
    const auto origin = [](const rasm_rhino_motion& motion) { return std::array{motion.origin.x, motion.origin.y, motion.origin.z}; };
    return alike(left, right) && left.flags == right.flags && identical(left.plane, right.plane) && std::ranges::equal(origin(left), origin(right), std::bind_front(same_scalar, std::cref(rows)))
           && same_scalars(rows, left.spans, right.spans) && (!rides(left) || same(rows, rows.rails[left.rail], rows.rails[right.rail]));
}

auto same(const Rows& rows, const rasm_rhino_rail& from, const rasm_rhino_rail& to) -> bool {
    return from.degree == to.degree && from.flags == to.flags && identical(from.curve, to.curve) && same_scalar(rows, from.from, to.from) && same_scalar(rows, from.to, to.to) && same_scalars(rows, from.places, to.places)
           && (from.places.count != 0U || rows.geometries[from.geometry] == rows.geometries[to.geometry]);
}

// --- [LIFETIME]

auto settle(List& list) -> void {
    auto successor =
        values::borrowed(list.pending.get()).and_then([&list](const Rows& next) { return keeps(list, next) ? std::optional{successor_of(list, std::exchange(list.pending, nullptr))} : std::nullopt; });
    std::ranges::for_each(successor, [&list](List_snapshot& next) { adopt(list, std::move(next)); });
}

auto define(List& list, Rows rows) -> void {
    list.pending = std::make_shared<const Rows>(std::move(rows));
    settle(list);
}

auto access_of(const std::weak_ptr<Scene>& display, rasm_rhino_handle list) -> std::optional<List_access> {
    const std::shared_ptr<Scene> state = display.lock();
    return values::borrowed(state.get()).and_then([&state, list](const Scene& held) {
        return held.lists.find(list).transform([&state](const std::shared_ptr<List>& found) { return std::optional{List_access{.state = state, .list = found}}; }).value_or(std::nullopt);
    });
}

auto add_list(Scene& state, const rasm_rhino_display_list& spec, rasm_rhino_display_callbacks callbacks) -> std::expected<rasm_rhino_handle, values::Rhino_error> {
    return decode(state, spec, std::nullopt).transform_error(error_of).and_then([&state, callbacks](Rows rows) {
        std::call_once(state.conducted, [&state] { state.conduit = hosts::conduit_of(state); });
        return state.lists.add([&state, &rows, callbacks](rasm_rhino_handle added) -> std::expected<std::shared_ptr<List>, values::Rhino_error> {
            auto made = std::make_shared<List>(values::Registration{callbacks}, state.weak_from_this(), added, std::make_shared<const Rows>());
            define(*made, std::move(rows));
            made->registration.adopt();
            return made;
        });
    });
}

auto define_list(Scene& state, rasm_rhino_handle handle, const rasm_rhino_display_list& spec) -> std::expected<void, values::Rhino_error> {
    return state.lists.find(handle).and_then([&state, &spec](const std::shared_ptr<List>& found) {
        return decode(state, spec, *(found->pending ? found->pending : found->rows)).transform_error(error_of).transform([&target = *found](Rows rows) { define(target, std::move(rows)); });
    });
}

auto read_refusal(const Scene& state, const rasm_rhino_display_list& spec) -> std::expected<rasm_rhino_refused_row, values::Rhino_error> {
    return decode(state, spec, std::nullopt)
        .transform([](const Rows&) static { return rasm_rhino_refused_row{}; })
        .or_else([](const Refusal& refusal) static -> std::expected<rasm_rhino_refused_row, values::Rhino_error> {
            return rasm_rhino_refused_row{.status = static_cast<rasm_rhino_status>(refusal.error), .pool = refusal.pool, .row = refusal.row};
        });
}

auto release(Scene& state, rasm_rhino_handle handle) -> std::expected<void, values::Rhino_error> {
    const auto refresh = [](const auto& retired) {
        values::Protected_region::end(retired);
        values::contain([&] {
            const values::Protected_region region;
            redraw(*retired);
        });
    };
    const auto release_hosts = [&] {
        const values::Protected_region region;
        return values::each(hosts_of(state, handle), [&state](const auto& entry) { return state.hosts.take(entry.handle).transform(values::Protected_region::end); });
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
