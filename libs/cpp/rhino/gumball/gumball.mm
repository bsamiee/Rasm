#include "rhino/gumball/gumball.h"

#include <magic_enum/magic_enum.hpp>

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
#include <tuple>
#include <type_traits>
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

using Write = void (*)(CRhinoGumballAppearance& appearance, bool enabled);

using Scale = auto (*)(CRhinoGumballFrame& frame, const ON_Plane& plane, const CRhinoObject& object, double tolerance) -> std::optional<bool>;

// --- [MODELS] --------------------------------------------------------------------------

struct Control {
    RasmRhinoGumballControlFlagBits bit;
    Write write;
};

template <typename Value, typename Writer, typename Accepts>
struct Field {
    RasmRhinoGumballFieldFlagBits bit;
    Value RasmRhinoGumballAppearance::* member;
    Writer write;
    Accepts accepts;
};

// --- [TABLES] --------------------------------------------------------------------------

// --- [APPEARANCE]

template <bool CRhinoGumballAppearance::* Member>
constexpr Write enable = [](CRhinoGumballAppearance& appearance, bool enabled) { appearance.*Member = enabled; };

template <auto... Path>
constexpr auto assign = [](CRhinoGumballAppearance& appearance, const auto& value) { (appearance.*....*Path) = value; };

template <int CRhinoGumballSizes::* Size>
constexpr auto size_field(RasmRhinoGumballFieldFlagBits bit, std::int32_t RasmRhinoGumballAppearance::* member) {
    return Field{.bit = bit, .member = member, .write = assign<&CRhinoGumballAppearance::m_sizes, Size>, .accepts = [](std::int32_t pixels) { return pixels >= 0; }};
}

template <ON_Color CRhinoGumballColors::* Color>
constexpr auto color_field(RasmRhinoGumballFieldFlagBits bit, RasmRhinoColor RasmRhinoGumballAppearance::* member) {
    return Field{
        .bit = bit,
        .member = member,
        .write = [](CRhinoGumballAppearance& appearance, RasmRhinoColor color) { appearance.m_colors.*Color = color_of(color); },
        .accepts = [](RasmRhinoColor) { return true; },
    };
}

constexpr auto controls = std::to_array<Control>({
    {.bit = RasmRhinoGumballControlFlagBitsRelocate, .write = enable<&CRhinoGumballAppearance::m_bEnableRelocate>},
    {.bit = RasmRhinoGumballControlFlagBitsMenu, .write = enable<&CRhinoGumballAppearance::m_bEnableMenu>},
    {.bit = RasmRhinoGumballControlFlagBitsTranslateX, .write = enable<&CRhinoGumballAppearance::m_bEnableXTranslate>},
    {.bit = RasmRhinoGumballControlFlagBitsTranslateY, .write = enable<&CRhinoGumballAppearance::m_bEnableYTranslate>},
    {.bit = RasmRhinoGumballControlFlagBitsTranslateZ, .write = enable<&CRhinoGumballAppearance::m_bEnableZTranslate>},
    {.bit = RasmRhinoGumballControlFlagBitsTranslateXY, .write = enable<&CRhinoGumballAppearance::m_bEnableXYTranslate>},
    {.bit = RasmRhinoGumballControlFlagBitsTranslateYZ, .write = enable<&CRhinoGumballAppearance::m_bEnableYZTranslate>},
    {.bit = RasmRhinoGumballControlFlagBitsTranslateZX, .write = enable<&CRhinoGumballAppearance::m_bEnableZXTranslate>},
    {.bit = RasmRhinoGumballControlFlagBitsRotateX, .write = enable<&CRhinoGumballAppearance::m_bEnableXRotate>},
    {.bit = RasmRhinoGumballControlFlagBitsRotateY, .write = enable<&CRhinoGumballAppearance::m_bEnableYRotate>},
    {.bit = RasmRhinoGumballControlFlagBitsRotateZ, .write = enable<&CRhinoGumballAppearance::m_bEnableZRotate>},
    {.bit = RasmRhinoGumballControlFlagBitsScaleX, .write = enable<&CRhinoGumballAppearance::m_bEnableXScale>},
    {.bit = RasmRhinoGumballControlFlagBitsScaleY, .write = enable<&CRhinoGumballAppearance::m_bEnableYScale>},
    {.bit = RasmRhinoGumballControlFlagBitsScaleZ, .write = enable<&CRhinoGumballAppearance::m_bEnableZScale>},
    {.bit = RasmRhinoGumballControlFlagBitsExtrudeX, .write = enable<&CRhinoGumballAppearance::m_bEnableXExtrude>},
    {.bit = RasmRhinoGumballControlFlagBitsExtrudeY, .write = enable<&CRhinoGumballAppearance::m_bEnableYExtrude>},
    {.bit = RasmRhinoGumballControlFlagBitsExtrudeZ, .write = enable<&CRhinoGumballAppearance::m_bEnableZExtrude>},
    {.bit = RasmRhinoGumballControlFlagBitsUvn, .write = [](CRhinoGumballAppearance& appearance, bool enabled) { appearance.SetIsUvnGumball(enabled); }},
});

