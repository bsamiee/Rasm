#include "aurora.h"

#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <numbers>
#include <ranges>
#include <utility>
#include <vector>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/paths.h"
#include "graphics/shading/primitives.h"

namespace graphics::effects {

namespace {

using scheduling::as_role;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::within;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto unbounded = std::numeric_limits<double>::max();
constexpr auto heights_table = plane(scheduling_format_rgba32_float, 64U, 256U);
constexpr packed_float3 green_light{.x = 5.66e-2F, .y = 2.559e-1F, .z = -3.23e-2F};
constexpr packed_float3 red_light{.x = 3.679e-1F, .y = -3.08e-2F, .z = -3.6e-3F};
constexpr packed_float3 nitrogen_light{.x = 3.449e-1F, .y = -6.66e-2F, .z = 4.105e-1F};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto drawing_of(const effect_aurora& aurora) -> effect_aurora_drawing {
    const auto& axis = aurora.axis;
    const auto& curtains = aurora.curtains;
    const auto tinted = [&](const packed_float3& light, const packed_float3& tint) {
        return shading_air_emitted({.x = light.x * tint.x * aurora.exposure, .y = light.y * tint.y * aurora.exposure, .z = light.z * tint.z * aurora.exposure});
    };
    const auto phase = [&](float life) { return life > 0.0F ? static_cast<float>(aurora.seconds / double{life}) : 0.0F; };
    return {
        .view = aurora.view,
        .curtains = curtains,
        .light = {tinted(green_light, aurora.green), tinted(red_light, aurora.red), tinted(nitrogen_light, aurora.nitrogen)},
        .area = aurora.area,
        .phases = {.x = phase(curtains.folds.life), .y = phase(curtains.curls.life), .z = static_cast<float>(-aurora.seconds * double{curtains.ray_speed} / double{curtains.ray_length})},
        .lean = axis.y > 0.0F ? packed_float2{axis.x / axis.y, axis.z / axis.y} : packed_float2{},
        .radius = aurora.radius,
        .samples = aurora.samples,
        .seed = aurora.seed,
        .source = aurora.source,
        .destination = aurora.destination
    };
}

auto curtains_of(const effect_aurora& aurora, const effect_aurora_drawing& drawing) -> Record {
    const auto waypoints = scheduling::listed(aurora.way, aurora.way_count) | std::views::transform([&](field_waypoint place) {
        place.position.y = 0.0F;
        place.facing = {.x = 0.0F, .y = 1.0F, .z = 0.0F};
        place.width = place.width > 0.0F ? place.width : 0.5F * aurora.curtains.thickness;
        return place;
    }) | std::ranges::to<std::vector>();
    const auto count = static_cast<std::uint32_t>(waypoints.size());
    std::vector<std::byte> tree(field_tree_size(waypoints.data(), count));
    field_tree_write(waypoints.data(), count, std::numbers::pi_v<float>, static_cast<field_tree*>(__builtin_assume_aligned(tree.data(), alignof(field_tree))));
    return Record{drawing, tree};
}

// --- [REFUSALS]

auto drawable(const effect_aurora& aurora, bool painted) -> std::expected<void, scheduling_refusal> {
    const auto& axis = aurora.axis;
    const auto& curtains = aurora.curtains;
    const auto length = std::hypot(axis.x, axis.y, axis.z);
    return within("way_count", static_cast<double>(scheduling::listed(aurora.way, aurora.way_count).size()), painted ? 0.0 : 2.0, static_cast<double>(field_tree_leaf_limit) / 2.0)
        .and_then([&] { return within("curtains.thickness", double{curtains.thickness}, 1.0, 1.0e+6); })
        .and_then([&] { return within("curtains.count", curtains.count, 1.0, effect_aurora_curtain_limit); })
        .and_then([&] { return within("curtains.spacing", double{curtains.spacing}, 0.0, unbounded); })
        .and_then([&] { return within("curtains.fast.flux", double{curtains.fast.flux}, 0.0, unbounded); })
        .and_then([&] { return within("curtains.fast.energy", double{curtains.fast.energy}, 0.099, 100.0); })
        .and_then([&] { return within("curtains.slow.flux", double{curtains.slow.flux}, 0.0, unbounded); })
        .and_then([&] { return within("curtains.slow.energy", double{curtains.slow.energy}, 0.099, 100.0); })
        .and_then([&] { return within("curtains.folds.length", double{curtains.folds.length}, 1.0, unbounded); })
        .and_then([&] { return within("curtains.curls.length", double{curtains.curls.length}, 1.0, unbounded); })
        .and_then([&] { return within("curtains.ray_length", double{curtains.ray_length}, 1.0, unbounded); })
        .and_then([&] { return within("axis.y", length > 0.0F ? double{axis.y / length} : 1.0, 0.05, 1.0 + 1.0e-6); })
        .and_then([&] { return within("radius", double{aurora.radius}, 1.0e+5, 1.0e+9); })
        .and_then([&] { return within("exposure", double{aurora.exposure}, 0.0, unbounded); })
        .and_then([&] { return within("samples", aurora.samples, 8.0, effect_aurora_sample_limit); })
        .and_then([&] { return within("resolution", aurora.resolution, 256.0, 8192.0); });
}

// --- [PASSES]

auto planned(const effect_aurora& aurora, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    Plan plan{request, effect_aurora_role_picture};
    return drawable(aurora, plan.holds(effect_aurora_role_current)).transform([&] {
        const auto drawing = drawing_of(aurora);
        const auto picture = [&](scheduling_format format) { return plane(format, request.width, request.height); };
        const auto painted = [&](effect_aurora_role role) { return plan.supplied(role, plane(scheduling_format_any, 0U, 0U)); };
        const auto output = [&](effect_aurora_role role, scheduling_format format) { return plan.wants(role) ? as_role(role, picture(format)) : scheduling_resource{}; };
        const auto footprint = plan.run({.function = "effect_aurora_footprint", .weight = 8.0F},
            as_role(effect_aurora_role_footprint, plane(scheduling_format_rgba16_float, aurora.resolution, aurora.resolution)),
            {.resources = {painted(effect_aurora_role_current), painted(effect_aurora_role_energy)}, .records = {curtains_of(aurora, drawing)}});
        const auto heights = plan.prepared(effect_aurora_role_heights, heights_table, [](Plan& made) static {
            return made.run({.function = "effect_aurora_heights", .weight = 64.0F}, as_role(effect_aurora_role_heights, heights_table));
        });
        plan.output({.function = "effect_aurora", .weight = static_cast<float>(aurora.samples)},
            std::array{output(effect_aurora_role_picture, scheduling_format_any), output(effect_aurora_role_light, scheduling_format_rgba16_float)},
            {.resources = {footprint, heights, plan.supplied(effect_aurora_role_depth, picture(scheduling_format_any)), plan.supplied(effect_aurora_role_scene, picture(scheduling_format_any))},
                .records = {Record{drawing}}});
        return std::move(plan);
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto effect_aurora_plan(const effect_aurora* aurora, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::effects::planned(*aurora, *request); }, storage, size, refusal);
}
