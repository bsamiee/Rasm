#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/nap.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"
#include "hairs.h"
#include "motif.h"
#include "sett.h"
#include "yarn.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_tuft_reach = 4 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_tufts {
    simd_float2 pitch PARAMETER(parameter_unit_meter, 0.00002F, 0.1F, "Distance between strands across and along the rows") USUAL(0.0001F, 0.01F);
    float stagger PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shift of every second row, in strands");
    float scatter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Farthest a strand strays from its place, in strands") USUAL(0.1F, 0.8F);
    float gathering PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far the strands of a clump draw together at the foot, standing even at 0 and from one hole at 1");
    float height_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the length of the pile over its mean") USUAL(0.02F, 0.3F);
    float looped PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of closed loops among the cut ends");
    float reach PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Distance between the feet of a loop, in strands") USUAL(0.3F, 1.5F);
    float bow PARAMETER(parameter_unit_one, 0.0F, 4.0F, "How far a strand curls sideways, in strands") USUAL(0.0F, 1.0F);
    float trodden PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Length a strand beyond the cover of the pile keeps") USUAL(0.1F, 0.6F);
    float splay PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Width a cut strand gains toward its tip") USUAL(0.0F, 1.0F);
    float compression PARAMETER(parameter_unit_one, 0.0F, 0.99F, "Thickness a strand loses to its width under feet and press") USUAL(0.0F, 0.6F);
} material_tufts;

typedef struct material_wales {
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance between ridges of pile, 0 for pile all over") USUAL(0.001F, 0.008F);
    float valley PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Share of that distance left bare") USUAL(0.1F, 0.3F);
    float crown PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How round a ridge is, level at 0") USUAL(0.4F, 1.0F);
} material_wales;

typedef struct ROLE(substance, 0.1F) material_pile {
    material_yarn yarn MEANING("Yarn of a strand");
    material_tufts tufts;
    material_nap nap MEANING("Length and lie of the pile, strands beyond its cover trodden flat and those of a clump leaning together");
    material_wales wales;
    material_weave_figure figure MEANING("Drawing shorn into the pile");
    float shorn PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Length of the pile inside that drawing over the length around it") USUAL(0.2F, 1.0F);
    material_hairs hairs;
    packed_float3 backing COLOR("Color of the ground cloth, linear Rec.709");
    packed_float3 heather COLOR("Color of a second yarn");
    float heather_share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the clumps made of it");
    material_sett rows MEANING("Dye sequence of the second yarn along the rows, 0 runs for its usual color");
    packed_float3 dyes COLOR("Colors in the row sequence, linear Rec.709")[material_sett_dyes];
    uint32_t seed MEANING("Draw of the pile");
    STAGE
} material_pile;

#ifdef __METAL_VERSION__

#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"

struct Pile_canopy {
    Cloth_sample cloth;
    Dual<2> height;
};

struct Pile_band {
    Dual<2> standing;
    Dual<2> level;
};

struct Pile_wale {
    Dual<2> across;
    Dual<2> girth;
    Dual<2> flatness;
    Dual<2> cut;
    float shade;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TUFTS]

static inline auto sample_cut_tuft(
    const material_yarn yarn, const float flatness, const float splay, const float2 point, const float2 carry, const float stand, const float angle, const float bow, const uint key) -> Yarn_path {
    const float down = metal::length(carry);
    const float2 heading = down > 0.0F ? carry / down : bearing(angle);
    const auto offset = metal::transpose(rotation(heading)) * Dual_vector<2, 2>::variables(point);
    const float foot = 0.5F * yarn.diameter * metal::rsqrt(flatness);
    const float span = down + foot * (2.0F + splay);
    const Dual<2> u = saturate((offset[0] + foot) / span);
    const Dual<2> rest = u * (1.0F - u);
    const Dual<2> spread = smoothstep(0.0F, 1.0F, u);
    const float rise = stand * flatness * down / span;
    const float2 lay = safe_normalize(float2(down, stand));
    return {
        .along = offset[0],
        .forward = offset[0] - min(down, max(0.0F, offset[0])),
        .across = offset[1] - 16.0F * bow * squared(rest),
        .heading = heading,
        .lift = stand - rise * (1.0F - spread),
        .flatness = flatness,
        .radius = 0.5F * yarn.diameter * (1.0F + splay * spread),
        .crest = spread,
        .key = key,
        .lay = lay,
        .cut = metal::saturate(1.0F - yarn.fiber.diameter / yarn.diameter)
    };
}

