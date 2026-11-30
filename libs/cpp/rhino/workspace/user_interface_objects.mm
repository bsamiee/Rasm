#include <rasm/rhino/workspace.h>

#include <algorithm>
#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <variant>
#include <vector>

#include "../scripting/documents.hpp"
#include "../scripting/handles.hpp"
#include "../scripting/interop.hpp"
#include "../scripting/session.hpp"
#include "state.hpp"

// --- [TYPES] ---------------------------------------------------------------------------

namespace rasm::rhino::workspace {

namespace {

template <typename Base>
concept UserInterfaceBase = std::derived_from<Base, CRhinoUserInterfaceObject>;

template <typename Base>
concept GripBase = UserInterfaceBase<Base> && std::derived_from<Base, CRhinoGripUserInterfaceObject>;

template <typename Base>
concept RotationGripBase = GripBase<Base> && std::derived_from<Base, CRhinoRotationGripUserInterfaceObject>;

template <typename Base>
concept TextBoxBase = UserInterfaceBase<Base> && std::derived_from<Base, CRhinoUserInterfaceTextBox>;

}

}

// --- [CONSTANTS] -----------------------------------------------------------------------

namespace rasm::rhino::workspace {

namespace {

static_assert(std::cmp_equal(std::to_underlying(RasmRhinoMouseButtonNone), std::to_underlying(CRhinoMouseCallback::no_mouse_button))
              && std::cmp_equal(std::to_underlying(RasmRhinoMouseButtonLeft), std::to_underlying(CRhinoMouseCallback::left_mouse_button))
              && std::cmp_equal(std::to_underlying(RasmRhinoMouseButtonRight), std::to_underlying(CRhinoMouseCallback::right_mouse_button))
              && std::cmp_equal(std::to_underlying(RasmRhinoMouseButtonMiddle), std::to_underlying(CRhinoMouseCallback::middle_mouse_button))
              && std::cmp_equal(std::to_underlying(RasmRhinoMouseButtonX), std::to_underlying(CRhinoMouseCallback::x_mouse_button)));
static_assert(std::cmp_equal(std::to_underlying(RasmRhinoFocusReasonUnknown), std::to_underlying(CRhinoUserInterfaceObject::FocusReason::Unknown))
              && std::cmp_equal(std::to_underlying(RasmRhinoFocusReasonPointer), std::to_underlying(CRhinoUserInterfaceObject::FocusReason::Pointer))
              && std::cmp_equal(std::to_underlying(RasmRhinoFocusReasonNavigation), std::to_underlying(CRhinoUserInterfaceObject::FocusReason::Navigation)));
static_assert(std::cmp_equal(std::to_underlying(RasmRhinoCommandStyleInteractive), std::to_underlying(CRhinoCommandContext::interactive_ui))
              && std::cmp_equal(std::to_underlying(RasmRhinoCommandStyleScript), std::to_underlying(CRhinoCommandContext::script_ui))
              && std::cmp_equal(std::to_underlying(RasmRhinoCommandStyleBatch), std::to_underlying(CRhinoCommandContext::batch_ui)));

constexpr std::uint32_t known_events = (1U << (std::to_underlying(RasmRhinoUserInterfaceEventKindEditCanceled) + 1U)) - 1U;

}

}

// --- [MODELS] --------------------------------------------------------------------------

namespace rasm::rhino::workspace {

using GripConstraint = std::variant<std::monostate, ON_Line, ON_Arc, ON_Circle, std::shared_ptr<const ON_Curve>>;

struct Curve {
    std::unique_ptr<ON_Curve> curve;
    CRhinoCacheHandle cache;
    ON_Color color;
    std::uint32_t thickness;
};

struct GripProperties {
    GripConstraint constraint;
    std::vector<ON_3dPoint> snap_points;
    ON_3dPoint location;
    ON_Color color;
    ON_Color fill;
    float radius;
    float stroke_width;
    float rotation;
    CRhinoGripUserInterfaceObject::GripShape shape;
    bool object_snap;
    bool object_snap_cursors;
    bool on_object_cursors;
};

struct DirectionGripProperties {
    GripProperties grip;
    ON_3dVector direction;
    float line_length;
    float arrow_radius;
    CRhinoGripUserInterfaceObject::GripShape arrow_shape;
    bool one_way;
    bool grip_point_visible;
};

struct RotationGripProperties {
    GripProperties grip;
    ON_Plane plane;
    double radius;
    bool grip_point_visible;
};

struct TextDotProperties {
    ON_wString text;
    ON_3dPoint location;
    ON_Color background;
    ON_Color border;
    ON_Color text_color;
    int height;
    int hover_height;
};

struct Alignment {
    ControlHorizontalAlignment horizontal;
    ControlVerticalAlignment vertical;
};

struct ControlProperties {
    ON_3dPoint tracking;
    ON_2fPoint location;
    ON_2fSize size;
    ON_Color text_color;
    ON_Color background;
    Alignment alignment;
    Alignment text_alignment;
    float text_height;
};

struct TextBoxProperties {
    ControlProperties control;
    ON_wString text;
    ON_wString placeholder;
    ON_Color border;
    ON_Color selection;
    int maximum_length;
    bool read_only;
};

using Properties = std::variant<std::monostate, GripProperties, DirectionGripProperties, RotationGripProperties, TextDotProperties, TextBoxProperties>;

struct Binding {
    unsigned int viewport;
    bool active;
};

struct Definition {
    Properties properties;
    std::vector<Curve> curves;
    ON_wString tooltip;
    id cursor;
    Binding binding;
    RasmRhinoUserInterfaceKind kind;
    std::uint32_t events;
    int order;
    bool visible;
};

struct Addition {
    Definition definition;
    std::vector<std::unique_ptr<CRhinoAnimatingDouble>> values;
    ON_UUID group;
    RasmRhinoUserInterfaceCallbacks callbacks;
};

struct Call {
    std::shared_ptr<State> state;
    RasmRhinoUserInterfaceCallbacks callbacks;
};

}

// --- [INTEROP] -------------------------------------------------------------------------

