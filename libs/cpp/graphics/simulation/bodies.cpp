#include "bodies.hxx"

#include <algorithm>
#include <cstddef>
#include <limits>
#include <utility>

#include "graphics/scheduling/limits.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"

#include "domain.h"
#include "domain.hxx"
#include "fields.hxx"
#include "grids.h"

namespace graphics::simulation {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto stand(scheduling::Plan& plan, const Body_cells& standing, const Bound_pictures& pictures, const Walls& walls) -> void {
    const auto& [domain, cells, moment, bodies] = standing;
    const simulation_standing record{.domain = domain, .bodies = bodies.count, .time = static_cast<float>(moment.time), .interval = static_cast<float>(moment.interval)};
    run(plan, "simulation_walls", cells, {walls.faces, walls.moving, walls.skins}, pictures.reads({}, record, bodies), std::max(bodies.count, 1U));
}

extern "C" auto faces_plan(const Body_cells* standing, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    const bool movement = scheduling::includes(request->wanted, 1U);
    const auto first = movement ? 2U : 1U;
    const auto most_pictures = std::numeric_limits<decltype(request->wanted)>::digits - first;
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
