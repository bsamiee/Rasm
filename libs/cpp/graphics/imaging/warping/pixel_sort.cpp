#include "pixel_sort.h"

#include <cmath>
#include <cstddef>
#include <expected>
#include <limits>

#include "graphics/imaging/analysis/sorting.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/motion.h"
#include "graphics/shading/textures.h"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Reads;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto planned(const Spans_parameters& spans, const motion_field* motion, const metal_varying_parameters* share, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    constexpr auto widest = double{std::numeric_limits<float>::max()};
    return within("spans.angle", spans.angle, -widest, widest).transform([&] {
        Plan plan{request, imaging_sort_role_picture};
        const auto any = plane(scheduling_format_any, request.width, request.height);
        const auto scene = plan.supplied(imaging_sort_role_scene, any);
        const auto mask = plan.supplied(imaging_sort_role_mask, any);
        const auto way = as_role(imaging_sort_role_moves, plane(scheduling_format_rgba32_float, request.width, request.height));
        const auto along_lines = [&] {
            const auto upright = std::abs(std::sin(spans.angle)) > std::abs(std::cos(spans.angle));
            const auto table = upright ? plane(scheduling_format_rgba32_float, request.height, request.width) : plane(scheduling_format_rgba32_float, request.width, request.height);
            const auto keys = plan.run({.function = "imaging_sort_keys"}, as_role(imaging_sort_role_keys, table), {.resources = {scene, mask}, .records = {Record{spans}}});
            const auto lines = sorted_rows(plan, keys, keys, {.channel = 0}, table);
            return plan.run({.function = "imaging_sort_moves"}, way, {.resources = {lines}, .records = {Record{spans}}});
        };
        const auto along_motion = [&] {
            const auto field = plan.supplied(imaging_sort_role_motion, any);
            return plan.run({.function = "imaging_sort_walk", .weight = static_cast<float>(sort_walk_taps)}, way, {.resources = {scene, mask, field}, .records = {Record{spans}, Record{*motion}}});
        };
        const auto moves = motion != nullptr ? along_motion() : along_lines();
        const auto shares = share != nullptr ? plan.supplied(imaging_sort_role_share, any) : Resource::none;
        const metal_varying_parameters gone{.coverage = {}, .value = share != nullptr ? share->value : 1.0F, .least = share != nullptr ? share->least : 1.0F};
        Reads carried{.resources = {scene, moves}, .records = {Record{gone}}};
        carried.handles.resize(shares == Resource::none ? 0U : 1U, {.record = 0U, .offset = offsetof(metal_varying_parameters, coverage), .texture = shares});
        plan.run({.function = "imaging_sorted"}, as_role(imaging_sort_role_picture, any), carried);
        return plan;
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_sort_plan(const Spans_parameters* spans,
    const motion_field* motion,
    const metal_varying_parameters* share,
    const scheduling_request* request,
    void* storage,
    std::size_t size,
    scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*spans, motion, share, *request); }, storage, size, refusal);
}