constexpr std::tuple fields{
    Field{
        .bit = RasmRhinoGumballFieldFlagBitsCutAxis,
        .member = &RasmRhinoGumballAppearance::cut_axis,
        .write = assign<&CRhinoGumballAppearance::m_iCutAxis>,
        .accepts = [](std::int8_t axes) { return axes >= 0 && axes <= 7; },
    },
    Field{
        .bit = RasmRhinoGumballFieldFlagBitsExtendAxis,
        .member = &RasmRhinoGumballAppearance::extend_axis,
        .write = assign<&CRhinoGumballAppearance::m_iExtendAxis>,
        .accepts = [](std::int8_t axis) { return axis >= -1 && axis <= 2; },
    },
    Field{
        .bit = RasmRhinoGumballFieldFlagBitsFreeTranslate,
        .member = &RasmRhinoGumballAppearance::free_translate,
        .write = assign<&CRhinoGumballAppearance::m_nEnableFreeTranslate>,
        .accepts = [](std::int32_t mode) { return mode >= 0 && mode <= 2; },
    },
    color_field<&CRhinoGumballColors::m_xcolor>(RasmRhinoGumballFieldFlagBitsXAxisColor, &RasmRhinoGumballAppearance::x_axis_color),
    color_field<&CRhinoGumballColors::m_ycolor>(RasmRhinoGumballFieldFlagBitsYAxisColor, &RasmRhinoGumballAppearance::y_axis_color),
    color_field<&CRhinoGumballColors::m_zcolor>(RasmRhinoGumballFieldFlagBitsZAxisColor, &RasmRhinoGumballAppearance::z_axis_color),
    color_field<&CRhinoGumballColors::m_menubuttoncolor>(RasmRhinoGumballFieldFlagBitsMenuBallColor, &RasmRhinoGumballAppearance::menu_ball_color),
    size_field<&CRhinoGumballSizes::m_gumball_radius>(RasmRhinoGumballFieldFlagBitsRadius, &RasmRhinoGumballAppearance::radius),
    size_field<&CRhinoGumballSizes::m_gumball_tip_length>(RasmRhinoGumballFieldFlagBitsTipLength, &RasmRhinoGumballAppearance::tip_length),
    size_field<&CRhinoGumballSizes::m_gumball_tip_width>(RasmRhinoGumballFieldFlagBitsTipWidth, &RasmRhinoGumballAppearance::tip_width),
    size_field<&CRhinoGumballSizes::m_gumball_tail_size>(RasmRhinoGumballFieldFlagBitsScaleHandleSize, &RasmRhinoGumballAppearance::scale_handle_size),
    size_field<&CRhinoGumballSizes::m_gumball_ptran_dist>(RasmRhinoGumballFieldFlagBitsPlaneLocation, &RasmRhinoGumballAppearance::plane_location),
    size_field<&CRhinoGumballSizes::m_gumball_ptran_size>(RasmRhinoGumballFieldFlagBitsPlaneSize, &RasmRhinoGumballAppearance::plane_size),
    size_field<&CRhinoGumballSizes::m_axis_thickness>(RasmRhinoGumballFieldFlagBitsAxisThickness, &RasmRhinoGumballAppearance::axis_thickness),
    size_field<&CRhinoGumballSizes::m_arc_thickness>(RasmRhinoGumballFieldFlagBitsArcThickness, &RasmRhinoGumballAppearance::arc_thickness),
    size_field<&CRhinoGumballSizes::m_menu_dist>(RasmRhinoGumballFieldFlagBitsMenuBallLocation, &RasmRhinoGumballAppearance::menu_ball_location),
    size_field<&CRhinoGumballSizes::m_menu_size>(RasmRhinoGumballFieldFlagBitsMenuBallSize, &RasmRhinoGumballAppearance::menu_ball_size),
    Field{
        .bit = RasmRhinoGumballFieldFlagBitsPlaneVisibilityAngle,
        .member = &RasmRhinoGumballAppearance::plane_visibility_angle,
        .write = assign<&CRhinoGumballAppearance::m_sizes, &CRhinoGumballSizes::m_gumball_ptran_angle>,
        .accepts = [](double degrees) { return degrees >= 0.0 && degrees <= 90.0; },
    },
    size_field<&CRhinoGumballSizes::m_extrude_ball_size>(RasmRhinoGumballFieldFlagBitsExtrudeBallSize, &RasmRhinoGumballAppearance::extrude_ball_size),
};

