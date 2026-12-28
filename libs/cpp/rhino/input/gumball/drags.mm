#include "drags.hpp"

#import <AppKit/NSApplication.h>
#include <boost/scope/scope_exit.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstdint>
#include <expected>
#include <functional>
#include <optional>
#include <ranges>
#include <span>
#include <utility>

#include "frames.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.h"
#include "rhino/values/text.hpp"
#include "rhino/viewport/displays.hpp"
#include "rhino/viewport/picks.hpp"
#include "rhino/widgets/interaction/constraints.hpp"
#include "rhino/widgets/interaction/monitors.hpp"
#include "rhino/widgets/interaction/solvers.hpp"
#include "rhino/widgets/interaction/transforms.hpp"

namespace rhino::input::gumball {

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

enum class Quantity : std::uint8_t { distance, radians, factor };

struct Handle {
    rhino_gumball_action action;
    unsigned int directions{};
    int axis{-1};
    ON_3dVector along{ON_3dVector::ZeroVector};
    rhino_gumball_direction_kind kind{rhino_gumball_direction_kind_none};
    int slot{-1};

    auto quantity() const -> Quantity {
        switch (action) {
        case rhino_gumball_action_scale:
            return Quantity::factor;
        case rhino_gumball_action_rotate:
            return Quantity::radians;
        case rhino_gumball_action_rest:
        case rhino_gumball_action_translate:
        case rhino_gumball_action_extrude:
        case rhino_gumball_action_cut:
        case rhino_gumball_action_extend:
        case rhino_gumball_action_loft:
            return Quantity::distance;
        }
        __builtin_verbose_trap("gumball", "invalid action");
    }

    auto accepts_number() const -> bool { return quantity() != Quantity::distance || !along.IsZero(); }

    auto ordinal() const -> int { return kind == rhino_gumball_direction_kind_edge ? static_cast<int>(compass) + slot : slot; }
};

struct Pose {
    CRhinoGumballFrame frame;
    ON_Line line{ON_Line::UnsetLine};
    ON_Xform delta{ON_Xform::IdentityTransformation};
    double radians{};
    double unrounded{};
    ON_3dVector factors{1.0, 1.0, 1.0};
};

struct Accepted {
    Pose pose;
    rhino_gumball_drag result;
    Handle handle;
    GUMBALL_MODE mode;
    std::uint32_t modifiers;
};

struct Press {
    ON_2dPoint screen;
    std::optional<double> constraint{};
    ON_3dPoint anchor;
    std::optional<Handle> handle;
    CRhinoGumballFrame baseline;
    CRhinoGumballPickResult pick;
    unsigned int viewport;
    std::uint32_t modifiers;
    ON_UUID id;
    bool copy;
    bool option_down;
    bool snappy;
    bool travelled{};
    bool planar_scale{};
};

struct Hover {
    GUMBALL_MODE mode{gb_mode_nothing};
    unsigned int viewport{};
    int edge{-1};

