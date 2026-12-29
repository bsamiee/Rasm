#include "motions.hxx"

#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/overloaded.hxx"
#include "display_lists.h"
#include "display_lists.hxx"
#include "evaluations.hxx"
#include "rhino/enumerations.hxx"
#include "rhino/geometry.h"
#include "rhino/widgets/drawing/views.hxx"
#include "rows.hxx"
#include "scalars.hxx"

using data::outcomes::Overloaded;

namespace rhino::widgets {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SCALES]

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

auto Track_map::fraction_of(double station) const -> std::optional<double> {
    const auto domain = input.reach();
    const auto fraction = domain.NormalizedParameterAt(input.warped(station));
    return std::isnormal(domain.Length()) && std::isnormal(output.Length()) && ON_IsValid(fraction) ? valid_number(output.ParameterAt(fraction)) : std::nullopt;
}

auto Track_map::station_at(double fraction) const -> std::optional<double> {
    return std::isnormal(output.Length()) ? input.value_at(output.NormalizedParameterAt(fraction)).and_then(valid_number) : std::nullopt;
}

auto Track::fraction_of(double station) const -> std::optional<double> {
    return std::ranges::fold_left(maps, valid_number(station), [](std::optional<double> value, const Track_map& map) static {
        return value.and_then(std::bind_front(&Track_map::fraction_of, std::cref(map)));
    }).and_then([this](double mapped) { return valid_number(scale.fraction_of(mapped)); });
}

auto Track::station_at(double fraction) const -> std::optional<double> {
    return std::ranges::fold_left(maps | std::views::reverse, scale.value_at(fraction).and_then(valid_number), [](std::optional<double> value, const Track_map& map) static {
        return value.and_then(std::bind_front(&Track_map::station_at, std::cref(map)));
    });
}

namespace {

auto station_maps(const Reader& reader, const rhino_track& track) -> std::vector<Track_map> {
    return slice(reader.rows().track_maps, track.mappings) | std::views::transform([&](const rhino_track_map& map) {
        return Track_map{.input = {.range = ON_Interval{map.domain.t0, map.domain.t1}, .curve = map.curve}, .output = ON_Interval{evaluate(reader, map.from), evaluate(reader, map.to)}};
    }) | std::ranges::to<std::vector>();
}

}

// --- [CURVES]

