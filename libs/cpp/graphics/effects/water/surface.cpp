#include "surface.h"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>

#include "data/outcomes/borrowed.hxx"
#include "graphics/effects/seen_scene.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/light/sources.h"

namespace graphics::effects {

namespace {

using data::outcomes::borrowed;
using scheduling::as_role;
using scheduling::every;
using scheduling::everywhere;
using scheduling::greatest_finite;
using scheduling::Plan;
using scheduling::Reach;
using scheduling::Record;
using scheduling::Resource;
using scheduling::standing_whole;
using scheduling::within;
using scheduling::within_limits;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto drawable(const effect_water_scene& scene, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    const auto& ripples = scene.ripples;
    const auto narrowest = double{std::fmin(std::abs(ripples.size.x), std::abs(ripples.size.y))};
    return every(accepted(scene.view),
        within("bands.count", scene.bands.count, 0.0, effect_water_most_bands),
        within_limits(scene, scene.window.rings, scene.steps, scene.samples, scene.gathering.cells, scene.gathering.depths, scene.gathering.dispersion),
        within("gathering.depths", scene.gathering.depths, scene.gathering.cells > 0U ? 1U : 0U, +effect_water_most_depths),
        within("lamp_count", scene.lamp_count, 0.0, effect_water_most_lamps),
        within("ripples.highest", double{ripples.highest}, 0.0, greatest_finite),
        within("ripples.size", narrowest, scheduling::includes(request.held, effect_water_role_ripples) ? scheduling::least_normal : 0.0, greatest_finite));
}

// --- [GATHERED_LIGHT]

auto thrown_by(const effect_water_scene& scene, bool moves) -> std::uint32_t {
    const auto lamps = borrowed(scene.lamps, scene.lamp_count);
    const auto sun = std::ranges::find_if(lamps, [](const shading_light& lamp) static { return lamp.shape == shading_light_shape_distant && lamp.center.y > 0.0F; });
    const bool lies = scene.gathering.cells > 0U && std::max(scene.gathering.size, scene.bands.tile) > 0.0F;
    return moves && lies && sun != lamps.end() ? static_cast<std::uint32_t>(std::ranges::distance(lamps.begin(), sun)) + 1U : 0U;
}

auto gathered(Plan& plan, const effect_water_scene& scene, const Record& lamps, std::uint32_t lamp, Resource waves, Resource ripples) -> Resource {
    const auto& [center, size, deepest, cells, depths, dispersion] = scene.gathering;
    const auto content = standing_whole({.kind = scheduling_resource_kind_planes, .format = scheduling_format_rgba16_float, .extent = {cells, cells, depths}});
    const auto made = [&] {
        const auto colors = dispersion > 0.0F ? 3U : 1U;
        const auto light = plan.scratch(scheduling::buffer(std::uint64_t{cells} * cells * depths * colors * sizeof(std::uint32_t), true));
        plan.update({.function = "effect_water_gather",
                        .grid = {effect_water_gathered_points * cells, effect_water_gathered_points * cells, 1U},
                        .cut = scheduling_axis_flags_all,
                        .weight = static_cast<float>(scene.bands.count + (colors * depths))},
            light,
            {.resources = {waves, size > 0.0F ? ripples : Resource::none}, .records = {Record{scene}, lamps, Record{effect_water_beam{.lamp = lamp, .axis = 0U}}}});
        const auto softened = [&](Resource across, std::uint32_t axis, const scheduling_resource& target) {
            return plan.run({.function = "effect_water_soften", .grid = {cells, cells, depths}, .cut = scheduling_axis_flags_all, .weight = 16.0F},
                target,
                {.resources = {across, waves, light}, .records = {Record{scene}, lamps, Record{effect_water_beam{.lamp = lamp, .axis = axis}}}});
        };
        return softened(softened(Resource::none, 0U, content), 1U, as_role(effect_water_role_gathered, content));
    };
    return lamp == 0U ? Resource::none : plan.holds(effect_water_role_gathered) ? plan.supplied(effect_water_role_gathered, content) : made();
}

// --- [PASSES]

auto planned(const effect_water_scene& scene, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return drawable(scene, request).transform([&] {
        Plan plan{request, effect_water_role_picture};
        const auto layered = [&](effect_water_role role, std::uint32_t planes) { return plan.supplied(role, standing_whole({.kind = scheduling_resource_kind_planes, .extent = {1U, 1U, planes}})); };
        const auto seen = seen_scene(plan,
            scene.view,
            scene.whole,
            request,
            {.scene = effect_water_role_scene, .depth = effect_water_role_depth, .whole = effect_water_role_whole, .whole_depth = effect_water_role_whole_depth},
            plan.holds(effect_water_role_scene));
        auto shown = scene;
        shown.view = seen.view;
        shown.whole = seen.seen;
        shown.lamps = nullptr;
        const auto waves = layered(effect_water_role_waves, effect_water_band_planes * scene.bands.count);
        const auto ripples = plan.supplied(effect_water_role_ripples, {.kind = scheduling_resource_kind_volume});
        const auto lamp = thrown_by(scene, plan.holds(effect_water_role_gathered) || waves != Resource::none || (ripples != Resource::none && scene.gathering.size > 0.0F));
        const Record lamps{borrowed(scene.lamps, scene.lamp_count)};
        const auto net = gathered(plan, shown, lamps, lamp, waves, ripples);
        plan.output({.function = "effect_water_drawn", .weight = static_cast<float>(scene.steps * scene.bands.count + 1U)},
            as_role(effect_water_role_picture, plan.picture(scheduling_format_any)),
            {.resources = {seen.picture, seen.depth, seen.light, seen.beyond, waves, layered(effect_water_role_foam, scene.window.rings), ripples, plan.supplied(effect_water_role_sunlight), net},
                .records = {Record{shown}, lamps, Record{effect_water_beam{.lamp = lamp, .axis = 0U}}},
                .handles =
                    {{.record = 0U,
                        .offset = offsetof(effect_water_scene, surroundings) + offsetof(shading_light_environment, radiance),
                        .texture = given_whole(plan, effect_water_role_surroundings)}},
                .reach = {Reach{}, Reach{}, everywhere, everywhere}});
        return plan;
    });
}

}

extern "C" auto effect_water_plan(const effect_water_scene* scene, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*scene, *request); }, storage, size, refusal);
}

}
