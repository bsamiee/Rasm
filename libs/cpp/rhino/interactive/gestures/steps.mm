#import <AppKit/NSEvent.h>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <optional>
#include <ranges>
#include <span>

#include "rhino/interactive/gestures/solvers.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/rulers.hpp"

namespace rhino::interactive::gestures {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TICKS]

auto visible_tick(const scene::Reader& owner, const rhino_ruler& ruler, double value, double spacing) -> std::optional<double> {
    return scene::track_of(owner, ruler.rail).and_then([&](const scene::Track& track) {
        return scene::point_of(track, value).and_then([&](const ON_3dPoint& point) {
            const ON_Xform placed = owner.evaluation().screen * owner.placement().frame.sized;
            const ON_2dPoint origin{placed * point};
            auto ticks = scene::slice(owner.rows().graduations, ruler.graduations)
                         | std::views::filter([](const rhino_graduation& graduation) static { return graduation.marks.count == 0U; })
                         | std::views::transform(&rhino_graduation::step);
            const auto visible = [&](double tick) {
                const ON_Interval& span = track.scale.range;
                const auto adjacent = track.closed || span.Includes(value + tick) ? std::optional{value + tick} : span.Includes(value - tick) ? std::optional{value - tick} : std::nullopt;
                return adjacent.and_then([&track](double at) { return scene::point_of(track, at); })
                    .transform([&](const ON_3dPoint& next) { return origin.DistanceTo(ON_2dPoint{placed * next}) >= spacing; })
                    .value_or(false);
            };
            const auto found = std::ranges::find_if(ticks, visible);
            return found == ticks.end() ? std::nullopt : std::optional{*found};
        });
    });
}

auto logarithmic(const rhino_component& component) noexcept -> bool { return component.curve.kind == rhino_scale_curve_kind_logarithmic; }

}

// --- [INCREMENTS]

auto tick_of(const scene::Reader& reader, std::uint32_t component, bool major) -> std::optional<double> {
    const scene::Rows& rows = reader.rows();
    const rhino_component& row = rows.components[component];
    auto ticks = rulers_of(rows, reader.part(), component)
                 | std::views::transform([&](const Located_ruler& location) {
                       const rhino_ruler& ruler = location.row;
                       return visible_tick(reader.at(rows.owners[location.primitive]), ruler, reader.list().values[component].current, major ? ruler.spacing : ruler.tick_spacing);
                   })
                 | std::views::join;
    const auto shown = ticks.begin();
    return shown == ticks.end() || (logarithmic(row) && row.range.t0 <= 0.0) ? std::nullopt : std::optional{logarithmic(row) ? 1.0 + (*shown / row.range.t0) : *shown};
}

auto increment_of(const scene::Reader& reader, std::uint32_t component) -> double {
    const rhino_component& row = reader.rows().components[component];
    return magic_enum::enum_flags_test(row.flags, rhino_component_flags_adaptive) ? tick_of(reader, component).value_or(row.increment) : row.increment;
}

auto steps_of(const rhino_component& component, double increment, double value) -> std::optional<double> {
    const bool ratio = logarithmic(component);
    const double origin = component.origin;
    const auto measured = [&] {
        const double base = std::fabs(origin);
        const double at = std::fabs(value);
        const double delta = at - base;
        const double distance = std::fabs(delta) <= base * 0.5 ? std::log1p(delta / base) : std::log(at) - std::log(base);
        return distance / std::log(increment);
    };
    const auto steps = [&] {
        const double delta = value - origin;
        const double count = ratio ? measured() : (std::isfinite(delta) ? delta / increment : value / increment - origin / increment);
        return std::isfinite(count) ? std::optional{count} : std::nullopt;
    };
    const bool usable = std::isfinite(increment) && (ratio ? increment > 1.0 && std::fabs(origin) > 0.0 && std::fabs(value) > 0.0 && std::signbit(origin) == std::signbit(value) : increment > 0.0);
    return usable ? steps() : std::nullopt;
}

auto round_to(const rhino_component& component, double increment, double value, double steps) -> double {
    return steps_of(component, increment, value)
        .transform([&component, increment, steps, value](double held) {
            const double count = std::round(held + steps);
            const auto multiplied = [&] {
                const double factor = std::pow(increment, count);
                return std::isnormal(factor) ? component.origin * factor : std::copysign(std::exp(std::fma(count, std::log(increment), std::log(std::fabs(component.origin)))), component.origin);
            };
            const double placed = logarithmic(component) ? multiplied() : std::fma(count, increment, component.origin);
            return std::isnan(placed) ? value : placed;
        })
        .value_or(value);
}

auto crosses_step(const scene::Rows& rows, std::uint32_t component, double from, double to) -> bool {
    const rhino_component& row = rows.components[component];
    const rhino_format& format = rows.formats[row.format];
    const auto step = [&row](double value) { return std::round(steps_of(row, row.increment, value).value_or(value)); };
    return (format.kind == rhino_format_kind_item || (format.kind == rhino_format_kind_number && format.digits == 0)) && std::islessgreater(step(from), step(to));
}

// --- [VALUES]

auto step_value(const scene::List& list, std::uint32_t component, double value, double steps) -> double {
    const rhino_component& row = list.rows->components[component];
    const double stepped = round_to(row, row.increment, value, steps);
    const double round = row.range.t1 - row.range.t0 + row.increment;
    const bool turns = list.rows->formats[row.format].kind == rhino_format_kind_item && std::isnormal(round);
    return turns ? stepped - (round * std::floor((stepped - row.range.t0) / round)) : scene::scale_of(row).wrapped(stepped);
}

auto increments_across(const scene::List& list, std::uint32_t component) -> double {
    const rhino_component& row = list.rows->components[component];
    const auto soft = std::bit_cast<ON_Interval>(row.soft);
    const ON_Interval shown = soft.IsInterval() ? soft : std::bit_cast<ON_Interval>(row.range);
    return std::max(steps_of(row, row.increment, shown.Max())
                        .and_then([&row, &shown](double high) { return steps_of(row, row.increment, shown.Min()).transform([high](double low) { return high - low; }); })
                        .value_or(0.0),
        0.0);
}

auto rest_of(const scene::List_snapshot& list, std::uint32_t component) -> std::optional<double> {
    const std::span<const rhino_scalar> rest = scene::slice(list.rows->scalars, list.rows->components[component].rest);
    return rest.empty() ? std::nullopt : std::optional{rest.front().constant};
}

auto gear_of(std::uint32_t modifiers) -> double {
    const CRhinoAppModelAidSettings& aids = RhinoApp().AppSettings().ModelAidSettings();
    const auto ratio = [&aids, modifiers](NSEventModifierFlags flag, double step) {
        return (static_cast<NSEventModifierFlags>(modifiers) & flag) != 0U && std::isnormal(aids.m_nudge_key_step) && std::isnormal(step) ? step / aids.m_nudge_key_step : 1.0;
    };
    return ratio(NSEventModifierFlagShift, aids.m_shift_nudge_key_step) * ratio(NSEventModifierFlagCommand, aids.m_ctrl_nudge_key_step);
}

}
