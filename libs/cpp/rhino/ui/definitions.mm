#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <span>
#include <utility>
#include <variant>
#include <vector>

#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/interop.hpp"
#include "rhino/ui/state.hpp"
#include "rhino/ui/ui.h"

namespace rasm::rhino::ui {

// --- [CONSTANTS] -----------------------------------------------------------------------

static_assert(Mirrors<RasmRhinoPoint2f, ON_2fPoint> && offsetof(RasmRhinoPoint2f, y) == offsetof(ON_2fPoint, y));
static_assert(Mirrors<RasmRhinoSize2f, ON_2fSize> && offsetof(RasmRhinoSize2f, width) == offsetof(ON_2fSize, cx) && offsetof(RasmRhinoSize2f, height) == offsetof(ON_2fSize, cy));
static_assert(std::cmp_equal(std::to_underlying(RasmRhinoMouseButtonNone), std::to_underlying(CRhinoMouseCallback::no_mouse_button))
              && std::cmp_equal(std::to_underlying(RasmRhinoMouseButtonLeft), std::to_underlying(CRhinoMouseCallback::left_mouse_button))
              && std::cmp_equal(std::to_underlying(RasmRhinoMouseButtonRight), std::to_underlying(CRhinoMouseCallback::right_mouse_button))
              && std::cmp_equal(std::to_underlying(RasmRhinoMouseButtonMiddle), std::to_underlying(CRhinoMouseCallback::middle_mouse_button))
              && std::cmp_equal(std::to_underlying(RasmRhinoMouseButtonX), std::to_underlying(CRhinoMouseCallback::x_mouse_button)));
static_assert(std::cmp_equal(std::to_underlying(RasmRhinoCommandResultSuccess), std::to_underlying(CRhinoCommand::success))
              && std::cmp_equal(std::to_underlying(RasmRhinoCommandResultCancel), std::to_underlying(CRhinoCommand::cancel))
              && std::cmp_equal(std::to_underlying(RasmRhinoCommandResultNothing), std::to_underlying(CRhinoCommand::nothing))
              && std::cmp_equal(std::to_underlying(RasmRhinoCommandResultFailure), std::to_underlying(CRhinoCommand::failure))
              && std::cmp_equal(std::to_underlying(RasmRhinoCommandResultUnknownCommand), std::to_underlying(CRhinoCommand::unknown_command))
              && std::cmp_equal(std::to_underlying(RasmRhinoCommandResultCancelModelessDialog), std::to_underlying(CRhinoCommand::cancel_modeless_dialog))
              && std::cmp_equal(std::to_underlying(RasmRhinoCommandResultExitRhino), std::to_underlying(CRhinoCommand::exit_rhino)));

namespace {

constexpr std::uint32_t known_events = (1U << (std::to_underlying(RasmRhinoUserInterfaceEventKindEditCanceled) + 1U)) - 1U;

}

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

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

auto alignment_of(const RasmRhinoControlAlignment& face) -> std::expected<Alignment, Refusal> {
    return build_from([](ControlHorizontalAlignment horizontal, ControlVerticalAlignment vertical) { return Alignment{.horizontal = horizontal, .vertical = vertical}; },
                      horizontal_of(face.horizontal),
                      vertical_of(face.vertical));
}

auto binding_of(RasmRhinoViewportBinding binding, const RasmRhinoUuid& viewport) -> std::expected<Binding, Refusal> {
    switch (binding) {
    case RasmRhinoViewportBindingNone:
        return Binding{Unbound{}};
    case RasmRhinoViewportBindingActiveViewport:
        return Binding{ActiveViewport{}};
    case RasmRhinoViewportBindingViewport: {
        const CRhinoViewport* const found = CRhinoViewport::FromViewportId(std::bit_cast<ON_UUID>(viewport));
        return found == nullptr ? std::unexpected{Refusal::Missing} : std::expected<Binding, Refusal>{BoundViewport{.serial = found->RuntimeSerialNumber()}};
    }
    }
    return std::unexpected{Refusal::Invalid};
}

// --- [PROPERTIES]

auto grip_constraint_of(const RasmRhinoConstraint& face) -> std::expected<GripConstraint, Refusal> {
    return constraint_of(face).and_then([](Constraint constraint) {
        return std::move(constraint).visit([](auto&& held) -> std::expected<GripConstraint, Refusal> {
            if constexpr (std::constructible_from<GripConstraint, decltype(held)>) {
                return GripConstraint{std::forward<decltype(held)>(held)};
            } else {
                return std::unexpected{Refusal::Unsupported};
            }
        });
    });
}

auto snap_points_of(const RasmRhinoGrip& face) -> std::expected<std::vector<ON_3dPoint>, Refusal> {
    return elements_of(face.snap_points, face.snap_point_count).and_then(points_of).and_then([](std::vector<ON_3dPoint> points) {
        return std::in_range<int>(points.size()) ? std::expected<std::vector<ON_3dPoint>, Refusal>{std::move(points)} : std::unexpected{Refusal::Outside};
    });
}

auto curve_of(const RasmRhinoUserInterfaceCurve& face, std::size_t value_count) -> std::expected<Curve, Refusal> {
    return face.thickness_value >= value_count
               ? std::unexpected{Refusal::Outside}
               : cast<ON_Curve>(*static_cast<const ON_Geometry*>(face.curve)).and_then([&face](const ON_Curve& curve) -> std::expected<Curve, Refusal> {
                     if (!curve.IsValid()) {
                         return std::unexpected{Refusal::Invalid};
                     }
                     std::unique_ptr<ON_Curve> copy{curve.DuplicateCurve()};
                     return copy ? std::expected<Curve, Refusal>{Curve{.curve = std::move(copy), .cache = {}, .color = color_of(face.color), .thickness_value = face.thickness_value}}
                                 : std::unexpected{Refusal::Declined};
                 });
}

auto grip_of(const RasmRhinoGrip& face) -> std::expected<GripProperties, Refusal> {
    return build_from(
        [&face](GripConstraint constraint, std::vector<ON_3dPoint> snap_points, CRhinoGripUserInterfaceObject::GripShape shape, RasmRhinoGripFlags flags) {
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
                .object_snap = has_flag(flags, RasmRhinoGripFlagBitsObjectSnap),
                .object_snap_cursors = has_flag(flags, RasmRhinoGripFlagBitsObjectSnapCursors),
                .on_object_cursors = has_flag(flags, RasmRhinoGripFlagBitsOnObjectCursors),
            };
        },
        grip_constraint_of(face.constraint),
        snap_points_of(face),
        grip_shape_of(face.shape),
        flag_set_of<RasmRhinoGripFlagBitsObjectSnap, RasmRhinoGripFlagBitsObjectSnapCursors, RasmRhinoGripFlagBitsOnObjectCursors>(face.flags));
}

