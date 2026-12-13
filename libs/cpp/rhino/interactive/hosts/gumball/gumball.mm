#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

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

#include "rhino/core/boundary.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/core/runtime.h"
#include "rhino/core/status.hpp"
#include "rhino/interactive/gestures/drags.hpp"
#include "rhino/interactive/scene/cache.hpp"

namespace rasm::rhino::gumball {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Drag_outcome : std::uint8_t {
    reset_pick,
    choose_menu,
    relocate,
    unchanged,
    transformed,
    declined,
};

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr int axes = gb_mode_translatexy - gb_mode_translatex;

constexpr std::size_t compass = gb_mode_uvn_extraordinary - gb_mode_uvn_east;

constexpr std::uint32_t uvn_controls = rasm_rhino_gumball_control_flags_relocate
                                       | rasm_rhino_gumball_control_flags_menu
                                       | rasm_rhino_gumball_control_flags_translate_xy
                                       | rasm_rhino_gumball_control_flags_translate_yz
                                       | rasm_rhino_gumball_control_flags_translate_zx;

constexpr std::array controls{
    &CRhinoGumballAppearance::m_bEnableRelocate,
    &CRhinoGumballAppearance::m_bEnableMenu,
    &CRhinoGumballAppearance::m_bEnableXTranslate,
    &CRhinoGumballAppearance::m_bEnableYTranslate,
    &CRhinoGumballAppearance::m_bEnableZTranslate,
    &CRhinoGumballAppearance::m_bEnableXYTranslate,
    &CRhinoGumballAppearance::m_bEnableYZTranslate,
    &CRhinoGumballAppearance::m_bEnableZXTranslate,
    &CRhinoGumballAppearance::m_bEnableXRotate,
    &CRhinoGumballAppearance::m_bEnableYRotate,
    &CRhinoGumballAppearance::m_bEnableZRotate,
    &CRhinoGumballAppearance::m_bEnableXScale,
    &CRhinoGumballAppearance::m_bEnableYScale,
    &CRhinoGumballAppearance::m_bEnableZScale,
    &CRhinoGumballAppearance::m_bEnableXExtrude,
    &CRhinoGumballAppearance::m_bEnableYExtrude,
    &CRhinoGumballAppearance::m_bEnableZExtrude,
};

constexpr auto control_flags = magic_enum::enum_values<rasm_rhino_gumball_control_flags, magic_enum::as_flags<>>() | std::views::drop(1);

static_assert(controls.size() == control_flags.size());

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
    &CRhinoGumballFrame::SetScaleFromMorphControlObject,
};

// --- [MODELS] --------------------------------------------------------------------------

struct Steps {
    double move;
    double turn;
};

struct Drag_options {
    CRhinoGumballAppearance appearance;
    Steps steps;
    rasm_rhino_gumball_menu menu;
};

struct Pick_origin {
    ON_2dPoint screen;
    unsigned int viewport;
};

struct Translate_plane {
    int first;
    int second;
};

struct Translate_free {};

struct Rotate_axis {
    int axis;
};

struct Scale_axis {
    int axis;
};

struct Translate_axis {
    int axis;
};

struct Translate_uvn {
    GUMBALL_MODE mode;
};

struct Translate_extraordinary {
    int index;
};

struct Action : std::variant<Rotate_axis, Scale_axis, Translate_axis, Translate_plane, Translate_free, Translate_uvn, Translate_extraordinary> {
    using variant::variant;
};

struct Action_range {
    Action (*make)(GUMBALL_MODE, int);
    GUMBALL_MODE first;
    GUMBALL_MODE last;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MODES]

constexpr auto within(GUMBALL_MODE mode, GUMBALL_MODE first, GUMBALL_MODE last) noexcept -> bool { return mode >= first && mode <= last; }

constexpr auto axis_of(GUMBALL_MODE mode) noexcept -> int { return (mode - gb_mode_translatex) % axes; }

static_assert(axis_of(gb_mode_scaley) == 1 && axis_of(gb_mode_rotatez) == 2 && axis_of(gb_mode_extrudex) == 0 && axis_of(gb_mode_cutz) == 2);

// --- [ACTIONS]

