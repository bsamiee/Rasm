#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/impressions.h"
#include "graphics/materials/structure/shrinkage.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "lanes.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/fractures.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_track_crossings = 8, material_track_steps = 8 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_traffic {
    material_lanes lanes MEANING("Ways taken, their gauge the track of an axle or the distance between left and right prints. The teeth of a rake are lanes close together");
    material_indenter indenter MEANING("Right foot, hoof, paw, wheel or tooth that presses");
    float stride PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between two prints of one foot") USUAL(0.2F, 1.6F);
    float splay PARAMETER(parameter_unit_radian, -1.5708F, 1.5708F, "Turn of a foot out from the way it walks") USUAL(0.0F, 0.2F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the logarithm of the pressure between steps and between wheels") USUAL(0.0F, 0.4F);
    float passes PARAMETER(parameter_unit_one, 0.0F, 100000000.0F, "Times each way was taken, a later pass sinking less than the first") USUAL(1.0F, 1000.0F);
    float disorder PARAMETER(parameter_unit_radian, 0.0F, 3.1416F, "Largest turn of a crossing from the direction of its ways");
    uint32_t crossings PARAMETER(parameter_unit_one, 0, material_track_crossings, "Times the ground was crossed, each on ways of its own");
    float wetness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the pores water filled as they passed, where the ground was wetter then than now");
#ifdef __METAL_VERSION__
    auto active() const -> bool { return indenter.active() && float(crossings) * lanes.spacing * lanes.share * (indenter.rolling() ? 1.0F : stride) > 0.0F; }

    auto pressed(const Surface_location at, const Pattern_period period, const material_bearing strength, const Dual<2>& moisture, const Impression& found) const -> Impression;

    auto passing(const Surface_location at, const Pattern_period period) const -> Dual<2> { return indenter.rolling() ? lanes.passing(at, indenter.width, period) : Dual<2>(); }
#endif
} material_traffic;

typedef struct ROLE(wear, 1.5F) material_tracks {
    material_traffic traffic;
    material_shrinkage breaking MEANING("How plates that had dried, or a crust of the depth stated, break under it");
    STAGE
} material_tracks;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_traffic::pressed(const Surface_location at, const Pattern_period period, const material_bearing strength, const Dual<2>& moisture, const Impression& found) const -> Impression {
    constexpr float heaviest = 2.5F;
    constexpr float repeated = 1.0F / 3.0F;
    constexpr float strewn = 1.5F;
    constexpr float loose = 0.2F;
    const bool stepping = !indenter.rolling();
    const Outline_measure print = indenter.measured();
    const float step = stepping ? 0.5F * stride : lanes.spacing;
    const float load = indenter.pressure * metal::powr(metal::max(passes, 1.0F), repeated * strength.stiffening);
    const auto section = [&](const float carried, const Dual<2>& packed) { return strength.under(load * carried, print.breadth, moisture, packed); };
    const float margin = print.reach + section(metal::exp(heaviest * unevenness), 0.0F).reach() + strewn * strength.crumb;
    const Dual<2> pixel = at.footprint(metal::float3x3(0.0F));
    const Dual<2> ragged = strength.crumbled(at, print.breadth, branch(lanes.seed, 1U));
    const auto landed = [&](const Impression& before, const Dual_vector<2, 2>& place, const float draw, const uint name, const float rest) {
        const auto sunk = [&] { return indenter.pressed(before, place, section(unevenness > 0.0F ? lognormal(unevenness, normal_quantile(draw)) : 1.0F, before.pressed), ragged, name, rest); };
        return (stepping ? metal::length(place.value()) : metal::abs(place[0].value)) < margin + pixel.value ? sunk() : before;
    };
    const auto rolled = [&](const material_lanes& ways, const Track_lane& way, const Impression& before) {
        const Dual<2> beside = ways.gauge > 0.0F ? abs(way.across) - 0.5F * ways.gauge : way.across;
        return landed(before, {{{beside, way.along}}}, way.draw.y, way.name ^ (uint(way.across.value < 0.0F) << 1U), 0.0F);
    };
    const auto trodden = [&](const material_lanes& ways, const Lane_place& place, const Track_lane& way, const int count, const Impression& before) {
        const uint4 words = hashed(int4(place.lattice.wrapped(int2(count, way.index)), 0, 1), ways.seed);
        const float4 draw = unit_draws(words);
        const float hand = (count & 1) == 0 ? -1.0F : 1.0F;
        const Dual<2> ahead = way.along - (float(count) + way.draw.w + loose * (draw.x - 0.5F)) * step;
        const auto own = rotation(hand * splay) * Dual_vector<2, 2>{{{way.across - 0.5F * hand * ways.gauge, ahead}}};
        return landed(before, {{{own[0] * hand, own[1]}}}, draw.y, words.w, found.rise.value);
    };
    const auto crossed = [&](const uint crossing, const Impression& before) {
        const uint own = branch(lanes.seed, uint(material_track_crossings) + crossing);
        const material_lanes ways = with<&material_lanes::direction, &material_lanes::seed>(lanes, lanes.direction + disorder * (2.0F * unit_draws(uint2(own)).x - 1.0F), own);
        const Lane_place place = ways.placed(at, step, period);
        return ways.followed(place, margin, before, [&](const Impression& so, const Track_lane way) {
            const auto walked = [&] {
                const float middle = way.along.value / step - way.draw.w;
                const float reached = (margin + pixel.value) / step + 0.5F * loose;
                const float first = metal::ceil(middle - reached);
                const Steps<material_track_steps> prints(metal::floor(middle + reached) - first + 1.0F);
                return fold(prints, so, [&](const uint order, const Impression& earlier) { return trodden(ways, place, way, int(first) + int(order), earlier); });
            };
            return stepping ? walked() : rolled(ways, way, so);
        });
    };
    const auto left = [&] {
        const Dual<2> crowd = (1.0F + (2.0F * margin + lanes.spacing + lanes.gauge + pixel) / lanes.spacing) / float(material_track_lanes);
        const Dual<2> seen = frequency_clamp(max(pixel / (stepping ? indenter.length : lanes.spacing), crowd));
        const Impression near = seen.value > 0.0F ? fold(Steps<material_track_crossings>(crossings), found, crossed) : found;
        const float area = lanes.share * print.area * (stepping || lanes.gauge == 0.0F ? 1.0F : 2.0F) / (lanes.spacing * (stepping ? step : 1.0F));
        const float cover = -expm1(-float(crossings) * area);
        const float2 mean = section(1.0F, found.pressed).mean(print);
        return with<&Impression::rise, &Impression::pressed>(
            near, mix(found.rise + mean.x * cover, near.rise, seen) + at.hidden(mean.y * cover, seen.value), mix(found.pressed + cover * (1.0F - found.pressed), near.pressed, seen));
    };
    return active() && strength.pressure > 0.0F ? left() : found;
}

[[gnu::always_inline]] inline auto material_tracks::operator()(const Surface_state held) const -> Surface_state {
    const Dual<2> damp = max(held.moisture.field(), traffic.wetness);
    const material_bearing ground = material_bearing::met(held.hardness, held.moisture.field(), damp);
    const Impression left = traffic.pressed(held.site, held.period, ground, damp, {});
    const Surface_state crushed = breaking.broken(held, left.pressed, [](const Surface_state plate, const Fractured&) { return plate; });
    return traffic.active() ? ground.settled(crushed, left) : held;
}

#endif
