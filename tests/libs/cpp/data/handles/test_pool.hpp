#pragma once

#include <cstdint>

namespace rasm::test {

// --- [ERRORS] --------------------------------------------------------------------------

enum class Test_error : std::uint8_t {
    declined,
    missing,
    out_of_range,
    mismatched,
};

}
