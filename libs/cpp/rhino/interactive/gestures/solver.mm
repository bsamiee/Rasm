#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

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
#include <numbers>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/core/status.hpp"
#include "rhino/interactive/gestures/drags.hpp"
#include "rhino/interactive/scene/cache.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/rulers.hpp"

namespace rasm::rhino::input {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::array gumball_modes{
    std::array{gb_mode_nothing, gb_mode_translatex, gb_mode_translatey, gb_mode_translatexy, gb_mode_translatez, gb_mode_translatezx, gb_mode_translateyz, gb_mode_translatefree},
    std::array{gb_mode_nothing, gb_mode_rotatex, gb_mode_rotatey, gb_mode_nothing, gb_mode_rotatez, gb_mode_nothing, gb_mode_nothing, gb_mode_nothing},
    std::array{gb_mode_nothing, gb_mode_scalex, gb_mode_scaley, gb_mode_scalexy, gb_mode_scalez, gb_mode_scalezx, gb_mode_scaleyz, gb_mode_nothing},
};

static_assert(gumball_modes.front().size() == 1U << scene::coordinates && gumball_modes[rasm_rhino_motion_kind_rotate][4] == gb_mode_rotatez
              && gumball_modes[rasm_rhino_motion_kind_scale][3] == gb_mode_scalexy);

// --- [MODELS] --------------------------------------------------------------------------

struct Carry {
    ON_Xform pointer;
    ON_Xform start;
};

struct Solve_context {
    scene::Reader reader;
    std::reference_wrapper<const rasm_rhino_motion> motion;
    std::span<const double> initial;
    std::span<const double> current;
    std::span<double> next;
    ON_3dPoint pointer;
    ON_3dPoint start;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SOLVING]

template <std::ranges::input_range Motions>
auto product_of(const scene::Reader& reader, Motions&& motions, std::span<const double> values) -> ON_Xform {
    return std::ranges::fold_left(std::forward<Motions>(motions), ON_Xform::IdentityTransformation, [&](const ON_Xform& product, const rasm_rhino_motion& motion) {
        return ON_Xform{product * motion_of(reader, motion, scene::slice(values, motion.components))};
    });
}

auto position_of(const Solve_context& solving, std::size_t index, double value) -> double { return motion_value_of(solving.reader, solving.motion, index, value); }

auto value_of(const Solve_context& solving, std::size_t index, double placed) -> double {
    const scene::Rows& rows = solving.reader.rows();
    const rasm_rhino_motion& motion = solving.motion;
    const std::span<const rasm_rhino_scalar> spans = scene::slice(rows.scalars, motion.spans);
    const auto ranged = [&] {
        const rasm_rhino_component& component = rows.components[motion.components.first + index];
        const ON_Interval reach{evaluate(solving.reader, spans[2U * index]), evaluate(solving.reader, spans[(2U * index) + 1U])};
        return std::isnormal(reach.Length()) ? scene::scale_of(component).value_at(reach.NormalizedParameterAt(placed)).value_or(solving.current[index]) : solving.current[index];
    };
    return spans.empty() ? placed : ranged();
}

template <std::invocable<std::size_t, std::size_t> Solve>
auto solve_axes(const Solve_context& solving, const Frame& frame, Solve solve) -> void {
    std::ranges::transform(std::views::indices(frame.count), frame.axes(), solving.next.begin(), solve);
}

auto along_of(const Solve_context& solving, const Rail_path& path) -> std::optional<double> {
    const rasm_rhino_rail& rail = solving.reader.rows().rails[solving.motion.get().rail];
    double parameter{};
    return (path.curve && path.curve->GetClosestPoint(solving.pointer, &parameter) ? std::optional{parameter} : std::nullopt)
        .and_then([&](double at) {
            const ON_Interval domain = path.curve->Domain();
            const ON_Interval head{domain.Min(), at};
            double reached{};
            return magic_enum::enum_flags_test(rail.flags, rasm_rhino_rail_flags_by_length) ? path.length.and_then([&](double whole) {
                return head.Length() <= 0.0 ? std::optional{0.0} : path.curve->GetLength(&reached, 1.0e-8, &head) ? std::optional{reached / whole} : std::nullopt;
            })
                                                                                            : std::optional{domain.NormalizedParameterAt(at)};
        })
        .and_then([&](double along) {
            const scene::Scale scale{
                .range = ON_Interval{evaluate(solving.reader, rail.from), evaluate(solving.reader, rail.to)},
                .logarithmic = magic_enum::enum_flags_test(rail.flags, rasm_rhino_rail_flags_logarithmic),
            };
            return scale.value_at(path.curve->IsClosed() ? along + std::round(scale.fraction_of(solving.current[0]) - along) : along);
        });
}

auto solve_turn(const Solve_context& solving, const Frame& frame, const ON_Xform& target) -> void {
    const ON_Xform basis = ON_Xform::RotationTransformation(ON_Plane::World_xy, frame.plane);
    ON_3dVector translation;
    ON_Xform rotation;
    double yaw{};
    double pitch{};
    double roll{};
    const bool solved = (basis.Inverse() * target * basis).Inverse().DecomposeRigid(translation, rotation) != 0 && rotation.GetYawPitchRoll(yaw, pitch, roll);
    const auto angles = solved ? std::optional{std::array{-roll, -pitch, -yaw}} : std::nullopt;
    std::ranges::for_each(angles, [&](const std::array<double, 3>& euler) {
        solve_axes(solving, frame, [&](std::size_t index, std::size_t axis) {
            const double reference = position_of(solving, index, solving.current[index]);
            return value_of(solving, index, reference - std::remainder(reference - euler[axis], 2.0 * std::numbers::pi));
        });
    });
}

auto solve_rotation(const Solve_context& solving, const Frame& frame, const std::optional<std::array<ON_3dVector, 2>>& trackball, const Carry& carried, const std::optional<ON_Xform>& transform)
    -> void {
    const rasm_rhino_motion& motion = solving.motion;
    const ON_3dPoint& origin = frame.plane.origin;
    const auto one_axis = [&] {
        const std::size_t index = frame.slots[0];
        const ON_3dVector& axis = frame.directions[index];
        const auto projected = [&axis, &origin](const ON_3dPoint& point) {
            const ON_3dVector offset = point - origin;
            return offset - ((offset * axis) * axis);
        };
        const auto update = [&](const ON_3dVector& from, const ON_3dVector& to, double previous) {
            const double angle = signed_turn(from, to, axis);
            solving.next[0] = from.IsTiny() || to.IsTiny() ? solving.current[0] : value_of(solving, 0U, position_of(solving, 0U, previous) + angle);
        };
        const auto turned = [&] {
            const ON_3dVector& from = frame.directions[(index + 1U) % frame.directions.size()];
            update(from, projected(origin + (*transform * from)), solving.initial[0]);
        };
        const auto dragged = [&] {
            const auto delta = motion_of(solving.reader, motion, solving.current) * motion_of(solving.reader, motion, solving.initial).Inverse();
            update(projected(delta * solving.start), projected(solving.pointer), solving.current[0]);
        };
        transform && !transform->IsTranslation(ON_ZERO_TOLERANCE) ? turned() : dragged();
    };
    const auto many_axes = [&] {
        const auto known = transform.transform([&](const ON_Xform& held) { return held * motion_of(solving.reader, motion, solving.initial); });
        const auto rolled = known.or_else([&] {
            return trackball.transform([&](const auto& vectors) {
                ON_Xform delta;
                delta.Rotation(carried.pointer * vectors[0], carried.pointer * vectors[1], origin);
                return delta * motion_of(solving.reader, motion, solving.current);
            });
        });
        std::ranges::for_each(rolled, [&](const ON_Xform& target) { solve_turn(solving, frame, target); });
    };
    frame.count == 1U ? one_axis() : many_axes();
}

auto transform_frame(const Solve_context& solving, const ON_Plane& before, const ON_Xform& transform, CRhinoGumballFrame& dragged) -> bool {
    const rasm_rhino_motion& motion = solving.motion;
    if (!transform.IsTranslation(ON_ZERO_TOLERANCE)) {
        return dragged.Transform(transform);
    }
    const std::array axes{before.xaxis, before.yaxis, before.zaxis};
    switch (motion.kind) {
    case rasm_rhino_motion_kind_translate:
        return dragged.Transform(transform);
    case rasm_rhino_motion_kind_rotate: {
        const ON_3dVector& axis = axes[static_cast<std::size_t>(std::countr_zero(motion.axes))];
        const auto projected = [&](const ON_3dPoint& point) {
            const ON_3dVector from = point - before.origin;
            return from - ((from * axis) * axis);
        };
        const ON_3dVector from = projected(solving.start);
        const ON_3dVector to = projected(solving.pointer);
        return !from.IsTiny() && !to.IsTiny() && dragged.m_plane.Rotate(signed_turn(from, to, axis), axis, before.origin);
    }
    case rasm_rhino_motion_kind_scale:
        return std::ranges::all_of(std::views::indices(axes.size()), [&](std::size_t axis) {
            const double from = (solving.start - before.origin) * axes[axis];
            const double at = (solving.pointer - before.origin) * axes[axis];
            const auto index = static_cast<int>(axis);
            return (motion.axes & (1U << axis)) == 0U || std::fabs(from) <= ON_ZERO_TOLERANCE || dragged.SetScaleGripDistance(index, dragged.ScaleGripDistance(index) * at / from);
        });
    case rasm_rhino_motion_kind_along:
        return false;
    }
    unreachable_enumerator();
}

auto moved_frame(const Solve_context& solving, const Sample& sample, const Carry& carry, const std::optional<ON_Xform>& transform, double step) -> std::optional<ON_Plane> {
    const rasm_rhino_motion& motion = solving.motion;
    const GUMBALL_MODE mode = gumball_modes[std::to_underlying(motion.kind)][motion.axes];
    const ON_Plane before = scene::plane_at([initial = solving.initial](std::size_t index) { return initial[index]; });
    CRhinoGumballFrame gumball;
    if (mode == gb_mode_nothing || !gumball.SetFromPlane(before)) {
        return std::nullopt;
    }
    CRhinoGumballFrame after = transform ? gumball : CRhinoGumballFrame{};
    const auto dragged_to = [&] {
        ON_Line ray = sample.ray;
        ON_3dPoint target = solving.pointer;
        ON_Line direction;
        const bool rays = !sample.constrained && ray.Transform(carry.pointer) && gumball.GetDragToPoint(mode, solving.pointer, ray, target);
        return gumball.DragTo(mode, CRhinoGumballDragSettings{}, solving.start, rays ? target : solving.pointer, after, direction);
    };
    if (!(transform ? transform_frame(solving, before, *transform, after) : dragged_to())) {
        return std::nullopt;
    }
    const auto rounded = [step](double value) { return stepped(value, step); };
    const std::array axes{before.xaxis, before.yaxis, before.zaxis};
    ON_Plane plane = before;
    switch (motion.kind) {
    case rasm_rhino_motion_kind_translate: {
        const ON_3dVector distance = after.Center() - gumball.Center();
        const ON_3dVector snapped = std::ranges::fold_left(std::views::indices(axes.size()), ON_3dVector::ZeroVector, [&](const ON_3dVector& offset, std::size_t axis) {
            return (motion.axes & (1U << axis)) == 0U ? offset : offset + rounded(distance * axes[axis]) * axes[axis];
        });
        return plane.Translate(snapped) ? std::optional{plane} : std::nullopt;
    }
    case rasm_rhino_motion_kind_rotate: {
        const auto index = static_cast<std::size_t>(std::countr_zero(motion.axes));
        const ON_3dVector& axis = axes[index];
        const auto perpendicular = (index + 1U) % axes.size();
        const double angle = signed_turn(axes[perpendicular], after.Axis(static_cast<int>(perpendicular)), axis);
        return plane.Rotate(rounded(angle), axis, before.origin) ? std::optional{plane} : std::nullopt;
    }
    case rasm_rhino_motion_kind_scale: {
        const bool adjusted = std::ranges::all_of(std::views::indices(axes.size()), [&](std::size_t axis) {
            const auto index = static_cast<int>(axis);
            const double origin = gumball.ScaleGripDistance(index);
            return (motion.axes & (1U << axis)) == 0U || step <= 0.0 || !std::isnormal(origin) || after.SetScaleGripDistance(index, origin * rounded(after.ScaleGripDistance(index) / origin));
        });
        ON_Xform xform;
        return adjusted && CRhinoGumballFrame::GetXform(gumball, after, 0, xform) && plane.Transform(xform) ? std::optional{plane} : std::nullopt;
    }
    case rasm_rhino_motion_kind_along:
        return std::nullopt;
    }
    unreachable_enumerator();
}

auto solve_motion(const Solve_context& solving, const Frame& frame, const Sample& sample, const Carry& carry, const Rail_path& rail, const std::optional<ON_Xform>& transform) -> void {
    const rasm_rhino_motion& motion = solving.motion;
    switch (motion.kind) {
    case rasm_rhino_motion_kind_translate: {
        const std::optional<ON_3dPoint> base = sample.base.transform([&carry](const ON_3dPoint& point) { return carry.start * point; });
        solve_axes(solving, frame, [&](std::size_t index, std::size_t axis) {
            const ON_3dVector& direction = frame.directions[axis];
            return value_of(solving, index, base ? (solving.pointer - *base) * direction : position_of(solving, index, solving.initial[index]) + ((solving.pointer - solving.start) * direction));
        });
        return;
    }
    case rasm_rhino_motion_kind_rotate:
        solve_rotation(solving, frame, sample.trackball, carry, transform);
        return;
    case rasm_rhino_motion_kind_scale: {
        const ON_3dPoint& origin = frame.plane.origin;
        const bool transformed = transform && !transform->IsTranslation(ON_ZERO_TOLERANCE);
        const auto scaled = [&solving, &transform, transformed](std::size_t index, const ON_Line& line) {
            double at_pointer = 0.0;
            double at_start = 0.0;
            const auto direction = line.Direction();
            const double divisor = direction.LengthSquared();
            const auto ratio = transformed && divisor > ON_ZERO_TOLERANCE ? std::optional{((*transform * direction) * direction) / divisor}
                               : line.ClosestPointTo(solving.pointer, &at_pointer) && line.ClosestPointTo(solving.start, &at_start) && std::fabs(at_start) > ON_ZERO_TOLERANCE
                                   ? std::optional{at_pointer / at_start}
                                   : std::nullopt;
            return ratio.transform([&](double factor) { return value_of(solving, index, position_of(solving, index, solving.initial[index]) * factor); }).value_or(solving.current[index]);
        };
        if (solving.current.size() == 1U && frame.count > 1U) {
            solving.next[0] = solving.start.DistanceTo(origin) > ON_ZERO_TOLERANCE ? scaled(0U, ON_Line{origin, solving.start}) : solving.current[0];
        } else {
            solve_axes(solving, frame, [&](std::size_t index, std::size_t axis) { return scaled(index, ON_Line{origin, origin + frame.directions[axis]}); });
        }
        return;
    }
    case rasm_rhino_motion_kind_along:
        solving.next[0] = along_of(solving, rail).value_or(solving.current[0]);
        return;
    }
    unreachable_enumerator();
}

}

