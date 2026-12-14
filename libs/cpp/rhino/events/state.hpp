#pragma once

#include <atomic>
#include <cstdint>
#include <expected>
#include <memory>
#include <vector>

#include "data/handles/pool.hpp"
#include "rhino/core/main_thread.hpp"
#include "rhino/core/status.hpp"
#include "rhino/events/events.h"

namespace rasm::rhino::events {

struct Watch;
struct Watcher_factory;
class Subscription;
class Watcher;

// --- [SERVICES] ------------------------------------------------------------------------

class State {
public:
    State(const ON_UUID& product, std::uint32_t serial);

    State(State&&) = delete("the state owns its SDK watchers and subscription handles");
    auto operator=(State&&) -> State& = delete("the state owns its SDK watchers and subscription handles");

    ~State();

    auto watch(std::uint64_t selected, rasm_rhino_headless_flags headless, const ON_UUID& subject, rasm_rhino_event_watcher_callbacks callbacks) -> std::expected<rasm_rhino_handle, Refusal>;

    auto release(rasm_rhino_handle handle) noexcept -> std::expected<void, Refusal>;

    auto close() noexcept -> void;

private:
    ON_UUID product_;
    std::shared_ptr<std::atomic<bool>> open_;
    data::handles::Pool<std::shared_ptr<Subscription>, rasm_rhino_handle, Refusal> subscriptions_;

    struct Source final : Protected_region::Retire_node {
        Source(std::unique_ptr<Watcher> started, std::uint64_t covered) noexcept;
        ~Source();

        std::unique_ptr<Watcher> watcher;
        std::uint64_t kinds;
    };

    struct Attachment;

    auto attach(const Watch& watch, Watcher_factory factory, const std::shared_ptr<Subscription>& subscription) -> std::expected<Attachment, Refusal>;

    auto stage(const Watch& watch, const std::shared_ptr<Subscription>& subscription) -> std::expected<std::vector<Attachment>, Refusal>;

    auto install(const Watch& watch, std::shared_ptr<Subscription> subscription) -> std::expected<rasm_rhino_handle, Refusal>;

    auto retire_idle_windows() noexcept -> void;

    std::vector<std::shared_ptr<Source>> sources_{};
    bool staging_{false};
};

}
