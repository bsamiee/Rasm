#pragma once

#include <compare>
#include <expected>
#include <flat_map>
#include <memory>
#include <mutex>
#include <optional>
#include <variant>
#include <vector>

#include "rhino/events/events.h"
#include "rhino/runtime/handles.hpp"

namespace rasm::rhino::events {

// --- [MODELS] --------------------------------------------------------------------------

struct Watch {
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

using Watcher =
    std::variant<std::unique_ptr<DefinedEventWatcher>, std::unique_ptr<DefinedRdkEventWatcher>, std::unique_ptr<DefinedDisplayModeSettingsChanged>, std::unique_ptr<DefinedOnBeforePostReadViewUpdate>>;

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

    State(const State&) = delete("one session owns the watchers Rhino calls");
    State(State&&) = delete("one session owns the watchers Rhino calls");
    auto operator=(const State&) -> State& = delete("one session owns the watchers Rhino calls");
    auto operator=(State&&) -> State& = delete("one session owns the watchers Rhino calls");

    ~State();

    auto register_watcher(RasmRhinoEventKind kind, RasmRhinoHeadlessFlags headless, RasmRhinoEventWatcherCallbacks callbacks) -> std::expected<RasmRhinoHandle, Refusal>;

    auto unregister_watcher(RasmRhinoHandle watcher) -> std::expected<void, Refusal>;

private:
    auto start(const Watch& watch) -> std::expected<void, Refusal>;

    auto reconcile(const Watch& watch) -> void;

    ON_UUID product_;
    std::shared_ptr<Subscriptions> subscriptions_;
    std::flat_map<Watch, Watcher> watchers_;
};

}
