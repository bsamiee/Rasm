#include "rhino/gumball/gumball.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstdint>
#include <expected>
#include <functional>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <type_traits>
#include <utility>
#include <variant>
#include <vector>

#include "rhino/input/parameters.hpp"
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

template <typename Value, typename Slot, typename Accepts>
struct Field {
    RasmRhinoGumballFieldFlagBits bit;
    Value RasmRhinoGumballAppearance::* member;
    Slot slot;
    Accepts accepts;
};

struct Drag {
    CRhinoGumballFrame frame;
    ON_Xform xform;
    GUMBALL_MODE mode;
};

// --- [TABLES] --------------------------------------------------------------------------

// --- [APPEARANCE]

template <bool CRhinoGumballAppearance::* Member>
constexpr Write enable = [](CRhinoGumballAppearance& appearance, bool enabled) { appearance.*Member = enabled; };

template <auto Member>
constexpr auto member = [](CRhinoGumballAppearance& appearance) -> auto& { return appearance.*Member; };

template <auto Group, auto Member>
constexpr auto nested_member = [](CRhinoGumballAppearance& appearance) -> auto& { return appearance.*Group.*Member; };

constexpr auto any = [](auto) { return true; };

constexpr auto nonnegative = [](std::int32_t size) { return size >= 0; };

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
        .slot = member<&CRhinoGumballAppearance::m_iCutAxis>,
        .accepts = [](std::int8_t axes) { return axes >= 0 && axes <= 7; },
    },
    Field{
        .bit = RasmRhinoGumballFieldFlagBitsExtendAxis,
        .member = &RasmRhinoGumballAppearance::extend_axis,
        .slot = member<&CRhinoGumballAppearance::m_iExtendAxis>,
        .accepts = [](std::int8_t axis) { return axis >= -1 && axis <= 2; },
    },
    Field{
        .bit = RasmRhinoGumballFieldFlagBitsFreeTranslate,
        .member = &RasmRhinoGumballAppearance::free_translate,
        .slot = member<&CRhinoGumballAppearance::m_nEnableFreeTranslate>,
        .accepts = [](std::int32_t mode) { return mode >= 0 && mode <= 2; },
    },
    Field{
        .bit = RasmRhinoGumballFieldFlagBitsXAxisColor,
        .member = &RasmRhinoGumballAppearance::x_axis_color,
        .slot = nested_member<&CRhinoGumballAppearance::m_colors, &CRhinoGumballColors::m_xcolor>,
        .accepts = any,
    },
    Field{
        .bit = RasmRhinoGumballFieldFlagBitsYAxisColor,
        .member = &RasmRhinoGumballAppearance::y_axis_color,
        .slot = nested_member<&CRhinoGumballAppearance::m_colors, &CRhinoGumballColors::m_ycolor>,
        .accepts = any,
    },
    Field{
        .bit = RasmRhinoGumballFieldFlagBitsZAxisColor,
        .member = &RasmRhinoGumballAppearance::z_axis_color,
        .slot = nested_member<&CRhinoGumballAppearance::m_colors, &CRhinoGumballColors::m_zcolor>,
        .accepts = any,
    },
    Field{
        .bit = RasmRhinoGumballFieldFlagBitsMenuBallColor,
        .member = &RasmRhinoGumballAppearance::menu_ball_color,
        .slot = nested_member<&CRhinoGumballAppearance::m_colors, &CRhinoGumballColors::m_menubuttoncolor>,
        .accepts = any,
    },
    Field{
        .bit = RasmRhinoGumballFieldFlagBitsRadius,
        .member = &RasmRhinoGumballAppearance::radius,
        .slot = nested_member<&CRhinoGumballAppearance::m_sizes, &CRhinoGumballSizes::m_gumball_radius>,
        .accepts = nonnegative,
    },
    Field{
        .bit = RasmRhinoGumballFieldFlagBitsTipLength,
        .member = &RasmRhinoGumballAppearance::tip_length,
        .slot = nested_member<&CRhinoGumballAppearance::m_sizes, &CRhinoGumballSizes::m_gumball_tip_length>,
        .accepts = nonnegative,
    },
    Field{
        .bit = RasmRhinoGumballFieldFlagBitsTipWidth,
        .member = &RasmRhinoGumballAppearance::tip_width,
        .slot = nested_member<&CRhinoGumballAppearance::m_sizes, &CRhinoGumballSizes::m_gumball_tip_width>,
        .accepts = nonnegative,
    },
    Field{
        .bit = RasmRhinoGumballFieldFlagBitsScaleHandleSize,
        .member = &RasmRhinoGumballAppearance::scale_handle_size,
        .slot = nested_member<&CRhinoGumballAppearance::m_sizes, &CRhinoGumballSizes::m_gumball_tail_size>,
        .accepts = nonnegative,
    },
    Field{
        .bit = RasmRhinoGumballFieldFlagBitsPlaneLocation,
        .member = &RasmRhinoGumballAppearance::plane_location,
        .slot = nested_member<&CRhinoGumballAppearance::m_sizes, &CRhinoGumballSizes::m_gumball_ptran_dist>,
        .accepts = nonnegative,
    },
    Field{
        .bit = RasmRhinoGumballFieldFlagBitsPlaneSize,
        .member = &RasmRhinoGumballAppearance::plane_size,
        .slot = nested_member<&CRhinoGumballAppearance::m_sizes, &CRhinoGumballSizes::m_gumball_ptran_size>,
        .accepts = nonnegative,
    },
    Field{
        .bit = RasmRhinoGumballFieldFlagBitsAxisThickness,
        .member = &RasmRhinoGumballAppearance::axis_thickness,
        .slot = nested_member<&CRhinoGumballAppearance::m_sizes, &CRhinoGumballSizes::m_axis_thickness>,
        .accepts = nonnegative,
    },
    Field{
        .bit = RasmRhinoGumballFieldFlagBitsArcThickness,
        .member = &RasmRhinoGumballAppearance::arc_thickness,
        .slot = nested_member<&CRhinoGumballAppearance::m_sizes, &CRhinoGumballSizes::m_arc_thickness>,
        .accepts = nonnegative,
    },
    Field{
        .bit = RasmRhinoGumballFieldFlagBitsMenuBallLocation,
        .member = &RasmRhinoGumballAppearance::menu_ball_location,
        .slot = nested_member<&CRhinoGumballAppearance::m_sizes, &CRhinoGumballSizes::m_menu_dist>,
        .accepts = nonnegative,
    },
    Field{
        .bit = RasmRhinoGumballFieldFlagBitsMenuBallSize,
        .member = &RasmRhinoGumballAppearance::menu_ball_size,
        .slot = nested_member<&CRhinoGumballAppearance::m_sizes, &CRhinoGumballSizes::m_menu_size>,
        .accepts = nonnegative,
    },
    Field{
        .bit = RasmRhinoGumballFieldFlagBitsPlaneVisibilityAngle,
        .member = &RasmRhinoGumballAppearance::plane_visibility_angle,
        .slot = nested_member<&CRhinoGumballAppearance::m_sizes, &CRhinoGumballSizes::m_gumball_ptran_angle>,
        .accepts = [](double degrees) { return std::isfinite(degrees) && degrees >= 0.0 && degrees <= 90.0; },
    },
    Field{
        .bit = RasmRhinoGumballFieldFlagBitsExtrudeBallSize,
        .member = &RasmRhinoGumballAppearance::extrude_ball_size,
        .slot = nested_member<&CRhinoGumballAppearance::m_sizes, &CRhinoGumballSizes::m_extrude_ball_size>,
        .accepts = nonnegative,
    },
};