namespace rasm::rhino::workspace {

namespace {

// --- [SPANS]

#pragma clang unsafe_buffer_usage begin
auto values_of(const double* _Nullable values, std::size_t count) noexcept -> std::expected<std::span<const double>, Refusal> {
    return count != 0 && values == nullptr ? std::unexpected{Refusal::Invalid} : std::expected<std::span<const double>, Refusal>{std::span{values, count}};
}
#pragma clang unsafe_buffer_usage end

#pragma clang unsafe_buffer_usage begin
auto points_of(const RasmRhinoPoint* _Nullable points, std::size_t count) noexcept -> std::expected<std::span<const RasmRhinoPoint>, Refusal> {
    return count != 0 && points == nullptr ? std::unexpected{Refusal::Invalid} : std::expected<std::span<const RasmRhinoPoint>, Refusal>{std::span{points, count}};
}
#pragma clang unsafe_buffer_usage end

#pragma clang unsafe_buffer_usage begin
auto curves_of(const RasmRhinoUserInterfaceCurve* _Nullable curves, std::size_t count) noexcept -> std::expected<std::span<const RasmRhinoUserInterfaceCurve>, Refusal> {
    return count != 0 && curves == nullptr ? std::unexpected{Refusal::Invalid} : std::expected<std::span<const RasmRhinoUserInterfaceCurve>, Refusal>{std::span{curves, count}};
}
#pragma clang unsafe_buffer_usage end

// --- [ENUMERATIONS]

auto grip_shape_of(RasmRhinoGripShape shape) noexcept -> std::expected<CRhinoGripUserInterfaceObject::GripShape, Refusal> {
    switch (shape) {
    case RasmRhinoGripShapeCircle:
        return CRhinoGripUserInterfaceObject::GripShape::Circle;
    case RasmRhinoGripShapeSquare:
        return CRhinoGripUserInterfaceObject::GripShape::Square;
    case RasmRhinoGripShapeTriangle:
        return CRhinoGripUserInterfaceObject::GripShape::Triangle;
    case RasmRhinoGripShapeX:
        return CRhinoGripUserInterfaceObject::GripShape::X;
    }
    return std::unexpected{Refusal::Invalid};
}

auto horizontal_of(RasmRhinoControlHorizontalAlignment alignment) noexcept -> std::expected<ControlHorizontalAlignment, Refusal> {
    switch (alignment) {
    case RasmRhinoControlHorizontalAlignmentLeft:
        return ControlHorizontalAlignment::Left;
    case RasmRhinoControlHorizontalAlignmentCenter:
        return ControlHorizontalAlignment::Center;
    case RasmRhinoControlHorizontalAlignmentRight:
        return ControlHorizontalAlignment::Right;
    case RasmRhinoControlHorizontalAlignmentStretch:
        return ControlHorizontalAlignment::Stretch;
    }
    return std::unexpected{Refusal::Invalid};
}

auto vertical_of(RasmRhinoControlVerticalAlignment alignment) noexcept -> std::expected<ControlVerticalAlignment, Refusal> {
    switch (alignment) {
    case RasmRhinoControlVerticalAlignmentTop:
        return ControlVerticalAlignment::Top;
    case RasmRhinoControlVerticalAlignmentCenter:
        return ControlVerticalAlignment::Center;
    case RasmRhinoControlVerticalAlignmentBottom:
        return ControlVerticalAlignment::Bottom;
    case RasmRhinoControlVerticalAlignmentStretch:
        return ControlVerticalAlignment::Stretch;
    }
    return std::unexpected{Refusal::Invalid};
}

auto animation_style_of(RasmRhinoAnimationStyle style) noexcept -> std::expected<AnimationStyle, Refusal> {
    switch (style) {
    case RasmRhinoAnimationStyleLinear:
        return AnimationStyle::Linear;
    case RasmRhinoAnimationStyleEaseIn:
        return AnimationStyle::EaseIn;
    case RasmRhinoAnimationStyleEaseOut:
        return AnimationStyle::EaseOut;
    case RasmRhinoAnimationStyleEaseInOut:
        return AnimationStyle::EaseInOut;
    }
    return std::unexpected{Refusal::Invalid};
}

auto result_of(RasmRhinoCommandResult result) noexcept -> CRhinoCommand::result {
    switch (result) {
    case RasmRhinoCommandResultSuccess:
        return CRhinoCommand::success;
    case RasmRhinoCommandResultCancel:
        return CRhinoCommand::cancel;
    case RasmRhinoCommandResultNothing:
        return CRhinoCommand::nothing;
    case RasmRhinoCommandResultFailure:
        return CRhinoCommand::failure;
    case RasmRhinoCommandResultUnknownCommand:
        return CRhinoCommand::unknown_command;
    case RasmRhinoCommandResultCancelModelessDialog:
        return CRhinoCommand::cancel_modeless_dialog;
    case RasmRhinoCommandResultExitRhino:
        return CRhinoCommand::exit_rhino;
    }
    return CRhinoCommand::failure;
}

auto alignment_of(RasmRhinoControlHorizontalAlignment horizontal, RasmRhinoControlVerticalAlignment vertical) noexcept -> std::expected<Alignment, Refusal> {
    return horizontal_of(horizontal).and_then([vertical](ControlHorizontalAlignment across) {
        return vertical_of(vertical).transform([across](ControlVerticalAlignment down) { return Alignment{.horizontal = across, .vertical = down}; });
    });
}

auto binding_of(RasmRhinoViewportBinding binding, const RasmRhinoUuid& viewport) -> std::expected<Binding, Refusal> {
    switch (binding) {
    case RasmRhinoViewportBindingNone:
        return Binding{.viewport = 0U, .active = false};
    case RasmRhinoViewportBindingActiveViewport:
        return Binding{.viewport = 0U, .active = true};
    case RasmRhinoViewportBindingViewport: {
        const CRhinoViewport* const found = CRhinoViewport::FromViewportId(std::bit_cast<ON_UUID>(viewport));
        return found == nullptr ? std::unexpected{Refusal::Missing} : std::expected<Binding, Refusal>{Binding{.viewport = found->RuntimeSerialNumber(), .active = false}};
    }
    }
    return std::unexpected{Refusal::Invalid};
}

// --- [GEOMETRY]

auto valid(std::monostate) noexcept -> bool { return true; }

template <typename Geometry>
    requires requires(const Geometry& geometry) { geometry.IsValid(); }
auto valid(const Geometry& geometry) -> bool {
    return geometry.IsValid();
}

auto valid(const std::shared_ptr<const ON_Curve>& curve) -> bool { return curve->IsValid(); }

auto grip_constraint_of(const RasmRhinoConstraint& face) -> std::expected<GripConstraint, Refusal> {
    return constraint_of(face).and_then([](Constraint constraint) {
        return std::move(constraint).visit([](auto&& held) -> std::expected<GripConstraint, Refusal> {
            if constexpr (std::constructible_from<GripConstraint, decltype(held)>) {
                return valid(held) ? std::expected<GripConstraint, Refusal>{GripConstraint{std::forward<decltype(held)>(held)}} : std::unexpected{Refusal::Invalid};
            } else {
                return std::unexpected{Refusal::Unsupported};
            }
        });
    });
}

auto snap_points_of(const RasmRhinoGrip& face) -> std::expected<std::vector<ON_3dPoint>, Refusal> {
    return points_of(face.snap_points, face.snap_point_count).and_then([](std::span<const RasmRhinoPoint> points) {
        return std::in_range<int>(points.size())
                   ? std::expected<std::vector<ON_3dPoint>, Refusal>{points | std::views::transform([](const RasmRhinoPoint& point) { return std::bit_cast<ON_3dPoint>(point); })
                                                                     | std::ranges::to<std::vector>()}
                   : std::unexpected{Refusal::Outside};
    });
}

auto curve_of(const RasmRhinoUserInterfaceCurve& face, std::size_t value_count) -> std::expected<Curve, Refusal> {
    return face.thickness >= value_count ? std::unexpected{Refusal::Outside}
                                         : cast<ON_Curve>(*static_cast<const ON_Geometry*>(face.curve)).and_then([&face](const ON_Curve& curve) -> std::expected<Curve, Refusal> {
                                               std::unique_ptr<ON_Curve> copy{curve.DuplicateCurve()};
                                               return copy ? std::expected<Curve, Refusal>{Curve{.curve = std::move(copy), .cache = {}, .color = color_of(face.color), .thickness = face.thickness}}
                                                           : std::unexpected{Refusal::Declined};
                                           });
}

auto decoded_curves_of(std::span<const RasmRhinoUserInterfaceCurve> faces, std::size_t value_count) -> std::expected<std::vector<Curve>, Refusal> {
    std::vector<Curve> curves;
    curves.reserve(faces.size());
    return std::ranges::fold_left(
        faces, std::expected<std::vector<Curve>, Refusal>{std::move(curves)}, [value_count](std::expected<std::vector<Curve>, Refusal> decoded, const RasmRhinoUserInterfaceCurve& face) {
            return std::move(decoded).and_then([value_count, &face](std::vector<Curve> held) {
                return curve_of(face, value_count).transform([&held](Curve curve) {
                    held.push_back(std::move(curve));
                    return std::move(held);
                });
            });
        });
}

auto depth_of(const ON_Plane& camera, const ON_Curve& curve) -> double {
    double nearest{};
    double farthest{};
    return camera.GetDistanceToBoundingBox(curve.BoundingBox(), &nearest, &farthest) ? nearest : ON_UNSET_VALUE;
}

auto nearer(double left, double right) noexcept -> double { return ON_IsValid(left) && (!ON_IsValid(right) || left <= right) ? left : right; }

auto viewport_id_of(unsigned int serial) -> RasmRhinoUuid {
    const CRhinoViewport* const viewport = CRhinoViewport::FromRuntimeSerialNumber(serial);
    return std::bit_cast<RasmRhinoUuid>(viewport == nullptr ? ON_nil_uuid : viewport->ViewportId());
}

// --- [PROPERTIES]

auto grip_of(const RasmRhinoGrip& face) -> std::expected<GripProperties, Refusal> {
    return grip_constraint_of(face.constraint).and_then([&face](GripConstraint constraint) {
        return grip_shape_of(face.shape).and_then([&face, &constraint](CRhinoGripUserInterfaceObject::GripShape shape) {
            return snap_points_of(face).transform([&face, &constraint, shape](std::vector<ON_3dPoint> snap_points) {
                return GripProperties{
                    .constraint = std::move(constraint),
                    .snap_points = std::move(snap_points),
                    .location = std::bit_cast<ON_3dPoint>(face.location),
                    .color = color_of(face.color),
                    .fill = color_of(face.fill),
                    .radius = face.radius,
                    .stroke_width = face.stroke_width,
                    .rotation = face.rotation,
                    .shape = shape,
                    .object_snap = face.object_snap != 0U,
                    .object_snap_cursors = face.object_snap_cursors != 0U,
                    .on_object_cursors = face.on_object_cursors != 0U,
                };
            });
        });
    });
}

auto direction_grip_of(const RasmRhinoDirectionGrip& face) -> std::expected<DirectionGripProperties, Refusal> {
    return grip_of(face.grip).and_then([&face](GripProperties grip) {
        return grip_shape_of(face.arrow_shape).transform([&face, &grip](CRhinoGripUserInterfaceObject::GripShape arrow_shape) {
            return DirectionGripProperties{
                .grip = std::move(grip),
                .direction = std::bit_cast<ON_3dVector>(face.direction),
                .line_length = face.line_length,
                .arrow_radius = face.arrow_radius,
                .arrow_shape = arrow_shape,
                .one_way = face.one_way != 0U,
                .grip_point_visible = face.grip_point_visible != 0U,
            };
        });
    });
}

auto rotation_grip_of(const RasmRhinoRotationGrip& face) -> std::expected<RotationGripProperties, Refusal> {
    return grip_of(face.grip).transform([&face](GripProperties grip) {
        return RotationGripProperties{.grip = std::move(grip), .plane = plane_of(face.plane), .radius = face.radius, .grip_point_visible = face.grip_point_visible != 0U};
    });
}

auto text_dot_of(const RasmRhinoTextDot& face) -> TextDotProperties {
    return {
        .text = *static_cast<const ON_wString*>(face.text),
        .location = std::bit_cast<ON_3dPoint>(face.location),
        .background = color_of(face.background),
        .border = color_of(face.border),
        .text_color = color_of(face.text_color),
        .height = face.height,
        .hover_height = face.hover_height,
    };
}

auto control_of(const RasmRhinoControl& face) -> std::expected<ControlProperties, Refusal> {
    return alignment_of(face.horizontal, face.vertical).and_then([&face](Alignment alignment) {
        return alignment_of(face.text_horizontal, face.text_vertical).transform([&face, alignment](Alignment text_alignment) {
            return ControlProperties{
                .tracking = std::bit_cast<ON_3dPoint>(face.tracking),
                .location = ON_2fPoint{face.x, face.y},
                .size = ON_2fSize{face.width, face.height},
                .text_color = color_of(face.text_color),
                .background = color_of(face.background),
                .alignment = alignment,
                .text_alignment = text_alignment,
                .text_height = face.text_height,
            };
        });
    });
}

auto text_box_of(const RasmRhinoTextBox& face) -> std::expected<TextBoxProperties, Refusal> {
    return control_of(face.control).transform([&face](ControlProperties control) {
        return TextBoxProperties{
            .control = control,
            .text = *static_cast<const ON_wString*>(face.text),
            .placeholder = *static_cast<const ON_wString*>(face.placeholder),
            .border = color_of(face.border),
            .selection = color_of(face.selection),
            .maximum_length = face.maximum_length,
            .read_only = face.read_only != 0U,
        };
    });
}

auto properties_of(RasmRhinoUserInterfaceKind kind, const RasmRhinoUserInterfaceProperties& face) -> std::expected<Properties, Refusal> {
    const auto wrap = [](auto properties) { return Properties{std::move(properties)}; };
    switch (kind) {
    case RasmRhinoUserInterfaceKindObject:
        return Properties{std::monostate{}};
    case RasmRhinoUserInterfaceKindGrip:
        return grip_of(face.grip).transform(wrap);
    case RasmRhinoUserInterfaceKindDirectionGrip:
        return direction_grip_of(face.direction_grip).transform(wrap);
    case RasmRhinoUserInterfaceKindRotationGrip:
        return rotation_grip_of(face.rotation_grip).transform(wrap);
    case RasmRhinoUserInterfaceKindTextDot:
        return wrap(text_dot_of(face.text_dot));
    case RasmRhinoUserInterfaceKindTextBox:
        return text_box_of(face.text_box).transform(wrap);
    }
    return std::unexpected{Refusal::Invalid};
}

auto definition_of(const RasmRhinoUserInterfaceDefinition& face, std::size_t value_count) -> std::expected<Definition, Refusal> {
    return (face.events & ~known_events) != 0U ? std::unexpected{Refusal::Invalid} : properties_of(face.kind, face.properties).and_then([&face, value_count](Properties properties) {
        return curves_of(face.curves, face.curve_count)
            .and_then([value_count](std::span<const RasmRhinoUserInterfaceCurve> curves) { return decoded_curves_of(curves, value_count); })
            .and_then([&face, &properties](std::vector<Curve> curves) {
                return binding_of(face.binding, face.viewport).transform([&face, &properties, &curves](Binding binding) {
                    return Definition{
                        .properties = std::move(properties),
                        .curves = std::move(curves),
                        .tooltip = *static_cast<const ON_wString*>(face.tooltip),
                        .cursor = (__bridge id)face.cursor,
                        .binding = binding,
                        .kind = face.kind,
                        .events = face.events,
                        .order = face.order,
                        .visible = face.visible != 0U,
                    };
                });
            });
    });
}

auto animated_values_of(std::span<const double> values) -> std::vector<std::unique_ptr<CRhinoAnimatingDouble>> {
    return values | std::views::transform([](double value) { return std::make_unique<CRhinoAnimatingDouble>(value); }) | std::ranges::to<std::vector>();
}

// --- [CONFIGURATION]

auto constrain(CRhinoGripUserInterfaceObject&, std::monostate) noexcept -> void {}

template <typename Geometry>
    requires requires(CRhinoGripUserInterfaceObject& grip, const Geometry& geometry) { grip.Constrain(geometry); }
auto constrain(CRhinoGripUserInterfaceObject& grip, const Geometry& geometry) -> void {
    grip.Constrain(geometry);
}

auto constrain(CRhinoGripUserInterfaceObject& grip, const std::shared_ptr<const ON_Curve>& curve) -> void { grip.Constrain(*curve); }

auto configure(CRhinoGripUserInterfaceObject& grip, const GripProperties& properties) -> void {
    grip.SetGripLocation(properties.location);
    grip.SetGripShape(properties.shape);
    grip.SetGripStrokeWidth(properties.stroke_width);
    grip.SetGripShapeRotationRadians(properties.rotation);
    grip.SetGripColor(properties.color);
    grip.SetGripFillColor(properties.fill);
    grip.SetGripRadius(properties.radius);
    grip.ClearConstraints();
    properties.constraint.visit([&grip](const auto& constraint) { constrain(grip, constraint); });
    grip.PermitObjectSnap(properties.object_snap);
    grip.EnableObjectSnapCursors(properties.object_snap_cursors);
    grip.EnableOnObjectCursors(properties.on_object_cursors);
    grip.ClearSnapPoints();
    grip.AddSnapPoints(static_cast<int>(properties.snap_points.size()), properties.snap_points.data());
}

auto configure(CRhinoDirectionGripUserInterfaceObject& grip, const DirectionGripProperties& properties) -> void {
    configure(grip, properties.grip);
    grip.SetGripDirection(properties.direction);
    grip.SetDirectionLineLength(properties.line_length);
    grip.SetArrowRadius(properties.arrow_radius);
    grip.SetArrowShape(properties.arrow_shape);
    grip.SetAsOneWay(properties.one_way);
    grip.SetGripPointVisible(properties.grip_point_visible);
}

auto configure(CRhinoRotationGripUserInterfaceObject& grip, const RotationGripProperties& properties) -> void {
    configure(grip, properties.grip);
    grip.SetPlane(properties.plane);
    grip.SetRotationRadius(properties.radius);
    grip.SetGripPointVisible(properties.grip_point_visible);
}

auto configure(CRhinoTextDotUserInterfaceObject& dot, const TextDotProperties& properties) -> void {
    dot.SetText(properties.text);
    dot.SetDotLocation(properties.location);
    dot.SetDotColors(properties.background, properties.border, properties.text_color);
    dot.SetTextHeightPoints(properties.height, false);
    dot.SetTextHeightPoints(properties.hover_height, true);
}

auto configure(CRhinoUserInterfaceControl& control, const ControlProperties& properties) -> void {
    control.SetTrackingPoint(properties.tracking);
    control.SetLocation(properties.location, properties.alignment.horizontal, properties.alignment.vertical);
    control.SetSize(properties.size);
    control.SetTextHeight(properties.text_height);
    control.SetTextColor(properties.text_color);
    control.SetBackgroundColor(properties.background);
    control.SetTextAlignment(properties.text_alignment.horizontal, properties.text_alignment.vertical);
}

auto configure(CRhinoUserInterfaceTextBox& box, const TextBoxProperties& properties) -> void {
    configure(box, properties.control);
    box.SetText(properties.text);
    box.SetPlaceholderText(properties.placeholder);
    box.SetBorderColor(properties.border);
    box.SetSelectionColor(properties.selection);
    box.SetMaximumLength(properties.maximum_length);
    box.SetReadOnly(properties.read_only);
}

// --- [EVENTS]

template <UserInterfaceBase Base>
auto client_of(const Base& object, const CRhinoMouseEventArgs& mouse) -> ON_2fPoint {
    if constexpr (requires { object.ComputedRect(mouse.Pipeline(), true); }) {
        const ON_4fRect rect = object.ComputedRect(mouse.Pipeline(), true);
        return mouse.MousePositionClientLP(ON_4iRect{static_cast<int>(rect.left), static_cast<int>(rect.top), static_cast<int>(rect.right), static_cast<int>(rect.bottom)});
    } else {
        return mouse.MousePositionLP();
    }
}

template <UserInterfaceBase Base>
auto mouse_of(const Base& object, const CRhinoMouseEventArgs& mouse) -> RasmRhinoMouse {
    const ON_2fPoint position = mouse.MousePositionLP();
    const ON_2fPoint device = mouse.MousePositionDP();
    const ON_2fPoint client = client_of(object, mouse);
    const ON_Line frustum = mouse.MouseFrustumLine();
    const CRhinoViewport* const viewport = mouse.Viewport();
    return {
        .arguments = &mouse,
        .frustum = {.from = std::bit_cast<RasmRhinoPoint>(frustum.from), .to = std::bit_cast<RasmRhinoPoint>(frustum.to)},
        .point = std::bit_cast<RasmRhinoPoint>(mouse.MousePosition3d()),
        .viewport = std::bit_cast<RasmRhinoUuid>(viewport == nullptr ? ON_nil_uuid : viewport->ViewportId()),
        .document = CRhinoDoc::RuntimeSerialNumber(mouse.Document()),
        .view = CRhinoView::RuntimeSerialNumber(mouse.View()),
        .button = static_cast<RasmRhinoMouseButton>(mouse.MouseButton()),
        .x = position.x,
        .y = position.y,
        .device_x = device.x,
        .device_y = device.y,
        .client_x = client.x,
        .client_y = client.y,
        .dpi_scale = mouse.DpiScale(),
    };
}

}

}

