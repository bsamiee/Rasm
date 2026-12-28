#include "drops.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <numbers>

#include "data/outcomes/borrowed.hpp"
#include "graphics/effects/scene.hpp"
#include "graphics/effects/storm.hpp"
#include "graphics/scheduling/ordering.h"
#include "graphics/scheduling/ordering.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/weather.h"

namespace graphics::effects {

namespace {

using data::outcomes::borrowed;
using scheduling::as_role;
using scheduling::buffer;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::least_normal;
using scheduling::Plan;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [TYPES] ---------------------------------------------------------------------------

struct Pane {
    packed_float2 pull;
    packed_float2 blown;
    float received;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FORCES]

auto pane_of(const packed_float3& facing, const shading_weather_wind& wind, const shading_weather_precipitation& rain) -> Pane {
    constexpr auto sheltered_drag = 6.0e-5F;
    const auto level = std::hypot(facing.x, facing.z);
    const packed_float2 aside = level > 0.0F ? packed_float2{-facing.z / level, facing.x / level} : packed_float2{1.0F, 0.0F};
    const packed_float3 down = level > 0.0F ? packed_float3{facing.y * facing.x / level, -level, facing.y * facing.z / level} : packed_float3{0.0F, 0.0F, 1.0F};
    const auto& blowing = wind.velocity;
    const packed_float2 along{(blowing.x * aside.x) + (blowing.z * aside.y), (blowing.x * down.x) + (blowing.y * down.y) + (blowing.z * down.z)};
    const auto speed = std::hypot(along.x, along.y);
    const auto slant = shading_weather_slant(wind, rain, 2.0F).slant;
    return {
        .pull = {0.0F, gravity * level},
        .blown = {sheltered_drag * speed * along.x, sheltered_drag * speed * along.y},
        .received = std::max(facing.y - (slant.x * facing.x) - (slant.y * facing.z), 0.0F)
    };
}

auto frame_of(const effect_drops_scene& scene, const scheduling_request& request, bool wide) -> effect_drops_frame {
    constexpr auto finest = 0.0005F;
    constexpr auto friction = 60.0F;
    constexpr auto widest_cell = 0.02F;
    constexpr auto most_cells = 1024.0F;
    constexpr auto finest_texel = 0.0003F;
    constexpr auto most_texels = 2048.0F;
    constexpr auto micrometers = 1.0e6F;
    const auto& [facing, size, contact, retention, tension, viscosity, width, start, condensing, angle, capacity, seed] = scene.drops;
    const auto& part = scene.part;
    const auto spell = prevailing(lived(scene.storm, scene.time));
    auto rain = spell.fall;
    rain.rate *= 1.0F - rain.frozen;
    rain.frozen = 0.0F;

    const auto pane = pane_of(facing, spell.wind, rain);
    const auto stands = 0.5F * (contact.x + contact.y);
    const auto cosine = std::cos(stands);
    const auto sine = std::sin(stands);
    const auto shape = std::numbers::pi_v<float> * (2.0F + cosine) * (1.0F - cosine) * (1.0F - cosine) / (3.0F * sine * sine * sine);
    const auto held = 2.0F * retention * tension * std::max(std::cos(contact.x) - std::cos(contact.y), 0.0F) / water_density;
    const auto standing = std::min(std::sqrt(held / (shape * std::max(pane.pull.y, 0.01F))), 0.5F * widest_cell);
    const auto longest = std::max(size.x, size.y);
    const auto cell = std::max(std::clamp(4.0F * standing, 0.002F, widest_cell), longest / most_cells);

    const auto excess = width / shading_weather_drops_of(rain, shading_weather_form_rain).slope;
    const auto least = width * finest;
    const auto cubed = (least * least * least) + (3.0F * least * least * excess) + (6.0F * least * excess * excess) + (6.0F * excess * excess * excess);
    const auto volume = std::numbers::pi_v<float> / 6.0F * cubed;
    const auto struck = rain.rate / hour_of_millimeters * pane.received * size.x * size.y * scene.elapsed / volume;
    const auto moment = std::bit_cast<std::uint64_t>(scene.time);
    const auto step = mixed_word(seed ^ static_cast<std::uint32_t>(moment ^ (moment >> 32U)));
    const auto chance = static_cast<float>(step >> 8U) * 0x1p-24F;
    const packed_float4 whole{0.0F, 0.0F, 1.0F, 1.0F};
    const auto placed = part.z > 0.0F ? packed_float4{part.x / size.x, part.y / size.y, part.z / size.x, part.w / size.y} : whole;
    return {
        .size = size,
        .pull = pane.pull,
        .blown = pane.blown,
        .placed = placed,
        .seen = wide ? whole : placed,
        .shape = shape,
        .cosine = cosine,
        .sine = sine,
        .held = held,
        .drag = friction * 2.0F * viscosity / water_density,
        .capillary = viscosity / tension,
        .standing = standing,
        .finest = least,
        .mean_excess = excess,
        .start = start,
        .settled = (condensing - spell.drying) / hour_of_millimeters * scene.elapsed * micrometers,
        .dried = (spell.drying + std::max(-condensing, 0.0F)) / hour_of_millimeters * scene.elapsed,
        .elapsed = scene.elapsed,
        .cell = cell,
        .pixel = placed.z * size.x / static_cast<float>(request.width),
        .texel = std::max(finest_texel, longest / most_texels),
        .focal = 0.5F * size.x / std::tan(0.5F * angle),
        .across = static_cast<std::uint32_t>(std::ceil(size.x / cell)),
        .down = static_cast<std::uint32_t>(std::ceil(size.y / cell)),
        .held_drops = capacity,
        .arrivals = static_cast<std::uint32_t>(std::min(std::floor(struck + chance), static_cast<float>(effect_drops_most_arrivals))),
        .restarted = 0U,
        .strokes = scene.stroke_count,
        .key = step,
        .seed = seed,
        .encoding = scene.encoding
    };
}

// --- [REFUSALS]

auto drawable(const effect_drops_scene& scene) -> std::expected<void, scheduling_refusal> {
    const auto& drops = scene.drops;
    const auto& part = scene.part;
    return every(accepted(scene.storm),
        within("drops.size.x", drops.size.x, 0.001, 100.0),
        within("drops.size.y", drops.size.y, 0.001, 100.0),
        within("drops.contact.x", drops.contact.x, 0.05, 3.0),
        within("drops.contact.y", drops.contact.y, drops.contact.x, 3.0),
        within("drops.tension", drops.tension, least_normal, greatest_finite),
        within("drops.viscosity", drops.viscosity, least_normal, greatest_finite),
        within("drops.capacity", drops.capacity, 16U, effect_drops_most),
        within("drops.angle", drops.angle, least_normal, 3.0),
        within("part.x", part.x, 0.0, drops.size.x),
        within("part.y", part.y, 0.0, drops.size.y),
        within("part.z", part.z, part.w > 0.0F ? least_normal : 0.0, drops.size.x),
        within("part.w", part.w, part.z > 0.0F ? least_normal : 0.0, drops.size.y),
        within("elapsed", scene.elapsed, 0.0, 0.1),
        within("stroke_count", scene.stroke_count, 0U, effect_drops_most_strokes),
        within("time", scene.time, -greatest_finite, greatest_finite));
}

// --- [PASSES]

auto formed(Plan& plan, const effect_drops_scene& scene, effect_drops_frame frame) -> Resource {
    enum : std::uint32_t { drops_pair, film_pair };

    const auto items = frame.held_drops + effect_drops_most_arrivals;
    const auto strokes = Record{borrowed(scene.strokes, scene.stroke_count)};
    const auto each_drop = [](const char* function, std::uint32_t count) static { return scheduling_pass{.function = function, .grid = {count, 1U, 1U}, .cut = scheduling_axis_flags_x}; };
    const auto across_film = [&](float side) { return static_cast<std::uint32_t>(std::ceil(side / frame.texel)); };

    auto kept_drops = buffer(std::uint64_t{frame.held_drops} * sizeof(effect_drop));
    kept_drops.role = effect_drops_role_drops;
    auto kept_film = scheduling::plane(scheduling_format_rg16_float, across_film(frame.size.x), across_film(frame.size.y));
    kept_film.role = effect_drops_role_film;
    const auto drops = plan.kept(drops_pair, kept_drops);
    const auto film = plan.kept(film_pair, kept_film);
    const bool restarted = drops.previous == Resource::none || film.previous == Resource::none;
    frame.restarted = restarted ? 1U : 0U;
    const auto before = drops.previous == Resource::none ? plan.scratch(buffer(kept_drops.bytes, true)) : drops.previous;

    const auto moved = plan.run(
        each_drop("effect_drops_moved", items), std::array{buffer(std::uint64_t{items} * sizeof(effect_drop)), scheduling::pairs(items)}, {.resources = {before}, .records = {Record{frame}, strokes}});
    const auto cells = scheduling::indexed(plan, moved[1], {.capacity = items, .buckets = frame.across * frame.down});
    const auto stepped = [&] {
        const auto absorbers =
            plan.run(each_drop("effect_drops_met", items), buffer(std::uint64_t{items} * sizeof(std::uint32_t)), {.resources = {moved[0], cells.starts, cells.sorted}, .records = {Record{frame}}});
        const auto joined = plan.run(each_drop("effect_drops_joined", items),
            std::array{buffer(std::uint64_t{items} * sizeof(effect_drop)), scheduling::counts(items)},
            {.resources = {moved[0], absorbers, cells.starts, cells.sorted}, .records = {Record{frame}}});
        const auto sums = scheduling::summed(plan, joined[1], items);
        const auto places = scheduling::kept(plan, sums, items);
        plan.update(each_drop("effect_drops_packed", frame.held_drops), drops.next, {.resources = {joined[0], sums, places}, .records = {Record{items}}}, scheduling_access_written);
        plan.update({.function = "effect_drops_filmed", .grid = {kept_film.extent[0], kept_film.extent[1], 1U}, .cut = scheduling_axis_flags_all},
            film.next,
            {.resources = {film.previous, moved[0], cells.starts, cells.sorted}, .records = {Record{frame}, strokes}},
            scheduling_access_written);
        return film.next;
    };
    const auto left = restarted || scene.elapsed > 0.0F ? stepped() : film.previous;
    return plan.run({.function = "effect_drops_formed"},
        as_role(effect_drops_role_form, plan.picture(scheduling_format_rgba16_float)),
        {.resources = {left, moved[0], cells.starts, cells.sorted}, .records = {Record{frame}}});
}

auto planned(const effect_drops_scene& scene, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return drawable(scene).transform([&] {
        Plan plan{request, effect_drops_role_picture};
        const bool wide = plan.holds(effect_drops_role_whole);
        const auto frame = frame_of(scene, request, wide);
        const auto form = plan.holds(effect_drops_role_form) ? plan.supplied(effect_drops_role_form) : formed(plan, scene, frame);
        const auto picture = plan.supplied(effect_drops_role_scene);
        const auto light = wide ? plan.supplied(effect_drops_role_whole) : picture != Resource::none ? softened(plan, picture) : Resource::none;
        plan.output({.function = "effect_drops_drawn"}, as_role(effect_drops_role_picture, plan.picture(scheduling_format_any)), {.resources = {picture, light, form}, .records = {Record{frame}}});
        return plan;
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto effect_drops_plan(const effect_drops_scene* scene, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::effects::planned(*scene, *request); }, storage, size, refusal);
}
