#pragma once

#include <cstdint>

#include "data/handles/pool.hpp"

namespace rasm::test {

// --- [ERRORS] --------------------------------------------------------------------------

enum class Test_error : std::uint8_t {
    declined,
    missing,
    out_of_range,
    mismatched,
};

// --- [SERVICES] ------------------------------------------------------------------------

template <typename Value>
using Test_pool = rasm::data::Pool<Value, rasm::data::Handle, Test_error>;

}
