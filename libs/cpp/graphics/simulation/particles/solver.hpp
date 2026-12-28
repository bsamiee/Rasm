#pragma once

#include <algorithm>
#include <array>
#include <concepts>
#include <cstddef>
#include <exception>
#include <expected>
#include <functional>
#include <ranges>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "forces.h"
#include "graphics/scheduling/outcome.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/fields/lowering.h"
#include "graphics/shading/fields/pictures.h"
#include "graphics/simulation/followed_rows.hpp"
#include "solver.h"

#pragma clang assume_nonnull begin

namespace graphics::simulation {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr std::array particle_fields{field_type{
    .name = "simulation_particle_reading",
    .size = sizeof(simulation_particle_reading),
    .derived = 0U,
    .members = nullptr,
    .member_count = 0U,
    .constant = nullptr,
    .moving = nullptr,
    .reach = nullptr,
    .made = nullptr
}};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto row_of(Rows& rows, const field_graph& graph, const field_node& entry, std::size_t bytes, const char* control, std::size_t index) -> std::expected<std::size_t, scheduling_refusal>;

auto handles_of(scheduling::Plan& plan, const Rows& rows, std::size_t role) -> std::vector<scheduling::Handle>;

auto slots_of(const Rows& rows) -> std::vector<field_picture_slot>;

auto pictures(const simulation_particle_step& step) -> std::expected<std::vector<field_picture_slot>, scheduling_refusal>;

template <std::invocable Read>
auto named(Read read, field_picture_slot* _Nullable slots, std::size_t count) noexcept -> std::size_t {
    try {
        const auto found = std::invoke(read).value_or(std::vector<field_picture_slot>{});
        std::ranges::copy(found | std::views::take(static_cast<std::ptrdiff_t>(count)), data::outcomes::borrowed(slots, count).begin());
        return found.size();
    } catch (const std::exception&) {
        return 0U;
    }
}

auto force_bytes(const field_node& force) -> std::size_t;

auto source_bytes(const field_node& source) -> std::size_t;

}

#pragma clang assume_nonnull end
