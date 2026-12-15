#include "rhino/interactive/gumball/drags.h"

#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_bitwise.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>
#include <variant>
#include <vector>

#include "rhino/interactive/gestures/constraints.hpp"
#include "rhino/interactive/gestures/pointers.hpp"
#include "rhino/interactive/gestures/solvers.hpp"
#include "rhino/interactive/gestures/transforms.hpp"
#include "rhino/interactive/gumball/frames.h"
#include "rhino/interactive/lists/motions.h"
#include "rhino/interactive/scene/cache.hpp"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"

namespace rhino::interactive::gumball {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr int axes = gb_mode_translatexy - gb_mode_translatex;

constexpr std::size_t compass = gb_mode_uvn_extraordinary - gb_mode_uvn_east;

constexpr std::tuple scales{
    &CRhinoGumballFrame::SetScaleFromLight,
    &CRhinoGumballFrame::SetScaleFromHatch,
    &CRhinoGumballFrame::SetScaleFromCurve,
    &CRhinoGumballFrame::SetScaleFromAnnotation,
    &CRhinoGumballFrame::SetScaleFromClippingPlane,
    &CRhinoGumballFrame::SetScaleFromBrepObject,
    &CRhinoGumballFrame::SetScaleFromSubDObject,
    &CRhinoGumballFrame::SetScaleFromExtrusionObject,
    &CRhinoGumballFrame::SetScaleFromMeshObject,
    &CRhinoGumballFrame::SetScaleFromMorphControlObject
};

constexpr std::uint32_t uvn_controls = rasm_rhino_gumball_control_flags_relocate
                                       | rasm_rhino_gumball_control_flags_menu
                                       | rasm_rhino_gumball_control_flags_translate_xy
                                       | rasm_rhino_gumball_control_flags_translate_yz
                                       | rasm_rhino_gumball_control_flags_translate_zx;

constexpr std::array controls{
    values::Row{.encoded = rasm_rhino_gumball_control_flags_relocate, .decoded = &CRhinoGumballAppearance::m_bEnableRelocate},
    values::Row{.encoded = rasm_rhino_gumball_control_flags_menu, .decoded = &CRhinoGumballAppearance::m_bEnableMenu},
    values::Row{.encoded = rasm_rhino_gumball_control_flags_translate_x, .decoded = &CRhinoGumballAppearance::m_bEnableXTranslate},
    values::Row{.encoded = rasm_rhino_gumball_control_flags_translate_y, .decoded = &CRhinoGumballAppearance::m_bEnableYTranslate},
    values::Row{.encoded = rasm_rhino_gumball_control_flags_translate_z, .decoded = &CRhinoGumballAppearance::m_bEnableZTranslate},
    values::Row{.encoded = rasm_rhino_gumball_control_flags_translate_xy, .decoded = &CRhinoGumballAppearance::m_bEnableXYTranslate},
    values::Row{.encoded = rasm_rhino_gumball_control_flags_translate_yz, .decoded = &CRhinoGumballAppearance::m_bEnableYZTranslate},
    values::Row{.encoded = rasm_rhino_gumball_control_flags_translate_zx, .decoded = &CRhinoGumballAppearance::m_bEnableZXTranslate},
    values::Row{.encoded = rasm_rhino_gumball_control_flags_rotate_x, .decoded = &CRhinoGumballAppearance::m_bEnableXRotate},
    values::Row{.encoded = rasm_rhino_gumball_control_flags_rotate_y, .decoded = &CRhinoGumballAppearance::m_bEnableYRotate},
    values::Row{.encoded = rasm_rhino_gumball_control_flags_rotate_z, .decoded = &CRhinoGumballAppearance::m_bEnableZRotate},
    values::Row{.encoded = rasm_rhino_gumball_control_flags_scale_x, .decoded = &CRhinoGumballAppearance::m_bEnableXScale},
    values::Row{.encoded = rasm_rhino_gumball_control_flags_scale_y, .decoded = &CRhinoGumballAppearance::m_bEnableYScale},
    values::Row{.encoded = rasm_rhino_gumball_control_flags_scale_z, .decoded = &CRhinoGumballAppearance::m_bEnableZScale},
    values::Row{.encoded = rasm_rhino_gumball_control_flags_extrude_x, .decoded = &CRhinoGumballAppearance::m_bEnableXExtrude},
    values::Row{.encoded = rasm_rhino_gumball_control_flags_extrude_y, .decoded = &CRhinoGumballAppearance::m_bEnableYExtrude},
    values::Row{.encoded = rasm_rhino_gumball_control_flags_extrude_z, .decoded = &CRhinoGumballAppearance::m_bEnableZExtrude}
};

static_assert(controls.size() + 1U == magic_enum::enum_count<rasm_rhino_gumball_control_flags, magic_enum::as_flags<>>());

// --- [MODELS] --------------------------------------------------------------------------

struct Steps {
    double move;
    double turn;
};

struct Drag_options {
    CRhinoGumballAppearance appearance;
    Steps steps;
    rasm_rhino_gumball_menu menu;
    rasm_rhino_gumball_drag_kind kind;
};

struct Pick_origin {
    ON_2dPoint screen;
    unsigned int viewport;
};

struct Turn {
    int axis;
};

struct Scale {
    int axis;
};

struct Slide {
    std::vector<ON_3dVector> along;
};

struct Action : std::variant<Turn, Scale, Slide> {
    using variant::variant;
};

struct Resting {
    GUMBALL_MODE hovered{gb_mode_nothing};
    bool relocates{};
};

struct Pressed {
    Pick_origin origin;
    std::optional<Action> action;
    bool relocates;
};

struct Moving {
    std::optional<Action> action;
    bool relocates;
};

struct Drag_state : std::variant<Resting, Pressed, Moving> {
    using variant::variant;

