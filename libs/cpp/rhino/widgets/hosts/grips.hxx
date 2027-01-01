#pragma once

#include <cstdint>
#include <expected>
#include <functional>
#include <list>
#include <memory>
#include <mutex>
#include <optional>
#include <stop_token>

#include <ankerl/unordered_dense.h>

#include "rhino/errors.hxx"
#include "rhino/identities.h"
#include "rhino/threads.hxx"
#include "rhino/widgets/drawing/styles.hxx"

#include "scenes.hxx"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

struct Grips;
struct State;

struct Grip_binding {
    std::weak_ptr<Scene> display;
    rhino_handle list;
    std::function<std::unique_ptr<CRhinoObject>(const CRhinoObject&)> shell{};
    std::optional<std::uint32_t> inputs{};
    std::weak_ptr<Grips> registration{};
    std::uint64_t token{};
    std::shared_ptr<bool> attached{};
    rhino_handle host{};
    bool deletable{};

    auto access() const -> std::optional<List_access>;

    auto hosted() const -> std::optional<List_access>;
};

struct Grip_owner {
    Grip_binding binding;
    unsigned int document{};
    ON_UUID object{};
};

struct Enabler_slot final : CRhinoGripsEnabler {
    Enabler_slot() = default;
    Enabler_slot(Enabler_slot&&) = delete("Rhino stores the enabler by address");
    auto operator=(Enabler_slot&&) -> Enabler_slot& = delete("Rhino stores the enabler by address");
    ~Enabler_slot() override = default;

    auto TurnOnGrips(CRhinoObject* object) const -> void override;

    std::list<Grip_owner> owners{};
    std::uint64_t next_token{};
    std::once_flag registration{};
    bool registered{};
};

struct Grips {
    explicit Grips(const ON_UUID& product, std::stop_token closing = {});
    Grips(Grips&&) = delete("Rhino's grips enabler reads the open state by address");
    auto operator=(Grips&&) -> Grips& = delete("Rhino's grips enabler reads the open state by address");
    ~Grips() = default;

    auto id() const noexcept [[clang::lifetimebound]] -> const ON_UUID& { return slot_.m_grips_id; }

    auto registered() const noexcept -> bool { return slot_.registered; }

    auto closed() const noexcept -> bool { return closing_.stop_requested(); }

    auto allocate_token() noexcept -> std::uint64_t { return ++slot_.next_token; }

    auto attach(const CRhinoObject& object, Grip_owner owner, Clock::time_point now) -> std::expected<std::shared_ptr<Host>, values::Rhino_error>;

    auto release(const Grip_owner& owner) noexcept -> void;

    auto register_grips(const CRhinoObjectGrips& grips, std::uint64_t token) -> void;

    auto unregister_grips(const CRhinoObjectGrips& grips) -> void;

    auto owns_grips(const CRhinoObjectGrips& grips, std::uint64_t token) const noexcept -> bool;

private:
    Enabler_slot& slot_;
    ankerl::unordered_dense::map<const CRhinoObjectGrips*, std::uint64_t> active_;
    values::Unfair_lock active_gate_{};
    const std::stop_token closing_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto enable(const CRhinoObject& object, const ON_UUID& id, Grip_binding binding, Clock::time_point now) -> std::expected<void, values::Rhino_error>;

auto attach_grips(const State& state, rhino_handle list, const rhino_host& host, Clock::time_point now) -> std::expected<rhino_handle, values::Rhino_error>;

}