// --- [MAPS]

auto placement_of(const scene::Reader& reader, std::span<const double> values) -> ON_Xform { return product_of(reader, scene::slice(reader.rows().motions, reader.row().motions), values); }

auto outer_of(const scene::Reader& reader, std::span<const double> values) -> ON_Xform {
    const scene::Rows& rows = reader.rows();
    return product_of(reader,
        scene::slice(rows.motions, reader.row().motions) | std::views::filter([&](const rasm_rhino_motion& motion) {
            return std::ranges::none_of(scene::drag_slice(rows, reader.part(), rows.motions, &rasm_rhino_drag::motions), [&](const rasm_rhino_motion& held) { return scene::same(rows, motion, held); })
                   && std::ranges::none_of(scene::indices_of(motion.components), [&](std::uint32_t component) { return std::ranges::binary_search(rows.facts[reader.part()].writes, component); });
        }),
        values);
}

// --- [INCREMENTS]

auto increment_of(const scene::Reader& reader, std::uint32_t component) -> double {
    const scene::Rows& rows = reader.rows();
    const rasm_rhino_component& row = rows.components[component];
    if (!magic_enum::enum_flags_test(row.flags, rasm_rhino_component_flags_adaptive)) {
        return row.increment;
    }
    const double value = reader.list().values[component].current;
    const ON_Xform gauge = gauge_of(reader);
    const auto tick_at = [&](std::uint32_t primitive) -> std::optional<double> {
        const auto ruler = ruler_at(rows, primitive);
        if (!ruler) {
            return std::nullopt;
        }
        const scene::Reader owner = reader.at(rows.owners[primitive]);
        const ON_Xform placed = gauge * owner.placement().sized;
        const auto sampled = [&](const rasm_rhino_graduation& graduation) -> std::optional<double> {
            if (graduation.marks.count != 0U) {
                return std::nullopt;
            }
            const double tick = graduation.step / std::max(graduation.divisions, 1U);
            std::array<ON_3dPoint, 2> points{};
            std::array<ON_3dVector, 2> tangents{};
            sample(owner, rows.rails[ruler->rail], std::array{value, value + tick}, points, tangents);
            return points[0].IsValid() && points[1].IsValid() && ON_2dPoint{placed * points[0]}.DistanceTo(ON_2dPoint{placed * points[1]}) >= 1.0 ? std::optional{tick} : std::nullopt;
        };
        auto ticks = scene::slice(rows.graduations, ruler->graduations) | std::views::transform(sampled) | std::views::join;
        const auto shown = ticks.begin();
        return shown == ticks.end() ? std::nullopt : std::optional{*shown};
    };
    auto ticks = rulers_of(rows, reader.part(), component) | std::views::transform(tick_at) | std::views::join;
    const auto shown = ticks.begin();
    return shown == ticks.end() ? row.increment : magic_enum::enum_flags_test(row.flags, rasm_rhino_component_flags_logarithmic) ? (row.range.t0 + *shown) / row.range.t0 : *shown;
}