constexpr auto action_of(GUMBALL_MODE mode, int index) noexcept -> std::optional<Action> {
    constexpr std::array ranges{
        Action_range{.make = [](GUMBALL_MODE value, int) static -> Action { return Rotate_axis{axis_of(value)}; }, .first = gb_mode_rotatex, .last = gb_mode_rotatez},
        Action_range{.make = [](GUMBALL_MODE value, int) static -> Action { return Scale_axis{axis_of(value)}; }, .first = gb_mode_scalex, .last = gb_mode_scalez},
        Action_range{.make = [](GUMBALL_MODE value, int) static -> Action { return Translate_axis{axis_of(value)}; }, .first = gb_mode_translatex, .last = gb_mode_translatez},
        Action_range{
            .make = [](GUMBALL_MODE value, int) static -> Action {
                const int first = value - gb_mode_translatexy;
                return Translate_plane{.first = first, .second = (first + 1) % axes};
            },
            .first = gb_mode_translatexy,
            .last = gb_mode_translatezx,
        },
        Action_range{.make = [](GUMBALL_MODE, int) static -> Action { return Translate_free{}; }, .first = gb_mode_translatefree, .last = gb_mode_translatefree},
        Action_range{.make = [](GUMBALL_MODE value, int) static -> Action { return Translate_axis{axis_of(value)}; }, .first = gb_mode_extrudex, .last = gb_mode_cutz},
        Action_range{.make = [](GUMBALL_MODE value, int) static -> Action { return Translate_uvn{value}; }, .first = gb_mode_uvn_east, .last = gb_mode_uvn_normal},
        Action_range{
            .make = [](GUMBALL_MODE, int extraordinary) static -> Action { return Translate_extraordinary{extraordinary}; },
            .first = gb_mode_uvn_extraordinary,
            .last = gb_mode_uvn_extraordinary,
        },
    };
    const auto found = std::ranges::find_if(ranges, [mode](const Action_range& range) { return within(mode, range.first, range.last); });
    return found == ranges.end() ? std::nullopt : std::optional{found->make(mode, index)};
}

constexpr auto outcome_of(CRhinoGet::result result, GUMBALL_MODE mode, bool placed, bool relocating) noexcept -> Drag_outcome {
    const bool picked = result == CRhinoGet::point || result == CRhinoGet::number;
    return result == CRhinoGet::nothing                                          ? Drag_outcome::unchanged
           : !picked                                                             ? Drag_outcome::declined
           : mode == gb_mode_nothing || (result == CRhinoGet::number && !placed) ? Drag_outcome::reset_pick
           : mode == gb_mode_menu                                                ? Drag_outcome::choose_menu
           : !placed                                                             ? Drag_outcome::unchanged
           : relocating                                                          ? Drag_outcome::relocate
                                                                                 : Drag_outcome::transformed;
}

auto direction_of(const CRhinoGumballFrame& frame, Translate_uvn uvn) -> std::optional<ON_3dVector> {
    ON_Line arrow;
    return frame.TryGetUvnLine(uvn.mode, arrow) ? std::optional{arrow.Direction()} : std::nullopt;
}

auto direction_of(const CRhinoGumballFrame& frame, Translate_extraordinary extraordinary) -> std::optional<ON_3dVector> {
    ON_3dVector spoke = ON_3dVector::ZeroVector;
    return frame.TryGetUvnExtraordinaryDirection(extraordinary.index, spoke) ? std::optional{spoke} : std::nullopt;
}

constexpr auto step_for(const Action& action, Steps steps) noexcept -> double {
    return action.visit<double>(Overloaded{
        [](Scale_axis) static { return 0.0; },
        [steps](Rotate_axis) { return steps.turn; },
        [steps](const One_of<Translate_axis, Translate_plane, Translate_free, Translate_uvn, Translate_extraordinary> auto&) { return steps.move; },
    });
}