    auto relocates() const -> bool {
        return visit([](const auto& held) static { return held.relocates; });
    }

    auto hovered() const -> std::optional<GUMBALL_MODE> {
        return visit<std::optional<GUMBALL_MODE>>(
            values::Overloaded{[](const Resting& resting) static { return resting.hovered; }, [](const values::One_of<Pressed, Moving> auto&) static { return std::nullopt; }});
    }

    auto action() const -> std::optional<const Action&> {
        return visit<std::optional<const Action&>>(
            values::Overloaded{[](const Resting&) static { return std::nullopt; }, [](const values::One_of<Pressed, Moving> auto& held) static { return std::optional<const Action&>{held.action}; }});
    }
};

struct End : std::variant<rasm_rhino_gumball_drag, values::Rhino_error> {
    using variant::variant;
};

// --- [SERVICES] ------------------------------------------------------------------------

// --- [MODES]

constexpr auto within(GUMBALL_MODE mode, GUMBALL_MODE first, GUMBALL_MODE last) noexcept -> bool { return mode >= first && mode <= last; }

constexpr auto axis_of(GUMBALL_MODE mode) noexcept -> int { return (mode - gb_mode_translatex) % axes; }

static_assert(axis_of(gb_mode_scaley) == 1 && axis_of(gb_mode_rotatez) == 2 && axis_of(gb_mode_extrudex) == 0 && axis_of(gb_mode_cutz) == 2);

// --- [ACTIONS]

auto action_of(const CRhinoGumballFrame& frame, const CRhinoGumballPickResult& picked) -> std::optional<Action> {
    const GUMBALL_MODE mode = picked.m_gumball_mode;
    const int axis = axis_of(mode);
    const auto along = [&frame](std::same_as<int> auto... held) { return std::optional<Action>{Slide{{ON_3dVector{frame.Axis(held)}...}}}; };
    const auto arrow = [&] {
        ON_Line line;
        return std::optional<Action>{Slide{{frame.TryGetUvnLine(mode, line) ? line.Direction() : ON_3dVector::ZeroVector}}};
    };
    const auto spoke = [&] {
        ON_3dVector direction = ON_3dVector::ZeroVector;
        return std::optional<Action>{Slide{{frame.TryGetUvnExtraordinaryDirection(picked.m_uvn_extraordinary_index, direction) ? direction : ON_3dVector::ZeroVector}}};
    };
    return within(mode, gb_mode_rotatex, gb_mode_rotatez)                                                         ? std::optional<Action>{Turn{axis}}
           : within(mode, gb_mode_scalex, gb_mode_scalez)                                                         ? std::optional<Action>{Scale{axis}}
           : within(mode, gb_mode_translatex, gb_mode_translatez) || within(mode, gb_mode_extrudex, gb_mode_cutz) ? along(axis)
           : within(mode, gb_mode_translatexy, gb_mode_translatezx)                                               ? along(axis, (axis + 1) % axes)
           : mode == gb_mode_translatefree                                                                        ? along(0, 1, 2)
           : within(mode, gb_mode_uvn_east, gb_mode_uvn_normal)                                                   ? arrow()
           : mode == gb_mode_uvn_extraordinary                                                                    ? spoke()
                                                                                                                  : std::nullopt;
}

constexpr auto step_for(const Action& action, Steps steps) -> double {
    return action.visit<double>(values::Overloaded{[](Scale) static { return 0.0; }, [steps](Turn) { return steps.turn; }, [steps](const Slide&) { return steps.move; }});
}

auto quantize(const CRhinoGumballFrame& base, const CRhinoGumballFrame& moved, const Action& action, double step) -> std::optional<CRhinoGumballFrame> {
    return action.visit(values::Overloaded{
        [&](Turn turn) -> std::optional<CRhinoGumballFrame> {
            const auto axis = ON_3dVector{base.Axis(turn.axis)};
            const auto prior = ON_3dVector{base.Axis((turn.axis + 1) % axes)};
            const auto next = ON_3dVector{moved.Axis((turn.axis + 1) % axes)};
            const double angle = gestures::signed_turn(prior, next, axis);
            CRhinoGumballFrame frame = moved;
            frame.m_plane = base.m_plane;
            return frame.m_plane.Rotate(gestures::stepped(angle, step), axis, base.Center()) && frame.IsValid() ? std::optional{std::move(frame)} : std::nullopt;
        },
        [](Scale) -> std::optional<CRhinoGumballFrame> { return std::nullopt; },
        [&](const Slide& slide) {
            const ON_3dVector displacement = moved.Center() - base.Center();
            const auto adjust = [&](std::optional<ON_3dVector> adjusted, ON_3dVector axis) {
                return adjusted.and_then([&](const ON_3dVector& accepted) -> std::optional<ON_3dVector> {
                    const bool usable = axis.Unitize();
                    const double along = displacement * axis;
                    return usable ? std::optional{accepted + (gestures::stepped(along, step) - along) * axis} : std::nullopt;
                });
            };
            return std::ranges::fold_left(slide.along, std::optional{ON_3dVector::ZeroVector}, adjust).and_then([&](const ON_3dVector& adjustment) -> std::optional<CRhinoGumballFrame> {
                CRhinoGumballFrame frame = moved;
                return (adjustment.IsZero() || frame.Translate(adjustment)) && frame.IsValid() ? std::optional{std::move(frame)} : std::nullopt;
            });
        }
    });
}

// --- [DRAGGERS]

class Dragger final : public CRhinoGumballDisplayConduit, public gestures::Subject {
public:
    // --- [LIFETIME]

