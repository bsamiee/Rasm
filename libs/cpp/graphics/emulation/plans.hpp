#pragma once

#include <cstdint>
#include <expected>
#include <span>
#include <string>

#include "graphics/scheduling/plan.h"
#include "image.hpp"
#include "raster.hpp"

#pragma clang assume_nonnull begin

namespace graphics::emulation {

// --- [TYPES] ---------------------------------------------------------------------------

struct Supplied {
    std::uint32_t role{};
    const Image* _Nullable image{};
    void* _Nullable buffer{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto shape_of(const scheduling_resource& resource) -> Raster_shape;

auto run(const scheduling_plan& plan, std::span<const Supplied> supplied, std::uint32_t workers = 0U) -> std::expected<void, std::string>;

}

#pragma clang assume_nonnull end