// --- [SERVICES] ------------------------------------------------------------------------

namespace rasm::rhino::workspace {

class UserInterfaceEngine {
public:
    // --- [LIFETIME]

    UserInterfaceEngine(const UserInterfaceEngine&) = delete("Rhino holds an engine at the address its document received");
    UserInterfaceEngine(UserInterfaceEngine&&) = delete("Rhino holds an engine at the address its document received");
    auto operator=(const UserInterfaceEngine&) -> UserInterfaceEngine& = delete("Rhino holds an engine at the address its document received");
    auto operator=(UserInterfaceEngine&&) -> UserInterfaceEngine& = delete("Rhino holds an engine at the address its document received");

    // --- [FACE]

    virtual auto object() noexcept -> CRhinoUserInterfaceObject& = 0;
    virtual auto value_count() const noexcept -> std::size_t = 0;
    virtual auto define(Definition definition) -> std::expected<void, Refusal> = 0;
    virtual auto animate(std::uint32_t value, double target, double duration, AnimationStyle style) -> std::expected<void, Refusal> = 0;
    virtual auto set_value(std::uint32_t value, double to) -> std::expected<void, Refusal> = 0;
    virtual auto focus(RasmRhinoFocusChange change) -> std::expected<void, Refusal> = 0;
    virtual auto capture_mouse() -> std::expected<void, Refusal> = 0;
    virtual auto state() const -> RasmRhinoUserInterfaceState = 0;
    virtual auto text_box() noexcept -> std::expected<std::reference_wrapper<CRhinoUserInterfaceTextBox>, Refusal> = 0;

protected:
    // --- [LIFETIME]

