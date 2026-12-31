#pragma once

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <flat_set>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include <magic_enum/magic_enum_flags.hpp>

#include "data/outcomes/borrowed.hxx"
#include "rhino/enumerations.hxx"
#include "rhino/geometry.h"
#include "rhino/geometry.hxx"

#include "display_lists.h"
#include "rows.hxx"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

class Reader;

struct Scale {
    ON_Interval range;
    rhino_scale_curve curve{};
    bool mirrored{};

    auto side_of(double value) const -> ON_Interval {
        const double low = range.Min();
        const double high = range.Max();
        return !mirrored ? range : low <= 0.0 ? ON_Interval{-high, high} : value < 0.0 ? ON_Interval{-high, -low} : ON_Interval{low, high};
    }

    auto warped(double value, bool inverse = false) const -> double;

    auto bounded() const -> Scale {
        const bool low = ON_IsValid(range[0]);
        const bool high = ON_IsValid(range[1]);
        return {
            .range = low && high ? range
                     : low       ? ON_Interval{range[0], range[0] + 1.0}
                     : high      ? ON_Interval{range[1] - 1.0, range[1]}
                                 : ON_Interval{0.0, 1.0},
            .curve = curve,
            .mirrored = mirrored
        };
    }

    auto reach() const -> ON_Interval { return ON_Interval{warped(range[0]), warped(range[1])}; }

    auto fraction_of(double value) const -> double { return reach().NormalizedParameterAt(warped(value)); }

    auto value_at(double fraction) const -> std::optional<double> {
        const ON_Interval held = reach();
        return std::isnormal(held.Length()) ? std::optional{warped(held.ParameterAt(fraction), true)} : std::nullopt;
    }

    auto wrapped(double value) const -> double {
        const double period = curve.parameter;
        const ON_Interval side = side_of(value);
        return curve.kind == rhino_scale_curve_kind_periodic && std::isnormal(period) ? value - (period * std::floor((value - range.Min()) / period)) : std::clamp(value, side.Min(), side.Max());
    }
};

struct Track_map {
    Scale input;
    ON_Interval output;

    auto fraction_of(double station) const -> std::optional<double>;
    auto station_at(double fraction) const -> std::optional<double>;
};

struct Track {
    std::shared_ptr<const ON_Curve> curve;
    Scale scale;
    std::vector<Track_map> maps{};
    bool by_length;
    bool closed;

    auto fraction_of(double station) const -> std::optional<double>;
    auto station_at(double fraction) const -> std::optional<double>;
};

struct Snap_track {
    rhino_snap_curve row;
    Track track;
    ON_NurbsCurve placed{};
    int form{};
};

struct Track_key {
    std::uint64_t defined;
    std::uint64_t values;

    auto operator==(const Track_key&) const -> bool = default;
};

struct Keyed_track {
    Track_key key;
    std::optional<Track> track;
};

struct View;

struct Part_frame {
    ON_Xform xform;
    ON_Xform sized;
    ON_Xform inverse;
    ON_3dPoint origin{};
    ON_3dVector offset{};
    double rotation{};
    double point{};
    bool ahead{};

    auto placed(std::uint32_t copy) const -> ON_Xform;