    Dragger(CRhinoGumball base, std::vector<CRhinoObjRef> previews, Steps steps, rasm_rhino_gumball_menu menu)
        : CRhinoGumballDisplayConduit{base.ActiveSpace()}, start_{std::move(base)}, previews_{std::move(previews)}, steps_{steps}, menu_{menu} {
        SetBaseGumball(start_);
        EnableGumballDraw(true);
    }

    // --- [DRAWING]

    auto ExecConduit(CRhinoDisplayPipeline& pipeline, UINT channel, bool& terminate) -> bool override {
        values::contain([&] {
            const auto hovered = channel == CSupportChannels::SC_DRAWOVERLAY ? state_.hovered() : std::nullopt;
            hovered ? BaseGumball().DrawStaticGumball(pipeline, *hovered) : static_cast<void>(CRhinoGumballDisplayConduit::ExecConduit(pipeline, channel, terminate));
        });
        return true;
    }

    auto on_draw(CRhinoDisplayPipeline&, const ON_3dPoint&, scene::Clock::time_point) -> void override {}

    auto prompt() const -> ON_wString override { return {}; }

    auto pane() const -> std::optional<gestures::Pane> override {
        const GUMBALL_MODE mode = m_pick_result.m_gumball_mode;
        const CRhinoGumballFrame& base = BaseGumball().m_frame;
        const CRhinoGumballFrame& frame = Gumball().m_frame;
        const double value = mode > gb_mode_extrudez ? base.Center().DistanceTo(frame.Center()) : CRhinoGumballFrame::StatusValue(base, frame, m_drag_settings.m_scale_mode, mode);
        const bool turned = within(mode, gb_mode_rotatex, gb_mode_rotatez);
        return ON_IsValid(value) ? std::optional{gestures::Pane{.value = turned ? ON_DegreesFromRadians(value) : value, .distance = !turned, .drawn = false}} : std::nullopt;
    }

    // --- [DRAGGING]

    auto on_press(gestures::Defined_drag& getter, CRhinoViewport& viewport, const gestures::Pointer& pointer) -> void override {
        const bool picked = gestures::context_at(viewport, pointer.screen).transform([this, &getter](const CRhinoPickContext& context) { return PickGumball(context, &getter); }).value_or(false);
        using magic_enum::bitwise_operators::operator|;
        const ON_3dPoint& center = BaseGumball().m_frame.Center();
        const bool snaps = CRhinoGumballAppearance::default_bSnappy || m_pick_result.m_gumball_mode == gb_mode_translatefree;
        const bool relocates = state_.relocates();
        const auto ready = values::require(picked, values::Rhino_error::declined)
                               .and_then([&] {
                                   return getter.configure(gestures::Settings{
                                       .base = center,
                                       .construction_points = {center},
                                       .previews = previews_,
                                       .flags = (snaps ? rasm_rhino_drag_flags_object_snap : rasm_rhino_drag_flags_none) | rasm_rhino_drag_flags_ortho
                                   });
                               })
                               .or_else([this](values::Rhino_error refusal) -> std::expected<void, values::Rhino_error> {
                                   m_pick_result.SetToDefaultPickResult();
                                   return std::unexpected{refusal};
                               });
        state_ = ready ? Drag_state{Pressed{
                             .origin = {.screen = pointer.screen, .viewport = viewport.RuntimeSerialNumber()}, .action = action_of(BaseGumball().m_frame, m_pick_result), .relocates = relocates
                         }}
                       : Drag_state{Resting{.relocates = relocates}};
    }

    auto on_move(CRhinoViewport& viewport, const gestures::Pointer& pointer) -> std::expected<std::optional<gestures::Movement>, values::Rhino_error> override {
        const auto move = [&] {
            CheckShiftAndControlKeys();
            m_drag_settings.m_bRelocateGumball = state_.relocates() || m_drag_settings.m_bRelocateGumball;
            const auto placed = pointer.typed ? values::require(place(*pointer.typed), values::Rhino_error::declined) : update(pointer);
            return placed.transform([&] { return std::optional{gestures::Movement{.xform = m_drag_settings.m_bRelocateGumball ? ON_Xform::IdentityTransformation : TotalTransform()}}; });
        };
        return m_pick_result.m_gumball_mode == gb_mode_menu
                   ? std::optional<gestures::Movement>{}
                   : state_.visit<std::expected<std::optional<gestures::Movement>, values::Rhino_error>>(values::Overloaded{
                         [&](const Resting& resting) {
                             hover(resting, viewport, pointer);
                             return std::nullopt;
                         },
                         [&](const Pressed& pressed) -> std::expected<std::optional<gestures::Movement>, values::Rhino_error> {
                             const auto leave = [&] {
                                 state_ = Moving{.action = pressed.action, .relocates = pressed.relocates};
                                 return move();
                             };
                             const bool unmoved = pressed.origin.screen == pointer.screen && pressed.origin.viewport == viewport.RuntimeSerialNumber() && !pointer.typed;
                             return unmoved ? std::optional<gestures::Movement>{} : leave();
                         },
                         [&](const Moving&) { return move(); }
                     });
    }

