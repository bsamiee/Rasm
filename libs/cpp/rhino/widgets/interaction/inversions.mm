#include "inversions.hpp"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <flat_map>
#include <functional>
#include <numbers>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/traversal.hpp"
#include "drags.hpp"
#include "holds.hpp"
#include "rhino/arguments.hpp"
#include "rhino/errors.hpp"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/lists/evaluations.hpp"
#include "rhino/widgets/lists/readers.hpp"
#include "rhino/widgets/lists/rows.hpp"
#include "rhino/widgets/lists/values.hpp"
#include "rhino/widgets/motion/motions.hpp"
#include "rhino/widgets/motion/rails.hpp"
#include "rhino/widgets/motion/scalars.hpp"
#include "rhino/widgets/text/lettering.hpp"
#include "steps.hpp"

using data::outcomes::each;

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Carry {
    ON_Xform pointer;
    ON_Xform start;
};

struct Inversion {
    Reader reader;
    std::reference_wrapper<const rhino_motion> motion;
    std::reference_wrapper<const Motion_start> pressed;
    std::reference_wrapper<const Sample> sample;
    std::span<const double> initial;
    std::span<const double> current;
    std::optional<ON_3dPoint> base;
    std::optional<ON_Xform> transform;
    std::optional<std::array<ON_3dVector, 2>> rolled;
    ON_Xform into;
    ON_3dPoint pointer;
    ON_3dPoint start;

    auto frame() const -> const Motion_axes& { return pressed.get().frame; }

    auto mapped(std::size_t index, std::span<const double> values) const -> double { return motion_value_of(reader, motion, index, values[index]); }
};

