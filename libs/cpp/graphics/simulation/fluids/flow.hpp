#pragma once

#include <MacTypes.h>
#import <Metal/MTLTypes.h>
#include <objc/objc.h>
#include <simd/packed.h>

#include <cstddef>
#include <cstdint>
#include <memory>
#include <optional>
#include <span>
#include <vector>

#include "combustion.h"
#include "flow.h"
#include "graphics/scheduling/outcome.hpp"
#include "graphics/scheduling/queue.hpp"
#include "graphics/scheduling/transients.hpp"
#include "graphics/simulation/domain.hpp"
#include "graphics/simulation/followed_rows.hpp"
#include "graphics/simulation/potentials/poisson.hpp"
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

    struct Whole {
        simulation_fluid_numbers numbers;
        simulation_air air;
    };

    struct Scene {
        Whole stated;
        std::vector<simulation_fluid_source> sources;
        Bodies bodies;
        std::shared_ptr<const Kept_fields> follows;
        std::uint32_t tracked;
        bool fenced;
        bool warming;
        bool colored;
        bool curled;
        std::vector<Drive> drives;
        Needs needs;

        auto tracks(simulation_quantity quantity) const -> bool { return (tracked >> static_cast<unsigned>(quantity) & 1U) != 0U; }
    };

    struct State {
        id<MTLTexture> velocity;
        id<MTLTexture> pressure;
        id<MTLTexture> matter;
        id<MTLTexture> burning;
        id<MTLTexture> _Nullable color;
        id<MTLTexture> _Nullable age;
        id<MTLTexture> _Nullable vorticity;
        id<MTLTexture> _Nullable motion;
        id<MTLTexture> _Nullable picture;
        id<MTLBuffer> measures;
        simulation_air air;
        simulation_fuel fuel;
        float interval{};
        Enclosure enclosure{};
        std::shared_ptr<const Lease> enclosed{};
        std::vector<std::shared_ptr<const Lease>> leases{};
    };

    static auto open(const simulation_library& library, const simulation_domain& domain, const simulation_resolution& resolution) -> std::expected<Fluid, scheduling::Failure>;

    auto domain() const -> const simulation_domain& { return domain_; }

    auto scene(const simulation_fluid_scene& stated, double frame) const -> std::expected<Scene, scheduling::Failure>;
    auto field(const State& state, simulation_quantity quantity, double time, std::uint32_t slot) const -> std::expected<field_picture, scheduling::Failure>;

    auto motion(const State& state) const -> std::expected<motion_field, scheduling::Failure>;

    auto blank(Step& step, const Scene& scene) const -> std::expected<State, scheduling::Failure>;
    auto stepped(Step& step, const Scene& scene, const State& before) const -> std::expected<State, scheduling::Failure>;
    auto checked(const State& state) const -> std::expected<void, scheduling::Failure>;

    auto joined(const Scene&, const Scene& next) const -> Scene { return next; }

private:
    struct Line {
        std::size_t axis;
        std::size_t length;
    };

    struct Drafts {
        std::vector<Level> levels;
        id<MTLBuffer> balance;
        id<MTLTexture> _Nullable color;
        id<MTLTexture> _Nullable age;
    };

    struct Lowered {
        Whole whole;
        Bound_rows matter;
        Bound_rows forces;
    };

    struct Span {
        double start;
        double interval;
        bool even;
        std::uint32_t parts{1U};
        std::uint32_t turn{};
        bool first{};
    };

    Fluid(const simulation_domain& domain, const simulation_resolution& resolution, std::vector<Level> levels, scheduling::Transients drafts)
        : domain_{domain}, resolution_{resolution}, levels_{std::move(levels)}, drafts_{std::move(drafts)} {}

    auto cells() const -> MTLSize { return levels_.front().cells; }

    auto spacing() const -> std::array<float, 3>;

    auto sealed() const -> bool;
    auto lines() const -> std::vector<Line>;
    auto direct(bool fenced) const -> bool;
    auto transformed(const Level& finest) const -> std::vector<scheduling::Pass>;
    auto furnished(Fresh& fresh, const Scene& scene) const -> State;
    auto enclosed(Step& step, const Scene& scene, State state) const -> std::expected<State, scheduling::Failure>;
    auto lowered(const Scene& scene, Field_moment moment) const -> std::expected<Lowered, scheduling::Failure>;
    auto stated(const Lowered& lowered, Span span, float rebased = 0.0F, std::uint32_t part = 0U) const -> simulation_fluid_step;
    auto divided(const Scene& scene, const Lowered& lowered, const Drafts& drafts, const State& from, const State& into, Span span) const -> std::vector<scheduling::Step>;
    auto traced(const Lowered& lowered, const State& state, Span span) const -> std::vector<scheduling::Pass>;
    auto measured(const Lowered& lowered, const State& state, Span span) const -> scheduling::Pass;

    simulation_domain domain_;
    simulation_resolution resolution_;
    std::vector<Level> levels_;
    scheduling::Transients drafts_;
};

}

struct simulation_fluid {
    graphics::simulation::Handle<graphics::simulation::Fluid> held;
};

#pragma clang assume_nonnull end
