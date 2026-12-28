#include "relighting.h"

#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <ranges>
#include <span>

#include "data/outcomes/borrowed.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"

using data::outcomes::borrowed;
using graphics::scheduling::every;
using graphics::scheduling::Plan;
using graphics::scheduling::Record;
using graphics::scheduling::Resource;
using graphics::scheduling::sized;
using graphics::scheduling::stated;
using graphics::scheduling::supplies;
using graphics::scheduling::within;

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto lamps_of(const Relit_scene& scene) -> std::span<const Relighting_lamp> { return borrowed(scene.lamps, scene.relighting.lamps); }

auto accepted(const Relit_scene& scene, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    return sized(request).and_then([&] { return every(supplies(request, relighting_role_scene, "scene"), supplies(request, relighting_role_depth, "depth")); }).and_then([&] {
        return within("relighting.lamps", scene.relighting.lamps, 0.0, scene.lamps != nullptr ? double{relighting_most_lamps} : 0.0);
    });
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
    const auto picture = plan.supplied(relighting_role_scene);
    const auto depth = plan.supplied(relighting_role_depth);
    const auto albedo = plan.supplied(relighting_role_albedo);
    const auto stated_light = plan.supplied(relighting_role_light);
    const bool reads_light = scene.relighting.retained < 1.0F || albedo == Resource::none;
    const bool estimates = stated_light == Resource::none && reads_light && scene.present.taps > 0U;
    const auto light = estimates ? estimated(plan, scene, plan.picture(scheduling_format_r16_float), picture, depth) : stated_light;
    const auto lamps = lamps_of(scene);
    plan.update({.function = "imaging_relight", .grid = {request.width, request.height, 1U}, .cut = scheduling_axis_flags_all},
        plan.result(relighting_role_picture, plan.picture(scheduling_format_any)),
        {.resources = {picture, depth, plan.supplied(relighting_role_normals), albedo, light}, .records = {Record{scene.relighting}, lamps.empty() ? Record{Relighting_lamp{}} : Record{lamps}}},
        scheduling_access_written);
    return plan;
}

}

size_t imaging_relight_plan(
    const Relit_scene* _Nonnull const scene, const scheduling_request* _Nonnull const request, void* _Nullable const storage, const size_t size, scheduling_refusal* _Nullable const refusal) noexcept {
    return stated([&] { return accepted(*scene, *request).transform([&] { return relit(*scene, *request); }); }, storage, size, refusal);
}
