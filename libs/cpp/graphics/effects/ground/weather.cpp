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

#include "graphics/effects/seen_scene.hxx"
#include "graphics/effects/storm.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/weather.h"

namespace graphics::effects {

namespace {

using scheduling::around;
using scheduling::as_role;
using scheduling::every;
using scheduling::everywhere;
using scheduling::greatest_finite;
using scheduling::Plan;
using scheduling::Reach;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;
using scheduling::within_limits;

constexpr auto reference_height = 2.0F;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto settling(const shading_weather_spell& spell) -> effect_ground_spell {
    constexpr auto calm = 4.0F;
    constexpr auto strong = 12.0F;
    constexpr auto splash = 3.0F;
    constexpr auto middle = 2.674F;
    const auto& [wind, fall, seconds, onset, drying, air, sunshine] = spell;
    const auto drops = shading_weather_drops_of(fall, shading_weather_form_rain);
    const auto slant = [&](float frozen) { return shading_weather_slant(wind, {.rate = fall.rate, .frozen = frozen}, reference_height).slant; };
    const auto speed = std::hypot(wind.velocity.x, wind.velocity.z);
    const auto lifted = speed > 0.0F ? std::clamp((speed - calm) / (strong - calm), 0.0F, 1.0F) / speed : 0.0F;
    return {
        .rain_slant = slant(0.0F),
        .snow_slant = slant(1.0F),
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

auto frame_of(const effect_ground_weather_scene& scene, const Storm& storm, const Seen_scene& seen) -> effect_ground_weather_frame {
    constexpr auto rings_repeat = 4096.0;
    constexpr auto ruffling = 5.0e-4F;
    const auto spell = storm.prevailing();
    const auto approach = shading_weather_slant(spell.wind, spell.fall, reference_height);
    return {
        .surroundings = scene.surroundings,
        .ground = scene.ground,
        .view = seen.view,
        .seen = seen.seen,
        .shelter = scene.shelter,
        .light = scene.light,
        .level = scene.level,
        .steps = scene.steps,
        .encoding = scene.encoding,
        .spells = static_cast<std::uint32_t>(storm.spells.size()),
        .rings = shading_weather_rings::of(spell.fall),
        .spread = approach.spread * std::hypot(approach.slant.x, approach.slant.y),
        .waves = ruffling * std::hypot(spell.wind.velocity.x, spell.wind.velocity.z),
        .moment = wrapped(scene.time, rings_repeat)
    };
}

auto drawable(const effect_ground_weather_scene& scene) -> std::expected<void, scheduling_refusal> {
    const auto& [soil, snow, turbidity] = scene.ground;
    return every(accepted(scene.storm),
        accepted(scene.view),
        within("ground.snow.repose.y", snow.repose.y, std::nextafter(snow.repose.x, 2.0F), greatest_finite),
        within_limits(scene, scene.time, soil.spacing, snow.density, snow.drift, snow.feather, scene.steps));
}

auto planned(const effect_ground_weather_scene& scene, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return drawable(scene).transform([&] {
        Plan plan{request, effect_ground_weather_role_picture};
        const auto storm = Storm::at(scene.storm, scene.time);
        std::array<effect_ground_spell, shading_weather_most_spells> history{};
        const auto settled = std::span{history}.first(storm.spells.size());
        std::ranges::transform(storm.lived(), settled.begin(), settling);
        const bool wet = std::ranges::any_of(settled, [](const effect_ground_spell& spell) static { return spell.rain + spell.snow > 0.0F; });
        const bool drawn = plan.wants(effect_ground_weather_role_picture);
        const auto seen = seen_scene(plan,
            scene.view,
            scene.whole,
            request,
            {.scene = effect_ground_weather_role_scene, .depth = effect_ground_weather_role_depth, .whole = effect_ground_weather_role_whole, .whole_depth = effect_ground_weather_role_whole_depth},
            wet && drawn);
        const auto normals = plan.supplied(effect_ground_weather_role_normals);
        const std::array outputs{
            drawn ? as_role(effect_ground_weather_role_picture, plan.picture(scheduling_format_any)) : scheduling_resource{},
            plan.wants(effect_ground_weather_role_settled) ? as_role(effect_ground_weather_role_settled, plan.picture(scheduling_format_rgba16_float)) : scheduling_resource{}
        };
        plan.output({.function = "effect_ground_weather_drawn", .weight = static_cast<float>(wet && drawn ? scene.steps : 1U)},
            outputs,
            {.resources =
                    {seen.picture,
                        seen.depth,
                        normals,
                        plan.supplied(effect_ground_weather_role_sky),
                        plan.supplied(effect_ground_weather_role_sunlight),
                        given_whole(plan, effect_ground_weather_role_shelter),
                        plan.supplied(effect_ground_weather_role_cover),
                        seen.light,
                        seen.beyond},
                .records = {Record{frame_of(scene, storm, seen)}, scheduling::listed(settled, effect_ground_spell{})},
                .handles =
                    {{.record = 0U,
                        .offset = offsetof(effect_ground_weather_frame, surroundings) + offsetof(shading_light_environment, radiance),
                        .texture = given_whole(plan, effect_ground_weather_role_surroundings)}},
                .reach = {Reach{}, around(normals == Resource::none ? 1U : 0U), Reach{}, Reach{}, Reach{}, Reach{}, Reach{}, everywhere, everywhere}});
        return plan;
    });
}

}

SCHEDULING_PLAN(effect_ground_weather, effect_ground_weather_scene, scene)

}
