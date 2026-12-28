#pragma once

#include <cstdint>

#include "stages.hpp"
#include "surveys.hpp"
#include "windows.hpp"

namespace graphics::materials {

// --- [TYPES] ---------------------------------------------------------------------------

struct Memory_plan {
    Texels part{};
    double peak{};
    double least{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto side_for(const Stages& stages, double budget, std::uint32_t reduction) -> std::uint32_t;

auto plan_memory(const Stages& stages, double budget) -> Memory_plan;

auto seconds_of(const Stages& stages, const Memory_plan& plan) -> double;

}