auto quantize(const CRhinoGumballFrame& base, const CRhinoGumballFrame& moved, const Action& action, double step) -> std::optional<CRhinoGumballFrame> {
    const auto displacement = moved.Center() - base.Center();
    auto slide = [&](std::span<const ON_3dVector> axes_to_snap) -> std::optional<CRhinoGumballFrame> {
        const auto delta = std::ranges::fold_left(axes_to_snap, std::optional{displacement}, [&](std::optional<ON_3dVector> result, ON_3dVector axis) {
            return result.and_then([&](ON_3dVector accepted) -> std::optional<ON_3dVector> {
                const bool usable = axis.Unitize();
                const double along = displacement * axis;
                return usable ? std::optional{accepted + (input::stepped(along, step) - along) * axis} : std::nullopt;
            });
        });
        return delta.and_then([&](const ON_3dVector& snapped) -> std::optional<CRhinoGumballFrame> {
            const ON_3dVector adjustment = snapped - displacement;
            CRhinoGumballFrame frame = moved;
            return (adjustment.IsZero() || frame.Translate(adjustment)) && frame.IsValid() ? std::optional{std::move(frame)} : std::nullopt;
        });
    };
    return action.visit(Overloaded{
        [&](Rotate_axis turn) -> std::optional<CRhinoGumballFrame> {
            const auto axis = ON_3dVector{base.Axis(turn.axis)};
            const auto prior = ON_3dVector{base.Axis((turn.axis + 1) % axes)};
            const auto next = ON_3dVector{moved.Axis((turn.axis + 1) % axes)};
            const double angle = input::signed_turn(prior, next, axis);
            CRhinoGumballFrame frame = moved;
            frame.m_plane = base.m_plane;
            return frame.m_plane.Rotate(input::stepped(angle, step), axis, base.Center()) && frame.IsValid() ? std::optional{std::move(frame)} : std::nullopt;
        },
        [](Scale_axis) -> std::optional<CRhinoGumballFrame> { return std::nullopt; },
        [&](Translate_axis axis) { return slide(std::array{ON_3dVector{base.Axis(axis.axis)}}); },
        [&](Translate_plane plane) { return slide(std::array{ON_3dVector{base.Axis(plane.first)}, ON_3dVector{base.Axis(plane.second)}}); },
        [&](Translate_free) { return slide(std::array{base.m_plane.xaxis, base.m_plane.yaxis, base.m_plane.zaxis}); },
        [&](Translate_uvn uvn) { return direction_of(base, uvn).and_then([&](ON_3dVector direction) { return slide(std::array{direction}); }); },
        [&](Translate_extraordinary spoke) { return direction_of(base, spoke).and_then([&](ON_3dVector direction) { return slide(std::array{direction}); }); },
    });
}

// --- [SERVICES] ------------------------------------------------------------------------

class Dragger final : public CRhinoGumballDisplayConduit, public input::Subject {
public:
    // --- [LIFETIME]

    Dragger(CRhinoGumball base, std::vector<CRhinoObjRef> previews, Steps steps, rasm_rhino_gumball_menu menu)
        : CRhinoGumballDisplayConduit{base.ActiveSpace()}, start_{std::move(base)}, previews_{std::move(previews)}, steps_{steps}, menu_{menu} {
        SetBaseGumball(start_);
        EnableGumballDraw(true);
    }

    // --- [DRAWING]

    auto ExecConduit(CRhinoDisplayPipeline& pipeline, UINT channel, bool& terminate) -> bool override {
        contain([&] {
            const bool resting = channel == CSupportChannels::SC_DRAWOVERLAY && m_pick_result.m_gumball_mode == gb_mode_nothing;
            resting ? BaseGumball().DrawStaticGumball(pipeline, hovered_) : static_cast<void>(CRhinoGumballDisplayConduit::ExecConduit(pipeline, channel, terminate));
        });
        return true;
    }

    auto on_draw(CRhinoDisplayPipeline&, const ON_3dPoint&, scene::Clock::time_point) -> void override {}

    auto prompt() const -> ON_wString override { return {}; }

    auto pane() const -> std::optional<input::Pane> override {
        const GUMBALL_MODE mode = m_pick_result.m_gumball_mode;
        const CRhinoGumballFrame& base = BaseGumball().m_frame;
        const CRhinoGumballFrame& frame = Gumball().m_frame;
        const double value = mode > gb_mode_extrudez ? base.Center().DistanceTo(frame.Center()) : CRhinoGumballFrame::StatusValue(base, frame, m_drag_settings.m_scale_mode, mode);
        const bool turned = within(mode, gb_mode_rotatex, gb_mode_rotatez);
        return ON_IsValid(value) ? std::optional{input::Pane{.value = turned ? ON_DegreesFromRadians(value) : value, .distance = !turned, .drawn = false}} : std::nullopt;
    }

    // --- [DRAGGING]