struct Solution {
    std::size_t count{};
    std::array<double, plane_components> values{};
    std::optional<Rail_position> rail{};
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto value_of(const Inversion& inversion, std::size_t index, double placed) -> double { return motion_input_of(inversion.reader, inversion.motion, index, placed).value_or(inversion.current[index]); }

auto solve_axes(const Inversion& inversion, std::invocable<std::size_t, std::size_t> auto solve) -> Solution {
    const auto axes = inversion.frame().axes();
    Solution answer{.count = std::min(inversion.current.size(), axes.size())};
    std::ranges::transform(std::views::indices(answer.count), axes, answer.values.begin(), solve);
    return answer;
}

auto solution_of(const std::optional<ON_Plane>& plane) -> Solution {
    return plane
        .transform([](const ON_Plane& at) {
            return Solution{.count = plane_components, .values = {at.origin.x, at.origin.y, at.origin.z, at.xaxis.x, at.xaxis.y, at.xaxis.z, at.yaxis.x, at.yaxis.y, at.yaxis.z}};
        })
        .value_or(Solution{});
}

auto turned_solution_of(const Inversion& inversion, const std::optional<ON_Plane>& frame) -> Solution {
    const auto carried = [&](const ON_Plane& at) {
        ON_Plane pose = plane_at([&](std::size_t index) { return inversion.initial[index]; });
        return pose.Transform(ON_Xform::RotationTransformation(inversion.frame().plane, at)) ? std::optional{pose} : std::nullopt;
    };
    return solution_of(turns_about_origin(inversion.motion) ? frame.and_then(carried) : frame);
}

// --- [TRANSLATING]

auto solve_translation(const Inversion& inversion) -> Solution {
    return solve_axes(inversion, [&](std::size_t index, std::size_t axis) {
        const ON_3dVector& direction = inversion.frame().directions[axis];
        return value_of(
            inversion, index, inversion.base ? (inversion.pointer - *inversion.base) * direction : inversion.mapped(index, inversion.initial) + ((inversion.pointer - inversion.start) * direction));
    });
}

auto shift_translation(const Inversion& inversion, CRhinoGumballFrame& dragged) -> bool { return dragged.Transform(*inversion.transform); }

auto place_translation(const Motion_axes& frame, const CRhinoGumballFrame& gumball, const CRhinoGumballFrame& after, double step) -> std::optional<ON_Plane> {
    const ON_3dVector distance = after.Center() - gumball.Center();
    const auto snapped = frame.axes() | std::views::transform([&](std::size_t axis) { return stepped(distance * frame.directions[axis], step) * frame.directions[axis]; });
    ON_Plane plane = frame.plane;
    return plane.Translate(std::ranges::fold_left(snapped, ON_3dVector::ZeroVector, std::plus{})) ? std::optional{plane} : std::nullopt;
}

// --- [ROTATING]

auto turn_between(const Motion_axes& frame, const ON_3dVector& from, const ON_3dVector& to) -> std::optional<double> {
    const ON_3dVector& axis = frame.directions[frame.slots.front()];
    const auto rejected = [&axis](const ON_3dVector& offset) { return offset - ((offset * axis) * axis); };
    const ON_3dVector start = rejected(from);
    const ON_3dVector end = rejected(to);
    return start.IsValid() && end.IsValid() && !start.IsTiny() && !end.IsTiny() ? std::optional{signed_turn(start, end, axis)} : std::nullopt;
}

auto rotation_of(const ON_Xform& transform) -> std::optional<ON_Xform> {
    ON_3dVector translation;
    double dilation{};
    ON_Xform rotation;
    return transform.DecomposeSimilarity(translation, dilation, rotation, ON_ZERO_TOLERANCE) > 0 ? std::optional{rotation} : std::nullopt;
}

auto twist_of(const Inversion& inversion) -> std::optional<double> {
    const Motion_axes& frame = inversion.frame();
    return inversion.transform.and_then(rotation_of).and_then([&](const ON_Xform& rotation) {
        ON_Quaternion turn;
        return rotation.GetQuaternion(turn) ? std::optional{2.0 * std::atan2(turn.Vector() * frame.directions[frame.slots.front()], turn.a)} : std::nullopt;
    });
}

auto free_turn_of(const Inversion& inversion) -> std::optional<ON_Xform> {
    const ON_3dPoint& origin = inversion.frame().plane.origin;
    const auto arc = [&](const ON_3dVector& from, const ON_3dVector& to) {
        const auto turned = [&] {
            ON_Xform rotation;
            rotation.Rotation(from, to, origin);
            return rotation;
        };
        return from.IsValid() && to.IsValid() && !from.IsTiny() && !to.IsTiny() ? std::optional{turned()} : std::nullopt;
    };
    return inversion.transform
               ? inversion.transform.and_then(rotation_of)
               : inversion.rolled.and_then([&](const auto& vectors) { return arc(vectors[0], vectors[1]); }).or_else([&] { return arc(inversion.start - origin, inversion.pointer - origin); });
}

auto angles_near(const ON_Plane& frame, const ON_Xform& target, const std::array<double, coordinates>& reference) -> std::optional<std::array<double, coordinates>> {
    const ON_Xform basis = ON_Xform::RotationTransformation(ON_Plane::World_xy, frame);
    ON_3dVector translation;
    ON_Xform rotation;
    double yaw{};
    double pitch{};
    double roll{};
    const bool solved = (basis.Inverse() * target * basis).Inverse().DecomposeRigid(translation, rotation) > 0 && rotation.GetYawPitchRoll(yaw, pitch, roll);
    const auto nearest = [&] {
        const auto toward = [&](std::array<double, coordinates> angles) {
            std::ranges::transform(angles, reference, angles.begin(), [](double angle, double held) static { return held + std::remainder(angle - held, 2.0 * std::numbers::pi); });
            return angles;
        };
        const auto distance = [&](const std::array<double, coordinates>& angles) {
            return std::transform_reduce(angles.begin(), angles.end(), reference.begin(), 0.0, std::plus{}, [](double angle, double held) static { return (angle - held) * (angle - held); });
        };
        return std::ranges::min(toward({-roll, -pitch, -yaw}), toward({std::numbers::pi - roll, std::numbers::pi + pitch, std::numbers::pi - yaw}), {}, distance);
    };
    return solved ? std::optional{nearest()} : std::nullopt;
}

auto solve_rotation(const Inversion& inversion) -> Solution {
    const Motion_axes& frame = inversion.frame();
    const auto one_axis = [&] {
        const ON_3dPoint& origin = frame.plane.origin;
        const double held = inversion.mapped(0U, inversion.current);
        const auto dragged = [&] {
            const ON_3dPoint grabbed = motion_of(inversion.reader, inversion.motion, inversion.current) * (inversion.pressed.get().inverse * inversion.start);
            return turn_between(frame, grabbed - origin, inversion.pointer - origin);
        };
        const auto turn = inversion.transform
                              ? twist_of(inversion).transform([&](double twist) { return std::remainder(inversion.mapped(0U, inversion.initial) + twist - held, 2.0 * std::numbers::pi); })
                              : dragged();
        return Solution{.count = 1U, .values = {turn.transform([&](double angle) { return value_of(inversion, 0U, held + angle); }).value_or(inversion.current[0])}};
    };
    const auto many_axes = [&] {
        const auto axes = frame.axes();
        const auto held = [&](std::size_t axis) {
            const auto found = std::ranges::find(axes, axis);
            return found == axes.end() ? 0.0 : inversion.mapped(static_cast<std::size_t>(found - axes.begin()), inversion.current);
        };
        return free_turn_of(inversion)
            .and_then([&](const ON_Xform& turn) { return angles_near(frame.plane, turn * motion_of(inversion.reader, inversion.motion, inversion.initial), std::array{held(0U), held(1U), held(2U)}); })
            .transform([&](const auto& angles) { return solve_axes(inversion, [&](std::size_t index, std::size_t axis) { return value_of(inversion, index, angles[axis]); }); })
            .value_or(Solution{});
    };
    return frame.count == 1U ? one_axis() : many_axes();
}

auto turn_plane(const Inversion& inversion, double step) -> std::optional<ON_Plane> {
    const Motion_axes& frame = inversion.frame();
    return free_turn_of(inversion).and_then([&](const ON_Xform& turn) { return angles_near(frame.plane, turn, {}); }).and_then([&](const auto& angles) {
        ON_Plane plane = frame.plane;
        const bool turned =
            std::ranges::all_of(frame.axes() | std::views::reverse, [&](std::size_t axis) { return plane.Rotate(stepped(angles[axis], step), frame.directions[axis], frame.plane.origin); });
        return turned ? std::optional{plane} : std::nullopt;
    });
}

auto shift_rotation(const Inversion& inversion, CRhinoGumballFrame& dragged) -> bool {
    const Motion_axes& frame = inversion.frame();
    const ON_3dPoint& origin = frame.plane.origin;
    const auto turn = twist_of(inversion);
    return turn && dragged.m_plane.Rotate(*turn, frame.directions[frame.slots.front()], origin);
}

auto place_rotation(const Motion_axes& frame, const CRhinoGumballFrame&, const CRhinoGumballFrame& after, double step) -> std::optional<ON_Plane> {
    const std::size_t index = frame.slots[0];
    const std::size_t perpendicular = (index + 1U) % frame.directions.size();
    return stepped_turn(frame.plane, frame.directions[index], frame.directions[perpendicular], after.Axis(static_cast<int>(perpendicular)), step);
}

// --- [SCALING]

auto solve_scale(const Inversion& inversion, double step) -> Solution {
    const Motion_axes& frame = inversion.frame();
    const ON_3dPoint& origin = frame.plane.origin;
    const bool uniform = inversion.current.size() == 1U && frame.count > 1U;
    const ON_3dVector start = inversion.start - origin;
    const auto projections = frame.axes() | std::views::transform([&](std::size_t axis) { return (start * frame.directions[axis]) * frame.directions[axis]; });
    ON_3dVector radial = uniform && frame.count < frame.directions.size() ? std::ranges::fold_left(projections, ON_3dVector::ZeroVector, std::plus{}) : start;
    const double radius = uniform ? radial.LengthAndUnitize() : 0.0;
    const auto transformed_ratio = [&](std::size_t axis) {
        const auto factor_of = [&](std::size_t index) {
            const ON_3dVector& direction = frame.directions[index];
            return (*inversion.transform * direction) * direction;
        };
        return uniform ? std::ranges::fold_left(frame.axes() | std::views::transform(factor_of), 0.0, std::plus{}) / static_cast<double>(frame.count) : factor_of(axis);
    };
    const auto ratio = [&](std::size_t axis) {
        const ON_3dVector& direction = uniform ? radial : frame.directions[axis];
        const double travel = uniform ? radius : start * direction;
        const auto projected = [&] { return std::fabs(travel) > ON_ZERO_TOLERANCE ? std::optional{((inversion.pointer - origin) * direction) / travel} : std::nullopt; };
        return inversion.transform ? std::optional{transformed_ratio(axis)} : projected();
    };
    const auto scaled_plane = [&] {
        std::array factors{1.0, 1.0, 1.0};
        std::ranges::for_each(frame.axes(), [&](std::size_t axis) { factors[axis] = stepped(ratio(axis).value_or(1.0), step); });
        ON_Plane plane = plane_at([&](std::size_t index) { return inversion.initial[index]; });
        return plane.Transform(ON_Xform::ScaleTransformation(frame.plane, factors[0], factors[1], factors[2])) ? std::optional{plane} : std::nullopt;
    };
    const auto scaled_values = [&] {
        return solve_axes(inversion, [&](std::size_t index, std::size_t axis) {
            return ratio(axis).transform([&](double factor) { return value_of(inversion, index, inversion.mapped(index, inversion.initial) * factor); }).value_or(inversion.current[index]);
        });
    };
    return moves_plane(inversion.motion) ? solution_of(scaled_plane()) : scaled_values();
}

// --- [SLIDING]

auto continue_on(const ON_Curve& curve, const ON_3dPoint& target, double seed, bool closed) -> std::optional<double> {
    const ON_Interval domain = curve.Domain();
    const double half = domain.Length() / 2.0;
    const ON_Interval window{seed - half, seed + half};
    const ON_Interval bounded{std::max(window.Min(), domain.Min()), std::min(window.Max(), domain.Max())};
    const auto local = [&](double from, const ON_Interval& limit) {
        double parameter{};
        return limit.IsIncreasing() && curve.GetLocalClosestPoint(target, from, &parameter, &limit) && limit.Includes(parameter) ? std::optional{parameter} : std::nullopt;
    };
    return local(seed, bounded).transform([&](double found) {
        const auto across = [&](double edge, double over, const ON_Interval& span) {
            double lower{};
            double upper{};
            const bool seam = !std::islessgreater(found, edge) || (curve.GetParameterTolerance(edge, &lower, &upper) && ON_Interval{lower, upper}.Includes(found));
            const auto nearer = [&](double next) -> std::optional<double> {
                return target.DistanceToSquared(curve.PointAt(next)) < target.DistanceToSquared(curve.PointAt(found)) ? std::optional{next} : std::nullopt;
            };
            return seam ? local(over, span).and_then(nearer) : std::nullopt;
        };
        return !closed                       ? found
               : window.Min() < domain.Min() ? across(domain.Min(), domain.Max(), {window.Min() + domain.Length(), domain.Max()}).value_or(found)
               : window.Max() > domain.Max() ? across(domain.Max(), domain.Min(), {domain.Min(), window.Max() - domain.Length()}).value_or(found)
                                             : found;
    });
}

auto measure_on(const Motion_start& pressed, double parameter, double previous) -> std::optional<Rail_position> {
    const Track& track = *pressed.track;
    const ON_Curve& curve = *track.curve;
    const ON_Interval domain = curve.Domain();
    const auto measure = [&](double length) {
        const ON_Interval traveled{domain.Min(), parameter};
        double reached{};
        return !traveled.IsIncreasing() || curve.GetLength(&reached, 1.0e-8, &traveled) ? std::optional{reached / length} : std::nullopt;
    };
    const auto fraction = track.by_length ? pressed.length.and_then(measure) : std::optional{domain.NormalizedParameterAt(parameter)};
    return fraction.and_then([&](double turn) {
        const double unwrapped = track.closed ? turn + std::round(previous - turn) : turn;
        return ON_IsValid(unwrapped) ? std::optional{Rail_position{.parameter = parameter, .fraction = unwrapped}} : std::nullopt;
    });
}

auto solve_along(const Inversion& inversion) -> Solution {
    const Motion_start& pressed = inversion.pressed;
    const auto place = [&](const Track& track) {
        const bool reacquire = inversion.sample.get().reacquire;
        const ON_3dPoint pointer = reacquire ? inversion.pointer : pressed.station + (inversion.pointer - inversion.start);
        const auto nearest = [&] {
            double parameter{};
            const ON_Interval domain = track.curve->Domain();
            return track.curve->GetClosestPoint(pointer, &parameter, 0.0, &domain) && domain.Includes(parameter) ? std::optional{parameter} : std::nullopt;
        };
        const auto continuation = [&](const Rail_position& prior) { return continue_on(*track.curve, pointer, prior.parameter, track.closed); };
        const auto parameter = reacquire ? nearest() : pressed.rail_position.and_then(continuation);
        return parameter
            .and_then([&](double at) { return measure_on(pressed, at, pressed.rail_position.transform(&Rail_position::fraction).value_or(track.curve->Domain().NormalizedParameterAt(at))); })
            .and_then([&](const Rail_position& at) {
                return track.station_at(at.fraction).and_then([&](double station) { return motion_input_of(inversion.reader, inversion.motion, 0U, station); }).transform([&](double value) {
                    return Solution{.count = 1U, .values = {value}, .rail = at};
                });
            });
    };
    return pressed.track.and_then(place).value_or(Solution{});
}

// --- [INVERSES]

auto solve_plane(const Inversion& inversion,
    double step,
    GUMBALL_MODE mode,
    std::invocable<const Inversion&, CRhinoGumballFrame&> auto shift,
    std::invocable<const Motion_axes&, const CRhinoGumballFrame&, const CRhinoGumballFrame&, double> auto place) -> Solution {
    const Sample& sample = inversion.sample;
    CRhinoGumballFrame gumball;
    const auto moved = [&] -> std::optional<ON_Plane> {
        CRhinoGumballFrame after = inversion.transform ? gumball : CRhinoGumballFrame{};
        const auto dragged = [&] {
            ON_Line ray = sample.ray;
            ON_3dPoint target = inversion.pointer;
            ON_Line direction;
            const bool ready = sample.constrained || (ray.IsValid() && ray.Transform(inversion.into) && gumball.GetDragToPoint(mode, inversion.pointer, ray, target));
            return ready && gumball.DragTo(mode, CRhinoGumballDragSettings{}, inversion.start, target, after, direction);
        };
        const bool placed = inversion.transform ? shift(inversion, after) : dragged();
        return placed ? place(inversion.frame(), gumball, after, step) : std::nullopt;
    };
    return turned_solution_of(inversion, mode != gb_mode_nothing && gumball.SetFromPlane(inversion.frame().plane) ? moved() : std::nullopt);
}

auto solve(const Inversion& inversion, const std::flat_map<std::uint32_t, double>& increments) -> Solution {
    const rhino_motion& motion = inversion.motion;
    const bool plane = moves_plane(motion);
    const double step = plane && !inversion.sample.get().snapped ? increment_of(increments, motion.components.first) : 0.0;
    switch (motion.kind) {
    case rhino_motion_kind_translate: {
        constexpr std::array modes{gb_mode_nothing, gb_mode_translatex, gb_mode_translatey, gb_mode_translatexy, gb_mode_translatez, gb_mode_translatezx, gb_mode_translateyz, gb_mode_translatefree};
        return plane ? solve_plane(inversion, step, modes[motion.axes], shift_translation, place_translation) : solve_translation(inversion);
    }
    case rhino_motion_kind_rotate: {
        constexpr std::array modes{gb_mode_rotatex, gb_mode_rotatey, gb_mode_rotatez};
        const Motion_axes& frame = inversion.frame();
        return !plane              ? solve_rotation(inversion)
               : frame.count == 1U ? solve_plane(inversion, step, modes[frame.slots.front()], shift_rotation, place_rotation)
                                   : turned_solution_of(inversion, turn_plane(inversion, step));
    }
    case rhino_motion_kind_scale:
        return solve_scale(inversion, step);
    case rhino_motion_kind_along:
        return solve_along(inversion);
    case rhino_motion_kind_outward:
        return solve_translation(inversion);
    }
    __builtin_verbose_trap("interaction", "motion kind outside rhino_motion_kind");
}

}