// --- [WALES]

static inline auto sample_wale(const material_wales wales, const Dual<2> x, const float width) -> Pile_band {
    const float radius = 0.5F * wales.width * (1.0F - wales.valley);
    const Dual<2> place = x - metal::floor(x.value / wales.width) * wales.width;
    const auto rooted = [&]() -> Pile_band {
        const Dual<2> t = (place - 0.5F * wales.width) / radius;
        const Dual<2> dome = sqrt(max(1.0F - squared(t), 0.0F));
        return {float(metal::abs(t.value) < 1.0F), mix(1.0F, dome, wales.crown)};
    };
    const auto covered = [&]() -> Pile_band {
        const auto integral = [&](const Dual<2> end) -> Pile_band {
            const float whole = metal::floor(end.value / wales.width);
            const Dual<2> t = min(max((end - (whole + 0.5F) * wales.width) / radius, -1.0F), 1.0F);
            const float dome = metal::sqrt(1.0F - t.value * t.value);
            const float area = 0.5F * (t.value * dome + metal::asin(t.value));
            return {2.0F * whole + t, t.mapped(M_PI_2_F * whole + area, dome, -safe_div(t.value, dome))};
        };
        const Pile_band start = integral(place - 0.5F * width);
        const Pile_band end = integral(place + 0.5F * width);
        const Dual<2> span = end.standing - start.standing;
        const Dual<2> level = span.value > 0.0F ? saturate((end.level - start.level) / span) : Dual<2>();
        return {saturate(radius * span / width), mix(1.0F, level, wales.crown)};
    };
    return width > 0.0F ? covered() : rooted();
}

// --- [PILE]

