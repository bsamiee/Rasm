#include "steps.hpp"

#import <AppKit/NSEvent.h>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>

#include "data/outcomes/overloaded.hpp"
#include "inversions.hpp"
#include "magnets.hpp"
#include "pointers.hpp"
#include "rhino/identities.h"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/lists/evaluations.hpp"
#include "rhino/widgets/lists/lists.hpp"
#include "rhino/widgets/lists/readers.hpp"
#include "rhino/widgets/lists/rows.hpp"
#include "rhino/widgets/lists/values.hpp"
#include "rhino/widgets/motion/motions.hpp"
#include "rhino/widgets/motion/rails.hpp"
#include "rhino/widgets/primitives/rulers.hpp"

using data::outcomes::Overloaded;

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Measured_ruler {
    Reader reader;
    std::reference_wrapper<const rhino_ruler> ruler;
    std::reference_wrapper<const Marks> marks;
    std::optional<const rhino_motion&> motion;
    std::size_t offset;
    std::uint32_t owner;

    auto station_of(double value) const -> double {
        return motion.transform([&](const rhino_motion& placed) { return motion_value_of(reader, placed, offset, value); }).value_or(value);
    }

    auto value_at(double station) const -> std::optional<double> {
        return motion.transform([&](const rhino_motion& placed) { return motion_input_of(reader, placed, offset, station); }).value_or(std::optional{station});
    }
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto measured_rulers(const Reader& reader, std::uint32_t component) {
    return rulers_of(reader.rows(), reader.part(), component) | std::views::filter([reader](const Located_ruler& item) {
        const auto& cache = reader.cache(item.primitive);
        return cache.marks.key && cache.marks.key->ruler == cache.key && !cache.marks.stations.empty();
    }) | std::views::transform([reader, component](const Located_ruler& item) {
        const rhino_ruler& ruler = item.row;
        const auto motions = drag_motions(reader.rows(), reader.part());
        const auto related = [&](const rhino_motion& motion) { return motion.kind == rhino_motion_kind_along && motion.rail == ruler.rail && contains(motion.components, component); };
        const auto found = std::ranges::find_if(motions, related);
        const auto motion = found == motions.end() ? std::nullopt : std::optional<const rhino_motion&>{*found};
        return Measured_ruler{
            .reader = reader,
            .ruler = ruler,
            .marks = reader.cache(item.primitive).marks,
            .motion = motion,
            .offset = motion.transform([component](const rhino_motion& placed) { return component - placed.components.first; }).value_or(0U),
            .owner = reader.rows().owners[item.primitive]
        };
    });
}

auto logarithmic(const rhino_component& component) noexcept -> bool { return component.curve.kind == rhino_scale_curve_kind_logarithmic; }

}

auto tick_of(const Reader& reader, std::uint32_t component, bool major) -> std::optional<double> {
    const double current = reader.list().values[component].current;
    const bool ratio = logarithmic(reader.rows().components[component]);
    auto increments = measured_rulers(reader, component) | std::views::transform([&](const Measured_ruler& measured) {
        const double target = measured.station_of(current);
        const auto distance = [&](const auto& pair) { return std::fabs(target - std::midpoint(std::get<0>(pair), std::get<1>(pair))); };
        auto pairs = measured.marks.get().stations
                     | std::views::filter([major](const Ruler_station& tick) { return !major || tick.major; })
                     | std::views::transform(&Ruler_station::value)
                     | std::views::pairwise;
        const auto nearest = std::ranges::min_element(pairs, {}, distance);
        const auto regular = [&] {
            return measured.marks.get().tick_graduation.and_then([&](std::size_t grade) -> std::optional<std::pair<double, double>> {
                const rhino_graduation& graduation = slice(reader.rows().graduations, measured.ruler.get().graduations)[grade];
                const double first = measured.marks.get().stations.front().value;
                return graduation.marks.count == 0U && !major ? std::optional{std::pair{first, first + graduation.step}} : std::nullopt;
            });
        };
        const auto around = nearest == pairs.end() ? regular() : std::optional{std::pair{std::get<0>(*nearest), std::get<1>(*nearest)}};
        return around.and_then([&](const auto& interval) {
            return measured.value_at(interval.first).and_then([&](double first) {
                return measured.value_at(interval.second).and_then([&](double second) {
                    const auto [low, high] = std::ranges::minmax({std::fabs(first), std::fabs(second)});
                    const double step = ratio && low > 0.0 && std::signbit(first) == std::signbit(second) ? high / low : ratio ? 0.0 : std::fabs(second - first);
                    return ON_IsValid(step) && step > (ratio ? 1.0 : 0.0) ? std::optional{step} : std::nullopt;
                });
            });
        });
    }) | std::views::join;
    const auto found = increments.begin();
    return found == increments.end() ? std::nullopt : std::optional{*found};
}

