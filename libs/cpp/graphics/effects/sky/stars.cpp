#include "stars.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <numbers>
#include <utility>

#include "graphics/effects/effect.h"
#include "graphics/effects/effect.hxx"
#include "graphics/effects/particles/populations.h"
#include "graphics/effects/particles/visits.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/fields/scatter.h"
#include "graphics/shading/fields/visits.hxx"

namespace graphics::effects {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto drawable(const effect_star_field& field, std::uint32_t width, std::uint32_t height, const Population_controls& controls) -> std::expected<void, scheduling_refusal> {
    const auto side = static_cast<float>(std::min(width, height));
    const auto pixel = 1.0F / side;
    const auto farthest = 0.5F * std::hypot(static_cast<float>(width), static_cast<float>(height)) / side;
    const auto& stars = field.stars;
    const auto& spread = field.spread;
    const auto flown = stars.flying != 0U ? 1.0F : 0.0F;
    const auto approach = flown * std::numbers::ln2_v<float> * field.flight;
    const auto remaining = std::max(1.0F - std::max(approach, 0.0F), std::numeric_limits<float>::epsilon());
    const bool recorded = spread.instrument_radius > 0.0F && spread.instrument.handle != 0U;
    const auto reach = [&](const shading::Element_seen& star) {
        const auto widest = float{effect_star_most_cells} * star.cell;
        const auto radius = std::min(recorded ? spread.instrument_radius + pixel : effect_star_modeled_reach(spread, star.size, star.gain, pixel), widest);
        const auto nearer = std::exp2((stars.parallax * static_cast<float>(star.level)) + (std::abs(stars.parallax) * flown));
        const auto moved = (std::hypot(field.streak.x, field.streak.y) * nearer * star.scale) + (farthest * std::abs(approach));
        return shading::Element_reach{.radius = std::min(radius / remaining, widest), .swept = std::min(moved / remaining, widest)};
    };
    const auto ends = shading::largest_elements(stars);
    const auto crowd = field.crowding > 0.0F ? 2.0F * field.crowding / (pixel * pixel) : std::numeric_limits<float>::infinity();
    return field.colors == 0U
               ? std::expected<void, scheduling_refusal>{}
               : within_visits({.elements = stars, .clusters = field.clusters, .cluster = field.cluster}, float{effect_star_most_visits}, controls, [&](const effect_population_scatter& asked) {
                     return visited(asked, ends, reach, crowd);
                 });
}

auto planned(const effect_star_field_scene& scene, const scheduling_request& request) -> std::expected<scheduling::Plan, scheduling_refusal> {
    constexpr Population_controls controls{.elements = "field.stars.spacing", .clusters = "field.clusters.spacing", .members = "field.clusters.gain"};
    const auto& canvas = scene.canvas;
    const auto whole = scheduling::whole_of(canvas, request);
    constexpr auto stars = offsetof(effect_star_field, stars);
    constexpr auto clusters = offsetof(effect_star_field, clusters);
    constexpr auto spread = offsetof(effect_star_field, spread);
    constexpr std::array tables{
        Effect_table{.role = effect_star_field_role_sites, .offset = stars + offsetof(shading_scatter_settings, sites)},
        Effect_table{.role = effect_star_field_role_stream, .offset = stars + offsetof(shading_scatter_settings, stream)},
        Effect_table{.role = effect_star_field_role_cluster_sites, .offset = clusters + offsetof(shading_scatter_settings, sites)},
        Effect_table{.role = effect_star_field_role_cluster_stream, .offset = clusters + offsetof(shading_scatter_settings, stream)},
        Effect_table{.role = effect_star_field_role_instrument, .offset = spread + offsetof(effect_star_spread, instrument)},
        Effect_table{.role = effect_star_field_role_reach, .offset = spread + offsetof(effect_star_spread, reach)}
    };
    auto asked = with_tables(scene.field, tables, request);
    asked.crowding = follows(canvas, offsetof(effect_star_field, stars.density)) ? 0.0F : asked.crowding;
    return canvas_fits(canvas, request, effect_star_field_role_followed, scene.field.colors + scene.field.gas_colors)
        .and_then([&] { return drawable(asked, whole.x, whole.y, controls); })
        .transform([&] {
            scheduling::Plan plan{request, effect_star_field_role_picture};
            auto handles = tables_of(plan, tables);
            draw_on(plan,
                canvas,
                request,
                {.picture = effect_star_field_role_picture, .scene = effect_star_field_role_scene, .followed = effect_star_field_role_followed},
                effect_backing_black,
                {.kernels = {.even = "effect_star_field", .varied = "effect_star_field_varied"},
                    .record = scheduling::Record{scene.field},
                    .handles = std::move(handles),
                    .weight = static_cast<float>(std::max(scene.field.stars.levels, 1U))});
            return plan;
        });
}

}

// --- [INTERFACE]

extern "C" auto effect_star_field_fits(const effect_star_field* field, std::uint32_t width, std::uint32_t height, scheduling_refusal* refusal) noexcept -> bool {
    return scheduling::answered(scheduling::sized({.width = width, .height = height}).and_then([&] {
        return drawable(*field, width, height, {.elements = "stars.spacing", .clusters = "clusters.spacing", .members = "clusters.gain"});
    }),
        refusal);
}

extern "C" auto effect_star_field_plan(const effect_star_field_scene* scene, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*scene, *request); }, storage, size, refusal);
}

}
