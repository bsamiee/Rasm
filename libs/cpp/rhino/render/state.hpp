#pragma once

#include <cstdint>
#include <expected>
#include <memory>

#include "data/handles/pool.hpp"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/records.h"

namespace rhino::render {

// --- [SERVICES] ------------------------------------------------------------------------

class State {
public:
    static constexpr std::uint32_t pool_count{1U};

    explicit State(std::uint32_t first_pool) noexcept
        : pauses_{first_pool} {}

    auto pause(std::int32_t expected_changes, bool wait_cursor) -> std::expected<rasm_rhino_handle, values::Rhino_error> {
        return values::all(values::require(values::on_main_thread(), values::Rhino_error::declined), values::require(expected_changes >= -1, values::Rhino_error::out_of_range)).and_then([&] {
            return pauses_.add([&](rasm_rhino_handle) { return std::make_unique<CRhRdkDisplayUpdate>(expected_changes, wait_cursor); });
        });
    }

    auto release(rasm_rhino_handle handle) noexcept -> std::expected<void, values::Rhino_error> {
        return values::all(values::require(handle.pool == pauses_.serial(), values::Rhino_error::mismatched), values::require(values::on_main_thread(), values::Rhino_error::declined)).and_then([&] {
            return pauses_.remove(handle);
        });
    }

private:
    data::handles::Pool<std::unique_ptr<CRhRdkDisplayUpdate>, rasm_rhino_handle, values::Rhino_error> pauses_;
};

}
