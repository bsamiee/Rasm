#pragma once

#include <cstdint>

namespace rhino::modeling {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Control_kind : std::uint8_t { curves = 1, surfaces = 2, cage = 3 };

}
