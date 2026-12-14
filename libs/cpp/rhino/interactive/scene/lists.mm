#include "rhino/interactive/lists.h"

#include <ankerl/unordered_dense.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <utility>
#include <vector>

#include "rhino/core/boundary.hpp"
#include "rhino/core/callbacks.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/main_thread.hpp"
#include "rhino/core/runtime.h"
#include "rhino/core/status.hpp"
#include "rhino/interactive/scene/model.hpp"

namespace rasm::rhino::scene {

// --- [SERVICES] ------------------------------------------------------------------------

Host::~Host() = default;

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
        return held < next.parts.size() && shown.parts[held].input.kind == next.parts[held].input.kind && identical(shown.parts[held].step, next.parts[held].step)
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
        return Value{
            .current = kept.current,
            .initial = writes ? shown.initial : given,
            .requested = kept.requested,
            .from = kept.from,
            .changed = kept.changed,
            .transition = kept.transition,
        };
    };
    auto values = std::views::zip_transform(value_of, indices_of(rows->values), rows->values) | std::ranges::to<std::vector>();
    auto changes = resized(live.changes);
    const double longest = rows->longest_transition;
    const auto valued = std::ranges::fold_left(
        values | std::views::transform([longest](const Value& value) { return Clock::after(value.changed, std::max(longest, value.transition.seconds)); }), Clock::time_point{}, std::ranges::max);
    const auto settled = std::ranges::fold_left(changes | std::views::transform([longest](const Change& change) { return Clock::after(change.at, longest); }), valued, std::ranges::max);
    return {
        .rows = rows,
        .values = std::move(values),
        .changes = std::move(changes),
        .marked = resized(live.marked),
        .revision = live.revision + 1U,
        .defined = live.defined + 1U,
        .settled = settled,
        .interaction =
            {
                .hovered = remaining(live.interaction.hovered),
                .pressed = live.interaction.pressed,
                .focused = remaining(live.interaction.focused),
                .modifiers = live.interaction.modifiers,
            },
    };
}

auto decode(const State& state, const rasm_rhino_display_list& spec, std::optional<const Rows&> prior) -> std::expected<Rows, Refusal> {
    return validate_list_rows(state.viewport->images, spec, prior).and_then(prepare_list_parts);
}

}

// --- [DECODING]

auto transition_of(const rasm_rhino_transition& transition) -> std::expected<rasm_rhino_transition, Refusal> {
    const auto unit = [](double value) { return value >= 0.0 && value <= 1.0; };
    return require(
        std::isfinite(transition.seconds) && transition.seconds >= 0.0 && unit(transition.x1) && unit(transition.x2) && std::isfinite(transition.y1) && std::isfinite(transition.y2), Refusal::invalid)
        .transform([&transition] { return transition; });
}

auto same(const Rows& rows, const rasm_rhino_motion& left, const rasm_rhino_motion& right) -> bool {
    const auto origin = [](const rasm_rhino_motion& motion) { return std::array{motion.origin.x, motion.origin.y, motion.origin.z}; };
    return alike(left, right) && left.flags == right.flags && identical(left.plane, right.plane) && std::ranges::equal(origin(left), origin(right), std::bind_front(same_scalar, std::cref(rows)))
           && same_scalars(rows, left.spans, right.spans) && (left.kind != rasm_rhino_motion_kind_along || same(rows, rows.rails[left.rail], rows.rails[right.rail]));
}

auto same(const Rows& rows, const rasm_rhino_rail& from, const rasm_rhino_rail& to) -> bool {
    return from.degree == to.degree && from.flags == to.flags && same_scalar(rows, from.from, to.from) && same_scalar(rows, from.to, to.to) && same_scalars(rows, from.places, to.places)
           && (from.places.count != 0U || rows.geometries[from.geometry] == rows.geometries[to.geometry]);
}

// --- [LIFETIME]

