#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "flow.h"
#include "matter.h"
#include "recording.h"
#ifdef __METAL_VERSION__
#include "combustion.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/simulation/domain.h"
#include "graphics/simulation/fields.h"
#endif
#ifdef __OBJC__
#include <Metal/Metal.h>
#include <objc/objc.h>
#include <simd/packed.h>

#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "graphics/scheduling/errors.hxx"
#include "graphics/simulation/domain.hxx"
#include "graphics/simulation/fields.hxx"
#include "graphics/simulation/world.hxx"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

#ifndef __METAL_VERSION__
extern "C" {
#endif

typedef struct simulation_balance {
    uint32_t swelled MEANING("Sum over the open cells of a sealed box of the share each grows by, in whole numbers, so any order of adding gives the same")[2];
    uint32_t cells MEANING("Open cells counted");
    uint32_t reserved;
} simulation_balance;

typedef struct simulation_fluid_feed {
    simulation_fluid_source source;
    float active MEANING("Seconds of the step in which the source gives");
    uint32_t slot MEANING("Place among the parts of the pass, counted from 1. 0 for a source that states no total");
} simulation_fluid_feed;

typedef struct simulation_fluid_part {
    uint32_t within MEANING("Sum over the open cells of the share of each that lies in a shape, in whole numbers, so any order of adding gives the same")[2];
} simulation_fluid_part;

typedef struct simulation_fluid_frame {
    simulation_domain domain;
    simulation_fluid_numbers numbers;
    simulation_air air;
    simulation_air_column outside;
    float time MEANING("Time fields are read at");
    float interval;
    float rebased MEANING("Kelvin the stored heat gains, where the air changed since the step before of the same frame");
    uint32_t sources MEANING("Sources bound beside the record");
    uint32_t even MEANING("1 where pressure moves hot and cold matter alike, as the transform solves it. The weight that lifts and sinks stays true");
    uint32_t sealed MEANING("1 where no side of the box lets matter out");
    uint32_t parts MEANING("Parts the step carries matter in, so none crosses more than one of its cells at once");
    uint32_t part MEANING("Part this pass carries, counted from 0");
    uint32_t turn MEANING("Number of the step, which spreads what half floats round off evenly in time");
    packed_float2 elapsed MEANING("Seconds since each parcel history began again, at the end of this step");
    effect_steam vapor;
    simulation_mixture mixture;
    float sleep;
} simulation_fluid_frame;

static_assert(sizeof(simulation_fluid_feed) == 180U && sizeof(simulation_fluid_part) == 8U && sizeof(simulation_balance) == 16U && alignof(simulation_balance) == 4U);
static_assert(sizeof(simulation_fluid_frame) == 828U && alignof(simulation_fluid_frame) == 4U && __builtin_offsetof(simulation_fluid_frame, time) == 724U);

#ifndef __METAL_VERSION__
}
#endif

#ifdef __METAL_VERSION__

struct Heaviness {
    Grid grid;
    metal::texture3d<float, metal::access::read> loads;
    bool even;

    MEANING("Surplus of the cell and of the same cell at rest, both over the density at ground level") auto surplus(const int3 cell) const -> float2 { return loads.read(uint3(cell)).rb; }

    auto surplus(const int3 cell, const uint axis) const -> float2 {
        const float2 own = surplus(cell);
        return 0.5F * (own + grid.beside(cell, -axis_unit(axis), own, [&](const int3 before) { return surplus(before); }));
    }

    auto yielding(const float2 weight) const -> float { return even ? 1.0F : 1.0F / (1.0F + weight.x); }

    auto lift(const simulation_fluid_parameters fluid, const float2 weight) const -> float3 { return fluid.buoyancy * (weight.x - weight.y) * yielding(weight) * float3(fluid.gravity); }
};

static inline auto gas_of(constant simulation_fluid_frame& step) -> Gas { return {step.air, simulation_fuel_lightness(step.numbers.fuel)}; }

static inline auto resting(constant simulation_fluid_frame& step, const float3 point) -> Matter { return Matter::of(float4(float(half(aloft(step.outside, point).w)), 0.0F, 0.0F, 0.0F)); }

struct Fed {
    simulation_fluid_feed feed;
    float within MEANING("Share of the place that lies in the shape, at least a cell wide");
    float share MEANING("The same at the true size of the shape");
};

struct Moment {
    Flow flow;
    bool even;

    template <typename Texture>
    [[gnu::always_inline]] static auto of(constant simulation_fluid_frame& step, const Texture cells, const metal::texture3d<float> velocity, const metal::texture3d<float> faces) -> Moment {
        return {{grid_over(step.domain, cells), velocity, faces, &step.outside}, step.even != 0U};
    }

