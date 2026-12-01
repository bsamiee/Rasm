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
#include <tuple>
#include <utility>

#include "runtime/handles.hpp"
#include "runtime/interop.hpp"
#include "runtime/session.hpp"
#include "widgets/state.hpp"
#include "widgets/widgets.h"

namespace rasm::rhino::widgets {

// --- [SERVICES] ------------------------------------------------------------------------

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
    : engine_{std::move(engine)}, frame_{frame} {}

DefinedWidget::DefinedWidget(const DefinedWidget& other)
    : engine_{other.engine_}, frame_{other.frame_} {
    CRhinoWidget::operator=(other);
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
    const bool attached = engine_->attached(*this);
    engine_->detach(*this);
    engine_ = other->engine_;
    frame_ = other->frame_;
    if (attached) {
        engine_->attach(*this);
    }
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
    bool snapped = DrawCache().SnapTo(context, event, local);
    for (const Primitive& primitive : engine_->definition().primitives) {
        if (primitive.shape.visit(SnapShapes{})
                .transform([&context, &event, &placement](const SnapShape& shape) { return RhCheckObjectSnapPoints(shape.geometry, context, event, placement * shape.xform); })
                .value_or(false)) {
            snapped = true;
        }
    }
    return snapped;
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

auto DefinedWidget::GetGripPoints(ON_3dPointArray& points) const -> void { static_cast<ON_SimpleArray<ON_3dPoint>&>(points) = simple_array_of(engine_->definition().grips, &Grip::location); }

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
    return geometry_at(moved * frame_).release();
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

auto DefinedWidget::DrawFeedback(const ON_Xform& xform, CRhinoDisplayPipeline& pipeline) const -> void {
    pipeline.PushModelTransform(xform * pipeline.ModelTransform());
    Draw(pipeline);
    pipeline.PopModelTransform();
}

auto DefinedWidget::UpdateFeedbackManager(const CRhinoWidgetGeometry&, const ON_Xform&) const -> void {}

// --- [DEFINITION]

auto DefinedWidget::redefine() -> void {
    if (m_geometry != nullptr) {
        SetTextureTransparency(engine_->definition().transparency);
    }
    UpdateBoundingBox();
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

auto DefinedWidget::event_of(RasmRhinoWidgetEventKind kind, RasmRhinoWidgetInput input, RasmRhinoXform& answer) const -> RasmRhinoWidgetEvent {
    return {
        .kind = kind,
        .object = {.document = document_serial().value_or(CRhinoDoc::NullRuntimeSerialNumber), .id = std::bit_cast<RasmRhinoUuid>(ModelObjectId())},
        .input = input,
        .answer = &answer,
    };
}

auto DefinedWidget::document_serial() const -> std::optional<unsigned int> {
    const CRhinoDoc* const document = Document();
    return document == nullptr ? std::nullopt : std::optional{document->RuntimeSerialNumber()};
}

auto DefinedWidget::notify(RasmRhinoWidgetEventKind kind, RasmRhinoWidgetInput input) const -> void {
    const std::shared_ptr<WidgetEngine> engine = engine_;
    RasmRhinoXform answer = std::bit_cast<RasmRhinoXform>(frame_);
    std::ignore = engine->ask(event_of(kind, input, answer));
}

auto DefinedWidget::ask(RasmRhinoWidgetEventKind kind, RasmRhinoWidgetInput input) const -> std::optional<ON_Xform> {
    const std::shared_ptr<WidgetEngine> engine = engine_;
    RasmRhinoXform answer = std::bit_cast<RasmRhinoXform>(frame_);
    const std::optional<unsigned int> document = document_serial();
    const unsigned int serial = RuntimeSerialNumber();
    const RasmRhinoStatus status = engine->ask(event_of(kind, input, answer));
    const ON_Xform answered = std::bit_cast<ON_Xform>(answer);
    const bool present = !document || (CRhinoObject::FromRuntimeSerialNumber(*document, serial) == this && !IsDeleted());
    return status == RasmRhinoStatusDone && present && answered.IsValid() ? std::optional{answered} : std::nullopt;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto validate(const ON_Xform& frame) -> std::expected<void, Refusal> { return frame.IsValid() ? std::expected<void, Refusal>{} : std::unexpected{Refusal::Invalid}; }

auto insert_widget(CRhinoDoc& document, const ON_Xform& frame, const std::shared_ptr<WidgetEngine>& engine) -> std::expected<ON_UUID, Refusal> {
    const ON_UUID id = RhCreateWidget(document, std::make_unique<DefinedWidget>(engine, frame).release());
    return ON_UuidIsNil(id) ? std::unexpected{Refusal::Declined} : std::expected<ON_UUID, Refusal>{id};
}

auto create_widget(const std::shared_ptr<State>& state, std::uint32_t document, const RasmRhinoWidgetDefinition& face, const ON_Xform& frame, const RasmRhinoWidgetCallbacks& callbacks)
    -> std::expected<Created, Refusal> {
    return validate(frame).and_then([&face] { return widget_definition_of(face); }).and_then([&state, document, &frame, &callbacks](WidgetDefinition definition) {
        return document_of(document).and_then([&state, &frame, &callbacks, &definition](CRhinoDoc& target) {
            return add<WidgetEngine>(state, std::move(definition), callbacks, std::bind_front(insert_widget, std::ref(target), std::cref(frame)));
        });
    });
}

auto redefine_engine(WidgetDefinition definition, const std::shared_ptr<WidgetEngine>& engine) -> void {
    engine->define(std::move(definition));
    for (const unsigned int serial : engine->live()) {
        if (const std::optional<DefinedWidget&> widget = engine->object(serial)) {
            widget->redefine();
        }
    }
}

auto define_widget(State& state, RasmRhinoHandle handle, const RasmRhinoWidgetDefinition& face) -> std::expected<void, Refusal> {
    return widget_definition_of(face).and_then(
        [&state, handle](WidgetDefinition definition) { return find<WidgetEngine>(state, handle).transform(std::bind_front(redefine_engine, std::move(definition))); });
}

auto find_associated(const CRhinoObject& object, ON_SimpleArray<ON_UUID>& ids) -> void {
    ON_SimpleArray<CRhinoWidget*> found;
    RhFindWidgetsAssociatedWithObject(object, found);
    ids = simple_array_of(found, [](const CRhinoWidget* widget) { return widget->ModelObjectId(); });
}

auto frame_of(const RasmRhinoObject& object) -> std::expected<RasmRhinoXform, Refusal> {
    return object_of(object).and_then([](const CRhinoObject& found) { return cast<CRhinoWidget>(found); }).and_then([](const CRhinoWidget& widget) -> std::expected<RasmRhinoXform, Refusal> {
        ON_Xform frame = ON_Xform::IdentityTransformation;
        return widget.GetXformTrans(frame) ? std::expected<RasmRhinoXform, Refusal>{std::bit_cast<RasmRhinoXform>(frame)} : std::unexpected{Refusal::Declined};
    });
}

template <std::invocable<ON_3dPointArray&> Fill>
auto fill(ON_3dPointArray& points, Fill fill) -> std::expected<void, Refusal> {
    points.Empty();
    std::invoke(fill, points);
    return {};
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

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus rasm_rhino_widgets_create(RasmRhinoSession* _Nonnull session,
                                                     uint32_t document,
                                                     const RasmRhinoWidgetDefinition* _Nonnull definition,
                                                     RasmRhinoXform frame,
                                                     RasmRhinoWidgetCallbacks callbacks,
                                                     RasmRhinoWidgetHandle* _Nonnull widget,
                                                     RasmRhinoUuid* _Nonnull id) noexcept {
    return status_of(create_widget(session->widgets, document, *definition, std::bit_cast<ON_Xform>(frame), callbacks).transform([widget, id](const Created& created) noexcept {
        *widget = {.handle = created.handle};
        *id = std::bit_cast<RasmRhinoUuid>(created.id);
    }));
}

extern "C" RasmRhinoStatus rasm_rhino_widgets_define(RasmRhinoSession* _Nonnull session, RasmRhinoWidgetHandle widget, const RasmRhinoWidgetDefinition* _Nonnull definition) noexcept {
    return status_of(define_widget(*session->widgets, widget.handle, *definition));
}

extern "C" RasmRhinoStatus rasm_rhino_widgets_delete(RasmRhinoSession* _Nonnull session, RasmRhinoWidgetHandle widget) noexcept {
    return status_of(remove<WidgetEngine>(session->widgets, widget.handle));
}

extern "C" RasmRhinoStatus rasm_rhino_widgets_find(RasmRhinoObject object, void* _Nonnull widgets) noexcept {
    return status_of(object_of(object).transform([widgets](const CRhinoObject& found) { find_associated(found, *static_cast<ON_SimpleArray<ON_UUID>*>(widgets)); }));
}

extern "C" RasmRhinoStatus rasm_rhino_widgets_frame_read(RasmRhinoObject widget, RasmRhinoXform* _Nonnull frame) noexcept { return status_of(frame_of(widget), *frame); }

extern "C" RasmRhinoStatus rasm_rhino_widgets_grip_layout_read(RasmRhinoWidgetLayout layout, void* _Nonnull points) noexcept {
    return status_of(lay_out(layout, *static_cast<ON_3dPointArray*>(points)));
}

}
