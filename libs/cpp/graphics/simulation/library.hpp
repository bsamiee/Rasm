#pragma once

#include <cstdint>
#include <memory>

#include "graphics/scheduling/queue.hpp"
#include "library.h"

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

struct simulation_library {
    std::shared_ptr<graphics::scheduling::Queue> queue;
};

namespace graphics::simulation {

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto within(std::uint32_t count, std::uint32_t most) -> bool { return count > 0U && count <= most; }

}

#pragma clang assume_nonnull end
