#pragma once

#import <Metal/MTLBuffer.h>
#import <Metal/MTLDevice.h>

#include <cstddef>
#include <expected>
#include <span>

#include "graphics/scheduling/outcome.hpp"

#pragma clang assume_nonnull begin

namespace graphics::materials {

// --- [TYPES] ---------------------------------------------------------------------------

struct List_link {
    std::size_t block;
    std::size_t offset;
    std::size_t target;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto linked(id<MTLDevice> device, std::span<const std::span<const std::byte>> blocks, std::span<const List_link> links) -> std::expected<id<MTLBuffer>, scheduling::Failure>;

}

#pragma clang assume_nonnull end
