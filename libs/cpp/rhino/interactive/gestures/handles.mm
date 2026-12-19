#include "rhino/interactive/gestures/handles.hpp"

#include <boost/scope/scope_exit.hpp>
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
#include <utility>
#include <variant>
#include <vector>

#include "rhino/interactive/gestures/constraints.hpp"
#include "rhino/interactive/gestures/solvers.hpp"
#include "rhino/interactive/gestures/transforms.hpp"
#include "rhino/interactive/gumball.h"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/buffers.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.h"
#include "rhino/values/host.hpp"
#include "rhino/viewport/displays.hpp"

namespace rhino::interactive::gumball {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

auto direction_at(const CRhinoGumballPickResult& picked) -> int {
    const bool spoke = picked.m_gumball_mode == gb_mode_uvn_extraordinary;
    return !picked.IsUvnPick() || (spoke && picked.m_uvn_extraordinary_index < 0) ? -1
           : spoke                                                                ? static_cast<int>(compass) + picked.m_uvn_extraordinary_index
                                                                                  : picked.m_gumball_mode - gb_mode_uvn_east;
}

auto object_transform(const CRhinoGumballDisplayConduit& conduit [[clang::lifetimebound]]) -> const ON_Xform& {
    return conduit.m_drag_settings.m_bRelocateGumball ? conduit.PreTransform() : conduit.TotalTransform();
}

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
        send(conduit, callback_.update, [&] { return reading(conduit); });
    }

    auto draw(CRhinoDisplayPipeline& pipeline, const CRhinoGumballDisplayConduit& conduit) -> void {
        send(conduit, callback_.draw, [&pipeline] -> CRhinoDisplayPipeline& { return pipeline; });
    }

    auto status() const noexcept -> std::expected<void, values::Rhino_error> { return status_; }

private:
    auto send(const CRhinoGumballDisplayConduit& conduit, auto callback, std::invocable auto argument) -> void {
        const auto invoke = [&] {
            auto&& value = std::invoke(argument);
            const auto outcome = values::outcome_of(callback(callback_.context, &value));
            return status_ && outcome.error_or(values::Rhino_error::declined) != values::Rhino_error::declined ? outcome : status_;
        };
        status_ = status_.and_then([&] { return callback != nullptr && picked_handle(conduit) ? invoke() : values::all(); });
    }

    rhino_gumball_preview callback_;
    std::expected<void, values::Rhino_error> status_;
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

    auto along() const [[clang::lifetimebound]] -> std::span<const ON_3dVector> { return std::span{directions}.first(count); }
};

struct Action : std::variant<Turn, Scale, Slide> {
    using variant::variant;

    auto accepts_number() const -> bool {
        return visit(values::Overloaded{[](values::One_of<Turn, Scale> auto) static { return true; }, [](const Slide& held) static { return held.count == 1U; }});
    }
};

struct Hovered {
    GUMBALL_MODE mode{gb_mode_nothing};
    unsigned int viewport{};

    auto operator==(const Hovered&) const -> bool = default;
};

struct Pressed {
    ON_2dPoint screen;
    std::optional<Action> action;
    unsigned int viewport;
    bool moved{};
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
    const auto along = [&frame](std::same_as<int> auto... held) { return std::optional<Action>{Slide{.directions = {frame.Axis(held)...}, .count = sizeof...(held)}}; };
    const auto uvn = [&] -> std::optional<Action> {
        ON_3dVector direction;
        ON_Line line;
        const bool spoke = mode == gb_mode_uvn_extraordinary;
        const bool found = spoke ? frame.TryGetUvnExtraordinaryDirection(picked.m_uvn_extraordinary_index, direction) : frame.TryGetUvnLine(mode, line);
        ON_3dVector unit = found ? (spoke ? direction : line.Direction()) : ON_3dVector::ZeroVector;
        return unit.Unitize() ? std::optional<Action>{Slide{.directions = {unit}, .count = 1U}} : std::nullopt;
    };
    return within(mode, gb_mode_rotatex, gb_mode_rotatez)                                                         ? std::optional<Action>{Turn{axis}}
           : within(mode, gb_mode_scalex, gb_mode_scalezx)                                                        ? std::optional<Action>{Scale{.axis = axis, .planar = mode >= gb_mode_scalexy}}
           : within(mode, gb_mode_translatex, gb_mode_translatez) || within(mode, gb_mode_extrudex, gb_mode_cutz) ? along(axis)
           : within(mode, gb_mode_translatexy, gb_mode_translatezx)                                               ? along(axis, (axis + 1) % axes)
           : mode == gb_mode_translatefree                                                                        ? along(0, 1, 2)
           : picked.IsUvnPick()                                                                                   ? uvn()
                                                                                                                  : std::nullopt;
}