    auto operator==(const Hover&) const -> bool = default;
};

// --- [HANDLES]

constexpr auto within(GUMBALL_MODE mode, GUMBALL_MODE first, GUMBALL_MODE last) -> bool { return mode >= first && mode <= last; }

constexpr auto bit(int axis) -> unsigned int { return 1U << static_cast<unsigned int>(axis); }

constexpr auto pair_of(int axis) -> unsigned int { return bit(axis) | bit((axis + 1) % axes); }

constexpr auto all_axes = bit(axes) - 1U;

auto handle_of(const CRhinoGumballFrame& frame, const CRhinoGumballPickResult& pick) -> std::optional<Handle> {
    const auto mode = pick.m_gumball_mode;
    const int axis = (mode - gb_mode_translatex) % axes;
    const auto axial = [&](rhino_gumball_action action) { return Handle{.action = action, .directions = bit(axis), .axis = axis, .along = frame.Axis(axis)}; };
    const auto planar = [&](rhino_gumball_action action) { return Handle{.action = action, .directions = pair_of(axis), .axis = axis}; };
    const auto uvn = [&] {
        const bool edge = mode == gb_mode_uvn_extraordinary;
        const int slot = edge ? pick.m_uvn_extraordinary_index : mode - gb_mode_uvn_east;
        ON_Line line = ON_Line::UnsetLine;
        ON_3dVector direction = ON_3dVector::ZeroVector;
        const bool found = edge ? slot >= 0 && frame.TryGetUvnExtraordinaryDirection(slot, direction) : frame.TryGetUvnLine(mode, line);
        auto along = edge ? direction : line.Direction();
        return found && along.Unitize()
                   ? std::optional{Handle{
                         .action = rhino_gumball_action_translate, .along = along, .kind = edge ? rhino_gumball_direction_kind_edge : rhino_gumball_direction_kind_compass, .slot = slot
                     }}
                   : std::nullopt;
    };
    return within(mode, gb_mode_translatex, gb_mode_translatez)     ? std::optional{axial(rhino_gumball_action_translate)}
           : within(mode, gb_mode_translatexy, gb_mode_translatezx) ? std::optional{planar(rhino_gumball_action_translate)}
           : within(mode, gb_mode_scalex, gb_mode_scalez)           ? std::optional{axial(rhino_gumball_action_scale)}
           : within(mode, gb_mode_scalexy, gb_mode_scalezx)         ? std::optional{planar(rhino_gumball_action_scale)}
           : within(mode, gb_mode_rotatex, gb_mode_rotatez)         ? std::optional{axial(rhino_gumball_action_rotate)}
           : within(mode, gb_mode_extrudex, gb_mode_extrudez)       ? std::optional{axial(rhino_gumball_action_extrude)}
           : within(mode, gb_mode_cutx, gb_mode_cutz)               ? std::optional{axial(rhino_gumball_action_cut)}
           : mode == gb_mode_translatefree                          ? std::optional{Handle{.action = rhino_gumball_action_translate, .directions = all_axes}}
           : pick.IsUvnPick()                                       ? uvn()
                                                                    : std::nullopt;
}

auto on(std::uint32_t keys, NSEventModifierFlags flag) -> bool { return (keys & static_cast<std::uint32_t>(flag)) != 0U; }

auto modifiers(Press& press, std::uint32_t keys) -> void {
    press.modifiers = keys;
    std::ranges::for_each(press.handle, [&](Handle& held) {
        held.action = !press.planar_scale ? held.action : on(keys, NSEventModifierFlagShift) && !on(keys, NSEventModifierFlagCommand) ? rhino_gumball_action_scale : rhino_gumball_action_translate;
    });
}

auto tapped(Press& press, bool down) -> bool {
    const bool prior = std::exchange(press.option_down, down);
    const bool changed = down && !prior;
    press.copy = changed != press.copy;
    return changed;
}

auto mode_of(const Press& press) -> GUMBALL_MODE {
    return press.planar_scale && press.handle->action == rhino_gumball_action_scale ? static_cast<GUMBALL_MODE>(gb_mode_scalexy + press.handle->axis) : press.pick.m_gumball_mode;
}

auto capture(const CRhinoGumballFrame& base, const CRhinoGumballPickResult& pick, const CRhinoViewport& viewport, const widgets::interaction::Pointer& pointer, bool snappy) -> Press {
    CRhinoGumballFrame frame = base;
    frame.SetActiveUvnExtraordinaryDirection(pick.m_uvn_extraordinary_index);
    const bool option = on(pointer.modifiers, NSEventModifierFlagOption);
    const auto handle = handle_of(frame, pick);
    return {
        .screen = pointer.screen,
        .anchor = pick.PickPoint(snappy),
        .handle = handle,
        .baseline = std::move(frame),
        .pick = pick,
        .viewport = viewport.RuntimeSerialNumber(),
        .modifiers = pointer.modifiers,
        .id = viewport.ViewportId(),
        .copy = option,
        .option_down = option,
        .snappy = snappy
    };
}

auto intent(const Press& press, bool geometry_actions) -> rhino_gumball_action {
    const Handle& handle = *press.handle;
    const bool shift = on(press.modifiers, NSEventModifierFlagShift);
    const bool command = on(press.modifiers, NSEventModifierFlagCommand);
    const auto extend_axis = press.baseline.m_iExtendAxis;
    const bool extend = extend_axis >= 0 && extend_axis < axes;
    const bool modifier = geometry_actions && command;
    switch (handle.action) {
    case rhino_gumball_action_rotate:
        return !modifier ? handle.action : shift && extend && extend_axis != handle.axis ? rhino_gumball_action_extend : rhino_gumball_action_loft;
    case rhino_gumball_action_extrude:
        return shift && extend_axis == handle.axis ? rhino_gumball_action_extend : handle.action;
    case rhino_gumball_action_translate:
    case rhino_gumball_action_scale:
        return modifier && handle.directions != all_axes ? rhino_gumball_action_extrude : handle.action;
    case rhino_gumball_action_rest:
    case rhino_gumball_action_cut:
    case rhino_gumball_action_extend:
    case rhino_gumball_action_loft:
        return handle.action;
    }
    __builtin_verbose_trap("gumball", "invalid action");
}

auto edits_of(const Press& press, rhino_gumball_action action, std::uint32_t keys, std::span<const CRhinoObjRef> subjects) -> rhino_gumball_edit_flags {
    const bool shift = on(keys, NSEventModifierFlagShift);
    const bool command = on(keys, NSEventModifierFlagCommand);
    const bool extrusion = action == rhino_gumball_action_extrude && press.handle->action == rhino_gumball_action_extrude;
    const bool cut = action == rhino_gumball_action_cut;
    const bool split = cut && !subjects.empty() && std::ranges::all_of(subjects, [](const CRhinoObjRef& subject) {
        const ON_Curve* const curve = subject.Curve();
        return curve != nullptr && !curve->IsClosed();
    });
    const bool separate = press.copy && action >= rhino_gumball_action_extrude;
    return static_cast<rhino_gumball_edit_flags>((separate        ? rhino_gumball_edit_flags_separate
                                                     : press.copy ? rhino_gumball_edit_flags_copy
                                                                  : rhino_gumball_edit_flags_none)
                                                 | (extrusion && command ? rhino_gumball_edit_flags_open : rhino_gumball_edit_flags_none)
                                                 | ((extrusion || cut) && shift ? rhino_gumball_edit_flags_both_sides : rhino_gumball_edit_flags_none)
                                                 | (cut && command && !split ? rhino_gumball_edit_flags_boss : rhino_gumball_edit_flags_none)
                                                 | (split ? rhino_gumball_edit_flags_split : rhino_gumball_edit_flags_none));
}

// --- [SOLVING]

auto coordinates(auto along) -> ON_3dVector { return ON_3dVector{along(0), along(1), along(2)}; }

auto factors_of(const CRhinoGumballFrame& base, const ON_Xform& delta) -> ON_3dVector {
    return coordinates([&](int axis) { return (delta * base.Axis(axis)) * base.Axis(axis); });
}

auto scale_axes(const Press& press, int mode) -> unsigned int {
    const unsigned int picked = press.handle->directions;
    const unsigned int locked = mode == axes + 1 ? all_axes : mode >= 1 && mode <= axes ? pair_of(mode - 1) : 0U;
    return (picked & locked) != 0U ? picked | locked : picked;
}

auto scaled(const Press& press, int mode, double factor) -> Pose {
    const auto affected = scale_axes(press, mode);
    const auto factors = coordinates([&](int axis) { return (affected & bit(axis)) != 0U ? factor : 1.0; });
    Pose pose{.frame = press.baseline, .factors = factors};
    pose.frame.m_scale_grip_distance = coordinates([&](int axis) {
        const double authored = press.baseline.m_scale_grip_distance[axis];
        return press.baseline.ScaleGripDistance(axis) == 0.0 ? authored : authored * factors[axis];
    });
    pose.delta = ON_Xform::ScaleTransformation(press.baseline.m_plane, factors.x, factors.y, factors.z);
    return pose;
}

auto shifted(const Press& press, const ON_3dVector& distance) -> Pose {
    Pose pose{.frame = press.baseline, .line = ON_Line{press.anchor, press.anchor + distance}};
    pose.delta = distance.IsZero() || pose.frame.Translate(distance) ? ON_Xform::TranslationTransformation(distance) : ON_Xform::Nan;
    return pose;
}

auto rotated(const Press& press, double radians, ON_Line line = ON_Line::UnsetLine) -> Pose {
    const auto& origin = press.baseline.Center();
    const ON_Xform delta = ON_Xform::RotationTransformationFromAngleRadians(radians, press.handle->along, origin);
    Pose pose{.frame = press.baseline, .line = line.IsValid() ? line : ON_Line{origin, delta * press.anchor}, .delta = delta, .radians = radians, .unrounded = radians};
    pose.delta = delta.IsIdentity() || pose.frame.Transform(delta) ? delta : ON_Xform::Nan;
    return pose;
}

auto exact(const Press& press, int mode, double number) -> Pose {
    switch (press.handle->quantity()) {
    case Quantity::factor:
        return scaled(press, mode, number);
    case Quantity::radians:
        return rotated(press, number);
    case Quantity::distance:
        return shifted(press, number * press.handle->along);
    }
    __builtin_verbose_trap("gumball", "invalid quantity");
}

auto scale_extent(const Press& press, int axis) -> double {
    return std::popcount(press.handle->directions) > 1 ? press.anchor.DistanceTo(press.baseline.Center()) : std::abs(press.baseline.ScaleGripDistance(axis));
}

auto projected(const Press& press, const widgets::interaction::Pointer& pointer, const CRhinoGumballDragSettings& settings, const Steps& steps, std::optional<double> constraint, double previous_turn)
    -> std::expected<Pose, values::Rhino_error> {
    const Handle& handle = *press.handle;
    const auto pick = mode_of(press);
    CRhinoGumballFrame solver = press.baseline;
    const int scale_mode = settings.m_bSnappingEnabled ? settings.m_scale_mode : press.baseline.m_scale_mode;
    const bool scale = handle.quantity() == Quantity::factor;
    const auto required = scale ? scale_axes(press, scale_mode) : 0U;
    const ON_3dVector radial = press.anchor - press.baseline.Center();
    solver.m_scale_grip_distance = coordinates([&](int axis) {
        const bool missing = (required & bit(axis)) != 0U && solver.ScaleGripDistance(axis) == 0.0;
        return missing ? radial * solver.Axis(axis) : solver.m_scale_grip_distance[axis];
    });
    const bool geometry = steps.prefer_geometry && pointer.snap && pointer.snap->source == widgets::interaction::Snap_source::geometry;
    ON_3dPoint point;
    Pose raw{.frame = solver};
    const bool solved = solver.GetDragToPoint(pick, pointer.point, pointer.ray, point) && solver.DragTo(pick, settings, press.anchor, point, raw.frame, raw.line);
    return values::require(solved, values::Rhino_error::declined).and_then([&] {
        const auto scale_pose = [&] {
            const auto active = std::views::indices(axes);
            const auto first = std::ranges::find_if(active, [&](int axis) { return (handle.directions & bit(axis)) != 0U && solver.ScaleGripDistance(axis) != 0.0; });
            return values::require(first != active.end(), values::Rhino_error::declined).transform([&] {
                const int axis = *first;
                const double start = solver.ScaleGripDistance(axis);
                const double factor = raw.frame.m_scale_grip_distance[axis] / start;
                const double extent = std::popcount(handle.directions) > 1 ? scale_extent(press, axis) : std::abs(start);
                const double ratio = constraint                       ? std::copysign(*constraint / extent, factor)
                                     : geometry || steps.scale <= 0.0 ? factor
                                                                      : 1.0 + widgets::interaction::stepped(factor - 1.0, steps.scale);
                Pose pose = scaled(press, scale_mode, ratio);
                pose.line = ON_Line{press.anchor, pose.delta * press.anchor};
                return pose;
            });
        };
        const auto rotate_pose = [&] {
            const double angle = CRhinoGumballFrame::StatusValue(solver, raw.frame, scale_mode, pick);
            return values::valid(angle).transform([&](double radians) {
                const double continuous = previous_turn + std::remainder(radians - previous_turn, ON_2PI);
                const double value = widgets::interaction::stepped(continuous, constraint.value_or(geometry ? 0.0 : steps.turn));
                auto pose = rotated(press, value, !std::islessgreater(value, continuous) ? raw.line : ON_Line::UnsetLine);
                pose.unrounded = continuous;
                return pose;
            });
        };
        const auto translate_pose = [&] {
            const ON_3dVector distance = raw.frame.Center() - solver.Center();
            const auto along = [&](const ON_3dVector& axis) { return widgets::interaction::stepped(distance * axis, steps.move) * axis; };
            auto basis = std::views::indices(axes)
                         | std::views::filter([&](int axis) { return (handle.directions & bit(axis)) != 0U; })
                         | std::views::transform([&](int axis) { return along(solver.Axis(axis)); });
            const ON_3dVector snapped = constraint                      ? distance.UnitVector() * *constraint
                                        : geometry || steps.move <= 0.0 ? distance
                                        : !handle.along.IsZero()        ? along(handle.along)
                                                                        : std::ranges::fold_left(basis, ON_3dVector::ZeroVector, std::plus{});
            Pose pose = shifted(press, snapped);
            pose.line = raw.line.IsValid() ? ON_Line{raw.line.from, raw.line.to + (snapped - distance)} : raw.line;
            return std::expected<Pose, values::Rhino_error>{std::move(pose)};
        };
        switch (handle.quantity()) {
        case Quantity::factor:
            return scale_pose();
        case Quantity::radians:
            return rotate_pose();
        case Quantity::distance:
            return translate_pose();
        }
        __builtin_verbose_trap("gumball", "invalid quantity");
    });
}

auto readout(const Handle& handle, const ON_3dVector& displacement, const ON_3dVector& factors, double radians) -> std::optional<widgets::interaction::Pane> {
    const auto measured = [](double value, bool distance) static {
        return ON_IsValid(value) ? std::optional{widgets::interaction::Pane{.value = value, .distance = distance, .drawn = false}} : std::nullopt;
    };
    switch (handle.quantity()) {
    case Quantity::factor:
        return measured(factors[handle.axis], false);
    case Quantity::radians:
        return measured(ON_DegreesFromRadians(radians), false);
    case Quantity::distance:
        return measured(handle.along.IsZero() ? displacement.Length() : displacement * handle.along, true);
    }
    __builtin_verbose_trap("gumball", "invalid quantity");
}

auto parsed(const ON_wString& text, const Press& press, const CRhinoDoc& document, const CRhinoViewport& viewport) -> std::expected<double, values::Rhino_error> {
    double number = ON_UNSET_VALUE;
    const auto valid = [&](int count) -> std::expected<double, values::Rhino_error> {
        return values::require(count > 0 && count == text.Length(), values::Rhino_error::invalid).and_then([&] { return values::valid(number); });
    };
    const auto& handle = *press.handle;
    const auto quantity = handle.quantity();
    const auto angle = [&] {
        const int count = RhinoParseAngle(text, &number);
        return valid(count);
    };
    const auto length = [&] {
        const auto& units = viewport.IsPageViewMainViewport() ? document.Properties().PageUnitsAndTolerances() : document.Properties().ModelUnitsAndTolerances();
        ON_ParseSettings settings = ON_ParseSettings::DefaultSettings;
        settings.SetContextAngleUnitSystem(RhinoParseDefaultAngleUnitSystem());
        ON::LengthUnitSystem input_units = ON::LengthUnitSystem::None;
        const int count = ON_ParseLengthExpression(text, -1, settings, units.m_unit_system, &number, nullptr, &input_units);
        return valid(count).and_then([&](double distance) {
            const double extent = quantity == Quantity::factor ? scale_extent(press, handle.axis) : 0.0;
            const bool relative = settings.IsUnaryMinus(static_cast<ON__UINT32>(text[0])) || settings.IsUnaryPlus(static_cast<ON__UINT32>(text[0]));
            return quantity != Quantity::factor ? std::expected<double, values::Rhino_error>{distance}
                                                : values::require(input_units != ON::LengthUnitSystem::None && extent > 0.0, values::Rhino_error::invalid).and_then([&] {
                                                      return values::valid(relative ? 1.0 + distance / extent : distance / extent);
                                                  });
        });
    };
    const auto scale = [&] {
        const int count = RhinoParseNumber(text, &number);
        return count == text.Length() && count != 0 ? valid(count) : length();
    };
    switch (quantity) {
    case Quantity::radians:
        return angle();
    case Quantity::factor:
        return scale();
    case Quantity::distance:
        return length();
    }
    __builtin_verbose_trap("gumball", "invalid quantity");
}

auto result_of(
    const CRhinoGumballFrame& base, const Pose& pose, const ON_Xform& prior, std::optional<const Press&> press, std::span<const CRhinoObjRef> subjects, bool relocating, bool geometry_actions)
    -> rhino_gumball_drag {
    const auto selected = press.and_then([](const Press& held) { return std::optional<const Handle&>{held.handle}; });
    const auto action = selected && !relocating ? intent(*press, geometry_actions) : rhino_gumball_action_rest;
    const auto encoded = [](const ON_Xform& xform) { return std::bit_cast<rhino_xform>(xform); };
    const ON_Xform delta = relocating ? ON_Xform::IdentityTransformation : pose.delta;
    return {
        .frame = encode(pose.frame),
        .xform = encoded(delta * prior),
        .mode = selected ? press->pick.m_gumball_mode : gb_mode_nothing,
        .direction = selected ? selected->ordinal() : -1,
        .relocating = relocating ? 1U : 0U,
        .reserved = 0U,
        .baseline = encode(base),
        .prior = encoded(prior),
        .delta = encoded(delta),
        .viewport = press.transform([](const Press& captured) { return std::bit_cast<rhino_uuid>(captured.id); }).value_or(rhino_uuid{}),
        .displacement = std::bit_cast<rhino_vector>(pose.frame.Center() - base.Center()),
        .factors = std::bit_cast<rhino_vector>(pose.factors),
        .along = std::bit_cast<rhino_vector>(selected ? selected->along : ON_3dVector::ZeroVector),
        .radians = pose.radians,
        .action = action,
        .edits = action == rhino_gumball_action_rest ? rhino_gumball_edit_flags_none : edits_of(*press, action, press->modifiers, subjects),
        .direction_kind = selected ? selected->kind : rhino_gumball_direction_kind_none,
        .direction_slot = selected ? selected->slot : -1
    };
}

// --- [PICKING]

auto sees(const CRhinoGumball& gumball, const CRhinoViewport& viewport) -> bool {
    const auto space = gumball.ActiveSpace();
    return space == ON::active_space::no_space || space == CRhinoViewport::ActiveSpaceFromViewType(viewport.View().m_view_type);
}

auto picked(const CRhinoGumball& gumball, const CRhinoViewport& viewport, const widgets::interaction::Pointer& pointer) -> std::optional<CRhinoGumballPickResult> {
    return widgets::interaction::context_at(viewport, pointer.screen, pointer.ray).and_then([&](CRhinoPickContext context) {
        const ON_BoundingBox box = gumball.BoundingBox(viewport);
        ON_Viewport fit = viewport.VP();
        double near_depth = fit.FrustumNear();
        double far_depth = fit.FrustumFar();
        ON_Xform from_clip;
        ON_Xform to_clip;
        const bool fitted = fit.GetBoundingBoxDepth(box, &near_depth, &far_depth, true)
                            && fit.SetFrustumNearFar(near_depth, far_depth, fit.PerspectiveMinNearDist(), fit.PerspectiveMinNearOverFar(), fit.TargetDistance(true))
                            && viewport.VP().GetXform(ON::clip_cs, ON::world_cs, from_clip) && fit.GetXform(ON::world_cs, ON::clip_cs, to_clip);
        const auto aperture = context.m_pick_region.ObjectToClipTransformation();
        context.m_pick_region.SetObjectToClipTransformation(fitted ? aperture * from_clip * to_clip : aperture);
        viewport::set_clipping(context, viewport);
        CRhinoGumballPickResult hit;
        return gumball.Pick(context, hit) && hit.m_gumball_mode != gb_mode_nothing ? std::optional{hit} : std::nullopt;
    });
}

auto constraint_of(const CRhinoGumballPickResult& pick, bool snappy) -> widgets::interaction::Constraint {
    const int kind = pick.m_drag_constraint;
    return kind == 1 || kind == 2 ? widgets::interaction::Constraint{pick.m_line_constraint}
           : kind == 3            ? widgets::interaction::Constraint{pick.CircleConstraint(snappy)}
           : kind == 4            ? widgets::interaction::Constraint{pick.m_plane_constraint}
                                  : widgets::interaction::Constraint{};
}

// --- [DRAGGING]

class Feedback {
public:
    explicit Feedback(rhino_gumball_preview callback)
        : callback_{callback} {}