auto direction_grip_of(const RasmRhinoDirectionGrip& face) -> std::expected<DirectionGripProperties, Refusal> {
    return build_from(
        [&face](GripProperties grip, CRhinoGripUserInterfaceObject::GripShape arrow_shape, RasmRhinoDirectionGripFlags flags) {
            return DirectionGripProperties{
                .grip = std::move(grip),
                .direction = std::bit_cast<ON_3dVector>(face.direction),
                .line_length = face.line_length,
                .arrow_radius = face.arrow_radius,
                .arrow_shape = arrow_shape,
                .one_way = has_flag(flags, RasmRhinoDirectionGripFlagBitsOneWay),
                .grip_point_visible = has_flag(flags, RasmRhinoDirectionGripFlagBitsGripPointVisible),
            };
        },
        grip_of(face.grip),
        grip_shape_of(face.arrow_shape),
        flag_set_of<RasmRhinoDirectionGripFlagBitsOneWay, RasmRhinoDirectionGripFlagBitsGripPointVisible>(face.flags));
}

auto rotation_grip_of(const RasmRhinoRotationGrip& face) -> std::expected<RotationGripProperties, Refusal> {
    return build_from(
        [&face](GripProperties grip, const ON_Plane& plane, RasmRhinoRotationGripFlags flags) {
            return RotationGripProperties{
                .grip = std::move(grip),
                .plane = plane,
                .radius = face.radius,
                .grip_point_visible = has_flag(flags, RasmRhinoRotationGripFlagBitsGripPointVisible),
            };
        },
        grip_of(face.grip),
        plane_of(face.plane),
        flag_set_of<RasmRhinoRotationGripFlagBitsGripPointVisible>(face.flags));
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
    return build_from(
        [&face](Alignment alignment, Alignment text_alignment) {
            return ControlProperties{
                .tracking = std::bit_cast<ON_3dPoint>(face.tracking),
                .location = std::bit_cast<ON_2fPoint>(face.location),
                .size = std::bit_cast<ON_2fSize>(face.size),
                .alignment = alignment,
                .text_alignment = text_alignment,
                .text_color = color_of(face.text_color),
                .background = color_of(face.background),
                .text_height = face.text_height,
            };
        },
        alignment_of(face.alignment),
        alignment_of(face.text_alignment));
}

