#include "rails.hpp"

#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/overloaded.hpp"
#include "rhino/enumerations.hpp"
#include "rhino/widgets/drawing/views.hpp"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/lists/evaluations.hpp"
#include "rhino/widgets/lists/readers.hpp"
#include "rhino/widgets/lists/rows.hpp"
#include "scalars.hpp"

using data::outcomes::Overloaded;

namespace rhino::widgets {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RAILS]

auto Scale::warped(double value, bool inverse) const -> double {
    switch (curve.kind) {
    case rhino_scale_curve_kind_linear:
    case rhino_scale_curve_kind_periodic:
        return value;
    case rhino_scale_curve_kind_logarithmic:
        return inverse ? std::exp(value) : std::log(value);
    case rhino_scale_curve_kind_symmetric_logarithmic:
        return std::copysign(inverse ? curve.parameter * std::expm1(std::fabs(value)) : std::log1p(std::fabs(value) / curve.parameter), value);
    case rhino_scale_curve_kind_power:
        return std::copysign(std::pow(std::fabs(value), inverse ? 1.0 / curve.parameter : curve.parameter), value);
    }
    __builtin_verbose_trap("drawing", "scale curve outside rhino_scale_curve_kind");
}

namespace {

auto valid_number(double value) -> std::optional<double> { return ON_IsValid(value) ? std::optional{value} : std::nullopt; }

}

auto Rail_map::fraction_of(double station) const -> std::optional<double> {
    const auto domain = input.reach();
    const auto fraction = domain.NormalizedParameterAt(input.warped(station));
    return std::isnormal(domain.Length()) && std::isnormal(output.Length()) && ON_IsValid(fraction) ? valid_number(output.ParameterAt(fraction)) : std::nullopt;
}

auto Rail_map::station_at(double fraction) const -> std::optional<double> {
    return std::isnormal(output.Length()) ? input.value_at(output.NormalizedParameterAt(fraction)).and_then(valid_number) : std::nullopt;
}

auto Track::fraction_of(double station) const -> std::optional<double> {
    return std::ranges::fold_left(maps, valid_number(station), [](std::optional<double> value, const Rail_map& map) static {
        return value.and_then(std::bind_front(&Rail_map::fraction_of, std::cref(map)));
    }).and_then([this](double mapped) { return valid_number(scale.fraction_of(mapped)); });
}

auto Track::station_at(double fraction) const -> std::optional<double> {
    return std::ranges::fold_left(maps | std::views::reverse, scale.value_at(fraction).and_then(valid_number), [](std::optional<double> value, const Rail_map& map) static {
        return value.and_then(std::bind_front(&Rail_map::station_at, std::cref(map)));
    });
}

auto station_maps(const Reader& reader, const rhino_rail& rail) -> std::vector<Rail_map> {
    return slice(reader.rows().rail_maps, rail.mappings) | std::views::transform([&](const rhino_rail_map& map) {
        return Rail_map{.input = {.range = ON_Interval{map.domain.t0, map.domain.t1}, .curve = map.curve}, .output = ON_Interval{evaluate(reader, map.from), evaluate(reader, map.to)}};
    }) | std::ranges::to<std::vector>();
}

// --- [CURVES]

auto curve_of(const Reader& reader, const rhino_rail& rail) -> std::shared_ptr<const ON_Curve> {
    return rail.places.count != 0U ? std::shared_ptr<const ON_Curve>{curve_through(places_of(reader, rail.places), rail.degree, rail.path_flags)}
                                   : reader.rows().geometries[rail.geometry].visit<std::shared_ptr<const ON_Curve>>(
                                         Overloaded{[](const std::shared_ptr<const ON_Curve>& curve) static { return curve; }, [](const auto&) static { return nullptr; }});
}

// --- [TRACKS]

auto fractions_of(const Track& track, const ON_Interval& drawn) -> std::optional<ON_Interval> {
    return track.fraction_of(drawn[0]).and_then([&](double first) {
        return track.fraction_of(drawn[1]).transform(
            [&](double last) { return track.closed ? ON_Interval{first, std::clamp(last, first - 1.0, first + 1.0)} : ON_Interval{std::clamp(first, 0.0, 1.0), std::clamp(last, 0.0, 1.0)}; });
    });
}

auto position_of(const Track& track, double fraction) -> double { return track.closed ? fraction - std::floor(fraction) : std::clamp(fraction, 0.0, 1.0); }

auto parameter_at(const Track& track, double position) -> double {
    double parameter = ON_UNSET_VALUE;
    return !track.by_length || position <= 0.0 || position >= 1.0           ? track.curve->Domain().ParameterAt(position)
           : track.curve->GetNormalizedArcLengthPoint(position, &parameter) ? parameter
                                                                            : ON_UNSET_VALUE;
}

namespace {

auto parameter_of(const Track& track, double value) -> double {
    return track.fraction_of(value).transform([&](double fraction) { return parameter_at(track, position_of(track, fraction)); }).value_or(ON_UNSET_VALUE);
}

auto point_at(const ON_Curve& curve, double parameter) -> ON_3dPoint { return ON_IsValid(parameter) ? curve.PointAt(parameter) : ON_3dPoint::UnsetPoint; }

}

auto track_of(const Reader& reader [[clang::lifetimebound]], std::uint32_t index) -> std::optional<const Track&> {
    const rhino_rail& rail = reader.rows().rails[index];
    const auto built = [&](const Track_key&) {
        auto curve = curve_of(reader, rail);
        const bool closed = curve && curve->IsClosed();
        return curve ? std::optional{Track{
                           .curve = std::move(curve),
                           .scale = {.range = ON_Interval{evaluate(reader, rail.from), evaluate(reader, rail.to)}, .curve = rail.curve},
                           .maps = station_maps(reader, rail),
                           .by_length = magic_enum::enum_flags_test(rail.flags, rhino_rail_flags_by_length),
                           .closed = closed
                       }}
                     : std::nullopt;
    };
    const Rail_track& held = current(reader.evaluation().tracks[index][std::to_underlying(reader.source())], Track_key{.defined = reader.list().defined, .values = digest_of(reader, rail)}, built);
    return held.track ? std::optional<const Track&>{*held.track} : std::nullopt;
}

auto sample(const Reader& reader, std::uint32_t rail, std::span<const double> values, std::span<ON_3dPoint> points, std::span<ON_3dVector> tangents) -> void {
    const std::optional<const Track&> track = track_of(reader, rail);
    const auto batch = track && values.size() > 1U ? parameters_of(*track, values) : std::vector<double>{};
    std::ranges::for_each(std::views::zip(std::views::indices(values.size()), points, tangents), [&](const auto& entry) {
        auto [index, point, tangent] = entry;
        const double parameter = !track ? ON_UNSET_VALUE : batch.empty() ? parameter_of(*track, values[index]) : batch[index];
        const bool evaluated = ON_IsValid(parameter) && track->curve->EvTangent(parameter, point, tangent);
        point = evaluated ? point : ON_3dPoint::UnsetPoint;
        tangent = evaluated ? tangent : ON_3dVector::ZeroVector;
    });
}

auto point_of(const Track& track, double value) -> std::optional<ON_3dPoint> { return valid(point_at(*track.curve, parameter_of(track, value))); }

}
