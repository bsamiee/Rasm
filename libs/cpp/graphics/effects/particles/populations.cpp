#include "populations.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <numbers>
#include <ranges>

#include "graphics/scheduling/ordering.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/fields/scatter.h"
#include "graphics/shading/fields/visits.hpp"
#include "sprites.h"
#include "visits.hpp"

namespace graphics::effects {

namespace {

using scheduling::buffer;
using scheduling::chain_of;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::includes;
using scheduling::Plan;
using scheduling::Record;
using scheduling::storage;
using scheduling::within;
using scheduling::within_limits;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto strata(const metal_scatter_parameters& elements) -> std::uint32_t {
    const auto levels = std::min(elements.levels, std::uint32_t{metal_scatter_levels}) + (elements.flying != 0U ? 1U : 0U);
    return levels * std::clamp(elements.layers, 1U, std::uint32_t{metal_scatter_layers});
}

auto walked(const metal_population_parameters& population, float contact, float margin) {
    return [contact, margin, ends = shading::largest_elements(population.elements)](const metal_population_parameters& asked) {
        return visited(
            asked,
            ends,
            [&](const shading::Element_seen& element) { return shading::Element_reach{.radius = (contact * element.size) + margin, .swept = 0.0F}; },
            std::numeric_limits<float>::infinity());
    };
}

auto across(const population_emission& emission, float tile) -> Visits { return walked(emission.population, 0.0F, 0.5F * std::numbers::sqrt2_v<float> * tile)(emission.population); }

auto beside(const population_emission& emission) {
    return walked(emission.population, emission.contact, emission.clearance + (emission.contact * shading::largest_elements(emission.population.elements).widest()));
}

auto parted(const population_emission& emission) -> bool { return emission.clearance > 0.0F || emission.contact > 0.0F; }

auto walkable(const population_emission& emission) -> std::expected<void, scheduling_refusal> {
    constexpr auto budget = float{metal_population_budget};
    constexpr Population_controls controls{.elements = "emission.population.elements.spacing", .clusters = "emission.population.clusters.spacing", .members = "emission.population.clusters.gain"};
    const auto tile = double{emission.tile};
    const auto passes = [&](double times) { return across(emission, static_cast<float>(tile / times)).whole() <= budget; };
    const auto tiled = [&] {
        return passes(0x1p32) ? scheduling::within("emission.tile", tile, 0.0, tile / passing(passes)) : within_visits(emission.population, budget, controls, walked(emission.population, 0.0F, 0.0F));
    };
    const auto spaced = [&] { return parted(emission) ? within_visits(emission.population, budget, controls, beside(emission)) : std::expected<void, scheduling_refusal>{}; };
    return (passes(1.0) ? std::expected<void, scheduling_refusal>{} : tiled()).and_then(spaced);
}

auto accepted(const effect_population& asked, const scheduling_request& request, std::uint32_t deep) -> std::expected<void, scheduling_refusal> {
    constexpr auto most = std::numeric_limits<std::uint32_t>::max() - 1.0;
    constexpr double most_pictures = std::numeric_limits<std::uint64_t>::digits - effect_population_role_followed;
    const auto& emission = asked.emission;
    const bool emits = request.wanted == 0U || includes(request.wanted, effect_population_role_elements);
    return every(within_limits(asked, emission.tile, emission.clearance, emission.contact),
        within("emission.tiles", emission.tiles, 1.0, std::floor(std::sqrt(most / deep))),
        within("fields", chain_of(asked.fields).pictures, 0.0, most_pictures),
        within("capacity", asked.capacity, emits ? 1.0 : 0.0, most))
        .and_then([&] { return walkable(emission); });
}

auto planned(const effect_population& asked, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& [emission, capacity, _, fields] = asked;
    const auto deep = strata(emission.population.elements) + 1U;
    return accepted(asked, request, deep).transform([&] {
        Plan plan{request, effect_population_role_elements};
        const auto threads = emission.tiles * emission.tiles * deep;
        const auto chain = chain_of(fields);
        const scheduling::Reads driven{.records = {Record{emission}, Record{chain.bytes}}, .constants = {chain.form}, .handles = chain.handles(plan, effect_population_role_followed, 1U)};
        const auto over = [&](const char* function) {
            return scheduling_pass{
                .function = function, .grid = {emission.tiles, emission.tiles, deep}, .cut = scheduling_axis_flags_all, .weight = std::max(across(emission, emission.tile).whole(), 1.0F)
            };
        };

        // --- [PLACES]

        const auto content = scheduling::counts(threads);
        const auto counted = [&] {
            const auto counts = plan.result(effect_population_role_starts, content);
            plan.update(over("population_count"), counts, driven, scheduling_access_written);
            return scheduling::summed(plan, counts, threads);
        };
        const auto starts = plan.holds(effect_population_role_starts) ? plan.supplied(effect_population_role_starts, content) : counted();
        const auto draw = plan.result(effect_population_role_draw, buffer(sizeof(population_draw)));
        plan.add({.function = "population_drawn", .grid = {1U, 1U, 1U}},
            {storage(0U, draw, scheduling_access_written), storage(1U, starts, scheduling_access_read, std::uint64_t{threads} * sizeof(std::uint32_t))},
            {.records = {Record{capacity}}});

        // --- [ELEMENTS]

        const auto elements = plan.result(effect_population_role_elements, buffer(std::uint64_t{capacity} * sizeof(population_element)));
        plan.add(over("population_emit"), {storage(0U, elements, scheduling_access_written), storage(2U, draw, scheduling_access_read), storage(3U, starts, scheduling_access_read)}, driven);
        std::ranges::for_each(std::views::repeat(emission.population, parted(emission) ? 1 : 0), [&](const metal_population_parameters& population) {
            plan.add({.function = "population_part", .grid = {capacity, 1U, 1U}, .cut = scheduling_axis_flags_x, .weight = std::max(beside(emission)(population).whole(), 1.0F)},
                {storage(0U, elements, scheduling_access_updated), storage(2U, draw, scheduling_access_read)},
                driven);
        });
        return plan;
    });
}

// --- [LAYERS]

auto drawable(const effect_population_layer& layer, std::uint32_t width, std::uint32_t height) -> std::expected<void, scheduling_refusal> {
    const auto pixel = 1.0F / static_cast<float>(std::min(width, height));
    const auto& sprite = layer.sprite;
    const auto crowd = sprite.crowding > 0.0F && sprite.style.inverted == 0U ? 2.0F * sprite.crowding / (pixel * pixel) : std::numeric_limits<float>::infinity();
    const auto ends = shading::largest_elements(layer.population.elements);
    const auto reach = [&](const shading::Element_seen& element) { return shading::Element_reach{.radius = population_sprite_reach(sprite, element.size, element.scale, pixel), .swept = 0.0F}; };
    constexpr Population_controls controls{.elements = "population.elements.spacing", .clusters = "population.clusters.spacing", .members = "population.clusters.gain"};
    return within_visits(layer.population, float{population_most_painted}, controls, [&](const metal_population_parameters& asked) { return visited(asked, ends, reach, crowd); });
}

// --- [SPRITES]

auto planned(const effect_population_sprites& sprites, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return every(within("capacity", sprites.capacity, 1.0, 0x1p28), within("drawn.colors", sprites.drawn.colors, 1.0, greatest_finite)).transform([&] {
        const auto capacity = std::uint64_t{sprites.capacity};
        Plan plan{request, effect_population_sprites_role_sprites};
        const std::array written{
            plan.result(effect_population_sprites_role_sprites, buffer(capacity * sizeof(effect_sprite))), plan.result(effect_population_sprites_role_count, buffer(sizeof(std::uint32_t)))
        };
        plan.update({.function = "population_sprites", .grid = {sprites.capacity, 1U, 1U}, .cut = scheduling_axis_flags_x},
            written,
            {.resources =
                    {plan.required(effect_population_sprites_role_draw, buffer(sizeof(population_draw))),
                        plan.required(effect_population_sprites_role_elements, buffer(capacity * sizeof(population_element))),
                        plan.required(effect_population_sprites_role_colors, scheduling::standing_whole(scheduling::plane(scheduling_format_any, 0U, 0U)))},
                .records = {Record{sprites}}},
            scheduling_access_written);
        return plan;
    });
}

}

// --- [INTERFACE]

extern "C" auto effect_population_plan(const effect_population* population, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*population, *request); }, storage, size, refusal);
}

extern "C" auto effect_population_layer_fits(const effect_population_layer* layer, std::uint32_t width, std::uint32_t height, scheduling_refusal* refusal) noexcept -> bool {
    return scheduling::answered(scheduling::sized({.width = width, .height = height}).and_then([&] { return drawable(*layer, width, height); }), refusal);
}

extern "C" auto effect_population_sprites_plan(const effect_population_sprites* sprites, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept
    -> std::size_t {
    return scheduling::stated([&] { return planned(*sprites, *request); }, storage, size, refusal);
}

}
