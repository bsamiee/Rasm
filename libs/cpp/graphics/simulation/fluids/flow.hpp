#pragma once

#include <MacTypes.h>
#import <Metal/MTLTypes.h>
#include <objc/objc.h>
#include <simd/packed.h>

#include <cstddef>
#include <cstdint>
#include <memory>
#include <optional>
#include <vector>

#include "combustion.h"
#include "flow.h"
#include "graphics/scheduling/outcome.hpp"
#include "graphics/scheduling/schedule.hpp"
#include "graphics/scheduling/transients.hpp"
#include "graphics/simulation/domain.hpp"
#include "graphics/simulation/library.h"
#include "graphics/simulation/potentials/poisson.hpp"
#include "graphics/simulation/timeline.hpp"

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
    float uneven;
};

struct Scene {
    simulation_fluid_parameters fluid;
    simulation_air air;
    simulation_fuel fuel;
    id<MTLTexture> _Nullable force;
    Shapes sources;
    Shapes bodies;
    bool fenced;
    bool warming;
    bool colored;
    bool aged;
    std::vector<Drive> drives;
};

struct Flow_state {
    id<MTLTexture> velocity;
    id<MTLTexture> pressure;
    id<MTLTexture> matter;
    id<MTLTexture> burning;
    id<MTLTexture> _Nullable color{};
    id<MTLTexture> _Nullable age{};
    float crossed{};
    float uneven{};
    float interval{};

    auto textures() const -> std::array<id<MTLTexture> _Nullable, 6> { return {velocity, pressure, matter, burning, color, age}; }
};

}

struct simulation_fluid {
    simulation_library library;
    simulation_domain domain;
    simulation_resolution resolution;
    graphics::simulation::Timeline<graphics::simulation::Scene, graphics::simulation::Flow_state> timeline;
    std::vector<graphics::simulation::Level> levels;
    graphics::simulation::Flow_state standing{};
    graphics::simulation::Flow_state fresh{};
    id<MTLBuffer> measures;
    graphics::scheduling::Transients drafts;
    id<MTLTexture> _Nullable color_draft{};
    id<MTLTexture> _Nullable age_draft{};
    graphics::simulation::Enclosure enclosure{};
    graphics::simulation::Enclosure enclosure_next{};
    std::shared_ptr<const graphics::simulation::Scene> scene{};

    auto edit(const simulation_fluid_scene& next) -> std::expected<void, graphics::scheduling::Failure>;
    auto advance(double time, scheduling_pace pace) -> std::expected<void, graphics::scheduling::Failure>;
    auto stored(graphics::simulation::Flow_state& state, bool colored, bool aged) const -> std::expected<void, graphics::scheduling::Failure>;
    auto field(simulation_quantity quantity, std::uint32_t slot) const -> std::expected<field_volume, graphics::scheduling::Failure>;

private:
    struct Span {
        double start;
        float interval;
        bool even;
    };

    auto lines() const -> std::vector<graphics::simulation::Line>;
    auto direct(bool fenced) const -> bool;
    auto transformed() const -> std::vector<graphics::scheduling::Pass>;
    auto entered(graphics::scheduling::Schedule& schedule) -> std::expected<void, graphics::scheduling::Failure>;
    auto stepped(graphics::scheduling::Schedule& schedule, const graphics::simulation::Flow_state& from, const graphics::simulation::Flow_state& into, Span span) const
        -> std::expected<void, graphics::scheduling::Failure>;
    auto framed(graphics::scheduling::Schedule& schedule) -> std::expected<void, graphics::scheduling::Failure>;
    auto driven(double start, float graphics::simulation::Drive::* measure) const -> float;
    auto spared() -> std::optional<graphics::simulation::Flow_state>;
    auto restored(graphics::scheduling::Schedule& schedule, const std::optional<graphics::simulation::Flow_state>& kept) -> std::expected<void, graphics::scheduling::Failure>;
};

#pragma clang assume_nonnull end
