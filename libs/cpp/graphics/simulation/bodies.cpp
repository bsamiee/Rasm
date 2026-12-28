#include "bodies.hxx"

#include <algorithm>
#include <cstddef>
#include <utility>

#include "domain.h"
#include "domain.hxx"
#include "fields.h"
#include "fields.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"

namespace graphics::simulation {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto stand(scheduling::Plan& plan, const Body_cells& standing, const Bound_pictures& pictures, const Walls& walls) -> void {
    const auto& [domain, cells, moment, bodies] = standing;
    const simulation_standing record{.domain = domain, .bodies = bodies.count, .time = static_cast<float>(moment.time), .interval = static_cast<float>(moment.interval)};
    auto rows = bodies.bytes;
    rows.resize(std::max(rows.size(), sizeof(simulation_row)));
    run(plan,
        "simulation_walls",
        cells,
        {walls.faces, walls.moving, walls.skins},
        {.records = {scheduling::Record{record}, scheduling::Record{rows}},
            .constants = {scheduling::constant(simulation_constant_followed, bodies.follows ? 1U : 0U)},
            .handles = pictures.handles(bodies, 1U)},
        std::max(bodies.count, 1U));
}

extern "C" auto faces_plan(const Body_cells* standing, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    const bool movement = (request->wanted & 2U) != 0U;
    const auto first = movement ? 2U : 1U;
    const auto most_pictures = 64U - first;
    const auto planned = [&] {
        auto pictures = pictures_in(standing->bodies);
        return scheduling::every(scheduling::within("bodies", standing->bodies.count, 0U, +simulation_most_bodies), scheduling::within("follows.fields", pictures.size(), 0U, most_pictures))
            .transform([&] {
                scheduling::Plan plan{*request, 0U};
                const Bound_pictures bound{plan, first, std::move(pictures)};
                const auto faces = grid_of(scheduling_format_rgba16_float, standing->cells);
                stand(plan, *standing, bound, {.faces = plan.result(0U, faces), .moving = movement ? plan.result(1U, faces) : scheduling::Resource::none});
                return plan;
            });
    };
    return scheduling::stated(planned, storage, size, refusal);
}

}