auto quantize(const CRhinoGumballFrame& base, CRhinoGumballFrame frame, const Action& action, double step) -> std::optional<CRhinoGumballFrame> {
    const auto turn = [&](Turn active) {
        const int next = (active.axis + 1) % axes;
        const auto plane = gestures::stepped_turn(base.m_plane, base.Axis(active.axis), base.Axis(next), frame.Axis(next), step);
        std::ranges::for_each(plane, [&](const ON_Plane& rotated) { frame.m_plane = rotated; });
        return plane.has_value();
    };
    const auto scale = [&](Scale active) {
        const double start = base.ScaleGripDistance(active.axis);
        const double ratio = std::isnormal(start) ? frame.ScaleGripDistance(active.axis) / start : 0.0;
        const double target = 1.0 + gestures::stepped(ratio - 1.0, step);
        const auto adjust = [&](int axis) {
            const double current = frame.ScaleGripDistance(axis);
            return !std::islessgreater(current, base.ScaleGripDistance(axis)) || !std::isnormal(current) || frame.SetScaleGripDistance(axis, current * (target / ratio));
        };
        return std::isnormal(ratio) && std::isnormal(target) && std::signbit(target) == std::signbit(ratio) && std::ranges::all_of(std::views::indices(axes), adjust);
    };
    const auto translate = [&](const Slide& slide) {
        const ON_3dVector displacement = frame.Center() - base.Center();
        const auto correction = [&](const ON_3dVector& axis) {
            const double along = displacement * axis;
            return (gestures::stepped(along, step) - along) * axis;
        };
        const auto delta = std::ranges::fold_left(slide.along() | std::views::transform(correction), ON_3dVector::ZeroVector, std::plus{});
        return delta.IsZero() || frame.Translate(delta);
    };
    return action.visit(values::Overloaded{turn, scale, translate}) && frame.IsValid() ? std::optional{std::move(frame)} : std::nullopt;
}

// --- [DRAGGERS]

class Dragger final : public CRhinoGumballDisplayConduit, public gestures::Subject {
public:
    // --- [LIFETIME]

    Dragger(const CRhinoGumball& base, const std::vector<CRhinoObjRef>& objects, Steps steps, Preview& preview, const ON_wString& prompt)
        : CRhinoGumballDisplayConduit{base.ActiveSpace()}, start_{base}, objects_{objects}, steps_{steps}, preview_{preview}, prompt_{prompt} {}

    // --- [DRAWING]

    auto ExecConduit(CRhinoDisplayPipeline& pipeline, UINT channel, bool& terminate) -> bool override {
        return values::contain(true, [&] {
            const auto* const viewport = channel == CSupportChannels::SC_DRAWOVERLAY && GumballDrawIsEnabled() ? pipeline.GetRhinoVP() : nullptr;
            const auto mode = state_.visit(values::Overloaded{
                [&](const Hovered& hovered) { return viewport != nullptr && viewport->RuntimeSerialNumber() == hovered.viewport ? hovered.mode : gb_mode_nothing; },
                [](const Pressed&) static { return gb_mode_nothing; }
            });
            const auto highlighted = [&] {
                BaseGumball().DrawStaticGumball(pipeline, mode);
                return true;
            };
            return mode == gb_mode_nothing ? CRhinoGumballDisplayConduit::ExecConduit(pipeline, channel, terminate) : highlighted();
        });
    }

    auto on_draw(CRhinoDisplayPipeline& pipeline, const ON_3dPoint&, scene::Clock::time_point) -> void override { preview_.draw(pipeline, *this); }

    auto prompt() const -> ON_wString override { return prompt_; }

    auto pane() const -> std::optional<gestures::Pane> override { return selected() ? pane_of(BaseGumball().m_frame, Gumball().m_frame, m_drag_settings.m_scale_mode, m_pick_result) : std::nullopt; }

    // --- [DRAGGING]

