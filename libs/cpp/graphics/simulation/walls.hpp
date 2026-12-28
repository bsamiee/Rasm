#pragma once

#include <array>
#include <cstddef>
#include <cstdint>
#include <vector>

#include "domain.h"
#include "followed_rows.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"

#pragma clang assume_nonnull begin

namespace graphics::simulation {

// --- [TYPES] ---------------------------------------------------------------------------

struct Body_cells {
    simulation_domain domain{};
    std::array<std::uint32_t, 3> cells{};
    Field_moment moment{};
    Rows bodies{};
};

struct Walls {
    scheduling::Resource faces;
    scheduling::Resource moving{};
    scheduling::Resource skins{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto stand(scheduling::Plan& plan, const Body_cells& standing, const Bound_pictures& pictures, const Walls& walls) -> void;

auto faces_plan(const Body_cells* standing, const scheduling_request* request, void* _Nullable storage, std::size_t size, scheduling_refusal* _Nullable refusal) noexcept -> std::size_t;

}

#pragma clang assume_nonnull end