    auto update(const rhino_gumball_drag& result) -> std::expected<void, values::Rhino_error> {
        const auto outcome = deliver(callback_.update, result);
        status_ = failure_of(outcome).and_then([this] { return status_; });
        return outcome;
    }

    auto draw(CRhinoDisplayPipeline& pipeline) -> void { status_ = failure_of(deliver(callback_.draw, pipeline)); }

    auto status() const -> std::expected<void, values::Rhino_error> { return status_; }

private:
    static auto failure_of(const std::expected<void, values::Rhino_error>& outcome) -> std::expected<void, values::Rhino_error> {
        return outcome.or_else([](values::Rhino_error error) static { return error == values::Rhino_error::declined ? std::expected<void, values::Rhino_error>{} : std::unexpected{error}; });
    }

    auto deliver(auto callback, auto& value) -> std::expected<void, values::Rhino_error> {
        return status_.and_then([&] { return callback == nullptr ? std::expected<void, values::Rhino_error>{} : values::outcome_of(callback(callback_.context, &value)); });
    }

    rhino_gumball_preview callback_;
    std::expected<void, values::Rhino_error> status_{};
};

class Dragger final : public CRhinoDisplayConduit, public widgets::interaction::Subject {
public:
    Dragger(const CRhinoGumball& base, std::span<const CRhinoObjRef> subjects, const Drag_options& options, Feedback& feedback)
        : CRhinoDisplayConduit{CSupportChannels::SC_CALCBOUNDINGBOX | CSupportChannels::SC_DRAWOVERLAY},
          start_{base},
          gumball_{base},
          subjects_{subjects},
          options_{options},
          steps_{*options.steps},
          feedback_{feedback},
          prior_{options.pre_transform.value_or(ON_Xform::IdentityTransformation)},
          scope_{options.viewport == nullptr ? 0U : options.viewport->RuntimeSerialNumber()} {}

