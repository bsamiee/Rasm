#pragma once

#include <map>
#include <optional>

#include "graphics/effects/simulation/pressure.hpp"
#include "graphics/effects/simulation/combustion.h"
#include "graphics/effects/simulation/domain.h"
#include "graphics/effects/simulation/fluids.h"
#include "graphics/effects/simulation/simulation.h"
#include "graphics/scheduling/outcome.hpp"
#include "graphics/scheduling/schedule.hpp"
#include "graphics/scheduling/transients.hpp"
#include <MacTypes.h>
#include <Metal/MTLTypes.h>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <objc/objc.h>
#include <simd/packed.h>
#include <vector>

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

namespace graphics::simulation {

struct Line {
    std::size_t axis;
    std::size_t length;
};

struct Drive {
    packed_float2 active;
    float speed;
};

struct Scene {
    fluid_parameters fluid;
    simulation_air air;
    std::optional<combustion_fuel> fuel;
    id<MTLTexture> _Nullable force;
    Shapes sources;
    Shapes obstacles;
    std::vector<Drive> drives;
};

struct Checkpoint {
    float speed;
    std::array<id<MTLTexture> _Nullable, 4> state;
};

}

struct simulation_fluid {
    simulation_library library;
    simulation_domain domain;
    simulation_resolution resolution;
    std::vector<graphics::simulation::Level> levels;
    id<MTLTexture> velocity;
    id<MTLTexture> acceleration;
    id<MTLTexture> quantity;
    id<MTLTexture> quantity_next;
    id<MTLBuffer> fastest;
    graphics::scheduling::Transients drafts;
    id<MTLTexture> _Nullable vorticity{};
    id<MTLTexture> _Nullable walls{};
    id<MTLTexture> _Nullable reaction{};
    std::uint64_t frame{};
    float speed{};
    std::map<std::uint64_t, std::shared_ptr<const graphics::simulation::Scene>> scenes{};
    std::shared_ptr<const graphics::simulation::Scene> scene{};
    std::map<std::uint64_t, graphics::simulation::Checkpoint> history{};
    std::uint64_t spacing{1U};

    auto open(std::size_t level) const -> id<MTLTexture> _Nullable { return scene->obstacles.count > 0U ? levels[level].faces : nil; }

    auto change(const simulation_scene& next) -> graphics::scheduling::Outcome<>;
    auto advance(double time) -> graphics::scheduling::Outcome<>;

private:
    auto state() const -> std::array<id<MTLTexture> _Nullable, 4> { return {velocity, quantity, levels.front().pressure, reaction}; }

    auto lines() const -> std::vector<graphics::simulation::Line>;
    auto direct(const graphics::simulation::Shapes& obstacles) const -> bool;
    auto transformed() const -> std::vector<graphics::scheduling::Pass>;
    auto entered(graphics::scheduling::Schedule& schedule) -> graphics::scheduling::Outcome<>;
    auto stepped(graphics::scheduling::Schedule& schedule, double time, float interval) -> graphics::scheduling::Outcome<>;
    auto framed(graphics::scheduling::Schedule& schedule) -> graphics::scheduling::Outcome<>;
    auto driven(double start) const -> float;
    auto spared(std::uint64_t next) -> std::optional<std::array<id<MTLTexture> _Nullable, 4>>;
    auto recalled(graphics::scheduling::Schedule& schedule, std::uint64_t target) -> graphics::scheduling::Outcome<>;
};

#pragma clang assume_nonnull end
