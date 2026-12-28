#include "aurora.h"

#include <algorithm>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <numbers>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/paths.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"

namespace graphics::effects {

namespace {

using scheduling::as_role;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto unbounded = std::numeric_limits<double>::max();
constexpr auto heights_table = plane(scheduling_format_rgba32_float, 64U, 256U);
constexpr packed_float2 rings{.x = 2.0e+3F, .y = 2.8e+6F};
constexpr packed_float3 green_light{.x = 5.66e-5F, .y = 2.559e-4F, .z = -3.23e-5F};
constexpr packed_float3 red_light{.x = 3.679e-4F, .y = -3.08e-5F, .z = -3.6e-6F};
constexpr packed_float3 nitrogen_light{.x = 3.449e-4F, .y = -6.66e-5F, .z = 4.105e-4F};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto way_of(const effect_aurora& aurora) -> std::span<const field_waypoint> { return scheduling::listed(aurora.way, aurora.way_count); }

auto tinted(const effect_aurora& aurora, const packed_float3& light, const packed_float3& tint) -> packed_float4 {
    return shading_air_emitted({.x = light.x * tint.x * aurora.exposure, .y = light.y * tint.y * aurora.exposure, .z = light.z * tint.z * aurora.exposure});
}

auto phase_of(double seconds, float life) -> float { return life > 0.0F ? static_cast<float>(seconds / double{life}) : 0.0F; }

auto rises(const packed_float3& axis) -> bool { return std::hypot(axis.x, axis.y, axis.z) > 0.0F; }

auto drawing_of(const effect_aurora& aurora) -> effect_aurora_drawing {
    const auto& axis = aurora.axis;
    return {
        .view = aurora.view,
        .light = {tinted(aurora, green_light, aurora.green), tinted(aurora, red_light, aurora.red), tinted(aurora, nitrogen_light, aurora.nitrogen)},
        .area = aurora.area,
        .lean = rises(axis) ? packed_float2{.x = axis.x / axis.y, .y = axis.z / axis.y} : packed_float2{},
        .flux = {.x = 1.0e+3F * aurora.flux, .y = 1.0e+3F * aurora.slow_flux},
        .energy = {.x = aurora.energy, .y = aurora.slow_energy},
        .rings = rings,
        .radius = aurora.radius,
        .curtains = aurora.curtains,
        .spacing = aurora.spacing,
        .fold_depth = aurora.fold_depth,
        .fold_length = aurora.fold_length,
        .fold_phase = phase_of(aurora.seconds, aurora.fold_life),
        .curl_depth = aurora.curl_depth,
        .curl_length = aurora.curl_length,
        .curl_phase = phase_of(aurora.seconds, aurora.curl_life),
        .ray_depth = aurora.ray_depth,
        .ray_length = aurora.ray_length,
        .ray_phase = static_cast<float>(-aurora.seconds * double{aurora.ray_speed} / double{aurora.ray_length}),
        .seed = mixed_word(mixed_word(mixed_word(std::bit_cast<std::uint32_t>(aurora.seed.seed)) ^ aurora.seed.draw) ^ aurora.seed.stream),
        .samples = aurora.samples,
        .hung = way_of(aurora).empty() ? 0U : 1U,
        .source = aurora.source,
        .destination = aurora.destination
    };
}

auto curtain_of(const effect_aurora& aurora, const effect_aurora_drawing& drawing) -> Record {
    const auto waypoints = way_of(aurora) | std::views::transform([&](field_waypoint place) {
        place.position.y = 0.0F;
        place.facing = {.x = 0.0F, .y = 1.0F, .z = 0.0F};
        place.width = place.width > 0.0F ? place.width : 0.5F * aurora.thickness;
        return place;
    }) | std::ranges::to<std::vector>();
    const auto hung = [&] {
        const auto count = static_cast<std::uint32_t>(waypoints.size());
        std::vector<std::byte> tree(field_tree_size(waypoints.data(), count));
        field_tree_write(waypoints.data(), count, std::numbers::pi_v<float>, static_cast<field_tree*>(__builtin_assume_aligned(tree.data(), alignof(field_tree))));
        return tree;
    };
    return Record{drawing, waypoints.empty() ? std::vector<std::byte>(sizeof(field_tree)) : hung()};
}

// --- [REFUSALS]

auto drawable(const effect_aurora& aurora, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    const auto painted = ((request.held >> effect_aurora_role_current) & 1U) != 0U;
    const auto way = way_of(aurora);
    const auto turned = rises(aurora.axis) ? aurora.axis.y / std::hypot(aurora.axis.x, aurora.axis.y, aurora.axis.z) : 1.0F;
    return within("way_count", static_cast<double>(way.size()), painted ? 0.0 : 2.0, static_cast<double>(field_tree_leaf_limit) / 2.0)
        .and_then([&] { return within("thickness", double{aurora.thickness}, 1.0, 1.0e+6); })
        .and_then([&] { return within("curtains", aurora.curtains, 1.0, effect_aurora_curtain_limit); })
        .and_then([&] { return within("spacing", double{aurora.spacing}, 0.0, unbounded); })
        .and_then([&] { return within("flux", double{aurora.flux}, 0.0, unbounded); })
        .and_then([&] { return within("energy", double{aurora.energy}, 0.099, 100.0); })
        .and_then([&] { return within("slow_flux", double{aurora.slow_flux}, 0.0, unbounded); })
        .and_then([&] { return within("slow_energy", double{aurora.slow_energy}, 0.099, 100.0); })
        .and_then([&] { return within("fold_length", double{aurora.fold_length}, 1.0, unbounded); })
        .and_then([&] { return within("curl_length", double{aurora.curl_length}, 1.0, unbounded); })
        .and_then([&] { return within("ray_length", double{aurora.ray_length}, 1.0, unbounded); })
        .and_then([&] { return within("axis.y", double{turned}, 0.05, 1.0 + 1.0e-6); })
        .and_then([&] { return within("radius", double{aurora.radius}, 1.0e+5, 1.0e+9); })
        .and_then([&] { return within("exposure", double{aurora.exposure}, 0.0, unbounded); })
        .and_then([&] { return within("samples", aurora.samples, 8.0, effect_aurora_sample_limit); })
        .and_then([&] { return within("columns", aurora.columns, 256.0, 8192.0); });
}

// --- [PASSES]

auto heights_of(Plan& plan) -> Resource {
    return plan.prepared(effect_aurora_role_heights, heights_table, [](Plan& made) static {
        return made.run({.function = "effect_aurora_heights", .weight = 64.0F}, as_role(effect_aurora_role_heights, heights_table));
    });
}

auto planned(const effect_aurora& aurora, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return drawable(aurora, request).transform([&] {
        Plan plan{request, effect_aurora_role_picture};
        const auto drawing = drawing_of(aurora);
        const auto supplied = [&](effect_aurora_role role, std::uint32_t width, std::uint32_t height) { return plan.supplied(role, plane(scheduling_format_any, width, height)); };
        const auto ring_count = static_cast<std::uint32_t>(std::ceil(static_cast<float>(aurora.columns) * std::log(rings.y / rings.x) * 0.5F * std::numbers::inv_pi_v<float>));
        const auto footprint = plan.run({.function = "effect_aurora_footprint", .weight = 8.0F},
            as_role(effect_aurora_role_footprint, plane(scheduling_format_rgba16_float, aurora.columns, ring_count)),
            {.resources = {supplied(effect_aurora_role_current, 0U, 0U), supplied(effect_aurora_role_energy, 0U, 0U)}, .records = {curtain_of(aurora, drawing)}});
        const auto light = plan.run({.function = "effect_aurora_light", .weight = static_cast<float>(aurora.samples)},
            as_role(effect_aurora_role_light, plane(scheduling_format_rgba16_float, request.width, request.height)),
            {.resources = {footprint, heights_of(plan), supplied(effect_aurora_role_depth, request.width, request.height)}, .records = {Record{drawing}}});
        plan.output({.function = "effect_aurora"},
            as_role(effect_aurora_role_picture, plane(scheduling_format_any, request.width, request.height)),
            {.resources = {supplied(effect_aurora_role_scene, request.width, request.height), light}, .records = {Record{drawing}}});
        return plan;
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto effect_aurora_plan(const effect_aurora* aurora, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::effects::planned(*aurora, *request); }, storage, size, refusal);
}