    auto ExecConduit(CRhinoDisplayPipeline& pipeline, UINT channel, bool&) -> bool override {
        return values::contain(true, [&] {
            auto available = values::borrowed(pipeline.GetRhinoVP()) | std::views::filter([this](const CRhinoViewport& port) { return eligible(port); });
            std::ranges::for_each(available, [&](const CRhinoViewport& port) {
                const auto serial = port.RuntimeSerialNumber();
                const bool active = press_ && press_->viewport == serial;
                const auto settled = active ? std::optional<const Accepted&>{accepted_} : std::nullopt;
                CRhinoGumball shown = gumball_;
                shown.m_frame.SetActiveUvnExtraordinaryDirection(active ? press_->pick.m_uvn_extraordinary_index : hover_.viewport == serial ? hover_.edge : -1);
                const auto bounds = [&] {
                    m_pChannelAttrs->m_BoundingBox.Union(shown.BoundingBox(port));
                    std::ranges::for_each(settled, [&](const Accepted& held) {
                        shown.m_frame = held.pose.frame;
                        m_pChannelAttrs->m_BoundingBox.Union(shown.BoundingBox(port));
                    });
                };
                const auto overlay = [&] {
                    const auto highlight = active ? press_->pick.m_gumball_mode : hover_.viewport == serial ? hover_.mode : gb_mode_nothing;
                    const auto motion = [&] {
                        shown.m_frame = settled->pose.frame;
                        shown.DrawDynamicGumball(pipeline, settled->mode, settled->pose.line, press_->baseline);
                    };
                    settled ? motion() : shown.DrawStaticGumball(pipeline, highlight);
                };
                channel == CSupportChannels::SC_CALCBOUNDINGBOX ? bounds() : overlay();
            });
            return true;
        });
    }

    auto on_draw(CRhinoDisplayPipeline& pipeline, const ON_3dPoint&, widgets::drawing::Clock::time_point) -> void override {
        auto pressed =
            values::borrowed(pipeline.GetRhinoVP()) | std::views::filter([this](const CRhinoViewport& port) { return press_ && press_->handle && port.RuntimeSerialNumber() == press_->viewport; });
        std::ranges::for_each(pressed, [&](const CRhinoViewport&) { feedback_.draw(pipeline); });
    }

    auto prompt() const -> ON_wString override { return options_.prompt; }

    auto get(std::uint32_t document) -> std::expected<widgets::interaction::Drag_result, values::Rhino_error> { return widgets::interaction::Defined_drag::run(*this, document, resume_); }

    auto pane() const -> std::optional<widgets::interaction::Pane> override {
        return accepted_.and_then([](const Accepted& held) { return readout(held.handle, std::bit_cast<ON_3dVector>(held.result.displacement), held.pose.factors, held.pose.radians); });
    }

