#pragma once

#include <cstdint>
#include <expected>
#include <span>
#include <string>

#include "graphics/emulation/image.hxx"
#include "graphics/emulation/raster.hxx"
#include "graphics/scheduling/plan.h"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

// --- [TYPES] ---------------------------------------------------------------------------

struct Supplied {
    std::uint32_t role{};
    const emulation::Image* _Nullable image{};
    void* _Nullable buffer{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto shape_of(const scheduling_resource& resource) -> emulation::Raster_shape;

auto run(const scheduling_plan& plan, std::span<const Supplied> supplied, std::uint32_t workers = 0U) -> std::expected<void, std::string>;

}

#pragma clang assume_nonnull end
