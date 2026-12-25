#pragma once

#include "graphics/effects/simulation/pressure.h"
#include "graphics/effects/simulation/simulation.hpp"

#pragma clang assume_nonnull begin

namespace graphics::simulation {

// --- [TYPES] ---------------------------------------------------------------------------

struct Level {
    MTLSize cells;
    id<MTLTexture> pressure;
    id<MTLTexture> source;
    id<MTLTexture> _Nullable faces;
    id<MTLTexture> _Nullable drains{};
};

struct Multigrid {
    simulation_domain domain;
    std::span<const Level> levels;
    bool fenced;

    auto coarsened() const -> std::vector<scheduling::Pass>;
    auto cycled(std::size_t level, bool guessed) const -> std::vector<scheduling::Pass>;

private:
    auto kernel(std::string name, std::vector<scheduling::Constant> constants = {}) const -> scheduling::Kernel;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto hierarchy(MTLSize finest) -> std::vector<MTLSize>;

auto joined(std::ranges::input_range auto&& parts) -> std::vector<scheduling::Pass> {
    return std::forward<decltype(parts)>(parts) | std::views::join | std::ranges::to<std::vector>();
}

}

#pragma clang assume_nonnull end
