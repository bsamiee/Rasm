#include "rhino/interactive/gumball.h"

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
#include "rhino/interactive/gestures/solvers.hpp"
#include "rhino/interactive/gestures/transforms.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/buffers.h"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.h"
#include "rhino/values/geometry.hpp"
#include "rhino/values/host.hpp"
#include "rhino/values/identities.h"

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

constexpr std::uint32_t uvn_controls = rhino_gumball_control_flags_relocate
                                       | rhino_gumball_control_flags_menu
                                       | rhino_gumball_control_flags_translate_xy
                                       | rhino_gumball_control_flags_translate_yz
                                       | rhino_gumball_control_flags_translate_zx;

constexpr std::array controls{
    values::Row{.encoded = rhino_gumball_control_flags_relocate, .decoded = &CRhinoGumballAppearance::m_bEnableRelocate},
    values::Row{.encoded = rhino_gumball_control_flags_menu, .decoded = &CRhinoGumballAppearance::m_bEnableMenu},
    values::Row{.encoded = rhino_gumball_control_flags_translate_x, .decoded = &CRhinoGumballAppearance::m_bEnableXTranslate},
    values::Row{.encoded = rhino_gumball_control_flags_translate_y, .decoded = &CRhinoGumballAppearance::m_bEnableYTranslate},
    values::Row{.encoded = rhino_gumball_control_flags_translate_z, .decoded = &CRhinoGumballAppearance::m_bEnableZTranslate},
    values::Row{.encoded = rhino_gumball_control_flags_translate_xy, .decoded = &CRhinoGumballAppearance::m_bEnableXYTranslate},
    values::Row{.encoded = rhino_gumball_control_flags_translate_yz, .decoded = &CRhinoGumballAppearance::m_bEnableYZTranslate},
    values::Row{.encoded = rhino_gumball_control_flags_translate_zx, .decoded = &CRhinoGumballAppearance::m_bEnableZXTranslate},
    values::Row{.encoded = rhino_gumball_control_flags_rotate_x, .decoded = &CRhinoGumballAppearance::m_bEnableXRotate},
    values::Row{.encoded = rhino_gumball_control_flags_rotate_y, .decoded = &CRhinoGumballAppearance::m_bEnableYRotate},
    values::Row{.encoded = rhino_gumball_control_flags_rotate_z, .decoded = &CRhinoGumballAppearance::m_bEnableZRotate},
    values::Row{.encoded = rhino_gumball_control_flags_scale_x, .decoded = &CRhinoGumballAppearance::m_bEnableXScale},
    values::Row{.encoded = rhino_gumball_control_flags_scale_y, .decoded = &CRhinoGumballAppearance::m_bEnableYScale},
    values::Row{.encoded = rhino_gumball_control_flags_scale_z, .decoded = &CRhinoGumballAppearance::m_bEnableZScale},
    values::Row{.encoded = rhino_gumball_control_flags_extrude_x, .decoded = &CRhinoGumballAppearance::m_bEnableXExtrude},
    values::Row{.encoded = rhino_gumball_control_flags_extrude_y, .decoded = &CRhinoGumballAppearance::m_bEnableYExtrude},
    values::Row{.encoded = rhino_gumball_control_flags_extrude_z, .decoded = &CRhinoGumballAppearance::m_bEnableZExtrude}
};

static_assert(controls.size() + 1U == magic_enum::enum_count<rhino_gumball_control_flags, magic_enum::as_flags<>>());

// --- [MODELS] --------------------------------------------------------------------------

struct Steps {
    double move;
    double turn;
    double scale;
    bool prefer_geometry;
};

struct Drag_options {
    CRhinoGumballAppearance appearance;
    Steps steps;
    rhino_gumball_object_snap object_snap;
    rhino_gumball_drag_style style;
    rhino_gumball_menu_flags menu;
    rhino_gumball_drag_kind kind;
    std::optional<ON_Xform> pre_transform;
    ON_wString prompt;
};

auto encode(const CRhinoGumballFrame& frame) -> rhino_gumball_frame;

auto direction_at(const CRhinoGumballPickResult& picked) -> int;

auto object_transform(const CRhinoGumballDisplayConduit& conduit) -> const ON_Xform& { return conduit.m_drag_settings.m_bRelocateGumball ? conduit.PreTransform() : conduit.TotalTransform(); }

auto reading(const CRhinoGumballDisplayConduit& conduit) -> rhino_gumball_drag {
    return rhino_gumball_drag{
        .frame = encode(conduit.Gumball().m_frame),
        .xform = std::bit_cast<rhino_xform>(object_transform(conduit)),
        .mode = conduit.m_pick_result.m_gumball_mode,
        .direction = direction_at(conduit.m_pick_result),
        .relocating = static_cast<std::uint32_t>(conduit.m_drag_settings.m_bRelocateGumball),
        .reserved = 0U
    };
}

auto picked_handle(const CRhinoGumballDisplayConduit& conduit) -> bool {
    const auto mode = conduit.m_pick_result.m_gumball_mode;
    return mode != gb_mode_nothing && mode != gb_mode_menu;
}

class Preview {
public:
    explicit Preview(rhino_gumball_preview callback)
        : callback_{callback} {}

    auto update(const CRhinoGumballDisplayConduit& conduit) -> void {
        const auto sent = [&] {
            const auto drag = reading(conduit);
            return callback_.update(callback_.context, &drag);
        };
        receive(callback_.update != nullptr && !refused_ && picked_handle(conduit) ? sent() : rhino_status_done);
    }

    auto draw(CRhinoDisplayPipeline& pipeline, const CRhinoGumballDisplayConduit& conduit) -> void {
        receive(callback_.draw != nullptr && !refused_ && picked_handle(conduit) ? callback_.draw(callback_.context, &pipeline) : rhino_status_done);
    }