auto motion_input_of(const Reader& reader, const rhino_motion& motion, std::size_t index, double placed) -> std::optional<double> {
    const Rows& rows = reader.rows();
    const std::span<const rhino_scalar> spans = slice(rows.scalars, motion.spans);
    const auto ranged = [&] {
        const rhino_component& component = rows.components[motion.components.first + index];
        const ON_Interval reach{evaluate(reader, spans[2U * index]), evaluate(reader, spans[(2U * index) + 1U])};
        return std::isnormal(reach.Length()) ? scale_of(component).bounded().value_at(reach.NormalizedParameterAt(placed)) : std::nullopt;
    };
    const auto valid = [](double value) static { return ON_IsValid(value) ? std::optional{value} : std::nullopt; };
    return !ON_IsValid(placed) ? std::nullopt : spans.empty() ? std::optional{placed} : ranged().and_then(valid);
}

auto invert(const Reader& reader,
    const Drag& drag,
    const Sample& sample,
    std::span<const double> currents,
    std::span<double> requested,
    const std::flat_map<std::uint32_t, double>& increments,
    std::span<std::optional<Rail_position>> rail_candidates) -> std::expected<void, values::Rhino_error> {
    const std::span<const rhino_motion> motions = drag_motions(reader.rows(), reader.part());
    const ON_Xform into = motion_xform_of(reader, drag.outer, currents).Inverse();
    Carry carry{.pointer = into, .start = into};
    return each(std::views::zip(motions, drag.motions, rail_candidates), [&](auto entry) {
        auto&& [motion, pressed, candidate] = entry;
        const Inversion inversion{
            .reader = reader,
            .motion = motion,
            .pressed = pressed,
            .sample = sample,
            .initial = slice(drag.initials, motion.components),
            .current = slice(currents, motion.components),
            .base = drag.guide.base.transform([&carry](const ON_3dPoint& point) { return carry.start * point; }),
            .transform = sample.transform.transform([&carry](const ON_Xform& transform) { return carry.pointer * transform * carry.start.Inverse(); }),
            .rolled = sample.snapped ? std::nullopt : sample.trackball.transform([&carry](const auto& vectors) { return std::array{carry.start * vectors[0], carry.pointer * vectors[1]}; }),
            .into = carry.pointer,
            .pointer = carry.pointer * drag.geared,
            .start = carry.start * drag.start
        };
        const auto next = slice(requested, motion.components);
        const Solution solved = solve(inversion, increments);
        return values::require(motion.kind != rhino_motion_kind_along || solved.rail, values::Rhino_error::declined).transform([&] {
            candidate = solved.rail;
            std::ranges::copy(std::span{solved.values}.first(solved.count), next.begin());
            carry = Carry{.pointer = motion_of(reader, motion, next).Inverse() * carry.pointer, .start = pressed.inverse * carry.start};
        });
    });
}