inline auto material_pile::operator()(const Surface_state held) const -> Surface_state {
    constexpr float triangular = 2.4495F;
    constexpr uint widest = 2U * material_tuft_reach + 1U;
    const uint row_yarns = sett_yarns(rows);
    const Lattice_repeat grid = Lattice_repeat::fitted(held.period, tufts.pitch, float2(1.0F, float(yarn_repeat(2U, row_yarns))));
    const float2 pitch = grid.pitch;
    const float narrow = metal::min(pitch.x, pitch.y);
    const float2 members = metal::max(metal::round(nap.clump / pitch), 1.0F);
    const float2 shares = metal::sqrt(float2(tufts.gathering, 1.0F - tufts.gathering));
    const float2 together = shares * nap.disorder;
    const bool shared_lean = together.x > 0.0F;
    const float2 center = held.stock.point.xy;
    const float2 projected_pixel = metal::sqrt(held.stock.dx.xy * held.stock.dx.xy + held.stock.dy.xy * held.stock.dy.xy);
    const Lattice_repeat ridges = wales.width > 0.0F ? Lattice_repeat::fitted(held.period, float2(wales.width, yarn.reach)) : Lattice_repeat{};
    const float spacing = ridges.pitch.x;
    const float shared = spacing > 0.0F ? shares.x * noise_visibility(projected_pixel.x / spacing) * noise_visibility(projected_pixel.y / yarn.reach) : 0.0F;
    const float separate = spacing > 0.0F ? shares.y : 1.0F;
    const material_wales fitted = with<&material_wales::width>(wales, spacing);
    const auto wale_at = [&](const float2 point) -> Pile_wale {
        const auto drawn = [&] {
            const uint key = ridges.key(float2(metal::floor(point.x / spacing), 0.0F), seed, 3U).x;
            return Yarn_irregularity::along(yarn, key, point.y);
        };
        const Yarn_irregularity bunch = shared > 0.0F ? drawn() : Yarn_irregularity{};
        const Dual<2> y = Dual<2>::variable(point.y, 1);
        const Dual<2> x = Dual<2>::variable(point.x, 0) - shared * bunch.displacement(yarn, spacing, y);
        const Dual<2> girth = Unevenness<Dual<2>>{bunch.at(y, 0U)}(shared * yarn.unevenness);
        const Dual<2> flatness = (1.0F - tufts.compression) / mix(1.0F, squared(girth), tufts.compression);
        const Dual<2> cut = spacing > 0.0F ? sqrt(flatness) * max(1.0F + shared * tufts.height_spread * bunch.at(y, 3U), 0.0F) : Dual<2>(1.0F);
        return {x, girth, flatness, cut, lognormal(shared * yarn.shade, bunch.value.z)};
    };
    const auto wale = [&](const Pile_wale lot, const float width) {
        const Pile_band band = spacing > 0.0F ? sample_wale(fitted, lot.across, width) : Pile_band{1.0F, 1.0F};
        return Pile_band{band.standing, band.level * lot.cut};
    };
    const auto spun_fiber = [&](const Pile_wale lot) {
        const float pressed = spacing > 0.0F ? metal::sqrt(lot.flatness.value) : 1.0F;
        return with<&material_fiber::roundness>(yarn.fiber, yarn.fiber.roundness * pressed);
    };
    const Pile_wale middle = wale_at(center);
    const float spread_height = separate * tufts.height_spread;
    const Dual<2> diameter = average_yarn_width(yarn) * (1.0F + tufts.splay * (1.0F - tufts.looped)) * middle.girth / sqrt(middle.flatness);
    const auto thickness = [&](const Pile_wale lot) {
        const float broadest = yarn.diameter * (tufts.looped < 1.0F ? 1.0F + tufts.splay : 1.0F);
        const float spread = 1.0F + yarn.looseness + 2.0F * separate * yarn.unevenness + 2.0F * yarn.slub_swell * float(yarn.slubs > 0.0F);
        return (0.5F * broadest * spread) * lot.girth / sqrt(lot.flatness);
    };
    const auto wandering = [&](const Pile_wale lot) { return (tufts.bow + 0.5F * float(tufts.looped > 0.0F) * tufts.reach) * narrow + 2.0F * yarn.wander * yarn.diameter * lot.girth; };
    const auto spread = [&](const float2 draws) { return triangular * float2(triangular_quantile(draws.x), triangular_quantile(draws.y)); };
    const auto sheltered = [&](const float gap, const float density) {
        const float opening = narrow * metal::rsqrt(metal::max(density, FLT_MIN));
        return 1.0F - nap.hollow * fiber_horizon(gap, opening);
    };
    const auto ground = [&](const Dual<2> share, const float canopy, const float density) {
        const float packing = 0.5F * yarn.fiber.roundness * yarn.fiber.roundness;
        const Cloth_sample backing_sample = Cloth_sample::lying(yarn.fiber, float3(backing), float3(1.0F, 0.0F, 0.0F), float3(0.0F, 0.0F, 1.0F), 0.0F, packing, 0U);
        const float pressed = metal::sqrt(middle.flatness.value);
        const float width = average_yarn_width(yarn) * middle.girth.value;
        const float exposed = metal::min(1.0F, narrow * pressed / width);
        const float rounding = yarn_rounding(yarn, middle.flatness.value, exposed);
        const float2 crimp = M_PI_4_F * metal::min(pressed * width / pitch, 1.0F);
        const float3 spread_power(0.5F * (rounding + 0.5F * crimp * crimp), 0.0F);
        return with<&Cloth_sample::open, &Cloth_sample::power>(backing_sample, sheltered(canopy, density), backing_sample.power + spread_power) * share;
    };
    const auto projected_cover = [&](const Nap_lie lie, const Dual<2> standing) {
        const float span = metal::length(float3(lie.lean, M_SQRT2_F * nap.disorder));
        const Dual<2> slope(span, (lie.lean * lie.change) * safe_div(1.0F, span));
        const Dual<2> arc = standing * slope + tufts.looped * tufts.reach * narrow + tufts.bow * narrow;
        const Dual<2> layers = diameter * (0.25F * M_PI_F * diameter + arc) / (pitch.x * pitch.y);
        return mix(saturate(layers), -expm1(-layers), metal::saturate(tufts.scatter + tufts.gathering));
    };

    const auto sheared = [&](const float2 at, const float pixel) { return figure.drawn() ? mix(Dual<2>(1.0F), shorn, figure.inside(at, pixel)) : Dual<2>(1.0F); };

    const auto near = [&](const float2 point, const metal::float2x2 footprint) {
        const float pixel = metal::max(metal::length(footprint[0]), metal::length(footprint[1]));
        const Nap_lie lie = nap.lying(point, pixel);
        const float2 cell = metal::floor(point / pitch);
        const float canopy = nap.length * lie.upright().value * sheared(point, pixel).value * wale(wale_at(point), pixel).level.value;
        const float density = projected_cover(lie, canopy).value;
        const float depth = metal::length(float2(pixel, yarn.fiber.diameter));
        const auto broadest = [&]() -> Pile_wale {
            constexpr float peak = M_SQRT2_F / Yarn_irregularity::deviation;
            const float girth = lognormal(shared * yarn.unevenness, peak);
            const float flatness = (1.0F - tufts.compression) / metal::mix(1.0F, girth * girth, tufts.compression);
            return {0.0F, girth, flatness, 1.0F + shared * tufts.height_spread * peak, 1.0F};
        };
        const Pile_wale limit = shared > 0.0F ? broadest() : middle;
        const float reach = nap.length * limit.cut.value * (1.0F + triangular * spread_height) + wandering(limit).value + thickness(limit).value + pixel;
        const float2 margin = reach / pitch + 0.5F * (tufts.scatter + tufts.gathering * members);
        const uint window = 2U * uint(metal::clamp(metal::ceil(metal::max(margin.x + tufts.stagger, margin.y)), 1.0F, float(material_tuft_reach))) + 1U;
        const Pile_canopy layers = fold(Steps<widest * widest>(nap.length > 0.0F ? window * window : 0U), Pile_canopy{}, [&](const uint index, const Pile_canopy held_layers) {
            const float2 place = cell + float2(float(index % window), float(index / window)) - float(window / 2U);
            const float2 clump = metal::floor(place / members);
            const uint4 key = grid.key(place, seed, 1U);
            const float4 draw = unit_draws(key);
            const auto rooted = [&](const float2 apart, const float2 root, const Pile_wale lot, const Pile_band band) -> Pile_canopy {
                const auto clump_key = [&] { return grid.key(members * clump, seed, 2U); };
                const uint4 clumped = shared_lean ? clump_key() : uint4(0U);
                const float4 form = unit_draws(pcg(key));
                const float length = nap.length * metal::mix(tufts.trodden, 1.0F, float(form.w < nap.cover)) * metal::max(1.0F + spread_height * triangular * triangular_quantile(draw.z), 0.0F)
                                     * band.level.value * sheared(root, pixel).value;
                const float2 common = shared_lean ? together.x * spread(unit_draws(clumped.xy)) : float2(0.0F);
                const float2 individual = together.y > 0.0F ? together.y * spread(form.xy) : float2(0.0F);
                const float2 tilt = nap.lying(root, pixel).lean + common + individual;
                const float stand = metal::rsqrt(1.0F + metal::length_squared(tilt)) * length;
                const bool looped = tufts.looped >= 1.0F || (tufts.looped > 0.0F && unit_draws(pcg(uint3(key.x, 3U, seed))).x < tufts.looped);
                const float angle = math_tau * form.z;
                const float2 way = looped ? bearing(angle) : float2(0.0F);
                const float bow = tufts.bow * narrow * (2.0F * draw.w - 1.0F);
                const float2 carry = stand * tilt + (looped ? float2(0.0F) : apart);
                const float2 crown = looped ? carry + bow * float2(-way.y, way.x) : carry;
                const float2 base = tufts.reach * narrow * way;
                const auto grown = [&]() -> Pile_canopy {
                    const float flatness = lot.flatness.value;
                    const material_yarn pile =
                        with<&material_yarn::fiber, &material_yarn::diameter, &material_yarn::unevenness>(yarn, spun_fiber(lot), yarn.diameter * lot.girth.value, separate * yarn.unevenness);
                    const auto curve = [&](const Dual<2> u) -> Yarn_crest {
                        const Dual<2> arch = 4.0F * u * (1.0F - u);
                        const Dual<2> rate = 4.0F * (1.0F - 2.0F * u);
                        return {
                            root.x + crown.x * arch + base.x * (u - 0.5F),
                            root.y + crown.y * arch + base.y * (u - 0.5F),
                            stand * arch,
                            0.5F * pile.diameter,
                            crown.x * rate + base.x,
                            crown.y * rate + base.y,
                            stand * rate
                        };
                    };
                    const Yarn_path path = looped ? sample_yarn_crest<8U>(curve, Dual<2>::variable(point.x, 0), Dual<2>::variable(point.y, 1), 0.0F, 1.0F, length, flatness, footprint, key.x)
                                                  : sample_cut_tuft(pile, flatness, tufts.splay, point - root, carry, stand, angle, bow, key.x);
                    const Yarn_section section = yarn_section(pile, path, footprint);
                    const auto included = [&]() -> Pile_canopy {
                        const Dual<2> prior = held_layers.cloth.area();
                        const Dual<2> behind = prior.value > 0.0F ? held_layers.height / prior : Dual<2>();
                        const Dual<2> front = smoothstep(-0.5F, 0.5F, (section.height - behind) / depth);
                        const Dual<2> own = section.area() * smoothstep(-0.5F, 0.5F, section.height / depth);
                        const Dual<2> kept = 1.0F - own * front;
                        const Dual<2> seen = own * (1.0F - prior * (1.0F - front));
                        const auto lit = [&]() -> Pile_canopy {
                            const uint group = shared_lean ? clumped.z : clump_key().z;
                            const float2 color = unit_draws(pcg(uint3(group, seed, 5U)).xy);
                            const float3 spun = color.x < heather_share ? sett_mean(rows, row_yarns, float3(heather), dyes, place.y + float2(0.0F, 1.0F)) : float3(yarn.color);
                            const float3 dyed = spun * lot.shade * lognormal(separate * yarn.shade, normal_quantile(color.y));
                            const Cloth_sample sample = shade_yarn_section(pile, section, dyed, footprint);
                            const auto exposed = with<&Cloth_sample::open>(sample, sheltered(metal::max(canopy - sample.height, 0.0F), density));
                            return {held_layers.cloth * kept + exposed * seen, held_layers.height * kept + section.height * seen};
                        };
                        return seen.value > 0.0F ? lit() : held_layers;
                    };
                    return section.cover > 0.0F && section.height.value > -0.5F * depth ? included() : held_layers;
                };
                const float thickest = thickness(lot).value;
                const float clearance = (looped ? 0.5F * tufts.reach * narrow : metal::abs(bow)) + 2.0F * yarn.wander * yarn.diameter * lot.girth.value + thickest + pixel;
                const bool near_enough = metal::length_squared(segment_offset(point, root, root + crown)) < clearance * clearance;
                const bool seen = held_layers.cloth.cover < 1.0F || stand + thickest + 0.5F * depth > held_layers.height.value;
                return near_enough && length > 0.0F && seen ? grown() : held_layers;
            };
            const float2 even = float2(place.x + 0.5F + tufts.stagger * (place.y - 2.0F * metal::floor(0.5F * place.y)), place.y + 0.5F) + tufts.scatter * (draw.xy - 0.5F);
            const float2 apart = tufts.gathering * (even - members * (clump + 0.5F)) * pitch;
            const float2 root = even * pitch - apart;
            const auto nearby = [&] {
                const Pile_wale lot = spacing > 0.0F ? wale_at(root) : middle;
                const Pile_band band = wale(lot, 0.0F);
                return band.standing.value > 0.0F ? rooted(apart, root, lot, band) : held_layers;
            };
            return metal::distance(point, root) < reach + metal::length(apart) ? nearby() : held_layers;
        });
        return layers.cloth + ground(1.0F - layers.cloth.area(), canopy, density);
    };
    const Nap_lie central = nap.lying(held.stock.point.xy, held.stock.footprint());
    const auto far = [&](const float width) {
        const float2 point = held.stock.point.xy;
        const Pile_band band = wale(middle, projected_pixel.x);
        const Nap_tuft tuft = nap.tufted(point, width, central);
        const auto variation = [&](const uint stream, const float size, const float deviation) {
            const Dual<2> dye = gradient_noise(branch(seed, stream))(point / size, width / size);
            const float visible = metal::saturate(1.0F - dye.variance / (noise_deviation * noise_deviation));
            return deviation * (dye.value / noise_deviation - 0.5F * deviation * visible);
        };
        const float span = metal::max(1.0F, (metal::abs(held.stock.dx.y) + metal::abs(held.stock.dy.y)) / pitch.y);
        const float2 range = point.y / pitch.y + 0.5F * span * float2(-1.0F, 1.0F);
        const float3 spun = metal::mix(float3(yarn.color), sett_mean(rows, row_yarns, float3(heather), dyes, range), heather_share);
        const float tone = variation(5U, metal::max(nap.clump, narrow), separate * yarn.shade) + variation(4U, narrow, yarn.fiber.mottle);
        const float3 color = average_yarn_color(yarn, spun) * (middle.shade * metal::exp(tone));
        const Dual<2> upright = tuft.lie.upright();
        const Dual<2> projected = nap.length * metal::mix(tufts.trodden, 1.0F, nap.cover) * upright;
        const Dual<2> standing = projected * band.level * sheared(point, width);
        const Dual<2> density = standing.value > 0.0F ? projected_cover(tuft.lie, standing) : Dual<2>();
        const Dual<2> rise = standing * max(1.0F + tuft.rise * (spread_height / noise_deviation), Dual<2>());
        const Dual<2> visible = band.standing * density;
        const material_fiber fiber = spun_fiber(middle);
        const Cloth_sample canopy =
            Cloth_sample::lying(fiber, color, float3(tuft.lie.lean, 1.0F) * upright.value, metal::normalize(float3(-rise.slope, 1.0F)), rise, 0.5F * fiber.roundness * fiber.roundness, 0U);
        const float flatness = middle.flatness.value;
        const float rounding = yarn_rounding(yarn, flatness, metal::min(1.0F, narrow / diameter.value));
        const float side = 1.0F - upright.value * metal::saturate(1.0F - fiber.diameter / (middle.girth.value * yarn.diameter));
        const float edge_power = rounding * metal::mix(side * side, 1.0F, tufts.looped) * canopy.normal.z * canopy.normal.z;
        const float2 cross(-tuft.lie.lean.y, tuft.lie.lean.x);
        const float2 across = safe_normalize(cross);
        const float3 rounded = metal::length_squared(across) > 0.0F ? float3(across * across, across.x * across.y) : float3(0.5F, 0.5F, 0.0F);
        const float fan = together.x * nap.clump * upright.value * (spacing > 0.0F ? metal::sqrt(flatness) : 1.0F) * canopy.normal.z;
        const metal::float2x2 hidden = tuft.rise.slope_covariance * (fan * fan);
        const float3 tips(hidden[0].x, hidden[1].y, hidden[0].y);
        return with<&Cloth_sample::power>(canopy, canopy.power + tips + edge_power * rounded) * visible + ground(1.0F - visible, standing.value, density.value);
    };
    const float lean = metal::length(central.lean);
    const Dual<2> spread_central(lean, (central.lean * central.change) * safe_div(1.0F, lean));
    const Dual<2> reach = nap.length * central.upright() * (0.5F * spread_central + nap.disorder) + wandering(middle) + tufts.scatter * narrow + 0.5F * tufts.gathering * nap.clump + thickness(middle);
    const Dual<2> statistical = smoothstep(0.75F, 1.0F, reach / (float(material_tuft_reach) * narrow));
    return hairs(sample_filtered_cloth<2U>(held.stock, narrow, near, far, statistical).over(held, 0.0F));
}

#endif
