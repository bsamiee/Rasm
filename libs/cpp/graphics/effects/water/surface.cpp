#include "surface.h"

#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <numeric>
#include <span>

#include "data/outcomes/borrowed.hpp"
#include "graphics/effects/seen_scene.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"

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
using scheduling::within;
using scheduling::within_limits;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto tallest(const effect_water_scene& scene) -> float {
    constexpr auto deviations = 4.5F;
    constexpr auto least = 0.001F;
    const auto heights = std::span{scene.bands.heights}.first(scene.bands.count);
    return least + scene.ripples.highest + deviations * std::sqrt(std::transform_reduce(heights.begin(), heights.end(), 0.0F, std::plus{}, [](float height) static { return height * height; }));
}

auto steepness(const effect_water_bands& bands) -> float {
    const auto slopes = std::span{bands.slopes}.first(bands.count);
    return std::sqrt(std::transform_reduce(slopes.begin(), slopes.end(), 0.0F, std::plus{}, [](const packed_float3& slope) static { return slope.x + slope.y; }));
}

auto frame_of(const effect_water_scene& scene, const Seen_scene& seen) -> effect_water_frame {
    return {
        .surroundings = scene.surroundings,
        .view = seen.view,
        .seen = seen.seen,
        .look = scene.look,
        .bands = scene.bands,
        .window = scene.window,
        .ripples = scene.ripples,
        .level = scene.level,
        .tallest = tallest(scene),
        .steepness = steepness(scene.bands),
        .steps = scene.steps,
        .samples = scene.samples,
        .lamps = scene.lamp_count,
        .encoding = scene.encoding
    };
}

auto drawable(const effect_water_scene& scene, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    const auto& ripples = scene.ripples;
    const auto narrowest = double{std::fmin(std::abs(ripples.size.x), std::abs(ripples.size.y))};
    return every(accepted(scene.view),
        within("bands.count", scene.bands.count, 0.0, effect_water_most_bands),
        within_limits(scene, scene.window.rings, scene.steps, scene.samples),
        within("lamp_count", scene.lamp_count, 0.0, effect_water_most_lamps),
        within("ripples.highest", double{ripples.highest}, 0.0, greatest_finite),
        within("ripples.size", narrowest, scheduling::includes(request.held, effect_water_role_ripples) ? scheduling::least_normal : 0.0, greatest_finite));
}

auto planned(const effect_water_scene& scene, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return drawable(scene, request).transform([&] {
        Plan plan{request, effect_water_role_picture};
        const auto layered = [&](effect_water_role role, std::uint32_t planes) { return plan.supplied(role, {.kind = scheduling_resource_kind_planes, .extent = {1U, 1U, planes}}); };
        const auto seen = seen_scene(plan,
            scene.view,
            scene.whole,
            request,
            {.scene = effect_water_role_scene, .depth = effect_water_role_depth, .whole = effect_water_role_whole, .whole_depth = effect_water_role_whole_depth},
            plan.holds(effect_water_role_scene));
        plan.output({.function = "effect_water_drawn", .weight = static_cast<float>(scene.steps * scene.bands.count + 1U)},
            as_role(effect_water_role_picture, plan.picture(scheduling_format_any)),
            {.resources =
                    {seen.picture,
                        seen.depth,
                        seen.light,
                        seen.beyond,
                        layered(effect_water_role_waves, effect_water_band_planes * scene.bands.count),
                        layered(effect_water_role_foam, scene.window.rings),
                        plan.supplied(effect_water_role_ripples, {.kind = scheduling_resource_kind_volume}),
                        plan.supplied(effect_water_role_sunlight)},
                .records = {Record{frame_of(scene, seen)}, Record{borrowed(scene.lamps, scene.lamp_count)}},
                .handles = {{.record = 0U, .offset = offsetof(effect_water_frame, surroundings) + offsetof(metal_environment, radiance), .texture = given_whole(plan, effect_water_role_surroundings)}},
                .reach = {Reach{}, Reach{}, everywhere, everywhere}});
        return plan;
    });
}

}

extern "C" auto effect_water_plan(const effect_water_scene* scene, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*scene, *request); }, storage, size, refusal);
}

}
