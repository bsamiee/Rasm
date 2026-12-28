#include "weather.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>

#include "graphics/imaging/analysis/pyramids.h"
#include "graphics/imaging/analysis/pyramids.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"

namespace graphics::effects {

namespace {

using scheduling::as_role;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::least_normal;
using scheduling::Plan;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto frame_of(const effect_ground_weather_scene& scene, const scheduling_request& request) -> effect_ground_weather_frame {
    constexpr auto rings_repeat = 4096.0;
    const auto& lens = scene.view.camera.lens;
    const bool whole = scene.part.z <= 0.0F || scene.part.w <= 0.0F;
    const packed_float2 size{whole ? static_cast<float>(lens.width) : scene.part.z, whole ? static_cast<float>(lens.height) : scene.part.w};
    return {
        .surroundings = scene.surroundings,
        .view = scene.view,
        .shelter = scene.shelter,
        .corner = {whole ? 0.0F : scene.part.x, whole ? 0.0F : scene.part.y},
        .pitch = {size.x / static_cast<float>(request.width), size.y / static_cast<float>(request.height)},
        .storm = effect_ground_storm_of(scene.weather),
        .light = scene.light,
        .level = scene.level,
        .moment = static_cast<float>(std::fmod(std::fmod(scene.time, rings_repeat) + rings_repeat, rings_repeat)),
        .steps = scene.steps,
        .encoding = scene.encoding
    };
}

auto drawable(const effect_ground_weather_scene& scene) -> std::expected<void, scheduling_refusal> {
    const auto& [wind, fall, duration, since, drying, turbidity, soil, snow] = scene.weather;
    return every(within("weather.duration", duration, 0.0, greatest_finite),
        within("weather.since", since, 0.0, greatest_finite),
        within("weather.wind.roughness", wind.roughness, least_normal, greatest_finite),
        within("weather.fall.frozen", fall.frozen, 0.0, 1.0),
        within("weather.soil.spacing", soil.spacing, least_normal, greatest_finite),
        within("weather.snow.density", snow.density, 1.0, greatest_finite),
        within("weather.snow.drift", snow.drift, least_normal, greatest_finite),
        within("weather.snow.feather", snow.feather, least_normal, greatest_finite),
        within("weather.snow.repose.y", snow.repose.y, std::nextafter(snow.repose.x, 2.0F), greatest_finite),
        within("steps", scene.steps, 1.0, 128.0),
        within("time", scene.time, -greatest_finite, greatest_finite));
}

auto planned(const effect_ground_weather_scene& scene, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return drawable(scene).transform([&] {
        Plan plan{request, effect_ground_weather_role_picture};
        const auto light = plan.picture(scheduling_format_rgba16_float);
        const auto picture = plan.supplied(effect_ground_weather_role_scene);
        const bool drawn = plan.wants(effect_ground_weather_role_picture);
        const auto levels = static_cast<std::uint32_t>(std::bit_width(std::max(request.width, request.height)));
        const bool reflects = drawn && plan.holds(effect_ground_weather_role_scene) && scene.weather.fall.rate * (1.0F - scene.weather.fall.frozen) > 0.0F;
        const auto seen = reflects ? imaging::leveled(plan, picture, light, levels, {.reduction = pyramid_reduction_mean, .reading = pyramid_reading_picture, .restraint = 0.0F}) : Resource::none;
        const std::array outputs{
            drawn ? as_role(effect_ground_weather_role_picture, plan.picture(scheduling_format_any)) : scheduling_resource{},
            plan.wants(effect_ground_weather_role_settled) ? as_role(effect_ground_weather_role_settled, light) : scheduling_resource{}
        };
        plan.output(
            {.function = "effect_ground_weather_drawn", .grid = {request.width, request.height, 1U}, .cut = scheduling_axis_flags_all, .weight = static_cast<float>(reflects ? scene.steps : 1U)},
            outputs,
            {.resources =
                    {picture,
                        plan.supplied(effect_ground_weather_role_depth),
                        plan.supplied(effect_ground_weather_role_normals),
                        plan.supplied(effect_ground_weather_role_sky),
                        plan.supplied(effect_ground_weather_role_sunlight),
                        plan.supplied(effect_ground_weather_role_shelter),
                        plan.supplied(effect_ground_weather_role_cover),
                        seen},
                .records = {Record{frame_of(scene, request)}},
                .handles = {
                    {.record = 0U,
                        .offset = offsetof(effect_ground_weather_frame, surroundings) + offsetof(metal_environment, radiance),
                        .texture = plan.supplied(effect_ground_weather_role_surroundings)}
                }});
        return plan;
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto effect_ground_weather_plan(const effect_ground_weather_scene* scene, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept
    -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::effects::planned(*scene, *request); }, storage, size, refusal);
}
