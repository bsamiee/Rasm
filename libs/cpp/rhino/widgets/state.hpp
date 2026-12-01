#pragma once

#include <algorithm>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <tuple>
#include <type_traits>
#include <utility>
#include <variant>
#include <vector>

#include "rhino/runtime/callbacks.hpp"
#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/status.hpp"
#include "rhino/widgets/widgets.h"

namespace rasm::rhino::widgets {

// --- [MODELS] --------------------------------------------------------------------------

struct Arrow {
    ON_Line line;
};

struct DottedLine {
    ON_Line line;
};

struct ClippingPlane {
    ON_3dPoint corner_a;
    ON_3dPoint corner_b;
    ON_3dPoint corner_c;
    ON_3dPoint corner_d;
};

struct Text {
    ON_Plane plane;
    ON_wString text;
    double height;
};

template <typename Surface>
struct SurfaceTexture {
    Surface surface;
    ON_Texture texture;
    ON_Interval horizontal;
    ON_Interval vertical;
    double transparency;
};

struct CylinderTexture {
    ON_Cylinder cylinder;
    ON_Texture texture;
    ON_Interval horizontal;
    double transparency;
};

struct CylinderCapTexture {
    ON_Cylinder cylinder;
    ON_Texture texture;
    double transparency;
    bool top;
};

struct UnitShape {
    ON_Xform xform;
    std::vector<ON_Texture> textures;
};

struct Box {
    UnitShape unit;
};

struct Plane {
    UnitShape unit;
    CRhinoWidgetGeometry::eDrawNormal normal;
    bool capped;
};

struct Cylinder {
    UnitShape unit;
    std::optional<CRhinoWidgetGeometry::CSweep> sweep;
    bool capped;
};

struct Ellipsoid {
    UnitShape unit;
    std::optional<CRhinoWidgetGeometry::CSweep> sweep;
};

struct Axes {
    ON_Xform xform;
};

using Shape = std::variant<ON_Line,
                           Arrow,
                           DottedLine,
                           ON_Arc,
                           ON_Circle,
                           ON_Ellipse,
                           ClippingPlane,
                           Text,
                           SurfaceTexture<ON_Plane>,
                           SurfaceTexture<ON_Sphere>,
                           CylinderTexture,
                           CylinderCapTexture,
                           Box,
                           Plane,
                           Cylinder,
                           Ellipsoid,
                           Axes>;

struct Primitive {
    Shape shape;
    std::optional<CRhWidgetDrawAttr> style;
    ON_UUID object;
};

struct Grip {
    Constraint constraint;
    std::vector<ON_3dPoint> snaps;
    ON_3dPoint location;
    ON_Color color;
    int opposite;
};

struct Description {
    ON_wString singular;
    ON_wString plural;
};

struct WidgetDefinition {
    std::vector<Primitive> primitives;
    std::vector<Grip> grips;
    std::vector<ON_UUID> associated;
    Description description;
    double transparency;
    int origin;
    bool follows;
};

struct PhantomDefinition {
    std::vector<ON_NurbsCurve> curves;
    std::vector<ON_3dPoint> points;
    std::optional<Description> description;
    ON_BoundingBox box;
};

struct Created {
    RasmRhinoHandle handle;
    ON_UUID id;
};

// --- [SERVICES] ------------------------------------------------------------------------

struct Classes {
    std::reference_wrapper<const ON_ClassId> widget;
    std::reference_wrapper<const ON_ClassId> geometry;
    std::reference_wrapper<const ON_ClassId> grip;
    std::reference_wrapper<const ON_ClassId> phantom;
};

class State;

template <typename Definition, Releasing Callbacks, typename Object>
class Engine {
public:
    using DefinitionType = Definition;
    using CallbacksType = Callbacks;

    Engine(Definition definition, Classes classes, std::weak_ptr<State> state, RasmRhinoHandle handle)
        : definition_{std::move(definition)}, classes_{classes}, state_{std::move(state)}, handle_{handle} {}

    Engine(const Engine&) = delete("objects Rhino holds share one engine by address");
    Engine(Engine&&) = delete("objects Rhino holds share one engine by address");
    auto operator=(const Engine&) -> Engine& = delete("objects Rhino holds share one engine by address");
    auto operator=(Engine&&) -> Engine& = delete("objects Rhino holds share one engine by address");

    ~Engine();

