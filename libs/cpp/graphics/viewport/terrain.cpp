#include "terrain.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <ranges>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "graphics/imaging/analysis/pyramids.h"
#include "graphics/imaging/analysis/pyramids.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/camera.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/vectors.h"
#include "plans.h"
#include "view.h"
#include "visibility.h"

namespace graphics::viewport {

namespace {

using data::outcomes::borrowed;
using scheduling::as_role;
using scheduling::every;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto accepted(const viewport_terrain_view& view) -> std::expected<void, scheduling_refusal> {
    return every(within("columns", view.columns, 1.0, grid_longest_side),
        within("rows", view.rows, 1.0, grid_longest_side),
        within("exposure.suns", view.exposure.suns, 0.0, view.suns != nullptr ? double{viewport_exposure_most_total} : 0.0),
        within("exposure.rays", view.exposure.rays, 0.0, viewport_exposure_most_total));
}

auto overhead(const viewport_plane& plane) -> shading_camera_view {
    const auto& [origin, across, up] = plane;
    const auto normal = simd_cross(simd_float3{across.x, across.y, across.z}, simd_float3{up.x, up.y, up.z});
    return {
        .camera =
            {.view_to_world = {.rows = {{across.x, across.y, across.z, 0}, {up.x, up.y, up.z, 0}, {normal.x, normal.y, normal.z, 0}, {origin.x, origin.y, origin.z, 1}}},
                .lens = {.kind = shading_camera_projection_orthographic, .width = 1, .height = 1, .center = {}, .size = {1, 1}, .factor = 0, .sweep = 0, .panini = {}, .distortion = {}}},
        .depth = {.scale = 1, .offset = 0, .empty = 0, .reciprocal = 0},
        .jitter = {}
    };
}

auto ceilings_over(Plan& plan, const viewport_terrain_view& view, const scheduling_resource& stored) -> Resource {
    auto peaks = plane(scheduling_format_r32_float, view.columns, view.rows);
    const auto highest = [&](Plan& made) { return made.run({.function = "viewport_terrain_ceiling"}, peaks, {.resources = {made.required(viewport_terrain_role_heights, stored)}}); };
    auto levels = peaks;
    levels.levels = static_cast<std::uint32_t>(std::bit_width(std::max(view.columns, view.rows)));
    return plan.prepared(viewport_terrain_role_ceilings, levels, [=](Plan& made) {
        const auto target = made.result(viewport_terrain_role_ceilings, levels);
        const auto each_level = std::views::indices(levels.levels)
                                | std::views::transform([target](std::uint32_t level) { return imaging::Pyramid_level{.halvings = level, .target = target, .mip = level}; })
                                | std::ranges::to<std::vector>();
        imaging::fill_levels(made, highest(made), peaks, each_level, {.reduction = pyramid_reduction_greatest});
        return target;
    });
}

auto planned(const viewport_terrain_view& view, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return accepted(view).transform([&] {
        Plan plan{request, viewport_terrain_role_positions};
        const auto stored = plane(scheduling_format_any, view.columns, view.rows);
        const auto heights = plan.required(viewport_terrain_role_heights, stored);
        const auto ceilings = ceilings_over(plan, view, stored);
        const Record ground{view.terrain};

        // --- [SURFACES]

        const std::array written{
            as_role(viewport_terrain_role_positions, plan.picture(scheduling_format_rgba32_float)),
            as_role(viewport_terrain_role_normals, plan.picture(scheduling_format_rgba16_float)),
            plan.wants(viewport_terrain_role_identities) ? as_role(viewport_terrain_role_identities, plan.picture(scheduling_format_rg32_uint)) : scheduling_resource{}
        };
        const auto surface = view.mapped != 0U
                                 ? plan.run({.function = "viewport_terrain_mapped"}, written, {.resources = {heights}, .records = {ground}})
                                 : plan.run({.function = "viewport_terrain_drawn", .weight = static_cast<float>(view.terrain.steps)}, written, {.resources = {heights, ceilings}, .records = {ground}});

        // --- [EXPOSURE]

        constexpr auto most = std::uint32_t{viewport_exposure_most_rays};
        const bool stands = plan.holds(viewport_terrain_role_positions) && !plan.holds(viewport_terrain_role_normals);
        const auto normals = stands ? Resource::none : surface[1];
        const auto suns = borrowed(view.suns, view.exposure.suns);
        const auto whole = suns.empty() ? view.exposure.rays : view.exposure.suns;
        const auto rounds = std::max((whole + most - 1U) / most, 1U);
        const auto shone = [&](Resource before, std::uint32_t round, const std::array<scheduling_resource, 2>& sums) {
            const auto first = round * most;
            const auto count = std::min(whole - first, most);
            auto pass = view.exposure;
            pass.camera = view.mapped != 0U ? overhead(view.terrain.plane) : pass.camera;
            pass.suns = suns.empty() ? 0U : count;
            pass.rays = count;
            pass.sequence += first;
            return plan.run({.function = "viewport_terrain_exposed", .weight = static_cast<float>(count) * static_cast<float>(view.terrain.steps)},
                sums,
                {.resources = {surface[0], normals, Resource::none, Resource::none, before, heights, ceilings},
                    .records = {Record{pass}, ground, suns.empty() ? Record{viewport_sun{}} : Record{suns.subspan(first, count)}}})[1];
        };
        const auto sum = plan.picture(scheduling_format_rg32_float);
        const auto earlier = std::ranges::fold_left(
            std::views::indices(rounds - 1U), plan.supplied(viewport_terrain_role_before), [&](Resource before, std::uint32_t round) { return shone(before, round, {scheduling_resource{}, sum}); });
        shone(earlier, rounds - 1U, {as_role(viewport_terrain_role_exposure, sum), as_role(viewport_terrain_role_total, sum)});
        return plan;
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto viewport_terrain_plan(const viewport_terrain_view* view, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::viewport::planned(*view, *request); }, storage, size, refusal);
}
