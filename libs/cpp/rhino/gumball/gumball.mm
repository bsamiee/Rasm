#include "rhino/gumball/gumball.h"

#include <magic_enum/magic_enum.hpp>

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
#include <vector>

#include "rhino/input/drags.hpp"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/runtime.h"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::gumball {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

using Objects = std::vector<std::reference_wrapper<const CRhinoObject>>;

using Directions = std::span<const RasmRhinoVector>;

using Ended = std::expected<RasmRhinoGumballDrag, Refusal>;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::size_t compass = gb_mode_uvn_extraordinary - gb_mode_uvn_east;

constexpr RasmRhinoGumballControlFlags uvn_controls = RasmRhinoGumballControlFlags{} | RasmRhinoGumballControlFlagBitsRelocate | RasmRhinoGumballControlFlagBitsMenu
                                                      | RasmRhinoGumballControlFlagBitsTranslateXY | RasmRhinoGumballControlFlagBitsTranslateYZ | RasmRhinoGumballControlFlagBitsTranslateZX;

// --- [TABLES] --------------------------------------------------------------------------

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

static_assert(controls.size() == magic_enum::enum_count<RasmRhinoGumballControlFlagBits, magic_enum::as_flags<>>());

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

// --- [SERVICES] ------------------------------------------------------------------------

// --- [MODES]

constexpr auto within(GUMBALL_MODE mode, GUMBALL_MODE first, GUMBALL_MODE last) -> bool { return mode >= first && mode <= last; }

constexpr auto axis_of(GUMBALL_MODE mode) -> int { return (mode - gb_mode_translatex) % 3; }

static_assert(axis_of(gb_mode_scaley) == 1 && axis_of(gb_mode_rotatez) == 2 && axis_of(gb_mode_extrudex) == 0 && axis_of(gb_mode_cutz) == 2);

// --- [PICKING]

auto context_at(const CRhinoViewport& viewport, const input::Pointer& pointer) -> std::optional<CRhinoPickContext> {
    CRhinoPickContext context;
    context.m_view = viewport.ParentView();
    context.m_pick_line = pointer.ray;
    return viewport.SetClippingRegionTransformation(ON_Round(pointer.screen.x), ON_Round(pointer.screen.y), context.m_pick_region) ? std::optional{context} : std::nullopt;
}

// --- [DRAGGING]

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
        if (channel == CSupportChannels::SC_DRAWOVERLAY && m_pick_result.m_gumball_mode == gb_mode_nothing) {
            BaseGumball().DrawStaticGumball(pipeline, hovered_);
            return true;
        }
        return CRhinoGumballDisplayConduit::ExecConduit(pipeline, channel, terminate);
    }

    auto on_draw(CRhinoDisplayPipeline&, const ON_3dPoint&, display::Clock::time_point) -> void override {}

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

    auto on_press(CRhinoGetPoint& getter, CRhinoViewport& viewport, const input::Pointer& pointer) -> void override {
        const std::optional<CRhinoPickContext> context = context_at(viewport, pointer);
        if (!context || !PickGumball(*context, &getter)) {
            m_pick_result.SetToDefaultPickResult();
            return;
        }
        const ON_3dPoint& center = BaseGumball().m_frame.Center();
        const bool snaps = CRhinoGumballAppearance::default_bSnappy || m_pick_result.m_gumball_mode == gb_mode_translatefree;
        input::apply(input::Settings{.base = center, .construction_points = {center}, .previews = previews_, .flags = flag_of(snaps, RasmRhinoDragFlagBitsObjectSnap) | RasmRhinoDragFlagBitsOrtho},
                     getter);
    }

    auto on_move(CRhinoViewport& viewport, const input::Pointer& pointer) -> std::optional<ON_Xform> override {
        if (m_pick_result.m_gumball_mode == gb_mode_nothing) {
            hover(viewport, pointer);
            return std::nullopt;
        }
        CheckShiftAndControlKeys();
        const bool placed = pointer.typed ? place(*pointer.typed) : UpdateGumball(pointer.point, pointer.ray);
        return placed ? std::optional{m_drag_settings.m_bRelocateGumball ? ON_Xform::IdentityTransformation : TotalTransform()} : std::nullopt;
    }

    // --- [PLACING]

    auto place(double number) -> bool {
        const GUMBALL_MODE mode = m_pick_result.m_gumball_mode;
        const int axis = axis_of(mode);
        CRhinoGumballFrame frame = BaseGumball().m_frame;
        if (within(mode, gb_mode_rotatex, gb_mode_rotatez)) {
            return frame.m_plane.Rotate(ON_RadiansFromDegrees(number), ON_3dVector{frame.Axis(axis)}, frame.Center()) && UpdateGumball(frame);
        }
        if (within(mode, gb_mode_scalex, gb_mode_scalez)) {
            return frame.SetScaleGripDistance(axis, number * frame.ScaleGripDistance(axis)) && UpdateGumball(frame);
        }
        ON_Line arrow;
        ON_3dVector along = ON_3dVector::ZeroVector;
        if (within(mode, gb_mode_translatex, gb_mode_translatez) || within(mode, gb_mode_extrudex, gb_mode_cutz)) {
            along = frame.Axis(axis);
        } else if (!frame.TryGetUvnExtraordinaryDirection(m_pick_result.m_uvn_extraordinary_index, along) && frame.TryGetUvnLine(mode, arrow)) {
            along = arrow.Direction();
        }
        return along.Unitize() && frame.Translate(number * along) && UpdateGumball(frame);
    }

    auto choose(CRhinoView* view) -> void {
        ON_2iPoint at{};
        const GUMBALL_POPUP_MENU_ITEM item = view != nullptr && BaseGumball().GetPopUpMenuPoint(view->ActiveViewport(), at)
                                                 ? CRhinoGumballPopUpMenu::ShowPopUpMenu(view->GetSafeHwnd(), at, gb_menu_relocate | gb_menu_reset)
                                                 : gb_menu_nothing;
        if (item == gb_menu_reset) {
            SetBaseGumball(start_);
        }
        m_pick_result.SetToDefaultPickResult();
        m_drag_settings.m_bRelocateGumball = item == gb_menu_relocate;
    }