static_assert(
    std::cmp_equal(std::popcount(std::ranges::fold_left(controls, RasmRhinoGumballControlFlags{}, [](RasmRhinoGumballControlFlags held, const Control& control) { return held | control.bit; })),
                   magic_enum::enum_count<RasmRhinoGumballControlFlagBits, magic_enum::as_flags<>>()));

static_assert(std::cmp_equal(std::popcount(std::apply([](const auto&... field) { return (RasmRhinoGumballFieldFlags{} | ... | field.bit); }, fields)),
                             magic_enum::enum_count<RasmRhinoGumballFieldFlagBits, magic_enum::as_flags<>>()));

// --- [FRAMES]

template <typename Shape>
constexpr auto borrow(const Shape& shape) -> std::optional<const Shape&> {
    return shape;
}

template <typename Shape>
constexpr auto borrow(const Shape* _Nullable shape) -> std::optional<const Shape&> {
    return shape == nullptr ? std::nullopt : std::optional<const Shape&>{*shape};
}

template <typename Kind, auto Set>
constexpr Scale by_object = [](CRhinoGumballFrame& frame, const ON_Plane& plane, const CRhinoObject& object, double tolerance) -> std::optional<bool> {
    return borrow(Kind::Cast(&object)).transform([&frame, &plane, tolerance](const Kind& kind) { return (frame.*Set)(plane, kind, tolerance); });
};

template <typename Kind, auto Set, auto Read>
constexpr Scale by_shape = [](CRhinoGumballFrame& frame, const ON_Plane& plane, const CRhinoObject& object, double) -> std::optional<bool> {
    return borrow(Kind::Cast(&object)).and_then([](const Kind& kind) { return borrow(std::invoke(Read, kind)); }).transform([&frame, &plane](const auto& shape) { return (frame.*Set)(plane, shape); });
};

constexpr auto scales = std::to_array<Scale>({
    by_shape<CRhinoLight, &CRhinoGumballFrame::SetScaleFromLight, &CRhinoLight::Light>,
    by_shape<CRhinoHatch, &CRhinoGumballFrame::SetScaleFromHatch, &CRhinoHatch::Hatch>,
    by_shape<CRhinoCurveObject, &CRhinoGumballFrame::SetScaleFromCurve, &CRhinoCurveObject::Curve>,
    by_shape<CRhinoAnnotation, &CRhinoGumballFrame::SetScaleFromAnnotation, std::identity{}>,
    by_shape<CRhinoClippingPlaneObject, &CRhinoGumballFrame::SetScaleFromClippingPlane, &CRhinoClippingPlaneObject::PlaneSurface>,
    by_object<CRhinoBrepObject, &CRhinoGumballFrame::SetScaleFromBrepObject>,
    by_object<CRhinoSubDObject, &CRhinoGumballFrame::SetScaleFromSubDObject>,
    by_object<CRhinoExtrusionObject, &CRhinoGumballFrame::SetScaleFromExtrusionObject>,
    by_object<CRhinoMeshObject, &CRhinoGumballFrame::SetScaleFromMeshObject>,
    by_object<CRhinoMorphControl, &CRhinoGumballFrame::SetScaleFromMorphControlObject>,
});

// --- [SERVICES] ------------------------------------------------------------------------

class Dragger final : public CRhinoGumballDisplayConduit, public input::Subject {
public:
    // --- [LIFETIME]

    Dragger(const CRhinoGumball& base, std::vector<CRhinoObjRef> previews)
        : CRhinoGumballDisplayConduit{base.ActiveSpace()}, settings_{.base = base.m_frame.Center(), .construction_points = {base.m_frame.Center()}, .previews = std::move(previews)} {
        SetBaseGumball(base);
        EnableGumballDraw(true);
    }

