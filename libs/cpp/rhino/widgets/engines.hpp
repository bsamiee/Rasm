#pragma once

#include <rasm/rhino/widgets.h>

#include <algorithm>
#include <concepts>
#include <cstddef>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <tuple>
#include <type_traits>
#include <utility>
#include <variant>
#include <vector>

#include "../scripting/handles.hpp"
#include "../scripting/interop.hpp"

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

struct PlaneTexture {
    ON_Plane plane;
    ON_Texture texture;
    ON_Interval x;
    ON_Interval y;
    double transparency;
};

struct SphereTexture {
    ON_Sphere sphere;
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

struct Box {
    ON_Xform xform;
    std::vector<ON_Texture> textures;
};

struct Plane {
    ON_Xform xform;
    std::vector<ON_Texture> textures;
    CRhinoWidgetGeometry::eDrawNormal normal;
    bool capped;
};

struct Cylinder {
    ON_Xform xform;
    std::vector<ON_Texture> textures;
    std::optional<CRhinoWidgetGeometry::CSweep> sweep;
    bool capped;
};

struct Ellipsoid {
    ON_Xform xform;
    std::vector<ON_Texture> textures;
    std::optional<CRhinoWidgetGeometry::CSweep> sweep;
};

struct Axes {
    ON_Xform xform;
};

using Shape = std::
    variant<ON_Line, Arrow, DottedLine, ON_Arc, ON_Circle, ON_Ellipse, ClippingPlane, Text, PlaneTexture, SphereTexture, CylinderTexture, CylinderCapTexture, Box, Plane, Cylinder, Ellipsoid, Axes>;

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

template <typename EngineType>
class Registration {
public:
    explicit Registration(std::weak_ptr<EngineType> engine) noexcept
        : engine_{std::move(engine)} {}

    Registration(Registration&&) noexcept = default;

    Registration(const Registration&) = delete("a registration releases its engine's context once");
    auto operator=(const Registration&) -> Registration& = delete("a registration releases its engine's context once");
    auto operator=(Registration&&) -> Registration& = delete("pools construct registrations in place and never assign one");

    ~Registration() {
        if (const std::shared_ptr<EngineType> engine = engine_.lock()) {
            engine->release();
        }
    }

    auto engine() const -> std::expected<std::shared_ptr<EngineType>, Refusal> {
        std::shared_ptr<EngineType> engine = engine_.lock();
        return engine ? std::expected<std::shared_ptr<EngineType>, Refusal>{std::move(engine)} : std::unexpected{Refusal::Missing};
    }

private:
    std::weak_ptr<EngineType> engine_;
};

template <typename Definition, typename Callbacks, typename Object>
class Engine {
public:
    using DefinitionType = Definition;
    using CallbacksType = Callbacks;

    Engine(Definition definition, Callbacks callbacks, Classes classes, std::weak_ptr<Pool<Registration<Engine>>> pool)
        : definition_{std::move(definition)}, callbacks_{callbacks}, classes_{std::move(classes)}, pool_{std::move(pool)} {}

    Engine(const Engine&) = delete("objects Rhino holds share one engine by address");
    Engine(Engine&&) = delete("objects Rhino holds share one engine by address");
    auto operator=(const Engine&) -> Engine& = delete("objects Rhino holds share one engine by address");
    auto operator=(Engine&&) -> Engine& = delete("objects Rhino holds share one engine by address");

    ~Engine() {
        if (const std::shared_ptr<Pool<Registration<Engine>>> pool = pool_.lock()) {
            pool->release(handle_);
        }
        release();
    }

    // --- [DEFINITION]

    auto definition() const noexcept [[clang::lifetimebound]] -> const Definition& { return definition_; }

    auto classes() const noexcept [[clang::lifetimebound]] -> const Classes& { return classes_; }

    auto define(Definition definition) -> void { definition_ = std::move(definition); }

    // --- [CALLBACKS]

    auto callbacks() const noexcept -> std::optional<Callbacks> { return callbacks_; }

    auto enlist(RasmRhinoHandle handle) noexcept -> void { handle_ = handle; }

    auto disarm() noexcept -> void { callbacks_.reset(); }

    auto release() noexcept -> void {
        if (const std::optional<Callbacks> taken = std::exchange(callbacks_, std::nullopt)) {
            taken->released(taken->context);
        }
    }

    // --- [OBJECTS]

    auto attach(Object& object) -> void {
        if (!std::ranges::contains(live_, &object)) {
            live_.push_back(&object);
        }
    }

    auto detach(const Object& object) noexcept -> void { std::erase(live_, &object); }