    // --- [DEFINITION]

    auto definition() const noexcept [[clang::lifetimebound]] -> const Definition& { return definition_; }

    auto classes() const noexcept [[clang::lifetimebound]] -> const Classes& { return classes_; }

    auto define(Definition definition) -> void { definition_ = std::move(definition); }

    // --- [CALLBACKS]

    template <typename Event>
        requires Answering<Callbacks, Event>
    auto ask(const Event& event) const -> RasmRhinoStatus;

    template <typename Event>
        requires Answering<Callbacks, Event>
    auto notify(const Event& event) const -> void;

    // --- [OBJECTS]

    auto attach(Object& object) -> void {
        if (!std::ranges::contains(live_, &object)) {
            live_.push_back(&object);
        }
    }

    auto detach(const Object& object) noexcept -> void { std::erase(live_, &object); }

    auto attached(const Object& object) const noexcept -> bool { return std::ranges::contains(live_, &object); }

    auto live() const -> std::vector<unsigned int> { return live_ | std::views::transform(&Object::RuntimeSerialNumber) | std::ranges::to<std::vector>(); }

    auto object(unsigned int serial) const -> std::optional<Object&> {
        const auto found = std::ranges::find(live_, serial, &Object::RuntimeSerialNumber);
        return found == live_.end() ? std::nullopt : std::optional<Object&>{**found};
    }

private:
    Definition definition_;
    Classes classes_;
    std::weak_ptr<State> state_;
    RasmRhinoHandle handle_;
    std::vector<Object*> live_;
};

class DefinedWidget;
class DefinedPhantomObject;

using WidgetEngine = Engine<WidgetDefinition, RasmRhinoWidgetCallbacks, DefinedWidget>;
using PhantomEngine = Engine<PhantomDefinition, RasmRhinoPhantomCallbacks, DefinedPhantomObject>;

template <typename EngineType>
struct Record {
    Registration<typename EngineType::CallbacksType> registration;
    std::weak_ptr<EngineType> engine;
};

class State {
public:
    explicit State(const ON_UUID& product);

    State(const State&) = delete("engines remove their registration through this state's pools");
    State(State&&) = delete("engines remove their registration through this state's pools");
    auto operator=(const State&) -> State& = delete("engines remove their registration through this state's pools");
    auto operator=(State&&) -> State& = delete("engines remove their registration through this state's pools");

    ~State() = default;

    auto classes() const noexcept [[clang::lifetimebound]] -> const Classes& { return classes_; }

    template <typename EngineType>
    auto pool() noexcept [[clang::lifetimebound]] -> Pool<Record<EngineType>>& {
        return std::get<Pool<Record<EngineType>>>(pools_);
    }

    template <typename EngineType>
    auto callbacks(RasmRhinoHandle handle) const -> std::optional<Registration<typename EngineType::CallbacksType>> {
        return registration_of(std::get<Pool<Record<EngineType>>>(pools_), handle, &Record<EngineType>::registration);
    }

private:
    Classes classes_;
    std::tuple<Pool<Record<WidgetEngine>>, Pool<Record<PhantomEngine>>> pools_;
};

template <typename Definition, Releasing Callbacks, typename Object>
Engine<Definition, Callbacks, Object>::~Engine() {
    if (const std::shared_ptr<State> state = state_.lock()) {
        static_cast<void>(state->pool<Engine>().remove(handle_));
    }
}

template <typename Definition, Releasing Callbacks, typename Object>
template <typename Event>
    requires Answering<Callbacks, Event>
auto Engine<Definition, Callbacks, Object>::ask(const Event& event) const -> RasmRhinoStatus {
    return rhino::ask(state_, &State::callbacks<Engine>, handle_, event);
}

template <typename Definition, Releasing Callbacks, typename Object>
template <typename Event>
    requires Answering<Callbacks, Event>
auto Engine<Definition, Callbacks, Object>::notify(const Event& event) const -> void {
    static_cast<void>(rhino::ask(state_, &State::callbacks<Engine>, handle_, event));
}

class DefinedWidgetGeometry final : public CRhinoWidgetGeometry {
public:
    DefinedWidgetGeometry(std::shared_ptr<WidgetEngine> engine, const ON_Xform& frame, int moved_grip, std::optional<const CRhinoDoc&> document);
    DefinedWidgetGeometry(const DefinedWidgetGeometry& other);

