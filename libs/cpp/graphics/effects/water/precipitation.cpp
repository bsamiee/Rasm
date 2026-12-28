#include "precipitation.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <ranges>
#include <span>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "graphics/effects/scene.hpp"
#include "graphics/effects/storm.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/weather.h"

namespace graphics::effects {

namespace {

using data::outcomes::borrowed;
using scheduling::as_role;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::Handle;
using scheduling::least_normal;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::unlimited;
using scheduling::within;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array class_edges{0.4F, 2.04F, 3.43F, 8.41F};
constexpr std::array class_middles{1.40F, 2.674F, 4.57F};
constexpr std::array kinds{effect_precipitation_kind_drop, effect_precipitation_kind_flake, effect_precipitation_kind_graupel};

// --- [TYPES] ---------------------------------------------------------------------------

struct Drops {
    effect_precipitation_kind kind;
    std::uint32_t number;
    packed_float2 widths;
    float slope;
    float radius;
    float crowding;
    float speed;
};

struct Falling {
    shading_weather_spell spell;
    std::uint32_t number;
    float share;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DROPS]

auto speed_of(effect_precipitation_kind kind, float melted) -> float {
    const auto millimeters = 1000.0F * effect_precipitation_width(kind, melted);
    return kind == effect_precipitation_kind_graupel ? 1.5F * std::pow(millimeters, 0.37F)
                                                     : shading_weather_fall_speed(kind == effect_precipitation_kind_drop ? shading_weather_form_rain : shading_weather_form_snow, melted);
}

auto drops_of(const effect_precipitation& look, const shading_weather_precipitation& fall, effect_precipitation_kind kind) -> std::vector<Drops> {
    const auto held = shading_weather_drops_of(fall, kind == effect_precipitation_kind_drop ? shading_weather_form_rain : shading_weather_form_snow);
    const auto share = kind == effect_precipitation_kind_drop ? 1.0F : kind == effect_precipitation_kind_graupel ? look.rimed : 1.0F - look.rimed;
    const auto drawn = [&](std::size_t index) {
        const packed_float2 widths{class_edges[index] / held.slope, class_edges[index + 1U] / held.slope};
        return Drops{
            .kind = kind,
            .number = static_cast<std::uint32_t>(index),
            .widths = widths,
            .slope = held.slope,
            .radius = 0.5F * look.width * effect_precipitation_width(kind, widths.y),
            .crowding = share * look.count * shading_weather_drop_count(held, widths.x, widths.y),
            .speed = look.pace * speed_of(kind, class_middles[index] / held.slope)
        };
    };
    return std::views::indices(share * held.crowding > 0.0F ? class_middles.size() : 0UZ) | std::views::transform(drawn) | std::ranges::to<std::vector>();
}

auto overlapping(std::span<const shading_weather_spell> spells) -> std::vector<Falling> {
    const auto share = wind_of(spells).share;
    const auto last = static_cast<std::uint32_t>(spells.size() - 1U);
    const Falling now{.spell = spells.back(), .number = last, .share = share};
    return share < 1.0F ? std::vector{now, Falling{.spell = spells[last - 1U], .number = last - 1U, .share = 1.0F - share}} : std::vector{now};
}

// --- [SHEETS]

auto pixel_width(const shading_camera_lens& lens, float distance) -> float {
    const auto width = static_cast<float>(std::max(lens.width, 1U));
    return (lens.kind == shading_camera_projection_orthographic ? 1.0F : distance) * lens.size.x / width;
}

auto population_of(const effect_precipitation_scene& scene, const shading_camera_pose& camera, const Falling& falling, const Drops& drops, std::uint32_t doubling) -> effect_precipitation_population {
    constexpr auto occupancy = 0.5F;
    constexpr auto most_overlapping = 3.0F;
    constexpr auto slowest = 0.05F;
    constexpr auto least = std::numeric_limits<float>::min();
    const auto& look = scene.look;
    const auto start = look.nearest * std::exp2(static_cast<float>(doubling));
    const auto pitch = start / static_cast<float>(look.sheets);
    const packed_float4 stands = camera.view_to_world.rows[3];
    const std::array eye{double{stands.x}, double{stands.y}, double{stands.z}};
    const auto wind = shading_weather_wind_at(falling.spell.wind, stands.y + (drops.speed * drops.speed / gravity));
    const auto fallen = std::max(drops.speed - wind.y, slowest);
    const packed_float2 slant{wind.x / fallen, wind.z / fallen};

    const auto defocus = [&](float distance) { return 0.5F * look.aperture * std::abs((distance / look.focus) - 1.0F); };
    const auto radius = std::hypot(drops.radius, std::max(defocus(start), defocus(2.0F * start)), pixel_width(camera.lens, 2.0F * start));
    const auto swung = drops.kind == effect_precipitation_kind_flake ? look.sway : 0.0F;
    const auto crossed = std::hypot(scene.travel.x, scene.travel.z) + (falling.spell.wind.gustiness * std::hypot(wind.x, wind.z));
    const packed_float2 reach{
        (2.0F * (radius + swung)) + std::min(crossed * look.shutter, look.streak.longest), (2.0F * radius) + std::min((fallen + std::abs(scene.travel.y)) * look.shutter, look.streak.longest)
    };
    const auto spread = drops.crowding * pitch;
    const auto kept = std::min(most_overlapping / std::max(spread * reach.x * reach.y, least), 1.0F);
    const auto area = occupancy / std::max(spread * kept, least);
    const packed_float2 cell{std::sqrt(area * reach.x / reach.y), std::sqrt(area * reach.y / reach.x)};
    const auto side = std::sqrt(area);

    effect_precipitation_population population{
        .cells = {},
        .place = {},
        .velocity = {wind.x - scene.travel.x, -fallen - scene.travel.y, wind.z - scene.travel.z},
        .slant = slant,
        .cell = cell,
        .side = side,
        .start = start,
        .pitch = pitch,
        .widths = drops.widths,
        .slope = drops.slope,
        .share = occupancy * falling.share,
        .stands_for = 1.0F / kept,
        .temperature = falling.spell.fall.temperature,
        .kind = drops.kind,
        .key = mixed_word(mixed_word(falling.spell.fall.seed + falling.number) + (16U * doubling) + (4U * std::uint32_t{drops.kind}) + drops.number)
    };
    const auto moved = [&](std::size_t axis, float speed) { return eye[axis] - (double{speed} * scene.time); };
    const auto sheared = [&](std::size_t axis, float lean) { return eye[axis] + (double{lean} * eye[1]); };
    const auto height = moved(1U, -fallen);
    const std::array positions{
        std::array{sheared(2U, slant.y), height, moved(0U, wind.x)}, std::array{moved(0U, wind.x), moved(2U, wind.z), height}, std::array{sheared(0U, slant.x), height, moved(2U, wind.z)}
    };
    const std::array sizes{std::array{cell.x, cell.y, pitch}, std::array{side, side, pitch}, std::array{cell.x, cell.y, pitch}};
    std::ranges::for_each(std::views::indices(positions.size() * eye.size()), [&](std::size_t index) {
        const auto face = index / eye.size();
        const auto axis = index % eye.size();
        const auto cells = positions[face][axis] / double{sizes[face][axis]};
        std::span{std::span{population.cells}[face]}[axis] = static_cast<std::int32_t>(static_cast<std::int64_t>(std::fmod(std::floor(cells), 0x1p32)));
        std::span{std::span{population.place}[face]}[axis] = static_cast<float>(cells - std::floor(cells));
    });
    return population;
}

auto populations_of(const effect_precipitation_scene& scene, const shading_camera_pose& camera, std::span<const shading_weather_spell> spells) -> std::vector<effect_precipitation_population> {
    const auto& look = scene.look;
    const auto doublings = static_cast<std::uint32_t>(std::clamp(std::ceil(std::log2(look.farthest / look.nearest)), 1.0F, static_cast<float>(effect_precipitation_most_doublings)));
    std::vector<effect_precipitation_population> populations{};
    std::ranges::for_each(overlapping(spells), [&](const Falling& falling) {
        const auto drops = kinds | std::views::transform([&](effect_precipitation_kind kind) { return drops_of(look, falling.spell.fall, kind); }) | std::views::join | std::ranges::to<std::vector>();
        populations.append_range(std::views::indices(doublings * drops.size()) | std::views::transform([&](std::size_t index) {
            return population_of(scene, camera, falling, drops[index % drops.size()], static_cast<std::uint32_t>(index / drops.size()));
        }));
    });
    return populations;
}

// --- [FRAME]

auto frame_of(const effect_precipitation_scene& scene, std::span<const shading_weather_spell> spells, const Seen_scene& seen, std::size_t populations) -> effect_precipitation_frame {
    const auto& look = scene.look;
    const auto& fall = spells.back().fall;
    const auto form = fall.frozen < 0.5F ? shading_weather_form_rain : shading_weather_form_snow;
    const auto over = overlapping(spells);
    const auto mean = [&](auto value) { return std::ranges::fold_left(over, 0.0F, [&](float held, const Falling& each) { return held + (each.share * value(each.spell.fall)); }); };
    const auto gain = std::exp2(look.light);
    return {
        .surroundings = scene.surroundings,
        .view = seen.view,
        .seen = seen.seen,
        .shelter = scene.shelter,
        .placed = placed_in(seen.whole.camera.lens, seen.view.camera.lens),
        .streak = look.streak,
        .light = {gain * look.tint.x, gain * look.tint.y, gain * look.tint.z},
        .width = look.width,
        .sway = look.sway,
        .ringing = look.ringing,
        .nearest = look.nearest,
        .farthest = look.farthest,
        .shutter = look.shutter,
        .aperture = look.aperture,
        .inverse_focus = 1.0F / look.focus,
        .carried = look.pace * shading_weather_mean_pace(form, shading_weather_drops_of(fall, form)).speed / gravity,
        .mist = mean([](const shading_weather_precipitation& each) static { return each.mist; }),
        .veil = look.count * look.width * look.width * mean([](const shading_weather_precipitation& each) static { return shading_weather_extinction(each) - each.mist; }),
        .frozen = fall.frozen,
        .moment = wrapped(scene.time, effect_precipitation_cycle),
        .sheets = look.sheets,
        .populations = static_cast<std::uint32_t>(populations),
        .lamps = scene.lamp_count,
        .encoding = scene.encoding
    };
}

// --- [REFUSALS]

auto drawable(const effect_precipitation_scene& scene) -> std::expected<void, scheduling_refusal> {
    const auto& look = scene.look;
    return every(accepted(scene.storm),
        accepted(scene.view),
        within("look.nearest", look.nearest, least_normal, greatest_finite),
        within("look.farthest", look.farthest, look.nearest, std::ldexp(double{look.nearest}, effect_precipitation_most_doublings)),
        within("look.sheets", look.sheets, 1U, effect_precipitation_most_sheets),
        within("look.rimed", look.rimed, 0.0, 1.0),
        within("look.shutter", look.shutter, 0.0, greatest_finite),
        within("look.focus", look.focus, least_normal, unlimited),
        within("look.streak.falloff", look.streak.falloff, least_normal, greatest_finite),
        within("time", scene.time, -greatest_finite, greatest_finite),
        within("lamp_count", scene.lamp_count, 0U, effect_precipitation_most_lamps));
}

// --- [PASSES]

auto planned(const effect_precipitation_scene& scene, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return drawable(scene).transform([&] {
        constexpr auto across = 32U;
        const auto& look = scene.look;
        const auto spells = lived(scene.storm, scene.time);
        const auto wind = wind_of(spells);
        Plan plan{request, effect_precipitation_role_picture};
        const auto seen =
            seen_scene(plan, scene.view, scene.whole, request, {.scene = effect_precipitation_role_scene, .depth = effect_precipitation_role_depth, .whole = effect_precipitation_role_whole}, true);
        const auto& camera = seen.whole.camera;
        const auto populations = populations_of(scene, camera, spells);
        const auto frame = frame_of(scene, spells, seen, populations.size());
        const std::vector<Handle> handles{
            {.record = 0U, .offset = offsetof(effect_precipitation_frame, surroundings) + offsetof(metal_environment, radiance), .texture = plan.supplied(effect_precipitation_role_surroundings)}
        };

        const auto down = std::max(static_cast<std::uint32_t>(std::lround(static_cast<float>(across) * static_cast<float>(camera.lens.height) / static_cast<float>(camera.lens.width))), 2U);
        const auto coarse = plane(scheduling_format_rgba16_float, across, down);
        const auto sent = seen.light != Resource::none ? plan.run({.function = "effect_precipitation_light", .weight = 4096.0F},
                                                             std::array{coarse, coarse},
                                                             {.resources = {seen.light}, .records = {Record{frame}, Record{seen.whole}}, .handles = handles})
                                                       : std::vector{Resource::none, Resource::none};
        const auto depths = (2U * static_cast<std::uint32_t>(std::ceil(std::log2(look.farthest / look.nearest)))) + 1U;
        const scheduling_resource volume{.kind = scheduling_resource_kind_volume, .format = scheduling_format_rgba16_float, .extent = {across, down, depths}};
        const effect_precipitation_air air{.camera = camera, .wind = wind, .nearest = look.nearest, .curtains = look.curtains};
        const bool gusty = std::max({wind.before.gustiness, wind.wind.gustiness, look.curtains}) > 0.0F;
        const auto gusts = gusty ? plan.run({.function = "effect_precipitation_gusts"}, volume, {.records = {Record{air}}}) : Resource::none;
        plan.output({.function = "effect_precipitation_drawn", .weight = static_cast<float>((populations.size() * look.sheets) + 1UZ)},
            as_role(effect_precipitation_role_picture, plan.picture(scheduling_format_any)),
            {.resources = {seen.picture, seen.depth, plan.supplied(effect_precipitation_role_cover), plan.supplied(effect_precipitation_role_shelter), seen.light, sent[0], sent[1], gusts},
                .records = {Record{frame}, Record{populations}, Record{borrowed(scene.lamps, scene.lamp_count)}},
                .handles = handles});
        return plan;
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto effect_precipitation_plan(const effect_precipitation_scene* scene, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept
    -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::effects::planned(*scene, *request); }, storage, size, refusal);
}
