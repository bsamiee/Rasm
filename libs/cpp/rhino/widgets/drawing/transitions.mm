#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <flat_set>
#include <limits>
#include <memory>
#include <numbers>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "model.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/identities.h"
#include "rhino/widgets/lists.h"

namespace rhino::widgets {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Oscillation {
    double damping;
    double rate;
    double start;
    double root;
    double envelope;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [EASINGS]

constexpr auto physical(const rhino_transition& transition) noexcept -> bool { return transition.easing == rhino_easing_spring || transition.easing == rhino_easing_decay; }

auto oscillation_of(const rhino_transition& transition) noexcept -> Oscillation {
    const bool decays = transition.easing == rhino_easing_decay;
    const double damping = decays ? 1.0 : transition.bounce >= 0.0 ? 1.0 - transition.bounce : 1.0 / (1.0 + transition.bounce);
    const double rate = (decays ? std::numbers::ln2 : 2.0 * std::numbers::pi) / transition.seconds;
    const double root = std::sqrt(std::fabs((1.0 - damping) * (1.0 + damping)));
    return {.damping = damping, .rate = rate, .start = transition.velocity / rate, .root = root, .envelope = damping > 1.0 ? 1.0 / (damping + root) : damping};
}

auto remaining(const rhino_transition& transition, double elapsed) noexcept -> double {
    const auto [damping, rate, start, root, envelope] = oscillation_of(transition);
    const double phase = rate * elapsed;
    const double angle = root * phase;
    const double decay = std::exp(-phase * envelope);
    const double drift = damping - start;
    return decay * (damping < 1.0 ? std::cos(angle) + drift * (std::sin(angle) / root) : damping > 1.0 ? 1.0 + 0.5 * std::expm1(-2.0 * angle) * ((start - envelope) / root) : 1.0 + drift * phase);
}

auto settling_of(const rhino_transition& transition) -> double {
    const auto [damping, rate, start, root, envelope] = oscillation_of(transition);
    const double level = std::max(1.0, std::fabs(start));
    const double swing = std::max(std::fabs(damping - start), std::fabs(1.0 - (damping * start)));
    const double rest = std::log(transition.rest);
    const auto reached = [&](double phase) { return (std::log(level + swing * phase) - rest) / envelope; };
    const double bound = root > 0.0 ? reached(1.0 / root) : reached(0.0);
    const double phase = swing == 0.0 || bound * root >= 1.0
                             ? bound
                             : std::ranges::fold_left(std::views::indices(std::numeric_limits<double>::digits), reached(1.0), [&reached](double held, int) { return reached(held); });
    return std::isfinite(phase) ? std::max(phase, 0.0) / rate : 0.0;
}

auto eased(double time, const std::array<double, 4>& controls) -> double {
    const auto [x1, y1, x2, y2] = controls;
    std::array<double, 3> roots{};
    const int count = ON_SolveCubicEquation(1.0 + (3.0 * x1) - (3.0 * x2), (3.0 * x2) - (6.0 * x1), 3.0 * x1, -time, roots.data(), &roots[1], &roots[2]);
    const auto real = roots | std::views::take(std::max(count, 0));
    const auto inside = std::ranges::find_if(real, [](double root) { return root >= 0.0 && root <= 1.0; });
    const std::array<double, 4> heights{0.0, y1, y2, 1.0};
    double height = time;
    ON_EvaluateBezier(1, false, 4, 1, heights.data(), 0.0, 1.0, 0, inside == real.end() ? time : *inside, 1, &height);
    return height;
}

}

auto transition_of(const rhino_transition& transition) -> std::expected<rhino_transition, values::Rhino_error> {
    const auto unit = [](double value) static { return value >= 0.0 && value <= 1.0; };
    return values::enumerator_of(transition.easing)
        .and_then([&](rhino_easing easing) {
            const bool timed = std::isfinite(transition.seconds) && transition.seconds >= 0.0;
            const bool cubic = unit(transition.x1) && unit(transition.x2) && std::isfinite(transition.y1) && std::isfinite(transition.y2);
            const bool damped = std::isnormal(transition.seconds) && std::isfinite(transition.velocity) && transition.rest > 0.0 && transition.rest < 1.0
                                && (easing == rhino_easing_decay || std::fabs(transition.bounce) < 1.0);
            return values::require(timed && cubic && (!physical(transition) || damped), values::Rhino_error::invalid);
        })
        .transform([&transition] { return transition; });
}

auto span_of(const rhino_transition& transition) -> double { return transition.seconds <= 0.0 ? 0.0 : physical(transition) ? settling_of(transition) : transition.seconds; }

auto progress(const rhino_transition& transition, double duration, Clock::time_point since, Clock::time_point now) -> std::optional<double> {
    const double elapsed = Clock::elapsed(since, now);
    const auto moved = [&] {
        constexpr double control = 0.42;
        const double time = elapsed / duration;
        switch (transition.easing) {
        case rhino_easing_linear:
            return time;
        case rhino_easing_bezier:
            return eased(time, {transition.x1, transition.y1, transition.x2, transition.y2});
        case rhino_easing_ease_in:
            return eased(time, {control, 0.0, 1.0, 1.0});
        case rhino_easing_ease_out:
            return eased(time, {0.0, 0.0, 1.0 - control, 1.0});
        case rhino_easing_ease_in_out:
            return eased(time, {control, 0.0, 1.0 - control, 1.0});
        case rhino_easing_spring:
        case rhino_easing_decay:
            return 1.0 - remaining(transition, elapsed);
        }
        __builtin_verbose_trap("drawing", "transition easing outside rhino_easing");
    };
    return elapsed < duration ? std::optional{moved()} : std::nullopt;
}

// --- [COMPONENTS]

namespace {

auto rest(List& list, double Value::* at, std::ranges::input_range auto&& components) noexcept -> void {
    const auto target = [&](std::uint32_t component) -> Value& { return list.values[component]; };
    const auto internal = [](const Value& value) static { return !value.external; };
    std::ranges::for_each(std::forward<decltype(components)>(components) | std::views::transform(target) | std::views::filter(internal), [at](Value& value) { value = value.rested(value.*at); });
    list.revision += 1U;
}

auto rest(List& list, double Value::* at) noexcept -> void {
    const auto edit = list.editing.lock();
    edit ? rest(list, at, edit->components) : rest(list, at, indices_of(list.values));
}

auto changed(List& list, Clock::time_point until) -> void {
    list.revision += 1U;
    list.settled = std::max(list.settled, until);
    values::contain([&] { redraw(list); });
}

auto external_values(List& list, std::span<const rhino_value_sample> rows, bool initial) -> std::expected<bool, values::Rhino_error> {
    const auto edit = list.editing.lock();
    std::flat_set<std::uint32_t> distinct;
    return values::traverse(rows, [&](const rhino_value_sample& row) {
        return values::present(list.rows->component_index(row.component), values::Rhino_error::missing).and_then([&](std::uint32_t component) {
            return values::all(values::require(std::isfinite(row.value) && distinct.insert(component).second, values::Rhino_error::invalid),
                values::require((!edit || !edit->components.contains(component)) && (initial || list.values[component].external), values::Rhino_error::declined))
                .transform([&] { return std::pair{component, row.value}; });
        });
    }).transform([&](const std::vector<std::pair<std::uint32_t, double>>& updates) {
        std::ranges::for_each(updates, [&](const auto& row) {
            const auto& [component, value] = row;
            auto& state = list.values[component];
            state = state.accepted(state.current);
            state.initial = initial ? value : state.initial;
            state.requested = value;
            state.external = true;
        });
        return !updates.empty();
    });
}

auto sample(List& list, const rhino_value_samples& input, Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    return values::build_from(
        [&](rhino_value_sample_kind kind, std::span<const rhino_value_sample> rows) -> std::expected<bool, values::Rhino_error> {
            switch (kind) {
            case rhino_value_sample_kind_initial:
            case rhino_value_sample_kind_requested:
                return external_values(list, rows, kind == rhino_value_sample_kind_initial);
            case rhino_value_sample_kind_released:
                return values::require(rows.empty(), values::Rhino_error::invalid).transform([&] {
                    auto external = list.values | std::views::filter(&Value::external);
                    const bool releasing = !external.empty();
                    std::ranges::for_each(external, [](Value& value) static { value = value.rested(value.current); });
                    return releasing;
                });
            }
            __builtin_verbose_trap("drawing", "unrecognized value sample");
        },
        values::enumerator_of(input.kind),
        values::elements_of(input.rows, input.count))
        .transform([&](bool updated) {
            const auto until = updated ? std::optional{Clock::after(now, list.rows->longest_transition)} : std::nullopt;
            std::ranges::for_each(until, [&list](Clock::time_point end) { changed(list, end); });
        });
}

}

auto ease(List& list, std::uint32_t first, std::span<const double> values, const rhino_transition& transition, Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    return values::require(
        std::in_range<std::uint32_t>(values.size()) && holds(list.values.size(), {.first = first, .count = static_cast<std::uint32_t>(values.size())}), values::Rhino_error::out_of_range)
        .and_then([&] { return values::require(std::ranges::all_of(values, [](double value) static { return std::isfinite(value); }), values::Rhino_error::invalid); })
        .transform([&] {
            const auto edit = list.editing.lock();
            const auto moves = [&](std::uint32_t component, double target) {
                const Value& value = list.values[component];
                const bool retargeted = !identical(value.requested, target) || !identical(value.initial, target);
                const bool snapped = transition.seconds == 0.0 && !identical(value.current, target);
                const bool updated = value.external ? !identical(value.current, target) : (!edit || !edit->components.contains(component)) && (retargeted || snapped);
                return updated ? std::optional{component} : std::nullopt;
            };
            auto changes = std::views::zip_transform(moves, std::views::iota(first), values) | std::views::join;
            const std::ranges::subrange moved{changes};
            const auto span = moved.empty() ? std::nullopt : std::optional{span_of(transition)};
            std::ranges::for_each(span, [&](double duration) {
                std::ranges::for_each(moved, [&](std::uint32_t component) {
                    Value& value = list.values[component];
                    const double target = values[component - first];
                    const double from = value.at(now);
                    const double travel = ON_IsValid(from) && ON_IsValid(target) ? duration : 0.0;
                    value = value.external
                                ? value.accepted(target)
                                : Value{.current = travel > 0.0 ? from : target, .initial = target, .requested = target, .from = from, .changed = now, .transition = transition, .duration = travel};
                });
                changed(list, Clock::after(now, std::max(list.rows->longest_transition, duration)));
            });
        });
}

auto track(List& list, std::uint32_t component, double current, double requested) noexcept -> void {
    Value& value = list.values[component];
    value = value.external ? value.accepted(current)
                           : Value{.current = current, .initial = value.initial, .requested = requested, .from = current, .changed = value.changed, .transition = value.transition};
    list.revision += 1U;
}

auto freeze(List& list) noexcept -> void { rest(list, &Value::current); }

auto freeze(List& list, std::span<const std::uint32_t> components) noexcept -> void { rest(list, &Value::current, components); }

auto base_of(const List& list, const Evaluation& evaluation) -> Drag_base {
    return Drag_base{
        .snapshot =
            List_snapshot{
                .rows = list.rows,
                .values = list.values | std::views::transform([](const Value& value) static { return Value{}.rested(value.current); }) | std::ranges::to<std::vector>(),
                .revision = list.revision,
                .defined = list.defined,
                .interaction = list.interaction
            },
        .evaluation = Evaluation{
            .revision = evaluation.revision,
            .dpi = evaluation.dpi,
            .memos = std::vector<Memo>(evaluation.memos.size()),
            .stack = std::vector<double>(evaluation.stack.size()),
            .placements = evaluation.placements,
            .tracks = decltype(Evaluation::tracks)(evaluation.tracks.size()),
            .taken = evaluation.taken,
            .screen = evaluation.screen,
            .unproject = evaluation.unproject,
            .view = evaluation.view,
            .viewport = evaluation.viewport,
            .dark = evaluation.dark
        }
    };
}

auto restore(List& list) noexcept -> void { rest(list, &Value::initial); }

auto restore(List& list, std::span<const std::uint32_t> components) noexcept -> void { rest(list, &Value::initial, components); }

auto set_list_values(
    const Scene& state, rhino_handle handle, std::uint32_t first, std::span<const double> given, rhino_transition transition, Clock::time_point now, std::optional<const rhino_value_samples&> sampled)
    -> std::expected<void, values::Rhino_error> {
    return state.lists.copy(handle).and_then([&](const std::shared_ptr<List>& held_list) {
        return sampled ? values::require(first == 0U && given.empty(), values::Rhino_error::invalid).and_then([&] { return sample(*held_list, *sampled, now); })
                       : transition_of(transition).and_then([&](const rhino_transition& checked) { return ease(*held_list, first, given, checked, now); });
    });
}

// --- [STATES]

auto mark(List& list, std::uint32_t part, Mark_state marked) noexcept -> void { list.revision += std::exchange(list.marked[part], marked) == marked ? 0U : 1U; }

auto is_disabled(const List_snapshot& list, std::uint32_t part) -> bool {
    const Rows& rows = *list.rows;
    const auto held = [&list, &rows](
                          std::uint32_t index) { return magic_enum::enum_flags_test(rows.parts[index].flags, rhino_part_flags_disabled) || rows.facts[index].locked || list.marked[index].locked; };
    return magic_enum::enum_flags_test(rows.presence, rhino_presence_flags_disabled) || held(part) || held(rows.parts[part].group);
}

auto state_of(const List_snapshot& list, std::uint32_t part, const Interaction& interaction, std::span<const double> values) -> rhino_style_state {
    const Rows& rows = *list.rows;
    const std::uint32_t group = rows.parts[part].group;
    const auto selected = [&list, &rows, values](std::uint32_t index) {
        const rhino_input& input = rows.parts[index].input;
        return list.marked[index].selected || (input.kind == rhino_input_kind_choose && equal(values.empty() ? list.values[input.component].current : values[input.component], input.choice));
    };
    const bool faulted = interaction.pressed && interaction.pressed->faulted;
    return is_disabled(list, part)                      ? rhino_style_state_disabled
           : in_group(rows, group, interaction.held())  ? (faulted ? rhino_style_state_faulted : rhino_style_state_pressed)
           : selected(part) || selected(group)          ? rhino_style_state_selected
           : in_group(rows, group, interaction.hovered) ? rhino_style_state_hover
                                                        : rhino_style_state_idle;
}

auto change_state(List& list, std::uint32_t part, rhino_style_state from, rhino_style_state to, Clock::time_point now) -> void {
    auto& change = list.changes[part];
    const auto until = from != to && change.to != to ? std::optional{Clock::after(now, list.rows->longest_transition)} : std::nullopt;
    std::ranges::for_each(until, [&](Clock::time_point end) {
        change = {.at = now, .from = from, .to = to, .hover_viewport = from == rhino_style_state_hover ? list.interaction.hover_viewport : 0U};
        list.settled = std::max(list.settled, end);
    });
}

auto enter(List& list, const Interaction& next, Clock::time_point now) -> void {
    const Rows& rows = *list.rows;
    const auto group = [&rows](std::uint32_t part) { return rows.parts[part].group; };
    const auto& current = list.interaction;
    std::array groups{current.held().transform(group), current.hovered.transform(group), next.held().transform(group), next.hovered.transform(group)};
    std::ranges::sort(groups);
    const auto touched = std::ranges::subrange{groups.begin(), std::ranges::unique(groups).begin()} | std::views::join;
    const auto members = [&rows](std::uint32_t index) -> std::span<const std::uint32_t> { return rows.facts[index].members; };
    std::ranges::for_each(
        touched | std::views::transform(members) | std::views::join, [&](std::uint32_t part) { change_state(list, part, state_of(list, part, list.interaction), state_of(list, part, next), now); });
    list.revision += std::exchange(list.interaction, next) == next ? 0U : 1U;
    settle(list, now);
}

}