    auto origin_at(std::uint32_t copy) const -> ON_3dPoint { return copy == 0U ? origin : sized * ON_3dPoint{static_cast<double>(copy) * offset}; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ROWS]

inline auto scale_of(const rhino_component& component) -> Scale {
    return {.range = std::bit_cast<ON_Interval>(component.range), .curve = component.curve, .mirrored = magic_enum::enum_flags_test(component.flags, rhino_component_flags_mirrored)};
}

auto sample(const Reader& reader, std::uint32_t row, std::span<const double> values, std::span<ON_3dPoint> points, std::span<ON_3dVector> tangents) -> void;

auto track_of(const Reader& reader [[clang::lifetimebound]], std::uint32_t index) -> std::optional<const Track&>;

auto point_of(const Track& track, double value) -> std::optional<ON_3dPoint>;

inline auto axes_of(const ON_Plane& plane) { return std::array{plane.xaxis, plane.yaxis, plane.zaxis}; }

inline auto frame_of(const rhino_plane& plane) -> ON_Plane {
    return ON_Plane{std::bit_cast<ON_3dPoint>(plane.origin), std::bit_cast<ON_3dVector>(plane.xaxis), std::bit_cast<ON_3dVector>(plane.yaxis)};
}

constexpr auto rides(const rhino_motion& motion) noexcept -> bool { return motion.kind == rhino_motion_kind_along || motion.kind == rhino_motion_kind_outward; }

inline auto stated_track_of(const Rows& rows [[clang::lifetimebound]], const rhino_motion& motion) -> std::optional<const rhino_track&> {
    return data::outcomes::borrowed(rides(motion) ? &rows.tracks[motion.track] : nullptr);
}

constexpr auto moves_plane(const rhino_motion& motion) noexcept -> bool { return !rides(motion) && motion.components.count >= plane_components; }

constexpr auto turns_about_origin(const rhino_motion& motion) noexcept -> bool {
    return moves_plane(motion) && motion.kind == rhino_motion_kind_rotate && magic_enum::enum_flags_test(motion.flags, rhino_motion_flags_about_origin);
}

auto plane_at(std::invocable<std::size_t> auto component) -> ON_Plane {
    const auto at = [&component](std::size_t first) { return ON_3dVector{component(first), component(first + 1U), component(first + 2U)}; };
    return ON_Plane{ON_3dPoint{at(0U)}, at(coordinates), at(2U * coordinates)};
}

inline auto drag_motions(const Rows& rows [[clang::lifetimebound]], std::optional<std::uint32_t> part) -> std::span<const rhino_motion> {
    return drag_slice(rows, part, rows.motions, &rhino_drag::motions);
}

// --- [MOTIONS]

auto frame_at(const Reader& reader, const rhino_place& origin, const rhino_vector& xaxis, const rhino_vector& yaxis) -> ON_Plane;

auto frame_at(const Reader& reader, const rhino_motion& motion) -> ON_Plane;

auto motion_value_of(const Reader& reader, const rhino_motion& motion, std::size_t index, double value) -> double;

auto station_of(const Reader& reader, const rhino_motion& motion) -> ON_Plane;

auto along_track(const Reader& reader, const rhino_motion& motion, const ON_Plane& plane, double value, bool follows) -> std::optional<ON_Xform>;

auto pull_of(const Reader& reader) -> ON_2dVector;

auto motion_of(const Reader& reader, const rhino_motion& motion, std::span<const double> values) -> ON_Xform;

auto part_frame_of(const Reader& reader, const View& view) -> Part_frame;

auto sight_alignment(const Reader& reader, const ON_3dVector& axis) -> std::optional<double>;

auto faces_eye(const Reader& reader) -> bool;

// --- [PRIMITIVES]

auto curve_of(const Reader& reader, const rhino_track& track) -> std::shared_ptr<const ON_Curve>;

// --- [CURVES]

auto curve_through(const std::ranges::sized_range auto& source, const rhino_curve& curve) -> std::unique_ptr<ON_Curve> {
    const bool closed = magic_enum::enum_flags_test(curve.flags, rhino_curve_flags_closed);
    ON_3dPointArray points;
    const int count = values::assign_range(points, source) ? points.Count() : 0;
    const int distinct = closed && count > 1 && points[0] == points[count - 1] ? count - 1 : count;
    const auto linear = [&] -> std::unique_ptr<ON_Curve> {
        const auto finish = [&] {
            points.Append(points[0]);
            return std::make_unique<ON_PolylineCurve>(points);
        };
        return !closed || points[0] == points[count - 1] ? std::make_unique<ON_PolylineCurve>(points) : points.Reserve(static_cast<std::size_t>(count) + 1U) == nullptr ? nullptr : finish();
    };
    const auto nonlinear = [&] -> std::unique_ptr<ON_Curve> {
        const int usable_degree = std::min(curve.degree, closed ? distinct : count - 1);
        const auto control = [&] -> std::unique_ptr<ON_Curve> {
            auto nurbs = std::make_unique<ON_NurbsCurve>();
            const bool made =
                closed ? nurbs->CreatePeriodicUniformNurbs(3, usable_degree + 1, distinct, points.Array()) : nurbs->CreateClampedUniformNurbs(3, usable_degree + 1, count, points.Array());
            return made ? std::unique_ptr<ON_Curve>{std::move(nurbs)} : nullptr;
        };
        const int interpolated_degree = closed && usable_degree > 3 && usable_degree % 2 == 0 ? usable_degree - 1 : usable_degree;
        return magic_enum::enum_flags_test(curve.flags, rhino_curve_flags_interpolated) ? std::unique_ptr<ON_Curve>{RhinoInterpCurve(interpolated_degree, points, nullptr, nullptr, closed ? 3 : 0)}
                                                                                        : control();
    };
    return distinct < 2 ? nullptr : curve.degree <= 1 || (closed && distinct < 3) ? linear() : nonlinear();
}

// --- [TRACKS]

auto fractions_of(const Track& track, const ON_Interval& drawn) -> std::optional<ON_Interval>;

auto position_of(const Track& track, double fraction) -> double;

auto parameter_at(const Track& track, double position) -> double;

auto parameters_of(const Track& track, std::ranges::forward_range auto values) -> std::vector<double> {
    auto positions = values | std::views::transform([&track](double value) {
        return track.fraction_of(value).transform([&track](double fraction) { return position_of(track, fraction); }).value_or(ON_UNSET_VALUE);
    });
    const auto by_length = [&] {
        const auto lengths = positions | std::ranges::to<std::vector>();
        const auto measured = [&track](std::span<const double> ordered) {
            const auto batched = [&] {
                std::vector<double> found(ordered.size());
                const bool mapped = !ordered.empty() && track.curve->GetNormalizedArcLengthPoints(static_cast<int>(ordered.size()), ordered.data(), found.data());
                return mapped ? std::move(found) : std::vector<double>(ordered.size(), ON_UNSET_VALUE);
            };
            return ordered.size() == 1U ? std::vector{parameter_at(track, ordered.front())} : batched();
        };
        const auto reordered = [&] {
            const auto ordered = (lengths | std::views::filter(ON_IsValid) | std::ranges::to<std::flat_set<double>>()).extract();
            const auto found = measured(ordered);
            return lengths | std::views::transform([&](double length) {
                return ON_IsValid(length) ? found[static_cast<std::size_t>(std::ranges::lower_bound(ordered, length) - ordered.begin())] : ON_UNSET_VALUE;
            }) | std::ranges::to<std::vector>();
        };
        return std::ranges::all_of(lengths, ON_IsValid) && std::ranges::adjacent_find(lengths, std::ranges::greater_equal{}) == lengths.end() ? measured(lengths) : reordered();
    };
    const auto by_domain = [domain = track.curve->Domain()](double position) { return ON_IsValid(position) ? domain.ParameterAt(position) : ON_UNSET_VALUE; };
    return track.by_length ? by_length() : positions | std::views::transform(by_domain) | std::ranges::to<std::vector>();
}

}
