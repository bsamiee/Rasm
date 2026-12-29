#include "precipitation.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/parameters/vectors.h"
#include "graphics/effects/seen_scene.hxx"
#include "graphics/effects/storm.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/camera.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/weather.h"

namespace graphics::effects {

namespace {

using data::outcomes::borrowed;
using scheduling::as_role;
using scheduling::every;
using scheduling::everywhere;
using scheduling::Handle;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Reach;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;
using scheduling::within_limits;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array class_edges{0.4F, 2.04F, 3.43F, 8.41F};
constexpr std::array class_middles{1.40F, 2.674F, 4.57F};

// --- [TYPES] ---------------------------------------------------------------------------

struct Falling {
    std::uint32_t number;
    float share;
    effect_precipitation_kind kind;
    shading_weather_drops drops;
};

struct Sheets {
    effect_precipitation_frame frame;
    std::vector<effect_precipitation_population> populations;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SHEETS]

auto population_of(const effect_precipitation_scene& scene, const shading_camera_pose& camera, const Falling& falling, std::uint32_t number, std::uint32_t doubling)
    -> effect_precipitation_population {
    constexpr auto occupancy = 0.5F;
    constexpr auto most_overlapping = 3.0F;
    constexpr auto least = std::numeric_limits<float>::min();
    const auto& look = scene.look;
    const auto& [index, share, kind, drops] = falling;
    const auto& spell = std::span{scene.storm.spells}[index];
    const packed_float2 widths{class_edges[number] / drops.slope, class_edges[number + 1U] / drops.slope};
    const auto half_width = 0.5F * look.width * effect_precipitation_width(kind, widths.y);
    const auto melted = class_middles[number] / drops.slope;
    const auto form = kind == effect_precipitation_kind_drop ? shading_weather_form_rain : shading_weather_form_snow;
    const auto pace = kind == effect_precipitation_kind_graupel ? 1.5F * std::pow(1000.0F * effect_precipitation_width(kind, melted), 0.37F) : shading_weather_fall_speed(form, melted);
    const auto speed = look.pace * pace;
    const auto start = look.nearest * std::exp2(static_cast<float>(doubling));
    const auto pitch = start / static_cast<float>(look.sheets);
    const packed_float4 stands = camera.view_to_world.rows[3];
    const std::array eye{double{stands.x}, double{stands.y}, double{stands.z}};
    const auto wind = shading_weather_wind_at(spell.wind, stands.y + (speed * speed / shading_standard_gravity));
    const auto fallen = shading_weather_descent(speed, wind.y);
    const packed_float2 slant{wind.x / fallen, wind.z / fallen};

    const auto defocus = [&](float distance) { return 0.5F * look.aperture * std::abs((distance / look.focus) - 1.0F); };
    const auto& lens = camera.lens;
    const auto pixel = (lens.kind == shading_camera_projection_orthographic ? 1.0F : 2.0F * start) * lens.size.x / static_cast<float>(std::max(lens.width, 1U));
    const auto radius = std::hypot(half_width, std::max(defocus(start), defocus(2.0F * start)), pixel);
    const auto swung = kind == effect_precipitation_kind_flake ? look.sway : 0.0F;
    const auto crossed = std::hypot(scene.travel.x, scene.travel.z) + (spell.wind.gustiness * std::hypot(wind.x, wind.z));
    const packed_float2 reach{
        (2.0F * (radius + swung)) + std::min(crossed * look.shutter, look.streak.longest), (2.0F * radius) + std::min((fallen + std::abs(scene.travel.y)) * look.shutter, look.streak.longest)
    };
    const auto spread = shading_weather_drop_count(drops, widths.x, widths.y) * pitch;
    const auto kept = std::min(most_overlapping / std::max(spread * reach.x * reach.y, least), 1.0F);
    const auto area = occupancy / std::max(spread * kept, least);
    const packed_float2 cell{std::sqrt(area * reach.x / reach.y), std::sqrt(area * reach.y / reach.x)};
    const auto side = std::sqrt(area);

    constexpr auto classes = std::bit_ceil(std::uint32_t{class_middles.size()});
    constexpr auto kinds = std::bit_ceil(1U + std::uint32_t{effect_precipitation_kind_graupel});
    effect_precipitation_population population{
        .cells = {},
        .place = {},
        .velocity = {.x = wind.x - scene.travel.x, .y = -fallen - scene.travel.y, .z = wind.z - scene.travel.z},
        .slant = slant,
        .cell = cell,
        .side = side,
        .start = start,
        .pitch = pitch,
        .widths = widths,
        .slope = drops.slope,
        .share = occupancy * share,
        .stands_for = 1.0F / kept,
        .temperature = spell.fall.temperature,
        .kind = kind,
        .key = shading_mixed_word(shading_mixed_word(spell.fall.seed + index) + ((kinds * doubling + std::uint32_t{kind}) * classes) + number)
    };
    const auto moved = [&](std::size_t axis, float rate) { return eye[axis] - (double{rate} * scene.time); };
    const auto sheared = [&](std::size_t axis, float lean) { return eye[axis] + (double{lean} * eye[1]); };
    const auto height = moved(1U, -fallen);
    const std::array positions{
        std::array{sheared(2U, slant.y), height, moved(0U, wind.x)}, std::array{moved(0U, wind.x), moved(2U, wind.z), height}, std::array{sheared(0U, slant.x), height, moved(2U, wind.z)}
    };
    const std::array sizes{std::array{cell.x, cell.y, pitch}, std::array{side, side, pitch}, std::array{cell.x, cell.y, pitch}};
    const auto axes = std::views::zip(positions | std::views::join, sizes | std::views::join, population.cells | std::views::join, population.place | std::views::join);
    std::ranges::for_each(axes, [](auto axis) static {
        auto& [distance, extent, coordinate, at] = axis;
        const auto units = distance / double{extent};
        const auto whole = std::floor(units);
        coordinate = static_cast<std::int32_t>(static_cast<std::int64_t>(std::fmod(whole, 0x1p32)));
        at = static_cast<float>(units - whole);
    });
    return population;
}

// --- [FRAME]

auto frame_of(const effect_precipitation_scene& scene, const Storm& storm, const Seen_scene& seen, std::uint32_t doublings) -> Sheets {
    const auto& look = scene.look;
    const auto& fall = storm.spells.back().fall;
    const auto form = fall.frozen < 0.5F ? shading_weather_form_rain : shading_weather_form_snow;
    const auto overlap = std::views::indices(1U + std::uint32_t{storm.wind.share < 1.0F}) | std::views::transform([&](std::uint32_t offset) {
        return std::pair{static_cast<std::uint32_t>(storm.spells.size()) - 1U - offset, offset == 0U ? storm.wind.share : 1.0F - storm.wind.share};
    });
    const auto populations_of = [&](auto each) {
        const auto [index, share] = each;
        const auto& spell = storm.spells[index];
        const auto rain = shading_weather_drops_of(spell.fall, shading_weather_form_rain);
        const auto snow = shading_weather_drops_of(spell.fall, shading_weather_form_snow);
        const auto falling = [&](effect_precipitation_kind kind, shading_weather_drops drops, float fraction) {
            drops.crowding *= look.count * fraction;
            return Falling{.number = index, .share = share, .kind = kind, .drops = drops};
        };
        const std::array kinds{
            falling(effect_precipitation_kind_drop, rain, 1.0F), falling(effect_precipitation_kind_flake, snow, 1.0F - look.rimed), falling(effect_precipitation_kind_graupel, snow, look.rimed)
        };
        constexpr auto count = std::uint32_t{kinds.size()};
        const auto sheets = [&, kinds](std::uint32_t entry) {
            const auto& kind = kinds[entry % count];
            return std::views::indices(kind.drops.crowding > 0.0F ? std::uint32_t{class_middles.size()} : 0U)
                   | std::views::transform([&, kind, doubling = entry / count](std::uint32_t size) { return population_of(scene, seen.whole.camera, kind, size, doubling); });
        };
        return std::views::indices(std::max(doublings, 1U) * count) | std::views::transform(sheets) | std::views::join;
    };
    auto populations = overlap | std::views::transform(populations_of) | std::views::join | std::ranges::to<std::vector>();
    const auto mean = [&](auto value) { return std::ranges::fold_left(overlap, 0.0F, [&](float held, auto each) { return held + (each.second * value(storm.spells[each.first].fall)); }); };
    const effect_precipitation_frame frame{
        .surroundings = scene.surroundings,
        .look = look,
        .view = seen.view,
        .whole = seen.whole,
        .shelter = scene.shelter,
        .seen = seen.seen,
        .lamp_count = static_cast<std::uint32_t>(borrowed(scene.lamps, scene.lamp_count).size()),
        .encoding = scene.encoding,
        .wind = storm.wind,
        .carried = look.pace * shading_weather_mean_pace(form, shading_weather_drops_of(fall, form)).speed / shading_standard_gravity,
        .mist = mean([](const shading_weather_precipitation& each) static { return each.mist; }),
        .veil = look.count * look.width * look.width * mean([](const shading_weather_precipitation& each) static { return shading_weather_extinction(each) - each.mist; }),
        .frozen = fall.frozen,
        .moment = wrapped(scene.time, effect_precipitation_cycle),
        .populations = static_cast<std::uint32_t>(populations.size())
    };
    return {.frame = frame, .populations = std::move(populations)};
}

// --- [REFUSALS]

auto drawable(const effect_precipitation_scene& scene) -> std::expected<void, scheduling_refusal> {
    const auto& look = scene.look;
    return every(accepted(scene.storm),
        accepted(scene.view),
        within_limits(scene, look.nearest, look.sheets, look.rimed, look.shutter, look.focus, look.streak.falloff, look.flash.share, look.flash.moment, look.flash.decay, scene.time),
        within("look.farthest", look.farthest, look.nearest, std::ldexp(double{look.nearest}, effect_precipitation_most_doublings)),
        within("lamp_count", scene.lamp_count, 0U, effect_precipitation_most_lamps));
}

// --- [PASSES]

auto planned(const effect_precipitation_scene& scene, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return drawable(scene).transform([&] {
        constexpr auto across = 32U;
        const auto& look = scene.look;
        const auto doublings = static_cast<std::uint32_t>(std::ceil(std::log2(look.farthest / look.nearest)));
        Plan plan{request, effect_precipitation_role_picture};
        const auto seen =
            seen_scene(plan, scene.view, scene.whole, request, {.scene = effect_precipitation_role_scene, .depth = effect_precipitation_role_depth, .whole = effect_precipitation_role_whole}, true);
        const auto& camera = seen.whole.camera;
        const auto [frame, populations] = frame_of(scene, Storm::at(scene.storm, scene.time), seen, doublings);
        const std::vector<Handle> handles{
            {.record = 0U,
                .offset = offsetof(effect_precipitation_frame, surroundings) + offsetof(shading_light_environment, radiance),
                .texture = given_whole(plan, effect_precipitation_role_surroundings)}
        };

        const auto down = std::max(static_cast<std::uint32_t>(std::lround(static_cast<float>(across) * static_cast<float>(camera.lens.height) / static_cast<float>(camera.lens.width))), 2U);
        const auto coarse = plane(scheduling_format_rgba16_float, across, down);
        const auto sent = seen.light != Resource::none
                              ? plan.run({.function = "effect_precipitation_light", .weight = static_cast<float>(effect_precipitation_most_sources * effect_precipitation_most_sources)},
                                    std::array{coarse, coarse},
                                    {.resources = {seen.light}, .records = {Record{frame}}, .handles = handles})
                              : std::vector{Resource::none, Resource::none};
        const auto depths = (2U * doublings) + 1U;
        const scheduling_resource volume{.kind = scheduling_resource_kind_volume, .format = scheduling_format_rgba16_float, .extent = {across, down, depths}};
        const bool gusty = !populations.empty() && look.width > 0.0F && std::max({frame.wind.before.gustiness, frame.wind.wind.gustiness, look.curtains}) > 0.0F;
        const auto gusts = gusty ? plan.run({.function = "effect_precipitation_gusts"}, volume, {.records = {Record{frame}}}) : Resource::none;
        plan.output({.function = "effect_precipitation_drawn", .weight = static_cast<float>((populations.size() * look.sheets) + 1UZ)},
            as_role(effect_precipitation_role_picture, plan.picture(scheduling_format_any)),
            {.resources =
                    {seen.picture,
                        seen.depth,
                        plan.supplied(effect_precipitation_role_cover),
                        given_whole(plan, effect_precipitation_role_shelter),
                        seen.light,
                        sent[0],
                        sent[1],
                        gusts,
                        plan.supplied(effect_precipitation_role_crystal, {.kind = scheduling_resource_kind_volume})},
                .records = {Record{frame}, scheduling::listed(populations, effect_precipitation_population{}), scheduling::listed(borrowed(scene.lamps, scene.lamp_count), shading_light{})},
                .handles = handles,
                .reach = {Reach{}, Reach{}, Reach{}, Reach{}, everywhere}});
        return plan;
    });
}

}

// --- [INTERFACE]

SCHEDULING_PLAN(effect_precipitation, effect_precipitation_scene, scene)

}