    auto on_press(widgets::interaction::Defined_drag& getter, CRhinoViewport& viewport, const widgets::interaction::Pointer& pointer) -> void override {
        const auto start = [&] {
            const auto hit = eligible(viewport) ? picked(gumball_, viewport, pointer) : std::nullopt;
            const bool snappy = steps_.style == rhino_gumball_drag_style_host ? CRhinoGumballAppearance::default_bSnappy : steps_.style == rhino_gumball_drag_style_snappy;
            auto pressed = hit.transform([&](const CRhinoGumballPickResult& pick) {
                auto held = capture(gumball_.m_frame, pick, viewport, pointer, snappy);
                const auto& appearance = gumball_.m_appearance;
                const auto scaling = (appearance.m_bEnableXScale ? bit(0) : 0U) | (appearance.m_bEnableYScale ? bit(1) : 0U) | (appearance.m_bEnableZScale ? bit(2) : 0U);
                held.planar_scale = held.handle && within(pick.m_gumball_mode, gb_mode_translatexy, gb_mode_translatezx) && (scaling & held.handle->directions) == held.handle->directions;
                modifiers(held, pointer.modifiers);
                return held;
            });
            const bool menu = pressed && pressed->pick.m_gumball_mode == gb_mode_menu;
            const bool ready = pressed && pressed->handle && getter.configure(settings_for(*pressed));
            accepted_.reset();
            press_ = menu || ready ? std::move(pressed) : std::nullopt;
            const auto announce = [&] {
                const Press& held = *press_;
                auto rest = result_of(held.baseline, Pose{.frame = held.baseline}, prior_, held, subjects_, drag_settings().m_bRelocateGumball, false);
                rest.action = rhino_gumball_action_rest;
                rest.edits = rhino_gumball_edit_flags_none;
                return feedback_.update(rest).transform_error([&](values::Rhino_error error) {
                    press_.reset();
                    getter.ClearConstraints();
                    return error;
                });
            };
            return ready && announce();
        };
        const auto started = resume_ ? std::nullopt : std::optional{start()};
        std::ranges::for_each(started, [&getter](bool numeric) { getter.AcceptNumber(numeric); });
    }

    auto on_move(CRhinoViewport& viewport, const widgets::interaction::Pointer& pointer) -> std::expected<std::optional<widgets::interaction::Movement>, values::Rhino_error> override {
        const auto solve = [&](Press& held) {
            modifiers(held, pointer.modifiers);
            const auto settings = drag_settings();
            const auto numeric = pointer.typed.transform([this](double number) { return settled(typed(number)); });
            const auto constraint = numeric.transform([](double number) { return std::abs(number); }).or_else([&] { return held.constraint; });
            const auto previous = accepted_ && accepted_->handle.quantity() == Quantity::radians ? accepted_->pose.unrounded : 0.0;
            auto pose = !held.travelled && numeric ? std::expected<Pose, values::Rhino_error>{exact(held, equivalent_scale_mode(settings), *numeric)}
                                                   : projected(held, pointer, settings, steps_, constraint, previous);
            return std::move(pose).and_then([&](Pose&& taken) {
                return accept(std::move(taken), settings.m_bRelocateGumball).transform([](const rhino_gumball_drag& result) {
                    return std::optional{widgets::interaction::Movement{.xform = std::bit_cast<ON_Xform>(result.xform)}};
                });
            });
        };
        const auto move = [&](Press& held) {
            return values::require(held.viewport == viewport.RuntimeSerialNumber(), values::Rhino_error::declined).and_then([&] {
                held.travelled = held.travelled || (!pointer.typed && widgets::interaction::past_grip_threshold(held.screen, viewport, pointer));
                const bool started = held.handle && (held.travelled || (pointer.typed && held.handle->accepts_number()));
                return started ? solve(held) : std::expected<std::optional<widgets::interaction::Movement>, values::Rhino_error>{};
            });
        };
        const auto idle = [&] {
            hover(viewport, pointer);
            return std::expected<std::optional<widgets::interaction::Movement>, values::Rhino_error>{};
        };
        return press_ ? move(*press_) : idle();
    }

    auto option(bool down) -> void {
        const bool changed = !publishing_ && press_ && tapped(*press_, down);
        const auto revise = [this](const Accepted& held) {
            auto result = held.result;
            result.edits = result.action == rhino_gumball_action_rest ? rhino_gumball_edit_flags_none : edits_of(*press_, result.action, held.modifiers, subjects_);
            return result;
        };
        const auto revised = changed ? accepted_.transform(revise) : std::nullopt;
        const auto published = revised.and_then([this](const rhino_gumball_drag& result) { return feedback_.update(result) ? std::optional{result} : std::nullopt; });
        std::ranges::for_each(published, [this](const rhino_gumball_drag& result) { accepted_->result = result; });
        const auto stale = revised ? viewport::viewport_of(press_->viewport).and_then([](const CRhinoViewport& shown) { return values::borrowed(shown.ParentView()); }) : std::nullopt;
        std::ranges::for_each(stale, [](CRhinoView& view) { view.Redraw(); });
    }

    auto finish(const widgets::interaction::Drag_result& answer, const CRhinoDoc& document, std::optional<ON_wString>& command)
        -> std::expected<std::optional<rhino_gumball_drag>, values::Rhino_error> {
        const auto rest = [&] {
            const auto shown = viewport::viewport_of(scope_);
            const auto id = !ON_UuidIsNil(menu_viewport_) ? menu_viewport_ : shown.transform(&CRhinoViewport::ViewportId).value_or(ON_nil_uuid);
            auto result = result_of(start_.m_frame, Pose{.frame = gumball_.m_frame}, prior_, std::nullopt, {}, false, false);
            result.viewport = std::bit_cast<rhino_uuid>(id);
            return result;
        };
        const auto rearm = [this] {
            reset();
            return std::optional<rhino_gumball_drag>{};
        };
        const auto constrain = [this](double number) {
            const auto distance = std::abs(number);
            press_->constraint = distance > 0.0 ? std::optional{distance} : std::nullopt;
            resume_ = settings_for(*press_);
            return std::expected<std::optional<rhino_gumball_drag>, values::Rhino_error>{};
        };
        const auto apply = [this](double number) {
            const auto settings = drag_settings();
            return accept(exact(*press_, equivalent_scale_mode(settings), number), settings.m_bRelocateGumball).transform([](const rhino_gumball_drag& result) static {
                return std::optional{result};
            });
        };
        const auto release = [&](const CRhinoViewport& shown) {
            const auto number = answer.number.transform([this](double value) { return settled(typed(value)); });
            const auto dragged = [&] {
                return number                          ? constrain(*number)
                       : answer.transform && accepted_ ? std::expected<std::optional<rhino_gumball_drag>, values::Rhino_error>{accepted_->result}
                                                       : std::unexpected{values::Rhino_error::declined};
            };
            const auto entered = [&] {
                const auto requested = number ? std::expected<std::optional<double>, values::Rhino_error>{number} : enter(document, shown);
                return requested.and_then([&](std::optional<double> value) { return value ? apply(*value) : std::expected<std::optional<rhino_gumball_drag>, values::Rhino_error>{rearm()}; });
            };
            return press_->travelled ? dragged() : press_->handle->accepts_number() ? entered() : std::expected<std::optional<rhino_gumball_drag>, values::Rhino_error>{rearm()};
        };
        const auto resume = [&] {
            const auto captured = press_.and_then([&](const Press& held) {
                return viewport::viewport_of(held.viewport).and_then([&](CRhinoViewport& viewport) {
                    const bool same = viewport.ViewportId() == held.id && viewport.DocumentRuntimeSerialNumber() == document.RuntimeSerialNumber()
                                      && (answer.result != CRhinoGet::point || answer.viewport == held.viewport);
                    return values::borrowed(same ? &viewport : nullptr);
                });
            });
            return !captured                                     ? values::require(!press_, values::Rhino_error::declined).transform([] static { return std::optional<rhino_gumball_drag>{}; })
                   : press_->pick.m_gumball_mode == gb_mode_menu ? choose(*captured, command).transform(rearm)
                                                                 : release(*captured);
        };
        return answer.result == CRhinoGet::nothing                                                     ? std::expected<std::optional<rhino_gumball_drag>, values::Rhino_error>{rest()}
               : std::ranges::contains(std::array{CRhinoGet::point, CRhinoGet::number}, answer.result) ? resume()
                                                                                                       : std::unexpected{widgets::interaction::refusal_of(answer.command)};
    }

private:
    auto eligible(const CRhinoViewport& viewport) const -> bool { return (scope_ == 0U || viewport.RuntimeSerialNumber() == scope_) && sees(gumball_, viewport); }

