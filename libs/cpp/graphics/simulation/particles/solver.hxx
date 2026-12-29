#pragma once

#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <vector>

#include "forces.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/fields/lowering.h"
#include "graphics/shading/fields/pictures.h"
#include "graphics/simulation/fields.hxx"
#include "solver.h"

#pragma clang assume_nonnull begin

namespace graphics::simulation {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr std::array particle_fields{field_type{.name = "simulation_particle_reading", .size = sizeof(simulation_particle_reading)}};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto row_of(Rows& rows, field_graph graph, const field_node& entry, std::size_t bytes, scheduling::Control_name control, std::size_t index, std::uint32_t shape = 0U)
    -> std::expected<std::size_t, scheduling_refusal>;

auto pictures(const simulation_particle_step& step) -> std::expected<std::vector<field_picture_slot>, scheduling_refusal>;

auto force_layout(const field_node& force) -> Held_lists::Layout;

auto source_layout(const field_node& source) -> Held_lists::Layout;

}

#pragma clang assume_nonnull end
