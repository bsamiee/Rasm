#include "walls.hpp"

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <utility>

#include "domain.h"
#include "followed_rows.h"
#include "followed_rows.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"

namespace graphics::simulation {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto stand(scheduling::Plan& plan, const Body_cells& standing, const Bound_pictures& pictures, const Walls& walls) -> void {
    const auto& [domain, cells, moment, bodies] = standing;
    const simulation_standing record{.domain = domain, .bodies = bodies.count, .time = static_cast<float>(moment.time), .interval = static_cast<float>(moment.interval)};
    auto rows = bodies.bytes;
    rows.resize(std::max(rows.size(), sizeof(simulation_row)));
    plan.update({.function = "simulation_walls", .grid = {cells[0], cells[1], cells[2]}, .cut = scheduling_axis_flags_all, .weight = static_cast<float>(std::max(bodies.count, 1U))},
        std::array{walls.faces, walls.moving, walls.skins},
        {.records = {scheduling::Record{record}, scheduling::Record{rows}},
            .constants = {scheduling::constant(simulation_constant_followed, bodies.follows ? 1U : 0U)},
            .handles = pictures.handles(bodies, 1U)},
        scheduling_access_written);
}

auto faces_plan(const Body_cells* standing, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    constexpr auto most_pictures = 63U;
    const auto planned = [&] {
        auto pictures = pictures_in(standing->bodies);
        return scheduling::within("follows.fields", pictures.size(), 0U, most_pictures).transform([&] {
            const auto& [across, up, deep] = standing->cells;
            scheduling::Plan plan{*request, 0U};
            const Bound_pictures bound{plan, 1U, std::move(pictures)};
            stand(plan, *standing, bound, {.faces = plan.result(0U, {.kind = scheduling_resource_kind_volume, .format = scheduling_format_rgba16_float, .extent = {across, up, deep}})});
            return plan;
        });
    };
    return scheduling::stated(planned, storage, size, refusal);
}

}