    // --- [TRANSFORM]

    auto transform() const -> ON_Xform { return m_drag_settings.m_bRelocateGumball ? ON_Xform::IdentityTransformation : TotalTransform(); }

    // --- [DRAWING]

    auto ExecConduit(CRhinoDisplayPipeline& pipeline, UINT channel, bool& terminate) -> bool override {
        const bool held = m_pick_result.m_gumball_mode != gb_mode_nothing;
        if (channel == CSupportChannels::SC_CALCBOUNDINGBOX) {
            if (const CRhinoViewport* const viewport = pipeline.GetRhinoVP(); viewport != nullptr && m_pChannelAttrs != nullptr) {
                m_pChannelAttrs->m_BoundingBox.Union(BaseGumball().BoundingBox(*viewport));
                if (held) {
                    m_pChannelAttrs->m_BoundingBox.Union(Gumball().BoundingBox(*viewport));
                }
            }
            return true;
        }
        if (channel == CSupportChannels::SC_DRAWOVERLAY && !held) {
            BaseGumball().DrawStaticGumball(pipeline, hovered_.m_gumball_mode);
            return true;
        }
        return CRhinoGumballDisplayConduit::ExecConduit(pipeline, channel, terminate);
    }

    // --- [SUBJECT]

    auto on_press(CRhinoViewport& viewport, const input::Pointer& pointer) -> std::optional<const input::Settings&> override {
        if (!pick_at(viewport, pointer, [this](const CRhinoPickContext& context) { return PickGumball(context, nullptr); }) || m_pick_result.m_gumball_mode == gb_mode_nothing) {
            m_pick_result.SetToDefaultPickResult();
            return std::nullopt;
        }
        const int constraint = m_pick_result.m_drag_constraint;
        settings_.constraint = constraint == 1 || constraint == 2 ? input::Constraint{m_pick_result.m_line_constraint}
                               : constraint == 3                  ? input::Constraint{m_pick_result.CircleConstraint(CRhinoGumballAppearance::default_bSnappy)}
                               : constraint == 4                  ? input::Constraint{m_pick_result.m_plane_constraint}
                                                                  : input::Constraint{};
        settings_.flags = flag_of(CRhinoGumballAppearance::default_bSnappy || m_pick_result.m_gumball_mode == gb_mode_translatefree, RasmRhinoDragFlagBitsObjectSnap) | RasmRhinoDragFlagBitsOrtho;
        return settings_;
    }

    auto on_move(CRhinoViewport& viewport, const input::Pointer& pointer) -> std::optional<ON_Xform> override {
        if (m_pick_result.m_gumball_mode != gb_mode_nothing) {
            CheckShiftAndControlKeys();
            if (!UpdateGumball(pointer.point, pointer.ray)) {
                return std::nullopt;
            }
            UpdateRhinoStatusBar();
            return transform();
        }
        CRhinoGumballPickResult picked;
        if (!pick_at(viewport, pointer, [this, &picked](const CRhinoPickContext& context) { return BaseGumball().Pick(context, picked); })) {
            picked.SetToDefaultPickResult();
        }
        if (picked.m_gumball_mode == hovered_.m_gumball_mode && picked.m_uvn_extraordinary_index == hovered_.m_uvn_extraordinary_index) {
            return std::nullopt;
        }
        if (picked.m_uvn_extraordinary_index != hovered_.m_uvn_extraordinary_index) {
            CRhinoGumball shown = BaseGumball();
            shown.m_frame.SetActiveUvnExtraordinaryDirection(picked.m_uvn_extraordinary_index);
            SetBaseGumball(shown);
        }
        hovered_ = picked;
        if (CRhinoView* const view = viewport.ParentView(); view != nullptr) {
            view->Redraw();
        }
        return std::nullopt;
    }

    auto on_draw(CRhinoDisplayPipeline&, const ON_3dPoint&, display::Clock::time_point) -> void override {}

    auto pane() const -> std::optional<input::Pane> override { return std::nullopt; }

    auto prompt() const -> ON_wString override { return {}; }

private:
    // --- [PICKING]

    static auto pick_at(const CRhinoViewport& viewport, const input::Pointer& pointer, const std::predicate<const CRhinoPickContext&> auto& pick) -> bool {
        const auto pixel = [](double coordinate) { return static_cast<int>(std::lround(coordinate)); };
        CRhinoPickContext context;
        context.m_view = viewport.ParentView();
        context.m_pick_line = pointer.ray;
        return viewport.SetClippingRegionTransformation(pixel(pointer.screen.x), pixel(pointer.screen.y), context.m_pick_region) && pick(context);
    }

