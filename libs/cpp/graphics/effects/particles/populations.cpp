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
#include "sprites.h"

namespace graphics::effects {

namespace {

using scheduling::buffer;
using scheduling::chain_of;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::includes;
using scheduling::least_normal;
using scheduling::Plan;
using scheduling::Record;
using scheduling::storage;
using scheduling::within;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto strata(const metal_scatter_parameters& elements) -> std::uint32_t {
    const auto levels = std::min(elements.levels, std::uint32_t{metal_scatter_levels}) + (elements.flying != 0U ? 1U : 0U);
    return levels * std::clamp(elements.layers, 1U, std::uint32_t{metal_scatter_layers});
}

auto places(const metal_population_parameters& population, float reach, float margin) -> float {
    metal_population_reach reached{.levels = {}, .margin = margin, .crowd = std::numeric_limits<float>::infinity()};
    std::ranges::fill(reached.levels, reach);
    const auto [elements, clusters, members] = metal_population_visited(population, reached);
    const auto visited = elements + clusters + members;
    return std::isfinite(visited) ? std::clamp(visited, 1.0F, float{metal_population_budget}) : float{metal_population_budget};
}

auto accepted(const effect_population& asked, const scheduling_request& request, std::uint32_t deep) -> std::expected<void, scheduling_refusal> {
    constexpr auto most = std::numeric_limits<std::uint32_t>::max() - 1.0;
    constexpr double most_pictures = std::numeric_limits<std::uint64_t>::digits - effect_population_role_followed;
    const auto& emission = asked.emission;
    const bool emits = request.wanted == 0U || includes(request.wanted, effect_population_role_elements);
    return every(within("emission.tile", double{emission.tile}, least_normal, greatest_finite),
        within("emission.tiles", emission.tiles, 1.0, std::floor(std::sqrt(most / deep))),
        within("emission.clearance", double{emission.clearance}, 0.0, greatest_finite),
        within("emission.contact", double{emission.contact}, 0.0, 1.0),
        within("fields", chain_of(asked.fields).pictures, 0.0, most_pictures),
        within("capacity", asked.capacity, emits ? 1.0 : 0.0, most));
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
                .function = function,
                .grid = {emission.tiles, emission.tiles, deep},
                .cut = scheduling_axis_flags_all,
                .weight = places(emission.population, 0.0F, 0.5F * std::numbers::sqrt2_v<float> * emission.tile)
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
        const auto& sizes = emission.population.elements;
        const auto parts = emission.clearance > 0.0F || emission.contact > 0.0F;
        const auto farthest = emission.contact * metal_scatter_end(sizes.size, sizes.size_spread, sizes.variation.x, 1.0F);
        std::ranges::for_each(std::views::repeat(farthest, parts ? 1 : 0), [&](float reach) {
            plan.add({.function = "population_part", .grid = {capacity, 1U, 1U}, .cut = scheduling_axis_flags_x, .weight = places(emission.population, reach, emission.clearance + reach)},
                {storage(0U, elements, scheduling_access_updated), storage(2U, draw, scheduling_access_read)},
                driven);
        });
        return plan;
    });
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
                        plan.required(effect_population_sprites_role_colors, scheduling::plane(scheduling_format_any, 0U, 0U))},
                .records = {Record{sprites}}},
            scheduling_access_written);
        return plan;
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto effect_population_plan(const effect_population* population, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::effects::planned(*population, *request); }, storage, size, refusal);
}

extern "C" auto effect_population_sprites_plan(const effect_population_sprites* sprites, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept
    -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::effects::planned(*sprites, *request); }, storage, size, refusal);
}
