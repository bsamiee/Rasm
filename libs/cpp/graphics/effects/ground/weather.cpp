#include "weather.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <numbers>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/effects/scene.hpp"
#include "graphics/effects/storm.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/weather.h"

namespace graphics::effects {

namespace {

using scheduling::as_role;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::least_normal;
using scheduling::Plan;
using scheduling::Record;
using scheduling::within;

constexpr auto reference_height = 2.0F;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto one_form(shading_weather_precipitation fall, float frozen) -> shading_weather_precipitation {
    fall.frozen = frozen;
    return fall;
}

auto settling(const shading_weather_spell& spell) -> effect_ground_spell {
    constexpr auto calm = 4.0F;
    constexpr auto strong = 12.0F;
    constexpr auto splash = 3.0F;
    constexpr auto middle = 2.674F;
    const auto& [wind, fall, seconds, onset, drying, air, sunshine] = spell;
    const auto drops = shading_weather_drops_of(fall, shading_weather_form_rain);
    const auto speed = std::hypot(wind.velocity.x, wind.velocity.z);
    const auto lifted = speed > 0.0F ? std::clamp((speed - calm) / (strong - calm), 0.0F, 1.0F) / speed : 0.0F;
    return {
        .rain_slant = shading_weather_slant(wind, one_form(fall, 0.0F), reference_height).slant,
        .snow_slant = shading_weather_slant(wind, one_form(fall, 1.0F), reference_height).slant,
        .blowing = {lifted * wind.velocity.x, lifted * wind.velocity.z},
        .seconds = seconds,
        .rain = fall.rate * (1.0F - fall.frozen) / hour_of_millimeters,
        .snow = fall.rate * fall.frozen / hour_of_millimeters,
        .spots = 0.5F * std::numbers::pi_v<float>
                 * splash * splash * drops.crowding / (drops.slope * drops.slope * drops.slope) * shading_weather_fall_speed(shading_weather_form_rain, middle / drops.slope),
        .drying = drying / hour_of_millimeters,
        .air = air,
        .sunshine = sunshine
    };
}

auto frame_of(const effect_ground_weather_scene& scene, std::span<const shading_weather_spell> spells, const Seen_scene& seen) -> effect_ground_weather_frame {
    constexpr auto rings_repeat = 4096.0;
    constexpr auto ruffling = 5.0e-4F;
    const auto spell = prevailing(spells);
    const auto approach = shading_weather_slant(spell.wind, spell.fall, reference_height);
    return {
        .surroundings = scene.surroundings,
        .view = seen.view,
        .seen = seen.seen,
        .shelter = scene.shelter,
        .ground = scene.ground,
        .light = scene.light,
        .fall = spell.fall,
        .slant = approach.slant,
        .spread = approach.spread,
        .waves = ruffling * std::hypot(spell.wind.velocity.x, spell.wind.velocity.z),
        .level = scene.level,
        .moment = wrapped(scene.time, rings_repeat),
        .spells = static_cast<std::uint32_t>(spells.size()),
        .steps = scene.steps,
        .encoding = scene.encoding
    };
}

auto drawable(const effect_ground_weather_scene& scene) -> std::expected<void, scheduling_refusal> {
    const auto& [soil, snow, turbidity] = scene.ground;
    return every(accepted(scene.storm),
        accepted(scene.view),
        within("ground.soil.spacing", soil.spacing, least_normal, greatest_finite),
        within("ground.snow.density", snow.density, 1.0, greatest_finite),
        within("ground.snow.drift", snow.drift, least_normal, greatest_finite),
        within("ground.snow.feather", snow.feather, least_normal, greatest_finite),
        within("ground.snow.repose.y", snow.repose.y, std::nextafter(snow.repose.x, 2.0F), greatest_finite),
        within("steps", scene.steps, 1U, 128U),
        within("time", scene.time, -greatest_finite, greatest_finite));
}

auto planned(const effect_ground_weather_scene& scene, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return drawable(scene).transform([&] {
        Plan plan{request, effect_ground_weather_role_picture};
        const auto spells = lived(scene.storm, scene.time);
        const auto settled = spells | std::views::transform(settling) | std::ranges::to<std::vector>();
        const bool wet = std::ranges::any_of(settled, [](const effect_ground_spell& spell) static { return spell.rain + spell.snow > 0.0F; });
        const bool drawn = plan.wants(effect_ground_weather_role_picture);
        const auto seen = seen_scene(plan,
            scene.view,
            scene.whole,
            request,
            {.scene = effect_ground_weather_role_scene, .depth = effect_ground_weather_role_depth, .whole = effect_ground_weather_role_whole, .whole_depth = effect_ground_weather_role_whole_depth},
            wet && drawn);
        const std::array outputs{
            drawn ? as_role(effect_ground_weather_role_picture, plan.picture(scheduling_format_any)) : scheduling_resource{},
            plan.wants(effect_ground_weather_role_settled) ? as_role(effect_ground_weather_role_settled, plan.picture(scheduling_format_rgba16_float)) : scheduling_resource{}
        };
        plan.output({.function = "effect_ground_weather_drawn", .weight = static_cast<float>(wet && drawn ? scene.steps : 1U)},
            outputs,
            {.resources =
                    {seen.picture,
                        seen.depth,
                        plan.supplied(effect_ground_weather_role_normals),
                        plan.supplied(effect_ground_weather_role_sky),
                        plan.supplied(effect_ground_weather_role_sunlight),
                        plan.supplied(effect_ground_weather_role_shelter),
                        plan.supplied(effect_ground_weather_role_cover),
                        seen.light,
                        seen.beyond},
                .records = {Record{frame_of(scene, spells, seen)}, Record{settled}},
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