    auto heaviness(const metal::texture3d<float, metal::access::read> loads) const -> Heaviness { return {flow.grid, loads, even}; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] static inline auto feed_at(const device uchar* const row, const Grid grid, const float3 point, const Field_site at, const bool followed) -> Fed {
    const float width = grid.narrowest();
    const simulation_fluid_feed stated = row_record<simulation_fluid_feed>(row);
    const simulation_shape box = resolved_shape(with<&simulation_shape::field>(stated.source.shape, 0U), grid);
    const auto given = [&]() __attribute__((always_inline)) {
        const auto [feed, shaped] = followed ? row_followed(row, stated, stated.source.shape, at) : Followed_row<simulation_fluid_feed>{stated, float4(1.0F)};
        const simulation_shape shape = feed.source.shape;
        const simulation_shape held = resolved_shape(shape, grid);
        const float within = occupied(held, point, width, shaped);
        return Fed{feed, within, shape.field == 0U ? within * safe_div(shape_content(shape, grid, 0.0F), shape_content(held, grid, width)) : within};
    };
    return occupied(box, point, width) > 0.0F ? given() : Fed{stated, 0.0F, 0.0F};
}

static inline auto numbers_at(constant simulation_fluid_frame& step, const device uchar* const rows, const Grid grid, const float3 point, const bool followed) -> simulation_fluid_numbers {
    const simulation_fluid_numbers stated = step.numbers;
    return followed ? row_followed(rows, stated, domain_shape(step.domain), cell_site(grid, point, step.time, step.interval)).record : stated;
}

template <typename State, typename Give>
[[gnu::always_inline]] static inline auto fold_feeds(
    constant simulation_fluid_frame& step, const device uchar* const rows, const Grid grid, const float3 point, const bool followed, const State start, const Give give) -> State {
    const Field_site at = cell_site(grid, point, step.time, step.interval);
    return fold_chain<simulation_most_sources>(next_record(rows), step.sources, start, [&](const device uchar* const row, const State held) __attribute__((always_inline)) {
        const Fed fed = feed_at(row, grid, point, at, followed);
        return fed.within > 0.0F ? give(fed, held) : held;
    });
}

#endif

#ifndef __METAL_VERSION__

namespace graphics::simulation {

auto conditions_of(const simulation_fluid_step& step) noexcept -> simulation_recording;

inline auto pressure_scale(const simulation_recording& record) -> float {
    const auto seconds = static_cast<float>(record.step);
    return seconds > 0.0F ? record.density / seconds : 0.0F;
}

auto column_of(const simulation_fluid_scene& scene, const simulation_domain& domain) -> simulation_air_column;

}

#endif

#ifdef __OBJC__

#pragma clang assume_nonnull begin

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
        std::shared_ptr<const Held_lists> lists;
        std::vector<Drive> drives;
        bool direct{};
        Needs needs{};
    };

    struct State {
        Results made{};
        simulation_fluid_scene scene{};
        std::shared_ptr<const Held_lists> lists{};
        double time{};
        double interval{};
        std::uint32_t steps{1U};

        auto measured(simulation_measure measure) const -> float {
            const auto held = data::outcomes::borrowed(static_cast<const float*>(made.at<id<MTLBuffer>>(simulation_fluid_role_measures).contents), simulation_measure_count);
            return held.empty() ? 0.0F : held[measure];
        }

        auto checked() const -> std::expected<void, scheduling::Failure>;
    };

    Fluid(const simulation_domain& domain, const simulation_resolution& resolution)
        : domain_{domain}, resolution_{resolution}, cells_{resolved(domain, resolution.cell)} {}

    auto domain() const -> const simulation_domain& { return domain_; }

    auto scene(const simulation_fluid_scene& stated, double frame) const -> std::expected<Scene, scheduling::Failure>;
    auto field(const State& state, simulation_quantity quantity, double time) const -> std::expected<field_picture, scheduling::Failure>;
    auto stated(const State& state [[clang::lifetimebound]]) const -> simulation_fluid_step;
    auto played(const scheduling::Queue& queue, const State& before, const State& after, double interval, double share, double rate) const -> std::expected<State, scheduling::Failure>;
    auto motion(const State& state) const -> std::expected<shading_motion_field, scheduling::Failure>;

    auto blank(Step& step, const Scene& scene) const -> std::expected<State, scheduling::Failure>;
    auto stepped(Step& step, const Scene& scene, const State& before) const -> std::expected<State, scheduling::Failure>;

private:
    auto stated(const simulation_fluid_scene& scene [[clang::lifetimebound]], double time, double interval) const -> simulation_fluid_step;
    auto divided(const Scene& scene, const State& before, const Moment& moment) const -> simulation_fluid_step;
    static auto solved(Step& step, const Scene& scene, const State& before, const simulation_fluid_step& frame) -> std::expected<State, scheduling::Failure>;

    simulation_domain domain_;
    simulation_resolution resolution_;
    std::array<std::uint32_t, 3> cells_;
};

}

struct simulation_fluid {
    graphics::simulation::Handle<graphics::simulation::Fluid> held;
};

#pragma clang assume_nonnull end

#endif
