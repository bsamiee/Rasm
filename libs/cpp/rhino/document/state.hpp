#pragma once

#include <atomic>
#include <cstdint>
#include <expected>
#include <memory>

#include "data/handles/pool.hpp"
#include "rhino/core/status.hpp"
#include "rhino/document/document.h"

namespace rasm::rhino::document {

// --- [SERVICES] ------------------------------------------------------------------------

class Defined_pick_filter;
class Snapshot_hold;
class History_pause;

struct State {
    static constexpr std::uint32_t pool_count = 3;

    explicit State(std::uint32_t first_pool);

    auto register_pick_filter(const rasm_rhino_pick_filter& description, rasm_rhino_pick_filter_callbacks callbacks) -> std::expected<rasm_rhino_handle, Refusal>;

    auto hold_snapshot(std::uint32_t document) -> std::expected<rasm_rhino_handle, Refusal>;

    auto restore_snapshot_hold(rasm_rhino_handle handle) -> std::expected<void, Refusal>;

    auto pause_history(std::uint32_t document) -> std::expected<rasm_rhino_handle, Refusal>;

    auto release(rasm_rhino_handle handle) noexcept -> std::expected<void, Refusal>;

    auto close() noexcept -> void;

private:
    std::shared_ptr<std::atomic<bool>> filters_open_;
    data::handles::Pool<std::shared_ptr<Defined_pick_filter>, rasm_rhino_handle, Refusal> pick_filters_;
    data::handles::Pool<std::shared_ptr<Snapshot_hold>, rasm_rhino_handle, Refusal> snapshot_holds_;
    data::handles::Pool<std::shared_ptr<History_pause>, rasm_rhino_handle, Refusal> history_pauses_;
};

}
