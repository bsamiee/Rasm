#include <rasm/rhino/widgets.h>

#include <algorithm>
#include <bit>
#include <concepts>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <string_view>
#include <utility>
#include <vector>

#include "../scripting/documents.hpp"
#include "../scripting/handles.hpp"
#include "../scripting/interop.hpp"
#include "../scripting/session.hpp"
#include "engines.hpp"

// --- [SERVICES] ------------------------------------------------------------------------

namespace rasm::rhino::widgets {

// --- [STATE]

namespace {

auto class_of(const ON_UUID& product, std::string_view name, const ON_ClassId& base) -> const ON_ClassId& {
    const ClassIdentity identity = class_identity(product, name);
    if (const ON_ClassId* const registered = ON_ClassId::ClassId(identity.id); registered != nullptr) {
        return *registered;
    }
    ON_String id;
    return *std::make_unique<ON_ClassId>(identity.name.c_str(), base.ClassName(), nullptr, ON_UuidToString(identity.id, id)).release();
}

}

State::State(const ON_UUID& product)
    : classes_{
          .widget = class_of(product, "DefinedWidget", ON_CLASS_RTTI(CRhinoWidget)),
          .geometry = class_of(product, "DefinedWidgetGeometry", ON_CLASS_RTTI(CRhinoWidgetGeometry)),
          .grip = class_of(product, "DefinedWidgetGrip", ON_CLASS_RTTI(CRhinoWidgetGrip)),
          .phantom = class_of(product, "DefinedPhantomObject", ON_CLASS_RTTI(CRhinoPhantomObject)),
      } {}

// --- [LIFETIME]

DefinedWidget::DefinedWidget(std::shared_ptr<WidgetEngine> engine, const ON_Xform& frame)
    : engine_{std::move(engine)}, frame_{frame} {
    SetTextureTransparency(engine_->definition().transparency);
}

DefinedWidget::DefinedWidget(const DefinedWidget& other)
    : engine_{other.engine_}, frame_{other.frame_} {
    CRhinoWidget::operator=(other);
    SetTextureTransparency(other.TextureTransparency());
}

DefinedWidget::~DefinedWidget() { engine_->detach(*this); }

// --- [IDENTITY]

auto DefinedWidget::ClassId() const -> const ON_ClassId* { return &engine_->classes().widget.get(); }

auto DefinedWidget::CopyFrom(const ON_Object* source) -> bool {
    const std::optional<const DefinedWidget&> other = source == nullptr ? std::nullopt : kind_of<const DefinedWidget>(*source, engine_->classes().widget);
    if (!other) {
        return false;
    }
    CRhinoWidget::operator=(*other);
    engine_->detach(*this);
    engine_ = other->engine_;
    frame_ = other->frame_;
    if (Document() != nullptr) {
        engine_->attach(*this);
    }
    SetTextureTransparency(other->TextureTransparency());
    return true;
}

auto DefinedWidget::Internal_DeepCopy() const -> ON_Object* { return std::make_unique<DefinedWidget>(*this).release(); }

auto DefinedWidget::ShortDescription(bool plural) const -> const wchar_t* {
    const Description& description = engine_->definition().description;
    return static_cast<const wchar_t*>(plural ? description.plural : description.singular);
}

// --- [SNAPPING]

namespace {

struct SnapShape {
    eRhSnapGeom geometry;
    ON_Xform xform;
};

struct SnapShapes {
    static auto operator()(const ON_Line&) -> std::optional<SnapShape> { return std::nullopt; }
    static auto operator()(const Arrow&) -> std::optional<SnapShape> { return std::nullopt; }
    static auto operator()(const DottedLine&) -> std::optional<SnapShape> { return std::nullopt; }
    static auto operator()(const ON_Arc&) -> std::optional<SnapShape> { return std::nullopt; }
    static auto operator()(const ON_Circle&) -> std::optional<SnapShape> { return std::nullopt; }
    static auto operator()(const ON_Ellipse&) -> std::optional<SnapShape> { return std::nullopt; }
    static auto operator()(const ClippingPlane&) -> std::optional<SnapShape> { return std::nullopt; }
    static auto operator()(const Text&) -> std::optional<SnapShape> { return std::nullopt; }
    static auto operator()(const PlaneTexture&) -> std::optional<SnapShape> { return std::nullopt; }
    static auto operator()(const SphereTexture&) -> std::optional<SnapShape> { return std::nullopt; }
    static auto operator()(const CylinderTexture&) -> std::optional<SnapShape> { return std::nullopt; }
    static auto operator()(const CylinderCapTexture&) -> std::optional<SnapShape> { return std::nullopt; }
    static auto operator()(const Box& box) -> std::optional<SnapShape> { return SnapShape{.geometry = sng_box, .xform = box.xform}; }
    static auto operator()(const Plane& plane) -> std::optional<SnapShape> { return SnapShape{.geometry = plane.capped ? sng_plane_uvw : sng_plane_uv, .xform = plane.xform}; }
    static auto operator()(const Cylinder& cylinder) -> std::optional<SnapShape> { return SnapShape{.geometry = sng_cylinder, .xform = cylinder.xform}; }
    static auto operator()(const Ellipsoid& ellipsoid) -> std::optional<SnapShape> { return SnapShape{.geometry = sng_sphere, .xform = ellipsoid.xform}; }
    static auto operator()(const Axes& axes) -> std::optional<SnapShape> { return SnapShape{.geometry = sng_axes, .xform = axes.xform}; }
};

auto local_of(const CRhinoWidget& widget) -> ON_Xform {
    ON_Xform local = ON_Xform::IdentityTransformation;
    widget.GetXformLocal(local);
    return local;
}

}

auto DefinedWidget::SnapTo(const CRhinoSnapContext& context, CRhinoSnapEvent& event) const -> bool {
    const ON_Xform local = local_of(*this);
    const ON_Xform placement = local * frame_;
    const bool cached = DrawCache().SnapTo(context, event, local);
    return std::ranges::fold_left(engine_->definition().primitives, cached, [&context, &event, &placement](bool snapped, const Primitive& primitive) {
        return primitive.shape.visit(SnapShapes{})
                   .transform([&context, &event, &placement](const SnapShape& shape) { return RhCheckObjectSnapPoints(shape.geometry, context, event, placement * shape.xform); })
                   .value_or(false)
               || snapped;
    });
}

// --- [EVENTS]

auto DefinedWidget::SetInterestObject(const UUID& object) const -> void {
    DrawCache().SetInterestObject(object);
    notify(RasmRhinoWidgetEventKindInterest, {.interest = std::bit_cast<RasmRhinoUuid>(object)});
}

auto DefinedWidget::OnWidgetDeleted() -> void { notify(RasmRhinoWidgetEventKindDeleted, {}); }

auto DefinedWidget::ApplyTransformation(const ON_Xform& xform) -> void {
    adopt(xform * frame_);
    if (const std::optional<ON_Xform> answered = ask(RasmRhinoWidgetEventKindTransformed, {.transformed = std::bit_cast<RasmRhinoXform>(xform)})) {
        adopt(*answered);
    }
}

auto DefinedWidget::SetGeometryWhenGripDropped(CRhinoWidgetGeometry& geometry, bool) -> void {
    const std::optional<DefinedWidgetGeometry&> dropped = kind_of<DefinedWidgetGeometry>(geometry, engine_->classes().geometry);
    if (!dropped) {
        return;
    }
    adopt(dropped->frame());
    if (const std::optional<ON_Xform> answered = ask(RasmRhinoWidgetEventKindDropped, {.dropped = {.grip = MovedGripIndex(), .frame = std::bit_cast<RasmRhinoXform>(frame_)}})) {
        adopt(*answered);
    }
}

// --- [GRIPS]

auto DefinedWidget::NewGrip(int index) const -> CRhinoWidgetGrip* { return std::make_unique<DefinedWidgetGrip>(engine_, index).release(); }

auto DefinedWidget::GripOriginIndex() const -> int { return engine_->definition().origin; }

auto DefinedWidget::GripOppositeIndex(int index, int count) const -> int {
    return grip_of(engine_->definition(), index).transform([](const Grip& grip) { return grip.opposite; }).value_or(CRhinoWidget::GripOppositeIndex(index, count));
}

auto DefinedWidget::GetGripPoints(ON_3dPointArray& points) const -> void {
    const std::vector<ON_3dPoint> locations = engine_->definition().grips | std::views::transform(&Grip::location) | std::ranges::to<std::vector>();
    points.Empty();
    points.Append(static_cast<int>(locations.size()), locations.data());
}

// --- [ASSOCIATION]

auto DefinedWidget::IsAssociatedWithObject(const CRhinoObject& object) const -> bool { return std::ranges::contains(engine_->definition().associated, object.ModelObjectId()); }

auto DefinedWidget::MovesWithAssociatedObjects() const -> bool { return engine_->definition().follows; }

// --- [GEOMETRY]

auto DefinedWidget::GetXformTrans(ON_Xform& frame) const -> bool {
    frame = frame_;
    return true;
}

auto DefinedWidget::AddToDrawCache(CRhinoWidgetGeometry& geometry) -> void { geometry.AddToDrawCache(DrawCache(), local_of(*this), ModelObjectId()); }

auto DefinedWidget::NewGeometry() const -> CRhinoWidgetGeometry* { return geometry_at(frame_).release(); }

auto DefinedWidget::NewGeometryForMovedGrip(const CRhinoWidgetGrip& grip) const -> CRhinoWidgetGeometry* {
    const ON_Xform moved = [this, &grip] {
        ON_Xform xform = ON_Xform::IdentityTransformation;
        CalculateXformForMovedGrip(grip, xform);
        return xform;
    }();
    std::unique_ptr<DefinedWidgetGeometry> geometry = geometry_at(frame_);
    geometry->Transform(moved);
    return geometry.release();
}

auto DefinedWidget::geometry_at(const ON_Xform& frame) const -> std::unique_ptr<DefinedWidgetGeometry> {
    const CRhinoDoc* const document = Document();
    return std::make_unique<DefinedWidgetGeometry>(engine_, frame, document == nullptr ? std::nullopt : std::optional<const CRhinoDoc&>{*document});
}

auto DefinedWidget::adopt(const ON_Xform& frame) -> void {
    frame_ = frame;
    if (m_geometry == nullptr) {
        return;
    }
    if (const std::optional<DefinedWidgetGeometry&> geometry = kind_of<DefinedWidgetGeometry>(Geometry(), engine_->classes().geometry)) {
        geometry->place(frame);
    }
}

// --- [FEEDBACK]

auto DefinedWidget::DrawFeedback(const ON_Xform&, CRhinoDisplayPipeline&) const -> void {}

auto DefinedWidget::UpdateFeedbackManager(const CRhinoWidgetGeometry&, const ON_Xform&) const -> void {}

// --- [DEFINITION]

auto DefinedWidget::redefine() -> void {
    SetTextureTransparency(engine_->definition().transparency);
    RefreshGrips();
}

// --- [DOCUMENT]

auto DefinedWidget::AddToDocNotification() -> void {
    CRhinoWidget::AddToDocNotification();
    engine_->attach(*this);
}

auto DefinedWidget::DeleteFromDocNotification() -> void {
    engine_->detach(*this);
    CRhinoWidget::DeleteFromDocNotification();
}

// --- [CALLBACKS]

namespace {

auto dispatch(const WidgetEngine& engine, const RasmRhinoWidgetEvent& event) -> RasmRhinoStatus {
    return engine.callbacks().transform([&event](const RasmRhinoWidgetCallbacks& callbacks) { return callbacks.on(callbacks.context, &event); }).value_or(RasmRhinoStatusDeclined);
}

}

auto DefinedWidget::event_of(RasmRhinoWidgetEventKind kind, RasmRhinoWidgetInput input, RasmRhinoXform& answer) const -> RasmRhinoWidgetEvent {
    const CRhinoDoc* const document = Document();
    return {
        .kind = kind,
        .object = {.document = document == nullptr ? 0U : document->RuntimeSerialNumber(), .id = std::bit_cast<RasmRhinoUuid>(ModelObjectId())},
        .input = input,
        .answer = &answer,
    };
}

auto DefinedWidget::notify(RasmRhinoWidgetEventKind kind, RasmRhinoWidgetInput input) const -> void {
    const std::shared_ptr<WidgetEngine> engine = engine_;
    RasmRhinoXform answer = std::bit_cast<RasmRhinoXform>(frame_);
    const RasmRhinoWidgetEvent event = event_of(kind, input, answer);
    if (const std::optional<RasmRhinoWidgetCallbacks> callbacks = engine->callbacks()) {
        callbacks->on(callbacks->context, &event);
    }
}

auto DefinedWidget::ask(RasmRhinoWidgetEventKind kind, RasmRhinoWidgetInput input) const -> std::optional<ON_Xform> {
    const std::shared_ptr<WidgetEngine> engine = engine_;
    RasmRhinoXform answer = std::bit_cast<RasmRhinoXform>(frame_);
    const RasmRhinoWidgetEvent event = event_of(kind, input, answer);
    const unsigned int serial = RuntimeSerialNumber();
    const RasmRhinoStatus status = dispatch(*engine, event);
    const ON_Xform answered = std::bit_cast<ON_Xform>(answer);
    const bool present = event.object.document == 0U || CRhinoObject::FromRuntimeSerialNumber(event.object.document, serial) == this;
    return status == RasmRhinoStatusDone && present && answered.IsValid() ? std::optional{answered} : std::nullopt;
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace rasm::rhino::widgets {

namespace {

#pragma clang unsafe_buffer_usage begin
template <typename Element>
auto elements_of(const ON_SimpleArray<Element>& array [[clang::lifetimebound]]) noexcept -> std::span<const Element> {
    return {array.Array(), array.UnsignedCount()};
}
#pragma clang unsafe_buffer_usage end

template <std::invocable<ON_3dPointArray&> Fill>
auto fill(ON_3dPointArray& points, Fill fill) -> std::expected<void, Refusal> {
    points.Empty();
    std::invoke(fill, points);
    return {};
}

auto validate(const ON_Xform& frame) -> std::expected<void, Refusal> { return frame.IsValid() ? std::expected<void, Refusal>{} : std::unexpected{Refusal::Invalid}; }

auto create_object(State& state, CRhinoDoc& document, const ON_Xform& frame, const Enlisted<WidgetEngine>& enlisted) -> std::expected<Created, Refusal> {
    const ON_UUID id = RhCreateWidget(document, std::make_unique<DefinedWidget>(enlisted.engine, frame).release());
    if (!ON_UuidIsNil(id)) {
        return Created{.handle = enlisted.handle, .id = id};
    }
    enlisted.engine->disarm();
    state.retire<WidgetEngine>(enlisted.handle);
    return std::unexpected{Refusal::Declined};
}

auto create(State& state, std::uint32_t document, const RasmRhinoWidgetDefinition& face, const ON_Xform& frame, const RasmRhinoWidgetCallbacks& callbacks) -> std::expected<Created, Refusal> {
    return validate(frame).and_then([&face] { return widget_definition_of(face); }).and_then([&state, document, &frame, &callbacks](WidgetDefinition definition) {
        return document_of(document).and_then([&state, &frame, &callbacks, &definition](CRhinoDoc& target) {
            return state.enlist<WidgetEngine>(std::move(definition), callbacks).and_then(std::bind_front(create_object, std::ref(state), std::ref(target), std::cref(frame)));
        });
    });
}

auto redefine_engine(WidgetDefinition definition, const std::shared_ptr<WidgetEngine>& engine) -> void {
    engine->define(std::move(definition));
    for (DefinedWidget* const widget : engine->live()) {
        widget->redefine();
    }
}

auto define(State& state, RasmRhinoHandle handle, const RasmRhinoWidgetDefinition& face) -> std::expected<void, Refusal> {
    return widget_definition_of(face).and_then(
        [&state, handle](WidgetDefinition definition) { return state.find<WidgetEngine>(handle).transform(std::bind_front(redefine_engine, std::move(definition))); });
}

auto find_associated(const CRhinoObject& object, ON_SimpleArray<ON_UUID>& ids) -> void {
    ON_SimpleArray<CRhinoWidget*> found;
    RhFindWidgetsAssociatedWithObject(object, found);
    const std::vector<ON_UUID> identifiers = elements_of(found) | std::views::transform([](CRhinoWidget* const& widget) { return widget->ModelObjectId(); }) | std::ranges::to<std::vector>();
    ids.Empty();
    ids.Append(static_cast<int>(identifiers.size()), identifiers.data());
}

auto frame_of(const RasmRhinoObject& object) -> std::expected<RasmRhinoXform, Refusal> {
    return object_of(object).and_then([](const CRhinoObject& found) { return cast<CRhinoWidget>(found); }).and_then([](const CRhinoWidget& widget) -> std::expected<RasmRhinoXform, Refusal> {
        ON_Xform frame = ON_Xform::IdentityTransformation;
        return widget.GetXformTrans(frame) ? std::expected<RasmRhinoXform, Refusal>{std::bit_cast<RasmRhinoXform>(frame)} : std::unexpected{Refusal::Declined};
    });
}

auto lay_out(RasmRhinoWidgetLayout layout, ON_3dPointArray& points) -> std::expected<void, Refusal> {
    switch (layout) {
    case RasmRhinoWidgetLayoutBox:
        return fill(points, RhGetGripPoints_Box);
    case RasmRhinoWidgetLayoutSphere:
        return fill(points, RhGetGripPoints_Sphere);
    case RasmRhinoWidgetLayoutCylinder:
        return fill(points, RhGetGripPoints_Cylinder);
    case RasmRhinoWidgetLayoutPlaneUv:
        return fill(points, RhGetGripPoints_Plane_UV);
    case RasmRhinoWidgetLayoutPlaneUvw:
        return fill(points, RhGetGripPoints_Plane_UVW);
    }
    return std::unexpected{Refusal::Invalid};
}

}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

RasmRhinoStatus rasm_rhino_widgets_widget_create(RasmRhinoSession* _Nonnull session,
                                                 uint32_t document,
                                                 const RasmRhinoWidgetDefinition* _Nonnull definition,
                                                 RasmRhinoXform frame,
                                                 RasmRhinoWidgetCallbacks callbacks,
                                                 RasmRhinoWidgetHandle* _Nonnull widget,
                                                 RasmRhinoUuid* _Nonnull id) noexcept {
    return rasm::rhino::status_of(rasm::rhino::widgets::create(*session->widgets, document, *definition, std::bit_cast<ON_Xform>(frame), callbacks)
                                      .transform([widget, id](const rasm::rhino::widgets::Created& created) noexcept {
                                          *widget = {.handle = created.handle};
                                          *id = std::bit_cast<RasmRhinoUuid>(created.id);
                                      }));
}

RasmRhinoStatus rasm_rhino_widgets_widget_define(RasmRhinoSession* _Nonnull session, RasmRhinoWidgetHandle widget, const RasmRhinoWidgetDefinition* _Nonnull definition) noexcept {
    return rasm::rhino::status_of(rasm::rhino::widgets::define(*session->widgets, widget.handle, *definition));
}

RasmRhinoStatus rasm_rhino_widgets_widget_delete(RasmRhinoSession* _Nonnull session, RasmRhinoWidgetHandle widget) noexcept {
    return rasm::rhino::status_of(session->widgets->remove<rasm::rhino::widgets::WidgetEngine>(widget.handle));
}

RasmRhinoStatus rasm_rhino_widgets_widget_find(RasmRhinoObject object, void* _Nonnull widgets) noexcept {
    return rasm::rhino::status_of(
        rasm::rhino::object_of(object).transform([widgets](const CRhinoObject& found) { rasm::rhino::widgets::find_associated(found, *static_cast<ON_SimpleArray<ON_UUID>*>(widgets)); }));
}

RasmRhinoStatus rasm_rhino_widgets_widget_frame(RasmRhinoObject widget, RasmRhinoXform* _Nonnull frame) noexcept { return rasm::rhino::status_of(rasm::rhino::widgets::frame_of(widget), *frame); }

RasmRhinoStatus rasm_rhino_widgets_grip_layout(RasmRhinoWidgetLayout layout, void* _Nonnull points) noexcept {
    return rasm::rhino::status_of(rasm::rhino::widgets::lay_out(layout, *static_cast<ON_3dPointArray*>(points)));
}
