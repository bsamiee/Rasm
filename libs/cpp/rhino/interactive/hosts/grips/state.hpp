#pragma once

#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <vector>

#include "rhino/core/decoding.hpp"
#include "rhino/core/runtime.h"
#include "rhino/core/status.hpp"
#include "rhino/interactive/gestures/drags.hpp"
#include "rhino/interactive/scene/cache.hpp"
#include "rhino/interactive/scene/model.hpp"

namespace rasm::rhino::grips {

// --- [TYPES] ---------------------------------------------------------------------------

using Drop = std::function<std::unique_ptr<CRhinoObject>(scene::List& list, input::Hold held, scene::Clock::time_point now)>;

// --- [MODELS] --------------------------------------------------------------------------

struct Grip_owner {
    std::weak_ptr<scene::State> display;
    rasm_rhino_handle list;
    unsigned int document;
    ON_UUID object;
    std::uint64_t token{};
};

struct Active_grips {
    std::uintptr_t address;
    std::uint64_t token;
};

// --- [SERVICES] ------------------------------------------------------------------------

class State;

struct Enabler_slot {
    std::optional<State&> state{};
    std::unique_ptr<CRhinoGripsEnabler> enabler{};
};

class State : public std::enable_shared_from_this<State> {
public:
    explicit State(const ON_UUID& product);
    State(State&&) = delete("Rhino's grips enabler reads the open state by address");
    auto operator=(State&&) -> State& = delete("Rhino's grips enabler reads the open state by address");
    ~State();

    auto id() const noexcept [[clang::lifetimebound]] -> const ON_UUID& { return id_; }

    auto allocate_token() noexcept -> std::uint64_t { return next_token_ += 1U; }

    auto reserve_owner() -> void { ensure_slot(owners_); }

    auto find(const CRhinoObject& object) const [[clang::lifetimebound]] -> std::optional<const Grip_owner&>;

    auto add(Grip_owner owner) -> void;

    auto release(const Grip_owner& owner) noexcept -> void;

    auto register_grips(const CRhinoObjectGrips& grips, std::uint64_t token) -> void;

    auto unregister_grips(const CRhinoObjectGrips& grips) noexcept -> void;

    auto owns_grips(const CRhinoObjectGrips& grips, std::uint64_t token) const noexcept -> bool;

private:
    ON_UUID id_;
    std::shared_ptr<Enabler_slot> slot_;
    std::vector<Grip_owner> owners_;
    std::vector<Active_grips> active_;
    std::uint64_t next_token_{1U};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto enable(const CRhinoObject& object,
            std::weak_ptr<scene::State> display,
            rasm_rhino_handle list,
            const ON_UUID& id,
            std::optional<std::uint32_t> inputs,
            Drop drop,
            scene::Clock::time_point now,
            std::uint64_t token = 0U) -> std::expected<std::reference_wrapper<CRhinoObjectGrips>, Refusal>;

auto attach_grips(scene::State& scene_state, State& grips, rasm_rhino_handle list, rasm_rhino_object object, scene::Clock::time_point now) -> std::expected<rasm_rhino_handle, Refusal>;

}