    auto live() const -> std::vector<Object*> { return live_; }

private:
    Definition definition_;
    std::optional<Callbacks> callbacks_;
    Classes classes_;
    std::weak_ptr<Pool<Registration<Engine>>> pool_;
    RasmRhinoHandle handle_{};
    std::vector<Object*> live_;
};

class DefinedWidget;
class DefinedPhantomObject;

using WidgetEngine = Engine<WidgetDefinition, RasmRhinoWidgetCallbacks, DefinedWidget>;
using PhantomEngine = Engine<PhantomDefinition, RasmRhinoPhantomCallbacks, DefinedPhantomObject>;

template <typename EngineType>
struct Enlisted {
    std::shared_ptr<EngineType> engine;
    RasmRhinoHandle handle;
};

class State : public std::enable_shared_from_this<State> {
public:
    explicit State(const ON_UUID& product);

    State(const State&) = delete("engines remove their registration through this state's pools");
    State(State&&) = delete("engines remove their registration through this state's pools");
    auto operator=(const State&) -> State& = delete("engines remove their registration through this state's pools");
    auto operator=(State&&) -> State& = delete("engines remove their registration through this state's pools");

    ~State() = default;

    template <typename EngineType>
    auto enlist(typename EngineType::DefinitionType definition, typename EngineType::CallbacksType callbacks) -> std::expected<Enlisted<EngineType>, Refusal> {
        Pool<Registration<EngineType>>& pool = std::get<Pool<Registration<EngineType>>>(pools_);
        auto engine = std::make_shared<EngineType>(std::move(definition), callbacks, classes_, std::shared_ptr<Pool<Registration<EngineType>>>{shared_from_this(), &pool});
        return pool
            .add([&engine](RasmRhinoHandle handle) {
                engine->enlist(handle);
                return Registration<EngineType>{engine};
            })
            .transform([&engine](RasmRhinoHandle handle) { return Enlisted<EngineType>{.engine = std::move(engine), .handle = handle}; });
    }

    template <typename EngineType>
    auto find(RasmRhinoHandle handle) -> std::expected<std::shared_ptr<EngineType>, Refusal> {
        return std::get<Pool<Registration<EngineType>>>(pools_).find(handle).and_then([](std::reference_wrapper<Registration<EngineType>> registration) { return registration.get().engine(); });
    }

    template <typename EngineType>
    auto retire(RasmRhinoHandle handle) noexcept -> void {
        std::get<Pool<Registration<EngineType>>>(pools_).release(handle);
    }

    template <typename EngineType>
    auto remove(RasmRhinoHandle handle) -> std::expected<void, Refusal> {
        return find<EngineType>(handle).transform([this, handle](const std::shared_ptr<EngineType>& engine) {
            for (auto* const object : engine->live()) {
                if (CRhinoDoc* const document = object->Document(); document != nullptr) {
                    document->DeleteObject(CRhinoObjRef{object});
                }
            }
            retire<EngineType>(handle);
        });
    }

private:
    Classes classes_;
    std::tuple<Pool<Registration<WidgetEngine>>, Pool<Registration<PhantomEngine>>> pools_;
};

class DefinedWidgetGeometry final : public CRhinoWidgetGeometry {
public:
    DefinedWidgetGeometry(std::shared_ptr<WidgetEngine> engine, const ON_Xform& frame, std::optional<const CRhinoDoc&> document);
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

private:
    auto Internal_DeepCopy() const -> ON_Object* override;

    std::shared_ptr<WidgetEngine> engine_;
    ON_Xform frame_;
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
    auto geometry_at(const ON_Xform& frame) const -> std::unique_ptr<DefinedWidgetGeometry>;
    auto adopt(const ON_Xform& frame) -> void;
    auto event_of(RasmRhinoWidgetEventKind kind, RasmRhinoWidgetInput input, RasmRhinoXform& answer) const -> RasmRhinoWidgetEvent;
    auto notify(RasmRhinoWidgetEventKind kind, RasmRhinoWidgetInput input) const -> void;
    auto ask(RasmRhinoWidgetEventKind kind, RasmRhinoWidgetInput input) const -> std::optional<ON_Xform>;

    std::shared_ptr<WidgetEngine> engine_;
    ON_Xform frame_;
};

class DefinedPhantomObject final : public CRhinoPhantomObject {
public:
    DefinedPhantomObject(std::shared_ptr<PhantomEngine> engine, const ON_3dmObjectAttributes& attributes);
    DefinedPhantomObject(const DefinedPhantomObject& other);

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

protected:
    auto AddToDocNotification() -> void override;
    auto DeleteFromDocNotification() -> void override;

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

inline auto grip_of(const WidgetDefinition& definition [[clang::lifetimebound]], int index) -> std::optional<const Grip&> {
    return std::in_range<std::size_t>(index) && static_cast<std::size_t>(index) < definition.grips.size() ? std::optional<const Grip&>{definition.grips[static_cast<std::size_t>(index)]}
                                                                                                          : std::nullopt;
}

auto widget_definition_of(const RasmRhinoWidgetDefinition& face) -> std::expected<WidgetDefinition, Refusal>;

auto phantom_definition_of(const RasmRhinoPhantomDefinition& face) -> std::expected<PhantomDefinition, Refusal>;

auto point_snap(const CRhinoSnapContext& context, const CRhinoObject& object, const ON_3dPoint& point) -> std::optional<CRhinoSnapEvent>;

}