    UserInterfaceEngine() = default;
    ~UserInterfaceEngine() = default;

    // --- [DISPATCH]

    virtual auto ask(RasmRhinoUserInterfaceEventKind kind, const RasmRhinoUserInterfaceInput& input, RasmRhinoUserInterfaceAnswer& answer) -> RasmRhinoStatus = 0;
    virtual auto notify(RasmRhinoUserInterfaceEventKind kind, const RasmRhinoUserInterfaceInput& input) -> void = 0;
};

namespace {

template <UserInterfaceBase Base>
class Handler : public Base, public UserInterfaceEngine {};

template <GripBase Base>
class Handler<Base> : public Base, public UserInterfaceEngine {
public:
    void OnDrag(const ON_3dPoint& point, const CRhinoMouseEventArgs& mouse) override {
        RasmRhinoUserInterfaceAnswer answer{.point = std::bit_cast<RasmRhinoPoint>(point)};
        const RasmRhinoStatus status = ask(RasmRhinoUserInterfaceEventKindDrag, {.drag = {.mouse = mouse_of(*this, mouse), .point = answer.point}}, answer);
        if (status != RasmRhinoStatusMissing) {
            Base::OnDrag(status == RasmRhinoStatusDone ? std::bit_cast<ON_3dPoint>(answer.point) : point, mouse);
        }
    }
};

template <RotationGripBase Base>
class Handler<Base> : public Base, public UserInterfaceEngine {
public:
    void OnRotationDrag(double angle, const CRhinoMouseEventArgs& mouse) override {
        RasmRhinoUserInterfaceAnswer answer{.angle = angle};
        const RasmRhinoStatus status = ask(RasmRhinoUserInterfaceEventKindRotationDrag, {.rotation_drag = {.mouse = mouse_of(*this, mouse), .angle = angle}}, answer);
        if (status != RasmRhinoStatusMissing) {
            Base::OnRotationDrag(status == RasmRhinoStatusDone ? answer.angle : angle, mouse);
        }
    }
};

template <TextBoxBase Base>
class Handler<Base> : public Base, public UserInterfaceEngine {
public:
    void OnTextChanged() override {
        Base::OnTextChanged();
        notify(RasmRhinoUserInterfaceEventKindTextChanged, {.text = {.text = &this->Text()}});
    }