    auto settings_for(const Press& held) const -> widgets::interaction::Settings {
        const auto& center = held.baseline.Center();
        const bool snaps = steps_.object_snap == rhino_gumball_object_snap_host ? held.snappy || held.pick.m_gumball_mode == gb_mode_translatefree : steps_.object_snap == rhino_gumball_object_snap_on;
        const auto flags = static_cast<rhino_drag_flags>((snaps ? rhino_drag_flags_object_snap : rhino_drag_flags_none) | rhino_drag_flags_ortho);
        return {
            .constraint = constraint_of(held.pick, held.snappy),
            .base = center,
            .construction_points = {center},
            .previews = {subjects_.begin(), subjects_.end()},
            .flags = flags,
            .viewport = held.viewport,
            .anchor = held.anchor
        };
    }

    auto drag_settings() const -> CRhinoGumballDragSettings {
        CRhinoGumballDragSettings settings;
        settings.m_bSnappingEnabled = on(press_->modifiers, NSEventModifierFlagShift);
        settings.m_scale_mode = press_->planar_scale && press_->handle->action == rhino_gumball_action_scale ? press_->handle->axis + 1 : settings.m_scale_mode;
        settings.m_bRelocateGumball = relocating_ || (press_->pick.m_gumball_mode == gb_mode_translatefree && gumball_.m_appearance.m_nEnableFreeTranslate == 2);
        return settings;
    }

    auto equivalent_scale_mode(const CRhinoGumballDragSettings& settings) const -> int { return settings.m_bSnappingEnabled ? settings.m_scale_mode : press_->baseline.m_scale_mode; }

    auto typed(double number) const -> double { return press_->handle->quantity() == Quantity::radians ? ON_RadiansFromDegrees(number) : number; }

    auto settled(double number) const -> double {
        const auto action = press_->handle->action;
        NSEvent* const event = NSApp.currentEvent;
        const bool reverse = (action == rhino_gumball_action_translate || action == rhino_gumball_action_rotate) && event.type == NSEventTypeKeyDown
                             && on(static_cast<std::uint32_t>(event.modifierFlags), NSEventModifierFlagShift);
        return reverse ? -number : number;
    }

    auto accept(Pose pose, bool relocating) -> std::expected<rhino_gumball_drag, values::Rhino_error> {
        const ON_Xform total = pose.delta * prior_;
        return values::require(pose.frame.IsValid() && pose.delta.IsValid() && total.IsValid() && total.IsAffine(), values::Rhino_error::declined).and_then([&] {
            auto result = result_of(press_->baseline, pose, prior_, *press_, subjects_, relocating, options_.geometry_actions);
            publishing_ = true;
            const auto published = boost::scope::scope_exit{[this] noexcept { publishing_ = false; }};
            return feedback_.update(result).transform([&] {
                accepted_ = Accepted{.pose = std::move(pose), .result = result, .handle = *press_->handle, .mode = mode_of(*press_), .modifiers = press_->modifiers};
                return result;
            });
        });
    }

    auto enter(const CRhinoDoc& document, const CRhinoViewport& viewport) const -> std::expected<std::optional<double>, values::Rhino_error> {
        CRhinoGetString getter;
        getter.SetDocument(document.RuntimeSerialNumber());
        getter.SetCommandPrompt(options_.prompt.IsEmpty() ? getter.CommandPrompt() : options_.prompt);
        getter.AcceptNothing();
        const auto ended = getter.GetLiteralString();
        const auto read = [&] {
            ON_wString text = getter.String();
            text.TrimLeftAndRight();
            return parsed(text, *press_, document, viewport).transform([this](double number) { return std::optional{settled(number)}; });
        };
        return ended == CRhinoGet::string    ? read()
               : ended == CRhinoGet::nothing ? std::expected<std::optional<double>, values::Rhino_error>{}
                                             : std::expected<std::optional<double>, values::Rhino_error>{std::unexpect, widgets::interaction::refusal_of(getter.CommandResult())};
    }

    auto choose(const CRhinoViewport& viewport, std::optional<ON_wString>& command) -> std::expected<void, values::Rhino_error> {
        const auto serial = viewport.RuntimeSerialNumber();
        const ON_UUID id = viewport.ViewportId();
        ON_2iPoint point{};
        const auto* const view = viewport.ParentView();
        const auto flags = std::to_underlying(steps_.menu);
        const auto item = flags != 0U && view != nullptr && gumball_.GetPopUpMenuPoint(viewport, point) ? CRhinoGumballPopUpMenu::ShowPopUpMenu(view->GetSafeHwnd(), point, flags) : gb_menu_nothing;
        const auto apply = [&](const CRhinoViewport& sampled) {
            const auto alignment = [&](std::optional<ON_Plane> plane) {
                return realigned(gumball_.m_frame, subjects_, sampled, plane, options_.scale_axes).transform([&](CRhinoGumballFrame frame) { gumball_.m_frame = std::move(frame); });
            };
            const auto object = [&] { return alignment(subjects_.empty() ? std::optional{start_.m_frame.m_plane} : std::nullopt); };
            const auto camera = [&] {
                ON_Plane plane;
                return values::require(sampled.VP().GetCameraFrame(plane), values::Rhino_error::declined).and_then([&] { return alignment(plane); });
            };
            const auto reset_frame = [&] {
                gumball_ = start_;
                return std::expected<void, values::Rhino_error>{};
            };
            const auto set_snapping = [&] {
                steps_.style = item == gb_menu_snappyon ? rhino_gumball_drag_style_snappy : rhino_gumball_drag_style_smooth;
                return std::expected<void, values::Rhino_error>{};
            };
            const auto host = [&] { return values::require(CRhinoGumballPopUpMenu::RespondToPopUpMenuItem(item), values::Rhino_error::declined); };
            return item == gb_menu_align_to_object                                                               ? object()
                   : item == gb_menu_align_to_cplane                                                             ? alignment(sampled.ConstructionPlane().m_plane)
                   : item == gb_menu_align_to_world                                                              ? alignment(ON_Plane::World_xy)
                   : item == gb_menu_align_to_view                                                               ? camera()
                   : item == gb_menu_reset                                                                       ? reset_frame()
                   : item == gb_menu_snappyon || item == gb_menu_snappyoff                                       ? set_snapping()
                   : item == gb_menu_drag_ratio || item == gb_menu_drag_ratio_popup || item == gb_menu_autoreset ? host()
                                                                                                                 : std::expected<void, values::Rhino_error>{};
        };
        const auto scripted = [] static {
            ON_wString label;
            return CRhinoGumballPopUpMenu::GetCommandLineString(label) ? std::optional{std::move(label)} : std::nullopt;
        };
        const auto admitted = [&] {
            const auto live = viewport::viewport_of(serial).and_then([&](CRhinoViewport& shown) { return values::borrowed(shown.ViewportId() == id ? &shown : nullptr); });
            return values::present(live, values::Rhino_error::declined).and_then(apply).transform([&] {
                relocating_ = item == gb_menu_relocate;
                menu_viewport_ = id;
                std::ranges::for_each(scripted(), [&command](ON_wString& text) { command.emplace(std::move(text)); });
            });
        };
        const auto choice = static_cast<std::uint32_t>(item);
        return std::has_single_bit(choice) && (flags & choice) != 0U ? admitted() : std::expected<void, values::Rhino_error>{};
    }

