#pragma once

#include <compare>
#include <cstdint>
#include <expected>
#include <flat_map>
#include <memory>
#include <mutex>
#include <variant>
#include <vector>

#include "events/events.h"
#include "runtime/handles.hpp"

namespace rasm::rhino::events {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Watcher : std::uint8_t {
    EventWatcher,
    RdkEventWatcher,
    DisplayModeSettingsChanged,
    OnBeforePostReadViewUpdate,
};

// --- [MODELS] --------------------------------------------------------------------------

struct Watch {
    Watcher watcher;
    RasmRhinoHeadless headless;

    friend constexpr auto operator<=>(const Watch&, const Watch&) = default;
};

struct Subscription {
    Registration<RasmRhinoEventWatcherCallbacks> registration;
    RasmRhinoEventKind kind;
    RasmRhinoHeadless headless;
};

// --- [SERVICES] ------------------------------------------------------------------------

class ContinuousMainLoop;
class DefinedEventWatcher;
class DefinedRdkEventWatcher;
class DefinedDisplayModeSettingsWatcher;
class DefinedBeforePostReadViewWatcher;

using DefinedWatcher =
    std::variant<std::unique_ptr<DefinedEventWatcher>, std::unique_ptr<DefinedRdkEventWatcher>, std::unique_ptr<DefinedDisplayModeSettingsWatcher>, std::unique_ptr<DefinedBeforePostReadViewWatcher>>;

class Subscriptions {
public:
    Subscriptions() = default;

    Subscriptions(const Subscriptions&) = delete("watchers read subscriptions through the pointer their state shares");
    Subscriptions(Subscriptions&&) = delete("watchers read subscriptions through the pointer their state shares");
    auto operator=(const Subscriptions&) -> Subscriptions& = delete("watchers read subscriptions through the pointer their state shares");
    auto operator=(Subscriptions&&) -> Subscriptions& = delete("watchers read subscriptions through the pointer their state shares");

    ~Subscriptions() = default;

    __attribute__((locks_excluded(mutex_))) auto add(RasmRhinoEventKind kind, RasmRhinoHeadless headless, RasmRhinoEventWatcherCallbacks callbacks) -> std::expected<RasmRhinoHandle, Refusal>;

    __attribute__((locks_excluded(mutex_))) auto remove(RasmRhinoHandle handle) -> std::expected<void, Refusal>;

    __attribute__((locks_excluded(mutex_))) auto clear() -> void;

    __attribute__((locks_excluded(mutex_))) auto find(RasmRhinoHandle handle) -> std::expected<std::shared_ptr<const Subscription>, Refusal>;

    __attribute__((locks_excluded(mutex_))) auto select(RasmRhinoEventKind kind, RasmRhinoHeadless headless) -> std::vector<RasmRhinoHandle>;

private:
    std::mutex mutex_;
    Pool<std::shared_ptr<const Subscription>> pool_ __attribute__((guarded_by(mutex_)));
};

class State {
public:
    explicit State(const ON_UUID& product);

    State(const State&) = delete("one session owns the watchers Rhino calls");
    State(State&&) = delete("one session owns the watchers Rhino calls");
    auto operator=(const State&) -> State& = delete("one session owns the watchers Rhino calls");
    auto operator=(State&&) -> State& = delete("one session owns the watchers Rhino calls");

    ~State();

    auto register_watcher(RasmRhinoEventKind kind, RasmRhinoHeadless headless, RasmRhinoEventWatcherCallbacks callbacks) -> std::expected<RasmRhinoHandle, Refusal>;

    auto unregister_watcher(RasmRhinoHandle watcher) -> std::expected<void, Refusal>;

    auto enable_continuous_main_loop() -> std::expected<RasmRhinoHandle, Refusal>;

    auto disable_continuous_main_loop(RasmRhinoHandle loop) -> std::expected<void, Refusal>;

private:
    auto start(const Watch& watch) -> std::expected<void, Refusal>;

    ON_UUID product_;
    std::shared_ptr<Subscriptions> subscriptions_;
    std::flat_map<Watch, DefinedWatcher> watchers_;
    std::weak_ptr<const ContinuousMainLoop> continuous_;
    Pool<std::shared_ptr<const ContinuousMainLoop>> loops_;
};

}
