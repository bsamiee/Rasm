#pragma once

#include <ankerl/unordered_dense.h>

#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <vector>

#include "rhino/interactive/gestures/solvers.hpp"
#include "rhino/interactive/scene/cache.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/records.h"

namespace rhino::interactive::hosts {

// --- [MODELS] --------------------------------------------------------------------------

struct Grip_owner {
    std::weak_ptr<scene::Scene> display;
    std::weak_ptr<Grips> grips;
    rasm_rhino_handle list;
    unsigned int document;
    ON_UUID object;
    std::uint64_t token{};
};

// --- [SERVICES] ------------------------------------------------------------------------

struct Enabler_slot {
    std::vector<Grips*> states{};
    std::unique_ptr<CRhinoGripsEnabler> enabler{};
    std::uint64_t next_token{};
};

struct Grips : std::enable_shared_from_this<Grips> {
    explicit Grips(const ON_UUID& product);
    Grips(Grips&&) = delete("Rhino's grips enabler reads the open state by address");
    auto operator=(Grips&&) -> Grips& = delete("Rhino's grips enabler reads the open state by address");
    ~Grips();

    auto id() const noexcept [[clang::lifetimebound]] -> const ON_UUID& { return id_; }

    auto allocate_token() noexcept -> std::uint64_t { return ++slot_->next_token; }

    auto reserve_owner() -> void { values::ensure_slot(owners_); }

    auto find(const CRhinoObject& object) const [[clang::lifetimebound]] -> std::optional<const Grip_owner&>;

    auto add(Grip_owner owner) -> void;

    auto release(const Grip_owner& owner) noexcept -> void;

    auto register_grips(const CRhinoObjectGrips& grips, std::uint64_t token) -> void;

    auto unregister_grips(const CRhinoObjectGrips& grips) -> void;

    auto owns_grips(const CRhinoObjectGrips& grips, std::uint64_t token) const noexcept -> bool;

private:
    ON_UUID id_;
    std::shared_ptr<Enabler_slot> slot_;
    std::vector<Grip_owner> owners_;
    ankerl::unordered_dense::map<std::uintptr_t, std::uint64_t> active_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto enable(const CRhinoObject& object,
    std::weak_ptr<scene::Scene> display,
    rasm_rhino_handle list,
    const ON_UUID& id,
    std::optional<std::uint32_t> inputs,
    std::function<std::unique_ptr<CRhinoObject>(gestures::Hold, scene::Clock::time_point)> drop,
    scene::Clock::time_point now,
    std::weak_ptr<Grips> registration = {},
    std::uint64_t token = 0U) -> std::expected<std::reference_wrapper<CRhinoObjectGrips>, values::Rhino_error>;

auto attach_grips(scene::Scene& display, Grips& grips, rasm_rhino_handle list, rasm_rhino_object object, scene::Clock::time_point now) -> std::expected<rasm_rhino_handle, values::Rhino_error>;

}
