#pragma once

#include <array>
#include <chrono>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <span>
#include <utility>
#include <variant>
#include <vector>

#include "rhino/display/drawing.h"
#include "rhino/display/drawing.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::input {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Unparsed : std::uint8_t {
    Invalid,
    DivideByZero,
    Overflow,
};

using Now = auto() noexcept -> display::Clock::time_point;

// --- [CONSTANTS] -----------------------------------------------------------------------

inline constexpr std::uint32_t hold_inputs = 1U << std::to_underlying(RasmRhinoInputKindHold);

// --- [MODELS] --------------------------------------------------------------------------

// --- [CONSTRAINTS]

struct Geometric {
    std::shared_ptr<const ON_Geometry> geometry;
    double offset;
    int wire_density;
    int face;
};

struct ConstructionPlane {};

struct TargetPlane {};

struct VirtualPlane {
    ON_Plane plane;
};

using Constraint = std::variant<std::monostate, ON_Line, ON_Arc, ON_Circle, ON_Plane, ON_Sphere, ON_Cylinder, Geometric, ConstructionPlane, TargetPlane, VirtualPlane>;

struct Settings {
    Constraint constraint;
    std::optional<ON_3dPoint> base;
    std::optional<CRhinoObjRef> base_object;
    std::optional<double> distance;
    std::vector<ON_3dPoint> snap_points;
    std::vector<ON_3dPoint> construction_points;
    std::vector<CRhinoObjRef> previews;
    RasmRhinoDragFlags flags;
    int elevator;
};

// --- [POINTERS]

struct Pointer {
    ON_3dPoint point;
    ON_Line ray;
    ON_2dPoint pixel;
    std::optional<CRhinoSnapEvent> snap;
    std::optional<double> typed;
    std::optional<double> pressure;
    display::Clock::time_point at;
    std::uint32_t modifiers;
};

struct Capture {
    ON_3dPoint at;
    ON_wString name;
};

struct Pane {
    double value;
    bool distance;
    bool drawn;
};

// --- [SERVICES] ------------------------------------------------------------------------

// --- [LOWERING]

class Lowering {
public:
    explicit Lowering(std::weak_ptr<display::List> list);
    Lowering(const Lowering&) = delete("one loop serves one held drag");
    Lowering(Lowering&&) noexcept = default;
    auto operator=(const Lowering&) -> Lowering& = delete("one loop serves one held drag");
    auto operator=(Lowering&& other) noexcept -> Lowering&;
    ~Lowering();

    auto mark() -> void;

private:
    struct Loop;
    std::shared_ptr<Loop> loop_;
};

// --- [HOLDING]

struct Hold {
    Settings settings;
    Lowering lowering;
    ON_Xform outer;
    std::vector<std::uint32_t> components;
    std::vector<std::uint32_t> carried;
    std::vector<double> increments;
    std::optional<Capture> capture;
    ON_3dPoint start;
    ON_3dPoint sampled;
    ON_3dPoint geared;
    std::array<double, 2> gears;
    std::optional<std::uint32_t> part;
    std::uint32_t document;
    std::uint32_t modifiers;
    bool clamped;
};

// --- [GESTURES]

class Gestures {
public:
    Gestures(std::weak_ptr<display::List> list, std::uint32_t document, std::function<void(std::uint32_t part)> entered, Now& clock);
    Gestures(const Gestures&) = delete("its AppKit monitor calls back through the state it captured");
    Gestures(Gestures&&) = delete("its AppKit monitor calls back through the state it captured");
    auto operator=(const Gestures&) -> Gestures& = delete("its AppKit monitor calls back through the state it captured");
    auto operator=(Gestures&&) -> Gestures& = delete("its AppKit monitor calls back through the state it captured");
    ~Gestures();

private:
    struct Monitor;
    std::unique_ptr<Monitor> monitor_;
};

// --- [GETTERS]