    DefinedWidgetGeometry(DefinedWidgetGeometry&&) = delete("Rhino duplicates widget geometry through Internal_DeepCopy alone");
    auto operator=(const DefinedWidgetGeometry&) -> DefinedWidgetGeometry& = delete("geometry copies through CopyFrom, which tests the class identity first");
    auto operator=(DefinedWidgetGeometry&&) -> DefinedWidgetGeometry& = delete("geometry copies through CopyFrom, which tests the class identity first");

    ~DefinedWidgetGeometry() override;

    // --- [IDENTITY]

    auto ClassId() const -> const ON_ClassId* override;
    auto CopyFrom(const ON_Object* source) -> bool override;

    // --- [GEOMETRY]

    auto Transform(const ON_Xform& xform) -> bool override;
    auto AddToDrawCache(IRhWidgetDrawCache& cache, const ON_Xform& local, const UUID& object) -> bool override;

    // --- [FRAME]

    auto frame() const noexcept [[clang::lifetimebound]] -> const ON_Xform&;
    auto place(const ON_Xform& frame) noexcept -> void;
    auto moved_grip() const noexcept -> int;

private:
    auto Internal_DeepCopy() const -> ON_Object* override;

    std::shared_ptr<WidgetEngine> engine_;
    ON_Xform frame_;
    int moved_grip_;
};

class DefinedWidgetGrip final : public CRhinoWidgetGrip {
public:
    DefinedWidgetGrip(std::shared_ptr<WidgetEngine> engine, int index);
    DefinedWidgetGrip(const DefinedWidgetGrip& other);

    DefinedWidgetGrip(DefinedWidgetGrip&&) = delete("Rhino duplicates grips through Internal_DeepCopy alone");
    auto operator=(const DefinedWidgetGrip&) -> DefinedWidgetGrip& = delete("grips copy through CopyFrom, which tests the class identity first");
    auto operator=(DefinedWidgetGrip&&) -> DefinedWidgetGrip& = delete("grips copy through CopyFrom, which tests the class identity first");

    ~DefinedWidgetGrip() override;

    // --- [IDENTITY]

    auto ClassId() const -> const ON_ClassId* override;
    auto CopyFrom(const ON_Object* source) -> bool override;
    auto index() const noexcept -> int;

    // --- [DRAGGING]

    auto DragGrip(CRhinoViewport& viewport, ON_Line line, ON_3dVector delta) -> void override;

private:
    auto Internal_DeepCopy() const -> ON_Object* override;

    std::shared_ptr<WidgetEngine> engine_;
    int index_;
};

class DefinedWidget final : public CRhinoWidget {
public:
    DefinedWidget(std::shared_ptr<WidgetEngine> engine, const ON_Xform& frame);
    DefinedWidget(const DefinedWidget& other);

    DefinedWidget(DefinedWidget&&) = delete("Rhino duplicates widgets through Internal_DeepCopy alone");
    auto operator=(const DefinedWidget&) -> DefinedWidget& = delete("widgets copy through CopyFrom, which tests the class identity first");
    auto operator=(DefinedWidget&&) -> DefinedWidget& = delete("widgets copy through CopyFrom, which tests the class identity first");

    ~DefinedWidget() override;

    // --- [IDENTITY]

    auto ClassId() const -> const ON_ClassId* override;
    auto CopyFrom(const ON_Object* source) -> bool override;
    auto ShortDescription(bool plural) const -> const wchar_t* override;

    // --- [SNAPPING]

    auto SnapTo(const CRhinoSnapContext& context, CRhinoSnapEvent& event) const -> bool override;

    // --- [EVENTS]

    auto SetInterestObject(const UUID& object) const -> void override;
    auto OnWidgetDeleted() -> void override;
    auto ApplyTransformation(const ON_Xform& xform) -> void override;
    auto SetGeometryWhenGripDropped(CRhinoWidgetGeometry& geometry, bool decal) -> void override;

    // --- [GRIPS]

    auto NewGrip(int index) const -> CRhinoWidgetGrip* override;
    auto GripOriginIndex() const -> int override;
    auto GripOppositeIndex(int index, int count) const -> int override;
    auto GetGripPoints(ON_3dPointArray& points) const -> void override;

    // --- [ASSOCIATION]

