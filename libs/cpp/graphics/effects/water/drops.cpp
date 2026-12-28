#include "drops.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <numbers>
#include <span>
#include <vector>

#include "graphics/imaging/analysis/pyramids.h"
#include "graphics/imaging/analysis/pyramids.hpp"
#include "graphics/scheduling/ordering.h"
#include "graphics/scheduling/ordering.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/weather.h"

namespace graphics::effects {

namespace {

using scheduling::as_role;
using scheduling::buffer;
using scheduling::listed;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

constexpr auto unbounded = std::numeric_limits<double>::max();
constexpr auto density = 998.0F;
constexpr auto gravity = 9.81F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Pane {
    packed_float2 pull;
    packed_float2 blown;
    float received;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FORCES]

auto pane_of(const effect_drops& drops) -> Pane {
    constexpr auto sheltered_drag = 6.0e-5F;
    const auto& facing = drops.facing;
    const auto level = std::hypot(facing.x, facing.z);
    const packed_float2 aside = level > 0.0F ? packed_float2{-facing.z / level, facing.x / level} : packed_float2{1.0F, 0.0F};
    const packed_float3 down = level > 0.0F ? packed_float3{facing.y * facing.x / level, -level, facing.y * facing.z / level} : packed_float3{0.0F, 0.0F, 1.0F};
    const auto& wind = drops.wind.velocity;
    const packed_float2 along{wind.x * aside.x + wind.z * aside.y, wind.x * down.x + wind.y * down.y + wind.z * down.z};
    const auto speed = std::hypot(along.x, along.y);
    const auto slant = shading_weather_slant(drops.wind, drops.fall, 2.0F).slant;
    return {
        .pull = {0.0F, gravity * level}, .blown = {sheltered_drag * speed * along.x, sheltered_drag * speed * along.y}, .received = std::max(facing.y - slant.x * facing.x - slant.y * facing.z, 0.0F)
    };
}

auto frame_of(const effect_drops_scene& scene, const scheduling_request& request) -> effect_drops_frame {
    constexpr auto hour = 3.6e6F;
    constexpr auto finest = 0.0005F;
    constexpr auto friction = 60.0F;
    constexpr auto widest_cell = 0.02F;
    constexpr auto micrometers = 1.0e6F;
    const auto& drops = scene.drops;
    const auto pane = pane_of(drops);
    const auto stands = 0.5F * (drops.contact.x + drops.contact.y);
    const auto cosine = std::cos(stands);
    const auto sine = std::sin(stands);
    const auto shape = std::numbers::pi_v<float> * (2.0F + cosine) * (1.0F - cosine) * (1.0F - cosine) / (3.0F * sine * sine * sine);
    const auto held = 2.0F * drops.retention * drops.tension * std::max(std::cos(drops.contact.x) - std::cos(drops.contact.y), 0.0F);
    const auto pulled = std::hypot(pane.pull.x, pane.pull.y);
    const auto standing = std::min(std::sqrt(held / (density * shape * std::max(pulled, 0.01F))), 0.5F * widest_cell);
    const auto cell = std::clamp(4.0F * standing, 0.002F, widest_cell);

    const auto law = shading_weather_drops_of({drops.fall.rate, 0.0F, drops.fall.temperature, 0.0F, drops.fall.seed}, shading_weather_form_rain);
    const auto excess = drops.width / law.slope;
    const auto least = drops.width * finest;
    const auto cubed = least * least * least + 3.0F * least * least * excess + 6.0F * least * excess * excess + 6.0F * excess * excess * excess;
    const auto volume = std::numbers::pi_v<float> / 6.0F * cubed;
    const auto struck = drops.fall.rate * (1.0F - drops.fall.frozen) / hour * pane.received * drops.size.x * drops.size.y * scene.elapsed / volume;
    const auto step = mixed_word(drops.seed ^ static_cast<std::uint32_t>(std::bit_cast<std::uint64_t>(scene.time) ^ (std::bit_cast<std::uint64_t>(scene.time) >> 32U)));
    const auto chance = static_cast<float>(step >> 8U) * 0x1p-24F;
    return {
        .size = drops.size,
        .pull = pane.pull,
        .blown = pane.blown,
        .shape = shape,
        .cosine = cosine,
        .sine = sine,
        .held = held,
        .drag = friction * 2.0F * drops.viscosity,
        .capillary = drops.viscosity / drops.tension,
        .standing = standing,
        .finest = least,
        .mean_excess = excess,
        .start = drops.start,
        .settled = (drops.condensing - drops.drying) / hour * scene.elapsed * micrometers,
        .dried = drops.drying / hour * scene.elapsed,
        .elapsed = scene.elapsed,
        .cell = cell,
        .pixel = drops.size.x / static_cast<float>(request.width),
        .focal = 0.5F * static_cast<float>(request.width) / std::tan(0.5F * drops.angle),
        .across = static_cast<std::uint32_t>(std::ceil(drops.size.x / cell)),
        .down = static_cast<std::uint32_t>(std::ceil(drops.size.y / cell)),
        .held_drops = drops.capacity,
        .arrivals = static_cast<std::uint32_t>(std::min(std::floor(struck + chance), static_cast<float>(effect_drops_most_arrivals))),
        .restarted = 0U,
        .strokes = scene.stroke_count,
        .key = step,
        .seed = drops.seed,
        .encoding = scene.encoding
    };
}

// --- [REFUSALS]

auto drawable(const effect_drops_scene& scene) -> std::expected<void, scheduling_refusal> {
    constexpr auto most_cells = 1024.0;
    constexpr double least = std::numeric_limits<float>::min();
    const auto& drops = scene.drops;
    return within("drops.size.x", drops.size.x, 0.001, most_cells * 0.002)
        .and_then([&] { return within("drops.size.y", drops.size.y, 0.001, most_cells * 0.002); })
        .and_then([&] { return within("drops.contact.x", drops.contact.x, 0.05, 3.0); })
        .and_then([&] { return within("drops.contact.y", drops.contact.y, drops.contact.x, 3.0); })
        .and_then([&] { return within("drops.tension", drops.tension, least, unbounded); })
        .and_then([&] { return within("drops.viscosity", drops.viscosity, least, unbounded); })
        .and_then([&] { return within("drops.capacity", drops.capacity, 16.0, effect_drops_most); })
        .and_then([&] { return within("drops.angle", drops.angle, least, 3.0); })
        .and_then([&] { return within("drops.wind.roughness", drops.wind.roughness, least, unbounded); })
        .and_then([&] { return within("elapsed", scene.elapsed, 0.0, 0.1); })
        .and_then([&] { return within("stroke_count", scene.stroke_count, 0.0, effect_drops_most_strokes); })
        .and_then([&] { return within("time", scene.time, -unbounded, unbounded); });
}

// --- [PASSES]

auto planned(const effect_drops_scene& scene, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return drawable(scene).transform([&] {
        enum : std::uint32_t { drops_pair, film_pair };

        Plan plan{request, effect_drops_role_picture};
        auto frame = frame_of(scene, request);
        const auto items = frame.held_drops + effect_drops_most_arrivals;
        const auto buckets = frame.across * frame.down;
        const auto strokes = Record{listed(scene.strokes, scene.stroke_count)};
        const auto each_drop = [](const char* function, std::uint32_t count) { return scheduling_pass{.function = function, .grid = {count, 1U, 1U}, .cut = scheduling_axis_flags_x}; };

        auto kept_drops = buffer(std::uint64_t{frame.held_drops} * sizeof(effect_drop));
        kept_drops.role = effect_drops_role_drops;
        auto kept_film = plane(scheduling_format_rg16_float, request.width, request.height);
        kept_film.role = effect_drops_role_film;
        const auto drops = plan.kept(drops_pair, kept_drops);
        const auto film = plan.kept(film_pair, kept_film);
        frame.restarted = drops.previous == Resource::none ? 1U : 0U;
        const auto before = drops.previous == Resource::none ? plan.scratch(buffer(kept_drops.bytes, true)) : drops.previous;

        const auto moved = plan.run(each_drop("effect_drops_moved", items),
            std::array{buffer(std::uint64_t{items} * sizeof(effect_drop)), scheduling::pairs(items)},
            {.resources = {before}, .records = {Record{frame}, strokes}});
        const auto cells = scheduling::indexed(plan, moved[1], {.capacity = items, .buckets = buckets});
        const auto absorbers =
            plan.run(each_drop("effect_drops_met", items), buffer(std::uint64_t{items} * sizeof(std::uint32_t)), {.resources = {moved[0], cells.starts, cells.sorted}, .records = {Record{frame}}});
        const auto joined = plan.run(each_drop("effect_drops_joined", items),
            std::array{buffer(std::uint64_t{items} * sizeof(effect_drop)), scheduling::counts(items)},
            {.resources = {moved[0], absorbers, cells.starts, cells.sorted}, .records = {Record{frame}}});
        const auto sums = scheduling::summed(plan, joined[1], items);
        const auto places = scheduling::kept(plan, sums, items);
        plan.update(each_drop("effect_drops_packed", frame.held_drops), drops.next, {.resources = {joined[0], sums, places}, .records = {Record{items}}}, scheduling_access_written);

        const scheduling_pass each_pixel{.grid = {request.width, request.height, 1U}, .cut = scheduling_axis_flags_all};
        auto filming = each_pixel;
        filming.function = "effect_drops_filmed";
        plan.update(filming, film.next, {.resources = {film.previous, moved[0], cells.starts, cells.sorted}, .records = {Record{frame}, strokes}}, scheduling_access_written);
        const auto light = plane(scheduling_format_rgba16_float, request.width, request.height);
        const auto form =
            plan.run({.function = "effect_drops_formed"}, as_role(effect_drops_role_form, light), {.resources = {film.next, moved[0], cells.starts, cells.sorted}, .records = {Record{frame}}});

        const auto picture = plan.supplied(effect_drops_role_scene, plane(scheduling_format_any, request.width, request.height));
        const auto levels = static_cast<std::uint32_t>(std::bit_width(std::max(request.width, request.height)));
        const bool seen = picture != Resource::none;
        const auto softened = seen ? imaging::leveled(plan, picture, light, levels, {.reduction = pyramid_reduction_mean, .reading = pyramid_reading_picture, .restraint = 0.0F}) : Resource::none;
        plan.run({.function = "effect_drops_drawn"},
            as_role(effect_drops_role_picture, plane(scheduling_format_any, request.width, request.height)),
            {.resources = {softened, form}, .records = {Record{frame}}});
        return plan;
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto effect_drops_plan(const effect_drops_scene* scene, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::effects::planned(*scene, *request); }, storage, size, refusal);
}