    auto on_press(gestures::Defined_drag& getter, CRhinoViewport& viewport, const gestures::Pointer& pointer) -> void override {
        const auto context = sees(viewport) ? gestures::context_at(viewport, pointer.screen, pointer.ray) : std::nullopt;
        const auto configure = [&] {
            using magic_enum::bitwise_operators::operator|;
            modifiers();
            const ON_3dPoint& center = BaseGumball().m_frame.Center();
            const bool snaps =
                steps_.object_snap == rhino_gumball_object_snap_host ? snappy() || m_pick_result.m_gumball_mode == gb_mode_translatefree : steps_.object_snap == rhino_gumball_object_snap_on;
            return getter.configure(gestures::Settings{
                .constraint = configure_pick(),
                .base = center,
                .construction_points = {center},
                .previews = objects_,
                .flags = (snaps ? rhino_drag_flags_object_snap : rhino_drag_flags_none) | rhino_drag_flags_ortho
            });
        };
        const bool ready = context && PickGumball(*context, &getter) && configure();
        const auto action = ready ? action_of(BaseGumball().m_frame, m_pick_result) : std::nullopt;
        getter.AcceptNumber(action && action->accepts_number());
        state_ = ready ? decltype(state_){Pressed{.screen = pointer.screen, .action = action, .viewport = viewport.RuntimeSerialNumber()}} : repick();
        preview_.update(*this);
    }

    auto on_move(CRhinoViewport& viewport, const gestures::Pointer& pointer) -> std::expected<std::optional<gestures::Movement>, values::Rhino_error> override {
        const auto movement = [&] { return std::optional{gestures::Movement{.xform = object_transform(*this)}}; };
        const auto move = [&](const Pressed& pressed) {
            modifiers();
            const auto placed = pointer.typed ? values::require(place(*pointer.typed), values::Rhino_error::declined) : update(pointer, pressed);
            return placed.transform([&] {
                preview_.update(*this);
                return movement();
            });
        };
        const auto follow = [&](Pressed& pressed) -> std::expected<std::optional<gestures::Movement>, values::Rhino_error> {
            const bool here = pressed.viewport == viewport.RuntimeSerialNumber();
            pressed.moved = pressed.moved || (here && gestures::past_grip_threshold(pressed.screen, viewport, pointer));
            return !pressed.moved ? std::optional<gestures::Movement>{} : here ? move(pressed) : movement();
        };
        const auto rest = [&](Hovered& hovered) {
            hover(hovered, viewport, pointer);
            return std::nullopt;
        };
        return m_pick_result.m_gumball_mode == gb_mode_menu ? std::optional<gestures::Movement>{}
                                                            : state_.visit<std::expected<std::optional<gestures::Movement>, values::Rhino_error>>(values::Overloaded{rest, follow});
    }

