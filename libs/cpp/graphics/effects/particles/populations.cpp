#include "populations.h"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <numbers>
#include <ranges>
#include <utility>
#include <vector>

#include "graphics/scheduling/ordering.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/fields/scatter.h"
#include "graphics/shading/fields/visits.hxx"
#include "visits.hxx"

namespace graphics::effects {

namespace {

using scheduling::buffer;
using scheduling::chain_of;
using scheduling::every;
using scheduling::includes;
using scheduling::Plan;
using scheduling::Record;
using scheduling::Resource;
using scheduling::storage;
using scheduling::within;
using scheduling::within_limits;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto strata(const shading_scatter_settings& elements) -> std::uint32_t {
    const auto levels = std::min(elements.levels, std::uint32_t{shading_scatter_levels}) + (elements.flying != 0U ? 1U : 0U);
    return levels * std::clamp(elements.layers, 1U, std::uint32_t{shading_scatter_layers});
}

auto walked(const effect_population_scatter& population, float contact, float margin) {
    return [contact, margin, ends = shading::largest_elements(population.elements)](const effect_population_scatter& asked) {
        return visited(
            asked,
            ends,
            [&](const shading::Element_seen& element) { return shading::Element_reach{.radius = (contact * element.size) + margin, .swept = 0.0F}; },
            std::numeric_limits<float>::infinity());
    };
}

auto across(const effect_population_emission& emission, float tile) -> Visits { return walked(emission.population, 0.0F, 0.5F * std::numbers::sqrt2_v<float> * tile)(emission.population); }

auto beside(const effect_population_emission& emission) {
    return walked(emission.population, emission.contact, emission.clearance + (emission.contact * shading::largest_elements(emission.population.elements).widest()));
}

auto parted(const effect_population_emission& emission) -> bool { return emission.clearance > 0.0F || emission.contact > 0.0F; }

auto walkable(const effect_population_emission& emission) -> std::expected<void, scheduling_refusal> {
    constexpr auto budget = float{effect_population_budget};
    constexpr Population_controls controls{.elements = "emission.population.elements.spacing", .clusters = "emission.population.clusters.spacing", .members = "emission.population.clusters.gain"};
    const auto tile = double{emission.tile};
    const auto passes = [&](double times) { return across(emission, static_cast<float>(tile / times)).whole() <= budget; };
    const auto tiled = [&] {
        return passes(0x1p32) ? scheduling::within("emission.tile", tile, 0.0, tile / shading::passing(passes))
                              : within_visits(emission.population, budget, controls, walked(emission.population, 0.0F, 0.0F));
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
        within("emission.capacity", emission.capacity, emits ? 1.0 : 0.0, most))
        .and_then([&] { return walkable(emission); });
}

auto planned(const effect_population& asked, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& [emission, fields] = asked;
    const auto deep = strata(emission.population.elements) + 1U;
    return accepted(asked, request, deep).transform([&] {
        Plan plan{request, effect_population_role_elements};
        const auto threads = emission.tiles * emission.tiles * deep;
        const auto content = scheduling::counts(threads);
        const auto chain = chain_of(fields);
        const auto handles = chain.handles(plan, effect_population_role_followed, 1U);
        const auto driven = [&](std::vector<Resource> resources) {
            return scheduling::Reads{.resources = std::move(resources), .records = {Record{emission}, Record{chain.bytes}}, .constants = {chain.form}, .handles = handles};
        };
        const auto over = [&](const char* function) {
            return scheduling_pass{
                .function = function, .grid = {emission.tiles, emission.tiles, deep}, .cut = scheduling_axis_flags_all, .weight = std::max(across(emission, emission.tile).whole(), 1.0F)
            };
        };

        // --- [PLACES]

        const auto counted = [&] {
            const auto counts = plan.result(effect_population_role_starts, content);
            plan.update(over("population_count"), counts, driven({}), scheduling_access_written);
            return scheduling::summed(plan, counts, threads);
        };
        const auto starts = plan.holds(effect_population_role_starts) ? plan.supplied(effect_population_role_starts, content) : counted();
        const auto count = plan.result(effect_population_role_count, buffer(sizeof(std::uint32_t)));
        plan.add({.function = "population_found", .grid = {1U, 1U, 1U}},
            {storage(0U, count, scheduling_access_written), storage(1U, starts, scheduling_access_read, std::uint64_t{threads} * sizeof(std::uint32_t))});

        // --- [ELEMENTS]

        const auto elements = plan.result(effect_population_role_elements, buffer(std::uint64_t{emission.capacity} * sizeof(effect_population_element)));
        plan.update(over("population_emit"), elements, driven({starts}), scheduling_access_written);
        std::ranges::for_each(std::views::repeat(emission.population, parted(emission) ? 1 : 0), [&](const effect_population_scatter& population) {
            plan.update({.function = "population_part", .grid = {emission.capacity, 1U, 1U}, .cut = scheduling_axis_flags_x, .weight = std::max(beside(emission)(population).whole(), 1.0F)},
                elements,
                driven({count}));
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
    const auto reach = [&](const shading::Element_seen& element) {
        return shading::Element_reach{.radius = effect_population_sprite_reach(sprite, element.size, element.scale, pixel), .swept = 0.0F};
    };
    constexpr Population_controls controls{.elements = "population.elements.spacing", .clusters = "population.clusters.spacing", .members = "population.clusters.gain"};
    return within_visits(layer.population, float{effect_population_most_painted}, controls, [&](const effect_population_scatter& asked) { return visited(asked, ends, reach, crowd); });
}

}

// --- [INTERFACE]

extern "C" auto effect_population_plan(const effect_population* population, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*population, *request); }, storage, size, refusal);
}

extern "C" auto effect_population_layer_fits(const effect_population_layer* layer, std::uint32_t width, std::uint32_t height, scheduling_refusal* refusal) noexcept -> bool {
    return scheduling::answered(scheduling::sized({.width = width, .height = height}).and_then([&] { return drawable(*layer, width, height); }), refusal);
}

}