// --- [PLACEMENTS]

auto motion_xform_of(const Reader& reader, std::span<const rhino_motion> motions, std::span<const double> values) -> ON_Xform {
    return motion_xform_of(motions, [&](const rhino_motion& motion) { return motion_of(reader, motion, slice(values, motion.components)); });
}

auto outer_of(const Reader& reader) -> std::vector<rhino_motion> {
    const Rows& rows = reader.rows();
    return slice(rows.motions, reader.row().motions) | std::views::filter([&](const rhino_motion& motion) {
        return std::ranges::none_of(drag_motions(rows, reader.part()), [&](const rhino_motion& held) { return same(rows, motion, held); })
               && std::ranges::none_of(indices_of(motion.components), [&](std::uint32_t component) { return std::ranges::binary_search(rows.facts[reader.part()].writes, component); });
    }) | std::ranges::to<std::vector>();
}

auto carriers_of(const Rows& rows [[clang::lifetimebound]], std::uint32_t part) -> std::span<const rhino_motion> {
    const std::span<const rhino_motion> own = slice(rows.motions, rows.parts[part].motions);
    const std::span<const rhino_motion> dragged = drag_motions(rows, part);
    const auto carries = [dragged](const rhino_motion& motion) { return std::ranges::contains(dragged, motion.components.first, [](const rhino_motion& held) { return held.components.first; }); };
    return dragged.empty() || std::ranges::any_of(own, carries) ? own : dragged;
}

