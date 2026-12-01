#pragma once

#include <cstdint>
#include <functional>
#include <memory>
#include <optional>
#include <vector>

#include "rhino/display/state.hpp"
#include "rhino/input/drags.hpp"
#include "rhino/runtime/runtime.h"

namespace rasm::rhino::grips {

// --- [TYPES] ---------------------------------------------------------------------------

using Drop = std::function<std::unique_ptr<CRhinoObject>(const CRhinoObject& owner, display::List& list, std::vector<input::Hold> held, display::Clock::time_point now)>;

// --- [MODELS] --------------------------------------------------------------------------

struct GripOwner {
    std::weak_ptr<display::State> display;
    RasmRhinoHandle list;
    unsigned int document;
    ON_UUID object;
};

// --- [SERVICES] ------------------------------------------------------------------------

class Enabler;

class State {
public:
    explicit State(const ON_UUID& product);
    State(const State&) = delete("Rhino's grips enabler reads the open state by address");
    State(State&&) = delete("Rhino's grips enabler reads the open state by address");
    auto operator=(const State&) -> State& = delete("Rhino's grips enabler reads the open state by address");
    auto operator=(State&&) -> State& = delete("Rhino's grips enabler reads the open state by address");
    ~State();

    auto id() const noexcept [[clang::lifetimebound]] -> const ON_UUID& { return id_; }

    auto find(const CRhinoObject& object) const [[clang::lifetimebound]] -> std::optional<const GripOwner&>;

    auto add(GripOwner owner) -> void;

    auto release(unsigned int document, const ON_UUID& object) noexcept -> void;

private:
    ON_UUID id_;
    std::optional<Enabler&> enabler_;
    std::vector<GripOwner> owners_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto pointer_of(const CRhinoViewport& viewport, const ON_3dPoint& at, std::optional<const CRhinoGetPoint&> getter, display::Clock::time_point now) -> input::Pointer;

auto grips_of(std::weak_ptr<display::State> display, RasmRhinoHandle list, const ON_UUID& id, std::optional<std::uint32_t> inputs, Drop drop, display::Clock::time_point now)
    -> std::unique_ptr<CRhinoObjectGrips>;

}
