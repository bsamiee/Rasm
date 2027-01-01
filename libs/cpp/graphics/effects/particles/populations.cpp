#include "populations.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <numbers>
#include <optional>
#include <ranges>
#include <span>
#include <utility>

#include "data/outcomes/borrowed.hxx"
#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/effects/effect.h"
#include "graphics/effects/effect.hxx"
#include "graphics/imaging/records.hxx"
#include "graphics/scheduling/ordering.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/fields/scatter.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/fields/visits.hxx"
#include "graphics/vector/drawings.h"

#include "visits.hxx"

namespace graphics::effects {

namespace {

using scheduling::buffer;
using scheduling::every;
using scheduling::Plan;
using scheduling::Record;
using scheduling::Resource;
using scheduling::storage;
using scheduling::within;
using scheduling::within_limits;

// --- [TYPES] ---------------------------------------------------------------------------

struct Population_costs {
    float tile;
    std::optional<float> neighbors;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [EMISSION]

auto costs(const effect_population_emission& emission) -> std::expected<Population_costs, scheduling_refusal> {
    constexpr auto budget = float{effect_population_budget};
    constexpr Population_controls controls{.elements = "emission.population.elements.spacing", .clusters = "emission.population.clusters.spacing", .members = "emission.population.clusters.gain"};
    const auto& population = emission.population;
    const auto ends = shading::largest_elements(population.elements);
    const auto walked = [&](float contact, float margin) {
        return [&, contact, margin](const effect_population_scatter& asked) {
            const auto reach = [&](const shading::Element_seen& element) { return shading::Element_reach{.radius = (contact * element.size) + margin, .swept = 0.0F}; };
            return visited(asked, ends, reach, std::numeric_limits<float>::infinity());
        };
    };
    const auto tile = double{emission.tile};
    const auto across = [&](double times) { return walked(0.0F, 0.5F * std::numbers::sqrt2_v<float> * static_cast<float>(tile / times))(population).whole(); };
    const auto tiled = [&] {
        const auto passes = [&](double times) { return across(times) <= budget; };
        return passes(0x1p32) ? within("emission.tile", tile, 0.0, tile / shading::passing(passes)) : within_visits(population, budget, controls, walked(0.0F, 0.0F));
    };
    const auto count = across(1.0);
    return (count <= budget ? std::expected<void, scheduling_refusal>{} : tiled()).and_then([&] {
        const auto beside = walked(emission.contact, emission.clearance + (emission.contact * ends.widest()));
        const auto neighbors = emission.clearance > 0.0F || emission.contact > 0.0F ? std::optional{std::max(beside(population).whole(), 1.0F)} : std::nullopt;
        return (neighbors.value_or(0.0F) <= budget ? std::expected<void, scheduling_refusal>{} : within_visits(population, budget, controls, beside)).transform([&] {
            return Population_costs{.tile = std::max(count, 1.0F), .neighbors = neighbors};
        });
    });
}

auto planned(const effect_population& asked, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    constexpr auto most = std::numeric_limits<std::uint32_t>::max() - 1.0;
    const auto& [emission, fields, marks] = asked;
    const auto deep = shading::Strata{emission.population.elements}.count() + 1U;
    const auto chain = scheduling::fields_of(fields);
    Plan plan{request, effect_population_role_elements};
    const bool emits = plan.wants(effect_population_role_elements) || plan.wants(effect_population_role_marks);
    const auto accepted = every(within_limits(asked, emission.tile, emission.clearance, emission.contact),
        within("emission.tiles", emission.tiles, 1.0, std::floor(std::sqrt(most / deep))),
        chain.fits(effect_population_role_followed),
        within("emission.capacity", emission.capacity, emits ? 1.0 : 0.0, most));
    return accepted.and_then([&] { return costs(emission); }).transform([&](const Population_costs& weights) {
        const auto threads = emission.tiles * emission.tiles * deep;
        const auto content = scheduling::counts(threads);
        const bool followed = chain.header.steps > 0U;
        auto driven = followed ? chain.reads(plan, effect_population_role_followed, {.records = {Record{emission}}}) : scheduling::Reads{.records = {Record{emission}, Record{chain}}};
        const auto [count_sites, emit_sites, part_sites] =
            followed ? std::array{"population_count", "population_emit", "population_part"} : std::array{"population_count_plain", "population_emit_plain", "population_part_plain"};
        const auto over = [&](const char* function) {
            return scheduling_pass{.function = function, .grid = {emission.tiles, emission.tiles, deep}, .cut = scheduling_axis_flags_all, .weight = weights.tile};
        };

        const auto counted = [&] {
            const auto counts = plan.run(over(count_sites), content, driven);
            return scheduling::summed(plan, counts, threads, Resource::none, scheduling::as_role(effect_population_role_starts, content));
        };
        const auto starts = plan.holds(effect_population_role_starts) ? plan.required(effect_population_role_starts, content) : counted();
        const auto count = plan.result(effect_population_role_count, buffer<std::uint32_t>());
        plan.add({.function = "population_found", .grid = {1U, 1U, 1U}},
            {storage(0U, count, scheduling_access_written), storage(1U, starts, scheduling_access_read, std::uint64_t{threads} * sizeof(std::uint32_t))});

        const auto elements = plan.result(effect_population_role_elements, buffer<effect_population_element>(emission.capacity));
        driven.resources = {starts};
        plan.update(over(emit_sites), elements, driven, scheduling_access_written);
        std::ranges::for_each(weights.neighbors, [&](float cost) {
            driven.resources = {count};
            plan.update({.function = part_sites, .grid = {emission.capacity, 1U, 1U}, .cut = scheduling_axis_flags_x, .weight = cost}, elements, driven);
        });

        const auto image = [&](effect_population_role role) { return plan.supplied(role, scheduling::plane(scheduling_format_any, 0U, 0U)); };
        plan.output({.function = "population_marks", .grid = {emission.capacity, 1U, 1U}, .cut = scheduling_axis_flags_x},
            scheduling::as_role(effect_population_role_marks, buffer<vector_placement>(emission.capacity)),
            {.resources =
                    {elements, count, image(effect_population_role_density), image(effect_population_role_directions), image(effect_population_role_outline), image(effect_population_role_lines)},
                .records = {Record{emission.within}, Record{marks}}});
        return std::move(plan);
    });
}

}

SCHEDULING_PLAN(effect_population, effect_population, population)

// --- [LAYERS]

namespace {

auto drawable(const effect_population_layer& layer, float pixel, const Population_controls& controls) -> std::expected<void, scheduling_refusal> {
    const auto& sprite = layer.sprite;
    const auto crowd = sprite.crowding > 0.0F && sprite.style.inverted == 0U ? 2.0F * sprite.crowding / (pixel * pixel) : std::numeric_limits<float>::infinity();
    const auto reach = [&](const graphics::shading::Element_seen& element) {
        return graphics::shading::Element_reach{.radius = effect_population_sprite_reach(sprite, element.size, element.scale, pixel), .swept = 0.0F};
    };
    return within("sprite.radius", sprite.radius, sprite.program.count != 0U ? scheduling::least_normal : 0.0, scheduling::greatest_finite).and_then([&] {
        return within_visits(
            layer.population, float{effect_population_most_painted}, controls, [&, ends = graphics::shading::largest_elements(layer.population.elements)](const effect_population_scatter& asked) {
                return visited(asked, ends, reach, crowd);
            });
    });
}

auto outlined(const effect_population_layer_scene& scene) -> std::expected<std::span<const std::byte>, scheduling_refusal> {
    const auto bytes = data::outcomes::borrowed(static_cast<const std::byte*>(scene.outline), scene.outline_size);
    const auto& program = scene.layer.sprite.program;
    const imaging::Steps<field_limit_instructions> steps{bytes, program.count};
    const auto complete = [](std::span<const std::byte> body, std::uint32_t row) static {
        return within("outline.stride", body.size(), sizeof(field_instruction), std::numeric_limits<std::uint32_t>::max(), row).and_then([&] {
            return within("outline.stride", body.size() % sizeof(parameter_step), 0U, 0U, row);
        });
    };
    return every(within("layer.sprite.program.count", program.count, 0U, steps.starts().size() - 1UZ),
        within("layer.sprite.program.depth", program.depth, 0U, field_limit_stack_depth),
        within("outline_size", scene.outline_size, steps.starts().back(), steps.starts().back()))
        .and_then([&] { return scheduling::each_row(steps.bodies(), complete); })
        .transform([&] { return bytes; });
}

auto planned(const effect_population_layer_scene& scene, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    constexpr Population_controls controls{.elements = "layer.population.elements.spacing", .clusters = "layer.population.clusters.spacing", .members = "layer.population.clusters.gain"};
    Canvas<effect_population_layer_role_picture, effect_population_layer_role_scene, effect_population_layer_role_followed> canvas{.canvas = scene.canvas, .request = request};
    const auto& sprite = scene.layer.sprite;
    auto asked = canvas.with_tables(scene.layer,
        {{.role = effect_population_layer_role_sites, .offset = offsetof(effect_population_layer, population.elements.sites)},
            {.role = effect_population_layer_role_stream, .offset = offsetof(effect_population_layer, population.elements.stream)},
            {.role = effect_population_layer_role_cluster_sites, .offset = offsetof(effect_population_layer, population.clusters.sites)},
            {.role = effect_population_layer_role_cluster_stream, .offset = offsetof(effect_population_layer, population.clusters.stream)}});
    asked.sprite.crowding = canvas.follows(offsetof(effect_population_layer, population.elements.density)) ? 0.0F : sprite.crowding;
    return canvas.fits(sprite.colors + 1UZ)
        .and_then([&] { return drawable(asked, effect_pixel_share(canvas.extent(), packed_float2{1.0F, 1.0F}), controls); })
        .and_then([&] { return outlined(scene); })
        .transform([&](std::span<const std::byte> outline) {
            return canvas.drawn(effect_backing_clear,
                "effect_population_layer",
                "effect_population_layer_varied",
                behind(asked, outline),
                static_cast<float>(shading::Strata{scene.layer.population.elements}.count()));
        });
}

}

extern "C" auto effect_population_layer_fits(const effect_population_layer* layer, packed_float2 extent, packed_float2 texel, scheduling_refusal* refusal) noexcept -> bool {
    return scheduling::answered(extent, texel, refusal, [&] {
        return drawable(*layer, effect_pixel_share(extent, texel), {.elements = "population.elements.spacing", .clusters = "population.clusters.spacing", .members = "population.clusters.gain"});
    });
}

extern "C" auto effect_population_layer_reach(const effect_population_layer* layer, std::uint32_t width, std::uint32_t height) noexcept -> float {
    const auto& [elements, clusters, shape] = layer->population;
    const auto side = static_cast<float>(std::max(1U, std::min(width, height)));
    const auto size = graphics::shading::largest_elements(elements).widest();
    const auto sprite = [&](float scale) { return effect_population_sprite_reach(layer->sprite, size * scale, scale, 1.0F / side); };
    const auto margin = std::max(sprite(0.0F), sprite(1.0F)) + graphics::shading::strayed(elements);
    const auto probe = [](const shading_scatter_settings& field) static {
        return std::max(graphics::shading::strayed(field), field.attraction != 0.0F && field.attractor != 0.0F ? field.spacing : 0.0F);
    };
    const auto window = [&](const shading_scatter_settings& field, float radius) {
        const shading::Strata strata{field};
        const auto depth = static_cast<float>(strata.levels + strata.flying) - 1.0F;
        return std::numbers::sqrt2_v<float> * (radius + (shading::jitter_of(field) * field.spacing * std::exp2(depth))) + probe(field);
    };
    const auto grouped = [&] {
        const auto rim = shape.knots > 0.0F && shape.knot_count > 0U ? 1.0F + shape.knot_radius : 1.0F;
        const auto radius = rim * graphics::shading::largest_elements(clusters).widest();
        return std::max(window(clusters, margin + radius + graphics::shading::strayed(clusters)), margin + (2.0F * radius) + probe(elements));
    };
    const auto reach = [&] { return std::max(window(elements, margin), graphics::shading::stands(clusters) ? grouped() : 0.0F); };
    return graphics::shading::stands(elements) ? std::ceil(side * reach()) + 1.0F : 0.0F;
}

SCHEDULING_PLAN(effect_population_layer, effect_population_layer_scene, scene)

// --- [SITES]

namespace {

auto planned(const effect_population_relaxation& relaxation, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return every(scheduling::sized(request), within_limits(relaxation, relaxation.rounds, relaxation.reach, relaxation.step)).transform([&] {
        Plan plan{request, effect_population_sites_role_sites};
        const auto rounds = relaxation.reach > 0.0F && relaxation.step > 0.0F ? relaxation.rounds : 0U;
        const auto pass = [](Resource sites) static { return scheduling_pass{.function = "population_relax", .weight = sites == Resource::none ? 1.0F : float{effect_population_neighbors}}; };
        const auto read = [&](Resource sites) { return scheduling::Reads{.resources = {sites}, .records = {Record{relaxation}}}; };
        const auto last = std::ranges::fold_left(
            std::views::indices(rounds), Resource::none, [&](Resource sites, std::uint32_t) { return plan.run(pass(sites), plan.picture(scheduling_format_rgba32_float), read(sites)); });
        plan.output(pass(last), scheduling::as_role(effect_population_sites_role_sites, plan.picture()), read(last));
        return plan;
    });
}

}

SCHEDULING_PLAN(effect_population_sites, effect_population_relaxation, relaxation)

}
