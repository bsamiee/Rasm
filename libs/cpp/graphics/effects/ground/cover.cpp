#include "cover.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <numeric>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "graphics/effects/scene.hpp"
#include "graphics/effects/storm.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/weather.h"

namespace graphics::effects {

namespace {

using data::outcomes::borrowed;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::least_normal;
using scheduling::Plan;
using scheduling::Record;
using scheduling::Resource;
using scheduling::unlimited;
using scheduling::within;

// --- [TYPES] ---------------------------------------------------------------------------

struct Load {
    float water;
    float snow;

    auto total() const -> float { return water + snow; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [GROWTH]

auto load_of(std::span<const shading_weather_spell> spells, const effect_ground_snow& snow) -> Load {
    constexpr auto hour = 3600.0F;
    constexpr auto most_water = 0.6F;
    constexpr auto most_snow = 6.0F;
    constexpr auto upright = 0.5F;
    const auto kept = upright * (1.0F - ((snow.color.x + snow.color.y + snow.color.z) / 3.0F));
    return std::ranges::fold_left(spells, Load{}, [&](const Load& held, const shading_weather_spell& spell) {
        const auto fallen = spell.fall.rate * spell.seconds / hour;
        const auto melted = water_density * shading_weather_thaw(spell.air, kept * spell.sunshine) * spell.seconds;
        const auto dried = spell.fall.rate > 0.0F ? 0.0F : spell.drying * spell.seconds / hour;
        const auto lying = held.snow + (spell.fall.frozen * fallen);
        return Load{.water = std::clamp(held.water + ((1.0F - spell.fall.frozen) * fallen) + std::min(melted, lying) - dried, 0.0F, most_water), .snow = std::clamp(lying - melted, 0.0F, most_snow)};
    });
}

auto reach_of(const effect_ground_cover& cover, const effect_storm_wind& wind, const effect_ground_plant& plant, float load) -> float {
    constexpr auto stated_wind = 10.0F;
    constexpr auto strongest = 3.0F;
    const auto blown = std::ranges::max(std::array{wind.before, wind.wind} | std::views::transform([](const shading_weather_wind& each) static {
        return std::hypot(each.velocity.x, each.velocity.y, each.velocity.z) * (1.0F + (strongest * each.gustiness)) / stated_wind;
    }));
    const auto bent = (plant.flexibility * blown) + std::max(std::abs(plant.lean.x), std::abs(plant.lean.y)) + (plant.yielding * load);
    return (plant.height.y * (1.0F + ((1.0F + plant.droop) * bent))) + (std::max(plant.half_width, plant.head_width) * cover.widening);
}

auto grown(const effect_ground_cover_scene& scene, std::span<const effect_ground_plant> plants) -> effect_ground_cover_frame {
    constexpr auto covering_snow = 0.4F;
    constexpr auto covering_water = 0.3F;
    const auto& cover = scene.cover;
    const auto spells = lived(scene.storm, scene.time);
    const auto wind = wind_of(spells);
    const auto load = load_of(spells, scene.snow);
    const auto total = std::max(cover.density * cover.area.x * cover.area.y, 1.0F);
    const auto patches = std::ceil(total / static_cast<float>(effect_ground_cover_group));
    const auto across = std::max(std::ceil(std::sqrt(patches * cover.area.x / cover.area.y)), 1.0F);
    const auto down = std::max(std::ceil(patches / across), 1.0F);
    const auto blades = std::clamp(std::round(total / (across * down)), 1.0F, static_cast<float>(effect_ground_cover_group));
    const auto aspect = cover.area.y * across / (cover.area.x * down);
    return {
        .clip = scene.clip,
        .cover = cover,
        .wind = wind,
        .light = scene.light,
        .snow = scene.snow.color,
        .eye = scene.eye,
        .load = load.total(),
        .snowed = 1.0F - std::exp(-load.snow / covering_snow),
        .wet = std::min(load.water / covering_water, 1.0F),
        .moment = wrapped(scene.time, effect_ground_cover_cycle),
        .reach = std::ranges::fold_left(plants, 0.0F, [&](float held, const effect_ground_plant& plant) { return std::max(held, reach_of(cover, wind, plant, load.total())); }),
        .across = static_cast<std::uint32_t>(across),
        .down = static_cast<std::uint32_t>(down),
        .blades = static_cast<std::uint32_t>(blades),
        .rows = static_cast<std::uint32_t>(std::clamp(std::round(std::sqrt(blades * aspect)), 1.0F, blades)),
        .plants = static_cast<std::uint32_t>(plants.size()),
        .first = 0U,
        .end = 0U
    };
}

auto by_running_share(std::span<const effect_ground_plant> plants) -> std::vector<effect_ground_plant> {
    std::vector<effect_ground_plant> shared(plants.size());
    std::inclusive_scan(plants.begin(), plants.end(), shared.begin(), [](const effect_ground_plant& held, effect_ground_plant next) static {
        next.share += held.share;
        return next;
    });
    const auto total = shared.back().share;
    std::ranges::for_each(shared, [total](effect_ground_plant& plant) { plant.share /= total; });
    return shared;
}

// --- [REFUSALS]

auto plantable(const effect_ground_plant& plant, std::uint32_t row) -> std::expected<void, scheduling_refusal> {
    return every(within("plants.height.x", plant.height.x, least_normal, greatest_finite, row),
        within("plants.height.y", plant.height.y, plant.height.x, greatest_finite, row),
        within("plants.half_width", plant.half_width, least_normal, greatest_finite, row),
        within("plants.head", plant.head, 0.0, 0.9, row),
        within("plants.share", plant.share, 0.0, greatest_finite, row));
}

auto plantable(const effect_ground_cover_scene& scene, std::span<const effect_ground_plant> plants) -> std::expected<void, scheduling_refusal> {
    constexpr auto most = double{effect_ground_cover_most_patches} * double{effect_ground_cover_group};
    const auto& cover = scene.cover;
    const auto shares = std::ranges::fold_left(plants, 0.0, [](double held, const effect_ground_plant& plant) static { return held + double{plant.share}; });
    return every(accepted(scene.storm),
        within("plant_count", plants.size(), 1U, effect_ground_cover_most_plants),
        within("cover.area.x", cover.area.x, least_normal, greatest_finite),
        within("cover.area.y", cover.area.y, least_normal, greatest_finite),
        within("cover.density", cover.density, 0.0, 0.9 * most / (double{cover.area.x} * double{cover.area.y})),
        within("cover.distance", cover.distance, least_normal, unlimited),
        within("time", scene.time, -greatest_finite, greatest_finite),
        within("plants.share", shares, least_normal, greatest_finite))
        .and_then([&] { return scheduling::each_row(plants, [](const effect_ground_plant& plant, std::uint32_t row) static { return plantable(plant, row); }); });
}

// --- [PASSES]

auto planned(const effect_ground_cover_scene& scene, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto plants = borrowed(scene.plants, scene.plant_count);
    return plantable(scene, plants).transform([&] {
        constexpr auto patches_at_once = 8192U;
        constexpr auto far = 1.0F;
        Plan plan{request, effect_ground_cover_role_picture};
        const auto frame = grown(scene, plants);
        const auto kinds = by_running_share(plants);
        const auto terrain = plan.supplied(effect_ground_cover_role_terrain);
        const auto density = plan.supplied(effect_ground_cover_role_density);
        const auto sunlight = plan.supplied(effect_ground_cover_role_sunlight);
        const auto held_depth = plan.supplied(effect_ground_cover_role_depth);
        const bool tested = held_depth != Resource::none;
        const auto depth = tested ? held_depth : plan.scratch(plan.picture(scheduling_format_depth32_float));
        const auto picture = plan.result(effect_ground_cover_role_picture, plan.picture(scheduling_format_any));
        const auto patches = scene.cover.density > 0.0F ? frame.across * frame.down : 0U;
        std::ranges::for_each(std::views::indices((patches + patches_at_once - 1U) / patches_at_once), [&](std::uint32_t index) {
            auto part = frame;
            part.first = index * patches_at_once;
            part.end = std::min(part.first + patches_at_once, patches);
            const std::array targets{scheduling_target{.resource = std::to_underlying(picture), .access = scheduling_access_updated, .blend = scheduling_blend_replaced, .clear = {}}};
            const scheduling_target behind{
                .resource = std::to_underlying(depth),
                .access = tested || index > 0U ? scheduling_access_updated : scheduling_access_written,
                .blend = scheduling_blend_replaced,
                .clear = {scene.comparison == scheduling_comparison_greater || scene.comparison == scheduling_comparison_greater_equal ? 0.0F : far, 0.0F, 0.0F, 0.0F}
            };
            const scheduling_draw draw{
                .vertex = "effect_ground_cover_blades",
                .object = "effect_ground_cover_patches",
                .targets = targets.data(),
                .target_count = targets.size(),
                .depth = &behind,
                .primitive = scheduling_primitive_mesh,
                .comparison = scene.comparison
            };
            const auto read = [](std::uint32_t slot, Resource texture, scheduling_stage stage) {
                return scheduling_argument{.kind = scheduling_argument_kind_texture, .slot = slot, .resource = std::to_underlying(texture), .access = scheduling_access_read, .stage = stage};
            };
            plan.add({.function = "effect_ground_cover_lit",
                         .draw = &draw,
                         .grid = {(part.end - part.first + effect_ground_cover_group - 1U) / effect_ground_cover_group, 1U, 1U},
                         .unit = scheduling_unit_groups,
                         .weight = static_cast<float>(part.end - part.first)},
                {read(0U, terrain, scheduling_stage_object), read(0U, terrain, scheduling_stage_vertex), read(1U, density, scheduling_stage_vertex), read(0U, sunlight, scheduling_stage_main)},
                {.records = {Record{part}.read_by(scheduling_stage_object, scheduling_stage_vertex, scheduling_stage_main), Record{kinds}.read_by(scheduling_stage_vertex)}});
        });
        return plan;
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto effect_ground_cover_plan(const effect_ground_cover_scene* scene, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept
    -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::effects::planned(*scene, *request); }, storage, size, refusal);
}