class Subject {
public:
    Subject() = default;
    Subject(const Subject&) = delete("a getter holds its subject by reference");
    Subject(Subject&&) = delete("a getter holds its subject by reference");
    auto operator=(const Subject&) -> Subject& = delete("a getter holds its subject by reference");
    auto operator=(Subject&&) -> Subject& = delete("a getter holds its subject by reference");
    virtual ~Subject() = default;

    virtual auto on_press(CRhinoViewport& viewport, const Pointer& pointer) -> std::optional<std::reference_wrapper<const Settings>> = 0;

    virtual auto on_move(CRhinoViewport& viewport, const Pointer& pointer) -> std::optional<ON_Xform> = 0;

    virtual auto on_draw(CRhinoDisplayPipeline& pipeline, const ON_3dPoint& point, display::Clock::time_point now) -> void = 0;

    virtual auto pane() const -> std::optional<Pane> = 0;

    virtual auto prompt() const -> ON_wString = 0;
};

class DefinedDrag final : public CRhinoGetXform {
public:
    DefinedDrag(Subject& subject, const Settings& settings);

    auto CalculateTransform(CRhinoViewport& viewport, const ON_3dPoint& point, ON_Xform& xform) -> BOOL32 override;

    auto OnMouseDown(CRhinoViewport& viewport, UINT flags, const ON_3dPoint& point, const ON_2iPoint* pixel) -> void override;

    auto OnMouseMove(CRhinoViewport& viewport, UINT flags, const ON_3dPoint& point, const ON_2iPoint* pixel) -> void override;

    auto DynamicDraw(CRhinoDisplayPipeline& pipeline, const ON_3dPoint& point) -> void override;

private:
    Subject& subject_;
    std::optional<Pointer> pointer_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [VALUES]

auto press(const std::shared_ptr<display::List>& list, std::uint32_t part, const CRhinoViewport& viewport, const Pointer& pointer, std::uint32_t document) -> std::expected<Hold, Refusal>;

auto press(const std::shared_ptr<display::List>& list, std::span<const std::uint32_t> components, std::uint32_t document) -> std::expected<Hold, Refusal>;

auto move(display::List& list, Hold& held, const CRhinoViewport& viewport, const Pointer& pointer) -> void;

auto apply_move(display::List& list, Hold& held, const CRhinoViewport& viewport, const Pointer& pointer) -> std::expected<ON_Xform, Refusal>;

auto move(display::List& list, Hold& held, std::uint32_t component, double value, display::Clock::time_point now) -> void;

auto apply_move(display::List& list, Hold& held, std::uint32_t component, double value, display::Clock::time_point now) -> std::expected<ON_Xform, Refusal>;

auto step_value(const display::List& list, std::uint32_t component, double value, double steps) -> double;

auto increments_across(const display::List& list, std::uint32_t component) -> double;

auto rest_of(const display::List& list, std::uint32_t component) -> std::optional<double>;

// --- [TEXT]

auto parse(const display::List& list, const RasmRhinoFormat& format, const ON_wString& text, std::optional<const CRhinoDoc&> document) -> std::expected<double, Unparsed>;

auto typed_value(const RasmRhinoFormat& format, double number) -> double;

// --- [GETTERS]

auto apply(const Settings& settings, CRhinoGetPoint& getter) -> void;

auto apply(const Settings& settings, CRhinoGripUserInterfaceObject& grip) -> void;

// --- [EVENTS]

auto raise(const display::List& list, RasmRhinoDisplayEvent event) -> RasmRhinoStatus;

auto notify(const display::List& list, RasmRhinoDisplayEvent event) -> void;

auto drop(display::List& list, std::span<Hold> held, std::optional<void*&> replacement, display::Clock::time_point now) -> RasmRhinoStatus;

auto drop(display::List& list, std::span<Hold> held, display::Clock::time_point now) -> void;

auto cancel(display::List& list, Hold held, display::Clock::time_point now) -> void;

// --- [ROUTES]

auto drag(display::State& state, const std::shared_ptr<display::List>& list, std::uint32_t part, CRhinoDoc& document, const CRhinoMouseEventArgs& mouse, Now& clock) -> CRhinoCommand::result;

}
