#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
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
    if (spans.empty()) {
        return placed;
    }
    const rasm_rhino_component& component = rows.components[motion.components.first + index];
    const ON_Interval reach{evaluate(solving.reader, spans[2U * index]), evaluate(solving.reader, spans[(2U * index) + 1U])};
    return std::isnormal(reach.Length()) ? scene::value_at(component, reach.NormalizedParameterAt(placed)).value_or(solving.current[index]) : solving.current[index];
}

template <std::invocable<std::size_t, std::size_t> Solve>
auto solve_axes(const Solve_context& solving, const Frame& frame, Solve solve) -> void {
    std::ranges::transform(std::views::indices(frame.count), frame.axes(), solving.next.begin(), solve);
}

auto along_of(const Solve_context& solving) -> std::optional<double> {
    const rasm_rhino_rail& rail = solving.reader.rows().rails[solving.motion.get().rail];
    const std::shared_ptr<const ON_Curve> curve = rail_of(solving.reader, rail);
    double parameter = 0.0;
    if (!curve || !curve->GetClosestPoint(solving.pointer, &parameter)) {
        return std::nullopt;
    }
    const ON_Interval domain = curve->Domain();
    const ON_Interval head{domain.Min(), parameter};
    double whole = 0.0;
    double reached = 0.0;
    const ON_Interval scale{evaluate(solving.reader, rail.from), evaluate(solving.reader, rail.to)};
    const bool logarithmic = magic_enum::enum_flags_test(rail.flags, rasm_rhino_rail_flags_logarithmic);
    return (!magic_enum::enum_flags_test(rail.flags, rasm_rhino_rail_flags_by_length) ? std::optional{domain.NormalizedParameterAt(parameter)}
            : !curve->GetLength(&whole) || !std::isnormal(whole)                      ? std::nullopt
            : head.Length() <= 0.0                                                    ? std::optional{0.0}
            : curve->GetLength(&reached, 1.0e-8, &head)                               ? std::optional{reached / whole}
                                                                                      : std::nullopt)
        .and_then(
            [&](double along) { return scene::value_at(scale, logarithmic, curve->IsClosed() ? along + std::round(scene::fraction_of(scale, logarithmic, solving.current[0]) - along) : along); });
}

auto solve_rotation(const Solve_context& solving, const Frame& frame, const std::optional<std::array<ON_3dVector, 2>>& trackball, const ON_Xform& carried) -> void {
    const rasm_rhino_motion& motion = solving.motion;
    const ON_3dPoint& origin = frame.plane.origin;
    if (frame.count == 1U) {
        const ON_3dVector& axis = frame.directions[frame.slots[0]];
        const auto projected = [&axis, &origin](const ON_3dPoint& point) {
            const ON_3dVector offset = point - origin;
            return offset - ((offset * axis) * axis);
        };
        const ON_3dVector from = projected(motion_of(solving.reader, motion, solving.current) * motion_of(solving.reader, motion, solving.initial).Inverse() * solving.start);
        const ON_3dVector to = projected(solving.pointer);
        if (!from.IsTiny() && !to.IsTiny()) {
            solving.next[0] = value_of(solving, 0U, position_of(solving, 0U, solving.current[0]) + std::atan2(ON_CrossProduct(from, to) * axis, from * to));
        }
        return;
    }
    if (!trackball) {
        return;
    }
    ON_Xform rolled;
    rolled.Rotation(carried * (*trackball)[0], carried * (*trackball)[1], origin);
    const ON_Xform basis = ON_Xform::RotationTransformation(ON_Plane::World_xy, frame.plane);
    ON_3dVector translation;
    ON_Xform rotation;
    double yaw = 0.0;
    double pitch = 0.0;
    double roll = 0.0;
    if ((basis.Inverse() * rolled * motion_of(solving.reader, motion, solving.current) * basis).Inverse().DecomposeRigid(translation, rotation) != 0 && rotation.GetYawPitchRoll(yaw, pitch, roll)) {
        solve_axes(solving, frame, [&](std::size_t index, std::size_t axis) {
            const double reference = position_of(solving, index, solving.current[index]);
            return value_of(solving, index, reference - std::remainder(reference - std::array{-roll, -pitch, -yaw}[axis], 2.0 * std::numbers::pi));
        });
    }
}

