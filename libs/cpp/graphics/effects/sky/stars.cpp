#include "stars.h"

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <expected>
#include <limits>
#include <numbers>

#include "graphics/effects/particles/visits.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/fields/scatter.h"

namespace graphics::effects {

namespace {

using scheduling::every;
using scheduling::greatest_finite;
using scheduling::within;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto drawable(const effect_star_field& field, std::uint32_t width, std::uint32_t height) -> std::expected<void, scheduling_refusal> {
    const auto side = static_cast<float>(std::min(width, height));
    const auto pixel = 1.0F / side;
    const auto farthest = 0.5F * std::hypot(static_cast<float>(width), static_cast<float>(height)) / side;
    const auto& stars = field.stars;
    const auto& spread = field.spread;
    const auto flown = stars.flying != 0U ? 1.0F : 0.0F;
    const auto approach = flown * std::numbers::ln2_v<float> * field.flight;
    const auto remaining = std::max(1.0F - std::max(approach, 0.0F), std::numeric_limits<float>::epsilon());
    const bool recorded = spread.instrument_radius > 0.0F && spread.instrument.handle != 0U;
    const auto reach = [&](const Element_seen& star) {
        const auto widest = float{effect_star_most_cells} * star.cell;
        const auto radius = std::min(recorded ? spread.instrument_radius + pixel : effect_star_modeled_reach(spread, star.size, star.gain, pixel), widest);
        const auto nearer = std::exp2((stars.parallax * static_cast<float>(star.level)) + (std::abs(stars.parallax) * flown));
        const auto moved = (std::hypot(field.streak.x, field.streak.y) * nearer * star.scale) + (farthest * std::abs(approach));
        return Element_reach{.radius = std::min(radius / remaining, widest), .swept = std::min(moved / remaining, widest)};
    };
    const auto ends = largest_elements(stars);
    const auto crowd = field.crowding > 0.0F ? 2.0F * field.crowding / (pixel * pixel) : std::numeric_limits<float>::infinity();
    constexpr Population_controls controls{.elements = "stars.spacing", .clusters = "clusters.spacing", .members = "clusters.gain"};
    return field.colors == 0U
               ? std::expected<void, scheduling_refusal>{}
               : within_visits({.elements = stars, .clusters = field.clusters, .cluster = field.cluster}, float{effect_star_most_visits}, controls, [&](const metal_population_parameters& asked) {
                     return visited(asked, ends, reach, crowd);
                 });
}

}

// --- [INTERFACE]

extern "C" auto effect_star_field_fits(const effect_star_field* field, std::uint32_t width, std::uint32_t height, scheduling_refusal* refusal) noexcept -> bool {
    const auto sized = every(within("width", width, 1.0, greatest_finite), within("height", height, 1.0, greatest_finite));
    return answered(sized.and_then([&] { return drawable(*field, width, height); }), refusal);
}

}
