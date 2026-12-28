#include "drags.hpp"

#import <AppKit/NSEvent.h>
#include <magic_enum/magic_enum_flags.hpp>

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
#include <iterator>
#include <numbers>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>
#include <vector>

#include "data/outcomes/overloaded.hpp"
#include "data/outcomes/traversal.hpp"
#include "rhino/arguments.hpp"
#include "rhino/errors.hpp"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/lists/evaluations.hpp"
#include "rhino/widgets/lists/lists.hpp"
#include "rhino/widgets/lists/readers.hpp"
#include "rhino/widgets/lists/rows.hpp"
#include "rhino/widgets/lists/values.hpp"
#include "rhino/widgets/motion/motions.hpp"
#include "rhino/widgets/motion/rails.hpp"
#include "rhino/widgets/motion/scalars.hpp"
#include "rhino/widgets/primitives/geometry.hpp"
#include "rhino/widgets/primitives/primitives.hpp"
#include "rhino/widgets/primitives/rulers.hpp"
#include "rhino/widgets/text/formats.hpp"
#include "rhino/widgets/text/lettering.hpp"

using data::outcomes::each;
using data::outcomes::Overloaded;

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

struct Calibration {
    Reader reader;
    std::optional<const rhino_motion&> motion;
    std::size_t offset;

    static auto of(const Reader& reader, const rhino_ruler& ruler, std::uint32_t component) -> Calibration;

    auto station_of(double value) const -> double {
        return motion.transform([&](const rhino_motion& placed) { return motion_value_of(reader, placed, offset, value); }).value_or(value);
    }

    auto value_at(double station) const -> std::optional<double> {
        return motion.transform([&](const rhino_motion& placed) { return motion_input_of(reader, placed, offset, station); }).value_or(std::optional{station});
    }
};

