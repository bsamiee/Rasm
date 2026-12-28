#pragma once

#include <Metal/Metal.h>
#include <objc/objc.h>
#include <simd/packed.h>

#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "flow.h"
#include "graphics/scheduling/outcome.hpp"
#include "graphics/scheduling/queue.hpp"
#include "graphics/simulation/domain.hpp"
#include "graphics/simulation/followed_rows.hpp"
#include "graphics/simulation/world.hpp"

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

namespace graphics::simulation {

class Fluid {
public:
    struct Drive {
        packed_float2 active;
        float speed;
        float uneven;
    };

    struct Scene {
        simulation_fluid_scene stated;
        std::vector<simulation_fluid_source> sources;
        std::vector<simulation_body> bodies;
        std::shared_ptr<const Kept_fields> follows;
        std::vector<Drive> drives;
        bool direct{};
        Needs needs{};

        auto whole() const [[clang::lifetimebound]] -> simulation_fluid_scene;
    };

    struct Placed {
        simulation_fluid_role role;
        field_picture volume;
    };

    struct State {
        scheduling::Stream frames{};
        id<MTLBuffer> _Nullable measures{};
        std::array<Placed, simulation_quantity_count> fields{};
        std::vector<std::shared_ptr<const Lease>> leases{};

        auto texture(simulation_fluid_role role) const -> id<MTLTexture> _Nullable { return static_cast<id<MTLTexture>>(frames.resource(role)); }

        auto measured(simulation_measure measure) const -> float { return data::outcomes::borrowed(static_cast<const float*>(measures.contents), simulation_measure_count)[measure]; }
    };

    static auto open(const simulation_domain& domain, const simulation_resolution& resolution) -> std::expected<Fluid, scheduling::Failure>;

    auto domain() const -> const simulation_domain& { return domain_; }

    auto scene(const simulation_fluid_scene& stated, double frame) const -> std::expected<Scene, scheduling::Failure>;
    auto field(const State& state, simulation_quantity quantity, double time, std::uint32_t slot) const -> std::expected<field_picture, scheduling::Failure>;
    auto motion(const State& state) const -> std::expected<motion_field, scheduling::Failure>;

    auto blank(Step& step, const Scene& scene) const -> std::expected<State, scheduling::Failure>;
    auto stepped(Step& step, const Scene& scene, const State& before) const -> std::expected<State, scheduling::Failure>;
    auto checked(const State& state) const -> std::expected<void, scheduling::Failure>;

    auto joined(const Scene&, const Scene& next) const -> Scene { return next; }

private:
    struct Plan : Planner<simulation_fluid_step, simulation_fluid_plan> {};

    Fluid(const simulation_domain& domain, const simulation_resolution& resolution)
        : domain_{domain}, resolution_{resolution}, cells_{resolved(domain, resolution.cell)} {}

    auto stated(const simulation_fluid_scene& scene [[clang::lifetimebound]], double time, double interval) const -> simulation_fluid_step;
    auto divided(const Scene& scene, const State& before, const Moment& moment, simulation_fluid_step frame) const -> simulation_fluid_step;
    auto solved(Step& step, const State& before, const simulation_fluid_step& frame) const -> std::expected<State, scheduling::Failure>;

    simulation_domain domain_;
    simulation_resolution resolution_;
    std::array<std::uint32_t, 3> cells_;
};

}

struct simulation_fluid {
    graphics::simulation::Handle<graphics::simulation::Fluid> held;
};

#pragma clang assume_nonnull end
