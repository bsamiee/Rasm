#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <numbers>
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

constexpr double ease_control = 0.42;

// --- [MODELS] --------------------------------------------------------------------------

struct Motion_sample {
    double remaining;
    double moving;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto controls_of(const rhino_transition& transition) noexcept -> std::array<double, 4> {
    switch (transition.easing) {
    case rhino_easing_bezier:
    case rhino_easing_spring:
    case rhino_easing_decay:
        return {transition.x1, transition.y1, transition.x2, transition.y2};
    case rhino_easing_linear:
        return {0.0, 0.0, 1.0, 1.0};
    case rhino_easing_ease_in:
        return {ease_control, 0.0, 1.0, 1.0};
    case rhino_easing_ease_out:
        return {0.0, 0.0, 1.0 - ease_control, 1.0};
    case rhino_easing_ease_in_out:
        return {ease_control, 0.0, 1.0 - ease_control, 1.0};
    }
    __builtin_verbose_trap("scene", "transition easing outside rhino_easing");
}

auto physical(const rhino_transition& transition) noexcept -> bool { return transition.easing == rhino_easing_spring || transition.easing == rhino_easing_decay; }

auto damping_of(const rhino_transition& transition) noexcept -> double {
    return transition.easing == rhino_easing_decay ? 1.0 : transition.bounce >= 0.0 ? 1.0 - transition.bounce : 1.0 / (1.0 + transition.bounce);
}

auto rate_of(const rhino_transition& transition) noexcept -> double { return (transition.easing == rhino_easing_decay ? std::numbers::ln2 : 2.0 * std::numbers::pi) / transition.seconds; }

auto root_of(double damping) noexcept -> double { return std::sqrt(std::fabs((1.0 - damping) * (1.0 + damping))); }

auto sampled(const rhino_transition& transition, double elapsed) noexcept -> Motion_sample {
    const double damping = damping_of(transition);
    const double rate = rate_of(transition);
    const double start = transition.velocity / rate;
    const double phase = rate * elapsed;
    const double root = root_of(damping);
    const double angle = root * phase;
    const double decay = std::exp(-phase * (damping > 1.0 ? 1.0 / (damping + root) : damping));
    const double ratio = std::tanh(angle);
    const auto [even, odd] = damping < 1.0   ? std::array{decay * std::cos(angle), decay * std::sin(angle) / root}
                             : damping > 1.0 ? std::array{decay / (1.0 + ratio), decay / (1.0 + ratio) * ratio / root}
                                             : std::array{decay, phase * decay};
    return {.remaining = even + ((damping - start) * odd), .moving = (start * even) + ((1.0 - (damping * start)) * odd)};
}

auto settling_of(const rhino_transition& transition) -> double {
    const double damping = damping_of(transition);
    const double rate = rate_of(transition);
    const double start = transition.velocity / rate;
    const double root = root_of(damping);
    const double envelope = damping > 1.0 ? 1.0 / (damping + root) : damping;
    const double level = std::max(1.0, std::fabs(start));
    const double swing = std::max(std::fabs(damping - start), std::fabs(1.0 - (damping * start)));
    const auto reached = [&](double phase) { return std::log((level + (swing * (root > 0.0 ? std::min(1.0 / root, phase) : phase))) / transition.rest) / envelope; };
    const double phase =
        std::ranges::fold_left(std::views::indices(32U), reached(std::log((level + swing) / transition.rest) / envelope), [&reached](double held, std::size_t) { return reached(held); });
    return std::isfinite(phase) ? std::max(phase, 0.0) / rate : 0.0;
}

auto eased(const rhino_transition& transition, double time) -> double {
    const auto [x1, y1, x2, y2] = controls_of(transition);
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

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [EASINGS]

auto transition_of(const rhino_transition& transition) -> std::expected<rhino_transition, values::Rhino_error> {
    const auto unit = [](double value) { return value >= 0.0 && value <= 1.0; };
    const auto moving_valid = [&transition] {
        return std::isnormal(transition.seconds) && std::isfinite(transition.velocity) && transition.rest > 0.0 && transition.rest < 1.0 && std::isfinite(transition.bounce)
               && transition.bounce > -1.0;
    };
    return values::require(std::isfinite(transition.seconds) && transition.seconds >= 0.0 && unit(transition.x1) && unit(transition.x2) && std::isfinite(transition.y1) && std::isfinite(transition.y2),
        values::Rhino_error::invalid)
        .and_then([&transition] { return values::enumerator_of(transition.easing); })
        .and_then([&](rhino_easing easing) {
            const bool moving = easing == rhino_easing_spring || easing == rhino_easing_decay;
            return values::require(!moving || moving_valid(), values::Rhino_error::invalid).transform([&transition] { return transition; });
        });
}

auto span_of(const rhino_transition& transition) -> double { return transition.seconds <= 0.0 ? 0.0 : physical(transition) ? settling_of(transition) : transition.seconds; }

auto progress(const rhino_transition& transition, Clock::time_point since, Clock::time_point now) -> std::optional<double> {
    const double elapsed = Clock::elapsed(since, now);
    const double span = span_of(transition);
    const auto moved = [&] { return physical(transition) ? 1.0 - sampled(transition, elapsed).remaining : eased(transition, elapsed / span); };
    return elapsed < span ? std::optional{moved()} : std::nullopt;
}

// --- [TRANSITIONS]

auto ease(List& list, std::uint32_t first, std::span<const double> values, const rhino_transition& transition, Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    return values::require(
        std::in_range<std::uint32_t>(values.size()) && holds(list.values.size(), {.first = first, .count = static_cast<std::uint32_t>(values.size())}), values::Rhino_error::out_of_range)
        .and_then([&] { return values::require(std::ranges::all_of(values, [](double value) static { return std::isfinite(value); }), values::Rhino_error::invalid); })
        .transform([&] {
            const auto edit = list.editing.lock();
            const auto moves = [&](const auto& entry) {
                const auto [component, target] = entry;
                const Value& value = list.values[component];
                return (!edit || !edit->components.contains(component)) && !(equal(value.current, target) && equal(value.requested, target) && equal(value.initial, target));
            };
            const auto moved = std::views::zip(std::views::iota(first), values) | std::views::filter(moves) | std::views::keys | std::ranges::to<std::vector>();
            std::ranges::for_each(moved, [&](std::uint32_t component) {
                Value& value = list.values[component];
                const double target = values[component - first];
                value = Value{.current = span_of(transition) > 0.0 ? value.current : target, .initial = target, .requested = target, .from = value.current, .changed = now, .transition = transition};
            });
            const auto settled = moved.empty() ? std::nullopt : std::optional{Clock::after(now, std::max(list.rows->longest_transition, span_of(transition)))};
            std::ranges::for_each(settled, [&list](Clock::time_point at) {
                list.revision += 1U;
                list.settled = std::max(list.settled, at);
                redraw(list);
            });
        });
}

auto track(List& list, std::uint32_t component, double current, double requested) noexcept -> void {
    Value& value = list.values[component];
    value.current = current;
    value.requested = requested;
    value.from = current;
    value.transition.seconds = 0.0;
    list.revision += 1U;
}

auto hold(List& list) noexcept -> void {
    std::ranges::for_each(list.values, [](Value& value) {
        value.initial = value.current;
        value.requested = value.current;
    });
    list.revision += 1U;
}

auto base_of(const List& list, const Evaluation& evaluation) -> Drag_base {
    return Drag_base{
        .snapshot =
            List_snapshot{
                .rows = list.rows,
                .values = list.values | std::views::transform([](const Value& value) {
                    return Value{.current = value.current, .initial = value.current, .requested = value.current, .from = value.current};
                }) | std::ranges::to<std::vector>(),
                .interaction = list.interaction
            },
        .evaluation = Evaluation{
            .memos = std::vector<Memo>(evaluation.memos.size()),
            .stack = std::vector<double>(evaluation.stack.size()),
            .placements = evaluation.placements,
            .tracks = decltype(Evaluation::tracks)(evaluation.tracks.size()),
            .screen = evaluation.screen,
            .revision = evaluation.revision,
            .dpi = evaluation.dpi,
            .point_size = evaluation.point_size,
            .viewport = evaluation.viewport
        }
    };
}

auto restore(List& list) noexcept -> void {
    std::ranges::for_each(list.values, [](Value& value) {
        value.current = value.initial;
        value.requested = value.initial;
        value.from = value.initial;
        value.transition.seconds = 0.0;
    });
    list.revision += 1U;
}

auto mark(List& list, std::uint32_t part, Mark_state marked) noexcept -> void { list.revision += std::exchange(list.marked[part], marked) == marked ? 0U : 1U; }

auto enter(List& list, const Interaction& next, Clock::time_point now) -> void {
    const Rows& rows = *list.rows;
    std::ranges::for_each(std::array{list.interaction.held(), list.interaction.hovered, next.held(), next.hovered}
                              | std::views::join
                              | std::views::transform([&rows](std::uint32_t part) -> const std::vector<std::uint32_t>& { return rows.facts[rows.parts[part].group].members; })
                              | std::views::join,
        [&](std::uint32_t part) {
            std::ranges::for_each(change_of(list, part, state_of(list, part, list.interaction), state_of(list, part, next), now), std::bind_front(record, std::ref(list), part));
        });
    list.revision += std::exchange(list.interaction, next) == next ? 0U : 1U;
    settle(list, now);
}

auto set_list_values(Scene& state, rhino_handle handle, std::uint32_t first, std::span<const double> given, rhino_transition transition, Clock::time_point now)
    -> std::expected<void, values::Rhino_error> {
    return state.lists.find(handle).and_then(
        [&](std::shared_ptr<List>& held_list) { return transition_of(transition).and_then([&](const rhino_transition& checked) { return ease(*held_list, first, given, checked, now); }); });
}

}
