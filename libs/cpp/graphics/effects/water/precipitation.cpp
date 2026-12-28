#include "precipitation.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <numbers>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/imaging/analysis/pyramids.h"
#include "graphics/imaging/analysis/pyramids.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/weather.h"

namespace graphics::effects {

namespace {

using scheduling::as_role;
using scheduling::Handle;
using scheduling::listed;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Reads;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto unbounded = std::numeric_limits<double>::max();
constexpr auto gravity = 9.81F;
constexpr std::array<float, effect_precipitation_classes + 1U> class_edges{0.4F, 2.04F, 3.43F, 8.41F};
constexpr std::array<float, effect_precipitation_classes> class_middles{1.40F, 2.674F, 4.57F};

// --- [TYPES] ---------------------------------------------------------------------------

struct Drops {
    shading_weather_form form;
    std::uint32_t number;
    packed_float2 widths;
    float slope;
    float radius;
    float crowding;
    float speed;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DROPS]

auto drops_of(const effect_precipitation& weather, shading_weather_form form) -> std::vector<Drops> {
    const auto held = shading_weather_drops_of(weather.fall, form);
    const auto drawn = [&](std::size_t index) {
        const packed_float2 widths{class_edges[index] / held.slope, class_edges[index + 1U] / held.slope};
        const auto widest = form == shading_weather_form_snow ? shading_weather_flake_width(widths.y) : widths.y;
        return Drops{
            .form = form,
            .number = static_cast<std::uint32_t>(index),
            .widths = widths,
            .slope = held.slope,
            .radius = 0.5F * widest * weather.width,
            .crowding = weather.count * shading_weather_drop_count(held, widths.x, widths.y),
            .speed = weather.pace * shading_weather_fall_speed(form, class_middles[index] / held.slope)
        };
    };
    return std::views::indices(held.crowding > 0.0F ? class_middles.size() : 0UZ) | std::views::transform(drawn) | std::ranges::to<std::vector>();
}

auto settling_time(const effect_precipitation& weather) -> float {
    const auto form = weather.fall.frozen < 0.5F ? shading_weather_form_rain : shading_weather_form_snow;
    return weather.pace * shading_weather_mean_pace(form, shading_weather_drops_of(weather.fall, form)).speed / gravity;
}

// --- [SHEETS]

auto pixel_width(const metal_projection_parameters& lens, float distance) -> float {
    const auto width = static_cast<float>(std::max(lens.width, 1U));
    switch (lens.kind) {
    case metal_projection_code_rectilinear:
    case metal_projection_code_fitted:
    case metal_projection_code_cylindrical:
        return distance * lens.size.x / width;
    case metal_projection_code_orthographic:
        return lens.size.x / width;
    case metal_projection_code_equirectangular:
        return distance * 2.0F * std::numbers::pi_v<float> / width;
    case metal_projection_code_equidistant:
    case metal_projection_code_equisolid:
    case metal_projection_code_stereographic:
    case metal_projection_code_panini:
        return distance * lens.sweep / width;
    }
    __builtin_verbose_trap("precipitation", "a lens outside its enumeration");
}

auto population_of(const effect_precipitation_scene& scene, const Drops& drops, std::uint32_t doubling) -> effect_precipitation_population {
    constexpr auto occupancy = 0.5F;
    constexpr auto most_overlapping = 3.0F;
    constexpr auto slowest = 0.05F;
    const auto& weather = scene.weather;
    const auto start = weather.nearest * std::exp2(static_cast<float>(doubling));
    const auto pitch = start / static_cast<float>(weather.sheets);
    const auto& stands = std::span{scene.view.camera.view_to_world.rows}[3];
    const std::array eye{double{stands.x}, double{stands.y}, double{stands.z}};
    const auto wind = shading_weather_wind_at(weather.wind, stands.y + drops.speed * drops.speed / gravity);
    const auto fallen = std::max(drops.speed - wind.y, slowest);
    const packed_float2 slant{wind.x / fallen, wind.z / fallen};

    const auto defocus = [&](float distance) { return 0.5F * weather.aperture * std::abs(distance / weather.focus - 1.0F); };
    const auto radius = std::hypot(drops.radius, std::max(defocus(start), defocus(2.0F * start)), pixel_width(scene.view.camera.lens, 2.0F * start));
    const auto swung = drops.form == shading_weather_form_snow ? weather.sway : 0.0F;
    const auto crossed = std::hypot(scene.travel.x, scene.travel.z) + weather.wind.gustiness * std::hypot(wind.x, wind.z);
    const packed_float2 reach{
        2.0F * (radius + swung) + std::min(crossed * weather.shutter, weather.streak.longest), 2.0F * radius + std::min((fallen + std::abs(scene.travel.y)) * weather.shutter, weather.streak.longest)
    };
    const auto spread = drops.crowding * pitch;
    const auto kept = std::min(most_overlapping / std::max(spread * reach.x * reach.y, std::numeric_limits<float>::min()), 1.0F);
    const auto area = occupancy / std::max(spread * kept, std::numeric_limits<float>::min());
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
        .share = occupancy,
        .stands_for = 1.0F / kept,
        .form = drops.form,
        .key = mixed_word(mixed_word(weather.fall.seed) + 8U * doubling + 4U * std::uint32_t{drops.form} + drops.number)
    };
    const auto moved = [&](std::size_t axis, float speed) { return eye[axis] - double{speed} * scene.time; };
    const auto sheared = [&](std::size_t axis, float lean) { return eye[axis] + double{lean} * eye[1]; };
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

auto populations_of(const effect_precipitation_scene& scene) -> std::vector<effect_precipitation_population> {
    const auto& weather = scene.weather;
    const auto doublings = static_cast<std::uint32_t>(std::clamp(std::ceil(std::log2(weather.farthest / weather.nearest)), 1.0F, static_cast<float>(effect_precipitation_most_doublings)));
    auto drops = drops_of(weather, shading_weather_form_rain);
    drops.append_range(drops_of(weather, shading_weather_form_snow));
    return std::views::indices(doublings * drops.size())
           | std::views::transform([&](std::size_t index) { return population_of(scene, drops[index % drops.size()], static_cast<std::uint32_t>(index / drops.size())); })
           | std::ranges::to<std::vector>();
}

// --- [FRAME]

auto frame_of(const effect_precipitation_scene& scene, const scheduling_request& request, std::size_t populations) -> effect_precipitation_frame {
    const auto& weather = scene.weather;
    const auto& lens = scene.view.camera.lens;
    const bool whole = scene.part.z <= 0.0F || scene.part.w <= 0.0F;
    const packed_float2 size{whole ? static_cast<float>(lens.width) : scene.part.z, whole ? static_cast<float>(lens.height) : scene.part.w};
    const auto gain = std::exp2(weather.light);
    constexpr auto cycle = double{effect_precipitation_cycle};
    const auto seen = weather.count * weather.width * weather.width;
    return {
        .surroundings = scene.surroundings,
        .view = scene.view,
        .shelter = scene.shelter,
        .corner = {whole ? 0.0F : scene.part.x, whole ? 0.0F : scene.part.y},
        .pitch = {size.x / static_cast<float>(request.width), size.y / static_cast<float>(request.height)},
        .streak = weather.streak,
        .light = {gain * weather.tint.x, gain * weather.tint.y, gain * weather.tint.z},
        .width = weather.width,
        .sway = weather.sway,
        .ringing = weather.ringing,
        .nearest = weather.nearest,
        .farthest = weather.farthest,
        .shutter = weather.shutter,
        .aperture = weather.aperture,
        .inverse_focus = 1.0F / weather.focus,
        .carried = settling_time(weather),
        .mist = weather.fall.mist,
        .veil = seen * (shading_weather_extinction(weather.fall) - weather.fall.mist),
        .temperature = weather.fall.temperature,
        .moment = static_cast<float>(std::fmod(std::fmod(scene.time, cycle) + cycle, cycle)),
        .sheets = weather.sheets,
        .populations = static_cast<std::uint32_t>(populations),
        .lamps = scene.lamp_count,
        .encoding = scene.encoding,
        .frozen = weather.fall.frozen
    };
}

// --- [REFUSALS]

auto drawable(const effect_precipitation_scene& scene) -> std::expected<void, scheduling_refusal> {
    const auto& weather = scene.weather;
    constexpr double least = std::numeric_limits<float>::min();
    return within("weather.nearest", weather.nearest, least, unbounded)
        .and_then([&] { return within("weather.farthest", weather.farthest, weather.nearest, std::ldexp(double{weather.nearest}, effect_precipitation_most_doublings)); })
        .and_then([&] { return within("weather.sheets", weather.sheets, 1.0, effect_precipitation_most_sheets); })
        .and_then([&] { return within("weather.wind.roughness", weather.wind.roughness, least, unbounded); })
        .and_then([&] { return within("weather.wind.gust_length", weather.wind.gust_length, least, unbounded); })
        .and_then([&] { return within("weather.fall.frozen", weather.fall.frozen, 0.0, 1.0); })
        .and_then([&] { return within("weather.shutter", weather.shutter, 0.0, unbounded); })
        .and_then([&] { return within("weather.focus", weather.focus, least, std::numeric_limits<double>::infinity()); })
        .and_then([&] { return within("weather.streak.falloff", weather.streak.falloff, least, unbounded); })
        .and_then([&] { return within("time", scene.time, -unbounded, unbounded); })
        .and_then([&] { return within("lamp_count", scene.lamp_count, 0.0, effect_precipitation_most_lamps); });
}

// --- [PASSES]

auto gusts_over(Plan& plan, const effect_precipitation_scene& scene, const effect_precipitation_frame& frame, const scheduling_request& request) -> Resource {
    constexpr auto across = 32U;
    const auto& weather = scene.weather;
    const auto down = std::max(static_cast<std::uint32_t>(std::lround(static_cast<float>(across) * static_cast<float>(request.height) / static_cast<float>(request.width))), 2U);
    const auto depths = 2U * static_cast<std::uint32_t>(std::ceil(std::log2(weather.farthest / weather.nearest))) + 1U;
    const effect_precipitation_air air{
        .camera = scene.view.camera,
        .corner = frame.corner,
        .pitch = {frame.pitch.x * static_cast<float>(request.width) / static_cast<float>(across), frame.pitch.y * static_cast<float>(request.height) / static_cast<float>(down)},
        .wind = weather.wind,
        .time = static_cast<float>(scene.time),
        .nearest = weather.nearest,
        .curtains = weather.curtains
    };
    const scheduling_resource volume{.kind = scheduling_resource_kind_volume, .format = scheduling_format_rgba16_float, .extent = {across, down, depths}};
    const bool gusty = weather.wind.gustiness > 0.0F || weather.curtains > 0.0F;
    return gusty ? plan.run({.function = "effect_precipitation_gusts"}, as_role(effect_precipitation_role_gusts, volume), {.records = {Record{air}}}) : Resource::none;
}

auto planned(const effect_precipitation_scene& scene, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return drawable(scene).transform([&] {
        constexpr auto gathered_levels = 6U;
        Plan plan{request, effect_precipitation_role_picture};
        const auto populations = populations_of(scene);
        const auto frame = frame_of(scene, request, populations.size());
        const auto light = plane(scheduling_format_rgba16_float, request.width, request.height);
        const auto supplied = [&](effect_precipitation_role role) { return plan.supplied(role, plane(scheduling_format_any, request.width, request.height)); };
        const auto picture = supplied(effect_precipitation_role_scene);
        const auto around = supplied(effect_precipitation_role_surroundings);
        const std::vector<Handle> handles{{.record = 0U, .offset = offsetof(effect_precipitation_frame, surroundings) + offsetof(metal_environment, radiance), .texture = around}};

        const auto levels = static_cast<std::uint32_t>(std::bit_width(std::max(request.width, request.height)));
        const auto coarse = levels > gathered_levels ? levels - gathered_levels : 0U;
        const auto small = plane(scheduling_format_rgba16_float, pyramid_level_side(request.width, coarse + 1U), pyramid_level_side(request.height, coarse + 1U));
        const bool shown = plan.holds(effect_precipitation_role_scene);
        const auto seen = shown ? imaging::leveled(plan, picture, light, levels, {.reduction = pyramid_reduction_mean, .reading = pyramid_reading_picture, .restraint = 0.0F}) : Resource::none;
        const auto sent = shown ? plan.run({.function = "effect_precipitation_light", .weight = 4096.0F},
                                      std::array{as_role(effect_precipitation_role_refracted, small), as_role(effect_precipitation_role_diffused, small)},
                                      {.resources = {seen}, .records = {Record{frame}, Record{coarse}}, .handles = handles})
                                : std::vector{Resource::none, Resource::none};
        const auto gusts = gusts_over(plan, scene, frame, request);
        plan.run({.function = "effect_precipitation_drawn", .weight = static_cast<float>(populations.size() * scene.weather.sheets + 1UZ)},
            as_role(effect_precipitation_role_picture, plane(scheduling_format_any, request.width, request.height)),
            {.resources = {picture, supplied(effect_precipitation_role_depth), supplied(effect_precipitation_role_cover), supplied(effect_precipitation_role_shelter), seen, sent[0], sent[1], gusts},
                .records = {Record{frame}, Record{populations}, Record{listed(scene.lamps, scene.lamp_count)}},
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
