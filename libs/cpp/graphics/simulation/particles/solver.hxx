#pragma once

#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <vector>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/fields/lowering.h"
#include "graphics/shading/fields/pictures.h"
#include "graphics/simulation/fields.hxx"

#include "forces.h"
#include "solver.h"
#include "sources.h"

#pragma clang assume_nonnull begin

namespace graphics::simulation {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr std::array particle_fields{field_type{.name = "simulation_particle_reading", .size = sizeof(simulation_particle_reading)}};

#define FORCE_BYTES(name) sizeof(simulation_particle_##name),
inline constexpr std::array force_sizes{0UZ, SIMULATION_PARTICLE_FORCES(FORCE_BYTES)};
#undef FORCE_BYTES

#define SOURCE_BYTES(name) sizeof(simulation_particle_##name##_source),
inline constexpr std::array source_sizes{0UZ, SIMULATION_PARTICLE_SOURCES(SOURCE_BYTES)};
#undef SOURCE_BYTES

// --- [OPERATIONS] ----------------------------------------------------------------------

auto row_of(Rows& rows, field_graph graph, const field_node& entry, std::size_t bytes, scheduling::Control_name control, std::size_t index, std::uint32_t shape = 0U)
    -> std::expected<std::size_t, scheduling_refusal>;

auto pictures(const simulation_particle_step& step) -> std::expected<std::vector<field_picture_slot>, scheduling_refusal>;


}

#pragma clang assume_nonnull end
