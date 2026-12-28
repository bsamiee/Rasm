#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/impressions.h"
#include "graphics/materials/structure/shrinkage.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/fractures.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/sample.h"
#include "graphics/shading/fields/site.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_track_crossings = 8, material_track_lanes = 128, material_track_steps = 8 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_lanes {
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between ways a wheel or a walker could take, 0 for ground nobody crossed") USUAL(0.03F, 4.0F);
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of those ways that were taken");
    float gauge PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between the two wheels of an axle or the two feet of a walk, 0 for a single line") USUAL(0.0F, 1.9F);
    float wander PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Standard deviation of a way from a straight line") USUAL(0.0F, 0.3F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between its bends") USUAL(1.0F, 10.0F);
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction walked or driven in");
    uint32_t seed SEED("Draw of the ways");
#ifdef __METAL_VERSION__
    auto placed(const Surface_location at, const float step, const Pattern_period period) const -> struct Lane_place;

    template <typename State, typename Step>
    auto followed(const struct Lane_place& place, const float margin, const State start, const Step step) const -> State;

    auto passing(const Surface_location at, const float width, const Pattern_period period) const -> Dual<2>;
#endif
} material_lanes;

typedef struct ROLE(field, 1.0F) material_wheel_paths {
    material_lanes lanes;
    float width PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Breadth of a wheel") USUAL(0.15F, 0.7F);
    uint32_t surface SURFACE("Surface they run over, whose tile they come round with");
#ifdef __METAL_VERSION__
    template <typename Read>
    auto operator()(const Field_site at, const Read read) const -> Field_sample {
        return lanes.passing(at.location(), width, read.surface().period);
    }
#endif
} material_wheel_paths;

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

struct Lane_place {
    Dual<2> across MEANING("Meters to the right of the first way");
    Dual<2> along;
    Dual<2> pixel;
    Repeating_lattice lattice;
    Repeating_lines rows;
    float spacing;
    float step;
    float stray;

    auto seen(const float margin) const -> Dual<2> { return frequency_clamp(max(pixel / spacing, (1.0F + (2.0F * margin + stray + pixel) / spacing) / float(material_track_lanes))); }
};

struct Track_lane {
    Dual<2> across MEANING("Meters to the right of the middle of the way");
    Dual<2> along;
    float4 draw;
    int index;
    uint name;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LANES]

inline auto material_lanes::placed(const Surface_location at, const float step, const Pattern_period period) const -> Lane_place {
    const float2 ahead = bearing(direction);
    const Repeating_lattice lattice = repeating(metal::float2x2(ahead * step, float2(-ahead.y, ahead.x) * spacing), period);
    const metal::float2x2 rates = metal::transpose(lattice.inverse);
    const float stray = metal::min(metal::sqrt(reach > 0.0F ? 6.0F : 12.0F) * wander, spacing);
    const float sway = metal::sqrt(metal::max(wander * wander - stray * stray / 12.0F, 0.0F));
    const Dual<2> beside = plane_axis(at, rates[1] * spacing);
    const Dual<2> across = sway * reach > 0.0F ? beside + undulation(at, float3(reach), branch(seed, 2U)) * sway : beside;
    return {across, plane_axis(at, rates[0] * step), length(gradient(across.without_unresolved_variance())), lattice, {lattice.stated, lattice.rows()}, spacing, step, stray};
}

template <typename State, typename Step>
inline auto material_lanes::followed(const Lane_place& place, const float margin, const State start, const Step step) const -> State {
    const float span = margin + 0.5F * (place.stray + gauge + place.pixel.value);
    const float first = metal::ceil((place.across.value - span) / spacing);
    const float count = metal::floor((place.across.value + span) / spacing) - first + 1.0F;
    return fold(Steps<material_track_lanes>(count), start, [&](const uint order, const State& held) {
        const float index = first + float(order);
        const uint4 words = hashed(int4(place.rows.wrapped(int(index)), 0, 0, 0), seed);
        const float4 draw = unit_draws(words);
        return draw.z < share ? step(held, Track_lane{place.across - index * spacing - place.stray * (draw.x - 0.5F), place.along, draw, int(index), words.w}) : held;
    });
}

inline auto material_lanes::passing(const Surface_location at, const float width, const Pattern_period period) const -> Dual<2> {
    constexpr float farthest = 3.0F;
    const float breadth = metal::sqrt(2.0F * (wander * wander + width * width / 12.0F));
    const auto trafficked = [&] {
        const Lane_place place = with<&Lane_place::stray>(placed(at, spacing, period), 0.0F);
        const Dual<2> near = place.seen(farthest * breadth + 0.5F * gauge);
        const Dual<2> busy = followed(place, farthest * breadth, Dual<2>(), [&](const Dual<2>& held, const Track_lane way) {
            const Dual<2> beside = gauge > 0.0F ? abs(way.across) - 0.5F * gauge : way.across;
            return held + exp(-min(squared(beside / breadth), farthest * farthest));
        });
        const float mean = share * (gauge > 0.0F ? 2.0F : 1.0F) * breadth / (0.5F * M_2_SQRTPI_F * spacing);
        return min(busy, 1.0F) * near + metal::min(mean, 1.0F) * (1.0F - near);
    };
    return spacing * share * breadth > 0.0F ? trafficked() : Dual<2>();
}

// --- [PRESSING]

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