// --- [INVERSES]

auto invert(const scene::Reader& reader,
    const Sample& sample,
    std::span<const Rail_path> rails,
    std::span<const double> initials,
    std::span<const double> currents,
    std::span<double> requested,
    const std::flat_map<std::uint32_t, double>& increments,
    bool snapped) -> void {
    const scene::Rows& rows = reader.rows();
    const ON_Xform into = outer_of(reader, currents).Inverse();
    const auto motions = scene::drag_slice(rows, reader.part(), rows.motions, &rasm_rhino_drag::motions);
    static_cast<void>(std::ranges::fold_left(std::views::zip(motions, rails), Carry{.pointer = into, .start = into}, [&](const Carry& carry, const auto& entry) {
        const auto& [motion, rail] = entry;
        const Solve_context solving{
            .reader = reader,
            .motion = motion,
            .initial = scene::slice(initials, motion.components),
            .current = scene::slice(currents, motion.components),
            .next = scene::slice(requested, motion.components),
            .pointer = carry.pointer * sample.pointer,
            .start = carry.start * sample.start,
        };
        const std::optional<Frame> frame = frame_of(reader, motion);
        const auto local = sample.transform.transform([&](const ON_Xform& transform) { return carry.pointer * transform * carry.start.Inverse(); });
        frame ? solve_motion(solving, *frame, sample, carry, rail, local)
              : static_cast<void>(std::ranges::for_each(moved_frame(solving, sample, carry, local, snapped ? 0.0 : increments.find(motion.components.first)->second), [&](const ON_Plane& plane) {
                    std::ranges::copy(
                        std::array{plane.origin.x, plane.origin.y, plane.origin.z, plane.xaxis.x, plane.xaxis.y, plane.xaxis.z, plane.yaxis.x, plane.yaxis.y, plane.yaxis.z}, solving.next.begin());
                }));
        return Carry{
            .pointer = motion_of(reader, motion, solving.next).Inverse() * carry.pointer,
            .start = motion_of(reader, motion, solving.initial).Inverse() * carry.start,
        };
    }));
}

}
