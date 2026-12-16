#pragma once

#include <cstdint>
#include <expected>
#include <memory>

#include "data/handles/slot_map.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/records.h"

namespace rhino::document {

// --- [SERVICES] ------------------------------------------------------------------------

class Snapshot_hold;
class History_pause;

struct State {
    static constexpr std::uint32_t pool_count{2U};

    explicit State(std::uint32_t first_pool) noexcept
        : snapshot_holds_{first_pool}, history_pauses_{first_pool + 1U} {}

    auto hold_snapshot(std::uint32_t document) -> std::expected<rhino_handle, values::Rhino_error>;
    auto restore_snapshot_hold(rhino_handle handle) -> std::expected<void, values::Rhino_error>;
    auto pause_history(std::uint32_t document) -> std::expected<rhino_handle, values::Rhino_error>;

    auto release(rhino_handle handle) noexcept -> std::expected<void, values::Rhino_error> {
        return handle.pool == snapshot_holds_.serial() ? snapshot_holds_.remove(handle) : history_pauses_.remove(handle);
    }

private:
    data::handles::Slot_map<std::shared_ptr<Snapshot_hold>, rhino_handle, values::Rhino_error> snapshot_holds_;
    data::handles::Slot_map<std::shared_ptr<History_pause>, rhino_handle, values::Rhino_error> history_pauses_;
};

}