auto solve_motion(const Solve_context& solving, const Sample& sample, const Carry& carry) -> void {
    const rasm_rhino_motion& motion = solving.motion;
    const std::optional<Frame> frame = frame_of(solving.reader, motion);
    if (!frame) {
        const GUMBALL_MODE mode = gumball_modes[std::to_underlying(motion.kind)][motion.axes];
        const ON_Plane before = scene::plane_at([initial = solving.initial](std::size_t index) { return initial[index]; });
        CRhinoGumballFrame gumball;
        CRhinoGumballFrame dragged;
        ON_Line ray = sample.ray;
        ON_3dPoint target = solving.pointer;
        ON_Line line;
        ON_Xform xform;
        ON_Plane after = before;
        if (mode != gb_mode_nothing && ray.Transform(carry.pointer) && gumball.SetFromPlane(before)
            && gumball.DragTo(mode, CRhinoGumballDragSettings{}, solving.start, gumball.GetDragToPoint(mode, solving.pointer, ray, target) ? target : solving.pointer, dragged, line)
            && CRhinoGumballFrame::GetXform(gumball, dragged, 0, xform) && after.Transform(xform)) {
            std::ranges::copy(std::array{after.origin.x, after.origin.y, after.origin.z, after.xaxis.x, after.xaxis.y, after.xaxis.z, after.yaxis.x, after.yaxis.y, after.yaxis.z},
                              solving.next.begin());
        }
        return;
    }
    switch (motion.kind) {
    case rasm_rhino_motion_kind_translate: {
        const std::optional<ON_3dPoint> base = sample.base.transform([&carry](const ON_3dPoint& point) { return carry.start * point; });
        solve_axes(solving, *frame, [&](std::size_t index, std::size_t axis) {
            const ON_3dVector& direction = frame->directions[axis];
            return value_of(solving, index, base ? (solving.pointer - *base) * direction : position_of(solving, index, solving.initial[index]) + ((solving.pointer - solving.start) * direction));
        });
        return;
    }
    case rasm_rhino_motion_kind_rotate:
        solve_rotation(solving, *frame, sample.trackball, carry.pointer);
        return;
    case rasm_rhino_motion_kind_scale: {
        const ON_3dPoint& origin = frame->plane.origin;
        const auto scaled = [&solving](std::size_t index, const ON_Line& line) {
            double at_pointer = 0.0;
            double at_start = 0.0;
            return line.ClosestPointTo(solving.pointer, &at_pointer) && line.ClosestPointTo(solving.start, &at_start) && std::fabs(at_start) > ON_ZERO_TOLERANCE
                       ? value_of(solving, index, position_of(solving, index, solving.initial[index]) * (at_pointer / at_start))
                       : solving.current[index];
        };
        if (solving.current.size() == 1U && frame->count > 1U) {
            solving.next[0] = solving.start.DistanceTo(origin) > ON_ZERO_TOLERANCE ? scaled(0U, ON_Line{origin, solving.start}) : solving.current[0];
            return;
        }
        solve_axes(solving, *frame, [&](std::size_t index, std::size_t axis) { return scaled(index, ON_Line{origin, origin + frame->directions[axis]}); });
        return;
    }
    case rasm_rhino_motion_kind_along:
        solving.next[0] = along_of(solving).value_or(solving.current[0]);
        return;
    }
    unreachable_enumerator();
}

}

// --- [MAPS]

auto placement_of(const scene::Reader& reader, std::span<const double> values) -> ON_Xform { return product_of(reader, scene::slice(reader.rows().motions, reader.row().motions), values); }

auto outer_of(const scene::Reader& reader, std::span<const double> values) -> ON_Xform {
    const scene::Rows& rows = reader.rows();
    return product_of(
        reader,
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
    for (const std::uint32_t primitive : rulers_of(rows, reader.part(), component)) {
        const scene::Reader owner = reader.at(rows.owners[primitive]);
        const std::optional<const rasm_rhino_ruler&> maybe_ruler = ruler_at(rows, primitive);
        if (!maybe_ruler) {
            continue;
        }
        const rasm_rhino_ruler& ruler = *maybe_ruler;
        const ON_Xform placed = gauge_of(reader) * owner.placement().sized;
        for (const rasm_rhino_graduation& graduation :
             scene::slice(rows.graduations, ruler.graduations) | std::views::filter([](const rasm_rhino_graduation& held) { return held.marks.count == 0U; })) {
            const double tick = graduation.step / std::max(graduation.divisions, 1U);
            std::array<ON_3dPoint, 2> points{};
            std::array<ON_3dVector, 2> tangents{};
            sample(owner, rows.rails[ruler.rail], std::array{value, value + tick}, points, tangents);
            if (points[0].IsValid() && points[1].IsValid() && ON_2dPoint{placed * points[0]}.DistanceTo(ON_2dPoint{placed * points[1]}) >= 1.0) {
                return magic_enum::enum_flags_test(row.flags, rasm_rhino_component_flags_logarithmic) ? (row.range.t0 + tick) / row.range.t0 : tick;
            }
        }
    }
    return row.increment;
}

// --- [INVERSES]

auto invert(const scene::Reader& reader, const Sample& sample, std::span<const double> initials, std::span<const double> currents) -> std::vector<double> {
    const scene::Rows& rows = reader.rows();
    std::vector<double> requested = currents | std::ranges::to<std::vector>();
    const ON_Xform into = outer_of(reader, currents).Inverse();
    Carry carry{.pointer = into, .start = into};
    for (const rasm_rhino_motion& motion : scene::drag_slice(rows, reader.part(), rows.motions, &rasm_rhino_drag::motions)) {
        const Solve_context solving{
            .reader = reader,
            .motion = motion,
            .initial = scene::slice(initials, motion.components),
            .current = scene::slice(currents, motion.components),
            .next = scene::slice(requested, motion.components),
            .pointer = carry.pointer * sample.pointer,
            .start = carry.start * sample.start,
        };
        solve_motion(solving, sample, carry);
        carry = Carry{
            .pointer = motion_of(reader, motion, solving.next).Inverse() * carry.pointer,
            .start = motion_of(reader, motion, solving.initial).Inverse() * carry.start,
        };
    }
    return requested;
}

}
