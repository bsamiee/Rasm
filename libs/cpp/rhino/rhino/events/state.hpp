#pragma once

#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
#include <vector>

#include "rhino/events/events.h"
#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::events {

// --- [TYPES] ---------------------------------------------------------------------------

class Watcher;

// --- [SERVICES] ------------------------------------------------------------------------

class State {
public:
    State(const ON_UUID& product, std::uint32_t serial);

    State(const State&) = delete("each subscription detaches its watcher once, at release or at the end of this state");
    State(State&&) = delete("each subscription detaches its watcher once, at release or at the end of this state");
    auto operator=(const State&) -> State& = delete("each subscription detaches its watcher once, at release or at the end of this state");
    auto operator=(State&&) -> State& = delete("each subscription detaches its watcher once, at release or at the end of this state");

    ~State();

    auto watch(rasm_rhino_event_kind kind, rasm_rhino_headless_flags headless, const ON_UUID& subject, rasm_rhino_event_watcher_callbacks callbacks) -> std::expected<rasm_rhino_handle, Refusal>;

    auto release(rasm_rhino_handle handle) -> std::expected<void, Refusal>;

private:
    static inline constinit std::vector<std::unique_ptr<Watcher>>* watchers = nullptr;

    ON_UUID product_;
    Pool<std::size_t> subscriptions_;
};

}