    // --- [PLACING]

    auto relocates() const -> bool { return state_.relocates(); }

    auto place(double number) -> bool {
        CRhinoGumballFrame frame = BaseGumball().m_frame;
        const auto placed = [&](const Action& action) {
            return action.visit(values::Overloaded{
                [&](Turn turn) { return frame.m_plane.Rotate(ON_RadiansFromDegrees(number), ON_3dVector{frame.Axis(turn.axis)}, frame.Center()); },
                [&](Scale scale) { return frame.SetScaleGripDistance(scale.axis, number * frame.ScaleGripDistance(scale.axis)); },
                [&](Slide slide) { return slide.along.size() == 1U && slide.along.front().Unitize() && frame.Translate(number * slide.along.front()); }
            });
        };
        return ON_IsValid(number) && state_.action().transform(placed).value_or(false) && UpdateGumball(frame);
    }

    auto repick(bool relocates) -> void {
        state_ = Resting{.relocates = relocates};
        m_drag_settings.m_bRelocateGumball = relocates;
        m_pick_result.SetToDefaultPickResult();
    }

    auto choose(std::optional<CRhinoView&> view) -> void {
        static constexpr auto respond = +[](Dragger&, const CRhinoViewport&, GUMBALL_POPUP_MENU_ITEM item) static { CRhinoGumballPopUpMenu::RespondToPopUpMenuItem(item); };
        static constexpr auto ignore = +[](Dragger&, const CRhinoViewport&, GUMBALL_POPUP_MENU_ITEM) static {};
        static constexpr values::Correspondence responses{
            values::Row{.encoded = gb_menu_reset, .decoded = +[](Dragger& dragger, const CRhinoViewport&, GUMBALL_POPUP_MENU_ITEM) static { dragger.SetBaseGumball(dragger.start_); }},
            values::Row{.encoded = gb_menu_align_to_object, .decoded = +[](Dragger& dragger, const CRhinoViewport&, GUMBALL_POPUP_MENU_ITEM) static { dragger.align(dragger.start_.m_frame.m_plane); }},
            values::Row{
                .encoded = gb_menu_align_to_cplane,
                .decoded = +[](Dragger& dragger, const CRhinoViewport& viewport, GUMBALL_POPUP_MENU_ITEM) static { dragger.align(viewport.ConstructionPlane().m_plane); }
            },
            values::Row{.encoded = gb_menu_align_to_world, .decoded = +[](Dragger& dragger, const CRhinoViewport&, GUMBALL_POPUP_MENU_ITEM) static { dragger.align(ON_Plane::World_xy); }},
            values::Row{
                .encoded = gb_menu_align_to_view,
                .decoded =
                    +[](Dragger& dragger, const CRhinoViewport& viewport, GUMBALL_POPUP_MENU_ITEM) static {
                        ON_Plane camera;
                        dragger.align(viewport.VP().GetCameraFrame(camera) ? camera : ON_Plane::UnsetPlane);
                    }
            },
            values::Row{.encoded = gb_menu_snappyon, .decoded = respond},
            values::Row{.encoded = gb_menu_snappyoff, .decoded = respond},
            values::Row{.encoded = gb_menu_drag_ratio, .decoded = respond},
            values::Row{.encoded = gb_menu_drag_ratio_popup, .decoded = respond},
            values::Row{.encoded = gb_menu_autoreset, .decoded = respond}
        };
        ON_2iPoint at{};
        const GUMBALL_POPUP_MENU_ITEM item = view && menu_ != rasm_rhino_gumball_menu_none && BaseGumball().GetPopUpMenuPoint(view->ActiveViewport(), at)
                                                 ? CRhinoGumballPopUpMenu::ShowPopUpMenu(view->GetSafeHwnd(), at, std::to_underlying(menu_))
                                                 : gb_menu_nothing;
        std::ranges::for_each(view, [&](CRhinoView& shown) { std::invoke(responses.decode(item).value_or(ignore), *this, shown.ActiveViewport(), item); });
        repick(item == gb_menu_relocate);
    }

    auto relocate() -> std::expected<void, values::Rhino_error> {
        const bool moved = RelocateBaseGumball(Gumball().m_frame);
        repick(false);
        return values::require(moved, values::Rhino_error::failed);
    }

private:
    auto update(const gestures::Pointer& pointer) -> std::expected<void, values::Rhino_error> {
        const auto action = state_.action();
        const double step = action.transform([&](const Action& active) { return step_for(active, steps_); }).value_or(0.0);
        const auto drag = [&] { return values::require(UpdateGumball(pointer.point, pointer.ray), values::Rhino_error::declined); };
        const auto snapped = [&] {
            const CRhinoGumballFrame prior = Gumball().m_frame;
            return drag().and_then([&] {
                const auto frame = quantize(BaseGumball().m_frame, Gumball().m_frame, *action, step);
                return values::require(frame && UpdateGumball(*frame), values::Rhino_error::declined).or_else([&](values::Rhino_error refusal) -> std::expected<void, values::Rhino_error> {
                    UpdateGumball(prior);
                    return std::unexpected{refusal};
                });
            });
        };
        return step > 0.0 ? snapped() : drag();
    }