    auto IsAssociatedWithObject(const CRhinoObject& object) const -> bool override;
    auto MovesWithAssociatedObjects() const -> bool override;

    // --- [GEOMETRY]

    auto GetXformTrans(ON_Xform& frame) const -> bool override;
    auto AddToDrawCache(CRhinoWidgetGeometry& geometry) -> void override;
    auto NewGeometry() const -> CRhinoWidgetGeometry* override;
    auto NewGeometryForMovedGrip(const CRhinoWidgetGrip& grip) const -> CRhinoWidgetGeometry* override;

    // --- [FEEDBACK]

    auto DrawFeedback(const ON_Xform& xform, CRhinoDisplayPipeline& pipeline) const -> void override;
    auto UpdateFeedbackManager(const CRhinoWidgetGeometry& geometry, const ON_Xform& local) const -> void override;

    // --- [DEFINITION]

    auto redefine() -> void;

protected:
    auto AddToDocNotification() -> void override;
    auto DeleteFromDocNotification() -> void override;

private:
    auto Internal_DeepCopy() const -> ON_Object* override;
    auto geometry_at(const ON_Xform& frame, int moved_grip) const -> std::unique_ptr<DefinedWidgetGeometry>;
    auto adopt(const ON_Xform& frame) -> void;
    auto document_serial() const -> std::optional<unsigned int>;
    auto event_of(RasmRhinoWidgetEventKind kind, RasmRhinoWidgetInput input, RasmRhinoXform& answer) const -> RasmRhinoWidgetEvent;
    auto notify(RasmRhinoWidgetEventKind kind, RasmRhinoWidgetInput input) const -> void;
    auto ask(RasmRhinoWidgetEventKind kind, RasmRhinoWidgetInput input) const -> std::optional<ON_Xform>;

    std::shared_ptr<WidgetEngine> engine_;
    ON_Xform frame_;
};

class DefinedPhantomObject final : public CRhinoPhantomObject {
public:
    DefinedPhantomObject(std::shared_ptr<PhantomEngine> engine, const ON_3dmObjectAttributes& attributes);
    DefinedPhantomObject(const DefinedPhantomObject& other) = default;

    DefinedPhantomObject(DefinedPhantomObject&&) = delete("Rhino duplicates phantoms through Internal_DeepCopy alone");
    auto operator=(const DefinedPhantomObject&) -> DefinedPhantomObject& = delete("phantoms copy through CopyFrom, which tests the class identity first");
    auto operator=(DefinedPhantomObject&&) -> DefinedPhantomObject& = delete("phantoms copy through CopyFrom, which tests the class identity first");

    ~DefinedPhantomObject() override;

    // --- [IDENTITY]

    auto ClassId() const -> const ON_ClassId* override;
    auto CopyFrom(const ON_Object* source) -> bool override;
    auto ShortDescription(bool plural) const -> const wchar_t* override;

    // --- [DISPLAY]

    auto Draw(CRhinoDisplayPipeline& pipeline) const -> void override;
    auto BoundingBox() const -> ON_BoundingBox override;
    auto BoundingBox(const CRhinoViewport* viewport) const -> ON_BoundingBox override;

    // --- [SELECTION]

    auto Pick(const CRhinoPickContext& context, CRhinoObjRefArray& picked) const -> int override;
    auto SnapTo(const CRhinoSnapContext& context, CRhinoSnapEvent& event) const -> bool override;

    // --- [DOCUMENT]

    auto AddToDocNotification() -> void override;
    auto DeleteFromDocNotification() -> void override;

    // --- [DEFINITION]

    auto redefine() -> void;

private:
    auto Internal_DeepCopy() const -> ON_Object* override;

