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

using Objects = std::vector<std::reference_wrapper<const CRhinoObject>>;

using Directions = std::span<const rasm_rhino_vector>;

using Ended = std::expected<rasm_rhino_gumball_drag, Refusal>;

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

using Action = std::variant<Rotate_axis, Scale_axis, Translate_axis, Translate_uvn, Translate_extraordinary>;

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
    const bool held = mode != gb_mode_nothing && (result == CRhinoGet::point || result == CRhinoGet::number);
    return !placed                        ? Drag_outcome::reset_pick
           : result == CRhinoGet::nothing ? Drag_outcome::unchanged
           : !held                        ? Drag_outcome::declined
           : mode == gb_mode_menu         ? Drag_outcome::choose_menu
           : relocating                   ? Drag_outcome::relocate
                                          : Drag_outcome::transformed;
}

// --- [SERVICES] ------------------------------------------------------------------------

class Dragger final : public CRhinoGumballDisplayConduit, public input::Subject {
public:
    // --- [LIFETIME]

    Dragger(CRhinoGumball base, std::vector<CRhinoObjRef> previews)
        : CRhinoGumballDisplayConduit{base.ActiveSpace()}, start_{std::move(base)}, previews_{std::move(previews)} {
        SetBaseGumball(start_);
        EnableGumballDraw(true);
    }

    // --- [DRAWING]