auto text_box_of(const RasmRhinoTextBox& face) -> std::expected<TextBoxProperties, Refusal> {
    return build_from(
        [&face](ControlProperties control, RasmRhinoTextBoxFlags flags) {
            return TextBoxProperties{
                .control = control,
                .text = *static_cast<const ON_wString*>(face.text),
                .placeholder = *static_cast<const ON_wString*>(face.placeholder),
                .border = color_of(face.border),
                .selection = color_of(face.selection),
                .maximum_length = face.maximum_length,
                .read_only = has_flag(flags, RasmRhinoTextBoxFlagBitsReadOnly),
            };
        },
        control_of(face.control),
        flag_set_of<RasmRhinoTextBoxFlagBitsReadOnly>(face.flags));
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

// --- [PARTS]

auto constrain(CRhinoGripUserInterfaceObject&, std::monostate) noexcept -> void {}

template <typename Geometry>
    requires requires(CRhinoGripUserInterfaceObject& grip, const Geometry& geometry) { grip.Constrain(geometry); }
auto constrain(CRhinoGripUserInterfaceObject& grip, const Geometry& geometry) -> void {
    grip.Constrain(geometry);
}

auto constrain(CRhinoGripUserInterfaceObject& grip, const std::shared_ptr<const ON_Curve>& curve) -> void { grip.Constrain(*curve); }

auto bind(CRhinoUserInterfaceObject& object, Unbound) -> void {
    object.BindToActiveViewport(false);
    object.BindToViewport(0U);
}

auto bind(CRhinoUserInterfaceObject& object, ActiveViewport) -> void {
    object.BindToActiveViewport(true);
    object.BindToViewport(0U);
}

auto bind(CRhinoUserInterfaceObject& object, const BoundViewport& viewport) -> void {
    object.BindToActiveViewport(false);
    object.BindToViewport(viewport.serial);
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

}

// --- [DECODING]

auto definition_of(const RasmRhinoUserInterfaceDefinition& face, std::size_t value_count) -> std::expected<Definition, Refusal> {
    return build_from(
        [&face](Properties properties, std::vector<Curve> curves, Binding binding, std::uint32_t events, RasmRhinoUserInterfaceFlags flags) {
            return Definition{
                .properties = std::move(properties),
                .curves = std::move(curves),
                .tooltip = *static_cast<const ON_wString*>(face.tooltip),
                .cursor = (__bridge HCURSOR)face.cursor,
                .binding = binding,
                .kind = face.kind,
                .events = events,
                .order = face.order,
                .visible = has_flag(flags, RasmRhinoUserInterfaceFlagBitsVisible),
            };
        },
        properties_of(face.kind, face.properties),
        elements_of(face.curves, face.curve_count).and_then([value_count](std::span<const RasmRhinoUserInterfaceCurve> curves) { return decode_each(curves, std::bind_back(curve_of, value_count)); }),
        binding_of(face.binding, face.viewport),
        (face.events & ~known_events) == 0U ? std::expected<std::uint32_t, Refusal>{face.events} : std::unexpected{Refusal::Invalid},
        flag_set_of<RasmRhinoUserInterfaceFlagBitsVisible>(face.flags));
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

auto command_result_of(RasmRhinoCommandResult result) noexcept -> std::expected<CRhinoCommand::result, Refusal> {
    switch (result) {
    case RasmRhinoCommandResultSuccess:
    case RasmRhinoCommandResultCancel:
    case RasmRhinoCommandResultNothing:
    case RasmRhinoCommandResultFailure:
    case RasmRhinoCommandResultUnknownCommand:
    case RasmRhinoCommandResultCancelModelessDialog:
    case RasmRhinoCommandResultExitRhino:
        return static_cast<CRhinoCommand::result>(result);
    }
    return std::unexpected{Refusal::Invalid};
}

// --- [ENCODING]

auto mouse_of(const CRhinoMouseEventArgs& mouse, const ON_2fPoint& client) -> RasmRhinoMouse {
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
        .position = std::bit_cast<RasmRhinoPoint2f>(mouse.MousePositionLP()),
        .device = std::bit_cast<RasmRhinoPoint2f>(mouse.MousePositionDP()),
        .client = std::bit_cast<RasmRhinoPoint2f>(client),
        .dpi_scale = mouse.DpiScale(),
    };
}

auto state_of(const CRhinoUserInterfaceObject& object) -> RasmRhinoUserInterfaceState {
    const CRhinoViewport* const viewport = CRhinoViewport::FromRuntimeSerialNumber(object.IsBoundToViewport());
    return {
        .viewport = std::bit_cast<RasmRhinoUuid>(viewport == nullptr ? ON_nil_uuid : viewport->ViewportId()),
        .order = object.DisplayOrder(),
        .flags = flag_of(object.HasMouseCapture(), RasmRhinoUserInterfaceStateFlagBitsMouseCapture) | flag_of(object.HasKeyboardFocus(), RasmRhinoUserInterfaceStateFlagBitsKeyboardFocus)
                 | flag_of(object.ReceivesMouseWheelEvents(), RasmRhinoUserInterfaceStateFlagBitsMouseWheel)
                 | flag_of(object.ReceivesTrackpadScrollEvents(), RasmRhinoUserInterfaceStateFlagBitsTrackpadScroll),
    };
}

// --- [CONFIGURATION]

auto configure(CRhinoUserInterfaceObject& object, const Definition& definition) -> void {
    object.SetTooltip(definition.tooltip);
    object.SetCursor(definition.cursor);
    definition.binding.visit([&object](const auto& binding) { bind(object, binding); });
    object.SetDisplayOrder(definition.order);
    object.SetVisible(definition.visible);
}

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
    grip.SetGripDirection(properties.direction);
    configure(grip, properties.grip);
    grip.SetDirectionLineLength(properties.line_length);
    grip.SetArrowRadius(properties.arrow_radius);
    grip.SetArrowShape(properties.arrow_shape);
    grip.SetAsOneWay(properties.one_way);
    grip.SetGripPointVisible(properties.grip_point_visible);
}

auto configure(CRhinoRotationGripUserInterfaceObject& grip, const RotationGripProperties& properties) -> void {
    grip.SetPlane(properties.plane);
    configure(grip, properties.grip);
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

auto configure(CRhinoUserInterfaceTextBox& box, const TextBoxProperties& properties) -> void {
    configure(box, properties.control);
    box.SetText(properties.text);
    box.SetPlaceholderText(properties.placeholder);
    box.SetBorderColor(properties.border);
    box.SetSelectionColor(properties.selection);
    box.SetMaximumLength(properties.maximum_length);
    box.SetReadOnly(properties.read_only);
}

}