    void OnTextCommitted() override {
        Base::OnTextCommitted();
        notify(RasmRhinoUserInterfaceEventKindTextCommitted, {.text = {.text = &this->Text()}});
    }

    void OnEditCanceled() override {
        Base::OnEditCanceled();
        notify(RasmRhinoUserInterfaceEventKindEditCanceled, {.text = {.text = &this->Text()}});
    }
};

template <UserInterfaceBase Base>
class DefinedUserInterfaceObject final : public Handler<Base> {
public:
    // --- [LIFETIME]

    DefinedUserInterfaceObject(std::weak_ptr<State> state, RasmRhinoHandle handle, std::vector<std::unique_ptr<CRhinoAnimatingDouble>> values, Definition definition)
        : state_{std::move(state)}, handle_{handle}, values_{std::move(values)}, kind_{definition.kind}, wheel_{this->ReceivesMouseWheelEvents()}, scroll_{this->ReceivesTrackpadScrollEvents()} {
        adopt(std::move(definition));
    }

    DefinedUserInterfaceObject(const DefinedUserInterfaceObject&) = delete("Rhino holds an engine at the address its document received");
    DefinedUserInterfaceObject(DefinedUserInterfaceObject&&) = delete("Rhino holds an engine at the address its document received");
    auto operator=(const DefinedUserInterfaceObject&) -> DefinedUserInterfaceObject& = delete("Rhino holds an engine at the address its document received");
    auto operator=(DefinedUserInterfaceObject&&) -> DefinedUserInterfaceObject& = delete("Rhino holds an engine at the address its document received");

    ~DefinedUserInterfaceObject() override {
        if (const std::shared_ptr<State> state = state_.lock()) {
            state->user_interface_objects.release(handle_);
        }
    }

    // --- [DRAWING]

    void Draw(CRhinoDisplayPipeline& pipeline) override {
        Base::Draw(pipeline);
        for (Curve& curve : curves_) {
            pipeline.DrawCurve(*curve.curve, curve.color, static_cast<float>(values_[curve.thickness]->Value()), &curve.cache);
        }
    }

    auto IsMouseOver(const CRhinoMouseEventArgs& mouse) -> bool override {
        return Base::IsMouseOver(mouse) || std::ranges::any_of(curves_, [&mouse](const Curve& curve) {
                   double parameter{};
                   return mouse.IsMouseOver(*curve.curve, parameter);
               });
    }

    auto CameraDepth(const ON_Plane& camera) const -> double override {
        return std::ranges::fold_left(curves_ | std::views::transform([&camera](const Curve& curve) { return depth_of(camera, *curve.curve); }), Base::CameraDepth(camera), nearer);
    }

    // --- [MOUSE]

    void OnMouseEnter(const CRhinoMouseEventArgs& mouse) override {
        Base::OnMouseEnter(mouse);
        notify(RasmRhinoUserInterfaceEventKindMouseEnter, {.mouse = mouse_of(*this, mouse)});
    }

    void OnMouseLeave(const CRhinoMouseEventArgs& mouse) override {
        Base::OnMouseLeave(mouse);
        notify(RasmRhinoUserInterfaceEventKindMouseLeave, {.mouse = mouse_of(*this, mouse)});
    }

    void OnMouseDown(const CRhinoMouseEventArgs& mouse) override {
        Base::OnMouseDown(mouse);
        if (AcceptsKeyboardFocus() && !this->HasKeyboardFocus()) {
            this->SetKeyboardFocus(mouse.Document(), CRhinoUserInterfaceObject::FocusReason::Pointer);
        }
        notify(RasmRhinoUserInterfaceEventKindMouseDown, {.mouse = mouse_of(*this, mouse)});
    }

    void OnMouseMove(const CRhinoMouseEventArgs& mouse) override {
        Base::OnMouseMove(mouse);
        notify(RasmRhinoUserInterfaceEventKindMouseMove, {.mouse = mouse_of(*this, mouse)});
    }

    void OnMouseUp(const CRhinoMouseEventArgs& mouse) override {
        Base::OnMouseUp(mouse);
        notify(RasmRhinoUserInterfaceEventKindMouseUp, {.mouse = mouse_of(*this, mouse)});
    }

    void OnMouseClick(const CRhinoMouseEventArgs& mouse) override {
        Base::OnMouseClick(mouse);
        notify(RasmRhinoUserInterfaceEventKindMouseClick, {.mouse = mouse_of(*this, mouse)});
    }

    void OnMouseDoubleClick(const CRhinoMouseEventArgs& mouse) override {
        Base::OnMouseDoubleClick(mouse);
        notify(RasmRhinoUserInterfaceEventKindMouseDoubleClick, {.mouse = mouse_of(*this, mouse)});
    }

    void OnMouseWheel(const CRhinoMouseEventArgs& mouse, int delta) override {
        Base::OnMouseWheel(mouse, delta);
        notify(RasmRhinoUserInterfaceEventKindMouseWheel, {.mouse_wheel = {.mouse = mouse_of(*this, mouse), .delta = delta}});
    }

