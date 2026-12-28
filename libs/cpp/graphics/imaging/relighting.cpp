#include "relighting.h"

#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <ranges>
#include <span>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"

using graphics::scheduling::Plan;
using graphics::scheduling::plane;
using graphics::scheduling::Record;
using graphics::scheduling::Resource;
using graphics::scheduling::stated;
using graphics::scheduling::within;

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto lamps_of(const Relit_scene& scene) -> std::span<const Relighting_lamp> {
#pragma clang unsafe_buffer_usage begin
    return {scene.lamps, scene.lamps != nullptr ? scene.relighting.lamps : 0U};
#pragma clang unsafe_buffer_usage end
}

auto held(const scheduling_request& request, relighting_role role) -> double { return static_cast<double>(request.held >> std::uint32_t{role} & 1U); }

auto accepted(const Relit_scene& scene, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    constexpr double widest = 16384.0;
    return within("width", request.width, 1.0, widest)
        .and_then([&] { return within("height", request.height, 1.0, widest); })
        .and_then([&] { return within("scene", held(request, relighting_role_scene), 1.0, 1.0); })
        .and_then([&] { return within("depth", held(request, relighting_role_depth), 1.0, 1.0); })
        .and_then([&] { return within("relighting.lamps", scene.relighting.lamps, 0.0, scene.lamps != nullptr ? double{relighting_most_lamps} : 0.0); });
}

auto estimated(Plan& plan, const Relit_scene& scene, const scheduling_resource& image, Resource picture, Resource depth) -> Resource {
    constexpr std::array spacings{0U, 1U, 2U, 4U};
    return std::ranges::fold_left(spacings, picture, [&](Resource before, std::uint32_t spacing) {
        auto record = scene.present;
        record.depth = scene.relighting.view.depth;
        record.discontinuity = scene.relighting.discontinuity;
        record.spacing = spacing;
        return plan.run({.function = "imaging_present_light"}, image, {.resources = {before, depth}, .records = {Record{record}}});
    });
}

auto relit(const Relit_scene& scene, const scheduling_request& request) -> Plan {
    Plan plan{request, relighting_role_picture};
    const auto supplied = [&](relighting_role role) { return plan.supplied(role, plane(scheduling_format_any, request.width, request.height)); };
    const auto picture = supplied(relighting_role_scene);
    const auto depth = supplied(relighting_role_depth);
    const auto albedo = supplied(relighting_role_albedo);
    const auto stated_light = supplied(relighting_role_light);
    const bool reads_light = scene.relighting.retained < 1.0F || albedo == Resource::none;
    const bool estimates = stated_light == Resource::none && reads_light && scene.present.taps > 0U;
    const auto light = estimates ? estimated(plan, scene, plane(scheduling_format_r16_float, request.width, request.height), picture, depth) : stated_light;
    const auto lamps = lamps_of(scene);
    plan.update({.function = "imaging_relight", .grid = {request.width, request.height, 1U}, .cut = scheduling_axis_flags_all},
        plan.result(relighting_role_picture, plane(scheduling_format_any, request.width, request.height)),
        {.resources = {picture, depth, supplied(relighting_role_normals), albedo, light}, .records = {Record{scene.relighting}, lamps.empty() ? Record{Relighting_lamp{}} : Record{lamps}}},
        scheduling_access_written);
    return plan;
}

}

size_t imaging_relight_plan(
    const Relit_scene* _Nonnull const scene, const scheduling_request* _Nonnull const request, void* _Nullable const storage, const size_t size, scheduling_refusal* _Nullable const refusal) noexcept {
    return stated([&] { return accepted(*scene, *request).transform([&] { return relit(*scene, *request); }); }, storage, size, refusal);
}