    // --- [STATE]

    input::Settings settings_;
    CRhinoGumballPickResult hovered_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [APPEARANCE]

auto appearance_of(const RasmRhinoGumballAppearance& requested) -> std::expected<CRhinoGumballAppearance, Refusal> {
    const RasmRhinoGumballControlFlags controlled = requested.shown | requested.hidden;
    const auto stated = [&requested](const auto& field) { return has_flag(requested.stated, field.bit); };
    return require((requested.shown & requested.hidden) == 0U && flag_set_of<RasmRhinoGumballControlFlagBits>(controlled) && flag_set_of<RasmRhinoGumballFieldFlagBits>(requested.stated)
                       && std::apply([&](const auto&... field) { return ((!stated(field) || field.accepts(requested.*field.member)) && ...); }, fields),
                   Refusal::Invalid)
        .transform([&] {
            CRhinoGumballAppearance appearance;
            for (const Control& control : controls | std::views::filter([controlled](const Control& row) { return has_flag(controlled, row.bit); })) {
                control.write(appearance, has_flag(requested.shown, control.bit));
            }
            std::apply([&](const auto&... field) { ((stated(field) ? field.write(appearance, requested.*field.member) : void()), ...); }, fields);
            return appearance;
        });
}

// --- [FRAMES]

auto encode(const CRhinoGumballFrame& frame) -> RasmRhinoGumballFrame {
    const ON_Plane& plane = frame.m_plane;
    std::array<ON_3dVector, std::extent_v<decltype(RasmRhinoGumballFrame::uvn)>> uvn{};
    frame.GetUvnDirections(uvn[0], uvn[1], uvn[2], uvn[3], uvn[4]);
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
        .uvn =
            {
                std::bit_cast<RasmRhinoVector>(uvn[0]),
                std::bit_cast<RasmRhinoVector>(uvn[1]),
                std::bit_cast<RasmRhinoVector>(uvn[2]),
                std::bit_cast<RasmRhinoVector>(uvn[3]),
                std::bit_cast<RasmRhinoVector>(uvn[4]),
            },
        .active_extraordinary = frame.ActiveUvnExtraordinaryDirection(),
        .scale_mode = frame.m_scale_mode,
    };
}

