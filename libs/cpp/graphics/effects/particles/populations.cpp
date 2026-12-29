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
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/parameters/parameter.h"
#include "graphics/effects/effect.h"
#include "graphics/effects/effect.hxx"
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

auto walked(const effect_population_scatter& population, float contact, float margin) {
    return [contact, margin, ends = graphics::shading::largest_elements(population.elements)](const effect_population_scatter& asked) {
        return visited(
            asked,
            ends,
            [&](const graphics::shading::Element_seen& element) { return graphics::shading::Element_reach{.radius = (contact * element.size) + margin, .swept = 0.0F}; },
            std::numeric_limits<float>::infinity());
    };
}

auto across(const effect_population_emission& emission, float tile) -> Visits { return walked(emission.population, 0.0F, 0.5F * std::numbers::sqrt2_v<float> * tile)(emission.population); }

auto beside(const effect_population_emission& emission) {
    return walked(emission.population, emission.contact, emission.clearance + (emission.contact * graphics::shading::largest_elements(emission.population.elements).widest()));
}

auto parted(const effect_population_emission& emission) -> bool { return emission.clearance > 0.0F || emission.contact > 0.0F; }

auto walkable(const effect_population_emission& emission) -> std::expected<void, scheduling_refusal> {
    constexpr auto budget = float{effect_population_budget};
    constexpr Population_controls controls{.elements = "emission.population.elements.spacing", .clusters = "emission.population.clusters.spacing", .members = "emission.population.clusters.gain"};
    const auto tile = double{emission.tile};
    const auto passes = [&](double times) { return across(emission, static_cast<float>(tile / times)).whole() <= budget; };
    const auto tiled = [&] {
        return passes(0x1p32) ? scheduling::within("emission.tile", tile, 0.0, tile / graphics::shading::passing(passes))
                              : within_visits(emission.population, budget, controls, walked(emission.population, 0.0F, 0.0F));
    };
    const auto spaced = [&] { return parted(emission) ? within_visits(emission.population, budget, controls, beside(emission)) : std::expected<void, scheduling_refusal>{}; };
    return (passes(1.0) ? std::expected<void, scheduling_refusal>{} : tiled()).and_then(spaced);
}

auto accepted(const effect_population& asked, const scheduling_request& request, std::uint32_t deep) -> std::expected<void, scheduling_refusal> {
    constexpr auto most = std::numeric_limits<std::uint32_t>::max() - 1.0;
    constexpr double most_pictures = std::numeric_limits<std::uint64_t>::digits - effect_population_role_followed;
    const auto& emission = asked.emission;
    const bool emits = request.wanted == 0U || includes(request.wanted, effect_population_role_elements) || includes(request.wanted, effect_population_role_marks);
    return every(within_limits(asked, emission.tile, emission.clearance, emission.contact),
        within("emission.tiles", emission.tiles, 1.0, std::floor(std::sqrt(most / deep))),
        within("fields", chain_of(asked.fields).pictures, 0.0, most_pictures),
        within("emission.capacity", emission.capacity, emits ? 1.0 : 0.0, most))
        .and_then([&] { return walkable(emission); });
}

auto planned(const effect_population& asked, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& [emission, fields, marks] = asked;
    const auto deep = shading::Strata{emission.population.elements}.count() + 1U;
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
        const auto image = [&](effect_population_role role) { return plan.supplied(role, scheduling::plane(scheduling_format_any, 0U, 0U)); };
        plan.output({.function = "population_marks", .grid = {emission.capacity, 1U, 1U}, .cut = scheduling_axis_flags_x},
            scheduling::as_role(effect_population_role_marks, buffer(std::uint64_t{emission.capacity} * sizeof(vector_placement))),
            {.resources =
                    {elements, count, image(effect_population_role_density), image(effect_population_role_directions), image(effect_population_role_outline), image(effect_population_role_lines)},
                .records = {Record{emission.within}, Record{marks}}});
        return plan;
    });
}

// --- [LAYERS]

auto drawable(const effect_population_layer& layer, std::uint32_t width, std::uint32_t height, const Population_controls& controls) -> std::expected<void, scheduling_refusal> {
    const auto pixel = 1.0F / static_cast<float>(std::min(width, height));
    const auto& sprite = layer.sprite;
    const auto crowd = sprite.crowding > 0.0F && sprite.style.inverted == 0U ? 2.0F * sprite.crowding / (pixel * pixel) : std::numeric_limits<float>::infinity();
    const auto ends = graphics::shading::largest_elements(layer.population.elements);
    const auto reach = [&](const graphics::shading::Element_seen& element) {
        return graphics::shading::Element_reach{.radius = effect_population_sprite_reach(sprite, element.size, element.scale, pixel), .swept = 0.0F};
    };
    return within("sprite.radius", sprite.radius, sprite.program.count != 0U ? scheduling::least_normal : 0.0, scheduling::greatest_finite).and_then([&] {
        return within_visits(layer.population, float{effect_population_most_painted}, controls, [&](const effect_population_scatter& asked) { return visited(asked, ends, reach, crowd); });
    });
}