    void OnTrackpadScroll(const CRhinoMouseEventArgs& mouse, float horizontal, float vertical) override {
        Base::OnTrackpadScroll(mouse, horizontal, vertical);
        notify(RasmRhinoUserInterfaceEventKindTrackpadScroll, {.trackpad_scroll = {.mouse = mouse_of(*this, mouse), .horizontal = horizontal, .vertical = vertical}});
    }

    auto OnRunCommand(const CRhinoCommandContext& context, const CRhinoMouseEventArgs& mouse) -> CRhinoCommand::result override {
        RasmRhinoUserInterfaceAnswer answer{.result = RasmRhinoCommandResultSuccess};
        const RasmRhinoStatus status = ask(RasmRhinoUserInterfaceEventKindRunCommand,
                                           {.command = {.mouse = mouse_of(*this, mouse), .document = context.m_rhino_doc_sn, .style = static_cast<RasmRhinoCommandStyle>(context.m_style)}},
                                           answer);
        return status == RasmRhinoStatusDeclined                                   ? Base::OnRunCommand(context, mouse)
               : status == RasmRhinoStatusDone || status == RasmRhinoStatusMissing ? result_of(answer.result)
                                                                                   : CRhinoCommand::failure;
    }

    // --- [KEYBOARD]

    auto OnKeyDown(unsigned int key, unsigned int flags) -> bool override {
        RasmRhinoUserInterfaceAnswer answer{};
        return Base::OnKeyDown(key, flags) || ask(RasmRhinoUserInterfaceEventKindKeyDown, {.key = {.key = key, .flags = flags}}, answer) == RasmRhinoStatusDone;
    }

    auto OnCharacter(unsigned int character, unsigned int flags) -> bool override {
        RasmRhinoUserInterfaceAnswer answer{};
        return Base::OnCharacter(character, flags) || ask(RasmRhinoUserInterfaceEventKindCharacter, {.key = {.key = character, .flags = flags}}, answer) == RasmRhinoStatusDone;
    }

    void OnKeyboardFocusChanged(bool focused) override {
        Base::OnKeyboardFocusChanged(focused);
        if (focused) {
            notify(RasmRhinoUserInterfaceEventKindKeyboardFocusGained, {.focus = static_cast<RasmRhinoFocusReason>(CRhinoUserInterfaceObject::KeyboardFocusReason())});
        } else {
            notify(RasmRhinoUserInterfaceEventKindKeyboardFocusLost, RasmRhinoUserInterfaceInput{});
        }
    }

    auto AcceptsKeyboardFocus() const -> bool override {
        return Base::AcceptsKeyboardFocus() || receives(RasmRhinoUserInterfaceEventKindKeyDown) || receives(RasmRhinoUserInterfaceEventKindCharacter);
    }

    // --- [FACE]

    auto object() noexcept -> CRhinoUserInterfaceObject& override { return *this; }

    auto value_count() const noexcept -> std::size_t override { return values_.size(); }

    auto define(Definition definition) -> std::expected<void, Refusal> override {
        if (definition.kind != kind_) {
            return std::unexpected{Refusal::Mismatched};
        }
        adopt(std::move(definition));
        return {};
    }

    auto animate(std::uint32_t value, double target, double duration, AnimationStyle style) -> std::expected<void, Refusal> override {
        return value >= values_.size() ? std::unexpected{Refusal::Outside} : document_of(this->DocumentRuntimeSerialNumber()).transform([this, value, target, duration, style](CRhinoDoc& document) {
            this->Animate(*values_[value], target, duration, style, &document);
        });
    }

    auto set_value(std::uint32_t value, double to) -> std::expected<void, Refusal> override {
        if (value >= values_.size()) {
            return std::unexpected{Refusal::Outside};
        }
        values_[value]->SetValue(to);
        return {};
    }

    auto focus(RasmRhinoFocusChange change) -> std::expected<void, Refusal> override {
        return document_of(this->DocumentRuntimeSerialNumber()).and_then([this, change](CRhinoDoc& document) { return move_focus(document, change); });
    }

    auto capture_mouse() -> std::expected<void, Refusal> override {
        return document_of(this->DocumentRuntimeSerialNumber()).transform([this](CRhinoDoc& document) { this->SetMouseCapture(&document); });
    }

    auto state() const -> RasmRhinoUserInterfaceState override {
        return {
            .viewport = viewport_id_of(this->IsBoundToViewport()),
            .order = this->DisplayOrder(),
            .mouse_capture = this->HasMouseCapture() ? 1U : 0U,
            .keyboard_focus = this->HasKeyboardFocus() ? 1U : 0U,
            .mouse_wheel = this->ReceivesMouseWheelEvents() ? 1U : 0U,
            .trackpad_scroll = this->ReceivesTrackpadScrollEvents() ? 1U : 0U,
        };
    }

    auto text_box() noexcept -> std::expected<std::reference_wrapper<CRhinoUserInterfaceTextBox>, Refusal> override {
        if constexpr (std::derived_from<Base, CRhinoUserInterfaceTextBox>) {
            return std::reference_wrapper<CRhinoUserInterfaceTextBox>{*this};
        } else {
            return std::unexpected{Refusal::Mismatched};
        }
    }

protected:
    // --- [DISPATCH]

    auto ask(RasmRhinoUserInterfaceEventKind kind, const RasmRhinoUserInterfaceInput& input, RasmRhinoUserInterfaceAnswer& answer) -> RasmRhinoStatus override {
        const std::optional<Call> call = call_of(kind);
        if (!call) {
            return RasmRhinoStatusDeclined;
        }
        const RasmRhinoUserInterfaceObjectHandle object{.handle = handle_};
        const RasmRhinoUserInterfaceEvent event{.input = input, .answer = &answer, .object = object, .kind = kind};
        const RasmRhinoStatus status = call->callbacks.on(call->callbacks.context, &event);
        return call->state->user_interface_objects.find(object.handle) ? status : RasmRhinoStatusMissing;
    }

    auto notify(RasmRhinoUserInterfaceEventKind kind, const RasmRhinoUserInterfaceInput& input) -> void override {
        RasmRhinoUserInterfaceAnswer answer{};
        if (const std::optional<Call> call = call_of(kind)) {
            const RasmRhinoUserInterfaceEvent event{.input = input, .answer = &answer, .object = {.handle = handle_}, .kind = kind};
            call->callbacks.on(call->callbacks.context, &event);
        }
    }

private:
    auto receives(RasmRhinoUserInterfaceEventKind kind) const noexcept -> bool { return (events_ & (1U << std::to_underlying(kind))) != 0U; }

    auto call_of(RasmRhinoUserInterfaceEventKind kind) const -> std::optional<Call> {
        const std::shared_ptr<State> state = receives(kind) ? state_.lock() : nullptr;
        return state == nullptr
                   ? std::nullopt
                   : state->user_interface_objects.find(handle_)
                         .transform([&state](const UserInterfaceObject& entry) {
                             return entry.registration.callbacks().transform([&state](const RasmRhinoUserInterfaceCallbacks& callbacks) { return Call{.state = state, .callbacks = callbacks}; });
                         })
                         .value_or(std::nullopt);
    }

