#pragma once

#include <array>
#include <cstddef>
#include <expected>
#include <ranges>
#include <vector>

#include "graphics/scheduling/plan.h"
#include "graphics/shading/fields/pictures.h"
#include "graphics/simulation/domain.h"
#include "graphics/simulation/domain.hxx"

#include "flow.h"
#include "recording.h"

#ifdef __OBJC__
#include <cstdint>
#include <memory>

#import <Metal/Metal.h>

#include "data/outcomes/borrowed.hxx"
#include "data/parameters/vectors.h"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/queue.hxx"
#include "graphics/shading/motion.h"
#include "graphics/simulation/fields.hxx"
#include "graphics/simulation/world.hxx"
#endif

namespace graphics::simulation {

// --- [TYPES] ---------------------------------------------------------------------------

struct Fluid_layer {
    simulation_fluid_role role{};
    std::array<const char*, 4> names{};
    scheduling_format format{scheduling_format_rgba16_float};
    bool refined{};
    bool vector{};

    auto scalars(std::size_t channels) const { return std::views::iota(vector ? 3UZ : 0UZ, channels); }
};

struct Fluid_inputs {
    simulation_recording record;
    std::vector<field_picture_slot> pictures;
};

#ifdef __OBJC__

#pragma clang assume_nonnull begin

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
        std::vector<Drive> drives{};
        bool direct{};
        Needs needs{};
    };

    struct State {
        Results made{};
        simulation_recording record{};

        auto measured(simulation_measure measure) const -> float {
            const auto held = data::outcomes::borrowed(static_cast<const float*>(made.at<id<MTLBuffer>>(simulation_fluid_role_measures).contents), simulation_measure_count);
            return held.empty() ? 0.0F : held[measure];
        }

        auto checked() const -> std::expected<void, scheduling::Failure>;
    };

    Fluid(const simulation_domain& domain, const simulation_resolution& resolution)
        : domain_{domain}, resolution_{resolution}, cells_{resolved(domain, resolution.cell)} {}

    auto domain() const -> const simulation_domain& { return domain_; }

    auto scene(const simulation_fluid_scene& given, double frame) const -> std::expected<Scene, scheduling::Failure>;
    auto field(const State& state, simulation_quantity quantity, double time) const -> std::expected<field_picture, scheduling::Failure>;
    auto played(const scheduling::Queue& queue, const State& before, const State& after, double interval, double share, double rate) const -> std::expected<State, scheduling::Failure>;
    auto motion(const State& state) const -> std::expected<shading_motion_field, scheduling::Failure>;

    auto blank(Step& step, const Scene& scene) const -> std::expected<State, scheduling::Failure>;
    auto stepped(Step& step, const Scene& scene, const State& before) const -> std::expected<State, scheduling::Failure>;

private:
    auto stated(const simulation_fluid_scene& scene [[clang::lifetimebound]], double time, double interval) const -> simulation_fluid_step;
    auto divided(const Scene& scene, const State& before, const Moment& moment) const -> simulation_fluid_step;
    static auto solved(Step& step, const State& before, const simulation_fluid_step& frame) -> std::expected<State, scheduling::Failure>;

    simulation_domain domain_;
    simulation_resolution resolution_;
    std::array<std::uint32_t, 3> cells_;
};

#pragma clang assume_nonnull end

#endif

}

#ifdef __OBJC__
extern "C" struct simulation_fluid {
    graphics::simulation::Handle<graphics::simulation::Fluid> held;
};
#endif

namespace graphics::simulation {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr std::array<Fluid_layer, simulation_fluid_role_measures> fluid_layers{
    Fluid_layer{.role = simulation_fluid_role_velocity, .names = {"face_velocity", "velocity_weight"}, .vector = true},
    Fluid_layer{.role = simulation_fluid_role_pressure, .names = {"pressure"}, .format = scheduling_format_r32_float},
    Fluid_layer{.role = simulation_fluid_role_matter, .names = {"temperature", "fuel", "density", "products"}, .refined = true},
    Fluid_layer{.role = simulation_fluid_role_air, .names = {"reference_temperature"}, .format = scheduling_format_r32_float},
    Fluid_layer{.role = simulation_fluid_role_color, .names = {"color", "color_weight"}, .refined = true, .vector = true},
    Fluid_layer{.role = simulation_fluid_role_age, .names = {"age", "age_weight"}, .format = scheduling_format_rg16_float, .refined = true},
    Fluid_layer{.role = simulation_fluid_role_faces, .names = {"open_faces", "openness"}, .vector = true},
    Fluid_layer{.role = simulation_fluid_role_walls, .names = {"wall_velocity", "resistance"}, .vector = true},
    Fluid_layer{.role = simulation_fluid_role_burning, .names = {"expansion", "burning"}, .format = scheduling_format_rg16_float, .refined = true},
    Fluid_layer{.role = simulation_fluid_role_motion, .names = {"velocity", "divergence"}, .vector = true},
    Fluid_layer{.role = simulation_fluid_role_picture, .names = {"motion_x", "motion_y"}, .format = scheduling_format_rg16_float},
    Fluid_layer{.role = simulation_fluid_role_vorticity, .names = {"vorticity", "spin"}, .vector = true},
    Fluid_layer{.role = simulation_fluid_role_origin, .names = {"origin", "origin_weight"}, .refined = true, .vector = true},
    Fluid_layer{.role = simulation_fluid_role_alternate, .names = {"alternate", "alternate_weight"}, .refined = true, .vector = true},
    Fluid_layer{.role = simulation_fluid_role_mixture, .names = {"mixture", "skin"}, .format = scheduling_format_rg32_float, .refined = true}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto column_of(const simulation_fluid_scene& scene, const simulation_domain& domain) -> simulation_air_column;
auto inputs_of(const simulation_fluid_step& step) -> std::expected<Fluid_inputs, scheduling_refusal>;
auto quantity_of(const simulation_recording& record, simulation_quantity quantity) noexcept -> Quantity;

inline auto pressure_scale(const simulation_recording& record) -> float {
    const auto seconds = static_cast<float>(record.step);
    return seconds > 0.0F ? record.density / seconds : 0.0F;
}

}
