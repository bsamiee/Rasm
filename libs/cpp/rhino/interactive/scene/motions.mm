#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <optional>
#include <ranges>
#include <span>
#include <vector>

#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/projections.hpp"
#include "rhino/interactive/scene/rulers.hpp"
#include "rhino/values/geometry.h"

namespace rhino::interactive::scene {

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto valid_number(double value) -> std::optional<double> { return ON_IsValid(value) ? std::optional{value} : std::nullopt; }

auto framed(const ON_Plane& plane) -> ON_Xform { return ON_Xform{plane.origin, plane.xaxis, plane.yaxis, plane.zaxis}; }

auto motion_at(const Reader& reader, const rhino_motion& motion, std::invocable<std::size_t> auto value_at) -> ON_Xform {
    const auto value = [&](std::size_t index) { return motion_value_of(reader, motion, index, value_at(index)); };
    const auto moves = [&motion](std::uint32_t axis) { return (motion.axes & (1U << axis)) != 0U; };
    const auto amount = [&](std::uint32_t axis, double idle) {
        const auto rank = static_cast<std::uint32_t>(std::popcount(motion.axes & ((1U << axis) - 1U)));
        return moves(axis) ? value(std::min(rank, motion.components.count - 1U)) : idle;
    };
    const bool follows = magic_enum::enum_flags_test(motion.flags, rhino_motion_flags_follows_tangent);
    const ON_Plane plane = motion.kind == rhino_motion_kind_outward ? station_of(reader, motion) : frame_at(reader, motion.plane, motion.origin);
    const auto rotated = [&] {
        const auto turn = [&, axes = axes_of(plane)](std::uint32_t axis) { return ON_Xform::RotationTransformationFromAngleRadians(amount(axis, 0.0), axes[axis], plane.origin); };
        return std::ranges::fold_left_first(std::views::indices(coordinates) | std::views::filter(moves) | std::views::transform(turn), std::multiplies{}).value_or(ON_Xform::IdentityTransformation);
    };
    const auto carried = [&] {
        std::array<ON_3dPoint, 1> points{};
        std::array<ON_3dVector, 1> tangents{};
        sample(reader, motion.rail, std::array{value(0U)}, points, tangents);
        return valid(points.front())
            .transform([&](const ON_3dPoint& point) {
                const ON_Xform shift = ON_Xform::TranslationTransformation(point - plane.origin);
                const auto turned = [&] {
                    ON_Xform rotation;
                    rotation.Rotation(plane.xaxis, tangents.front(), plane.origin);
                    return shift * rotation;
                };
                return follows && tangents.front().IsNotZero() ? turned() : shift;
            })
            .value_or(ON_Xform::IdentityTransformation);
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
            return carried();
        case rhino_motion_kind_outward:
            return raised();
        }
        __builtin_verbose_trap("scene", "motion outside rhino_motion_kind");
    };
    return moves_plane(motion) ? ON_Xform::RotationTransformation(plane, plane_at(value_at)) : applied();
}

}

// --- [FRAMES]

auto frame_at(const Reader& reader, const rhino_plane& axes, const rhino_place& origin) -> ON_Plane {
    return ON_Plane{place_of(reader, origin), std::bit_cast<ON_3dVector>(axes.xaxis), std::bit_cast<ON_3dVector>(axes.yaxis)};
}

auto framing_of(const Reader& reader) -> ON_Xform { return framed(frame_at(reader, reader.row().frame, reader.row().origin)); }

auto part_frame_of(const Reader& reader, const View& view) -> Part_frame {
    const rhino_part& part = reader.row();
    const auto applied = [&reader](const rhino_motion& motion) {
        return motion_at(reader, motion, [&reader, first = motion.components.first](std::size_t index) { return reader.value(first + static_cast<std::uint32_t>(index)); });
    };
    const ON_Xform xform = std::ranges::fold_right(slice(reader.rows().motions, part.motions) | std::views::transform(applied), framing_of(reader), std::multiplies{});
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
        .offset = place_of(reader, part.repeat_offset) - ON_3dPoint::Origin,
        .rotation = evaluate(reader, part.repeat_rotation),
        .point = point.value_or(0.0),
        .ahead = !sizes || !view.viewport || (point && (!view.viewport->IsPerspectiveProjection() || (view.projection.camera * placed).z < 0.0))
    };
}

auto Part_frame::placed(std::uint32_t copy) const -> ON_Xform {
    const auto times = static_cast<double>(copy);
    return copy == 0U ? sized
                      : sized * (ON_Xform::TranslationTransformation(times * offset) * ON_Xform::RotationTransformationFromAngleRadians(times * rotation, ON_3dVector::ZAxis, ON_3dPoint::Origin));
}

// --- [RAILS]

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

// --- [MOTIONS]

auto motion_value_of(const Reader& reader, const rhino_motion& motion, std::size_t index, double value) -> double {
    const std::span<const rhino_scalar> spans = slice(reader.rows().scalars, motion.spans);
    const rhino_component& component = reader.rows().components[motion.components.first + index];
    return spans.size() >= (2U * index) + 2U ? std::lerp(evaluate(reader, spans[2U * index]), evaluate(reader, spans[(2U * index) + 1U]), scale_of(component).fraction_of(value)) : value;
}

auto station_of(const Reader& reader, const rhino_motion& motion) -> ON_Plane {
    const ON_Plane stated = frame_at(reader, motion.plane, motion.origin);
    return track_of(reader, motion.rail)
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
    return motion_at(reader, motion, [values](std::size_t index) { return values[index]; });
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
        const ON_Plane frame = frame_of(reader.row().frame);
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
        return track_of(reader, motion.rail).and_then([&arc](const Track& track) { return track.curve->IsArc(nullptr, &arc) ? std::optional{arc.plane.zaxis} : std::nullopt; });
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
