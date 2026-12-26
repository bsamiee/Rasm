#pragma once

#include <cstdint>

#include "graphics/effects/simulation/simulation.h"
#include "graphics/effects/simulation/simulation.hpp"

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

struct simulation_particles {
    simulation_library library;
    std::uint32_t capacity{};
    std::uint32_t first{};
    std::array<id<MTLBuffer>, 3> buffers;
    std::array<id<MTLBuffer>, 3> drafts;
    double owed{};
    bool ready{};
    particle_path path{};
};

#pragma clang assume_nonnull end