    auto reset() -> void {
        press_.reset();
        accepted_.reset();
        resume_.reset();
        hover_ = {};
    }

    auto hover(const CRhinoViewport& viewport, const widgets::interaction::Pointer& pointer) -> void {
        const auto hit = eligible(viewport) ? picked(gumball_, viewport, pointer) : std::nullopt;
        const Hover next = hit ? Hover{.mode = hit->m_gumball_mode, .viewport = viewport.RuntimeSerialNumber(), .edge = hit->m_uvn_extraordinary_index} : Hover{};
        const Hover prior = std::exchange(hover_, next);
        const auto stale = [&](unsigned int serial) {
            return prior != next ? viewport::viewport_of(serial).and_then([](const CRhinoViewport& shown) { return values::borrowed(shown.ParentView()); }) : std::nullopt;
        };
        const auto before = stale(prior.viewport);
        const auto after = stale(next.viewport).and_then([&](CRhinoView& view) { return values::borrowed(!before || &*before != &view ? &view : nullptr); });
        std::ranges::for_each(std::views::concat(before, after), [](CRhinoView& view) { view.Redraw(); });
    }

    const CRhinoGumball& start_;
    CRhinoGumball gumball_;
    std::span<const CRhinoObjRef> subjects_;
    const Drag_options& options_;
    Steps steps_;
    Feedback& feedback_;
    ON_Xform prior_;
    unsigned int scope_;
    ON_UUID menu_viewport_{};
    Hover hover_{};
    std::optional<Press> press_{};
    std::optional<Accepted> accepted_{};
    std::optional<widgets::interaction::Settings> resume_{};
    bool relocating_{};
    bool publishing_{};
};

class Whole_dragger final : public CRhinoGumballDragger {
public:
    Whole_dragger(CRhinoGumballDisplayConduit& conduit, std::span<const CRhinoObjRef> subjects, const Drag_options& options, Feedback& feedback)
        : CRhinoGumballDragger{conduit}, subjects_{subjects}, options_{options}, feedback_{feedback}, scope_{options.viewport == nullptr ? 0U : options.viewport->RuntimeSerialNumber()} {}

    auto OnMouseDown(CRhinoViewport& viewport, UINT keys, const ON_3dPoint& point, const ON_2iPoint* screen) -> void override {
        values::contain([&] {
            const auto start = [&] {
                CRhinoGumballDragger::OnMouseDown(viewport, keys, point, screen);
                return widgets::interaction::pointer_at(viewport, point, *this, widgets::drawing::Clock::now(), values::borrowed(screen)).transform([&](const widgets::interaction::Pointer& pointer) {
                    const bool snappy = CRhinoGumballAppearance::default_bSnappy;
                    auto held = capture(m_dc.BaseGumball().m_frame, m_dc.m_pick_result, viewport, pointer, snappy);
                    last_ = held.viewport;
                    press_ = held.handle ? std::optional{std::move(held)} : std::nullopt;
                    accepted_.reset();
                });
            };
            return !sampling_ && eligible(viewport) ? start() : std::expected<void, values::Rhino_error>{};
        });
    }

    auto OnMouseMove(CRhinoViewport& viewport, UINT, const ON_3dPoint& point, const ON_2iPoint* screen) -> void override {
        values::contain([&] {
            last_ = sampling_ ? last_ : viewport.RuntimeSerialNumber();
            return !sampling_ && press_ && eligible(viewport) ? update(viewport, point, values::borrowed(screen), widgets::drawing::Clock::now())
                                                              : std::expected<rhino_gumball_drag, values::Rhino_error>{std::unexpected{values::Rhino_error::declined}};
        });
    }

    auto DynamicDraw(CRhinoDisplayPipeline& pipeline, const ON_3dPoint& point) -> void override {
        values::contain([&] {
            auto available = values::borrowed(pipeline.GetRhinoVP()) | std::views::filter([this](const CRhinoViewport& port) { return eligible(port); });
            std::ranges::for_each(available, [&](const CRhinoViewport&) {
                CRhinoGumballDragger::DynamicDraw(pipeline, point);
                std::ranges::for_each(press_, [&](const Press&) {
                    const auto& transform = m_dc.m_drag_settings.m_bRelocateGumball ? m_dc.PreTransform() : m_dc.TotalTransform();
                    const auto previews = transform.IsIdentity() ? std::span<const CRhinoObjRef>{} : subjects_;
                    const auto object_of = [](const CRhinoObjRef& held) {
                        return values::borrowed(held.GeometryComponentIndex() == ON_COMPONENT_INDEX::UnsetComponentIndex ? held.Object() : nullptr);
                    };
                    std::ranges::for_each(previews | std::views::transform(object_of) | std::views::join, [&](const CRhinoObject& object) { pipeline.DrawObject(&object, &transform); });
                    feedback_.draw(pipeline);
                });
            });
        });
    }

    auto option(bool down) -> void {
        const bool changed = !sampling_ && press_ && tapped(*press_, down);
        const boost::scope::scope_exit sampled{[this, prior = std::exchange(sampling_, true)] noexcept { sampling_ = prior; }};
        const auto revised = changed && accepted_ ? std::optional{reading()} : std::nullopt;
        std::ranges::for_each(revised, [this](const rhino_gumball_drag& result) {
            const auto commit = [&] { accepted_->result = result; };
            const auto revert = [this] { press_->copy = !press_->copy; };
            feedback_.update(result) ? commit() : revert();
        });
    }

    auto ended(std::invocable auto time) -> std::expected<rhino_gumball_drag, values::Rhino_error> {
        const auto result = DragGumball();
        const auto shown = viewport::viewport_of(last_);
        return values::require(result == CRhinoGet::point, widgets::interaction::refusal_of(CommandResult())).and_then([&] {
            const ON_2iPoint screen = Point2d();
            ON_2iPoint port = screen;
            return values::require(
                press_ && press_->viewport == last_ && shown && shown->ParentView() == View() && (port == ON_2iPoint::Unset || shown->ClientToScreenPort(port)), values::Rhino_error::declined)
                .and_then([&] { return update(*shown, Point(), values::borrowed(screen != ON_2iPoint::Unset ? &screen : nullptr), std::invoke(time)); });
        });
    }

private:
    auto eligible(const CRhinoViewport& viewport) const -> bool {
        const auto serial = viewport.RuntimeSerialNumber();
        return (scope_ == 0U || scope_ == serial) && (!press_ || press_->viewport == serial) && sees(m_dc.BaseGumball(), viewport);
    }