    auto align(ON_Plane plane) -> void {
        const auto& base = BaseGumball().m_frame;
        plane.SetOrigin(base.Center());
        const auto aligned = [&] {
            CRhinoGumballFrame frame = base;
            frame.m_plane = plane;
            return plane.IsValid() ? std::optional{frame} : std::nullopt;
        };
        std::ranges::for_each(aligned(), [this](const CRhinoGumballFrame& frame) { return RelocateBaseGumball(frame); });
    }

    // --- [HOVERING]

    auto hover(const Resting& resting, const CRhinoViewport& viewport, const gestures::Pointer& pointer) -> void {
        const CRhinoGumballPickResult picked = gestures::context_at(viewport, pointer.screen)
                                                   .and_then([this](const CRhinoPickContext& context) {
                                                       CRhinoGumballPickResult found;
                                                       return BaseGumball().Pick(context, found) ? std::optional{found} : std::nullopt;
                                                   })
                                                   .value_or(CRhinoGumballPickResult{});
        const bool turned = picked.m_uvn_extraordinary_index != BaseGumball().m_frame.ActiveUvnExtraordinaryDirection();
        const bool changed = resting.hovered != picked.m_gumball_mode || turned;
        state_ = Resting{.hovered = picked.m_gumball_mode, .relocates = resting.relocates};
        const auto outdated = [&] { return changed ? std::optional{BaseGumball()} : std::nullopt; };
        std::ranges::for_each(outdated(), [&](CRhinoGumball shown) {
            shown.m_frame.SetActiveUvnExtraordinaryDirection(picked.m_uvn_extraordinary_index);
            const CRhinoGumballDragSettings settings = m_drag_settings;
            SetBaseGumball(shown);
            m_drag_settings = settings;
            std::ranges::for_each(values::borrowed(viewport.ParentView()), [](CRhinoView& view) { view.Redraw(); });
        });
    }

    // --- [STATE]