constexpr RasmRhinoGumballControlFlags every_control =
    std::ranges::fold_left(controls, RasmRhinoGumballControlFlags{}, [](RasmRhinoGumballControlFlags held, const Control& control) { return held | control.bit; });

constexpr RasmRhinoGumballFieldFlags every_field = std::apply([](const auto&... field) { return (RasmRhinoGumballFieldFlags{} | ... | field.bit); }, fields);

static_assert(std::cmp_equal(std::popcount(every_control), controls.size()) && std::cmp_equal(std::popcount(every_field), std::tuple_size_v<decltype(fields)>));

// --- [FRAMES]

template <typename Kind, bool (CRhinoGumballFrame::*Set)(const ON_Plane&, const Kind&, double)>
constexpr Scale by_object = [](CRhinoGumballFrame& frame, const ON_Plane& plane, const CRhinoObject& object, double tolerance) -> std::optional<bool> {
    const Kind* const kind = Kind::Cast(&object);
    return kind == nullptr ? std::nullopt : std::optional{(frame.*Set)(plane, *kind, tolerance)};
};

template <typename Shape>
constexpr auto borrow(const Shape& shape) -> std::optional<const Shape&> {
    return shape;
}

template <typename Shape>
constexpr auto borrow(const Shape* _Nullable shape) -> std::optional<const Shape&> {
    return shape == nullptr ? std::nullopt : std::optional<const Shape&>{*shape};
}

