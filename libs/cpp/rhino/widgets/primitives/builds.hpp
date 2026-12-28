#pragma once

#include <cstdint>

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

struct Primitive_cache;
class Reader;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto build(const Reader& reader, std::uint32_t primitive) -> const Primitive_cache&;

}
