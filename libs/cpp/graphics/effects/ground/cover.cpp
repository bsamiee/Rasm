#include "cover.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <numeric>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/weather.h"

namespace graphics::effects {

namespace {

using scheduling::as_role;
using scheduling::listed;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

constexpr auto unbounded = std::numeric_limits<double>::max();

// --- [TYPES] ---------------------------------------------------------------------------

struct Load {
    float water;
    float snow;

    auto total() const -> float { return water + snow; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [GROWTH]

auto load_of(const effect_ground_weather& weather) -> Load {
    constexpr auto hour = 3600.0F;
    constexpr auto most_water = 0.6F;
    constexpr auto most_snow = 6.0F;
    const auto rained = weather.fall.rate * (1.0F - weather.fall.frozen) * weather.duration / hour;
    const auto fallen = weather.fall.rate * weather.fall.frozen * weather.duration / hour;
    return {.water = std::max(std::min(rained, most_water) - weather.drying * weather.since / hour, 0.0F), .snow = std::min(fallen, most_snow)};
}

auto reach_of(const effect_ground_cover& cover, const effect_ground_plant& plant, float load) -> float {
    constexpr auto stated_wind = 10.0F;
    constexpr auto strongest = 3.0F;
    const auto& wind = cover.weather.wind;
    const auto blown = std::hypot(wind.velocity.x, wind.velocity.y, wind.velocity.z) * (1.0F + strongest * wind.gustiness) / stated_wind;
    const auto bent = plant.flexibility * blown + std::max(std::abs(plant.lean.x), std::abs(plant.lean.y)) + plant.yielding * load;
    return plant.height.y * (1.0F + (1.0F + plant.droop) * bent) + std::max(plant.half_width, plant.head_width) * cover.widening;
}

auto grown(const effect_ground_cover_scene& scene, std::span<const effect_ground_plant> plants) -> effect_ground_cover_frame {
    constexpr auto covering_snow = 0.4F;
    constexpr auto covering_water = 0.3F;
    const auto& cover = scene.cover;
    const auto load = load_of(cover.weather);
    const auto total = std::max(cover.density * cover.area.x * cover.area.y, 1.0F);
    const auto patches = std::ceil(total / static_cast<float>(effect_ground_cover_group));
    const auto across = std::max(std::ceil(std::sqrt(patches * cover.area.x / cover.area.y)), 1.0F);
    const auto down = std::max(std::ceil(patches / across), 1.0F);
    const auto blades = std::clamp(std::round(total / (across * down)), 1.0F, static_cast<float>(effect_ground_cover_group));
    const auto aspect = cover.area.y * across / (cover.area.x * down);
    return {
        .clip = scene.clip,
        .cover = cover,
        .light = scene.light,
        .eye = scene.eye,
        .load = load.total(),
        .snowed = 1.0F - std::exp(-load.snow / covering_snow),
        .wet = std::min(load.water / covering_water, 1.0F),
        .moment = static_cast<float>(scene.time),
        .reach = std::ranges::fold_left(plants, 0.0F, [&](float held, const effect_ground_plant& plant) { return std::max(held, reach_of(cover, plant, load.total())); }),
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

auto plantable(const effect_ground_plant& plant) -> std::expected<void, scheduling_refusal> {
    constexpr double least = std::numeric_limits<float>::min();
    return within("plants.height.x", plant.height.x, least, unbounded)
        .and_then([&] { return within("plants.height.y", plant.height.y, plant.height.x, unbounded); })
        .and_then([&] { return within("plants.half_width", plant.half_width, least, unbounded); })
        .and_then([&] { return within("plants.head", plant.head, 0.0, 0.9); })
        .and_then([&] { return within("plants.share", plant.share, 0.0, unbounded); });
}

auto plantable(const effect_ground_cover_scene& scene, std::span<const effect_ground_plant> plants) -> std::expected<void, scheduling_refusal> {
    constexpr double least = std::numeric_limits<float>::min();
    constexpr auto most = double{effect_ground_cover_most_patches} * double{effect_ground_cover_group};
    const auto& cover = scene.cover;
    const auto shares = std::ranges::fold_left(plants, 0.0, [](double held, const effect_ground_plant& plant) static { return held + double{plant.share}; });
    return within("plant_count", scene.plant_count, 1.0, effect_ground_cover_most_plants)
        .and_then([&] { return within("cover.area.x", cover.area.x, least, unbounded); })
        .and_then([&] { return within("cover.area.y", cover.area.y, least, unbounded); })
        .and_then([&] { return within("cover.density", cover.density, 0.0, 0.9 * most / (double{cover.area.x} * double{cover.area.y})); })
        .and_then([&] { return within("cover.distance", cover.distance, least, std::numeric_limits<double>::infinity()); })
        .and_then([&] { return within("cover.weather.wind.roughness", cover.weather.wind.roughness, least, unbounded); })
        .and_then([&] { return within("cover.weather.snow.density", cover.weather.snow.density, 1.0, unbounded); })
        .and_then([&] { return within("time", scene.time, -unbounded, unbounded); })
        .and_then([&] {
            return std::ranges::fold_left(
                plants, std::expected<void, scheduling_refusal>{}, [](const auto& held, const effect_ground_plant& plant) static { return held.and_then([&] { return plantable(plant); }); });
        })
        .and_then([&] { return within("plants.share", shares, least, unbounded); });
}

// --- [PASSES]

auto planned(const effect_ground_cover_scene& scene, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto plants = listed(scene.plants, scene.plants != nullptr ? scene.plant_count : 0U);
    return plantable(scene, plants).transform([&] {
        constexpr auto patches_at_once = 8192U;
        constexpr auto far = 1.0F;
        Plan plan{request, effect_ground_cover_role_picture};
        const auto frame = grown(scene, plants);
        const auto kinds = by_running_share(plants);
        const auto supplied = [&](effect_ground_cover_role role) { return plan.supplied(role, plane(scheduling_format_any, request.width, request.height)); };
        const auto terrain = supplied(effect_ground_cover_role_terrain);
        const auto density = supplied(effect_ground_cover_role_density);
        const auto held_depth = supplied(effect_ground_cover_role_depth);
        const bool tested = held_depth != Resource::none;
        const auto depth = tested ? held_depth : plan.scratch(plane(scheduling_format_depth32_float, request.width, request.height));
        const auto picture = plan.result(effect_ground_cover_role_picture, plane(scheduling_format_any, request.width, request.height));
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
                {read(0U, terrain, scheduling_stage_object), read(0U, terrain, scheduling_stage_vertex), read(1U, density, scheduling_stage_vertex)},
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