// --- [STARTS]

auto Motion_start::at(const Reader& reader, const rhino_motion& motion, std::span<const double> initials) -> Motion_start {
    const auto components = slice(initials, motion.components);
    const auto held = [&] {
        const ON_Plane pose = plane_at([components](std::size_t index) { return components[index]; });
        return turns_about_origin(motion) ? ON_Plane{place_of(reader, motion.origin), pose.xaxis, pose.yaxis} : pose;
    };
    const bool local = moves_plane(motion) && motion.kind != rhino_motion_kind_scale;
    const ON_Plane plane = local ? held() : motion.kind == rhino_motion_kind_outward ? station_of(reader, motion) : frame_at(reader, motion.plane, motion.origin);
    Motion_axes frame{.plane = plane, .directions = axes_of(plane), .slots = {}, .count = static_cast<std::size_t>(std::popcount(motion.axes))};
    std::ranges::copy(std::views::indices(frame.slots.size()) | std::views::filter([axes = motion.axes](std::size_t axis) { return (axes & (1U << axis)) != 0U; }), frame.slots.begin());
    auto track = motion.kind == rhino_motion_kind_along ? track_of(reader, motion.rail).transform([](const Track& rail) static { return rail; }) : std::nullopt;
    const auto length = track.and_then([](const Track& rail) {
        double measured{};
        return rail.by_length && rail.curve->GetLength(&measured) && std::isnormal(measured) ? std::optional{measured} : std::nullopt;
    });
    const auto position = track.and_then([&](const Track& rail) {
        return rail.fraction_of(motion_value_of(reader, motion, 0U, components.front())).and_then([&](double fraction) {
            const double within = rail.closed ? fraction - std::floor(fraction) : std::clamp(fraction, 0.0, 1.0);
            const ON_Interval domain = rail.curve->Domain();
            double parameter = domain.ParameterAt(within);
            const bool found = !rail.by_length || rail.curve->GetNormalizedArcLengthPoint(within, &parameter);
            return found && domain.Includes(parameter) ? std::optional{Rail_position{.parameter = parameter, .fraction = rail.closed ? fraction : within}} : std::nullopt;
        });
    });
    return {
        .frame = frame,
        .inverse = motion_of(reader, motion, components).Inverse(),
        .station = position.transform([&](const Rail_position& at) { return track->curve->PointAt(at.parameter); }).value_or(ON_3dPoint::UnsetPoint),
        .track = std::move(track),
        .length = length,
        .rail_position = position
    };
}

}