template <typename Kind, typename Shape, bool (CRhinoGumballFrame::*Set)(const ON_Plane&, const Shape&), auto Read>
constexpr Scale by_shape = [](CRhinoGumballFrame& frame, const ON_Plane& plane, const CRhinoObject& object, double) -> std::optional<bool> {
    const Kind* const kind = Kind::Cast(&object);
    const std::optional<const Shape&> shape = kind == nullptr ? std::nullopt : borrow(std::invoke(Read, *kind));
    return shape.transform([&frame, &plane](const Shape& held) { return (frame.*Set)(plane, held); });
};

constexpr auto scales = std::to_array<Scale>({
    by_shape<CRhinoLight, ON_Light, &CRhinoGumballFrame::SetScaleFromLight, &CRhinoLight::Light>,
    by_shape<CRhinoHatch, ON_Hatch, &CRhinoGumballFrame::SetScaleFromHatch, &CRhinoHatch::Hatch>,
    by_shape<CRhinoCurveObject, ON_Curve, &CRhinoGumballFrame::SetScaleFromCurve, &CRhinoCurveObject::Curve>,
    by_shape<CRhinoAnnotation, CRhinoAnnotation, &CRhinoGumballFrame::SetScaleFromAnnotation, std::identity{}>,
    by_shape<CRhinoClippingPlaneObject, ON_PlaneSurface, &CRhinoGumballFrame::SetScaleFromClippingPlane, &CRhinoClippingPlaneObject::PlaneSurface>,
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
        : CRhinoGumballDisplayConduit{base.ActiveSpace()}, previews_{std::move(previews)} {
        SetBaseGumball(base);
        EnableGumballDraw(true);
    }

    // --- [ANSWERS]

    auto drag() const -> std::optional<Drag> {
        return m_pick_result.m_gumball_mode == gb_mode_nothing ? std::nullopt : std::optional{Drag{.frame = Gumball().m_frame, .xform = transform(), .mode = m_pick_result.m_gumball_mode}};
    }

    // --- [DRAWING]

    auto ExecConduit(CRhinoDisplayPipeline& pipeline, UINT channel, bool& terminate) -> bool override {
        const bool held = m_pick_result.m_gumball_mode != gb_mode_nothing;
        if (channel == CSupportChannels::SC_CALCBOUNDINGBOX) {
            if (const CRhinoViewport* const viewport = pipeline.GetRhinoVP(); viewport != nullptr && m_pChannelAttrs != nullptr) {
                ON_BoundingBox drawn = BaseGumball().BoundingBox(*viewport);
                if (held) {
                    drawn.Union(Gumball().BoundingBox(*viewport));
                }
                if (drawn.IsValid()) {
                    m_pChannelAttrs->m_BoundingBox.Union(drawn);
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

    auto on_press(CRhinoViewport& viewport, const input::Pointer& pointer) -> std::optional<std::reference_wrapper<const input::Settings>> override {
        m_pick_result.SetToDefaultPickResult();
        hovered_.SetToDefaultPickResult();
        const std::optional<CRhinoPickContext> context = context_of(viewport, pointer);
        if (!context || !PickGumball(*context, nullptr) || m_pick_result.m_gumball_mode == gb_mode_nothing) {
            m_pick_result.SetToDefaultPickResult();
            return std::nullopt;
        }
        const ON_3dPoint center = BaseGumball().m_frame.Center();
        settings_ = input::Settings{
            .constraint = constraint_of(m_pick_result),
            .base = center,
            .base_object = std::nullopt,
            .distance = std::nullopt,
            .snap_points = {},
            .construction_points = {center},
            .previews = previews_,
            .flags = flag_of(CRhinoGumballAppearance::default_bSnappy || m_pick_result.m_gumball_mode == gb_mode_translatefree, RasmRhinoDragFlagBitsObjectSnap) | RasmRhinoDragFlagBitsOrtho,
            .elevator = 0,
        };
        return std::cref(settings_);
    }

    auto on_move(CRhinoViewport& viewport, const input::Pointer& pointer) -> std::optional<ON_Xform> override {
        if (m_pick_result.m_gumball_mode == gb_mode_nothing) {
            hover(viewport, pointer);
            return std::nullopt;
        }
        CheckShiftAndControlKeys();
        if (!UpdateGumball(pointer.point, pointer.ray)) {
            return std::nullopt;
        }
        UpdateRhinoStatusBar();
        return transform();
    }

    auto on_draw(CRhinoDisplayPipeline&, const ON_3dPoint&, display::Clock::time_point) -> void override {}

    auto pane() const -> std::optional<input::Pane> override { return std::nullopt; }

    auto prompt() const -> ON_wString override { return {}; }

private:
    // --- [PICKING]

    static auto context_of(CRhinoViewport& viewport, const input::Pointer& pointer) -> std::optional<CRhinoPickContext> {
        const auto pixel = [](double coordinate) { return static_cast<int>(std::lround(coordinate)); };
        CRhinoPickContext context;
        context.m_view = viewport.ParentView();
        context.m_pick_style = CRhinoPickContext::point_pick;
        return viewport.SetClippingRegionTransformation(pixel(pointer.pixel.x), pixel(pointer.pixel.y), context.m_pick_region)
                       && viewport.VP().GetFrustumLine(pointer.pixel.x, pointer.pixel.y, context.m_pick_line)
                   ? std::optional{context}
                   : std::nullopt;
    }

    static auto constraint_of(const CRhinoGumballPickResult& picked) -> input::Constraint {
        return picked.m_drag_constraint == 1 || picked.m_drag_constraint == 2 ? input::Constraint{picked.m_line_constraint}
               : picked.m_drag_constraint == 3                                ? input::Constraint{picked.CircleConstraint(CRhinoGumballAppearance::default_bSnappy)}
               : picked.m_drag_constraint == 4                                ? input::Constraint{picked.m_plane_constraint}
                                                                              : input::Constraint{std::monostate{}};
    }

    auto hover(CRhinoViewport& viewport, const input::Pointer& pointer) -> void {
        CRhinoGumballPickResult picked;
        const std::optional<CRhinoPickContext> context = context_of(viewport, pointer);
        if (!context || !BaseGumball().Pick(*context, picked)) {
            picked.SetToDefaultPickResult();
        }
        if (picked.m_gumball_mode == hovered_.m_gumball_mode && picked.m_uvn_extraordinary_index == hovered_.m_uvn_extraordinary_index) {
            return;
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
    }

    // --- [TRANSFORM]

    auto transform() const -> ON_Xform { return m_drag_settings.m_bRelocateGumball ? ON_Xform::IdentityTransformation : TotalTransform(); }

    // --- [STATE]

    std::vector<CRhinoObjRef> previews_;
    input::Settings settings_{};
    CRhinoGumballPickResult hovered_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [APPEARANCE]

auto appearance_of(const RasmRhinoGumballAppearance& requested) -> std::expected<CRhinoGumballAppearance, Refusal> {
    const auto stated = [&requested](const auto& field) { return has_flag(requested.stated, field.bit); };
    return require((requested.shown & requested.hidden) == 0U && ((requested.shown | requested.hidden) & ~every_control) == 0U && (requested.stated & ~every_field) == 0U
                       && std::apply([&](const auto&... field) { return ((!stated(field) || field.accepts(requested.*field.member)) && ...); }, fields),
                   Refusal::Invalid)
        .transform([&requested, &stated] {
            const Overloaded sdk_value{[](RasmRhinoColor color) { return color_of(color); }, [](auto value) { return value; }};
            CRhinoGumballAppearance appearance;
            for (const Control& control : controls) {
                if (has_flag(requested.shown | requested.hidden, control.bit)) {
                    control.write(appearance, has_flag(requested.shown, control.bit));
                }
            }
            const auto assign = [&](const auto& field) {
                if (stated(field)) {
                    field.slot(appearance) = sdk_value(requested.*field.member);
                }
            };
            std::apply([&assign](const auto&... field) { (assign(field), ...); }, fields);
            return appearance;
        });
}

// --- [FRAMES]

auto encode(const ON_Plane& plane) -> RasmRhinoPlane {
    return RasmRhinoPlane{
        .origin = std::bit_cast<RasmRhinoPoint>(plane.origin),
        .xaxis = std::bit_cast<RasmRhinoVector>(plane.xaxis),
        .yaxis = std::bit_cast<RasmRhinoVector>(plane.yaxis),
        .zaxis = std::bit_cast<RasmRhinoVector>(plane.zaxis),
        .equation = {plane.plane_equation.x, plane.plane_equation.y, plane.plane_equation.z, plane.plane_equation.d},
    };
}

auto encode(const CRhinoGumballFrame& frame, const RasmRhinoGumballFrame& input) -> RasmRhinoGumballFrame {
    std::array<ON_3dVector, std::extent_v<decltype(RasmRhinoGumballFrame::uvn)>> uvn{};
    frame.GetUvnDirections(uvn[0], uvn[1], uvn[2], uvn[3], uvn[4]);
    return RasmRhinoGumballFrame{
        .plane = encode(frame.m_plane),
        .scale_grip_distance = std::bit_cast<RasmRhinoVector>(frame.m_scale_grip_distance),
        .uvn =
            {
                std::bit_cast<RasmRhinoVector>(uvn[0]),
                std::bit_cast<RasmRhinoVector>(uvn[1]),
                std::bit_cast<RasmRhinoVector>(uvn[2]),
                std::bit_cast<RasmRhinoVector>(uvn[3]),
                std::bit_cast<RasmRhinoVector>(uvn[4]),
            },
        .extraordinary = input.extraordinary,
        .extraordinary_count = input.extraordinary_count,
        .active_extraordinary = frame.ActiveUvnExtraordinaryDirection(),
        .scale_mode = frame.m_scale_mode,
    };
}

auto frame_of(const RasmRhinoGumballFrame& requested) -> std::expected<CRhinoGumballFrame, Refusal> {
    const auto vector_of = [](const RasmRhinoVector& vector) { return std::bit_cast<ON_3dVector>(vector); };
    return build_from([](const ON_Plane& plane, std::span<const RasmRhinoVector> extraordinary) { return std::pair{plane, extraordinary}; },
                      plane_of(requested.plane),
                      elements_of(requested.extraordinary, requested.extraordinary_count))
        .and_then([&requested, &vector_of](const std::pair<ON_Plane, std::span<const RasmRhinoVector>>& decoded) {
            const auto& [plane, extraordinary] = decoded;
            const bool cardinal = std::ranges::any_of(requested.uvn, [&vector_of](const RasmRhinoVector& direction) { return !vector_of(direction).IsZero(); });
            return require(requested.scale_mode >= 0 && requested.scale_mode <= 4 && vector_of(requested.scale_grip_distance).IsValid()
                               && (extraordinary.empty() || (requested.active_extraordinary >= -1 && std::cmp_less(requested.active_extraordinary, extraordinary.size()))),
                           Refusal::Invalid)
                .and_then([&] -> std::expected<CRhinoGumballFrame, Refusal> {
                    CRhinoGumballFrame frame;
                    const bool set =
                        frame.SetFromPlane(plane)
                        && (!cardinal
                            || frame.SetUvnDirections(vector_of(requested.uvn[0]), vector_of(requested.uvn[1]), vector_of(requested.uvn[2]), vector_of(requested.uvn[3]), vector_of(requested.uvn[4])))
                        && (extraordinary.empty() || frame.SetUvnExtraordinaryDirections(simple_array_of(extraordinary, vector_of)));
                    frame.m_scale_grip_distance = vector_of(requested.scale_grip_distance);
                    frame.m_scale_mode = requested.scale_mode;
                    frame.SetActiveUvnExtraordinaryDirection(extraordinary.empty() ? -1 : requested.active_extraordinary);
                    return set ? std::expected<CRhinoGumballFrame, Refusal>{std::move(frame)} : std::unexpected{Refusal::Invalid};
                });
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

auto set_scale(CRhinoGumballFrame& frame, const ON_Plane& plane, const Objects& objects, double tolerance) -> bool {
    if (objects.size() == 1) {
        for (const Scale scale : scales) {
            if (const std::optional<bool> set = scale(frame, plane, objects.front(), tolerance)) {
                return *set;
            }
        }
    }
    return frame.SetScaleFromBoundingBox(plane, box_in(plane, objects));
}

auto plane_for(const Objects& objects, std::optional<ON_Plane> stated) -> std::expected<ON_Plane, Refusal> {
    if (stated) {
        return *stated;
    }
    if (objects.empty()) {
        return std::unexpected{Refusal::Invalid};
    }
    return check(objects.size() == 1 ? objects.front().get().ObjectFrame(ON_COMPONENT_INDEX::WholeObject, CRhinoObject::objectframe_standard)
                                     : ON_Plane{box_in(ON_Plane::World_xy, objects).Center(), ON_3dVector::XAxis, ON_3dVector::YAxis});
}

auto frame_for(const CRhinoDoc& document, const Objects& objects, std::optional<ON_Plane> stated) -> std::expected<CRhinoGumballFrame, Refusal> {
    return plane_for(objects, stated).and_then([&document, &objects](const ON_Plane& plane) -> std::expected<CRhinoGumballFrame, Refusal> {
        CRhinoGumballFrame frame;
        return frame.SetFromPlane(plane) && (objects.empty() || set_scale(frame, plane, objects, document.AbsoluteTolerance())) ? std::expected<CRhinoGumballFrame, Refusal>{std::move(frame)}
                                                                                                                                : std::unexpected{Refusal::Invalid};
    });
}

// --- [OBJECTS]

auto objects_of(const CRhinoDoc& document, std::span<const RasmRhinoUuid> ids) -> std::expected<Objects, Refusal> {
    return decode_each(ids, [serial = document.RuntimeSerialNumber()](const RasmRhinoUuid& id) { return object_of(RasmRhinoObject{.document = serial, .id = id}); });
}

auto space_of(const CRhinoDoc& document, const Objects& objects) -> std::expected<ON::active_space, Refusal> {
    const CRhinoView* const view = document.ActiveView();
    const ON::active_space space = objects.empty() ? (view == nullptr ? ON::model_space : view->ActiveSpace()) : objects.front().get().Attributes().m_space;
    return require(std::ranges::all_of(objects, [space](const CRhinoObject& object) { return object.Attributes().m_space == space; }), Refusal::Mismatched).transform([space] { return space; });
}

// --- [DRAGS]

auto drag_gumball(CRhinoDoc& document, const CRhinoGumballAppearance& appearance, CRhinoGumballFrame frame, const Objects& objects) -> std::expected<Drag, Refusal> {
    return require(!document.IsHeadless(), Refusal::Unsupported).and_then([&] { return space_of(document, objects); }).and_then([&](ON::active_space space) -> std::expected<Drag, Refusal> {
        if (const ON_Plane plane = frame.m_plane; !objects.empty() && frame.m_scale_grip_distance.IsZero() && !set_scale(frame, plane, objects, document.AbsoluteTolerance())) {
            return std::unexpected{Refusal::Invalid};
        }
        CRhinoGumball base{space};
        base.m_frame = std::move(frame);
        base.m_frame.m_iExtendAxis = appearance.m_iExtendAxis;
        base.m_appearance = appearance;
        Dragger dragger{base, objects | std::views::transform([](const CRhinoObject& object) { return CRhinoObjRef{&object}; }) | std::ranges::to<std::vector>()};
        dragger.Enable(document.RuntimeSerialNumber());
        const CRhinoGet::result result = [&dragger] {
            input::DefinedDrag getter{dragger, input::Settings{}};
            getter.AcceptNothing(true);
            return getter.GetPoint(nullptr, true);
        }();
        const std::optional<Drag> drag = result == CRhinoGet::point ? dragger.drag() : std::nullopt;
        dragger.Disable();
        document.Redraw();
        return drag ? std::expected<Drag, Refusal>{*drag} : std::unexpected{Refusal::Declined};
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus
rasm_rhino_gumball_frame_read(uint32_t document, const RasmRhinoUuid* _Nullable objects, size_t object_count, const RasmRhinoPlane* _Nullable plane, RasmRhinoGumballFrame* _Nonnull frame) noexcept {
    return status_of(document_of(document).and_then([objects, object_count, plane](CRhinoDoc& held) {
        return build_from([](std::span<const RasmRhinoUuid> ids, std::optional<ON_Plane> stated) { return std::pair{ids, stated}; },
                          elements_of(objects, object_count),
                          plane == nullptr ? std::expected<std::optional<ON_Plane>, Refusal>{std::nullopt} : plane_of(*plane).transform([](const ON_Plane& decoded) { return std::optional{decoded}; }))
            .and_then([&held](const std::pair<std::span<const RasmRhinoUuid>, std::optional<ON_Plane>>& decoded) {
                return objects_of(held, decoded.first).and_then([&held, stated = decoded.second](const Objects& found) { return frame_for(held, found, stated); });
            })
            .transform([](const CRhinoGumballFrame& computed) { return encode(computed, RasmRhinoGumballFrame{}); });
    }),
                     *frame);
}

extern "C" RasmRhinoStatus rasm_rhino_gumball_drag(
    uint32_t document, const RasmRhinoGumballAppearance* _Nonnull appearance, const RasmRhinoUuid* _Nullable objects, size_t object_count, RasmRhinoGumballDrag* _Nonnull drag) noexcept {
    return status_of(document_of(document).and_then([appearance, objects, object_count, drag](CRhinoDoc& held) {
        return build_from([](CRhinoGumballAppearance stated, CRhinoGumballFrame start, std::span<const RasmRhinoUuid> ids) { return std::tuple{std::move(stated), std::move(start), ids}; },
                          appearance_of(*appearance),
                          frame_of(drag->frame),
                          elements_of(objects, object_count))
            .and_then([&held](std::tuple<CRhinoGumballAppearance, CRhinoGumballFrame, std::span<const RasmRhinoUuid>> decoded) {
                auto& [stated, start, ids] = decoded;
                return objects_of(held, ids).and_then([&](const Objects& found) { return drag_gumball(held, stated, std::move(start), found); });
            })
            .transform([input = drag->frame](const Drag& result) {
                return RasmRhinoGumballDrag{.frame = encode(result.frame, input), .xform = std::bit_cast<RasmRhinoXform>(result.xform), .mode = result.mode};
            });
    }),
                     *drag);
}

}