    auto move_focus(CRhinoDoc& document, RasmRhinoFocusChange change) -> std::expected<void, Refusal> {
        switch (change) {
        case RasmRhinoFocusChangeTake:
            this->SetKeyboardFocus(&document, CRhinoUserInterfaceObject::FocusReason::Unknown);
            return {};
        case RasmRhinoFocusChangeRelease:
            this->ReleaseKeyboardFocus(&document);
            return {};
        case RasmRhinoFocusChangeNext:
        case RasmRhinoFocusChangePrevious:
            return this->MoveKeyboardFocusToSibling(change == RasmRhinoFocusChangeNext, &document) ? std::expected<void, Refusal>{} : std::unexpected{Refusal::Declined};
        }
        return std::unexpected{Refusal::Invalid};
    }

    // --- [DEFINITION]

    auto adopt(Definition definition) -> void {
        definition.properties.visit([this](const auto& properties) {
            if constexpr (requires(Base& base) { configure(base, properties); }) {
                configure(static_cast<Base&>(*this), properties);
            }
        });
        this->SetTooltip(definition.tooltip);
        this->SetCursor(definition.cursor);
        this->BindToActiveViewport(definition.binding.active);
        this->BindToViewport(definition.binding.viewport);
        this->SetDisplayOrder(definition.order);
        this->SetVisible(definition.visible);
        events_ = definition.events;
        this->SetReceivesMouseWheelEvents(wheel_ || receives(RasmRhinoUserInterfaceEventKindMouseWheel));
        this->SetReceivesTrackpadScrollEvents(scroll_ || receives(RasmRhinoUserInterfaceEventKindTrackpadScroll));
        curves_ = std::move(definition.curves);
    }