auto outlined(const effect_population_layer_scene& scene) -> std::span<const std::byte> {
    const auto* const first = static_cast<const std::byte*>(scene.outline);
    const auto after = [&](std::size_t place, std::uint32_t) { return place + read_at<parameter_step>(data::outcomes::borrowed(first, place + sizeof(parameter_step)), place).stride; };
    const auto steps = first == nullptr ? 0U : scene.layer.sprite.program.count;
    return data::outcomes::borrowed(first, std::ranges::fold_left(std::views::indices(steps), 0UZ, after));
}

auto planned(const effect_population_layer_scene& scene, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    constexpr Population_controls controls{.elements = "layer.population.elements.spacing", .clusters = "layer.population.clusters.spacing", .members = "layer.population.clusters.gain"};
    const Canvas<effect_population_layer_role_picture, effect_population_layer_role_scene, effect_population_layer_role_followed> canvas{.canvas = scene.canvas, .request = request};
    const auto& sprite = scene.layer.sprite;
    constexpr auto elements = offsetof(effect_population_layer, population.elements);
    constexpr auto clusters = offsetof(effect_population_layer, population.clusters);
    constexpr std::array tables{
        Effect_table{.role = effect_population_layer_role_sites, .offset = elements + offsetof(shading_scatter_settings, sites)},
        Effect_table{.role = effect_population_layer_role_stream, .offset = elements + offsetof(shading_scatter_settings, stream)},
        Effect_table{.role = effect_population_layer_role_cluster_sites, .offset = clusters + offsetof(shading_scatter_settings, sites)},
        Effect_table{.role = effect_population_layer_role_cluster_stream, .offset = clusters + offsetof(shading_scatter_settings, stream)}
    };
    auto asked = with_tables(scene.layer, tables, request);
    asked.sprite.crowding = canvas.follows(offsetof(effect_population_layer, population.elements.density)) ? 0.0F : sprite.crowding;
    return every(canvas.fits(sprite.colors + 1UZ), within("layer.sprite.program.count", sprite.program.count, 0.0, scene.outline == nullptr ? 0.0 : double{field_limit_instructions}))
        .and_then([&] { return drawable(asked, canvas.whole.x, canvas.whole.y, controls); })
        .transform([&] {
            return canvas.drawn(effect_backing_clear,
                {.kernels = {.even = "effect_population_layer", .varied = "effect_population_layer_varied"},
                    .record = behind(scene.layer, outlined(scene)),
                    .tables = tables,
                    .weight = static_cast<float>(shading::Strata{scene.layer.population.elements}.count())});
        });
}

// --- [SITES]

auto planned(const effect_population_relaxation& relaxation, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return every(scheduling::sized(request), within_limits(relaxation, relaxation.rounds, relaxation.reach, relaxation.step)).transform([&] {
        Plan plan{request, effect_population_sites_role_sites};
        const auto rounds = relaxation.reach > 0.0F && relaxation.step > 0.0F ? relaxation.rounds : 0U;
        const auto pass = [](Resource sites) static { return scheduling_pass{.function = "population_relax", .weight = sites == Resource::none ? 1.0F : 25.0F}; };
        const auto read = [&](Resource sites) { return scheduling::Reads{.resources = {sites}, .records = {Record{relaxation}}}; };
        const auto last = std::ranges::fold_left(
            std::views::indices(rounds), Resource::none, [&](Resource sites, std::uint32_t) { return plan.run(pass(sites), plan.picture(scheduling_format_rgba32_float), read(sites)); });
        plan.output(pass(last), scheduling::as_role(effect_population_sites_role_sites, plan.picture(scheduling_format_any)), read(last));
        return plan;
    });
}

}

// --- [INTERFACE]

extern "C" auto effect_population_plan(const effect_population* population, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*population, *request); }, storage, size, refusal);
}

extern "C" auto effect_population_layer_fits(const effect_population_layer* layer, std::uint32_t width, std::uint32_t height, scheduling_refusal* refusal) noexcept -> bool {
    return scheduling::answered(scheduling::sized({.width = width, .height = height}).and_then([&] {
        return drawable(*layer, width, height, {.elements = "population.elements.spacing", .clusters = "population.clusters.spacing", .members = "population.clusters.gain"});
    }),
        data::outcomes::borrowed(refusal));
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

extern "C" auto effect_population_layer_plan(const effect_population_layer_scene* scene, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept
    -> std::size_t {
    return scheduling::stated([&] { return planned(*scene, *request); }, storage, size, refusal);
}

extern "C" auto effect_population_sites_plan(const effect_population_relaxation* relaxation, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept
    -> std::size_t {
    return scheduling::stated([&] { return planned(*relaxation, *request); }, storage, size, refusal);
}

}
