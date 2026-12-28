#include "transitions.hpp"

#include <algorithm>
#include <array>
#include <cmath>
#include <expected>
#include <limits>
#include <numbers>
#include <optional>
#include <ranges>

#include "rhino/arguments.hpp"
#include "rhino/enumerations.hpp"
#include "rhino/errors.hpp"
#include "rhino/widgets/lists.h"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Oscillation {
    double damping;
    double rate;
    double start;
    double root;
    double envelope;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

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

}
