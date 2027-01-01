#include "stars.h"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <expected>
#include <limits>
#include <numbers>

#include "data/parameters/vectors.h"
#include "graphics/effects/effect.h"
#include "graphics/effects/effect.hxx"
#include "graphics/effects/particles/populations.h"
#include "graphics/effects/particles/visits.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/fields/visits.hxx"

namespace graphics::effects {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto drawable(const effect_star_field& field, packed_float2 extent, packed_float2 texel, const Population_controls& controls) -> std::expected<void, scheduling_refusal> {
    const auto pixel = effect_pixel_share(extent, texel);
    const auto farthest = 0.5F * std::hypot(std::max(extent.x, 1.0e-4F), std::max(extent.y, 1.0e-4F)) * effect_pixel_share(extent, packed_float2{1.0F, 1.0F});
    const auto& stars = field.stars;
    const auto& spread = field.spread;
    const auto flown = stars.flying != 0U ? 1.0F : 0.0F;
    const auto approach = flown * std::numbers::ln2_v<float> * field.flight;
    const auto remaining = std::max(1.0F - std::max(approach, 0.0F), std::numeric_limits<float>::epsilon());
    const bool recorded = spread.instrument_radius > 0.0F && spread.instrument.handle != 0U;
    const auto reach = [&, streak = std::hypot(field.streak.x, field.streak.y)](const graphics::shading::Element_seen& star) {
        const auto widest = float{effect_star_most_cells} * star.cell;
        const auto radius = std::min(recorded ? spread.instrument_radius + pixel : effect_star_modeled_reach(spread, star.size, star.gain, pixel), widest);
        const auto nearer = std::exp2((stars.parallax * static_cast<float>(star.level)) + (std::abs(stars.parallax) * flown));
        const auto moved = (streak * nearer * star.scale) + (farthest * std::abs(approach));
        return graphics::shading::Element_reach{.radius = std::min(radius / remaining, widest), .swept = std::min(moved / remaining, widest)};
    };
    const auto crowd = field.crowding > 0.0F ? 2.0F * field.crowding / (pixel * pixel) : std::numeric_limits<float>::infinity();
    return field.colors == 0U ? std::expected<void, scheduling_refusal>{}
                              : within_visits({.elements = stars, .clusters = field.clusters, .cluster = field.cluster},
                                    float{effect_star_most_visits},
                                    controls,
                                    [&, ends = graphics::shading::largest_elements(stars)](const effect_population_scatter& asked) { return visited(asked, ends, reach, crowd); });
}

auto planned(const effect_star_field_scene& scene, const scheduling_request& request) -> std::expected<scheduling::Plan, scheduling_refusal> {
    constexpr Population_controls controls{.elements = "field.stars.spacing", .clusters = "field.clusters.spacing", .members = "field.clusters.gain"};
    Canvas<effect_star_field_role_picture, effect_star_field_role_scene, effect_star_field_role_followed> canvas{.canvas = scene.canvas, .request = request};
    auto asked = canvas.with_tables(scene.field,
        {{.role = effect_star_field_role_sites, .offset = offsetof(effect_star_field, stars.sites)},
            {.role = effect_star_field_role_stream, .offset = offsetof(effect_star_field, stars.stream)},
            {.role = effect_star_field_role_cluster_sites, .offset = offsetof(effect_star_field, clusters.sites)},
            {.role = effect_star_field_role_cluster_stream, .offset = offsetof(effect_star_field, clusters.stream)},
            {.role = effect_star_field_role_instrument, .offset = offsetof(effect_star_field, spread.instrument)},
            {.role = effect_star_field_role_reach, .offset = offsetof(effect_star_field, spread.reach)}});
    asked.crowding = canvas.follows(offsetof(effect_star_field, stars.density)) ? 0.0F : scene.field.crowding;
    return canvas.fits(std::size_t{scene.field.colors} + scene.field.gas_colors).and_then([&] { return drawable(asked, canvas.extent(), packed_float2{1.0F, 1.0F}, controls); }).transform([&] {
        return canvas.drawn(effect_backing_black, "effect_star_field", "effect_star_field_varied", scheduling::Record{scene.field}, static_cast<float>(std::max(scene.field.stars.levels, 1U)));
    });
}

}

extern "C" auto effect_star_field_fits(const effect_star_field* field, packed_float2 extent, packed_float2 texel, scheduling_refusal* refusal) noexcept -> bool {
    return scheduling::answered(extent, texel, refusal, [&] { return drawable(*field, extent, texel, {.elements = "stars.spacing", .clusters = "clusters.spacing", .members = "clusters.gain"}); });
}

SCHEDULING_PLAN(effect_star_field, effect_star_field_scene, scene)

}