    auto finished(rhino_gumball_drag drag) const -> std::expected<rhino_gumball_drag, values::Rhino_error> {
        return refused_ ? std::expected<rhino_gumball_drag, values::Rhino_error>{std::unexpected{*refused_}} : drag;
    }

private:
    auto receive(rhino_status result) -> void {
        const auto status = values::outcome_of(result);
        refused_ = refused_.or_else([&status] {
            return !status && status.error() != values::Rhino_error::declined ? std::optional{status.error()} : std::nullopt;
        });
    }

    rhino_gumball_preview callback_;
    std::optional<values::Rhino_error> refused_;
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
    bool planar;
};

struct Slide {
    std::array<ON_3dVector, axes> directions;
    std::size_t count;

    auto along() const -> std::span<const ON_3dVector> { return std::span{directions}.first(count); }
};

struct Action : std::variant<Turn, Scale, Slide> {
    using variant::variant;

    auto accepts_number() const -> bool {
        return visit(values::Overloaded{[](Turn) static { return true; }, [](Scale) static { return true; }, [](const Slide& held) static { return held.count == 1U; }});
    }
};

struct Hovered {
    GUMBALL_MODE mode;
    unsigned int viewport;

    auto operator==(const Hovered&) const -> bool = default;
};

struct Resting {
    std::optional<Hovered> hovered{};
    bool relocates{};
};

struct Hover_step {
    Resting next;
    std::optional<int> turn;
    std::optional<unsigned int> former;
    std::optional<unsigned int> current;
};

struct Pressed {
    Pick_origin origin;
    std::optional<Action> action;
    bool relocates;
    bool moved{};
};

struct Drag_state : std::variant<Resting, Pressed> {
    using variant::variant;

    auto relocates() const -> bool {
        return visit([](const auto& held) static { return held.relocates; });
    }

    auto hovered(unsigned int viewport) const -> std::optional<GUMBALL_MODE> {
        return visit<std::optional<GUMBALL_MODE>>(values::Overloaded{
            [viewport](const Resting& resting) { return resting.hovered.and_then([viewport](const Hovered& held) { return held.viewport == viewport ? std::optional{held.mode} : std::nullopt; }); },
            [](const Pressed&) static { return std::nullopt; }
        });
    }

    auto action() const -> std::optional<const Action&> {
        return visit<std::optional<const Action&>>(
            values::Overloaded{[](const Resting&) static { return std::nullopt; }, [](const Pressed& held) static { return std::optional<const Action&>{held.action}; }});
    }
};

// --- [SERVICES] ------------------------------------------------------------------------

// --- [MODES]

constexpr auto within(GUMBALL_MODE mode, GUMBALL_MODE first, GUMBALL_MODE last) noexcept -> bool { return mode >= first && mode <= last; }

constexpr auto axis_of(GUMBALL_MODE mode) noexcept -> int { return (mode - gb_mode_translatex) % axes; }

static_assert(axis_of(gb_mode_scaley) == 1 && axis_of(gb_mode_rotatez) == 2 && axis_of(gb_mode_extrudex) == 0 && axis_of(gb_mode_cutz) == 2);

// --- [HOVERING]

auto hover_step(const Resting& resting, const CRhinoGumballPickResult& picked, int active, unsigned int serial) -> Hover_step {
    const auto hovered = picked.m_gumball_mode == gb_mode_nothing ? std::nullopt : std::optional{Hovered{.mode = picked.m_gumball_mode, .viewport = serial}};
    const bool turned = picked.m_uvn_extraordinary_index != active;
    const bool changed = resting.hovered != hovered;
    const auto former = resting.hovered.and_then([serial](const Hovered& held) { return held.viewport == serial ? std::nullopt : std::optional{held.viewport}; });
    return Hover_step{
        .next = Resting{.hovered = hovered, .relocates = resting.relocates},
        .turn = turned ? std::optional{picked.m_uvn_extraordinary_index} : std::nullopt,
        .former = former,
        .current = changed ? std::optional{serial} : std::nullopt
    };
}

// --- [ACTIONS]

auto uvn_direction(const CRhinoGumballFrame& frame, GUMBALL_MODE mode, int extraordinary) -> std::optional<ON_3dVector> {
    const auto spoke = [&] -> std::optional<ON_3dVector> {
        ON_3dVector direction;
        return frame.TryGetUvnExtraordinaryDirection(extraordinary, direction) ? std::optional{direction} : std::nullopt;
    };
    const auto arrow = [&] -> std::optional<ON_3dVector> {
        ON_Line line;
        return frame.TryGetUvnLine(mode, line) ? std::optional{line.Direction()} : std::nullopt;
    };
    return mode == gb_mode_uvn_extraordinary ? spoke() : arrow();
}

auto action_of(const CRhinoGumballFrame& frame, const CRhinoGumballPickResult& picked) -> std::optional<Action> {
    const GUMBALL_MODE mode = picked.m_gumball_mode;
    const int axis = axis_of(mode);
    const auto along = [&frame](std::same_as<int> auto... held) { return std::optional<Action>{Slide{.directions = {ON_3dVector{frame.Axis(held)}...}, .count = sizeof...(held)}}; };
    return within(mode, gb_mode_rotatex, gb_mode_rotatez)                                                         ? std::optional<Action>{Turn{axis}}
           : within(mode, gb_mode_scalex, gb_mode_scalezx)                                                        ? std::optional<Action>{Scale{.axis = axis, .planar = mode >= gb_mode_scalexy}}
           : within(mode, gb_mode_translatex, gb_mode_translatez) || within(mode, gb_mode_extrudex, gb_mode_cutz) ? along(axis)
           : within(mode, gb_mode_translatexy, gb_mode_translatezx)                                               ? along(axis, (axis + 1) % axes)
           : mode == gb_mode_translatefree                                                                        ? along(0, 1, 2)
           : picked.IsUvnPick()
               ? uvn_direction(frame, mode, picked.m_uvn_extraordinary_index).transform([](const ON_3dVector& direction) static { return Action{Slide{.directions = {direction}, .count = 1U}}; })
               : std::nullopt;
}

