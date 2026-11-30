#pragma once

#include <rasm/rhino/workspace.h>

#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <utility>
#include <variant>

#include "../scripting/handles.hpp"

namespace rasm::rhino::workspace {

// --- [SERVICES] ------------------------------------------------------------------------

template <typename Callbacks>
class [[clang::trivial_abi]] Registration {
public:
    explicit Registration(Callbacks callbacks) noexcept
        : callbacks_{callbacks} {}

    Registration(Registration&& other) noexcept
        : callbacks_{std::exchange(other.callbacks_, std::nullopt)} {}

    auto operator=(Registration&& other) noexcept -> Registration& {
        std::swap(callbacks_, other.callbacks_);
        return *this;
    }

    Registration(const Registration&) = delete("a registration releases its context once");
    auto operator=(const Registration&) -> Registration& = delete("a registration releases its context once");

    ~Registration() {
        if (callbacks_) {
            callbacks_->released(callbacks_->context);
        }
    }

    auto callbacks() const noexcept -> std::optional<Callbacks> { return callbacks_; }

private:
    std::optional<Callbacks> callbacks_;
};

class UserInterfaceEngine;
struct State;

class DefinedPickFilter final : public CRhinoPickFilter {
public:
    DefinedPickFilter(std::weak_ptr<State> state, RasmRhinoHandle handle, RasmRhinoPickRules rules);

    DefinedPickFilter(const DefinedPickFilter&) = delete("Rhino's pick filter list holds the address Register gave it");
    DefinedPickFilter(DefinedPickFilter&&) = delete("Rhino's pick filter list holds the address Register gave it");
    auto operator=(const DefinedPickFilter&) -> DefinedPickFilter& = delete("Rhino's pick filter list holds the address Register gave it");
    auto operator=(DefinedPickFilter&&) -> DefinedPickFilter& = delete("Rhino's pick filter list holds the address Register gave it");

    ~DefinedPickFilter() override = default;

    auto IsAcceptableCandidate(const CRhinoPickContext& context, const CRhinoObject* object, bool ignore_selection_state, bool ignore_locking, bool ignore_visibility) -> bool override;

private:
    std::weak_ptr<State> state_;
    RasmRhinoHandle handle_;
    unsigned int object_types_;
    CRhinoGetObject attributes_;
};

template <typename Geometry, typename Slider>
class EdgeSlide {
public:
    EdgeSlide(const Geometry& geometry, const ON_SimpleArray<int>& edges, const ON_SimpleArray<int>& vertices, double minimum_edge_length);

    EdgeSlide(const EdgeSlide&) = delete("the slider holds the address of the geometry it slides");
    EdgeSlide(EdgeSlide&&) = delete("the slider holds the address of the geometry it slides");
    auto operator=(const EdgeSlide&) -> EdgeSlide& = delete("the slider holds the address of the geometry it slides");
    auto operator=(EdgeSlide&&) -> EdgeSlide& = delete("the slider holds the address of the geometry it slides");

    ~EdgeSlide() = default;

    auto pick(const ON_3dPoint& point, bool across) const -> RasmRhinoEdgeSliderPick;

    auto slide(ON_Geometry& output, bool across, bool absolute, double amount, double smoothness) -> std::expected<void, Refusal>;

private:
    Geometry geometry_;
    Slider slider_;
};

using EdgeSlider = std::variant<EdgeSlide<ON_Mesh, RhinoMeshEdgeSlider>, EdgeSlide<ON_SubD, RhinoSubDEdgeSlider>>;

struct UserInterfaceObject {
    Registration<RasmRhinoUserInterfaceCallbacks> registration;
    std::reference_wrapper<UserInterfaceEngine> engine;
};

struct PickFilter {
    std::optional<Registration<RasmRhinoPickFilterCallbacks>> registration;
    std::unique_ptr<DefinedPickFilter> filter;
};

struct State {
    State() = default;

    State(const State&) = delete("engines hold a weak pointer to the state their session holds");
    State(State&&) = delete("engines hold a weak pointer to the state their session holds");
    auto operator=(const State&) -> State& = delete("engines hold a weak pointer to the state their session holds");
    auto operator=(State&&) -> State& = delete("engines hold a weak pointer to the state their session holds");

    ~State();

    Pool<UserInterfaceObject> user_interface_objects;
    Pool<PickFilter> pick_filters;
    Pool<std::unique_ptr<EdgeSlider>> edge_sliders;
};

}
