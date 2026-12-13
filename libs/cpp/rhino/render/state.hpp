#pragma once

#include <RhRdkPlugIn.h>

#include <cstdint>
#include <expected>
#include <memory>

#include "data/handles/pool.hpp"
#include "rhino/core/status.hpp"

namespace rasm::rhino::render {

// --- [SERVICES] ------------------------------------------------------------------------

class State {
public:
    static constexpr std::uint32_t pool_count{1U};

    explicit State(std::uint32_t first_pool);
    ~State();

    auto pause(std::int32_t expected_changes, bool wait_cursor) -> std::expected<rasm_rhino_handle, Refusal>;

    auto release(rasm_rhino_handle handle) noexcept -> std::expected<void, Refusal>;

private:
    data::handles::Pool<std::unique_ptr<CRhRdkDisplayUpdate>, rasm_rhino_handle, Refusal> pauses_;
};

}
