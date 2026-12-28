#pragma once

#include <Metal/Metal.h>

#include <functional>
#include <memory>

#include "graphics/simulation/world.hxx"
#include "ocean.h"

namespace graphics::simulation {

struct Water {
    effect_water_bands bands{};
    simulation_domain domain{};
    id<MTLTexture> _Nullable waves{};
    id<MTLTexture> _Nullable motion{};
    id<MTLTexture> _Nullable shallow{};
    id<MTLTexture> _Nullable liquid{};
};

struct Foam_input {
    std::shared_ptr<const Member> track;
    std::function<Water(const Step&)> read;

    template <typename Solver, typename Take>
    static auto from(const Handle<Solver>& solver, Take take) -> Foam_input {
        return {solver.track, [track = solver.track, take](const Step& step) {
                    return step.state(*track).transform([&](const auto& state) { return take(track->solver(), state); }).value_or(Water{});
                }};
    }
};

auto surface_of(const simulation_shallow& water) -> Foam_input;
auto surface_of(const simulation_liquid& water) -> Foam_input;

}