    CRhinoGumball start_;
    std::vector<CRhinoObjRef> previews_;
    Steps steps_;
    rasm_rhino_gumball_menu menu_;
    Drag_state state_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FRAMES]

auto encode(const CRhinoGumballFrame& frame) -> rasm_rhino_gumball_frame {
    const ON_Plane& plane = frame.m_plane;
    return rasm_rhino_gumball_frame{
        .plane =
            {.origin = std::bit_cast<rasm_rhino_point>(plane.origin),
                .xaxis = std::bit_cast<rasm_rhino_vector>(plane.xaxis),
                .yaxis = std::bit_cast<rasm_rhino_vector>(plane.yaxis),
                .zaxis = std::bit_cast<rasm_rhino_vector>(plane.zaxis),
                .equation = {plane.plane_equation.x, plane.plane_equation.y, plane.plane_equation.z, plane.plane_equation.d}},
        .scale_grip_distance = std::bit_cast<rasm_rhino_vector>(frame.m_scale_grip_distance),
        .scale_mode = frame.m_scale_mode,
        .reserved = 0U
    };
}

auto frame_of(const rasm_rhino_gumball_frame& requested, std::span<const rasm_rhino_vector> directions) -> std::expected<CRhinoGumballFrame, values::Rhino_error> {
    const auto vector_of = [](const rasm_rhino_vector& vector) { return std::bit_cast<ON_3dVector>(vector); };
    const ON_3dVector distance = vector_of(requested.scale_grip_distance);
    return values::require(requested.scale_mode >= 0 && requested.scale_mode <= 4 && distance.IsValid() && (directions.empty() || directions.size() >= compass), values::Rhino_error::invalid)
        .and_then([&] {
            return values::build_from(
                [&](const ON_Plane& plane, const ON_SimpleArray<ON_3dVector>& spokes) {
                    CRhinoGumballFrame frame;
                    return values::require(
                        frame.SetFromPlane(plane)
                            && (directions.empty()
                                || (frame.SetUvnDirections(vector_of(directions[0]), vector_of(directions[1]), vector_of(directions[2]), vector_of(directions[3]), vector_of(directions[4]))
                                    && frame.SetUvnExtraordinaryDirections(spokes) == (directions.size() > compass))),
                        values::Rhino_error::invalid)
                        .transform([&] {
                            frame.m_scale_grip_distance = distance;
                            frame.m_scale_mode = requested.scale_mode;
                            return std::move(frame);
                        });
                },
                values::plane_of(requested.plane),
                values::simple_array_of(directions | std::views::drop(compass), vector_of));
        });
}

auto box_in(const ON_Plane& plane, const std::vector<std::reference_wrapper<const CRhinoObject>>& objects) -> ON_BoundingBox {
    ON_Xform to_plane;
    const auto grow = [&to_plane](ON_BoundingBox box, const CRhinoObject& object) {
        object.GetTightBoundingBox(box, true, &to_plane);
        return box;
    };
    return to_plane.ChangeBasis(ON_Plane::World_xy, plane) ? std::ranges::fold_left(objects, ON_BoundingBox::EmptyBoundingBox, grow) : ON_BoundingBox::EmptyBoundingBox;
}

template <typename Kind, typename... Tolerance>
auto set_scale_by(CRhinoGumballFrame& frame, const CRhinoObject& object, double tolerance, bool (CRhinoGumballFrame::*set)(const ON_Plane&, const Kind&, Tolerance...)) -> bool {
    const ON_Object* const held = std::derived_from<Kind, CRhinoObject> ? static_cast<const ON_Object*>(&object) : object.Geometry();
    const Kind* const kind = Kind::Cast(held);
    return kind != nullptr && (frame.*set)(ON_Plane{frame.m_plane}, *kind, static_cast<Tolerance>(tolerance)...);
}

auto set_scale(CRhinoGumballFrame& frame, const std::vector<std::reference_wrapper<const CRhinoObject>>& objects, double tolerance, std::invocable<const ON_Plane&> auto measure) -> void {
    const bool needed = frame.m_scale_grip_distance.IsZero() && !objects.empty();
    const bool measured = needed && objects.size() == 1U && std::apply([&](auto... set) { return (... || set_scale_by(frame, objects.front(), tolerance, set)); }, scales);
    const auto unmeasured = [&] { return needed && !measured ? std::optional{measure(frame.m_plane)} : std::nullopt; };
    std::ranges::for_each(unmeasured(), [&frame](const ON_BoundingBox& box) { return frame.SetScaleFromBoundingBox(ON_Plane{frame.m_plane}, box); });
}

auto frame_for(const CRhinoDoc& document, const std::vector<std::reference_wrapper<const CRhinoObject>>& objects, std::optional<ON_Plane> stated)
    -> std::expected<rasm_rhino_gumball_frame, values::Rhino_error> {
    CRhinoGumballFrame seeded;
    const bool single = !stated && objects.size() == 1U;
    const auto special = values::borrowed(single ? CRhinoMorphControl::Cast(&objects.front().get()) : nullptr).and_then([&](const CRhinoMorphControl& held) {
        return seeded.SetFromMorphControlObject(held, document.AbsoluteTolerance()) ? std::optional{encode(seeded)} : std::nullopt;
    });
    const auto around = !stated && objects.size() > 1U ? std::optional{box_in(ON_Plane::World_xy, objects)} : std::nullopt;
    const auto plane_for = [&] {
        return values::require(stated || !objects.empty(), values::Rhino_error::invalid).and_then([&] {
            return values::check(stated   ? *stated
                                 : around ? ON_Plane{around->Center(), ON_3dVector::XAxis, ON_3dVector::YAxis}
                                          : objects.front().get().ObjectFrame(ON_COMPONENT_INDEX::WholeObject, CRhinoObject::objectframe_standard));
        });
    };
    const auto measure = [&](const ON_Plane& plane) {
        const ON_3dVector origin{plane.origin};
        return around ? ON_BoundingBox{around->m_min - origin, around->m_max - origin} : box_in(plane, objects);
    };
    return special ? std::expected<rasm_rhino_gumball_frame, values::Rhino_error>{*special} : plane_for().and_then([&](const ON_Plane& plane) {
        CRhinoGumballFrame frame;
        return values::require(frame.SetFromPlane(plane), values::Rhino_error::invalid).transform([&] {
            set_scale(frame, objects, document.AbsoluteTolerance(), measure);
            return encode(frame);
        });
    });
}

auto objects_of(const CRhinoDoc& document, std::span<const rasm_rhino_uuid> ids) -> std::expected<std::vector<std::reference_wrapper<const CRhinoObject>>, values::Rhino_error> {
    return values::traverse(ids, [serial = document.RuntimeSerialNumber()](const rasm_rhino_uuid& id) { return values::object_of(rasm_rhino_object{.document = serial, .id = id}); });
}

// --- [APPEARANCE]

auto appearance_of(const rasm_rhino_gumball_appearance& requested, std::span<const rasm_rhino_vector> directions) -> std::expected<CRhinoGumballAppearance, values::Rhino_error> {
    return values::require(std::popcount(requested.extend_axes) <= 1 && std::bit_width(requested.cut_axes | requested.extend_axes) <= axes, values::Rhino_error::invalid)
        .and_then([&requested] { return values::flag_set_of(requested.controls); })
        .transform([&](rasm_rhino_gumball_control_flags stated) {
            const bool uvn = !directions.empty();
            const std::uint32_t shown = uvn ? stated & uvn_controls : stated;
            CRhinoGumballAppearance appearance;
            std::ranges::for_each(controls, [&](const auto& row) { appearance.*row.decoded = (shown & row.encoded) != 0U; });
            appearance.m_iCutAxis = static_cast<std::int8_t>(uvn ? 0U : requested.cut_axes);
            appearance.m_iExtendAxis = static_cast<std::int8_t>(std::bit_width(uvn ? 0U : requested.extend_axes) - 1);
            appearance.m_nEnableFreeTranslate = requested.free_translate;
            appearance.m_colors.m_xcolor = values::color_of(requested.x_axis_color);
            appearance.m_colors.m_ycolor = values::color_of(requested.y_axis_color);
            appearance.m_colors.m_zcolor = values::color_of(requested.z_axis_color);
            appearance.m_colors.m_menubuttoncolor = values::color_of(requested.menu_ball_color);
            appearance.m_sizes.m_gumball_radius = requested.sizes.radius;
            appearance.m_sizes.m_gumball_tip_length = requested.sizes.tip_length;
            appearance.m_sizes.m_gumball_tip_width = requested.sizes.tip_width;
            appearance.m_sizes.m_gumball_tail_size = requested.sizes.scale_handle_size;
            appearance.m_sizes.m_gumball_ptran_dist = requested.sizes.plane_location;
            appearance.m_sizes.m_gumball_ptran_size = requested.sizes.plane_size;
            appearance.m_sizes.m_axis_thickness = requested.sizes.axis_thickness;
            appearance.m_sizes.m_arc_thickness = requested.sizes.arc_thickness;
            appearance.m_sizes.m_menu_dist = requested.sizes.menu_ball_location;
            appearance.m_sizes.m_menu_size = requested.sizes.menu_ball_size;
            appearance.m_sizes.m_gumball_ptran_angle = requested.sizes.plane_visibility_angle;
            appearance.m_sizes.m_extrude_ball_size = requested.sizes.extrude_ball_size;
            appearance.SetIsUvnGumball(uvn);
            return appearance;
        });
}

// --- [DRAGS]

auto direction_at(const CRhinoGumballPickResult& picked) -> int {
    const bool spoke = picked.m_gumball_mode == gb_mode_uvn_extraordinary;
    return !picked.IsUvnPick() || (spoke && picked.m_uvn_extraordinary_index < 0) ? -1
           : spoke                                                                ? static_cast<int>(compass) + picked.m_uvn_extraordinary_index
                                                                                  : picked.m_gumball_mode - gb_mode_uvn_east;
}

auto end_of(Dragger& dragger, const gestures::Drag_result& answer) -> std::optional<End> {
    const GUMBALL_MODE mode = dragger.m_pick_result.m_gumball_mode;
    const auto again = [&] -> std::optional<End> {
        dragger.repick(dragger.relocates());
        return std::nullopt;
    };
    const auto choose = [&] -> std::optional<End> {
        dragger.choose(answer.view);
        return std::nullopt;
    };
    const auto relocate = [&] {
        const auto moved = dragger.relocate();
        return moved ? std::nullopt : std::optional{End{moved.error()}};
    };
    const auto dragged = [](const CRhinoGumball& gumball, const ON_Xform& xform, GUMBALL_MODE ended, int direction) static {
        return std::optional{End{rasm_rhino_gumball_drag{.frame = encode(gumball.m_frame), .xform = std::bit_cast<rasm_rhino_xform>(xform), .mode = ended, .direction = direction}}};
    };
    const bool typed = answer.number.has_value();
    const auto placed = typed ? answer.number.and_then([&](double number) { return dragger.place(number) ? std::optional{dragger.TotalTransform()} : std::nullopt; }) : answer.transform;
    const bool resting = answer.result == CRhinoGet::nothing || (answer.result == CRhinoGet::point && mode != gb_mode_nothing && mode != gb_mode_menu && !placed);
    return resting                                         ? dragged(dragger.BaseGumball(), ON_Xform::IdentityTransformation, gb_mode_nothing, -1)
           : !typed && answer.result != CRhinoGet::point   ? std::optional{End{answer.command == CRhinoCommand::failure ? values::Rhino_error::failed : values::Rhino_error::declined}}
           : mode == gb_mode_nothing || (typed && !placed) ? again()
           : mode == gb_mode_menu                          ? choose()
           : dragger.m_drag_settings.m_bRelocateGumball    ? relocate()
                                                           : dragged(dragger.Gumball(), *placed, mode, direction_at(dragger.m_pick_result));
}

auto drag_gumball(CRhinoDoc& document, Drag_options options, CRhinoGumballFrame frame, const std::vector<std::reference_wrapper<const CRhinoObject>>& objects)
    -> std::expected<rasm_rhino_gumball_drag, values::Rhino_error> {
    const ON::active_space space = objects.empty() ? document.ActiveSpace() : objects.front().get().Attributes().m_space;
    const auto shown = [&document](CRhinoGumballDisplayConduit& conduit, std::invocable auto drag) {
        const boost::scope::scope_exit disabled{[&conduit, &document] noexcept {
            values::contain([&conduit] { conduit.Disable(); });
            values::contain([&document] { document.Redraw(); });
        }};
        conduit.Enable(document.RuntimeSerialNumber());
        return std::invoke(drag);
    };
    return values::require(!document.IsHeadless(), values::Rhino_error::unsupported)
        .and_then([&objects, space] {
            return values::require(std::ranges::all_of(objects, [space](const CRhinoObject& object) { return object.Attributes().m_space == space; }), values::Rhino_error::mismatched);
        })
        .and_then([&] {
            set_scale(frame, objects, document.AbsoluteTolerance(), [&objects](const ON_Plane& plane) { return box_in(plane, objects); });
            CRhinoGumball base{space};
            base.m_frame = std::move(frame);
            base.m_frame.m_iExtendAxis = options.appearance.m_iExtendAxis;
            base.m_appearance = std::move(options.appearance);
            return values::visit_enumerator(options.kind,
                values::Overloaded{
                    [&](magic_enum::enum_constant<rasm_rhino_gumball_drag_kind_stepped>) -> std::expected<rasm_rhino_gumball_drag, values::Rhino_error> {
                        Dragger dragger{
                            std::move(base),
                            objects | std::views::transform([](const CRhinoObject& object) { return CRhinoObjRef{&object}; }) | std::ranges::to<std::vector>(),
                            options.steps,
                            options.menu
                        };
                        return shown(dragger, [&] {
                            const auto step = [&] {
                                const auto answer = gestures::Defined_drag::run(dragger, document.RuntimeSerialNumber());
                                return answer ? end_of(dragger, *answer) : std::optional{End{answer.error()}};
                            };
                            return gestures::settle(step).visit<std::expected<rasm_rhino_gumball_drag, values::Rhino_error>>(
                                values::Overloaded{[](const rasm_rhino_gumball_drag& drag) static { return drag; }, [](values::Rhino_error refusal) static { return std::unexpected{refusal}; }});
                        });
                    },
                    [&](magic_enum::enum_constant<rasm_rhino_gumball_drag_kind_whole>) -> std::expected<rasm_rhino_gumball_drag, values::Rhino_error> {
                        CRhinoGumballDisplayConduit conduit{space};
                        conduit.SetBaseGumball(base);
                        conduit.EnableGumballDraw(true);
                        return shown(conduit, [&] {
                            CRhinoGumballDragger getter{conduit};
                            getter.SetDocument(document.RuntimeSerialNumber());
                            const CRhinoGet::result answer = getter.DragGumball();
                            return values::require(answer == CRhinoGet::point, getter.CommandResult() == CRhinoCommand::failure ? values::Rhino_error::failed : values::Rhino_error::declined)
                                .transform([&conduit] {
                                    return rasm_rhino_gumball_drag{
                                        .frame = encode(conduit.Gumball().m_frame),
                                        .xform = std::bit_cast<rasm_rhino_xform>(conduit.GumballTransform()),
                                        .mode = conduit.m_pick_result.m_gumball_mode,
                                        .direction = -1
                                    };
                                });
                        });
                    }
                });
        });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_gumball_frame_read(
    uint32_t document, const rasm_rhino_uuid* _Nullable objects, size_t object_count, const rasm_rhino_plane* _Nullable plane, rasm_rhino_gumball_frame* frame) noexcept {
    return values::boundary(values::borrowed(frame), [document, objects, object_count, plane] {
        return values::require(values::on_main_thread(), values::Rhino_error::declined)
            .and_then([document] { return values::document_of(document); })
            .and_then([objects, object_count, plane](const CRhinoDoc& held) {
                return values::build_from(std::bind_front(frame_for, std::cref(held)),
                    values::elements_of(objects, object_count).and_then(std::bind_front(objects_of, std::cref(held))),
                    values::decode_optional(values::borrowed(plane), values::plane_of));
            });
    });
}

extern "C" rasm_rhino_status rasm_rhino_gumball_drag_run(const rasm_rhino_gumball* gumball, rasm_rhino_gumball_drag* drag, rasm_rhino_rows command_text) noexcept {
    return values::boundary(
        values::borrowed(drag),
        [command_text](const rasm_rhino_gumball& requested) {
            const auto options_of = [&requested](CRhinoGumballAppearance appearance, rasm_rhino_gumball_menu menu, rasm_rhino_gumball_drag_kind kind) {
                const bool stepped = requested.move_step > 0.0 || requested.turn_step > 0.0 || requested.direction_count != 0U;
                return values::require(
                    ON_IsValid(requested.move_step) && requested.move_step >= 0.0 && ON_IsValid(requested.turn_step) && requested.turn_step >= 0.0, values::Rhino_error::out_of_range)
                    .and_then([kind, stepped] { return values::require(kind != rasm_rhino_gumball_drag_kind_whole || !stepped, values::Rhino_error::invalid); })
                    .transform([&] { return Drag_options{.appearance = std::move(appearance), .steps = {.move = requested.move_step, .turn = requested.turn_step}, .menu = menu, .kind = kind}; });
            };
            return values::require(values::on_main_thread(), values::Rhino_error::declined)
                .and_then([&requested] { return values::document_of(requested.document); })
                .and_then([&](CRhinoDoc& document) {
                    return values::elements_of(requested.directions, requested.direction_count).and_then([&](std::span<const rasm_rhino_vector> directions) {
                        const auto options =
                            values::build_from(options_of, appearance_of(requested.appearance, directions), values::flag_set_of(requested.menu), values::enumerator_of(requested.kind));
                        return values::build_from(std::bind_front(drag_gumball, std::ref(document)),
                            options,
                            frame_of(requested.frame, directions),
                            values::elements_of(requested.objects, requested.object_count).and_then(std::bind_front(objects_of, std::cref(document))));
                    });
                })
                .transform([&command_text](const rasm_rhino_gumball_drag& ended) {
                    values::Text_rows units;
                    ON_wString text;
                    const bool stated = CRhinoGumballPopUpMenu::GetCommandLineString(text);
                    const std::array row{units.view(text)};
                    values::deliver(command_text, std::span{row}.first(stated ? 1U : 0U));
                    return ended;
                });
        },
        values::borrowed(gumball));
}

}
