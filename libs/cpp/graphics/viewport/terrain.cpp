#include "terrain.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <ranges>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/parameters/vectors.h"
#include "graphics/imaging/analysis/pyramids.h"
#include "graphics/imaging/analysis/pyramids.hxx"
#include "graphics/imaging/filters/distance_transform.h"
#include "graphics/imaging/filters/distance_transform.hxx"
#include "graphics/scheduling/limits.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/camera.h"
#include "graphics/vector/ribbons.h"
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
using scheduling::within_limits;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto accepted(const viewport_terrain_view& view) -> std::expected<void, scheduling_refusal> {
    return every(within("exposure.suns", view.exposure.suns, 0.0, view.suns != nullptr ? double{viewport_exposure_most_total} : 0.0),
        within("exposure.rays", view.exposure.rays, 0.0, viewport_exposure_most_total),
        within_limits(view, view.terrain, view.columns, view.rows));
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
    const auto peaks = plane(scheduling_format_r32_float, view.columns, view.rows);
    auto levels = peaks;
    levels.levels = static_cast<std::uint32_t>(std::bit_width(std::max(view.columns, view.rows)));
    return plan.prepared(viewport_terrain_role_ceilings, levels, [=](Plan& made) {
        const auto target = made.result(viewport_terrain_role_ceilings, levels);
        const auto each_level = std::views::indices(levels.levels)
                                | std::views::transform([target](std::uint32_t level) { return imaging::Pyramid_level{.halvings = level, .target = target, .mip = level}; })
                                | std::ranges::to<std::vector>();
        const auto highest = made.run({.function = "viewport_terrain_ceiling"}, peaks, {.resources = {made.required(viewport_terrain_role_heights, stored)}});
        imaging::fill_levels(made, highest, peaks, each_level, {.reduction = imaging_pyramid_reduction_greatest});
        return target;
    });
}

auto planned(const viewport_water_lines& water, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return every(within_limits(water), scheduling::sized(request, std::numeric_limits<std::int16_t>::max())).transform([&] {
        Plan plan{request, viewport_water_role_field};
        const auto heights = plan.required(viewport_water_role_heights, plan.picture(scheduling_format_any));
        imaging_distance_transform land = imaging::texels_above(0U, water.shore);
        land.second = land.first;
        land.complement = 1U;
        land.texel_size = water.cell;
        const auto coast = imaging::Nearest_sites::of(plan, land, heights, request.width, request.height);
        const auto distance = coast.field(plan, plan.picture(scheduling_format_rgba32_float));
        plan.output({.function = "viewport_water_lines_numbered"},
            as_role(viewport_water_role_field, plan.picture(scheduling_format_r32_float)),
            {.resources = {distance, heights}, .records = {Record{water}}, .reached = scheduling::everywhere});
        return plan;
    });
}

auto planned(const viewport_hachures& strokes, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto room = std::uint64_t{strokes.steps} + 1U;
    const auto capacity = std::numeric_limits<std::uint32_t>::max() / room;
    return every(within_limits(strokes), within("count", strokes.count, 1.0, static_cast<double>(capacity))).transform([&] {
        Plan plan{request, viewport_hachure_role_paths};
        const auto heights = plan.required(viewport_hachure_role_heights, plan.picture(scheduling_format_any));
        const auto starts = plan.required(viewport_hachure_role_starts, scheduling::buffer(strokes.count * sizeof(viewport_hachure)));
        const std::array written{
            as_role(viewport_hachure_role_paths, scheduling::buffer(strokes.count * sizeof(vector_ribbon_path))),
            as_role(viewport_hachure_role_joints, scheduling::buffer(strokes.count * room * sizeof(vector_joint)))
        };
        plan.output({.function = "viewport_terrain_hachures", .grid = {strokes.count, 1U, 1U}, .weight = static_cast<float>(strokes.steps)},
            written,
            {.resources = {heights, starts}, .records = {Record{strokes}}, .reached = scheduling::everywhere});
        return plan;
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
        const bool mapped = view.mapped != 0U;
        const auto surface = plan.run({.function = "viewport_terrain_drawn", .weight = mapped ? 1.0F : static_cast<float>(view.terrain.steps)},
            written,
            {.resources = {heights, mapped ? Resource::none : ceilings}, .records = {ground}});

        // --- [EXPOSURE]

        constexpr auto most = std::uint32_t{viewport_exposure_most_rays};
        const bool stands = plan.holds(viewport_terrain_role_positions) && !plan.holds(viewport_terrain_role_normals);
        const auto normals = stands ? Resource::none : surface[1];
        const auto suns = borrowed(view.suns, view.exposure.suns);
        const auto whole = suns.empty() ? view.exposure.rays : view.exposure.suns;
        const auto rounds = std::max((whole + most - 1U) / most, 1U);
        const auto camera = mapped ? overhead(view.terrain.plane) : view.exposure.camera;
        const auto shone = [&](Resource before, std::uint32_t round, const std::array<scheduling_resource, 2>& sums) {
            const auto first = round * most;
            const auto count = std::min(whole - first, most);
            auto pass = view.exposure;
            pass.camera = camera;
            pass.suns = suns.empty() ? 0U : count;
            pass.rays = count;
            pass.sequence += first;
            return plan.run({.function = "viewport_terrain_exposed", .weight = static_cast<float>(count) * static_cast<float>(view.terrain.steps)},
                sums,
                {.resources = {surface[0], normals, Resource::none, Resource::none, before, heights, ceilings},
                    .records = {Record{pass}, ground, scheduling::listed(suns | std::views::drop(first) | std::views::take(count), viewport_sun{})}})[1];
        };
        const auto sum = plan.picture(scheduling_format_rg32_float);
        const auto earlier = std::ranges::fold_left(
            std::views::indices(rounds - 1U), plan.supplied(viewport_terrain_role_before), [&](Resource before, std::uint32_t round) { return shone(before, round, {scheduling_resource{}, sum}); });
        plan.deliver(viewport_terrain_role_total, shone(earlier, rounds - 1U, {as_role(viewport_terrain_role_exposure, sum), sum}));
        return plan;
    });
}

}

extern "C" auto viewport_water_lines_plan(const viewport_water_lines* water, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*water, *request); }, storage, size, refusal);
}

extern "C" auto viewport_hachures_plan(const viewport_hachures* strokes, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*strokes, *request); }, storage, size, refusal);
}

extern "C" auto viewport_terrain_plan(const viewport_terrain_view* view, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*view, *request); }, storage, size, refusal);
}

}