private:
    // --- [HOVERING]

    auto hover(const CRhinoViewport& viewport, const input::Pointer& pointer) -> void {
        const std::optional<CRhinoPickContext> context = context_at(viewport, pointer);
        CRhinoGumballPickResult picked;
        if (!context || !BaseGumball().Pick(*context, picked)) {
            picked.SetToDefaultPickResult();
        }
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

auto encode(const CRhinoGumballFrame& frame) -> RasmRhinoGumballFrame {
    const ON_Plane& plane = frame.m_plane;
    return RasmRhinoGumballFrame{
        .plane =
            {
                .origin = std::bit_cast<RasmRhinoPoint>(plane.origin),
                .xaxis = std::bit_cast<RasmRhinoVector>(plane.xaxis),
                .yaxis = std::bit_cast<RasmRhinoVector>(plane.yaxis),
                .zaxis = std::bit_cast<RasmRhinoVector>(plane.zaxis),
                .equation = {plane.plane_equation.x, plane.plane_equation.y, plane.plane_equation.z, plane.plane_equation.d},
            },
        .scale_grip_distance = std::bit_cast<RasmRhinoVector>(frame.m_scale_grip_distance),
        .scale_mode = frame.m_scale_mode,
    };
}

auto frame_of(const RasmRhinoGumballFrame& requested, Directions directions) -> std::expected<CRhinoGumballFrame, Refusal> {
    const auto vector_of = [](const RasmRhinoVector& vector) { return std::bit_cast<ON_3dVector>(vector); };
    const ON_3dVector distance = vector_of(requested.scale_grip_distance);
    return require(requested.scale_mode >= 0 && requested.scale_mode <= 4 && distance.IsValid() && (directions.empty() || directions.size() >= compass), Refusal::Invalid)
        .and_then([&requested] { return plane_of(requested.plane); })
        .and_then([&](const ON_Plane& plane) -> std::expected<CRhinoGumballFrame, Refusal> {
            CRhinoGumballFrame frame;
            const bool set = frame.SetFromPlane(plane)
                             && (directions.empty()
                                 || (frame.SetUvnDirections(vector_of(directions[0]), vector_of(directions[1]), vector_of(directions[2]), vector_of(directions[3]), vector_of(directions[4]))
                                     && frame.SetUvnExtraordinaryDirections(simple_array_of(directions.subspan(compass), vector_of)) == (directions.size() > compass)));
            frame.m_scale_grip_distance = distance;
            frame.m_scale_mode = requested.scale_mode;
            return set ? std::expected<CRhinoGumballFrame, Refusal>{std::move(frame)} : std::unexpected{Refusal::Invalid};
        });
}

auto box_in(const ON_Plane& plane, const Objects& objects) -> ON_BoundingBox {
    ON_Xform to_plane;
    ON_BoundingBox box;
    if (to_plane.ChangeBasis(ON_Plane::World_xy, plane)) {
        for (const CRhinoObject& object : objects) {
            static_cast<void>(object.GetTightBoundingBox(box, true, &to_plane));
        }
    }
    return box;
}

template <typename Kind, typename... Tolerance>
auto set_scale_by(CRhinoGumballFrame& frame, const CRhinoObject& object, double tolerance, bool (CRhinoGumballFrame::*set)(const ON_Plane&, const Kind&, Tolerance...)) -> bool {
    const ON_Object* const held = std::derived_from<Kind, CRhinoObject> ? static_cast<const ON_Object*>(&object) : object.Geometry();
    const Kind* const kind = Kind::Cast(held);
    return kind != nullptr && (frame.*set)(ON_Plane{frame.m_plane}, *kind, static_cast<Tolerance>(tolerance)...);
}

auto set_scale(CRhinoGumballFrame& frame, const Objects& objects, double tolerance) -> void {
    const bool shaped = objects.size() == 1 && std::apply([&](auto... set) { return (... || set_scale_by(frame, objects.front(), tolerance, set)); }, scales);
    if (!shaped && !objects.empty()) {
        static_cast<void>(frame.SetScaleFromBoundingBox(ON_Plane{frame.m_plane}, box_in(frame.m_plane, objects)));
    }
}

auto frame_for(const CRhinoDoc& document, const Objects& objects, std::optional<ON_Plane> stated) -> std::expected<RasmRhinoGumballFrame, Refusal> {
    return (stated ? std::expected<ON_Plane, Refusal>{*stated} : require(!objects.empty(), Refusal::Invalid).and_then([&objects] {
               return check(objects.size() == 1 ? objects.front().get().ObjectFrame(ON_COMPONENT_INDEX::WholeObject, CRhinoObject::objectframe_standard)
                                                : ON_Plane{box_in(ON_Plane::World_xy, objects).Center(), ON_3dVector::XAxis, ON_3dVector::YAxis});
           }))
        .and_then([&](const ON_Plane& plane) -> std::expected<RasmRhinoGumballFrame, Refusal> {
            CRhinoGumballFrame frame;
            if (!frame.SetFromPlane(plane)) {
                return std::unexpected{Refusal::Invalid};
            }
            set_scale(frame, objects, document.AbsoluteTolerance());
            return encode(frame);
        });
}

// --- [APPEARANCE]

auto appearance_of(const RasmRhinoGumballAppearance& requested, Directions directions) -> std::expected<CRhinoGumballAppearance, Refusal> {
    return require(std::popcount(requested.extend_axes) <= 1, Refusal::Invalid)
        .and_then([&requested] { return flag_set_of<RasmRhinoGumballControlFlagBits>(requested.controls); })
        .transform([&](RasmRhinoGumballControlFlags stated) {
            const bool uvn = !directions.empty();
            CRhinoGumballAppearance appearance;
            for (const auto [bit, control] : std::views::zip(std::views::iota(0U), controls)) {
                appearance.*control = (((uvn ? stated & uvn_controls : stated) >> bit) & 1U) != 0U;
            }
            appearance.m_iCutAxis = static_cast<std::int8_t>(uvn ? 0U : requested.cut_axes);
            appearance.m_iExtendAxis = static_cast<std::int8_t>(uvn || requested.extend_axes == 0U ? -1 : std::countr_zero(requested.extend_axes));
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

auto objects_of(const CRhinoDoc& document, std::span<const RasmRhinoUuid> ids) -> std::expected<Objects, Refusal> {
    return decode_each(ids, [serial = document.RuntimeSerialNumber()](const RasmRhinoUuid& id) { return object_of(RasmRhinoObject{.document = serial, .id = id}); });
}

// --- [DRAGS]

auto end_of(Dragger& dragger, const CRhinoGetPoint& getter, CRhinoGet::result result) -> std::optional<Ended> {
    const CRhinoGumballPickResult& picked = dragger.m_pick_result;
    if (result == CRhinoGet::nothing) {
        return Ended{{.frame = encode(dragger.BaseGumball().m_frame), .xform = std::bit_cast<RasmRhinoXform>(ON_Xform::IdentityTransformation), .mode = gb_mode_nothing, .direction = -1}};
    }
    if (result == CRhinoGet::number && !dragger.place(getter.Number())) {
        dragger.m_pick_result.SetToDefaultPickResult();
        return std::nullopt;
    }
    if (picked.m_gumball_mode == gb_mode_nothing || (result != CRhinoGet::point && result != CRhinoGet::number)) {
        return Ended{std::unexpected{Refusal::Declined}};
    }
    if (picked.m_gumball_mode == gb_mode_menu) {
        dragger.choose(getter.View());
        return std::nullopt;
    }
    if (dragger.m_drag_settings.m_bRelocateGumball) {
        static_cast<void>(dragger.RelocateBaseGumball(dragger.Gumball().m_frame));
        return std::nullopt;
    }
    return Ended{{
        .frame = encode(dragger.Gumball().m_frame),
        .xform = std::bit_cast<RasmRhinoXform>(dragger.TotalTransform()),
        .mode = picked.m_gumball_mode,
        .direction = picked.IsUvnPick() ? picked.m_gumball_mode - gb_mode_uvn_east + std::max(picked.m_uvn_extraordinary_index, 0) : -1,
    }};
}

auto drag_gumball(CRhinoDoc& document, CRhinoGumballAppearance appearance, CRhinoGumballFrame frame, const Objects& objects) -> Ended {
    const CRhinoView* const view = document.ActiveView();
    const ON::active_space space = objects.empty() ? (view == nullptr ? ON::model_space : view->ActiveSpace()) : objects.front().get().Attributes().m_space;
    return require(!document.IsHeadless(), Refusal::Unsupported)
        .and_then([&objects, space] { return require(std::ranges::all_of(objects, [space](const CRhinoObject& object) { return object.Attributes().m_space == space; }), Refusal::Mismatched); })
        .and_then([&] {
            if (frame.m_scale_grip_distance.IsZero()) {
                set_scale(frame, objects, document.AbsoluteTolerance());
            }
            CRhinoGumball base{space};
            base.m_frame = std::move(frame);
            base.m_frame.m_iExtendAxis = appearance.m_iExtendAxis;
            base.m_appearance = std::move(appearance);
            Dragger dragger{std::move(base), objects | std::views::transform([](const CRhinoObject& object) { return CRhinoObjRef{&object}; }) | std::ranges::to<std::vector>()};
            dragger.Enable(document.RuntimeSerialNumber());
            std::optional<Ended> ended;
            while (!ended) {
                input::DefinedDrag getter{dragger, input::Settings{}};
                getter.SetDocument(document.RuntimeSerialNumber());
                getter.AcceptNothing();
                ended = end_of(dragger, getter, getter.GetPoint(nullptr, true));
            }
            dragger.Disable();
            document.Redraw();
            return *std::move(ended);
        });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus
rasm_rhino_gumball_frame_read(uint32_t document, const RasmRhinoUuid* _Nullable objects, size_t object_count, const RasmRhinoPlane* _Nullable plane, RasmRhinoGumballFrame* frame) noexcept {
    return status_of(document_of(document).and_then([objects, object_count, plane](const CRhinoDoc& held) {
        return build_from(std::bind_front(frame_for, std::cref(held)),
                          elements_of(objects, object_count).and_then([&held](std::span<const RasmRhinoUuid> ids) { return objects_of(held, ids); }),
                          plane == nullptr ? std::expected<std::optional<ON_Plane>, Refusal>{} : plane_of(*plane).transform([](const ON_Plane& decoded) { return std::optional{decoded}; }));
    }),
                     *frame);
}

extern "C" RasmRhinoStatus rasm_rhino_gumball_drag(uint32_t document,
                                                   const RasmRhinoGumballAppearance* appearance,
                                                   const RasmRhinoUuid* _Nullable objects,
                                                   size_t object_count,
                                                   const RasmRhinoVector* _Nullable directions,
                                                   size_t direction_count,
                                                   RasmRhinoGumballDrag* drag) noexcept {
    return status_of(document_of(document).and_then([=](CRhinoDoc& held) {
        const std::expected<Directions, Refusal> stated = elements_of(directions, direction_count);
        return build_from(std::bind_front(drag_gumball, std::ref(held)),
                          stated.and_then(std::bind_front(appearance_of, std::cref(*appearance))),
                          stated.and_then(std::bind_front(frame_of, std::cref(drag->frame))),
                          elements_of(objects, object_count).and_then([&held](std::span<const RasmRhinoUuid> ids) { return objects_of(held, ids); }));
    }),
                     *drag);
}

}
