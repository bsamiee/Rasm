#pragma once

#include <cstdint>

namespace data::handles {

// --- [ERRORS] --------------------------------------------------------------------------

enum class Handles_error : std::uint8_t {
    mismatched,
    missing,
    out_of_range,
};

}