    auto finish(const gestures::Drag_result& answer, const CRhinoDoc& document, std::optional<ON_wString>& command) -> std::optional<std::expected<rhino_gumball_drag, values::Rhino_error>>;

private:
    // --- [PLACING]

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
        const auto action = selected();
        return action && action->accepts_number() ? read(*action) : std::expected<std::optional<double>, values::Rhino_error>{};
    }

    auto place(double number) -> bool {
        CRhinoGumballFrame frame = BaseGumball().m_frame;
        const auto placed = [&](const Action& action) {
            return action.visit(values::Overloaded{
                [&](Turn turn) { return frame.m_plane.Rotate(ON_RadiansFromDegrees(number), ON_3dVector{frame.Axis(turn.axis)}, frame.Center()); },
                [&](Scale scale) { return resize(scale, number, frame); },
                [&](const Slide& slide) { return slide.count == 1U && frame.Translate(number * slide.directions.front()); }
            });
        };
        return ON_IsValid(number) && selected().transform(placed).value_or(false) && UpdateGumball(frame);
    }

    auto repick() -> Hovered {
        m_drag_settings.m_bRelocateGumball = relocating_;
        m_pick_result.SetToDefaultPickResult();
        return {};
    }

    auto choose(std::optional<CRhinoView&> view) -> std::expected<std::optional<ON_wString>, values::Rhino_error> {
        ON_2iPoint at{};
        const bool opened = view && steps_.menu != rhino_gumball_menu_flags_none && BaseGumball().GetPopUpMenuPoint(view->ActiveViewport(), at);
        const GUMBALL_POPUP_MENU_ITEM item = opened ? CRhinoGumballPopUpMenu::ShowPopUpMenu(view->GetSafeHwnd(), at, std::to_underlying(steps_.menu)) : gb_menu_nothing;
        const bool accepted = [&] {
            switch (item) {
            case gb_menu_nothing:
            case gb_menu_relocate:
            case gb_menu_enter:
                return true;
            case gb_menu_reset:
                return rebase(start_);
            case gb_menu_align_to_object:
                return align(start_.m_frame.m_plane);
            case gb_menu_align_to_cplane:
                return align(view->ActiveViewport().ConstructionPlane().m_plane);
            case gb_menu_align_to_world:
                return align(ON_Plane::World_xy);
            case gb_menu_align_to_view: {
                ON_Plane camera;
                return view->ActiveViewport().VP().GetCameraFrame(camera) && align(camera);
            }
            case gb_menu_snappyon:
            case gb_menu_snappyoff:
                steps_.style = item == gb_menu_snappyon ? rhino_gumball_drag_style_snappy : rhino_gumball_drag_style_smooth;
                return true;
            case gb_menu_autogumballon:
            case gb_menu_autogumballoff:
            case gb_menu_settingscmd:
            case gb_rotate_view_around_autogumball:
            case gb_menu_drag_ratio:
            case gb_menu_drag_ratio_popup:
            case gb_menu_autoreset:
            case gb_extrude_merge_faces:
            case gb_menu_align_to_control_polygon:
                return CRhinoGumballPopUpMenu::RespondToPopUpMenuItem(item);
            case gb_menu_everything:
                return false;
            }
            return false;
        }();
        return values::require(accepted, values::Rhino_error::declined).transform([&] -> std::optional<ON_wString> {
            relocating_ = item == gb_menu_relocate;
            state_ = repick();
            ON_wString label;
            return opened && CRhinoGumballPopUpMenu::GetCommandLineString(label) ? std::optional{std::move(label)} : std::nullopt;
        });
    }

    auto selected() const [[clang::lifetimebound]] -> std::optional<const Action&> {
        return state_.visit<std::optional<const Action&>>(
            values::Overloaded{[](const Hovered&) static { return std::nullopt; }, [](const Pressed& pressed) static { return std::optional<const Action&>{pressed.action}; }});
    }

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
        const bool applied =
            std::isnormal(factor) && (!rebased || (std::isnormal(fallback) && seeded.m_frame.SetScaleGripDistance(distances))) && frame.SetScaleGripDistance(settled) && (!rebased || rebase(seeded));
        m_drag_settings.m_scale_mode = applied ? mode : host_mode;
        return applied;
    }

    auto snappy() const -> bool { return steps_.style == rhino_gumball_drag_style_host ? CRhinoGumballAppearance::default_bSnappy : steps_.style == rhino_gumball_drag_style_snappy; }

    auto configure_pick() -> gestures::Constraint {
        const auto override_style = [&] {
            const bool mode = snappy();
            const ON_3dPoint point = m_pick_result.PickPoint(mode);
            const ON_Circle circle = m_pick_result.CircleConstraint(mode);
            m_pick_result.m_gsnap_off_pick_point = m_pick_result.m_gsnap_on_pick_point = point;
            m_pick_result.m_gsnap_off_circle_constraint = m_pick_result.m_gsnap_on_circle_constraint = circle;
            return m_pick_result.m_drag_constraint == 3 && circle.IsValid() ? gestures::Constraint{circle} : gestures::Constraint{};
        };
        return steps_.style == rhino_gumball_drag_style_host ? gestures::Constraint{} : override_style();
    }

    auto modifiers() -> void {
        m_drag_settings.m_bRelocateGumball = false;
        CheckShiftAndControlKeys();
        m_drag_settings.m_bRelocateGumball = relocating_ || m_drag_settings.m_bRelocateGumball;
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

    auto update(const gestures::Pointer& pointer, const Pressed& pressed) -> std::expected<void, values::Rhino_error> {
        return values::require(UpdateGumball(pointer.point, pointer.ray), values::Rhino_error::declined).and_then([&] {
            const auto frame = steps_.prefer_geometry && pointer.snap ? std::nullopt : pressed.action.and_then([this](const Action& action) {
                const double step = action.visit(values::Overloaded{[this](Scale) { return steps_.scale; }, [this](Turn) { return steps_.turn; }, [this](const Slide&) { return steps_.move; }});
                return step > 0.0 ? quantize(BaseGumball().m_frame, Gumball().m_frame, action, step) : std::nullopt;
            });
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

    auto hover(Hovered& current_hover, const CRhinoViewport& viewport, const gestures::Pointer& pointer) -> void {
        const auto pick_context = sees(viewport) ? gestures::context_at(viewport, pointer.screen, pointer.ray) : std::nullopt;
        CRhinoGumballPickResult picked;
        const bool found = pick_context && BaseGumball().Pick(*pick_context, picked);
        const unsigned int serial = viewport.RuntimeSerialNumber();
        const auto hovered = found && picked.m_gumball_mode != gb_mode_nothing ? Hovered{.mode = picked.m_gumball_mode, .viewport = serial} : Hovered{};
        const auto prior = std::exchange(current_hover, hovered);
        const int spoke = hovered.mode == gb_mode_uvn_extraordinary ? picked.m_uvn_extraordinary_index : -1;
        const auto turn = [&] {
            CRhinoGumball shown = BaseGumball();
            shown.m_frame.SetActiveUvnExtraordinaryDirection(spoke);
            return rebase(shown);
        };
        const bool turned = spoke != BaseGumball().m_frame.ActiveUvnExtraordinaryDirection() && turn();
        const auto parent_of = [](unsigned int id) static { return viewport::viewport_of(id).and_then([](const CRhinoViewport& view) static { return values::borrowed(view.ParentView()); }); };
        const auto former = prior.mode != gb_mode_nothing && prior.viewport != serial ? parent_of(prior.viewport) : std::nullopt;
        const auto candidate = prior != hovered || turned ? values::borrowed(viewport.ParentView()) : std::nullopt;
        const auto current = candidate.and_then([&](CRhinoView& view) { return former && &*former == &view ? std::nullopt : std::optional<CRhinoView&>{view}; });
        std::ranges::for_each(std::views::concat(former, current), [](CRhinoView& parent) static { parent.Redraw(); });
    }

    // --- [STATE]

    const CRhinoGumball& start_;
    const std::vector<CRhinoObjRef>& objects_;
    Steps steps_;
    Preview& preview_;
    const ON_wString& prompt_;
    std::variant<Hovered, Pressed> state_;
    bool relocating_{};
};

class Whole_dragger final : public CRhinoGumballDragger {
public:
    Whole_dragger(CRhinoGumballDisplayConduit& conduit, std::span<const CRhinoObjRef> objects, Preview& preview)
        : CRhinoGumballDragger{conduit}, objects_{objects}, preview_{preview} {}

    auto OnMouseDown(CRhinoViewport& viewport, UINT keys, const ON_3dPoint& point, const ON_2iPoint* screen) -> void override {
        values::contain([&] {
            CRhinoGumballDragger::OnMouseDown(viewport, keys, point, screen);
            preview_.update(m_dc);
        });
    }

    auto OnMouseMove(CRhinoViewport& viewport, UINT keys, const ON_3dPoint& point, const ON_2iPoint* screen) -> void override {
        values::contain([&] {
            CRhinoGumballDragger::OnMouseMove(viewport, keys, point, screen);
            preview_.update(m_dc);
        });
    }

    auto DynamicDraw(CRhinoDisplayPipeline& pipeline, const ON_3dPoint& point) -> void override {
        values::contain([&] {
            CRhinoGumballDragger::DynamicDraw(pipeline, point);
            const auto& transform = object_transform(m_dc);
            const auto previews = picked_handle(m_dc) && !transform.IsIdentity() ? objects_ : std::span<const CRhinoObjRef>{};
            const auto object_of = [](const CRhinoObjRef& held) static { return values::borrowed(held.Object()); };
            std::ranges::for_each(previews | std::views::transform(object_of) | std::views::join, [&](const CRhinoObject& object) { pipeline.DrawObject(&object, &transform); });
            preview_.draw(pipeline, m_dc);
        });
    }

private:
    std::span<const CRhinoObjRef> objects_;
    Preview& preview_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto Dragger::finish(const gestures::Drag_result& answer, const CRhinoDoc& document, std::optional<ON_wString>& command) -> std::optional<std::expected<rhino_gumball_drag, values::Rhino_error>> {
    const auto menu = [&] -> std::optional<std::expected<rhino_gumball_drag, values::Rhino_error>> {
        const auto chosen = choose(answer.view).transform([&](std::optional<ON_wString> label) { command = std::move(label); });
        return chosen ? std::nullopt : std::optional{std::unexpected{chosen.error()}};
    };
    const auto resting = [this] -> std::expected<rhino_gumball_drag, values::Rhino_error> {
        return rhino_gumball_drag{
            .frame = encode(BaseGumball().m_frame), .xform = std::bit_cast<rhino_xform>(PreTransform()), .mode = gb_mode_nothing, .direction = -1, .relocating = 0U, .reserved = 0U
        };
    };
    const auto again = [this] {
        state_ = repick();
        return std::nullopt;
    };
    const auto completed = [this] { return std::optional{std::expected<rhino_gumball_drag, values::Rhino_error>{reading(*this)}}; };
    const auto requested = [&] -> std::optional<std::expected<rhino_gumball_drag, values::Rhino_error>> {
        const auto number = enter(document);
        return !number ? std::optional{std::unexpected{number.error()}} : *number && place(**number) ? completed() : again();
    };
    const auto placed = [&] { return answer.number ? place(*answer.number) : answer.transform.has_value(); };
    return answer.result == CRhinoGet::nothing                   ? resting()
           : !answer.number && answer.result != CRhinoGet::point ? std::unexpected{gestures::refusal_of(answer.command)}
           : m_pick_result.m_gumball_mode == gb_mode_menu        ? menu()
           : m_pick_result.m_gumball_mode == gb_mode_nothing     ? again()
           : placed()                                            ? completed()
                                                                 : requested();
}

}

auto pane_of(const CRhinoGumballFrame& base, const CRhinoGumballFrame& frame, int scale_mode, const CRhinoGumballPickResult& pick) -> std::optional<gestures::Pane> {
    const auto status = [&] { return CRhinoGumballFrame::StatusValue(base, frame, scale_mode, pick.m_gumball_mode); };
    const auto measured = [](double value, bool distance) static { return ON_IsValid(value) ? std::optional{gestures::Pane{.value = value, .distance = distance, .drawn = false}} : std::nullopt; };
    const auto scale = [&](Scale active) {
        const ON_3dVector& axis = base.Axis(active.axis);
        ON_Xform transform;
        return CRhinoGumballFrame::GetXform(base, frame, scale_mode, transform) ? measured((transform * axis) * axis, false) : std::nullopt;
    };
    const auto turn = [&](Turn) {
        const double angle = status();
        return ON_IsValid(angle) ? measured(ON_DegreesFromRadians(angle), false) : std::nullopt;
    };
    const auto slide = [&](const Slide& motion) { return measured(motion.count == 1U ? (frame.Center() - base.Center()) * motion.directions.front() : status(), true); };
    return action_of(base, pick).and_then([&](const Action& action) { return action.visit(values::Overloaded{turn, scale, slide}); });
}

auto Drag_options::run(CRhinoDoc& document, const CRhinoGumball& base, std::vector<CRhinoObjRef> objects, rhino_rows command_text) const -> std::expected<rhino_gumball_drag, values::Rhino_error> {
    Preview feedback{preview};
    std::optional<ON_wString> command;
    const auto serial = document.RuntimeSerialNumber();
    const auto shown = [&](CRhinoGumballDisplayConduit& conduit, std::invocable auto drag) {
        return values::require(conduit.SetBaseGumball(base) && (!pre_transform || conduit.SetPreTransform(*pre_transform)), values::Rhino_error::declined).and_then([&] {
            const boost::scope::scope_exit disabled{[&conduit, &document] noexcept {
                values::contain([&conduit] { conduit.Disable(); });
                values::contain([&document] { document.Redraw(); });
            }};
            conduit.EnableGumballDraw(true);
            conduit.Enable(serial);
            return std::invoke(drag);
        });
    };
    const auto stepped = [&](Steps settings) {
        Dragger dragger{base, objects, settings, feedback, prompt};
        return shown(dragger, [&] {
            const auto step = [&] {
                const auto answer = gestures::Defined_drag::run(dragger, serial);
                return answer ? dragger.finish(*answer, document, command) : std::optional{std::unexpected{answer.error()}};
            };
            return gestures::settle(step);
        });
    };
    const auto whole = [&] {
        CRhinoGumballDisplayConduit conduit{base.ActiveSpace()};
        return shown(conduit, [&] {
            Whole_dragger getter{conduit, objects, feedback};
            getter.SetDocument(serial);
            getter.SetCommandPrompt(prompt);
            const CRhinoGet::result answer = getter.DragGumball();
            return values::require(answer == CRhinoGet::point, gestures::refusal_of(getter.CommandResult()))
                .and_then([&conduit] { return values::require(picked_handle(conduit), values::Rhino_error::declined); })
                .transform([&conduit] { return reading(conduit); });
        });
    };
    const auto outcome = steps ? stepped(*steps) : whole();
    return feedback.status().and_then([&outcome] { return outcome; }).transform([&](const rhino_gumball_drag& ended) {
        values::Text_rows units;
        const auto row = command.transform([&units](const ON_wString& label) { return units.view(label); });
        values::deliver(command_text, row);
        return ended;
    });
}

}
