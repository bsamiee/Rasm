#include "gradients.h"

#import <Metal/Metal.h>

#include <algorithm>
#include <array>
#include <cstdint>
#include <expected>
#include <span>

#include "graphics/scheduling/outcome.hpp"
#include "graphics/scheduling/queue.hpp"
#include "graphics/simulation/library.hpp"
#include "graphics/simulation/world.hpp"

namespace {

using graphics::scheduling::Bound;
using graphics::scheduling::Failure;
using graphics::simulation::Planner;

}

// --- [INTERFACE]

auto simulation_potential_solve(simulation_library* library, const simulation_potential* potential, scheduling_pace pace, void** error) noexcept -> scheduling_status {
    return graphics::scheduling::reported(error, [&]() -> std::expected<void, Failure> {
        constexpr auto roles = simulation_potential_role_held + 1U;
        const id<MTLTexture> result = potential->result;
        const std::array<id<MTLTexture> _Nullable, roles> pictures{result, potential->source, potential->slopes, potential->guide, potential->mask, potential->held};
        const auto fits = [&](id<MTLTexture> _Nullable held) { return held == nil || (held.width == result.width && held.height == result.height && held.textureType == MTLTextureType2D); };
        return graphics::scheduling::valid({{.holds = std::ranges::all_of(pictures, fits), .reason = "every picture has the pixels of the result"}}).and_then([&] {
            std::array<Bound, roles> resources{};
            std::ranges::transform(pictures, resources.begin(), [](id<MTLTexture> _Nullable held) static { return Bound{.resource = held}; });
            auto operation =
                Planner<simulation_potential_problem, simulation_potential_plan>::operation(potential->problem, resources, std::uint64_t{1} << static_cast<unsigned>(simulation_potential_role_result));
            operation.request.width = static_cast<std::uint32_t>(result.width);
            operation.request.height = static_cast<std::uint32_t>(result.height);
            return library->queue->run(std::span{&operation, 1UZ}, {.pace = pace});
        });
    });
}