    auto update(const CRhinoViewport& viewport, const ON_3dPoint& point, std::optional<const ON_2iPoint&> screen, widgets::drawing::Clock::time_point at)
        -> std::expected<rhino_gumball_drag, values::Rhino_error> {
        sampling_ = true;
        const boost::scope::scope_exit resumed{[this] noexcept { sampling_ = false; }};
        return widgets::interaction::pointer_at(viewport, point, *this, at, screen).and_then([&](const widgets::interaction::Pointer& pointer) {
            const auto resample = [&] {
                const auto prior = m_dc.m_drag_settings;
                m_dc.CheckShiftAndControlKeys();
                return values::require(m_dc.UpdateGumball(pointer.point, pointer.ray), values::Rhino_error::declined)
                    .and_then([&] {
                        const auto previous_modifiers = std::exchange(press_->modifiers, pointer.modifiers);
                        const bool previous_option = press_->option_down;
                        const bool toggled = tapped(*press_, on(pointer.modifiers, NSEventModifierFlagOption));
                        const auto result = reading();
                        return feedback_.update(result)
                            .transform_error([&](values::Rhino_error error) {
                                press_->modifiers = previous_modifiers;
                                press_->option_down = previous_option;
                                press_->copy = press_->copy != toggled;
                                return error;
                            })
                            .transform([&] {
                                accepted_ = Native_sample{.frame = m_dc.Gumball().m_frame, .result = result, .pointer = pointer};
                                RhinoApp().SetStatusBarPointPane(pointer.point, &viewport.ConstructionPlane().m_plane);
                                std::ranges::for_each(readout(*press_->handle, std::bit_cast<ON_3dVector>(result.displacement), std::bit_cast<ON_3dVector>(result.factors), result.radians),
                                    &widgets::interaction::Pane::show);
                                return result;
                            });
                    })
                    .or_else([&](values::Rhino_error error) -> std::expected<rhino_gumball_drag, values::Rhino_error> {
                        m_dc.m_drag_settings = prior;
                        const bool restored = m_dc.UpdateGumball(accepted_ ? accepted_->frame : press_->baseline);
                        return std::unexpected{restored ? error : values::Rhino_error::failed};
                    });
            };
            return accepted_ && accepted_->pointer.same_input(pointer) ? std::expected<rhino_gumball_drag, values::Rhino_error>{accepted_->result} : resample();
        });
    }

    auto reading() const -> rhino_gumball_drag {
        const auto& frame = m_dc.Gumball().m_frame;
        const auto& settings = m_dc.m_drag_settings;
        const bool turn = press_->handle->action == rhino_gumball_action_rotate;
        const double radians = turn ? CRhinoGumballFrame::StatusValue(press_->baseline, frame, settings.m_scale_mode, press_->pick.m_gumball_mode) : 0.0;
        const Pose pose{
            .frame = frame,
            .delta = m_dc.GumballTransform(),
            .radians = radians,
            .factors = press_->handle->action == rhino_gumball_action_scale ? factors_of(press_->baseline, m_dc.GumballTransform()) : ON_3dVector{1.0, 1.0, 1.0}
        };
        return result_of(press_->baseline, pose, m_dc.PreTransform(), *press_, subjects_, settings.m_bRelocateGumball, options_.geometry_actions);
    }

    struct Native_sample {
        CRhinoGumballFrame frame;
        rhino_gumball_drag result;
        widgets::interaction::Pointer pointer;
    };

    std::span<const CRhinoObjRef> subjects_;
    const Drag_options& options_;
    Feedback& feedback_;
    unsigned int scope_;
    unsigned int last_{};
    std::optional<Press> press_{};
    std::optional<Native_sample> accepted_{};
    bool sampling_{};
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto pane_of(const CRhinoGumballFrame& base, const CRhinoGumballFrame& frame, int scale_mode, const CRhinoGumballPickResult& pick) -> std::optional<widgets::interaction::Pane> {
    return handle_of(base, pick).and_then([&](const Handle& handle) {
        ON_Xform delta = ON_Xform::IdentityTransformation;
        const bool scaled = handle.action == rhino_gumball_action_scale;
        const bool solved = !scaled || CRhinoGumballFrame::GetXform(base, frame, scale_mode, delta);
        const double radians = handle.action == rhino_gumball_action_rotate ? CRhinoGumballFrame::StatusValue(base, frame, scale_mode, pick.m_gumball_mode) : 0.0;
        return solved ? readout(handle, frame.Center() - base.Center(), factors_of(base, delta), radians) : std::nullopt;
    });
}

auto Drag_options::run(CRhinoDoc& document, const CRhinoGumball& base, std::span<const CRhinoObjRef> objects, rhino_rows command_text) const -> std::expected<rhino_gumball_drag, values::Rhino_error> {
    Feedback feedback{preview};
    std::optional<ON_wString> command;
    const auto serial = document.RuntimeSerialNumber();
    const auto shown = [&](CRhinoDisplayConduit& conduit, std::invocable auto drag) {
        std::ranges::for_each(values::borrowed(viewport), [&](const CRhinoViewport& port) {
            conduit.EnableConstantBinding(false);
            conduit.Bind(port);
        });
        const boost::scope::scope_exit disabled{[&] noexcept {
            values::contain([&] { conduit.Disable(); });
            values::contain([&] { document.Redraw(); });
        }};
        conduit.Enable(serial);
        return std::invoke(drag);
    };
    const auto options_for = [](auto& dragger) {
        return widgets::interaction::monitor_of(NSEventMaskFlagsChanged, [&dragger](NSEvent* event, widgets::drawing::Clock::time_point) {
            dragger.option(on(static_cast<std::uint32_t>(event.modifierFlags), NSEventModifierFlagOption));
            return false;
        });
    };
    const auto stepped = [&] {
        Dragger dragger{base, objects, *this, feedback};
        const auto monitor = options_for(dragger);
        return shown(dragger, [&] {
            return widgets::interaction::settle([&] {
                const auto step = dragger.get(serial).and_then([&](const widgets::interaction::Drag_result& ended) { return dragger.finish(ended, document, command); });
                return step ? step->transform([](const rhino_gumball_drag& ended) static { return std::expected<rhino_gumball_drag, values::Rhino_error>{ended}; })
                            : std::optional{std::expected<rhino_gumball_drag, values::Rhino_error>{std::unexpect, step.error()}};
            });
        });
    };
    const auto whole = [&] {
        CRhinoGumballDisplayConduit conduit{base.ActiveSpace()};
        return values::require(conduit.SetBaseGumball(base) && (!pre_transform || conduit.SetPreTransform(*pre_transform)), values::Rhino_error::declined).and_then([&] {
            conduit.EnableGumballDraw(true);
            return shown(conduit, [&] {
                Whole_dragger getter{conduit, objects, *this, feedback};
                getter.SetDocument(serial);
                getter.SetCommandPrompt(prompt);
                const auto monitor = options_for(getter);
                return getter.ended(widgets::drawing::Clock::now);
            });
        });
    };
    const auto outcome = steps ? stepped() : whole();
    return feedback.status().and_then([&outcome] { return outcome; }).and_then([&](const rhino_gumball_drag& ended) {
        values::Text_rows units;
        return values::decode_optional(command, [&units](const ON_wString& label) { return units.try_view(label); }).transform([&](const auto& row) {
            values::deliver(command_text, row);
            return ended;
        });
    });
}

}