auto tick_value_of(const Reader& reader, std::uint32_t component, double value, bool major) -> std::optional<double> {
    struct Tick {
        double value;
        double distance;
    };

    const ON_Interval allowed = scale_of(reader.rows().components[component]).side_of(value);
    const auto closer = [](std::optional<Tick> nearest, const Tick& tick) static { return !nearest || tick.distance < nearest->distance ? std::optional{tick} : nearest; };
    auto candidates = measured_rulers(reader, component) | std::views::transform([&](const Measured_ruler& measured) -> std::optional<Tick> {
        const auto ruler = reader.at(measured.owner);
        return track_of(ruler, measured.ruler.get().rail).and_then([&](const Track& track) {
            return track.fraction_of(measured.station_of(value)).and_then([&](double sought) {
                const auto station = [&](const Ruler_station& tick) {
                    return track.fraction_of(tick.value).and_then([&](double fraction) {
                        const double winding = track.closed ? std::round(sought - fraction) : 0.0;
                        const auto authored = winding == 0.0 ? std::optional{tick.value} : track.station_at(fraction + winding);
                        return authored.and_then([&](double placed) { return measured.value_at(placed); }).and_then([&](double snapped) -> std::optional<Tick> {
                            return allowed.Includes(snapped) ? std::optional{Tick{.value = snapped, .distance = std::fabs(sought - fraction - winding)}} : std::nullopt;
                        });
                    });
                };
                auto eligible =
                    measured.marks.get().stations | std::views::filter([major](const Ruler_station& tick) { return !major || tick.major; }) | std::views::transform(station) | std::views::join;
                return std::ranges::fold_left(eligible, std::optional<Tick>{}, closer);
            });
        });
    }) | std::views::join;
    return std::ranges::fold_left(candidates, std::optional<Tick>{}, closer).transform([](const Tick& nearest) { return nearest.value; });
}

auto increment_of(const Reader& reader, std::uint32_t component) -> double {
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

auto crosses_step(const Rows& rows, std::uint32_t component, double from, double to) -> bool {
    const rhino_component& row = rows.components[component];
    const auto step = [&row](double value) { return std::round(steps_of(row, row.increment, value).value_or(value)); };
    return discrete(rows.formats[row.format]) && std::islessgreater(step(from), step(to));
}

auto step_value(const List& list, std::uint32_t component, double value, double steps) -> double {
    const rhino_component& row = list.rows->components[component];
    const Scale scale = scale_of(row);
    const double period = std::fabs(scale.range.Length()) + row.increment;
    const bool wraps = list.rows->formats[row.format].kind == rhino_format_kind_item && row.increment > 0.0 && std::isnormal(period);
    const auto curve = wraps ? rhino_scale_curve{.parameter = period, .kind = rhino_scale_curve_kind_periodic, .reserved = 0U} : scale.curve;
    return Scale{.range = scale.range, .curve = curve, .mirrored = scale.mirrored}.wrapped(round_to(row, row.increment, value, steps));
}

auto increments_across(const List& list, std::uint32_t component) -> double {
    const rhino_component& row = list.rows->components[component];
    const auto soft = std::bit_cast<ON_Interval>(row.soft);
    const ON_Interval shown = soft.IsInterval() ? soft : std::bit_cast<ON_Interval>(row.range);
    return std::max(steps_of(row, row.increment, shown.Max())
                        .and_then([&row, &shown](double high) { return steps_of(row, row.increment, shown.Min()).transform([high](double low) { return std::fabs(high - low); }); })
                        .value_or(0.0),
        0.0);
}

auto rest_of(const List_snapshot& list, std::uint32_t component) -> std::optional<double> {
    const std::span<const rhino_scalar> rest = slice(list.rows->scalars, list.rows->components[component].rest);
    return rest.empty() ? std::nullopt : std::optional{rest.front().constant};
}

auto gear_of(std::uint32_t modifiers) -> double {
    const CRhinoAppModelAidSettings& aids = RhinoApp().AppSettings().ModelAidSettings();
    const auto ratio = [&aids, modifiers](NSEventModifierFlags flag, double step) {
        return (static_cast<NSEventModifierFlags>(modifiers) & flag) != 0U && std::isnormal(aids.m_nudge_key_step) && std::isnormal(step) ? step / aids.m_nudge_key_step : 1.0;
    };
    return ratio(NSEventModifierFlagShift, aids.m_shift_nudge_key_step) * ratio(NSEventModifierFlagCommand, aids.m_ctrl_nudge_key_step);
}

auto format_of(const List& list, std::uint32_t component) -> const rhino_format& { return list.rows->formats[list.rows->components[component].format]; }

auto stepped_component(const List& list, std::uint32_t part) -> std::optional<std::uint32_t> {
    const rhino_range step = list.rows->parts[part].step;
    return step.count == 0U ? std::nullopt : std::optional{step.first};
}

// --- [GRIDS]

auto Snap_grid::snapped(const ON_3dPoint& point) const -> ON_3dPoint {
    return visit(Overloaded{
        [&point](const ON_Line& rail) {
            double location{};
            return rail.ClosestPointTo(point, &location) ? point + (std::round(location) - location) * rail.Direction() : point;
        },
        [&point](const Planar_grid& grid) {
            const ON_3dVector from_grid = point - grid.plane.origin;
            const double x = from_grid * grid.plane.xaxis;
            const double y = from_grid * grid.plane.yaxis;
            return point + (stepped(x, grid.spacing) - x) * grid.plane.xaxis + (stepped(y, grid.spacing) - y) * grid.plane.yaxis;
        }
    });
}

}
