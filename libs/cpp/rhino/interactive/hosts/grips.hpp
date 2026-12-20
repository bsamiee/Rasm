#pragma once

#include <ankerl/unordered_dense.h>

#include <atomic>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <mutex>
#include <optional>
#include <vector>

#include "rhino/interactive/gestures/solvers.hpp"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/callbacks.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/identities.h"

namespace rhino::interactive::hosts {

// --- [MODELS] --------------------------------------------------------------------------

struct Grip_binding {
    std::weak_ptr<scene::Scene> display;
    rhino_handle list;
    std::function<std::unique_ptr<CRhinoObject>(const CRhinoObject&)> shell{};
    std::optional<std::uint32_t> inputs{};
    std::weak_ptr<Grips> registration{};
    std::uint64_t token{};
    std::shared_ptr<bool> attached{};
    rhino_handle host{};
    bool deletable{};

    auto access() const -> std::optional<scene::List_access>;

    auto hosted() const -> std::optional<scene::List_access>;
};

struct Grip_owner {
    Grip_binding binding;
    unsigned int document;
    ON_UUID object;
};

// --- [SERVICES] ------------------------------------------------------------------------

struct Enabler_slot final : CRhinoGripsEnabler {
    Enabler_slot() = default;
    Enabler_slot(Enabler_slot&&) = delete("Rhino stores the enabler by address");
    auto operator=(Enabler_slot&&) -> Enabler_slot& = delete("Rhino stores the enabler by address");
    ~Enabler_slot() override = default;

    auto TurnOnGrips(CRhinoObject* object) const -> void override;

    std::vector<Grip_owner> owners{};
    std::uint64_t next_token{};
    std::once_flag registration{};
    bool registered{};
};

struct Grips : std::enable_shared_from_this<Grips> {
    explicit Grips(const ON_UUID& product);
    Grips(Grips&&) = delete("Rhino's grips enabler reads the open state by address");
    auto operator=(Grips&&) -> Grips& = delete("Rhino's grips enabler reads the open state by address");
    ~Grips() = default;

    auto id() const noexcept [[clang::lifetimebound]] -> const ON_UUID& { return slot_->m_grips_id; }

    auto registered() const noexcept -> bool { return slot_->registered; }

    auto closed() const noexcept -> bool { return closed_.load(std::memory_order_acquire); }

    auto close() noexcept -> void { closed_.store(true, std::memory_order_release); }

    auto allocate_token() noexcept -> std::uint64_t { return ++slot_->next_token; }

    auto reserve_owner() -> void { values::ensure_slot(slot_->owners); }

    auto add(Grip_owner owner) -> void;

    auto release(const Grip_owner& owner) noexcept -> void;

    auto register_grips(const CRhinoObjectGrips& grips, std::uint64_t token) -> void;

    auto unregister_grips(const CRhinoObjectGrips& grips) -> void;

    auto owns_grips(const CRhinoObjectGrips& grips, std::uint64_t token) const noexcept -> bool;

private:
    std::shared_ptr<Enabler_slot> slot_;
    ankerl::unordered_dense::map<const CRhinoObjectGrips*, std::uint64_t> active_;
    values::Unfair_lock active_gate_{};
    std::atomic<bool> closed_{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto enable(const CRhinoObject& object, const ON_UUID& id, Grip_binding binding, scene::Clock::time_point now) -> std::expected<void, values::Rhino_error>;

auto attach_grips(scene::Scene& display, Grips& grips, rhino_handle list, rhino_object object, scene::Clock::time_point now, bool deletable) -> std::expected<rhino_handle, values::Rhino_error>;

}
