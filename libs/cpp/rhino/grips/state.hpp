#pragma once

#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <vector>

#include "rhino/display/state.hpp"
#include "rhino/input/drags.hpp"
#include "rhino/runtime/runtime.h"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::grips {

// --- [TYPES] ---------------------------------------------------------------------------

using Drop = std::function<std::unique_ptr<CRhinoObject>(display::List& list, input::Hold held, display::Clock::time_point now)>;

// --- [MODELS] --------------------------------------------------------------------------

struct Grip_owner {
    std::weak_ptr<display::State> display;
    rasm_rhino_handle list;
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

    auto find(const CRhinoObject& object) const [[clang::lifetimebound]] -> std::optional<const Grip_owner&>;

    auto add(Grip_owner owner) -> void;

    auto release(const Grip_owner& owner) noexcept -> void;

private:
    ON_UUID id_;
    std::optional<Enabler&> enabler_;
    std::vector<Grip_owner> owners_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto enable(
    const CRhinoObject& object, std::weak_ptr<display::State> display, rasm_rhino_handle list, const ON_UUID& id, std::optional<std::uint32_t> inputs, Drop drop, display::Clock::time_point now)
    -> std::expected<std::reference_wrapper<CRhinoObjectGrips>, Refusal>;

}
