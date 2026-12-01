#pragma once

#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <variant>
#include <vector>

#include "rhino/runtime/callbacks.hpp"
#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/status.hpp"
#include "rhino/ui/ui.h"

namespace rasm::rhino::ui {

// --- [MODELS] --------------------------------------------------------------------------

using GripConstraint = std::variant<std::monostate, ON_Line, ON_Arc, ON_Circle, std::shared_ptr<const ON_Curve>>;

struct Curve {
    std::unique_ptr<ON_Curve> curve;
    CRhinoCacheHandle cache;
    ON_Color color;
    std::uint32_t thickness_value;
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
    Alignment alignment;
    Alignment text_alignment;
    ON_Color text_color;
    ON_Color background;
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

struct Unbound {};

struct ActiveViewport {};

struct BoundViewport {
    unsigned int serial;
};

using Binding = std::variant<Unbound, ActiveViewport, BoundViewport>;

struct Definition {
    Properties properties;
    std::vector<Curve> curves;
    ON_wString tooltip;
    HCURSOR cursor;
    Binding binding;
    RasmRhinoUserInterfaceKind kind;
    std::uint32_t events;
    int order;
    bool visible;
};

// --- [SERVICES] ------------------------------------------------------------------------

template <typename Base>
class DefinedUserInterfaceObject;

using Target = std::variant<std::reference_wrapper<DefinedUserInterfaceObject<CRhinoUserInterfaceObject>>,
                            std::reference_wrapper<DefinedUserInterfaceObject<CRhinoGripUserInterfaceObject>>,
                            std::reference_wrapper<DefinedUserInterfaceObject<CRhinoDirectionGripUserInterfaceObject>>,
                            std::reference_wrapper<DefinedUserInterfaceObject<CRhinoRotationGripUserInterfaceObject>>,
                            std::reference_wrapper<DefinedUserInterfaceObject<CRhinoTextDotUserInterfaceObject>>,
                            std::reference_wrapper<DefinedUserInterfaceObject<CRhinoUserInterfaceTextBox>>>;

struct UserInterfaceObject {
    Registration<RasmRhinoUserInterfaceCallbacks> registration;
    Target target;
};

struct State {
    State() = default;

    State(const State&) = delete("objects hold a weak pointer to the state their session holds");
    State(State&&) = delete("objects hold a weak pointer to the state their session holds");
    auto operator=(const State&) -> State& = delete("objects hold a weak pointer to the state their session holds");
    auto operator=(State&&) -> State& = delete("objects hold a weak pointer to the state their session holds");

    ~State();

    auto callbacks(RasmRhinoHandle handle) const -> std::optional<Registration<RasmRhinoUserInterfaceCallbacks>> { return registration_of(objects, handle, &UserInterfaceObject::registration); }

    Pool<UserInterfaceObject> objects;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto definition_of(const RasmRhinoUserInterfaceDefinition& face, std::size_t value_count) -> std::expected<Definition, Refusal>;

auto animation_style_of(RasmRhinoAnimationStyle style) noexcept -> std::expected<AnimationStyle, Refusal>;

auto command_result_of(RasmRhinoCommandResult result) noexcept -> std::expected<CRhinoCommand::result, Refusal>;

auto mouse_of(const CRhinoMouseEventArgs& mouse, const ON_2fPoint& client) -> RasmRhinoMouse;

auto state_of(const CRhinoUserInterfaceObject& object) -> RasmRhinoUserInterfaceState;

auto configure(CRhinoUserInterfaceObject& object, const Definition& definition) -> void;

auto configure(CRhinoGripUserInterfaceObject& grip, const GripProperties& properties) -> void;

auto configure(CRhinoDirectionGripUserInterfaceObject& grip, const DirectionGripProperties& properties) -> void;

auto configure(CRhinoRotationGripUserInterfaceObject& grip, const RotationGripProperties& properties) -> void;

auto configure(CRhinoTextDotUserInterfaceObject& dot, const TextDotProperties& properties) -> void;

auto configure(CRhinoUserInterfaceTextBox& box, const TextBoxProperties& properties) -> void;

}