    auto on_press(input::Defined_drag& getter, CRhinoViewport& viewport, const input::Pointer& pointer) -> void override {
        const bool picked = input::context_at(viewport, pointer.screen).transform([this, &getter](const CRhinoPickContext& context) { return PickGumball(context, &getter); }).value_or(false);
        using magic_enum::bitwise_operators::operator|;
        const ON_3dPoint& center = BaseGumball().m_frame.Center();
        const bool snaps = CRhinoGumballAppearance::default_bSnappy || m_pick_result.m_gumball_mode == gb_mode_translatefree;
        const bool ready = picked
                           && getter
                                  .configure(input::Settings{
                                      .base = center,
                                      .construction_points = {center},
                                      .previews = previews_,
                                      .flags = (snaps ? rasm_rhino_drag_flags_object_snap : rasm_rhino_drag_flags_none) | rasm_rhino_drag_flags_ortho,
                                  })
                                  .has_value();
        origin_ = ready ? std::optional{Pick_origin{.screen = pointer.screen, .viewport = viewport.RuntimeSerialNumber()}} : std::nullopt;
        ready ? static_cast<void>(0) : m_pick_result.SetToDefaultPickResult();
    }

    auto on_move(CRhinoViewport& viewport, const input::Pointer& pointer) -> std::expected<std::optional<ON_Xform>, Refusal> override {
        const GUMBALL_MODE mode = m_pick_result.m_gumball_mode;
        const bool unchanged = origin_ && origin_->screen == pointer.screen && origin_->viewport == viewport.RuntimeSerialNumber() && !pointer.typed;
        const auto move = [&] {
            origin_.reset();
            CheckShiftAndControlKeys();
            m_drag_settings.m_bRelocateGumball = relocating_ || m_drag_settings.m_bRelocateGumball;
            const auto placed = pointer.typed ? require(place(*pointer.typed), Refusal::declined) : update(pointer);
            return placed.transform([&] { return std::optional{m_drag_settings.m_bRelocateGumball ? ON_Xform::IdentityTransformation : TotalTransform()}; });
        };
        mode == gb_mode_nothing ? hover(viewport, pointer) : static_cast<void>(0);
        return unchanged || mode == gb_mode_nothing || mode == gb_mode_menu ? std::optional<ON_Xform>{} : move();
    }

    // --- [PLACING]

    auto place(double number) -> bool {
        CRhinoGumballFrame frame = BaseGumball().m_frame;
        const auto slide = [&frame, number](ON_3dVector along) { return along.Unitize() && frame.Translate(number * along); };
        return ON_IsValid(number)
               && action_of(m_pick_result.m_gumball_mode, m_pick_result.m_uvn_extraordinary_index)
                      .transform([&](const Action& action) {
                          return action.visit(Overloaded{
                              [&](Rotate_axis axis) { return frame.m_plane.Rotate(ON_RadiansFromDegrees(number), ON_3dVector{frame.Axis(axis.axis)}, frame.Center()); },
                              [&](Scale_axis axis) { return frame.SetScaleGripDistance(axis.axis, number * frame.ScaleGripDistance(axis.axis)); },
                              [&](Translate_axis axis) { return slide(frame.Axis(axis.axis)); },
                              [&](Translate_plane) { return false; },
                              [&](Translate_free) { return false; },
                              [&](Translate_uvn uvn) { return direction_of(frame, uvn).transform(slide).value_or(false); },
                              [&](Translate_extraordinary spoke) { return direction_of(frame, spoke).transform(slide).value_or(false); },
                          });
                      })
                      .value_or(false)
               && UpdateGumball(frame);
    }

