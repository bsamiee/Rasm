#pragma once

#include <RhRdkPlugIn.h>

#include <cstdint>
#include <expected>
#include <memory>

#include "data/handles/pool.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/handles.h"

namespace rhino::render {

// --- [SERVICES] ------------------------------------------------------------------------

class State {
public:
    static constexpr std::uint32_t pool_count{1U};

    explicit State(std::uint32_t first_pool);
    ~State();

    auto pause(std::int32_t expected_changes, bool wait_cursor) -> std::expected<rasm_rhino_handle, values::Rhino_error>;

    auto release(rasm_rhino_handle handle) noexcept -> std::expected<void, values::Rhino_error>;

private:
    data::handles::Pool<std::unique_ptr<CRhRdkDisplayUpdate>, rasm_rhino_handle, values::Rhino_error> pauses_;
};

}