auto curve_of(const Reader& reader, const rhino_track& track) -> std::shared_ptr<const ON_Curve> {
    return track.path.places.count != 0U ? std::shared_ptr<const ON_Curve>{curve_through(places_of(reader, track.path.places), track.path)}
                                         : reader.rows().geometries[track.geometry].visit<std::shared_ptr<const ON_Curve>>(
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
    const rhino_track& track = reader.rows().tracks[index];
    const auto built = [&](const Track_key&) {
        auto curve = curve_of(reader, track);
        const bool closed = curve && curve->IsClosed();
        return curve ? std::optional{Track{
                           .curve = std::move(curve),
                           .scale = {.range = ON_Interval{evaluate(reader, track.from), evaluate(reader, track.to)}, .curve = track.curve},
                           .maps = station_maps(reader, track),
                           .by_length = track.by_length,
                           .closed = closed
                       }}
                     : std::nullopt;
    };
    const Keyed_track& held = current(reader.evaluation().tracks[index][std::to_underlying(reader.source())], Track_key{.defined = reader.list().defined, .values = digest_of(reader, track)}, built);
    return held.track ? std::optional<const Track&>{*held.track} : std::nullopt;
}

auto sample(const Reader& reader, std::uint32_t row, std::span<const double> values, std::span<ON_3dPoint> points, std::span<ON_3dVector> tangents) -> void {
    const std::optional<const Track&> track = track_of(reader, row);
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

namespace {

auto framed(const ON_Plane& plane) -> ON_Xform { return ON_Xform{plane.origin, plane.xaxis, plane.yaxis, plane.zaxis}; }

auto motion_at(const Reader& reader, const rhino_motion& motion, std::invocable<std::size_t> auto value_at) -> ON_Xform {
    const auto value = [&](std::size_t index) { return motion_value_of(reader, motion, index, value_at(index)); };
    const auto moves = [&motion](std::uint32_t axis) { return (motion.axes & (1U << axis)) != 0U; };
    const auto amount = [&](std::uint32_t axis, double idle) {
        const auto rank = static_cast<std::uint32_t>(std::popcount(motion.axes & ((1U << axis) - 1U)));
        return moves(axis) ? value(std::min(rank, motion.components.count - 1U)) : idle;
    };
    const bool follows = magic_enum::enum_flags_test(motion.flags, rhino_motion_flags_follows_tangent);
    const ON_Plane plane = motion.kind == rhino_motion_kind_outward ? station_of(reader, motion) : frame_at(reader, motion);
    const auto rotated = [&] {
        const auto turn = [&, axes = axes_of(plane)](std::uint32_t axis) { return ON_Xform::RotationTransformationFromAngleRadians(amount(axis, 0.0), axes[axis], plane.origin); };
        return std::ranges::fold_left_first(std::views::indices(coordinates) | std::views::filter(moves) | std::views::transform(turn), std::multiplies{}).value_or(ON_Xform::IdentityTransformation);
    };
    const auto raised = [&] {
        const ON_Xform shift = ON_Xform::TranslationTransformation(value(0U) * plane.zaxis);
        return follows ? shift * framed(plane) : shift;
    };
    const auto applied = [&] {
        switch (motion.kind) {
        case rhino_motion_kind_translate:
            return ON_Xform::TranslationTransformation((amount(0U, 0.0) * plane.xaxis) + (amount(1U, 0.0) * plane.yaxis) + (amount(2U, 0.0) * plane.zaxis));
        case rhino_motion_kind_scale:
            return ON_Xform::ScaleTransformation(plane, amount(0U, 1.0), amount(1U, 1.0), amount(2U, 1.0));
        case rhino_motion_kind_rotate:
            return rotated();
        case rhino_motion_kind_along:
            return along_track(reader, motion, plane, value_at(0U), follows).value_or(ON_Xform::IdentityTransformation);
        case rhino_motion_kind_outward:
            return raised();
        }
        __builtin_verbose_trap("drawing", "motion outside rhino_motion_kind");
    };
    return moves_plane(motion) ? ON_Xform::RotationTransformation(frame_of(motion.plane), plane_at(value_at)) : applied();
}

}

// --- [FRAMES]

auto frame_at(const Reader& reader, const rhino_place& origin, const rhino_vector& xaxis, const rhino_vector& yaxis) -> ON_Plane {
    return ON_Plane{place_of(reader, origin), std::bit_cast<ON_3dVector>(xaxis), std::bit_cast<ON_3dVector>(yaxis)};
}

auto frame_at(const Reader& reader, const rhino_motion& motion) -> ON_Plane { return frame_at(reader.in_world(), motion.origin, motion.plane.xaxis, motion.plane.yaxis); }

auto part_frame_of(const Reader& reader, const View& view) -> Part_frame {
    const rhino_part& part = reader.row();
    const Reader world = reader.in_world();
    const auto applied = [&reader, &world](const rhino_motion& motion) {
        return motion_at(world, motion, [&reader, first = motion.components.first](std::size_t index) { return reader.value(first + static_cast<std::uint32_t>(index)); });
    };
    const ON_Xform xform =
        std::ranges::fold_right(slice(reader.rows().motions, part.motions) | std::views::transform(applied), framed(frame_at(world, part.origin, part.xaxis, part.yaxis)), std::multiplies{});
    const ON_3dPoint placed = xform * ON_3dPoint::Origin;
    const bool faces = part.frame_kind == rhino_frame_kind_facing;
    const bool sizes = faces || part.frame_kind == rhino_frame_kind_sized;
    const auto point = view.viewport.and_then([&](const ON_Viewport& viewport) -> std::optional<double> {
        double pixels{};
        return viewport.GetWorldToScreenScale(placed, &pixels) && std::isnormal(pixels) && pixels > 0.0 ? std::optional{reader.evaluation().dpi / pixels} : std::nullopt;
    });
    const auto facing = [&] {
        return view.viewport.transform([&placed](const ON_Viewport& viewport) { return ON_Xform{placed, viewport.CameraX(), viewport.CameraY(), viewport.CameraZ()}; })
            .value_or(ON_Xform::TranslationTransformation(placed - ON_3dPoint::Origin));
    };
    const ON_Xform sized = sizes ? (faces ? facing() : xform) * ON_Xform::DiagonalTransformation(point.value_or(0.0)) : xform;
    return {
        .xform = xform,
        .sized = sized,
        .inverse = sized.Inverse(),
        .origin = placed,
        .offset = place_of(world, part.repeat_offset) - ON_3dPoint::Origin,
        .rotation = evaluate(world, part.repeat_rotation),
        .point = point.value_or(0.0),
        .ahead = !sizes || !view.viewport || (point && (!view.viewport->IsPerspectiveProjection() || (view.projection.camera * placed).z < 0.0))
    };
}

auto Part_frame::placed(std::uint32_t copy) const -> ON_Xform {
    const auto times = static_cast<double>(copy);
    return copy == 0U ? sized
                      : sized * (ON_Xform::TranslationTransformation(times * offset) * ON_Xform::RotationTransformationFromAngleRadians(times * rotation, ON_3dVector::ZAxis, ON_3dPoint::Origin));
}

// --- [MOTIONS]

auto motion_value_of(const Reader& reader, const rhino_motion& motion, std::size_t index, double value) -> double {
    const std::span<const rhino_scalar> spans = slice(reader.rows().scalars, motion.spans);
    const rhino_component& component = reader.rows().components[motion.components.first + index];
    return spans.size() >= (2U * index) + 2U ? std::lerp(evaluate(reader, spans[2U * index]), evaluate(reader, spans[(2U * index) + 1U]), scale_of(component).bounded().fraction_of(value)) : value;
}

auto along_track(const Reader& reader, const rhino_motion& motion, const ON_Plane& plane, double value, bool follows) -> std::optional<ON_Xform> {
    std::array<ON_3dPoint, 1> points{};
    std::array<ON_3dVector, 1> tangents{};
    sample(reader, motion.track, std::array{motion_value_of(reader, motion, 0U, value)}, points, tangents);
    return valid(points.front()).transform([&](const ON_3dPoint& point) {
        const ON_Xform shift = ON_Xform::TranslationTransformation(point - plane.origin);
        const auto turned = [&] {
            ON_Xform rotation;
            rotation.Rotation(plane.xaxis, tangents.front(), plane.origin);
            return shift * rotation;
        };
        return follows && tangents.front().IsNotZero() ? turned() : shift;
    });
}

auto station_of(const Reader& reader, const rhino_motion& motion) -> ON_Plane {
    const ON_Plane stated = frame_at(reader, motion);
    return track_of(reader.in_world(), motion.track)
        .transform([&](const Track& track) {
            const ON_Curve& curve = *track.curve;
            const ON_3dPoint anchor = reader.list().interaction.station.value_or(stated.origin);
            double parameter = 0.0;
            ON_3dPoint point;
            ON_3dVector tangent;
            ON_Plane station;
            return curve.GetClosestPoint(anchor, &parameter) && curve.EvTangent(parameter, point, tangent) && station.CreateFromFrame(point, tangent, stated.zaxis) ? station : stated;
        })
        .value_or(stated);
}

auto motion_of(const Reader& reader, const rhino_motion& motion, std::span<const double> values) -> ON_Xform {
    return motion_at(reader.in_world(), motion, [values](std::size_t index) { return values[index]; });
}

auto pull_of(const Reader& reader) -> ON_2dVector {
    const std::span<const rhino_motion> motions = drag_motions(reader.rows(), reader.part());
    const auto travelled = [&](const rhino_motion& motion) {
        const double value = reader.value(motion.components.first);
        const ON_3dPoint origin = reader.placement().frame.origin;
        const ON_3dPoint local = motion_of(reader, motion, std::array{value}).Inverse() * origin;
        const double next = value + 1.0e-3 * std::max(1.0, std::fabs(value));
        return screen_line(reader.evaluation().screen, ON_Line{origin, motion_of(reader, motion, std::array{next}) * local})
            .transform([](const ON_Line& line) static { return ON_2dVector{line.Direction()}.UnitVector(); })
            .value_or(ON_2dVector::ZeroVector);
    };
    return motions.size() == 1U && motions.front().components.count == 1U ? travelled(motions.front()) : ON_2dVector::ZeroVector;
}

auto sight_alignment(const Reader& reader, const ON_3dVector& axis) -> std::optional<double> {
    return reader.evaluation().view.viewport.and_then([&](const ON_Viewport& view) {
        const Part_frame& placed = reader.placement().frame;
        const ON_Plane frame = frame_at(reader.in_world(), reader.row().origin, reader.row().xaxis, reader.row().yaxis);
        ON_3dVector direction = placed.xform * ON_3dVector{axis * frame.xaxis, axis * frame.yaxis, axis * frame.zaxis};
        ON_3dVector sight = view.IsPerspectiveProjection() ? view.CameraLocation() - placed.origin : view.CameraZ();
        return direction.Unitize() && sight.Unitize() ? std::optional{std::min(1.0, std::fabs(direction * sight))} : std::nullopt;
    });
}

auto faces_eye(const Reader& reader) -> bool {
    constexpr double seen = 0.2;
    const std::span<const rhino_motion> motions = drag_motions(reader.rows(), reader.part());
    const auto turning_along = [&](const rhino_motion& motion) -> std::optional<ON_3dVector> {
        ON_Arc arc;
        return track_of(reader.in_world(), motion.track).and_then([&arc](const Track& track) { return track.curve->IsArc(nullptr, &arc) ? std::optional{arc.plane.zaxis} : std::nullopt; });
    };
    const auto axis_of = [&](const rhino_motion& motion) {
        const ON_Plane plane = motion.kind == rhino_motion_kind_outward ? station_of(reader, motion) : frame_of(motion.plane);
        return std::has_single_bit(motion.axes) ? std::optional{axes_of(plane)[static_cast<std::size_t>(std::countr_zero(motion.axes))]} : std::nullopt;
    };
    const auto hidden = [&](const rhino_motion& motion) {
        const bool turns = motion.kind == rhino_motion_kind_rotate || motion.kind == rhino_motion_kind_along;
        return (motion.kind == rhino_motion_kind_along ? turning_along(motion) : axis_of(motion))
            .and_then(std::bind_front(sight_alignment, std::cref(reader)))
            .transform([turns](double along) { return turns ? along < seen : along > std::sqrt(1.0 - (seen * seen)); })
            .value_or(false);
    };
    return motions.size() == 1U && hidden(motions.front());
}

}