    auto ExecConduit(CRhinoDisplayPipeline& pipeline, UINT channel, bool& terminate) -> bool override {
        return contain(false, [&] {
            const bool resting = channel == CSupportChannels::SC_DRAWOVERLAY && m_pick_result.m_gumball_mode == gb_mode_nothing;
            if (resting) {
                BaseGumball().DrawStaticGumball(pipeline, hovered_);
            }
            return resting || CRhinoGumballDisplayConduit::ExecConduit(pipeline, channel, terminate);
        });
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

    auto on_press(CRhinoGetXform& getter, CRhinoViewport& viewport, const input::Pointer& pointer) -> void override {
        if (input::context_at(viewport, pointer.screen).transform([this, &getter](const CRhinoPickContext& context) { return PickGumball(context, &getter); }).value_or(false)) {
            using magic_enum::bitwise_operators::operator|;
            const ON_3dPoint& center = BaseGumball().m_frame.Center();
            const bool snaps = CRhinoGumballAppearance::default_bSnappy || m_pick_result.m_gumball_mode == gb_mode_translatefree;
            input::apply(
                input::Settings{
                    .base = center,
                    .construction_points = {center},
                    .previews = previews_,
                    .flags = (snaps ? rasm_rhino_drag_flags_object_snap : rasm_rhino_drag_flags_none) | rasm_rhino_drag_flags_ortho,
                },
                getter);
        } else {
            m_pick_result.SetToDefaultPickResult();
        }
    }

    auto on_move(CRhinoViewport& viewport, const input::Pointer& pointer) -> std::optional<ON_Xform> override {
        const bool dragged = m_pick_result.m_gumball_mode != gb_mode_nothing;
        if (dragged) {
            CheckShiftAndControlKeys();
        } else {
            hover(viewport, pointer);
        }
        const bool placed = dragged && (pointer.typed ? place(*pointer.typed) : UpdateGumball(pointer.point, pointer.ray));
        return placed ? std::optional{m_drag_settings.m_bRelocateGumball ? ON_Xform::IdentityTransformation : TotalTransform()} : std::nullopt;
    }

    // --- [PLACING]

    auto place(double number) -> bool {
        CRhinoGumballFrame frame = BaseGumball().m_frame;
        const auto slide = [&frame, number](ON_3dVector along) { return along.Unitize() && frame.Translate(number * along); };
        return action_of(m_pick_result.m_gumball_mode, m_pick_result.m_uvn_extraordinary_index)
                   .transform([&](const Action& action) {
                       return action.visit(Overloaded{
                           [&](Rotate_axis axis) { return frame.m_plane.Rotate(ON_RadiansFromDegrees(number), ON_3dVector{frame.Axis(axis.axis)}, frame.Center()); },
                           [&](Scale_axis axis) { return frame.SetScaleGripDistance(axis.axis, number * frame.ScaleGripDistance(axis.axis)); },
                           [&](Translate_axis axis) { return slide(frame.Axis(axis.axis)); },
                           [&](Translate_uvn uvn) {
                               ON_Line arrow;
                               return frame.TryGetUvnLine(uvn.mode, arrow) && slide(arrow.Direction());
                           },
                           [&](Translate_extraordinary extraordinary) {
                               ON_3dVector spoke = ON_3dVector::ZeroVector;
                               return frame.TryGetUvnExtraordinaryDirection(extraordinary.index, spoke) && slide(spoke);
                           },
                       });
                   })
                   .value_or(false)
               && UpdateGumball(frame);
    }

    auto choose(std::optional<CRhinoView&> view) -> void {
        ON_2iPoint at{};
        const GUMBALL_POPUP_MENU_ITEM item =
            view && BaseGumball().GetPopUpMenuPoint(view->ActiveViewport(), at) ? CRhinoGumballPopUpMenu::ShowPopUpMenu(view->GetSafeHwnd(), at, gb_menu_relocate | gb_menu_reset) : gb_menu_nothing;
        if (item == gb_menu_reset) {
            SetBaseGumball(start_);
        }
        m_pick_result.SetToDefaultPickResult();
        m_drag_settings.m_bRelocateGumball = item == gb_menu_relocate;
    }

private:
    // --- [HOVERING]

    auto hover(const CRhinoViewport& viewport, const input::Pointer& pointer) -> void {
        const CRhinoGumballPickResult picked = input::context_at(viewport, pointer.screen)
                                                   .and_then([this](const CRhinoPickContext& context) {
                                                       CRhinoGumballPickResult found;
                                                       return BaseGumball().Pick(context, found) ? std::optional{found} : std::nullopt;
                                                   })
                                                   .value_or(CRhinoGumballPickResult{});
        const bool moved = picked.m_uvn_extraordinary_index != BaseGumball().m_frame.ActiveUvnExtraordinaryDirection();
        if (moved) {
            CRhinoGumball shown = BaseGumball();
            shown.m_frame.SetActiveUvnExtraordinaryDirection(picked.m_uvn_extraordinary_index);
            const CRhinoGumballDragSettings settings = m_drag_settings;
            SetBaseGumball(shown);
            m_drag_settings = settings;
        }
        if (CRhinoView* const view = viewport.ParentView(); (std::exchange(hovered_, picked.m_gumball_mode) != picked.m_gumball_mode || moved) && view != nullptr) {
            view->Redraw();
        }
    }

    // --- [STATE]

    CRhinoGumball start_;
    std::vector<CRhinoObjRef> previews_;
    GUMBALL_MODE hovered_{gb_mode_nothing};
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

auto frame_of(const rasm_rhino_gumball_frame& requested, Directions directions) -> std::expected<CRhinoGumballFrame, Refusal> {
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

auto box_in(const ON_Plane& plane, const Objects& objects) -> ON_BoundingBox {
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

auto set_scale(CRhinoGumballFrame& frame, const Objects& objects, double tolerance) -> void {
    if (frame.m_scale_grip_distance.IsZero() && !objects.empty()
        && (objects.size() > 1 || !std::apply([&](auto... set) { return (... || set_scale_by(frame, objects.front(), tolerance, set)); }, scales))) {
        frame.SetScaleFromBoundingBox(ON_Plane{frame.m_plane}, box_in(frame.m_plane, objects));
    }
}

auto frame_for(const CRhinoDoc& document, const Objects& objects, std::optional<ON_Plane> stated) -> std::expected<rasm_rhino_gumball_frame, Refusal> {
    return (stated ? std::expected<ON_Plane, Refusal>{*stated} : require(!objects.empty(), Refusal::invalid).and_then([&objects] {
               return check(objects.size() == 1 ? objects.front().get().ObjectFrame(ON_COMPONENT_INDEX::WholeObject, CRhinoObject::objectframe_standard)
                                                : ON_Plane{box_in(ON_Plane::World_xy, objects).Center(), ON_3dVector::XAxis, ON_3dVector::YAxis});
           }))
        .and_then([&](const ON_Plane& plane) {
            CRhinoGumballFrame frame;
            return require(frame.SetFromPlane(plane), Refusal::invalid).transform([&] {
                set_scale(frame, objects, document.AbsoluteTolerance());
                return encode(frame);
            });
        });
}

// --- [APPEARANCE]

auto appearance_of(const rasm_rhino_gumball_appearance& requested, Directions directions) -> std::expected<CRhinoGumballAppearance, Refusal> {
    return require(std::popcount(requested.extend_axes) <= 1 && std::bit_width(requested.cut_axes | requested.extend_axes) <= axes, Refusal::invalid)
        .and_then([&requested] { return flag_set_of(requested.controls); })
        .transform([&](rasm_rhino_gumball_control_flags stated) {
            const bool uvn = !directions.empty();
            const std::uint32_t shown = uvn ? stated & uvn_controls : stated;
            CRhinoGumballAppearance appearance;
            for (const auto [flag, control] : std::views::zip(control_flags, controls)) {
                appearance.*control = (shown & flag) != 0U;
            }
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

auto objects_of(const CRhinoDoc& document, std::span<const rasm_rhino_uuid> ids) -> std::expected<Objects, Refusal> {
    return decode_each(ids, [serial = document.RuntimeSerialNumber()](const rasm_rhino_uuid& id) { return object_of(rasm_rhino_object{.document = serial, .id = id}); });
}

// --- [DRAGS]

auto end_of(Dragger& dragger, const CRhinoGetPoint& getter, CRhinoGet::result result) -> std::optional<Ended> {
    const CRhinoGumballPickResult& picked = dragger.m_pick_result;
    const bool placed = result != CRhinoGet::number || dragger.place(getter.Number());
    const Drag_outcome outcome = outcome_of(result, picked.m_gumball_mode, placed, dragger.m_drag_settings.m_bRelocateGumball);
    switch (outcome) {
    case Drag_outcome::reset_pick:
        dragger.m_pick_result.SetToDefaultPickResult();
        return std::nullopt;
    case Drag_outcome::choose_menu:
        dragger.choose(borrowed(getter.View()));
        return std::nullopt;
    case Drag_outcome::relocate:
        dragger.RelocateBaseGumball(dragger.Gumball().m_frame);
        return std::nullopt;
    case Drag_outcome::declined:
        return Ended{std::unexpected{Refusal::declined}};
    case Drag_outcome::unchanged:
    case Drag_outcome::transformed: {
        const bool transformed = outcome == Drag_outcome::transformed;
        return Ended{rasm_rhino_gumball_drag{
            .frame = encode((transformed ? dragger.Gumball() : dragger.BaseGumball()).m_frame),
            .xform = std::bit_cast<rasm_rhino_xform>(transformed ? dragger.TotalTransform() : ON_Xform::IdentityTransformation),
            .mode = transformed ? picked.m_gumball_mode : gb_mode_nothing,
            .direction = transformed && picked.IsUvnPick() ? picked.m_gumball_mode - gb_mode_uvn_east + std::max(picked.m_uvn_extraordinary_index, 0) : -1,
        }};
    }
    }
    std::unreachable();
}

auto drag_gumball(CRhinoDoc& document, CRhinoGumballAppearance appearance, CRhinoGumballFrame frame, const Objects& objects) -> Ended {
    const ON::active_space space = objects.empty() ? document.ActiveSpace() : objects.front().get().Attributes().m_space;
    return require(!document.IsHeadless(), Refusal::unsupported)
        .and_then([&objects, space] { return require(std::ranges::all_of(objects, [space](const CRhinoObject& object) { return object.Attributes().m_space == space; }), Refusal::mismatched); })
        .and_then([&] {
            set_scale(frame, objects, document.AbsoluteTolerance());
            CRhinoGumball base{space};
            base.m_frame = std::move(frame);
            base.m_frame.m_iExtendAxis = appearance.m_iExtendAxis;
            base.m_appearance = std::move(appearance);
            Dragger dragger{std::move(base), objects | std::views::transform([](const CRhinoObject& object) { return CRhinoObjRef{&object}; }) | std::ranges::to<std::vector>()};
            const boost::scope::scope_exit disabled{[&dragger, &document] noexcept {
                contain([&dragger] { dragger.Disable(); });
                contain([&document] { document.Redraw(); });
            }};
            dragger.Enable(document.RuntimeSerialNumber());
            std::optional<Ended> ended;
            while (!ended) {
                input::Defined_drag getter{dragger};
                getter.SetDocument(document.RuntimeSerialNumber());
                getter.AcceptNothing();
                ended = end_of(dragger, getter, getter.GetPoint(nullptr, true));
            }
            return *std::move(ended);
        });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status
rasm_rhino_gumball_frame_read(uint32_t document, const rasm_rhino_uuid* _Nullable objects, size_t object_count, const rasm_rhino_plane* _Nullable plane, rasm_rhino_gumball_frame* frame) noexcept {
    return boundary(borrowed(frame), [document, objects, object_count, plane] {
        return document_of(document).and_then([objects, object_count, plane](const CRhinoDoc& held) {
            return build_from(
                std::bind_front(frame_for, std::cref(held)), elements_of(objects, object_count).and_then(std::bind_front(objects_of, std::cref(held))), decode_optional(borrowed(plane), plane_of));
        });
    });
}

extern "C" rasm_rhino_status rasm_rhino_gumball_drag_run(uint32_t document,
                                                         const rasm_rhino_gumball_appearance* appearance,
                                                         const rasm_rhino_uuid* _Nullable objects,
                                                         size_t object_count,
                                                         const rasm_rhino_vector* _Nullable directions,
                                                         size_t direction_count,
                                                         rasm_rhino_gumball_drag* drag) noexcept {
    const std::expected<rasm_rhino_gumball_frame, Refusal> initial = present(drag, Refusal::invalid).transform([](const rasm_rhino_gumball_drag& held) noexcept { return held.frame; });
    return boundary(borrowed(drag), [document, appearance, objects, object_count, directions, direction_count, initial] {
        return build_from(
            [document, objects, object_count, directions, direction_count](const rasm_rhino_gumball_appearance& shown, rasm_rhino_gumball_frame start) -> Ended {
                return document_of(document).and_then([&](CRhinoDoc& held) {
                    const std::expected<Directions, Refusal> stated = elements_of(directions, direction_count);
                    return build_from(std::bind_front(drag_gumball, std::ref(held)),
                                      stated.and_then(std::bind_front(appearance_of, std::cref(shown))),
                                      stated.and_then(std::bind_front(frame_of, std::cref(start))),
                                      elements_of(objects, object_count).and_then(std::bind_front(objects_of, std::cref(held))));
                });
            },
            present(appearance, Refusal::invalid),
            initial);
    });
}

}