constexpr auto step_for(const Action& action, Steps steps) -> double {
    return action.visit<double>(values::Overloaded{[steps](Scale) { return steps.scale; }, [steps](Turn) { return steps.turn; }, [steps](const Slide&) { return steps.move; }});
}

auto quantize(const CRhinoGumballFrame& base, const CRhinoGumballFrame& moved, const Action& action, double step) -> std::optional<CRhinoGumballFrame> {
    return action.visit(values::Overloaded{
        [&](Turn turn) {
            const int next = (turn.axis + 1) % axes;
            return gestures::stepped_turn(base.m_plane, base.Axis(turn.axis), base.Axis(next), moved.Axis(next), step).and_then([&moved](const ON_Plane& plane) {
                CRhinoGumballFrame frame = moved;
                frame.m_plane = plane;
                return frame.IsValid() ? std::optional{std::move(frame)} : std::nullopt;
            });
        },
        [&](Scale scale) -> std::optional<CRhinoGumballFrame> {
            CRhinoGumballFrame frame = moved;
            const auto distances = std::views::iota(0, axes);
            const double start = base.ScaleGripDistance(scale.axis);
            const double ratio = std::isnormal(start) ? moved.ScaleGripDistance(scale.axis) / start : 0.0;
            const double target = 1.0 + gestures::stepped(ratio - 1.0, step);
            const auto adjust = [&](int axis) {
                const double distance = base.ScaleGripDistance(axis);
                const double current = moved.ScaleGripDistance(axis);
                return !std::islessgreater(current, distance) || !std::isnormal(current) || frame.SetScaleGripDistance(axis, current * (target / ratio));
            };
            return std::isnormal(ratio) && std::isnormal(target) && std::signbit(target) == std::signbit(ratio)
                       && std::ranges::all_of(distances, adjust) && frame.IsValid()
                       ? std::optional{std::move(frame)}
                       : std::nullopt;
        },
        [&](const Slide& slide) {
            const ON_3dVector displacement = moved.Center() - base.Center();
            const auto adjust = [&](std::optional<ON_3dVector> adjusted, ON_3dVector axis) {
                return adjusted.and_then([&](const ON_3dVector& accepted) -> std::optional<ON_3dVector> {
                    const bool usable = axis.Unitize();
                    const double along = displacement * axis;
                    return usable ? std::optional{accepted + (gestures::stepped(along, step) - along) * axis} : std::nullopt;
                });
            };
            return std::ranges::fold_left(slide.along(), std::optional{ON_3dVector::ZeroVector}, adjust).and_then([&](const ON_3dVector& adjustment) -> std::optional<CRhinoGumballFrame> {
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

    Dragger(const CRhinoGumball& base, std::vector<CRhinoObjRef> objects, const Drag_options& options, Preview& preview)
        : CRhinoGumballDisplayConduit{base.ActiveSpace()}, start_{base}, objects_{std::move(objects)}, steps_{options.steps}, object_snap_{options.object_snap}, style_{options.style}, menu_{options.menu}, preview_{preview},
          prompt_{options.prompt} {}

    // --- [DRAWING]

    auto ExecConduit(CRhinoDisplayPipeline& pipeline, UINT channel, bool& terminate) -> bool override {
        return values::contain(true, [&] {
            const auto viewport = channel == CSupportChannels::SC_DRAWOVERLAY && GumballDrawIsEnabled() ? values::borrowed(pipeline.GetRhinoVP()) : std::nullopt;
            const auto hovered = viewport.and_then([this](const CRhinoViewport& view) { return state_.hovered(view.RuntimeSerialNumber()); });
            const auto highlighted = [&](GUMBALL_MODE mode) {
                BaseGumball().DrawStaticGumball(pipeline, mode);
                return true;
            };
            return hovered ? highlighted(*hovered) : CRhinoGumballDisplayConduit::ExecConduit(pipeline, channel, terminate);
        });
    }

    auto on_draw(CRhinoDisplayPipeline& pipeline, const ON_3dPoint&, scene::Clock::time_point) -> void override { preview_.draw(pipeline, *this); }

    auto prompt() const -> ON_wString override { return prompt_; }

    auto pane() const -> std::optional<gestures::Pane> override {
        return gestures::Pane::from_gumball(BaseGumball().m_frame, Gumball().m_frame, m_drag_settings.m_scale_mode, m_pick_result.m_gumball_mode);
    }

    // --- [DRAGGING]

    auto on_press(gestures::Defined_drag& getter, CRhinoViewport& viewport, const gestures::Pointer& pointer) -> void override {
        const bool picked = sees(viewport)
                           && gestures::context_at(viewport, pointer.screen).transform([this, &getter](const CRhinoPickContext& context) { return PickGumball(context, &getter); }).value_or(false);
        using magic_enum::bitwise_operators::operator|;
        const ON_3dPoint& center = BaseGumball().m_frame.Center();
        const bool snaps = object_snap_ == rhino_gumball_object_snap_host
                               ? snappy() || m_pick_result.m_gumball_mode == gb_mode_translatefree
                               : object_snap_ == rhino_gumball_object_snap_on;
        const bool relocates = state_.relocates();
        modifiers(relocates);
        const auto action = picked ? action_of(BaseGumball().m_frame, m_pick_result) : std::nullopt;
        const auto ready =
            values::require(picked, values::Rhino_error::declined)
                .and_then([&] {
                    const auto constraint = configure_pick();
                    return getter.configure(gestures::Settings{
                        .constraint = constraint, .base = center, .construction_points = {center}, .previews = objects_, .flags = (snaps ? rhino_drag_flags_object_snap : rhino_drag_flags_none) | rhino_drag_flags_ortho
                    });
                })
                .or_else([this](values::Rhino_error refusal) -> std::expected<void, values::Rhino_error> {
                    m_pick_result.SetToDefaultPickResult();
                    return std::unexpected{refusal};
                });
        getter.AcceptNumber(ready && action && action->accepts_number());
        state_ = ready ? Drag_state{Pressed{.origin = {.screen = pointer.screen, .viewport = viewport.RuntimeSerialNumber()}, .action = action, .relocates = relocates}}
                       : Drag_state{Resting{.relocates = relocates}};
        preview_.update(*this);
    }

    auto on_move(CRhinoViewport& viewport, const gestures::Pointer& pointer) -> std::expected<std::optional<gestures::Movement>, values::Rhino_error> override {
        const auto move = [&] {
            modifiers(state_.relocates());
            const auto placed = pointer.typed ? values::require(place(*pointer.typed), values::Rhino_error::declined) : update(pointer);
            return placed.transform([&] {
                preview_.update(*this);
                return std::optional{gestures::Movement{.xform = object_transform(*this)}};
            });
        };
        return m_pick_result.m_gumball_mode == gb_mode_menu
                   ? std::optional<gestures::Movement>{}
                   : state_.visit<std::expected<std::optional<gestures::Movement>, values::Rhino_error>>(values::Overloaded{
                         [&](const Resting& resting) {
                             hover(resting, viewport, pointer);
                             return std::nullopt;
                         },
                         [&](Pressed& pressed) -> std::expected<std::optional<gestures::Movement>, values::Rhino_error> {
                             const auto follow = [&] {
                                 pressed.moved |= gestures::past_grip_threshold(pressed.origin.screen, viewport, pointer);
                                 return pressed.moved ? move() : std::optional<gestures::Movement>{};
                             };
                             const auto departed = [&] -> std::optional<gestures::Movement> {
                                 return pressed.moved ? std::optional{gestures::Movement{.xform = object_transform(*this)}} : std::nullopt;
                             };
                             return pressed.origin.viewport == viewport.RuntimeSerialNumber() ? follow() : departed();
                         }
                     });
    }

    // --- [PLACING]

    auto relocates() const -> bool { return state_.relocates(); }

    auto enter(const CRhinoDoc& document) const -> std::expected<std::optional<double>, values::Rhino_error> {
        const auto read = [&](const Action& action) -> std::expected<std::optional<double>, values::Rhino_error> {
            CRhinoGetString getter;
            getter.SetDocument(document.RuntimeSerialNumber());
            getter.SetCommandPrompt(prompt_.IsEmpty() ? getter.CommandPrompt() : prompt_);
            getter.AcceptNothing();
            const auto answer = getter.GetLiteralString();
            const auto parsed = [&] -> std::expected<std::optional<double>, values::Rhino_error> {
                ON_wString text = getter.String();
                text.TrimLeftAndRight();
                double number = ON_UNSET_VALUE;
                const int consumed = action.visit<int>(values::Overloaded{
                    [&](Turn) { return RhinoParseAngleDegrees(text, &number); },
                    [&](Scale) { return RhinoParseNumber(text, &number); },
                    [&](const Slide&) {
                        const auto& settings = start_.ActiveSpace() == ON::active_space::page_space ? document.Properties().PageUnitsAndTolerances() : document.Properties().ModelUnitsAndTolerances();
                        return ON_ParseLengthExpression(text, text.Length(), RhinoParseDefaultAngleUnitSystem(), settings.m_unit_system, &number);
                    }
                });
                return values::require(consumed > 0 && consumed == text.Length() && ON_IsValid(number), values::Rhino_error::invalid).transform([number] { return std::optional{number}; });
            };
            return answer == CRhinoGet::string    ? parsed()
                   : answer == CRhinoGet::nothing ? std::optional<double>{}
                                                  : std::expected<std::optional<double>, values::Rhino_error>{std::unexpected{gestures::refusal_of(getter.CommandResult())}};
        };
        const auto action = state_.action();
        return action && action->accepts_number() ? read(*action) : std::expected<std::optional<double>, values::Rhino_error>{};
    }

    auto place(double number) -> bool {
        CRhinoGumballFrame frame = BaseGumball().m_frame;
        const auto placed = [&](const Action& action) {
            return action.visit(values::Overloaded{
                [&](Turn turn) { return frame.m_plane.Rotate(ON_RadiansFromDegrees(number), ON_3dVector{frame.Axis(turn.axis)}, frame.Center()); },
                [&](Scale scale) { return resize(scale, number, frame); },
                [&](const Slide& slide) {
                    ON_3dVector direction = slide.directions.front();
                    return slide.count == 1U && direction.Unitize() && frame.Translate(number * direction);
                }
            });
        };
        return ON_IsValid(number) && state_.action().transform(placed).value_or(false) && UpdateGumball(frame);
    }

    auto repick(bool relocates) -> void {
        state_ = Resting{.relocates = relocates};
        m_drag_settings.m_bRelocateGumball = relocates;
        m_pick_result.SetToDefaultPickResult();
    }

    auto choose(std::optional<CRhinoView&> view) -> std::expected<std::optional<ON_wString>, values::Rhino_error> {
        static constexpr auto respond = +[](Dragger&, const CRhinoViewport&, GUMBALL_POPUP_MENU_ITEM item) static {
            return item == gb_menu_nothing || item == gb_menu_relocate || CRhinoGumballPopUpMenu::RespondToPopUpMenuItem(item);
        };
        static constexpr values::Correspondence responses{
            values::Row{.encoded = gb_menu_reset, .decoded = +[](Dragger& dragger, const CRhinoViewport&, GUMBALL_POPUP_MENU_ITEM) static { return dragger.rebase(dragger.start_); }},
            values::Row{.encoded = gb_menu_align_to_object, .decoded = +[](Dragger& dragger, const CRhinoViewport&, GUMBALL_POPUP_MENU_ITEM) static { return dragger.align(dragger.start_.m_frame.m_plane); }},
            values::Row{
                .encoded = gb_menu_align_to_cplane,
                .decoded = +[](Dragger& dragger, const CRhinoViewport& viewport, GUMBALL_POPUP_MENU_ITEM) static { return dragger.align(viewport.ConstructionPlane().m_plane); }
            },
            values::Row{.encoded = gb_menu_align_to_world, .decoded = +[](Dragger& dragger, const CRhinoViewport&, GUMBALL_POPUP_MENU_ITEM) static { return dragger.align(ON_Plane::World_xy); }},
            values::Row{
                .encoded = gb_menu_align_to_view,
                .decoded =
                    +[](Dragger& dragger, const CRhinoViewport& viewport, GUMBALL_POPUP_MENU_ITEM) static {
                        ON_Plane camera;
                        return viewport.VP().GetCameraFrame(camera) && dragger.align(camera);
                    }
            },
            values::Row{.encoded = gb_menu_snappyon, .decoded = +[](Dragger& dragger, const CRhinoViewport&, GUMBALL_POPUP_MENU_ITEM) static {
                dragger.style_ = rhino_gumball_drag_style_snappy;
                return true;
            }},
            values::Row{.encoded = gb_menu_snappyoff, .decoded = +[](Dragger& dragger, const CRhinoViewport&, GUMBALL_POPUP_MENU_ITEM) static {
                dragger.style_ = rhino_gumball_drag_style_smooth;
                return true;
            }}
        };
        ON_2iPoint at{};
        const bool opened = view && menu_ != rhino_gumball_menu_flags_none && BaseGumball().GetPopUpMenuPoint(view->ActiveViewport(), at);
        const GUMBALL_POPUP_MENU_ITEM item = opened ? CRhinoGumballPopUpMenu::ShowPopUpMenu(view->GetSafeHwnd(), at, std::to_underlying(menu_)) : gb_menu_nothing;
        const bool accepted = !opened || std::invoke(responses.decode(item).value_or(respond), *this, view->ActiveViewport(), item);
        return values::require(accepted, values::Rhino_error::declined).transform([&] -> std::optional<ON_wString> {
            repick(item == gb_menu_relocate);
            ON_wString label;
            return opened && CRhinoGumballPopUpMenu::GetCommandLineString(label) ? std::optional{std::move(label)} : std::nullopt;
        });
    }

private:
    auto resize(Scale scale, double factor, CRhinoGumballFrame& frame) -> bool {
        CRhinoGumball seeded = BaseGumball();
        const int host_mode = m_drag_settings.m_scale_mode;
        const int mode = RhinoGetAsyncKeyState(VK_SHIFT) < 0 ? axes + 1 : host_mode != 0 ? host_mode : seeded.m_frame.m_scale_mode;
        const auto bit = [](int axis) static { return 1U << static_cast<unsigned int>(axis); };
        const auto plane = [&](int axis) { return bit(axis) | bit((axis + 1) % axes); };
        const unsigned int picked = scale.planar ? plane(scale.axis) : bit(scale.axis);
        const unsigned int lock = mode == axes + 1 ? (bit(axes) - 1U) : mode >= 1 && mode <= axes ? plane(mode - 1) : 0U;
        const unsigned int moved = (lock & picked) != 0U ? picked | lock : picked;
        const ON_3dVector offset = m_pick_result.PickPoint(snappy()) - seeded.m_frame.Center();
        const double fallback = offset.Length();
        const auto reference = [&](int axis) {
            const double distance = seeded.m_frame.ScaleGripDistance(axis);
            return (moved & bit(axis)) != 0U && !std::isnormal(distance) ? fallback : distance;
        };
        const ON_3dVector distances{reference(0), reference(1), reference(2)};
        const auto adjusted = [&](int axis) { return distances[axis] * ((moved & bit(axis)) != 0U ? factor : 1.0); };
        const ON_3dVector settled{adjusted(0), adjusted(1), adjusted(2)};
        const bool rebased = seeded.m_frame.m_scale_grip_distance != distances;
        const auto lock_scale = [&] {
            m_drag_settings.m_scale_mode = mode;
            return true;
        };
        return std::isnormal(factor) && (!rebased || (std::isnormal(fallback) && seeded.m_frame.SetScaleGripDistance(distances)))
               && frame.SetScaleGripDistance(settled) && (!rebased || rebase(seeded)) && lock_scale();
    }

    auto snappy() const -> bool {
        return style_ == rhino_gumball_drag_style_host ? CRhinoGumballAppearance::default_bSnappy : style_ == rhino_gumball_drag_style_snappy;
    }

    auto configure_pick() -> gestures::Constraint {
        const auto override_style = [&] {
            const bool mode = snappy();
            const ON_3dPoint point = m_pick_result.PickPoint(mode);
            const ON_Circle circle = m_pick_result.CircleConstraint(mode);
            m_pick_result.m_gsnap_off_pick_point = m_pick_result.m_gsnap_on_pick_point = point;
            m_pick_result.m_gsnap_off_circle_constraint = m_pick_result.m_gsnap_on_circle_constraint = circle;
            return m_pick_result.m_drag_constraint == 3 && circle.IsValid() ? gestures::Constraint{circle} : gestures::Constraint{};
        };
        return style_ == rhino_gumball_drag_style_host ? gestures::Constraint{} : override_style();
    }

    auto modifiers(bool relocating) -> void {
        m_drag_settings.m_bRelocateGumball = false;
        CheckShiftAndControlKeys();
        m_drag_settings.m_bRelocateGumball = relocating || m_drag_settings.m_bRelocateGumball;
    }

    auto sees(const CRhinoViewport& viewport) const -> bool {
        const auto space = BaseGumball().ActiveSpace();
        return space == ON::active_space::no_space || space == CRhinoViewport::ActiveSpaceFromViewType(viewport.View().m_view_type);
    }

    auto rebase(const CRhinoGumball& base) -> bool {
        const bool drawn = GumballDrawIsEnabled();
        const ON_Xform transform = PreTransform();
        const CRhinoGumballDragSettings settings = m_drag_settings;
        const CRhinoGumballPickResult pick = m_pick_result;
        const auto restore = [&] {
            const bool positioned = SetPreTransform(transform);
            EnableGumballDraw(drawn);
            m_drag_settings = settings;
            m_pick_result = pick;
            return positioned;
        };
        return SetBaseGumball(base) && restore();
    }

    auto update(const gestures::Pointer& pointer) -> std::expected<void, values::Rhino_error> {
        const auto action = state_.action();
        const bool geometry = steps_.prefer_geometry && pointer.snap.has_value();
        const double step = geometry ? 0.0 : action.transform([&](const Action& active) { return step_for(active, steps_); }).value_or(0.0);
        return values::require(UpdateGumball(pointer.point, pointer.ray), values::Rhino_error::declined).and_then([&] {
            const auto frame = step > 0.0 ? quantize(BaseGumball().m_frame, Gumball().m_frame, *action, step) : std::nullopt;
            return values::require(!frame || UpdateGumball(*frame), values::Rhino_error::declined);
        });
    }

    auto align(ON_Plane plane) -> bool {
        CRhinoGumballFrame frame = BaseGumball().m_frame;
        plane.SetOrigin(frame.Center());
        frame.m_plane = plane;
        return plane.IsValid() && RelocateBaseGumball(frame);
    }

    // --- [HOVERING]

    auto hover(const Resting& resting, const CRhinoViewport& viewport, const gestures::Pointer& pointer) -> void {
        const auto pick_context = sees(viewport) ? gestures::context_at(viewport, pointer.screen) : std::nullopt;
        const CRhinoGumballPickResult picked = pick_context
                                                   .and_then([this](const CRhinoPickContext& context) {
                                                       CRhinoGumballPickResult found;
                                                       return BaseGumball().Pick(context, found) ? std::optional{found} : std::nullopt;
                                                   })
                                                   .value_or(CRhinoGumballPickResult{});
        const Hover_step step = hover_step(resting, picked, BaseGumball().m_frame.ActiveUvnExtraordinaryDirection(), viewport.RuntimeSerialNumber());
        state_ = step.next;
        const bool turned = step.turn.transform([this](int direction) {
            CRhinoGumball shown = BaseGumball();
            shown.m_frame.SetActiveUvnExtraordinaryDirection(direction);
            return rebase(shown);
        }).value_or(false);
        const auto parent_of = [](unsigned int serial) static {
            return values::borrowed(CRhinoViewport::FromRuntimeSerialNumber(serial)).and_then([](const CRhinoViewport& view) static { return values::borrowed(view.ParentView()); });
        };
        const auto former = step.former.and_then(parent_of);
        const auto active = step.current.or_else([&] { return turned ? std::optional{viewport.RuntimeSerialNumber()} : std::nullopt; });
        const auto current =
            active.and_then(parent_of).and_then([&](CRhinoView& view) -> std::optional<CRhinoView&> { return former && &*former == &view ? std::nullopt : std::optional<CRhinoView&>{view}; });
        std::ranges::for_each(std::views::concat(former, current), [](CRhinoView& parent) static { parent.Redraw(); });
    }

    // --- [STATE]

    CRhinoGumball start_;
    std::vector<CRhinoObjRef> objects_;
    Steps steps_;
    rhino_gumball_object_snap object_snap_;
    rhino_gumball_drag_style style_;
    rhino_gumball_menu_flags menu_;
    Preview& preview_;
    ON_wString prompt_;
    Drag_state state_;
};

class Whole_dragger final : public CRhinoGumballDragger {
public:
    Whole_dragger(CRhinoGumballDisplayConduit& conduit, std::span<const CRhinoObjRef> objects, Preview& preview)
        : CRhinoGumballDragger{conduit}, objects_{objects}, preview_{preview} {}

    auto OnMouseDown(CRhinoViewport& viewport, UINT keys, const ON_3dPoint& point, const ON_2iPoint* screen) -> void override {
        CRhinoGumballDragger::OnMouseDown(viewport, keys, point, screen);
        preview_.update(m_dc);
    }

    auto OnMouseMove(CRhinoViewport& viewport, UINT keys, const ON_3dPoint& point, const ON_2iPoint* screen) -> void override {
        CRhinoGumballDragger::OnMouseMove(viewport, keys, point, screen);
        preview_.update(m_dc);
    }

    auto DynamicDraw(CRhinoDisplayPipeline& pipeline, const ON_3dPoint& point) -> void override {
        values::contain([&] {
            CRhinoGumballDragger::DynamicDraw(pipeline, point);
            const auto& transform = object_transform(m_dc);
            const auto feedback = [&] {
                const auto object_of = [](const CRhinoObjRef& held) static { return values::borrowed(held.Object()); };
                std::ranges::for_each(objects_ | std::views::transform(object_of) | std::views::join,
                    [&](const CRhinoObject& object) { pipeline.DrawObject(&object, &transform); });
            };
            constexpr auto idle = [] static {};
            picked_handle(m_dc) && !transform.IsIdentity() ? feedback() : idle();
            preview_.draw(pipeline, m_dc);
        });
    }

private:
    std::span<const CRhinoObjRef> objects_;
    Preview& preview_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FRAMES]

auto encode(const CRhinoGumballFrame& frame) -> rhino_gumball_frame {
    return rhino_gumball_frame{
        .plane = values::plane_record(frame.m_plane), .scale_grip_distance = std::bit_cast<rhino_vector>(frame.m_scale_grip_distance), .scale_mode = frame.m_scale_mode, .reserved = 0U
    };
}

auto frame_of(const rhino_gumball_frame& requested, std::span<const rhino_vector> directions) -> std::expected<CRhinoGumballFrame, values::Rhino_error> {
    const auto vector_of = [](const rhino_vector& vector) { return std::bit_cast<ON_3dVector>(vector); };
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
    -> std::expected<rhino_gumball_frame, values::Rhino_error> {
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
    return special ? std::expected<rhino_gumball_frame, values::Rhino_error>{*special} : plane_for().and_then([&](const ON_Plane& plane) {
        CRhinoGumballFrame frame;
        return values::require(frame.SetFromPlane(plane), values::Rhino_error::invalid).transform([&] {
            set_scale(frame, objects, document.AbsoluteTolerance(), measure);
            return encode(frame);
        });
    });
}

auto objects_of(const CRhinoDoc& document, std::span<const rhino_uuid> ids) -> std::expected<std::vector<std::reference_wrapper<const CRhinoObject>>, values::Rhino_error> {
    return values::traverse(ids, [serial = document.RuntimeSerialNumber()](const rhino_uuid& id) { return values::object_of(rhino_object{.document = serial, .id = id}); });
}

// --- [APPEARANCE]

auto appearance_of(const rhino_gumball_appearance& requested, std::span<const rhino_vector> directions) -> std::expected<CRhinoGumballAppearance, values::Rhino_error> {
    return values::require(std::popcount(requested.extend_axes) <= 1 && std::bit_width(requested.cut_axes | requested.extend_axes) <= axes, values::Rhino_error::invalid)
        .and_then([&requested] { return values::flag_set_of(requested.controls); })
        .transform([&](rhino_gumball_control_flags stated) {
            const bool uvn = !directions.empty();
            const std::uint32_t shown = uvn ? stated & uvn_controls : stated;
            CRhinoGumballAppearance appearance;
            std::ranges::for_each(controls, [&](const auto& row) { appearance.*row.decoded = (shown & row.encoded) != 0U; });
            appearance.m_iCutAxis = static_cast<std::int8_t>(uvn ? 0U : requested.cut_axes);
            appearance.m_iExtendAxis = uvn || requested.extend_axes == 0U ? -1 : static_cast<std::int8_t>(std::countr_zero(requested.extend_axes));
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

auto end_of(Dragger& dragger, const gestures::Drag_result& answer, const CRhinoDoc& document, std::optional<ON_wString>& command)
    -> std::optional<std::expected<rhino_gumball_drag, values::Rhino_error>> {
    const GUMBALL_MODE mode = dragger.m_pick_result.m_gumball_mode;
    const auto again = [&] {
        dragger.repick(dragger.relocates());
        return std::nullopt;
    };
    const auto choose = [&] -> std::optional<std::expected<rhino_gumball_drag, values::Rhino_error>> {
        const auto chosen = dragger.choose(answer.view).transform([&](std::optional<ON_wString> label) { command = std::move(label); });
        return chosen ? std::nullopt : std::optional{std::unexpected{chosen.error()}};
    };
    const auto resting_frame = [&] -> rhino_gumball_drag {
        return rhino_gumball_drag{
            .frame = encode(dragger.BaseGumball().m_frame), .xform = std::bit_cast<rhino_xform>(dragger.PreTransform()), .mode = gb_mode_nothing, .direction = -1, .relocating = 0U, .reserved = 0U
        };
    };
    const bool typed = answer.number.has_value();
    const bool placed = typed ? dragger.place(*answer.number) : answer.transform.has_value();
    const auto enter = [&] -> std::optional<std::expected<rhino_gumball_drag, values::Rhino_error>> {
        const auto number = dragger.enter(document);
        return !number                              ? std::optional{std::unexpected{number.error()}}
               : *number && dragger.place(**number) ? std::optional{std::expected<rhino_gumball_drag, values::Rhino_error>{reading(dragger)}}
                                                    : again();
    };
    return answer.result == CRhinoGet::nothing           ? std::expected<rhino_gumball_drag, values::Rhino_error>{resting_frame()}
           : !typed && answer.result != CRhinoGet::point ? std::unexpected{gestures::refusal_of(answer.command)}
           : mode == gb_mode_menu                        ? choose()
           : mode == gb_mode_nothing                     ? again()
           : !placed                                     ? enter()
                                                         : std::expected<rhino_gumball_drag, values::Rhino_error>{reading(dragger)};
}

auto drag_gumball(CRhinoDoc& document, Preview& preview, std::optional<ON_wString>& command, Drag_options options, CRhinoGumballFrame frame,
    const std::vector<std::reference_wrapper<const CRhinoObject>>& objects)
    -> std::expected<rhino_gumball_drag, values::Rhino_error> {
    const ON::active_space space = objects.empty() ? document.ActiveSpace() : objects.front().get().Attributes().m_space;
    const auto shown = [&document, &options](CRhinoGumballDisplayConduit& conduit, const CRhinoGumball& base, std::invocable auto drag) {
        return values::require(conduit.SetBaseGumball(base) && (!options.pre_transform || conduit.SetPreTransform(*options.pre_transform)), values::Rhino_error::declined).and_then([&] {
            const boost::scope::scope_exit disabled{[&conduit, &document] noexcept {
                values::contain([&conduit] { conduit.Disable(); });
                values::contain([&document] { document.Redraw(); });
            }};
            conduit.EnableGumballDraw(true);
            conduit.Enable(document.RuntimeSerialNumber());
            return std::invoke(drag);
        });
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
            auto references = objects | std::views::transform([](const CRhinoObject& object) { return CRhinoObjRef{&object}; }) | std::ranges::to<std::vector>();
            return values::visit_enumerator(options.kind,
                values::Overloaded{
                    [&](magic_enum::enum_constant<rhino_gumball_drag_kind_stepped>) -> std::expected<rhino_gumball_drag, values::Rhino_error> {
                        Dragger dragger{base, std::move(references), options, preview};
                        return shown(dragger, base, [&] {
                            const auto step = [&] {
                                const auto serial = document.RuntimeSerialNumber();
                                const auto answer = gestures::Defined_drag::run(dragger, serial);
                                return answer ? end_of(dragger, *answer, document, command) : std::optional{std::unexpected{answer.error()}};
                            };
                            return gestures::settle(step);
                        });
                    },
                    [&](magic_enum::enum_constant<rhino_gumball_drag_kind_whole>) -> std::expected<rhino_gumball_drag, values::Rhino_error> {
                        CRhinoGumballDisplayConduit conduit{space};
                        return shown(conduit, base, [&] {
                            Whole_dragger getter{conduit, references, preview};
                            getter.SetDocument(document.RuntimeSerialNumber());
                            getter.SetCommandPrompt(options.prompt);
                            const CRhinoGet::result answer = getter.DragGumball();
                            return values::require(answer == CRhinoGet::point, gestures::refusal_of(getter.CommandResult()))
                                .and_then([&conduit] { return values::require(picked_handle(conduit), values::Rhino_error::declined); })
                                .transform([&conduit] { return reading(conduit); });
                        });
                    }
                });
        });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rhino_status rhino_gumball_frame_read(uint32_t document, const rhino_uuid* _Nullable objects, size_t object_count, const rhino_plane* _Nullable plane, rhino_gumball_frame* frame) noexcept {
    return values::boundary(values::borrowed(frame), [document, objects, object_count, plane] {
        return values::require_main_thread().and_then([document] { return values::document_of(document); }).and_then([objects, object_count, plane](const CRhinoDoc& held) {
            return values::build_from(std::bind_front(frame_for, std::cref(held)),
                values::elements_of(objects, object_count).and_then(std::bind_front(objects_of, std::cref(held))),
                values::decode_optional(values::borrowed(plane), values::plane_of));
        });
    });
}

extern "C" rhino_status rhino_gumball_drag_run(const rhino_gumball* gumball, rhino_gumball_drag* drag, rhino_rows command_text) noexcept {
    return values::boundary(
        values::borrowed(drag),
        [command_text](const rhino_gumball& requested) {
            Preview preview{requested.preview};
            std::optional<ON_wString> command;
            const auto options_of = [&requested](CRhinoGumballAppearance appearance, rhino_gumball_menu_flags menu, rhino_gumball_drag_kind kind,
                                        rhino_gumball_object_snap object_snap, rhino_gumball_drag_style style, std::optional<ON_Xform> pre_transform, ON_wString prompt) {
                const bool stepped = requested.move_step > 0.0 || requested.turn_step > 0.0 || requested.scale_step > 0.0 || requested.direction_count != 0U
                                     || menu != rhino_gumball_menu_flags_none || object_snap != rhino_gumball_object_snap_host || style != rhino_gumball_drag_style_host || requested.prefer_geometry;
                const std::array increments{requested.move_step, requested.turn_step, requested.scale_step};
                return values::require(std::ranges::all_of(increments, [](double step) static { return ON_IsValid(step) && step >= 0.0; }), values::Rhino_error::out_of_range)
                    .and_then([kind, stepped] { return values::require(kind != rhino_gumball_drag_kind_whole || !stepped, values::Rhino_error::invalid); })
                    .transform([&] {
                        return Drag_options{
                            .appearance = std::move(appearance),
                            .steps = {.move = requested.move_step, .turn = requested.turn_step, .scale = requested.scale_step, .prefer_geometry = requested.prefer_geometry},
                            .object_snap = object_snap,
                            .style = style,
                            .menu = menu,
                            .kind = kind,
                            .pre_transform = pre_transform,
                            .prompt = std::move(prompt)
                        };
                    });
            };
            return values::require_main_thread()
                .and_then([&requested] { return values::document_of(requested.document); })
                .and_then([&](CRhinoDoc& document) {
                    return values::elements_of(requested.directions, requested.direction_count).and_then([&](std::span<const rhino_vector> directions) {
                        const auto options = values::build_from(options_of,
                            appearance_of(requested.appearance, directions),
                            values::flag_set_of(requested.menu),
                            values::enumerator_of(requested.kind),
                            values::enumerator_of(requested.object_snap),
                            values::enumerator_of(requested.style),
                            values::decode_optional(values::borrowed(requested.pre_transform), [](const rhino_xform& raw) { return values::check(std::bit_cast<ON_Xform>(raw)); }),
                            values::terminated_text(requested.prompt));
                        return values::build_from(std::bind_front(drag_gumball, std::ref(document), std::ref(preview), std::ref(command)),
                            options,
                            frame_of(requested.frame, directions),
                            values::elements_of(requested.objects, requested.object_count).and_then(std::bind_front(objects_of, std::cref(document))));
                    });
                })
                .and_then([&preview](rhino_gumball_drag ended) { return preview.finished(ended); })
                .transform([&command_text, &command](const rhino_gumball_drag& ended) {
                    values::Text_rows units;
                    const auto row = command.transform([&units](const ON_wString& label) { return units.view(label); });
                    values::deliver(command_text, row ? std::span<const rhino_text>{&*row, 1U} : std::span<const rhino_text>{});
                    return ended;
                });
        },
        values::borrowed(gumball));
}

}

namespace rhino::interactive::gestures {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto Pane::from_gumball(const CRhinoGumballFrame& base, const CRhinoGumballFrame& frame, int scale_mode, GUMBALL_MODE mode) -> std::optional<Pane> {
    const bool turned = gumball::within(mode, gb_mode_rotatex, gb_mode_rotatez);
    const bool scaled = gumball::within(mode, gb_mode_scalex, gb_mode_scalezx);
    const auto stretch = [&] {
        const ON_3dVector& axis = base.Axis(gumball::axis_of(mode));
        ON_Xform xform;
        return CRhinoGumballFrame::GetXform(base, frame, scale_mode, xform) ? (xform * axis) * axis : ON_UNSET_VALUE;
    };
    const auto distance = [&] {
        const auto direction =
            gumball::within(mode, gb_mode_cutx, gb_mode_cutz) ? std::optional{base.Axis(gumball::axis_of(mode))} : gumball::uvn_direction(base, mode, frame.ActiveUvnExtraordinaryDirection());
        return direction.and_then([&](ON_3dVector axis) { return axis.Unitize() ? std::optional{(frame.Center() - base.Center()) * axis} : std::nullopt; }).value_or(ON_UNSET_VALUE);
    };
    const double value = scaled ? stretch() : mode > gb_mode_extrudez ? distance() : CRhinoGumballFrame::StatusValue(base, frame, scale_mode, mode);
    return ON_IsValid(value) ? std::optional{Pane{.value = turned ? ON_DegreesFromRadians(value) : value, .distance = !turned && !scaled, .drawn = false}} : std::nullopt;
}

}
