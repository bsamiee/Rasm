#pragma once

#include <cstdint>
#include <expected>
#include <memory>

#include "data/handles/pool.hpp"
#include "rhino/document/history/holds.hpp"
#include "rhino/document/snapshots/holds.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/handles.h"

namespace rhino::document {

// --- [SERVICES] ------------------------------------------------------------------------

struct State {
    static constexpr std::uint32_t pool_count{2U};

    explicit State(std::uint32_t first_pool) noexcept
        : snapshot_holds_{first_pool}, history_pauses_{first_pool + 1U} {}

    auto hold_snapshot(std::uint32_t document) -> std::expected<rasm_rhino_handle, values::Rhino_error>;
    auto restore_snapshot_hold(rasm_rhino_handle handle) -> std::expected<void, values::Rhino_error>;
    auto pause_history(std::uint32_t document) -> std::expected<rasm_rhino_handle, values::Rhino_error>;

    auto release(rasm_rhino_handle handle) noexcept -> std::expected<void, values::Rhino_error> {
        return handle.pool == snapshot_holds_.serial() ? snapshot_holds_.remove(handle) : history_pauses_.remove(handle);
    }

private:
    data::handles::Pool<std::shared_ptr<Snapshot_hold>, rasm_rhino_handle, values::Rhino_error> snapshot_holds_;
    data::handles::Pool<std::shared_ptr<History_pause>, rasm_rhino_handle, values::Rhino_error> history_pauses_;
};

}