    auto choose(std::optional<CRhinoView&> view) -> void {
        ON_2iPoint at{};
        const GUMBALL_POPUP_MENU_ITEM item = view && menu_ != rasm_rhino_gumball_menu_none && BaseGumball().GetPopUpMenuPoint(view->ActiveViewport(), at)
                                                 ? CRhinoGumballPopUpMenu::ShowPopUpMenu(view->GetSafeHwnd(), at, std::to_underlying(menu_))
                                                 : gb_menu_nothing;
        switch (item) {
        case gb_menu_reset:
            SetBaseGumball(start_);
            break;
        case gb_menu_align_to_object:
            align(start_.m_frame.m_plane);
            break;
        case gb_menu_align_to_cplane:
            align(view->ActiveViewport().ConstructionPlane().m_plane);
            break;
        case gb_menu_align_to_world:
            align(ON_Plane::World_xy);
            break;
        case gb_menu_align_to_view: {
            ON_Plane camera;
            if (view->ActiveViewport().VP().GetCameraFrame(camera)) {
                align(camera);
            }
            break;
        }
        case gb_menu_snappyon:
        case gb_menu_snappyoff:
        case gb_menu_drag_ratio:
        case gb_menu_drag_ratio_popup:
        case gb_menu_autoreset:
            CRhinoGumballPopUpMenu::RespondToPopUpMenuItem(item);
            break;
        case gb_menu_relocate:
        case gb_menu_nothing:
        case gb_menu_autogumballon:
        case gb_menu_autogumballoff:
        case gb_menu_settingscmd:
        case gb_menu_enter:
        case gb_rotate_view_around_autogumball:
        case gb_extrude_merge_faces:
        case gb_menu_align_to_control_polygon:
        case gb_menu_everything:
            break;
        }
        m_pick_result.SetToDefaultPickResult();
        relocating_ = item == gb_menu_relocate;
        m_drag_settings.m_bRelocateGumball = relocating_;
    }

    auto relocate() -> bool {
        const bool moved = RelocateBaseGumball(Gumball().m_frame);
        m_pick_result.SetToDefaultPickResult();
        relocating_ = false;
        m_drag_settings.m_bRelocateGumball = false;
        return moved;
    }

private:
    auto update(const input::Pointer& pointer) -> std::expected<void, Refusal> {
        const auto action = action_of(m_pick_result.m_gumball_mode, m_pick_result.m_uvn_extraordinary_index);
        const double step = action.transform([&](const Action& active) { return step_for(active, steps_); }).value_or(0.0);
        const auto drag = [&] { return require(UpdateGumball(pointer.point, pointer.ray), Refusal::declined); };
        const auto snapped = [&] {
            const CRhinoGumballFrame prior = Gumball().m_frame;
            return drag().and_then([&] {
                const auto frame = quantize(BaseGumball().m_frame, Gumball().m_frame, *action, step);
                const bool placed = frame && UpdateGumball(*frame);
                placed ? static_cast<void>(0) : static_cast<void>(UpdateGumball(prior));
                return require(placed, Refusal::declined);
            });
        };
        return step > 0.0 ? snapped() : drag();
    }

    auto align(ON_Plane plane) -> void {
        const auto& base = BaseGumball().m_frame;
        plane.SetOrigin(base.Center());
        std::ranges::for_each(plane.IsValid() ? borrowed(&plane) : std::nullopt, [&](const ON_Plane& aligned) {
            CRhinoGumballFrame frame = base;
            frame.m_plane = aligned;
            RelocateBaseGumball(frame);
        });
    }

    // --- [HOVERING]

    auto hover(const CRhinoViewport& viewport, const input::Pointer& pointer) -> void {
        const CRhinoGumballPickResult picked = input::context_at(viewport, pointer.screen)
                                                   .and_then([this](const CRhinoPickContext& context) {
                                                       CRhinoGumballPickResult found;
                                                       return BaseGumball().Pick(context, found) ? std::optional{found} : std::nullopt;
                                                   })
                                                   .value_or(CRhinoGumballPickResult{});
        const bool moved = picked.m_uvn_extraordinary_index != BaseGumball().m_frame.ActiveUvnExtraordinaryDirection();
        std::ranges::for_each(moved ? std::optional{BaseGumball()} : std::nullopt, [&](CRhinoGumball shown) {
            shown.m_frame.SetActiveUvnExtraordinaryDirection(picked.m_uvn_extraordinary_index);
            const CRhinoGumballDragSettings settings = m_drag_settings;
            SetBaseGumball(shown);
            m_drag_settings = settings;
        });
        const bool changed = std::exchange(hovered_, picked.m_gumball_mode) != picked.m_gumball_mode;
        std::ranges::for_each(borrowed(changed || moved ? viewport.ParentView() : nullptr), [](CRhinoView& shown) { shown.Redraw(); });
    }

    // --- [STATE]