auto settle(List& list) -> void {
    auto settled = borrowed(list.pending.get()).and_then([&list](const Rows& rows) { return keeps(list, rows) ? std::optional{successor_of(list, list.pending)} : std::nullopt; });
    std::ranges::for_each(settled, [&list](List_snapshot& next) {
        const Rows& rows = *next.rows;
        std::erase_if(list.images, [&strings = rows.strings](const auto& held) {
            const auto text = strings.find(held.first);
            return text == strings.end() || held.second.text != text->second;
        });
        std::erase_if(list.evaluations, [&rows](const Evaluation& held) {
            return held.placements.size() != rows.parts.size() || held.memos.size() != rows.programs.size() || held.built.size() != rows.primitives.size() || held.stack.size() < rows.stack;
        });
        std::ranges::for_each(list.evaluations, [](Evaluation& held) {
            std::ranges::fill(held.cell_inverses, ON_Xform::IdentityTransformation);
            std::ranges::fill(held.readouts, std::nullopt);
            held.candidates.clear();
            held.bounds.reset();
            held.frame.reset();
            held.labeled_frame.reset();
        });
        static_cast<List_snapshot&>(list) = std::move(next);
        list.pending.reset();
        const std::shared_ptr<const State> state = list.state.lock();
        std::ranges::for_each(borrowed(state.get()), [&list](const State& held) { std::ranges::for_each(hosts_of(held, list.handle), [](const auto host) { host.value.get()->redefined(); }); });
    });
}

auto define(List& list, Rows rows) -> void {
    list.pending = std::make_shared<const Rows>(std::move(rows));
    settle(list);
}

auto access_of(const std::weak_ptr<State>& display, rasm_rhino_handle list) -> std::optional<List_access> {
    const std::shared_ptr<State> state = display.lock();
    return borrowed(state.get()).and_then([&state, list](const State& held) {
        return held.lists.find(list).transform([&state](const std::shared_ptr<List>& found) { return std::optional{List_access{.state = state, .list = found}}; }).value_or(std::nullopt);
    });
}

auto add_list(State& state, const rasm_rhino_display_list& spec, rasm_rhino_display_callbacks callbacks) -> std::expected<rasm_rhino_handle, Refusal> {
    return decode(state, spec, std::nullopt).and_then([&state, callbacks](Rows rows) {
        state.extents = state.extents ? std::move(state.extents) : extents_of(state);
        return state.lists.add([&state, &rows, callbacks](rasm_rhino_handle added) -> std::expected<std::shared_ptr<List>, Refusal> {
            auto made = std::make_shared<List>(Registration{callbacks}, state.weak_from_this(), added, std::make_shared<const Rows>());
            define(*made, std::move(rows));
            made->registration.adopt();
            return made;
        });
    });
}

auto define_list(State& state, rasm_rhino_handle handle, const rasm_rhino_display_list& spec) -> std::expected<void, Refusal> {
    return state.lists.find(handle).and_then([&state, &spec](const std::shared_ptr<List>& found) {
        return decode(state, spec, *(found->pending ? found->pending : found->rows)).transform([&target = *found](Rows rows) { define(target, std::move(rows)); });
    });
}

auto release(State& state, rasm_rhino_handle handle) -> std::expected<void, Refusal> {
    const auto refresh = [](const auto& retired) {
        Protected_region::end(retired);
        contain([&] {
            const Protected_region region;
            redraw(*retired);
        });
    };
    const auto release_hosts = [&] {
        const Protected_region region;
        return try_for_each(hosts_of(state, handle), [&state](const auto& entry) { return state.hosts.take(entry.handle).transform(Protected_region::end); });
    };
    return state.lists.take(handle)
        .and_then([&](const std::shared_ptr<List>& list) {
            const auto retired = release_hosts();
            refresh(list);
            return retired;
        })
        .or_else([&](Refusal error) -> std::expected<void, Refusal> { return error == Refusal::mismatched ? state.hosts.take(handle).transform(refresh) : std::unexpected{error}; });
}

}
