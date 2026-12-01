#pragma once

#include <array>
#include <compare>
#include <cstdint>
#include <expected>
#include <flat_map>
#include <functional>
#include <memory>

#include "rhino/events/events.h"
#include "rhino/runtime/callbacks.hpp"
#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::events {

// --- [MODELS] --------------------------------------------------------------------------

struct Watch {
    std::array<std::uint8_t, sizeof(ON_UUID)> product;
    RasmRhinoEventKind kind;
    RasmRhinoHeadlessFlags headless;

    friend constexpr auto operator<=>(const Watch&, const Watch&) = default;
};

// --- [SERVICES] ------------------------------------------------------------------------

class Watcher;

using IdleWatchers = std::flat_multimap<Watch, std::reference_wrapper<Watcher>>;

struct Subscription {
    Registration<RasmRhinoEventWatcherCallbacks> registration;
    Watch watch;
    std::reference_wrapper<Watcher> watcher;
};

class State {
public:
    State(const ON_UUID& product, std::uint32_t serial);

    State(const State&) = delete("watchers Rhino calls read the subscriptions through the pool this state shares");
    State(State&&) = delete("watchers Rhino calls read the subscriptions through the pool this state shares");
    auto operator=(const State&) -> State& = delete("watchers Rhino calls read the subscriptions through the pool this state shares");
    auto operator=(State&&) -> State& = delete("watchers Rhino calls read the subscriptions through the pool this state shares");

    ~State();

    auto watch(RasmRhinoEventKind kind, RasmRhinoHeadlessFlags headless, const ON_UUID& subject, RasmRhinoEventWatcherCallbacks callbacks) -> std::expected<RasmRhinoHandle, Refusal>;

    auto release(RasmRhinoHandle handle) -> std::expected<void, Refusal>;

private:
    static inline constinit IdleWatchers* idle = nullptr;

    auto subscribe(const Watch& watch, Watcher& watcher, const ON_UUID& subject, RasmRhinoEventWatcherCallbacks callbacks) -> std::expected<RasmRhinoHandle, Refusal>;

    std::array<std::uint8_t, sizeof(ON_UUID)> product_;
    std::shared_ptr<Pool<Subscription>> subscriptions_;
};

}
