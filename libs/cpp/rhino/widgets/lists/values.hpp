#pragma once

#include <cmath>
#include <cstdint>
#include <expected>
#include <flat_set>
#include <optional>
#include <span>

#include "rhino/errors.hpp"
#include "rhino/identities.h"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/styles/transitions.hpp"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

struct List;
struct Scene;

struct Value {
    double current{};
    double initial{};
    double requested{};
    double from{};
    Clock::time_point changed{};
    rhino_transition transition{};
    double duration{};
    bool external{};

    auto rested(double at) const -> Value { return {.current = at, .initial = at, .requested = at, .from = at, .changed = changed}; }

    auto accepted(double at) const -> Value { return {.current = at, .initial = initial, .requested = requested, .from = at, .changed = changed, .external = external}; }

    auto at(std::optional<double> share) const noexcept -> double {
        return duration > 0.0 ? share.transform([this](double time) { return std::lerp(from, requested, time); }).value_or(requested) : current;
    }

    auto at(Clock::time_point now) const -> double { return at(progress(transition, duration, changed, now)); }
};

struct Active_edit {
    std::flat_multiset<std::uint32_t> parts;
    std::flat_multiset<std::uint32_t> components;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto set_list_values(
    const Scene& state, rhino_handle handle, std::uint32_t first, std::span<const double> given, rhino_transition transition, Clock::time_point now, std::optional<const rhino_value_samples&> sampled)
    -> std::expected<void, values::Rhino_error>;

auto ease(List& list, std::uint32_t first, std::span<const double> values, const rhino_transition& transition, Clock::time_point now) -> std::expected<void, values::Rhino_error>;

auto track(List& list, std::uint32_t component, double current, double requested) noexcept -> void;

auto freeze(List& list) noexcept -> void;

auto freeze(List& list, std::span<const std::uint32_t> components) noexcept -> void;

auto restore(List& list) noexcept -> void;

auto restore(List& list, std::span<const std::uint32_t> components) noexcept -> void;

}
