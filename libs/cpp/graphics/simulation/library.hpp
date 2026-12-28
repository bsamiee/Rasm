#pragma once

#include <memory>

#include "graphics/scheduling/queue.hpp"
#include "library.h"

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

struct simulation_library {
    std::shared_ptr<graphics::scheduling::Queue> queue;
};

#pragma clang assume_nonnull end