    CRhinoGumball start_;
    std::vector<CRhinoObjRef> previews_;
    Steps steps_;
    rasm_rhino_gumball_menu menu_;
    GUMBALL_MODE hovered_{gb_mode_nothing};
    std::optional<Pick_origin> origin_;
    bool relocating_{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FRAMES]

auto encode(const CRhinoGumballFrame& frame) -> rasm_rhino_gumball_frame {
    const ON_Plane& plane = frame.m_plane;
    return rasm_rhino_gumball_frame{
        .plane =
            {
                .origin = std::bit_cast<rasm_rhino_point>(plane.origin),
                .xaxis = std::bit_cast<rasm_rhino_vector>(plane.xaxis),
                .yaxis = std::bit_cast<rasm_rhino_vector>(plane.yaxis),
                .zaxis = std::bit_cast<rasm_rhino_vector>(plane.zaxis),
                .equation = {plane.plane_equation.x, plane.plane_equation.y, plane.plane_equation.z, plane.plane_equation.d},
            },
        .scale_grip_distance = std::bit_cast<rasm_rhino_vector>(frame.m_scale_grip_distance),
        .scale_mode = frame.m_scale_mode,
        .reserved = 0U,
    };
}

auto frame_of(const rasm_rhino_gumball_frame& requested, std::span<const rasm_rhino_vector> directions) -> std::expected<CRhinoGumballFrame, Refusal> {
    const auto vector_of = [](const rasm_rhino_vector& vector) { return std::bit_cast<ON_3dVector>(vector); };
    const ON_3dVector distance = vector_of(requested.scale_grip_distance);
    return require(requested.scale_mode >= 0 && requested.scale_mode <= 4 && distance.IsValid() && (directions.empty() || directions.size() >= compass), Refusal::invalid).and_then([&] {
        return build_from(
            [&](const ON_Plane& plane, const ON_SimpleArray<ON_3dVector>& spokes) {
                CRhinoGumballFrame frame;
                return require(frame.SetFromPlane(plane)
                                   && (directions.empty()
                                       || (frame.SetUvnDirections(vector_of(directions[0]), vector_of(directions[1]), vector_of(directions[2]), vector_of(directions[3]), vector_of(directions[4]))
                                           && frame.SetUvnExtraordinaryDirections(spokes) == (directions.size() > compass))),
                    Refusal::invalid)
                    .transform([&] {
                        frame.m_scale_grip_distance = distance;
                        frame.m_scale_mode = requested.scale_mode;
                        return std::move(frame);
                    });
            },
            plane_of(requested.plane),
            simple_array_of(directions | std::views::drop(compass), vector_of));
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

auto set_scale(CRhinoGumballFrame& frame, const std::vector<std::reference_wrapper<const CRhinoObject>>& objects, double tolerance) -> void {
    const bool needed = frame.m_scale_grip_distance.IsZero() && !objects.empty();
    const bool measured = needed && objects.size() == 1U && std::apply([&](auto... set) { return (... || set_scale_by(frame, objects.front(), tolerance, set)); }, scales);
    if (needed && !measured) {
        frame.SetScaleFromBoundingBox(ON_Plane{frame.m_plane}, box_in(frame.m_plane, objects));
    }
}

auto frame_for(const CRhinoDoc& document, const std::vector<std::reference_wrapper<const CRhinoObject>>& objects, std::optional<ON_Plane> stated) -> std::expected<rasm_rhino_gumball_frame, Refusal> {
    CRhinoGumballFrame seeded;
    const auto* const control = !stated && objects.size() == 1U ? CRhinoMorphControl::Cast(&objects.front().get()) : nullptr;
    const auto special =
        borrowed(control).and_then([&](const CRhinoMorphControl& held) { return seeded.SetFromMorphControlObject(held, document.AbsoluteTolerance()) ? std::optional{encode(seeded)} : std::nullopt; });
    return special ? std::expected<rasm_rhino_gumball_frame, Refusal>{*special}
                   : (stated ? std::expected<ON_Plane, Refusal>{*stated} : require(!objects.empty(), Refusal::invalid).and_then([&objects] {
                         return check(objects.size() == 1 ? objects.front().get().ObjectFrame(ON_COMPONENT_INDEX::WholeObject, CRhinoObject::objectframe_standard)
                                                          : ON_Plane{box_in(ON_Plane::World_xy, objects).Center(), ON_3dVector::XAxis, ON_3dVector::YAxis});
                     })).and_then([&](const ON_Plane& plane) {
                         CRhinoGumballFrame frame;
                         return require(frame.SetFromPlane(plane), Refusal::invalid).transform([&] {
                             set_scale(frame, objects, document.AbsoluteTolerance());
                             return encode(frame);
                         });
                     });
}

// --- [APPEARANCE]

auto appearance_of(const rasm_rhino_gumball_appearance& requested, std::span<const rasm_rhino_vector> directions) -> std::expected<CRhinoGumballAppearance, Refusal> {
    return require(std::popcount(requested.extend_axes) <= 1 && std::bit_width(requested.cut_axes | requested.extend_axes) <= axes, Refusal::invalid)
        .and_then([&requested] { return flag_set_of(requested.controls); })
        .transform([&](rasm_rhino_gumball_control_flags stated) {
            const bool uvn = !directions.empty();
            const std::uint32_t shown = uvn ? stated & uvn_controls : stated;
            CRhinoGumballAppearance appearance;
            std::ranges::for_each(std::views::zip(control_flags, controls), [&](const auto& row) {
                const auto [flag, control] = row;
                appearance.*control = (shown & flag) != 0U;
            });
            appearance.m_iCutAxis = static_cast<std::int8_t>(uvn ? 0U : requested.cut_axes);
            appearance.m_iExtendAxis = static_cast<std::int8_t>(std::bit_width(uvn ? 0U : requested.extend_axes) - 1);
            appearance.m_nEnableFreeTranslate = requested.free_translate;
            appearance.m_colors.m_xcolor = color_of(requested.x_axis_color);
            appearance.m_colors.m_ycolor = color_of(requested.y_axis_color);
            appearance.m_colors.m_zcolor = color_of(requested.z_axis_color);
            appearance.m_colors.m_menubuttoncolor = color_of(requested.menu_ball_color);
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

// --- [OBJECTS]

auto objects_of(const CRhinoDoc& document, std::span<const rasm_rhino_uuid> ids) -> std::expected<std::vector<std::reference_wrapper<const CRhinoObject>>, Refusal> {
    return decode_each(ids, [serial = document.RuntimeSerialNumber()](const rasm_rhino_uuid& id) { return object_of(rasm_rhino_object{.document = serial, .id = id}); });
}

// --- [DRAGS]

auto end_of(Dragger& dragger, const CRhinoGetPoint& getter, const input::Drag_result& answer) -> std::optional<std::expected<rasm_rhino_gumball_drag, Refusal>> {
    const CRhinoGumballPickResult& picked = dragger.m_pick_result;
    const auto placed = answer.result == CRhinoGet::number ? (dragger.place(getter.Number()) ? std::optional{dragger.TotalTransform()} : std::nullopt) : answer.transform;
    const Drag_outcome outcome = outcome_of(answer.result, picked.m_gumball_mode, placed.has_value(), dragger.m_drag_settings.m_bRelocateGumball);
    switch (outcome) {
    case Drag_outcome::reset_pick:
        dragger.m_pick_result.SetToDefaultPickResult();
        return std::nullopt;
    case Drag_outcome::choose_menu:
        dragger.choose(borrowed(getter.View()));
        return std::nullopt;
    case Drag_outcome::relocate:
        return dragger.relocate() ? std::nullopt : std::optional{std::expected<rasm_rhino_gumball_drag, Refusal>{std::unexpected{Refusal::failed}}};
    case Drag_outcome::declined:
        return std::expected<rasm_rhino_gumball_drag, Refusal>{std::unexpected{getter.CommandResult() == CRhinoCommand::failure ? Refusal::failed : Refusal::declined}};
    case Drag_outcome::unchanged:
    case Drag_outcome::transformed: {
        const bool transformed = outcome == Drag_outcome::transformed;
        return std::expected<rasm_rhino_gumball_drag, Refusal>{rasm_rhino_gumball_drag{
            .frame = encode((transformed ? dragger.Gumball() : dragger.BaseGumball()).m_frame),
            .xform = std::bit_cast<rasm_rhino_xform>(transformed ? *placed : ON_Xform::IdentityTransformation),
            .mode = transformed ? picked.m_gumball_mode : gb_mode_nothing,
            .direction = !transformed || !picked.IsUvnPick()                  ? -1
                         : picked.m_gumball_mode != gb_mode_uvn_extraordinary ? picked.m_gumball_mode - gb_mode_uvn_east
                         : picked.m_uvn_extraordinary_index >= 0              ? static_cast<int>(compass) + picked.m_uvn_extraordinary_index
                                                                              : -1,
        }};
    }
    }
    std::unreachable();
}

auto drag_gumball(CRhinoDoc& document, Drag_options options, CRhinoGumballFrame frame, const std::vector<std::reference_wrapper<const CRhinoObject>>& objects)
    -> std::expected<rasm_rhino_gumball_drag, Refusal> {
    const ON::active_space space = objects.empty() ? document.ActiveSpace() : objects.front().get().Attributes().m_space;
    return require(!document.IsHeadless(), Refusal::unsupported)
        .and_then([&objects, space] { return require(std::ranges::all_of(objects, [space](const CRhinoObject& object) { return object.Attributes().m_space == space; }), Refusal::mismatched); })
        .and_then([&] {
            set_scale(frame, objects, document.AbsoluteTolerance());
            CRhinoGumball base{space};
            base.m_frame = std::move(frame);
            base.m_frame.m_iExtendAxis = options.appearance.m_iExtendAxis;
            base.m_appearance = std::move(options.appearance);
            Dragger dragger{
                std::move(base), objects | std::views::transform([](const CRhinoObject& object) { return CRhinoObjRef{&object}; }) | std::ranges::to<std::vector>(), options.steps, options.menu};
            const boost::scope::scope_exit disabled{[&dragger, &document] noexcept {
                contain([&dragger] { dragger.Disable(); });
                contain([&document] { document.Redraw(); });
            }};
            dragger.Enable(document.RuntimeSerialNumber());
            std::optional<std::expected<rasm_rhino_gumball_drag, Refusal>> ended;
            const auto _ = std::ranges::find_if(std::views::iota(0U), [&](unsigned int) {
                input::Defined_drag getter{dragger};
                getter.SetDocument(document.RuntimeSerialNumber());
                getter.AcceptNothing();
                const auto answer = getter.get(scene::Clock::now);
                ended = answer ? end_of(dragger, getter, *answer) : std::optional{std::expected<rasm_rhino_gumball_drag, Refusal>{std::unexpected{answer.error()}}};
                return ended.has_value();
            });
            return *std::move(ended);
        });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_gumball_frame_read(
    uint32_t document, const rasm_rhino_uuid* _Nullable objects, size_t object_count, const rasm_rhino_plane* _Nullable plane, rasm_rhino_gumball_frame* frame) noexcept {
    return boundary(borrowed(frame), [document, objects, object_count, plane] {
        return document_of(document).and_then([objects, object_count, plane](const CRhinoDoc& held) {
            return build_from(
                std::bind_front(frame_for, std::cref(held)), elements_of(objects, object_count).and_then(std::bind_front(objects_of, std::cref(held))), decode_optional(borrowed(plane), plane_of));
        });
    });
}

extern "C" rasm_rhino_status rasm_rhino_gumball_drag_run(const rasm_rhino_gumball* spec, rasm_rhino_gumball_drag* drag) noexcept {
    return boundary(
        borrowed(drag),
        [](const rasm_rhino_gumball& requested) {
            const auto options_of = [&requested](CRhinoGumballAppearance appearance, rasm_rhino_gumball_menu menu) {
                return require(ON_IsValid(requested.move_step) && requested.move_step >= 0.0 && ON_IsValid(requested.turn_step) && requested.turn_step >= 0.0, Refusal::out_of_range).transform([&] {
                    return Drag_options{.appearance = std::move(appearance), .steps = {.move = requested.move_step, .turn = requested.turn_step}, .menu = menu};
                });
            };
            return document_of(requested.document).and_then([&](CRhinoDoc& document) {
                return elements_of(requested.directions, requested.direction_count).and_then([&](std::span<const rasm_rhino_vector> directions) {
                    const auto options = build_from(options_of, appearance_of(requested.appearance, directions), flag_set_of(requested.menu));
                    return build_from(std::bind_front(drag_gumball, std::ref(document)),
                        options,
                        frame_of(requested.frame, directions),
                        elements_of(requested.objects, requested.object_count).and_then(std::bind_front(objects_of, std::cref(document))));
                });
            });
        },
        borrowed(spec));
}

}