auto frame_of(const RasmRhinoGumballFrame& requested, std::span<const RasmRhinoVector> extraordinary) -> std::expected<CRhinoGumballFrame, Refusal> {
    const auto vector_of = [](const RasmRhinoVector& vector) { return std::bit_cast<ON_3dVector>(vector); };
    return require(requested.scale_mode >= 0 && requested.scale_mode <= 4 && vector_of(requested.scale_grip_distance).IsValid()
                       && (extraordinary.empty() || (requested.active_extraordinary >= -1 && std::cmp_less(requested.active_extraordinary, extraordinary.size()))),
                   Refusal::Invalid)
        .and_then([&requested] { return plane_of(requested.plane); })
        .and_then([&](const ON_Plane& plane) -> std::expected<CRhinoGumballFrame, Refusal> {
            CRhinoGumballFrame frame;
            const bool set =
                frame.SetFromPlane(plane)
                && (std::ranges::all_of(requested.uvn, [&vector_of](const RasmRhinoVector& direction) { return vector_of(direction).IsZero(); })
                    || frame.SetUvnDirections(vector_of(requested.uvn[0]), vector_of(requested.uvn[1]), vector_of(requested.uvn[2]), vector_of(requested.uvn[3]), vector_of(requested.uvn[4])))
                && (extraordinary.empty() || frame.SetUvnExtraordinaryDirections(simple_array_of(extraordinary, vector_of)));
            frame.m_scale_grip_distance = vector_of(requested.scale_grip_distance);
            frame.m_scale_mode = requested.scale_mode;
            frame.SetActiveUvnExtraordinaryDirection(extraordinary.empty() ? -1 : requested.active_extraordinary);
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

auto set_scale(CRhinoGumballFrame& frame, const Objects& objects, double tolerance) -> bool {
    const ON_Plane plane = frame.m_plane;
    if (objects.size() == 1) {
        for (const Scale scale : scales) {
            if (const std::optional<bool> set = scale(frame, plane, objects.front(), tolerance)) {
                return *set;
            }
        }
    }
    return objects.empty() || frame.SetScaleFromBoundingBox(plane, box_in(plane, objects));
}

auto frame_for(const CRhinoDoc& document, const Objects& objects, std::optional<ON_Plane> stated) -> std::expected<RasmRhinoGumballFrame, Refusal> {
    return (stated ? std::expected<ON_Plane, Refusal>{*stated} : require(!objects.empty(), Refusal::Invalid).and_then([&objects] {
               return check(objects.size() == 1 ? objects.front().get().ObjectFrame(ON_COMPONENT_INDEX::WholeObject, CRhinoObject::objectframe_standard)
                                                : ON_Plane{box_in(ON_Plane::World_xy, objects).Center(), ON_3dVector::XAxis, ON_3dVector::YAxis});
           }))
        .and_then([&document, &objects](const ON_Plane& plane) -> std::expected<RasmRhinoGumballFrame, Refusal> {
            CRhinoGumballFrame frame;
            return frame.SetFromPlane(plane) && set_scale(frame, objects, document.AbsoluteTolerance()) ? std::expected<RasmRhinoGumballFrame, Refusal>{encode(frame)}
                                                                                                        : std::unexpected{Refusal::Invalid};
        });
}

// --- [OBJECTS]

auto objects_of(const CRhinoDoc& document, std::span<const RasmRhinoUuid> ids) -> std::expected<Objects, Refusal> {
    return decode_each(ids, [serial = document.RuntimeSerialNumber()](const RasmRhinoUuid& id) { return object_of(RasmRhinoObject{.document = serial, .id = id}); });
}

// --- [DRAGS]

auto drag_gumball(CRhinoDoc& document, const CRhinoGumballAppearance& appearance, CRhinoGumballFrame frame, const Objects& objects) -> std::expected<RasmRhinoGumballDrag, Refusal> {
    const CRhinoView* const view = document.ActiveView();
    const ON::active_space space = objects.empty() ? (view == nullptr ? ON::model_space : view->ActiveSpace()) : objects.front().get().Attributes().m_space;
    return require(!document.IsHeadless(), Refusal::Unsupported)
        .and_then([&objects, space] { return require(std::ranges::all_of(objects, [space](const CRhinoObject& object) { return object.Attributes().m_space == space; }), Refusal::Mismatched); })
        .and_then([&] { return require(!frame.m_scale_grip_distance.IsZero() || set_scale(frame, objects, document.AbsoluteTolerance()), Refusal::Invalid); })
        .and_then([&] {
            CRhinoGumball base{space};
            base.m_frame = std::move(frame);
            base.m_frame.m_iExtendAxis = appearance.m_iExtendAxis;
            base.m_appearance = appearance;
            Dragger dragger{base, objects | std::views::transform([](const CRhinoObject& object) { return CRhinoObjRef{&object}; }) | std::ranges::to<std::vector>()};
            dragger.Enable(document.RuntimeSerialNumber());
            const bool dragged = [&dragger] {
                input::DefinedDrag getter{dragger, input::Settings{}};
                getter.AcceptNothing();
                return getter.GetPoint(nullptr, true) == CRhinoGet::point;
            }() && dragger.m_pick_result.m_gumball_mode != gb_mode_nothing;
            dragger.Disable();
            document.Redraw();
            return require(dragged, Refusal::Declined).transform([&dragger] {
                return RasmRhinoGumballDrag{.frame = encode(dragger.Gumball().m_frame), .xform = std::bit_cast<RasmRhinoXform>(dragger.transform()), .mode = dragger.m_pick_result.m_gumball_mode};
            });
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
                                                   const RasmRhinoVector* _Nullable extraordinary,
                                                   size_t extraordinary_count,
                                                   RasmRhinoGumballDrag* drag) noexcept {
    return status_of(document_of(document).and_then([appearance, objects, object_count, extraordinary, extraordinary_count, drag](CRhinoDoc& held) {
        return build_from(std::bind_front(drag_gumball, std::ref(held)),
                          appearance_of(*appearance),
                          elements_of(extraordinary, extraordinary_count).and_then([drag](std::span<const RasmRhinoVector> directions) { return frame_of(drag->frame, directions); }),
                          elements_of(objects, object_count).and_then([&held](std::span<const RasmRhinoUuid> ids) { return objects_of(held, ids); }));
    }),
                     *drag);
}

}