    std::shared_ptr<PhantomEngine> engine_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Derived, typename Base>
    requires std::derived_from<std::remove_const_t<Derived>, std::remove_const_t<Base>>
auto kind_of(Base& object [[clang::lifetimebound]], const ON_ClassId& identity) -> std::optional<Derived&> {
    return object.IsKindOf(&identity) ? std::optional<Derived&>{static_cast<Derived&>(object)} : std::nullopt;
}

template <typename EngineType, typename Object>
    requires requires(EngineType& engine, Object& object) { engine.attach(object); }
auto share(Object& object, std::shared_ptr<EngineType>& engine, const std::shared_ptr<EngineType>& other) -> void {
    const bool attached = engine->attached(object);
    engine->detach(object);
    engine = other;
    if (attached) {
        engine->attach(object);
    }
}

inline auto grip_at(const WidgetDefinition& definition [[clang::lifetimebound]], int index) -> std::optional<const Grip&> {
    return std::in_range<std::size_t>(index) && static_cast<std::size_t>(index) < definition.grips.size() ? std::optional<const Grip&>{definition.grips[static_cast<std::size_t>(index)]}
                                                                                                          : std::nullopt;
}

template <typename EngineType, std::invocable<CRhinoDoc&, const std::shared_ptr<EngineType>&> Insert>
    requires std::same_as<std::invoke_result_t<Insert, CRhinoDoc&, const std::shared_ptr<EngineType>&>, std::expected<ON_UUID, Refusal>>
auto add(const std::shared_ptr<State>& state, std::uint32_t document, typename EngineType::DefinitionType definition, typename EngineType::CallbacksType callbacks, Insert insert)
    -> std::expected<Created, Refusal> {
    return document_of(document).and_then([&state, &definition, callbacks, &insert](CRhinoDoc& target) {
        std::expected<ON_UUID, Refusal> inserted{std::unexpected{Refusal::Declined}};
        return state->pool<EngineType>()
            .add([&state, &definition, callbacks, &insert, &inserted, &target](RasmRhinoHandle handle) {
                const auto engine = std::make_shared<EngineType>(std::move(definition), state->classes(), state, handle);
                inserted = std::invoke(insert, target, engine);
                return inserted.transform([&engine, callbacks](const ON_UUID&) { return Record<EngineType>{.registration = Registration{callbacks}, .engine = engine}; });
            })
            .and_then([&inserted](RasmRhinoHandle handle) { return inserted.transform([handle](const ON_UUID& id) { return Created{.handle = handle, .id = id}; }); });
    });
}

template <typename EngineType>
auto find(State& state, RasmRhinoHandle handle) -> std::expected<std::shared_ptr<EngineType>, Refusal> {
    return state.pool<EngineType>().find(handle).and_then([](const Record<EngineType>& record) {
        std::shared_ptr<EngineType> engine = record.engine.lock();
        return engine ? std::expected<std::shared_ptr<EngineType>, Refusal>{std::move(engine)} : std::unexpected{Refusal::Missing};
    });
}

template <typename EngineType>
auto define(State& state, RasmRhinoHandle handle, typename EngineType::DefinitionType definition) -> std::expected<void, Refusal> {
    return find<EngineType>(state, handle).transform([&definition](const std::shared_ptr<EngineType>& engine) {
        engine->define(std::move(definition));
        for (const unsigned int serial : engine->live()) {
            if (const auto object = engine->object(serial)) {
                object->redefine();
            }
        }
    });
}

template <typename EngineType>
auto remove(State& state, RasmRhinoHandle handle) -> std::expected<void, Refusal> {
    return find<EngineType>(state, handle).and_then([](const std::shared_ptr<EngineType>& engine) -> std::expected<void, Refusal> {
        for (const unsigned int serial : engine->live()) {
            if (const auto object = engine->object(serial); object && object->Document() != nullptr) {
                object->Document()->DeleteObject(CRhinoObjRef{&*object}, true, true);
            }
        }
        return engine->live().empty() ? std::expected<void, Refusal>{} : std::unexpected{Refusal::Declined};
    });
}

auto widget_definition_of(const RasmRhinoWidgetDefinition& face) -> std::expected<WidgetDefinition, Refusal>;

auto phantom_definition_of(const RasmRhinoPhantomDefinition& face) -> std::expected<PhantomDefinition, Refusal>;

inline auto point_snap(const CRhinoSnapContext& context, const CRhinoObject& object, const ON_3dPoint& point) -> std::optional<CRhinoSnapEvent> {
    if (!context.SnapToPoint(point, context.m_bCheckVisibility)) {
        return std::nullopt;
    }
    CRhinoSnapEvent event;
    event.m_objref = CRhinoObjRef{&object};
    event.m_snap_mode = CRhinoAppSettings::os_point;
    event.m_near_point = point;
    event.m_snap___point = point;
    context.GetSnapDepth(point, &event.m_near_depth, &event.m_near_distance);
    event.m_snap_depth = event.m_near_depth;
    event.m_snap_distance = event.m_near_distance;
    return event;
}

}
