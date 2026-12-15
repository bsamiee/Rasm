#include "rhino/interactive/gestures/solvers.hpp"

#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <flat_map>
#include <functional>
#include <numbers>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/interactive/lists/motions.h"
#include "rhino/interactive/lists/primitives.h"
#include "rhino/interactive/lists/scalars.h"
#include "rhino/interactive/scene/cache.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/rulers.hpp"
#include "rhino/interactive/scene/screens.hpp"

namespace rhino::interactive::gestures {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Carry {
    ON_Xform pointer;
    ON_Xform start;
};

struct Solving {
    scene::Reader reader;
    std::reference_wrapper<const rasm_rhino_motion> motion;
    std::reference_wrapper<const Motion_start> pressed;
    std::reference_wrapper<const Sample> sample;
    std::span<const double> initial;
    std::span<const double> current;
    std::span<double> next;
    std::optional<ON_3dPoint> base;
    std::optional<ON_Xform> transform;
    ON_Xform into;
    ON_3dPoint pointer;
    ON_3dPoint start;

    auto frame() const -> const Frame& { return pressed.get().frame; }

    auto transformed() const -> bool { return transform && !transform->IsTranslation(ON_ZERO_TOLERANCE); }
};

struct Motion_kind {
    rasm_rhino_motion_kind kind;
    std::array<GUMBALL_MODE, 1U << scene::coordinates> modes;
    void (*solve)(const Solving& solving);
    bool (*shift)(const Solving& solving, CRhinoGumballFrame& dragged);
    std::optional<ON_Plane> (*place)(const Frame& frame, const CRhinoGumballFrame& gumball, const CRhinoGumballFrame& after, double step);
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [AXES]

auto position_of(const Solving& solving, std::size_t index, double value) -> double { return motion_value_of(solving.reader, solving.motion, index, value); }

auto value_of(const Solving& solving, std::size_t index, double placed) -> double {
    const scene::Rows& rows = solving.reader.rows();
    const rasm_rhino_motion& motion = solving.motion;
    const std::span<const rasm_rhino_scalar> spans = scene::slice(rows.scalars, motion.spans);
    const auto ranged = [&] {
        const rasm_rhino_component& component = rows.components[motion.components.first + index];
        const ON_Interval reach{evaluate(solving.reader, spans[2U * index]), evaluate(solving.reader, spans[(2U * index) + 1U])};
        return std::isnormal(reach.Length()) ? scene::scale_of(component).value_at(reach.NormalizedParameterAt(placed)).value_or(solving.current[index]) : solving.current[index];
    };
    const double value = !ON_IsValid(placed) ? solving.current[index] : spans.empty() ? placed : ranged();
    return ON_IsValid(value) ? value : solving.current[index];
}

auto solve_axes(const Solving& solving, std::invocable<std::size_t, std::size_t> auto solve) -> void {
    std::ranges::transform(std::views::indices(solving.next.size()), solving.frame().axes(), solving.next.begin(), solve);
}

auto rejection_of(const ON_3dVector& offset, const ON_3dVector& axis) -> ON_3dVector { return offset - ((offset * axis) * axis); }

// --- [TRANSLATING]

auto solve_translation(const Solving& solving) -> void {
    solve_axes(solving, [&](std::size_t index, std::size_t axis) {
        const ON_3dVector& direction = solving.frame().directions[axis];
        return value_of(
            solving, index, solving.base ? (solving.pointer - *solving.base) * direction : position_of(solving, index, solving.initial[index]) + ((solving.pointer - solving.start) * direction));
    });
}

auto shift_translation(const Solving& solving, CRhinoGumballFrame& dragged) -> bool { return dragged.Transform(*solving.transform); }

auto place_translation(const Frame& frame, const CRhinoGumballFrame& gumball, const CRhinoGumballFrame& after, double step) -> std::optional<ON_Plane> {
    const ON_3dVector distance = after.Center() - gumball.Center();
    const auto snapped = frame.axes() | std::views::transform([&](std::size_t axis) { return stepped(distance * frame.directions[axis], step) * frame.directions[axis]; });
    ON_Plane plane = frame.plane;
    return plane.Translate(std::ranges::fold_left(snapped, ON_3dVector::ZeroVector, std::plus{})) ? std::optional{plane} : std::nullopt;
}

// --- [ROTATING]

auto solve_turn(const Solving& solving, const ON_Xform& target) -> void {
    const ON_Xform basis = ON_Xform::RotationTransformation(ON_Plane::World_xy, solving.frame().plane);
    ON_3dVector translation;
    ON_Xform rotation;
    const auto angles = [&] {
        double yaw{};
        double pitch{};
        double roll{};
        const bool solved = (basis.Inverse() * target * basis).Inverse().DecomposeRigid(translation, rotation) != 0 && rotation.GetYawPitchRoll(yaw, pitch, roll);
        return solved ? std::optional{std::array{-roll, -pitch, -yaw}} : std::nullopt;
    };
    std::ranges::for_each(angles(), [&](const std::array<double, 3>& euler) {
        solve_axes(solving, [&](std::size_t index, std::size_t axis) {
            const double reference = position_of(solving, index, solving.current[index]);
            return value_of(solving, index, reference - std::remainder(reference - euler[axis], 2.0 * std::numbers::pi));
        });
    });
}

auto solve_rotation(const Solving& solving) -> void {
    const rasm_rhino_motion& motion = solving.motion;
    const Frame& frame = solving.frame();
    const ON_3dPoint& origin = frame.plane.origin;
    const auto one_axis = [&] {
        const std::size_t index = frame.slots[0];
        const ON_3dVector& axis = frame.directions[index];
        const auto update = [&](const ON_3dVector& from, const ON_3dVector& to, double previous) {
            const bool valid = from.IsValid() && to.IsValid() && !from.IsTiny() && !to.IsTiny();
            solving.next[0] = valid ? value_of(solving, 0U, position_of(solving, 0U, previous) + signed_turn(from, to, axis)) : solving.current[0];
        };
        const auto turned = [&] {
            const ON_3dVector& from = frame.directions[(index + 1U) % frame.directions.size()];
            update(from, rejection_of(*solving.transform * from, axis), solving.initial[0]);
        };
        const auto dragged = [&] {
            const ON_3dPoint held = motion_of(solving.reader, motion, solving.current) * (solving.pressed.get().inverse * solving.start);
            update(rejection_of(held - origin, axis), rejection_of(solving.pointer - origin, axis), solving.current[0]);
        };
        solving.transformed() ? turned() : dragged();
    };
    const auto many_axes = [&] {
        const auto known = solving.transform.transform([&](const ON_Xform& held) { return held * motion_of(solving.reader, motion, solving.initial); });
        const auto rolled = known.or_else([&] {
            return solving.sample.get().trackball.transform([&](const auto& vectors) {
                ON_Xform delta;
                delta.Rotation(solving.into * vectors[0], solving.into * vectors[1], origin);
                return delta * motion_of(solving.reader, motion, solving.current);
            });
        });
        std::ranges::for_each(rolled, [&](const ON_Xform& target) { solve_turn(solving, target); });
    };
    frame.count == 1U ? one_axis() : many_axes();
}

auto shift_rotation(const Solving& solving, CRhinoGumballFrame& dragged) -> bool {
    const Frame& frame = solving.frame();
    const ON_3dPoint& origin = frame.plane.origin;
    const ON_3dVector& axis = frame.directions[frame.slots[0]];
    const ON_3dVector from = rejection_of(solving.start - origin, axis);
    const ON_3dVector to = rejection_of(solving.pointer - origin, axis);
    return !from.IsTiny() && !to.IsTiny() && dragged.m_plane.Rotate(signed_turn(from, to, axis), axis, origin);
}

auto place_rotation(const Frame& frame, const CRhinoGumballFrame&, const CRhinoGumballFrame& after, double step) -> std::optional<ON_Plane> {
    const std::size_t index = frame.slots[0];
    const ON_3dVector& axis = frame.directions[index];
    const std::size_t perpendicular = (index + 1U) % frame.directions.size();
    ON_Plane plane = frame.plane;
    return plane.Rotate(stepped(signed_turn(frame.directions[perpendicular], after.Axis(static_cast<int>(perpendicular)), axis), step), axis, frame.plane.origin) ? std::optional{plane} : std::nullopt;
}

// --- [SCALING]

auto solve_scale(const Solving& solving) -> void {
    const Frame& frame = solving.frame();
    const ON_3dPoint& origin = frame.plane.origin;
    const bool uniform = solving.current.size() == 1U && frame.count > 1U;
    const ON_3dVector start = solving.start - origin;
    const auto projections = frame.axes() | std::views::transform([&](std::size_t axis) { return (start * frame.directions[axis]) * frame.directions[axis]; });
    ON_3dVector radial = uniform && frame.count < frame.directions.size() ? std::ranges::fold_left(projections, ON_3dVector::ZeroVector, std::plus{}) : start;
    const double radius = uniform ? radial.LengthAndUnitize() : 0.0;
    solve_axes(solving, [&](std::size_t index, std::size_t axis) {
        const ON_3dVector& direction = uniform ? radial : frame.directions[axis];
        const double travel = uniform ? radius : start * direction;
        const auto projected = [&] { return std::fabs(travel) > ON_ZERO_TOLERANCE ? std::optional{((solving.pointer - origin) * direction) / travel} : std::nullopt; };
        const auto ratio = uniform && (!ON_IsValid(radius) || radius <= ON_ZERO_TOLERANCE) ? std::nullopt
                           : solving.transformed()                                         ? std::optional{(*solving.transform * direction) * direction}
                                                                                           : projected();
        return ratio.transform([&](double factor) { return value_of(solving, index, position_of(solving, index, solving.initial[index]) * factor); }).value_or(solving.current[index]);
    });
}

auto shift_scale(const Solving& solving, CRhinoGumballFrame& dragged) -> bool {
    const Frame& frame = solving.frame();
    return std::ranges::all_of(frame.axes(), [&](std::size_t axis) {
        const double from = (solving.start - frame.plane.origin) * frame.directions[axis];
        const double at = (solving.pointer - frame.plane.origin) * frame.directions[axis];
        const auto index = static_cast<int>(axis);
        return std::fabs(from) <= ON_ZERO_TOLERANCE || dragged.SetScaleGripDistance(index, dragged.ScaleGripDistance(index) * (at / from));
    });
}

auto place_scale(const Frame& frame, const CRhinoGumballFrame& gumball, const CRhinoGumballFrame& after, double step) -> std::optional<ON_Plane> {
    CRhinoGumballFrame scaled = after;
    const bool adjusted = std::ranges::all_of(frame.axes(), [&](std::size_t axis) {
        const auto index = static_cast<int>(axis);
        const double origin = gumball.ScaleGripDistance(index);
        return step <= 0.0 || !std::isnormal(origin) || scaled.SetScaleGripDistance(index, origin * stepped(scaled.ScaleGripDistance(index) / origin, step));
    });
    ON_Xform xform;
    ON_Plane plane = frame.plane;
    return adjusted && CRhinoGumballFrame::GetXform(gumball, scaled, 0, xform) && plane.Transform(xform) ? std::optional{plane} : std::nullopt;
}

// --- [SLIDING]

auto solve_along(const Solving& solving) -> void {
    const rasm_rhino_rail& rail = solving.reader.rows().rails[solving.motion.get().rail];
    const Motion_start& pressed = solving.pressed;
    double parameter{};
    solving.next[0] =
        (pressed.rail && pressed.rail->GetClosestPoint(solving.pointer, &parameter) ? std::optional{parameter} : std::nullopt)
            .and_then([&](double at) {
                const ON_Interval domain = pressed.rail->Domain();
                const auto length_fraction = [&](double whole) -> std::optional<double> {
                    const ON_Interval head{domain.Min(), at};
                    double reached{};
                    return head.IsIncreasing() && !pressed.rail->GetLength(&reached, 1.0e-8, &head) ? std::nullopt : std::optional{reached / whole};
                };
                return magic_enum::enum_flags_test(rail.flags, rasm_rhino_rail_flags_by_length) ? pressed.length.and_then(length_fraction) : std::optional{domain.NormalizedParameterAt(at)};
            })
            .and_then([&](double along) {
                const scene::Scale scale{
                    .range = ON_Interval{evaluate(solving.reader, rail.from), evaluate(solving.reader, rail.to)},
                    .logarithmic = magic_enum::enum_flags_test(rail.flags, rasm_rhino_rail_flags_logarithmic)
                };
                return scale.value_at(pressed.rail->IsClosed() ? along + std::round(scale.fraction_of(solving.current[0]) - along) : along);
            })
            .value_or(solving.current[0]);
}

// --- [KINDS]

constexpr std::array motion_kinds{
    Motion_kind{
        .kind = rasm_rhino_motion_kind_translate,
        .modes = {gb_mode_nothing, gb_mode_translatex, gb_mode_translatey, gb_mode_translatexy, gb_mode_translatez, gb_mode_translatezx, gb_mode_translateyz, gb_mode_translatefree},
        .solve = solve_translation,
        .shift = shift_translation,
        .place = place_translation
    },
    Motion_kind{
        .kind = rasm_rhino_motion_kind_rotate,
        .modes = {gb_mode_nothing, gb_mode_rotatex, gb_mode_rotatey, gb_mode_nothing, gb_mode_rotatez, gb_mode_nothing, gb_mode_nothing, gb_mode_nothing},
        .solve = solve_rotation,
        .shift = shift_rotation,
        .place = place_rotation
    },
    Motion_kind{
        .kind = rasm_rhino_motion_kind_scale,
        .modes = {gb_mode_nothing, gb_mode_scalex, gb_mode_scaley, gb_mode_scalexy, gb_mode_scalez, gb_mode_scalezx, gb_mode_scaleyz, gb_mode_nothing},
        .solve = solve_scale,
        .shift = shift_scale,
        .place = place_scale
    },
    Motion_kind{
        .kind = rasm_rhino_motion_kind_along,
        .modes = {},
        .solve = solve_along,
        .shift = [](const Solving&, CRhinoGumballFrame&) { return false; },
        .place = [](const Frame&, const CRhinoGumballFrame&, const CRhinoGumballFrame&, double) -> std::optional<ON_Plane> { return std::nullopt; }
    }
};

static_assert(scene::indexed(motion_kinds, &Motion_kind::kind));

auto solve_plane(const Solving& solving, double step) -> void {
    const rasm_rhino_motion& motion = solving.motion;
    const Motion_kind& kind = motion_kinds[motion.kind];
    const GUMBALL_MODE mode = kind.modes[motion.axes];
    const Sample& sample = solving.sample;
    CRhinoGumballFrame gumball;
    const auto moved = [&] -> std::optional<ON_Plane> {
        CRhinoGumballFrame after = solving.transform ? gumball : CRhinoGumballFrame{};
        const auto dragged = [&] {
            ON_Line ray = sample.ray;
            ON_3dPoint target = solving.pointer;
            ON_Line direction;
            const bool projected = !sample.constrained && ray.Transform(solving.into) && gumball.GetDragToPoint(mode, solving.pointer, ray, target);
            return gumball.DragTo(mode, CRhinoGumballDragSettings{}, solving.start, projected ? target : solving.pointer, after, direction);
        };
        const bool placed = !solving.transform ? dragged() : solving.transformed() ? after.Transform(*solving.transform) : kind.shift(solving, after);
        return placed ? kind.place(solving.frame(), gumball, after, step) : std::nullopt;
    };
    const auto settled = [&] { return mode != gb_mode_nothing && gumball.SetFromPlane(solving.frame().plane) ? moved() : std::nullopt; };
    std::ranges::for_each(settled(), [&](const ON_Plane& plane) {
        std::ranges::copy(std::array{plane.origin.x, plane.origin.y, plane.origin.z, plane.xaxis.x, plane.xaxis.y, plane.xaxis.z, plane.yaxis.x, plane.yaxis.y, plane.yaxis.z}, solving.next.begin());
    });
}

// --- [TICKS]

auto visible_tick(const scene::Reader& owner, const rasm_rhino_ruler& ruler, const ON_Xform& gauge, double value) -> std::optional<double> {
    const scene::Rows& rows = owner.rows();
    const std::vector<double> ticks = scene::slice(rows.graduations, ruler.graduations)
                                      | std::views::filter([](const rasm_rhino_graduation& graduation) { return graduation.marks.count == 0U; })
                                      | std::views::transform([](const rasm_rhino_graduation& graduation) { return graduation.step / std::max(graduation.divisions, 1U); })
                                      | std::ranges::to<std::vector>();
    std::vector<double> values(ticks.size() + 1U, value);
    std::ranges::transform(ticks, values.begin() + 1, std::bind_front(std::plus{}, value));
    std::vector<ON_3dPoint> points(values.size());
    std::vector<ON_3dVector> tangents(values.size());
    sample(owner, ruler.rail, values, points, tangents);
    const ON_Xform placed = gauge * owner.placement().frame.sized;
    const ON_2dPoint origin{placed * points.front()};
    const auto entries = std::views::zip(ticks, points | std::views::drop(1));
    const auto found = std::ranges::find_if(entries, [&](const auto& entry) {
        const auto& [tick, point] = entry;
        return points.front().IsValid() && point.IsValid() && origin.DistanceTo(ON_2dPoint{placed * point}) >= 1.0;
    });
    return found == entries.end() ? std::nullopt : std::optional{std::get<0>(*found)};
}

auto adaptive_increment(const scene::Reader& reader, std::uint32_t component) -> std::optional<double> {
    const scene::Rows& rows = reader.rows();
    const rasm_rhino_component& row = rows.components[component];
    const bool logarithmic = magic_enum::enum_flags_test(row.flags, rasm_rhino_component_flags_logarithmic);
    auto ticks = rulers_of(rows, reader.part(), component) | std::views::transform([&](const Located_ruler& location) {
        return visible_tick(reader.at(rows.owners[location.primitive]), location.row, gauge_of(reader), reader.list().values[component].current);
    }) | std::views::join;
    const auto shown = ticks.begin();
    return shown == ticks.end() || (logarithmic && row.range.t0 <= 0.0) ? std::nullopt : std::optional{logarithmic ? 1.0 + (*shown / row.range.t0) : *shown};
}

}

// --- [SHOWING]

auto measured(std::optional<Caption>& held, const Caption_key& caption) -> const scene::Run& {
    return scene::current(held, caption, [](const Caption_key& key) { return scene::measure(key.text, *key.rows, *key.style, key.measures[0], key.measures[1]); }).run;
}

// --- [MAPS]

auto placement_of(const scene::Reader& reader, std::span<const rasm_rhino_motion> motions, std::span<const double> values) -> ON_Xform {
    return std::ranges::fold_left(motions, ON_Xform::IdentityTransformation, [&](const ON_Xform& product, const rasm_rhino_motion& motion) {
        return ON_Xform{product * motion_of(reader, motion, scene::slice(values, motion.components))};
    });
}

auto outer_of(const scene::Reader& reader) -> std::vector<rasm_rhino_motion> {
    const scene::Rows& rows = reader.rows();
    return scene::slice(rows.motions, reader.row().motions) | std::views::filter([&](const rasm_rhino_motion& motion) {
        return std::ranges::none_of(scene::drag_slice(rows, reader.part(), rows.motions, &rasm_rhino_drag::motions), [&](const rasm_rhino_motion& held) { return scene::same(rows, motion, held); })
               && std::ranges::none_of(scene::indices_of(motion.components), [&](std::uint32_t component) { return std::ranges::binary_search(rows.facts[reader.part()].writes, component); });
    }) | std::ranges::to<std::vector>();
}

// --- [INCREMENTS]

auto increment_of(const scene::Reader& reader, std::uint32_t component) -> double {
    const rasm_rhino_component& row = reader.rows().components[component];
    return magic_enum::enum_flags_test(row.flags, rasm_rhino_component_flags_adaptive) ? adaptive_increment(reader, component).value_or(row.increment) : row.increment;
}

// --- [INVERSES]

auto invert(const scene::Reader& reader, const Drag& drag, const Sample& sample, std::span<const double> currents, std::span<double> requested, const std::flat_map<std::uint32_t, double>& increments)
    -> void {
    const std::span<const rasm_rhino_motion> motions = scene::drag_slice(reader.rows(), reader.part(), reader.rows().motions, &rasm_rhino_drag::motions);
    const ON_Xform into = placement_of(reader, drag.outer, currents).Inverse();
    const auto carried_past = [&](const Carry& carry, std::size_t index) {
        return Carry{.pointer = motion_of(reader, motions[index], scene::slice(requested, motions[index].components)).Inverse() * carry.pointer, .start = drag.motions[index].inverse * carry.start};
    };
    std::ranges::for_each(std::views::indices(motions.size()), [&](std::size_t index) {
        const Carry carry = std::ranges::fold_left(std::views::indices(index), Carry{.pointer = into, .start = into}, carried_past);
        const rasm_rhino_motion& motion = motions[index];
        const Solving solving{
            .reader = reader,
            .motion = motion,
            .pressed = drag.motions[index],
            .sample = sample,
            .initial = scene::slice(drag.initials, motion.components),
            .current = scene::slice(currents, motion.components),
            .next = scene::slice(requested, motion.components),
            .base = drag.settings.base.transform([&carry](const ON_3dPoint& point) { return carry.start * point; }),
            .transform = sample.transform.transform([&carry](const ON_Xform& transform) { return carry.pointer * transform * carry.start.Inverse(); }),
            .into = carry.pointer,
            .pointer = carry.pointer * drag.geared,
            .start = carry.start * drag.start
        };
        scene::moves_plane(motion) ? solve_plane(solving, sample.snapped ? 0.0 : increments.find(motion.components.first)->second) : motion_kinds[motion.kind].solve(solving);
    });
}

}