struct Measured_ruler {
    Calibration calibration;
    std::reference_wrapper<const rhino_ruler> ruler;
    std::span<const Ruler_station> stations;
    std::optional<std::size_t> tick_graduation;
    std::uint32_t owner;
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

auto signed_turn(const ON_3dVector& from, const ON_3dVector& to, const ON_3dVector& axis) noexcept -> double {
    const ON_3dVector start = from.UnitVector();
    const ON_3dVector end = to.UnitVector();
    return std::atan2(ON_CrossProduct(start, end) * axis, start * end);
}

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
    const ON_3dVector& axis = frame.directions[index];
    const double turn = signed_turn(frame.directions[perpendicular], after.Axis(static_cast<int>(perpendicular)), axis);
    ON_Plane plane = frame.plane;
    return plane.Rotate(stepped(turn, step), axis, frame.plane.origin) ? std::optional{plane} : std::nullopt;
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

namespace {

// --- [SNAPS]

auto carries(const rhino_motion& motion, const rhino_ruler& ruler, std::uint32_t component) -> bool {
    return motion.kind == rhino_motion_kind_along && motion.rail == ruler.rail && contains(motion.components, component);
}

auto rulers_of(const Rows& rows [[clang::lifetimebound]], std::uint32_t part, std::uint32_t component) {
    return rows.rulers | std::views::filter([&rows, motions = drag_motions(rows, part), component](std::uint32_t primitive) {
        const rhino_ruler& ruler = *as<rhino_ruler>(rows.primitives[primitive]);
        return contains(ruler.component, component) || std::ranges::any_of(motions, [&](const rhino_motion& motion) { return carries(motion, ruler, component); });
    });
}

auto stations_of(const Reader& reader, std::uint32_t primitive) -> std::span<const Ruler_station> {
    const Primitive_cache& cache = reader.cache(primitive);
    return cache.marks.key && cache.marks.key->ruler == cache.key ? std::span{cache.marks.stations} : std::span<const Ruler_station>{};
}

auto Calibration::of(const Reader& reader, const rhino_ruler& ruler, std::uint32_t component) -> Calibration {
    const auto motions = drag_motions(reader.rows(), reader.part());
    const auto found = std::ranges::find_if(motions, [&](const rhino_motion& motion) { return carries(motion, ruler, component); });
    const auto motion = found == motions.end() ? std::nullopt : std::optional<const rhino_motion&>{*found};
    return {.reader = reader, .motion = motion, .offset = motion.transform([component](const rhino_motion& placed) { return component - placed.components.first; }).value_or(0U)};
}

auto ruler_label(const Reader& reader, const rhino_ruler& ruler, double value, std::optional<const CRhinoDoc&> document, ON::active_space space) -> std::optional<ON_wString> {
    const Rows& rows = reader.rows();
    auto labels = slice(rows.graduations, ruler.graduations) | std::views::reverse | std::views::transform([&](const rhino_graduation& graduation) {
        return rung_of(reader, ruler, graduation)(value).transform([&](double index) { return tick_writer_of(rows, graduation, document, space)({.value = value, .index = index}); });
    }) | std::views::join;
    const auto match = labels.begin();
    return match == labels.end() ? std::nullopt : std::optional{*match};
}

auto digest_of(std::ranges::input_range auto&& values, std::uint64_t seed) -> std::uint64_t {
    return std::ranges::fold_left(values, seed, [](std::uint64_t digest, double value) static { return mixed(digest, std::bit_cast<std::uint64_t>(value)); });
}

}

auto name_of(const Reader& reader, const Magnet& magnet, std::optional<const CRhinoDoc&> document) -> ON_wString {
    const Rows& rows = reader.rows();
    const auto space = format_space(reader.evaluation().viewport);
    const auto labelled = magnet.landmark.transform([&rows](std::uint32_t landmark) { return text_of(rows, rows.landmarks[landmark].name); }).or_else([&] {
        return magnet.ruler.and_then([&](std::uint32_t primitive) {
            const rhino_ruler& ruler = *as<rhino_ruler>(rows.primitives[primitive]);
            const double station = Calibration::of(reader, ruler, magnet.component).station_of(magnet.value);
            return ruler_label(reader.at(rows.owners[primitive]), ruler, station, document, space);
        });
    });
    return labelled ? *labelled : format(rows, rows.formats[rows.components[magnet.component].format], magnet.value, document, space);
}

auto attract(const Reader& reader, const Reader& base, Drag& drag, std::uint32_t component, std::span<double> trial, const ON_Interval& limit) -> std::optional<Magnet> {
    const Rows& rows = reader.rows();
    const rhino_component& row = rows.components[component];
    const ON_Xform& gauge = reader.evaluation().screen;
    const double pickbox_radius = style_of(reader, reader.row().style).pickbox_radius;
    const ON_2dPoint at{gauge * drag.sampled};
    const auto rest = rest_of(reader.list(), component);
    const auto reached = [&](std::uint32_t primitive) {
        const ON_Xform placed = gauge * reader.at(rows.owners[primitive]).placement().frame.sized;
        return magic_enum::enum_flags_test(as<rhino_ruler>(rows.primitives[primitive])->flags, rhino_ruler_flags_snaps)
               && std::ranges::any_of(reader.cache(primitive).marks.lines,
                   [&](const ON_Line& line) { return ON_Line{ON_2dPoint{placed * line.from}, ON_2dPoint{placed * line.to}}.MinimumDistanceTo(at) <= pickbox_radius; });
    };
    drag.candidates.assign_range(rulers_of(rows, reader.part(), component) | std::views::filter(reached));
    const auto nearest = [&] -> std::optional<Magnet> {
        const std::span<const rhino_motion> motions = carriers_of(base.rows(), base.part());
        const auto moves = [component](const rhino_motion& motion) { return contains(motion.components, component); };
        const auto first = static_cast<std::size_t>(std::ranges::distance(motions.begin(), std::ranges::find_if(motions, moves)));
        const auto last = static_cast<std::size_t>(std::ranges::distance(std::ranges::find_if(motions | std::views::reverse, moves), motions.rend()));
        const std::span<const rhino_motion> varied = motions.subspan(first, std::max(first, last) - first);
        const ON_Xform before = gauge * motion_xform_of(base, motions.first(first), trial);
        const ON_3dPoint after = motion_xform_of(base, motions.subspan(first + varied.size()), trial) * (drag.inverse * drag.start);
        const auto projected = [&](const ON_Xform& change) { return ON_2dPoint{before * (change * after)}; };
        const ON_2dPoint origin = projected(motion_xform_of(base, varied, trial));
        const Anchor_key key{
            .rows = reader.list().rows,
            .before = before,
            .after = after,
            .limit = limit,
            .component = component,
            .held = digest_of(
                varied | std::views::transform([](const rhino_motion& motion) { return indices_of(motion.components); }) | std::views::join | std::views::filter([component](std::uint32_t index) {
                    return index != component;
                }) | std::views::transform([trial](std::uint32_t index) { return trial[index]; }),
                0U),
            .marks = std::ranges::fold_left(drag.candidates, std::uint64_t{}, [&reader](std::uint64_t digest, std::uint32_t primitive) {
                const auto stations = stations_of(reader, primitive);
                return digest_of(stations | std::views::transform(&Ruler_station::value), mixed(mixed(digest, primitive), stations.size()));
            })
        };
        const Anchors& anchors = current(drag.anchors, key, [&](const Anchor_key&) {
            const auto landmarks = [&rows](rhino_range range, double side) {
                return indices_of(range) | std::views::transform([&rows, side](std::uint32_t index) { return Snap_candidate{.value = side * rows.landmarks[index].at, .landmark = index}; });
            };
            const auto opposite = scale_of(row).mirrored ? row.landmarks : rhino_range{};
            const auto marks = [&](std::uint32_t primitive) {
                return stations_of(reader, primitive)
                       | std::views::transform([calibration = Calibration::of(base, *as<rhino_ruler>(rows.primitives[primitive]), component), primitive](const Ruler_station& station) {
                             return calibration.value_at(station.value).transform([primitive](double target) { return Snap_candidate{.value = target, .ruler = primitive}; });
                         })
                       | std::views::join;
            };
            const auto locate = [&](Snap_candidate candidate) {
                const auto changed = [&](const rhino_motion& motion) {
                    std::array<double, plane_components> values{};
                    const auto read = indices_of(motion.components) | std::views::take(values.size());
                    std::ranges::transform(read, values.begin(), [&](std::uint32_t index) { return index == component ? candidate.value : trial[index]; });
                    return motion_of(base, motion, std::span{values}.first(read.size()));
                };
                return Snap_candidate{.value = candidate.value, .landmark = candidate.landmark, .ruler = candidate.ruler, .point = projected(motion_xform_of(varied, changed))};
            };
            return std::views::concat(landmarks(row.landmarks, 1.0),
                       landmarks(opposite, -1.0),
                       rest | std::views::transform([](double value) { return Snap_candidate{.value = value}; }),
                       drag.candidates | std::views::transform(marks) | std::views::join)
                   | std::views::filter([&limit](const Snap_candidate& candidate) { return limit.Includes(candidate.value); })
                   | std::views::transform(locate)
                   | std::ranges::to<std::vector>();
        });
        const double aperture = pickbox_radius * pickbox_radius;
        const auto closest =
            std::ranges::fold_left(anchors.points, std::optional<std::pair<double, std::reference_wrapper<const Snap_candidate>>>{}, [&](const auto& best, const Snap_candidate& candidate) {
                const double distance = candidate.point.DistanceToSquared(origin);
                return distance <= aperture && (!best || distance < best->first) ? std::optional{std::pair{distance, std::cref(candidate)}} : best;
            });
        return closest.transform([&](const auto& found) {
            const Snap_candidate& pull = found.second;
            return Magnet{.rows = key.rows, .landmark = pull.landmark, .ruler = pull.ruler, .component = component, .value = pull.value};
        });
    };
    return row.landmarks.count != 0U || rest.has_value() || !drag.candidates.empty() ? nearest() : std::nullopt;
}

namespace {

// --- [STEPS]

auto measured_rulers(const Reader& reader, std::uint32_t component) {
    return rulers_of(reader.rows(), reader.part(), component)
           | std::views::filter([reader](std::uint32_t primitive) { return !stations_of(reader, primitive).empty(); })
           | std::views::transform([reader, component](std::uint32_t primitive) {
                 const rhino_ruler& ruler = *as<rhino_ruler>(reader.rows().primitives[primitive]);
                 return Measured_ruler{
                     .calibration = Calibration::of(reader, ruler, component),
                     .ruler = ruler,
                     .stations = stations_of(reader, primitive),
                     .tick_graduation = reader.cache(primitive).marks.tick_graduation,
                     .owner = reader.rows().owners[primitive]
                 };
             });
}

auto logarithmic(const rhino_component& component) noexcept -> bool { return component.curve.kind == rhino_scale_curve_kind_logarithmic; }

auto tick_of(const Reader& reader, std::uint32_t component) -> std::optional<double> {
    const double current = reader.list().values[component].current;
    const bool ratio = logarithmic(reader.rows().components[component]);
    auto increments = measured_rulers(reader, component) | std::views::transform([&](const Measured_ruler& measured) {
        const double target = measured.calibration.station_of(current);
        const auto distance = [&](const auto& pair) { return std::fabs(target - std::midpoint(std::get<0>(pair), std::get<1>(pair))); };
        auto pairs = measured.stations | std::views::transform(&Ruler_station::value) | std::views::pairwise;
        const auto nearest = std::ranges::min_element(pairs, {}, distance);
        const auto regular = [&] {
            return measured.tick_graduation.and_then([&](std::size_t grade) -> std::optional<std::pair<double, double>> {
                const rhino_graduation& graduation = slice(reader.rows().graduations, measured.ruler.get().graduations)[grade];
                const double first = measured.stations.front().value;
                return graduation.marks.count == 0U ? std::optional{std::pair{first, first + graduation.step}} : std::nullopt;
            });
        };
        const auto around = nearest == pairs.end() ? regular() : std::optional{std::pair{std::get<0>(*nearest), std::get<1>(*nearest)}};
        return around.and_then([&](const auto& interval) {
            return measured.calibration.value_at(interval.first).and_then([&](double first) {
                return measured.calibration.value_at(interval.second).and_then([&](double second) {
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
            return track.fraction_of(measured.calibration.station_of(value)).and_then([&](double sought) {
                const auto station = [&](const Ruler_station& tick) {
                    return track.fraction_of(tick.value).and_then([&](double fraction) {
                        const double winding = track.closed ? std::round(sought - fraction) : 0.0;
                        const auto authored = winding == 0.0 ? std::optional{tick.value} : track.station_at(fraction + winding);
                        return authored.and_then([&](double placed) { return measured.calibration.value_at(placed); }).and_then([&](double snapped) -> std::optional<Tick> {
                            return allowed.Includes(snapped) ? std::optional{Tick{.value = snapped, .distance = std::fabs(sought - fraction - winding)}} : std::nullopt;
                        });
                    });
                };
                auto eligible = measured.stations | std::views::filter([major](const Ruler_station& tick) { return !major || tick.major; }) | std::views::transform(station) | std::views::join;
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
