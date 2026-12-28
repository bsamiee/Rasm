#pragma once

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
#include <optional>
#include <ranges>
#include <utility>
#include <vector>

#include "data/outcomes/traversal.hpp"
#include "graphics/scheduling/operations.hpp"
#include "graphics/scheduling/outcome.hpp"
#include "graphics/scheduling/queue.hpp"
#include "graphics/scheduling/schedule.hpp"
#include "graphics/scheduling/transients.hpp"
#include "library.h"

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

struct simulation_library {
    graphics::scheduling::Executor executor;

    auto queue() const -> graphics::scheduling::Queue& { return executor.queue(); }

    auto device() const -> id<MTLDevice> { return queue().device(); }

    auto storing() const -> graphics::scheduling::Storing {
        const auto memory = queue().memory();
        return {.device = memory.device, .host = memory.host};
    }
};

namespace graphics::simulation {

using scheduling::Rule;
using scheduling::valid;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LIMITS]

constexpr auto within(std::uint32_t count, std::uint32_t most) -> bool { return count > 0U && count <= most; }

}

#pragma clang assume_nonnull end
