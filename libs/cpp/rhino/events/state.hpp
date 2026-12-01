#pragma once

#include <array>
#include <compare>
#include <cstdint>
#include <expected>
#include <flat_map>
#include <functional>
#include <memory>
#include <mutex>
#include <optional>
#include <variant>
#include <vector>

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

struct Subscription {
    Registration<RasmRhinoEventWatcherCallbacks> registration;
    Watch watch;
};

// --- [SERVICES] ------------------------------------------------------------------------

class DefinedEventWatcher;
class DefinedRdkEventWatcher;
class DefinedDisplayModeSettingsChanged;
class DefinedOnBeforePostReadViewUpdate;

using Watcher = std::variant<std::reference_wrapper<DefinedEventWatcher>,
                             std::reference_wrapper<DefinedRdkEventWatcher>,
                             std::reference_wrapper<DefinedDisplayModeSettingsChanged>,
                             std::reference_wrapper<DefinedOnBeforePostReadViewUpdate>>;

class Subscriptions {
public:
    Subscriptions() = default;

    Subscriptions(const Subscriptions&) = delete("watchers read subscriptions through the pointer their state shares");
    Subscriptions(Subscriptions&&) = delete("watchers read subscriptions through the pointer their state shares");
    auto operator=(const Subscriptions&) -> Subscriptions& = delete("watchers read subscriptions through the pointer their state shares");
    auto operator=(Subscriptions&&) -> Subscriptions& = delete("watchers read subscriptions through the pointer their state shares");

    ~Subscriptions() = default;

    __attribute__((locks_excluded(mutex_))) auto add(const Watch& watch, RasmRhinoEventWatcherCallbacks callbacks) -> std::expected<RasmRhinoHandle, Refusal>;

    __attribute__((locks_excluded(mutex_))) auto remove(RasmRhinoHandle handle) -> std::expected<Subscription, Refusal>;

    __attribute__((locks_excluded(mutex_))) auto clear() -> void;

    __attribute__((locks_excluded(mutex_))) auto callbacks(RasmRhinoHandle handle) -> std::optional<Registration<RasmRhinoEventWatcherCallbacks>>;

    __attribute__((locks_excluded(mutex_))) auto select(const Watch& watch) -> std::vector<RasmRhinoHandle>;

private:
    std::mutex mutex_;
    Pool<Subscription> pool_ __attribute__((guarded_by(mutex_)));
};

class State {
public:
    explicit State(const ON_UUID& product);

    State(const State&) = delete("one session disables the watchers Rhino keeps");
    State(State&&) = delete("one session disables the watchers Rhino keeps");
    auto operator=(const State&) -> State& = delete("one session disables the watchers Rhino keeps");
    auto operator=(State&&) -> State& = delete("one session disables the watchers Rhino keeps");

    ~State();

    auto register_watcher(RasmRhinoEventKind kind, RasmRhinoHeadlessFlags headless, RasmRhinoEventWatcherCallbacks callbacks) -> std::expected<RasmRhinoHandle, Refusal>;

    auto unregister_watcher(RasmRhinoHandle watcher) -> std::expected<void, Refusal>;

private:
    auto start(const Watch& watch) -> std::expected<void, Refusal>;

    auto claim(const Watch& watch) -> std::expected<Watcher, Refusal>;

    auto reconcile(const Watch& watch) -> void;

    static inline constinit std::flat_multimap<Watch, Watcher>* idle_ = nullptr;

    std::array<std::uint8_t, sizeof(ON_UUID)> product_;
    std::shared_ptr<Subscriptions> subscriptions_;
    std::flat_map<Watch, Watcher> watchers_;
};

}