    std::weak_ptr<State> state_;
    RasmRhinoHandle handle_;
    std::vector<std::unique_ptr<CRhinoAnimatingDouble>> values_;
    std::vector<Curve> curves_;
    RasmRhinoUserInterfaceKind kind_;
    std::uint32_t events_{};
    bool wheel_;
    bool scroll_;
};

}

State::~State() {
    for (const auto entry : user_interface_objects.entries()) {
        CRhinoUserInterfaceObject& held = entry.value.get().engine.get().object();
        CRhinoDoc* const document = CRhinoDoc::FromRuntimeSerialNumber(held.DocumentRuntimeSerialNumber());
        if (document != nullptr) {
            document->RemoveUserInterfaceObject(held.RuntimeSerialNumber());
        }
    }
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace rasm::rhino::workspace {

namespace {

// --- [OBJECTS]

template <UserInterfaceBase Base>
auto entry_of(CRhinoDoc& document, const std::shared_ptr<State>& state, RasmRhinoHandle handle, Addition addition) -> UserInterfaceObject {
    auto engine = std::make_shared<DefinedUserInterfaceObject<Base>>(state, handle, std::move(addition.values), std::move(addition.definition));
    UserInterfaceEngine& held = *engine;
    document.AddUserInterfaceObject(std::shared_ptr<CRhinoUserInterfaceObject>{std::move(engine)}, addition.group);
    return {.registration = Registration{addition.callbacks}, .engine = held};
}

auto entry_of(CRhinoDoc& document, const std::shared_ptr<State>& state, RasmRhinoHandle handle, Addition addition) -> UserInterfaceObject {
    switch (addition.definition.kind) {
    case RasmRhinoUserInterfaceKindObject:
        return entry_of<CRhinoUserInterfaceObject>(document, state, handle, std::move(addition));
    case RasmRhinoUserInterfaceKindGrip:
        return entry_of<CRhinoGripUserInterfaceObject>(document, state, handle, std::move(addition));
    case RasmRhinoUserInterfaceKindDirectionGrip:
        return entry_of<CRhinoDirectionGripUserInterfaceObject>(document, state, handle, std::move(addition));
    case RasmRhinoUserInterfaceKindRotationGrip:
        return entry_of<CRhinoRotationGripUserInterfaceObject>(document, state, handle, std::move(addition));
    case RasmRhinoUserInterfaceKindTextDot:
        return entry_of<CRhinoTextDotUserInterfaceObject>(document, state, handle, std::move(addition));
    case RasmRhinoUserInterfaceKindTextBox:
        return entry_of<CRhinoUserInterfaceTextBox>(document, state, handle, std::move(addition));
    }
    std::unreachable();
}

auto addition_of(const RasmRhinoUserInterfaceDefinition& face, std::span<const double> values, const RasmRhinoUuid& group, const RasmRhinoUserInterfaceCallbacks& callbacks)
    -> std::expected<Addition, Refusal> {
    return definition_of(face, values.size()).transform([values, &group, &callbacks](Definition definition) {
        return Addition{.definition = std::move(definition), .values = animated_values_of(values), .group = std::bit_cast<ON_UUID>(group), .callbacks = callbacks};
    });
}

auto add_object(const std::shared_ptr<State>& state, std::uint32_t document, Addition addition) -> std::expected<RasmRhinoUserInterfaceObjectHandle, Refusal> {
    return document_of(document)
        .and_then([&state, &addition](CRhinoDoc& found) {
            return state->user_interface_objects.add([&found, &state, &addition](RasmRhinoHandle handle) { return entry_of(found, state, handle, std::move(addition)); });
        })
        .transform([](RasmRhinoHandle handle) { return RasmRhinoUserInterfaceObjectHandle{.handle = handle}; });
}

auto find_engine(State& state, RasmRhinoUserInterfaceObjectHandle object) -> std::expected<std::reference_wrapper<UserInterfaceEngine>, Refusal> {
    return state.user_interface_objects.find(object.handle).transform([](UserInterfaceObject& entry) { return entry.engine; });
}

auto define_object(State& state, RasmRhinoUserInterfaceObjectHandle object, const RasmRhinoUserInterfaceDefinition& face) -> std::expected<void, Refusal> {
    return find_engine(state, object).and_then([&face](UserInterfaceEngine& engine) {
        return definition_of(face, engine.value_count()).and_then([&engine](Definition definition) { return engine.define(std::move(definition)); });
    });
}

auto remove_object(State& state, RasmRhinoUserInterfaceObjectHandle object) -> std::expected<void, Refusal> {
    return find_engine(state, object).and_then([](UserInterfaceEngine& engine) {
        CRhinoUserInterfaceObject& held = engine.object();
        const unsigned int serial = held.RuntimeSerialNumber();
        return document_of(held.DocumentRuntimeSerialNumber()).and_then([serial](CRhinoDoc& document) {
            return document.RemoveUserInterfaceObject(serial) ? std::expected<void, Refusal>{} : std::unexpected{Refusal::Declined};
        });
    });
}

auto run_command(State& state, RasmRhinoUserInterfaceObjectHandle object, const CRhinoMouseEventArgs& mouse) -> std::expected<void, Refusal> {
    return find_engine(state, object).transform([&mouse](UserInterfaceEngine& engine) { engine.object().RunCommand(mouse); });
}

// --- [TEXT_BOXES]

auto find_text_box(State& state, RasmRhinoUserInterfaceObjectHandle object) -> std::expected<std::reference_wrapper<CRhinoUserInterfaceTextBox>, Refusal> {
    return find_engine(state, object).and_then([](UserInterfaceEngine& engine) { return engine.text_box(); });
}

auto selection_of(CRhinoUserInterfaceTextBox& box, ON_wString& text) -> RasmRhinoTextSelection {
    text = box.SelectedText();
    return {.start = box.SelectionStart(), .length = box.SelectionLength()};
}

auto edit_clipboard(CRhinoUserInterfaceTextBox& box, RasmRhinoClipboardEdit edit) -> std::expected<void, Refusal> {
    const auto changed = [](bool done) { return done ? std::expected<void, Refusal>{} : std::unexpected{Refusal::Declined}; };
    switch (edit) {
    case RasmRhinoClipboardEditCopy:
        return changed(box.CopyToClipboard());
    case RasmRhinoClipboardEditCut:
        return changed(box.CutToClipboard());
    case RasmRhinoClipboardEditPaste:
        return changed(box.PasteFromClipboard());
    }
    return std::unexpected{Refusal::Invalid};
}

}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

RasmRhinoStatus rasm_rhino_workspace_user_interface_object_add(RasmRhinoSession* _Nonnull session,
                                                               uint32_t document,
                                                               RasmRhinoUuid group,
                                                               const RasmRhinoUserInterfaceDefinition* _Nonnull definition,
                                                               const double* _Nullable values,
                                                               size_t value_count,
                                                               RasmRhinoUserInterfaceCallbacks callbacks,
                                                               RasmRhinoUserInterfaceObjectHandle* _Nonnull object) noexcept {
    const std::shared_ptr<rasm::rhino::workspace::State>& state = session->workspace;
    const auto added = rasm::rhino::workspace::values_of(values, value_count)
                           .and_then([definition, &group, &callbacks](std::span<const double> held) { return rasm::rhino::workspace::addition_of(*definition, held, group, callbacks); })
                           .and_then([&state, document](rasm::rhino::workspace::Addition addition) { return rasm::rhino::workspace::add_object(state, document, std::move(addition)); });
    return rasm::rhino::status_of(added, *object);
}

RasmRhinoStatus
rasm_rhino_workspace_user_interface_object_define(RasmRhinoSession* _Nonnull session, RasmRhinoUserInterfaceObjectHandle object, const RasmRhinoUserInterfaceDefinition* _Nonnull definition) noexcept {
    return rasm::rhino::status_of(rasm::rhino::workspace::define_object(*session->workspace, object, *definition));
}

RasmRhinoStatus rasm_rhino_workspace_user_interface_object_remove(RasmRhinoSession* _Nonnull session, RasmRhinoUserInterfaceObjectHandle object) noexcept {
    return rasm::rhino::status_of(rasm::rhino::workspace::remove_object(*session->workspace, object));
}

RasmRhinoStatus rasm_rhino_workspace_user_interface_object_state(RasmRhinoSession* _Nonnull session, RasmRhinoUserInterfaceObjectHandle object, RasmRhinoUserInterfaceState* _Nonnull state) noexcept {
    return rasm::rhino::status_of(rasm::rhino::workspace::find_engine(*session->workspace, object).transform([](rasm::rhino::workspace::UserInterfaceEngine& engine) { return engine.state(); }),
                                  *state);
}

RasmRhinoStatus rasm_rhino_workspace_user_interface_object_animate(
    RasmRhinoSession* _Nonnull session, RasmRhinoUserInterfaceObjectHandle object, uint32_t value, double target, double duration, RasmRhinoAnimationStyle style) noexcept {
    rasm::rhino::workspace::State& state = *session->workspace;
    return rasm::rhino::status_of(rasm::rhino::workspace::animation_style_of(style).and_then([&state, object, value, target, duration](AnimationStyle decoded) {
        return rasm::rhino::workspace::find_engine(state, object).and_then([value, target, duration, decoded](rasm::rhino::workspace::UserInterfaceEngine& engine) {
            return engine.animate(value, target, duration, decoded);
        });
    }));
}

RasmRhinoStatus rasm_rhino_workspace_user_interface_object_value_set(RasmRhinoSession* _Nonnull session, RasmRhinoUserInterfaceObjectHandle object, uint32_t value, double to) noexcept {
    return rasm::rhino::status_of(
        rasm::rhino::workspace::find_engine(*session->workspace, object).and_then([value, to](rasm::rhino::workspace::UserInterfaceEngine& engine) { return engine.set_value(value, to); }));
}

RasmRhinoStatus rasm_rhino_workspace_user_interface_object_focus(RasmRhinoSession* _Nonnull session, RasmRhinoUserInterfaceObjectHandle object, RasmRhinoFocusChange change) noexcept {
    return rasm::rhino::status_of(
        rasm::rhino::workspace::find_engine(*session->workspace, object).and_then([change](rasm::rhino::workspace::UserInterfaceEngine& engine) { return engine.focus(change); }));
}

RasmRhinoStatus rasm_rhino_workspace_user_interface_object_capture_mouse(RasmRhinoSession* _Nonnull session, RasmRhinoUserInterfaceObjectHandle object) noexcept {
    return rasm::rhino::status_of(
        rasm::rhino::workspace::find_engine(*session->workspace, object).and_then([](rasm::rhino::workspace::UserInterfaceEngine& engine) { return engine.capture_mouse(); }));
}

RasmRhinoStatus rasm_rhino_workspace_user_interface_object_run_command(RasmRhinoSession* _Nonnull session, RasmRhinoUserInterfaceObjectHandle object, const void* _Nonnull arguments) noexcept {
    return rasm::rhino::status_of(rasm::rhino::workspace::run_command(*session->workspace, object, *static_cast<const CRhinoMouseEventArgs*>(arguments)));
}

RasmRhinoStatus
rasm_rhino_workspace_text_box_selection(RasmRhinoSession* _Nonnull session, RasmRhinoUserInterfaceObjectHandle object, RasmRhinoTextSelection* _Nonnull selection, void* _Nonnull text) noexcept {
    return rasm::rhino::status_of(rasm::rhino::workspace::find_text_box(*session->workspace, object).transform([text](CRhinoUserInterfaceTextBox& box) {
        return rasm::rhino::workspace::selection_of(box, *static_cast<ON_wString*>(text));
    }),
                                  *selection);
}

RasmRhinoStatus rasm_rhino_workspace_text_box_select(RasmRhinoSession* _Nonnull session, RasmRhinoUserInterfaceObjectHandle object, RasmRhinoTextSelection selection) noexcept {
    return rasm::rhino::status_of(
        rasm::rhino::workspace::find_text_box(*session->workspace, object).transform([selection](CRhinoUserInterfaceTextBox& box) { box.SetSelection(selection.start, selection.length); }));
}

RasmRhinoStatus rasm_rhino_workspace_text_box_selection_clear(RasmRhinoSession* _Nonnull session, RasmRhinoUserInterfaceObjectHandle object) noexcept {
    return rasm::rhino::status_of(rasm::rhino::workspace::find_text_box(*session->workspace, object).transform([](CRhinoUserInterfaceTextBox& box) { box.ClearSelection(); }));
}

RasmRhinoStatus rasm_rhino_workspace_text_box_clipboard_edit(RasmRhinoSession* _Nonnull session, RasmRhinoUserInterfaceObjectHandle object, RasmRhinoClipboardEdit edit) noexcept {
    return rasm::rhino::status_of(
        rasm::rhino::workspace::find_text_box(*session->workspace, object).and_then([edit](CRhinoUserInterfaceTextBox& box) { return rasm::rhino::workspace::edit_clipboard(box, edit); }));
}
