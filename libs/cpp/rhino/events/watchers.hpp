#pragma once

#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <stop_token>

#include "rhino/errors.hpp"
#include "rhino/identities.h"
#include "rhino/slot_map.hpp"
#include "watchers.h"

namespace rhino::events {

// --- [TYPES] ---------------------------------------------------------------------------

class Continuous_main_loop;
struct Close_observer;

struct Close_listener {
    std::shared_ptr<const Close_observer> observer{};
};

class Watchers {
public:
    static constexpr std::uint32_t pool_count{2U};

    static auto application() -> std::shared_ptr<CRhinoEventWatcher>;

    Watchers(const ON_UUID& product, std::uint32_t first_pool, std::stop_token closing);

    auto watch(const rhino_watch& watch, rhino_watch_callbacks callbacks) -> std::expected<rhino_handle, values::Rhino_error>;

    auto continue_main_loop() -> std::expected<rhino_handle, values::Rhino_error>;

    auto release(rhino_handle handle) noexcept -> std::expected<void, values::Rhino_error>;

private:
    struct Watch;

    const std::stop_token closing_;
    const ON_UUID product_;
    values::Slot_map<std::shared_ptr<Watch>> watches_;
    values::Slot_map<std::shared_ptr<Continuous_main_loop>> loops_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto on_close_document(std::function<void(CRhinoDoc&)> callback, std::optional<std::uint32_t> document = std::nullopt) -> std::expected<Close_listener, values::Rhino_error>;

}
