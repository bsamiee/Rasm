#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/nap.h"
#include "graphics/materials/structure/tufts.h"
#include "graphics/shading/fields/section.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "hairs.h"
#include "yarn.h"
#include "yarn_order.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(relief) material_carving {
    material_guide figure PARAMETER(parameter_unit_meter, -1.0F, 1.0F, "Distance from the edge of the drawing worked into the pile, below 0 inside. None where it follows no field");
    float length PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Length of the pile inside the drawing over the length around it") USUAL(0.2F, 1.0F);
    float looped PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of closed loops inside the drawing");
    float inlaid PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the tufts inside the drawing made of the second yarn");
    float groove PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of the groove shears cut along the edge of the drawing") USUAL(0.0F, 0.01F);
    float depth PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its length the pile loses in the middle of that groove") USUAL(0.2F, 0.7F);
} material_carving;

typedef struct SUBJECT(form) material_foundation {
    float knot PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Height of the knots that hold the pile, 0 for a cloth or a glue that holds it") USUAL(0.0F, 0.003F);
    float weft PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Thickness of the wefts, which show between two rows of knots") USUAL(0.0002F, 0.002F);
    float warp PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Thickness of the warps left bare where the wefts wear through, 0 for a cloth that never does") USUAL(0.0003F, 0.002F);
    packed_float3 warps COLOR("Color of the warps, linear Rec.709");
} material_foundation;

typedef struct ROLE(substance, 0.1F) SUBJECT(form) material_pile {
    material_yarn yarn MEANING("Yarn a tuft or a loop is made of");
    material_tufts tufts;
    material_nap nap MEANING("Length and lie of the pile, tufts within a clump leaning together");
    field_pressing wale MEANING("Ridge the pile is cut to across its rows, in meters, its depth standing for a full length of pile. None leaves it level");
    material_carving carving;
    material_hairs hairs;
    material_foundation foundation;
    material_guide worn PARAMETER(
        parameter_unit_meter, 0.0F, 0.3F, "Depth feet have rubbed off from the tips down: the pile, then its knots, then the wefts, until the warps stand bare. None leaves it whole");
    packed_float3 backing COLOR("Color of the ground cloth or of the wefts, linear Rec.709");
    simd_float2 weave PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Distance between the yarns of that cloth, 0 for a plain sheet") USUAL(0.0003F, 0.004F);
    packed_float3 heather COLOR("Color of a second yarn");
    float heather_share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the tufts made of it");
    float heather_run PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Length of yarn before that color changes back along a row, 0 for single tufts") USUAL(0.0F, 0.5F);
    material_yarn_order rows MEANING("Order of the second yarn along the rows, none for its usual color");
    material_yarn_dye_rows dyes MEANING("Dyes the order names");
    float matted PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far feet have pressed the pile to its trodden length and tangled its strands");
    float wet PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Water held between the fibers, which draws the tips of a tuft into points");
    uint32_t seed SEED("Draw of the pile");
#ifdef __METAL_VERSION__
    auto ridged() const -> bool { return wale.pitch.x > 0.0F && wale.depth != 0.0F; }

    auto ribs() const -> float2 { return ridged() ? metal::max(metal::rint(float2(wale.pitch.x / tufts.pitch.x, tufts.pitch.x / wale.pitch.x)), 1.0F) : float2(1.0F); }

    auto pitch() const -> float2;

    auto repeat() const -> float2;

    auto spacings() const -> metal::array<Pattern_steps, 3>;
#endif
    STAGE
} material_pile;

#ifdef __METAL_VERSION__

#include "graphics/materials/structure/ridges.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

MEANING("Distance between tufts as they fill the wales, which keep their own") inline auto material_pile::pitch() const -> float2 {
    const float2 rib = ribs();
    return ridged() ? float2(wale.pitch.x * rib.y / rib.x, tufts.pitch.y) : float2(tufts.pitch);
}

MEANING("Tufts across and along the rows after which the pile comes round again") inline auto material_pile::repeat() const -> float2 {
    return float2(ribs().x, float(yarn_repeat(2U, uint(order_extent(rows).yarns))));
}

inline auto material_pile::spacings() const -> metal::array<Pattern_steps, 3> {
    return {
        {grid_steps(pitch() * repeat()), grid_steps(2.0F * weave), Pattern_steps{float2(nap.swaths.active() ? 2.0F * nap.swaths.width : 0.0F, 0.0F), float2(0.0F), nap.swaths.direction + M_PI_2_F}}
    };
}

inline auto material_pile::operator()(const Surface_state held) const -> Surface_state {
    const bool walled = ridged();
    const float2 rib = ribs();
    const Lattice_repeat grid = Lattice_repeat::fitted(held.period, pitch(), repeat());
    const float2 woven = Lattice_repeat::fitted(held.period, weave, float2(2.0F)).pitch;
    const float wide = rib.x * grid.pitch.x / rib.y;
    const field_pressing ridge =
        with<&field_pressing::pitch, &field_pressing::origin>(wale, packed_float2(wide, 0.0F), packed_float2(wale.origin.x + metal::fract(0.5F * (rib.y - 1.0F)) * wide, wale.origin.y));
    const float narrow = metal::min(grid.pitch.x, grid.pitch.y);
    const bool drawn = carving.figure.field != 0U;
    const material_nap combed = nap.closing(held.period).wetted(wet);
    const material_tufts soaked = tufts.wetted(wet);
    const material_tufts trod = with<&material_tufts::disorder, &material_tufts::droop, &material_tufts::crimp>(
        soaked, soaked.disorder + matted, metal::mix(soaked.droop, 1.0F, matted), metal::length(float2(soaked.crimp * (1.0F + matted), yarn.wander)));
    const float longest = nap.length * metal::mix(1.0F, tufts.trodden, matted);
    const Tuft_yarn spun{yarn.diameter, yarn.looseness, yarn.fiber.diameter};
    const float crowding = trod.crowding(yarn.diameter, grid.pitch);
    const float packing = 0.5F * yarn.fiber.roundness * yarn.fiber.roundness;
    const float peak = walled ? metal::max(drawn_section(ridge.corners.first, ridge.corners.count, 0.0F).levels().y * ridge.depth / nap.length, 0.0F) : 1.0F;
    const float tallest = peak * (drawn ? metal::max(carving.length, 1.0F) : 1.0F);
    const float2 center = held.stock.point.xy;
    const metal::float2x2 across(held.stock.dx.xy, held.stock.dy.xy);

    const Dual<2> abraded = plane_field(held.stock, held.surroundings.worn);
    const bool rubbed = worn.stated() || abraded.value > 0.0F;

    struct Cut {
        Dual<2> length;
        float inside;
        Dual<2> spent MEANING("Meters rubbed off below the foot of the pile");
    };

    const auto stock_at = [&](const float2 at, const float width) { return held.stock.shifted(float3(at - center, 0.0F)).widened(width / held.stock.footprint()); };
    const auto worked_at = [&](const float2 at, const float width) -> Cut {
        const Surface_location there = stock_at(at, width);
        const auto carved = [&]() -> Cut {
            const Dual<2> edge = carving.figure(there);
            const Dual<2> inside = plane_field(there, shape_coverage(edge));
            const auto grooved = [&] {
                const float reach = 0.5F * metal::max(carving.groove, width);
                const Dual<2> away = abs(plane_field(there, edge)) * (1.0F / reach);
                return 1.0F - (carving.depth * carving.groove / (2.0F * reach)) * (1.0F - smoothstep(0.0F, 1.0F, away));
            };
            const Dual<2> shorn = mix(Dual<2>(1.0F), carving.length, inside);
            return {(carving.groove * carving.depth > 0.0F ? shorn * grooved() : shorn) * peak, inside.value, 0.0F};
        };
        const auto shortened = [&](const Cut whole) -> Cut {
            const Dual<2> stated = worn.stated() ? worn(there) : Dual<2>();
            const Dual<2> trodden = with<&Dual<2>::variance>(plane_field(there, stated), stated.variance);
            const Dual<2> taken = with<&Dual<2>::value, &Dual<2>::variance>(abraded, abraded.value + metal::dot(abraded.slope, at - center), held.surroundings.worn.variance);
            const Dual<2> depth = max(trodden, 0.0F) + max(taken, 0.0F);
            return {min(whole.length, max(tallest - depth * (1.0F / longest), 0.0F)), whole.inside, max(depth - longest * tallest, 0.0F)};
        };
        const Cut whole = drawn ? carved() : Cut{peak, 0.0F, 0.0F};
        return rubbed ? shortened(whole) : whole;
    };
    const auto ridging = [&](const float2 at, const float width) {
        const Dual<2> rise = ridge(Dual<2>(at.x, float2(width, 0.0F)), Dual<2>(at.y, float2(0.0F, width)), ridge.corners.first);
        return max(rise.pulled_back(metal::float2x2(1.0F / width)) * (1.0F / nap.length), 0.0F);
    };
    const auto cut_at = [&](const float2 at, const float width) -> Cut {
        const Cut worked = worked_at(at, width);
        return walled ? Cut{min(worked.length, ridging(at, width)), worked.inside, worked.spent} : worked;
    };
    const float2 period = held.period.length;
    const auto swept = [&](const float2 at, const float width) {
        const Surface_location there = stock_at(at, width);
        return combed.lying(there, Nap_ground::flat(there));
    };
    const auto growing = [&](const Cut cut, const float2 lean) -> Tuft_growth {
        return {lean, nap.disorder, longest * cut.length.value, metal::mix(tufts.looped, carving.looped, cut.inside), nap.cover};
    };
    const auto dyed = [&](const Tuft tuft, const float width) {
        const float2 place = grid.wrapped(tuft.place);
        const float used = metal::max(2.0F * nap.length + tufts.reach * grid.pitch.y, narrow);
        const float run = metal::max(metal::rint(heather_run / used), 1.0F);
        const float shift = metal::floor(run * unit_draws(grid.key(float2(place.x, 0.0F), seed, 7U)).x);
        const float stretch = unit_draws(grid.key(float2(place.x, metal::floor((place.y + shift) / run)), seed, 8U)).x;
        const float2 own = unit_draws(tuft.key.x, seed, 9U).xy;
        const bool second = stretch < heather_share || (drawn && own.x < carving.inlaid * worked_at(tuft.center, width).inside);
        const float3 color = second ? order_color(rows, float3(heather), dyes, tuft.place.y + float2(0.0F, 1.0F)) : float3(yarn.color);
        return color * lognormal(yarn.shade, normal_quantile(own.y));
    };
    const auto blended = [&](const Cut cut, const float2 range) {
        const float share = 1.0F - (1.0F - heather_share) * (1.0F - carving.inlaid * cut.inside);
        return average_yarn_color(yarn, metal::mix(float3(yarn.color), order_color(rows, float3(heather), dyes, range), share));
    };
    const auto shaded = [&](const Cloth_sample sample, const float depth) {
        const float lost = nap.lost(crowding * depth);
        const float3 color = metal::saturate(sample.color);
        const float brightest = metal::max3(color.r, color.g, color.b);
        const float kept = metal::max(1.0F - brightest * lost, FLT_EPSILON);
        return with<&Cloth_sample::color, &Cloth_sample::open>(sample, color * (kept / metal::max(1.0F - color * lost, FLT_EPSILON)), metal::saturate((1.0F - lost) / kept));
    };

    struct Bed {
        Cloth_sample knot;
        Dual<2> tied MEANING("Share of the place under knots");
        float left MEANING("Share of the wefts that still hold");
        float depth MEANING("Meters from the top of the knots down to the wefts");
    };

    const float2 knotted = 0.5F * float2(grid.pitch.x, metal::max(grid.pitch.y - foundation.weft, 0.25F * grid.pitch.y));
    const float warped = woven.x > 0.0F ? woven.x : 0.5F * grid.pitch.x;
    const auto standing = [&](const float height, const Dual<2> spent, const float width) {
        const float spread = 1.75F * metal::max(metal::sqrt(spent.variance + metal::length_squared(spent.slope) * width * width / 12.0F), FLT_MIN);
        return spent.value > 0.0F ? metal::smoothstep(-spread, spread, height - spent.value) : 1.0F;
    };
    const auto founded = [&](const Bed bed, const float2 at, const float width, const float depth) __attribute__((always_inline)) -> Cloth_sample {
        const float finest = metal::min(woven.x, woven.y);
        const float seen = finest > 0.0F ? frequency_clamp(width / finest) : 0.0F;
        const auto crossing = [&] { return (0.25F * finest * seen) * (cospi(Dual<2>::variable(at.x, 0) / woven.x) * cospi(Dual<2>::variable(at.y, 1) / woven.y)); };
        const Dual<2> rise = (seen > 0.0F ? crossing() : Dual<2>()) - foundation.knot;
        const float hidden = finest > 0.0F ? 0.0625F * (0.25F * M_PI_F * M_PI_F) * (1.0F - seen * seen) : 0.0F;
        const Cloth_sample cloth = Cloth_sample::lying(yarn.fiber, float3(backing), float3(1.0F, 0.0F, 0.0F), metal::normalize(float3(-rise.slope, 1.0F)), rise, packing, 0U);
        const Cloth_sample wefts = shaded(with<&Cloth_sample::power>(cloth, cloth.power + float3(hidden, hidden, 0.0F)), depth);
        const float steep = safe_div(bed.depth, foundation.weft);
        const auto threadbare = [&] {
            const float away = at.x - (metal::floor(at.x / warped) + 0.5F) * warped;
            const float resolved = frequency_clamp(width / foundation.warp);
            const float half_width = 0.5F * foundation.warp;
            const float strip = metal::mix(metal::min(foundation.warp / warped, 1.0F), metal::smoothstep(-0.5F, 0.5F, (half_width - metal::abs(away)) / width), resolved);
            const float offset = metal::clamp(away / half_width, -1.0F, 1.0F);
            const Dual<2> round(half_width * (metal::mix(2.0F / 3.0F, 1.0F - offset * offset, resolved) - 1.0F) - foundation.knot - foundation.weft, float2(-2.0F * resolved * offset, 0.0F));
            const Cloth_sample warps = Cloth_sample::lying(yarn.fiber, float3(foundation.warps), float3(0.0F, 1.0F, 0.0F), metal::normalize(float3(-round.slope, 1.0F)), round, packing, 0U);
            const float unseen = 4.0F / 3.0F * (1.0F - resolved * resolved);
            return shaded(with<&Cloth_sample::power>(warps, warps.power + float3(unseen, 0.0F, 0.0F)), depth) * ((1.0F - bed.left) * strip);
        };
        const Cloth_sample held_by = with<&Cloth_sample::open>(wefts, wefts.open * (metal::sqrt(1.0F + steep * steep) - steep)) * bed.left;
        const Cloth_sample lower = (bed.left < 1.0F ? held_by + threadbare() : held_by) * (1.0F - bed.tied);
        return bed.tied.value > 0.0F ? shaded(bed.knot, depth) * bed.tied + lower : lower;
    };
    const auto rooted = [&](const float2 at, const float width, const float depth) __attribute__((always_inline)) -> Cloth_sample {
        const auto tied = [&]() -> Bed {
            const Tuft own = trod.over(at, grid, seed);
            const float2 away = at - trod.middle(own.place) * grid.pitch;
            const Dual<2> x = Dual<2>::variable(away.x, 0) * (1.0F / knotted.x);
            const Dual<2> y = Dual<2>::variable(away.y, 1) * (1.0F / knotted.y);
            const float spent = worked_at(own.center, width).spent.value;
            const Dual<2> round = max(1.0F - x * x, 0.0F) * max(1.0F - y * y, 0.0F);
            const Dual<2> rise = min(foundation.knot * (round - 1.0F), Dual<2>(-spent));
            const float3 tangent = metal::normalize(float3(1.0F, 0.0F, rise.slope.x));
            const Cloth_sample knot = Cloth_sample::lying(yarn.fiber, dyed(own, width), tangent, metal::normalize(float3(-rise.slope, 1.0F)), rise, packing, own.key.x);
            const Dual<2> cover = spent < foundation.knot ? smoothstep(-0.5F, 0.5F, (1.0F - abs(y)) * (knotted.y / width)) : Dual<2>(0.0F);
            return {knot, cover, 1.0F, metal::max(foundation.knot - spent, 0.0F)};
        };
        const Bed bed = foundation.knot > 0.0F ? tied() : Bed{{}, 0.0F, 1.0F, 0.0F};
        const float2 line(at.x, metal::rint(at.y / grid.pitch.y) * grid.pitch.y);
        const float left = foundation.warp > 0.0F && rubbed ? standing(foundation.knot + foundation.weft, worked_at(line, width).spent, width) : 1.0F;
        return founded(with<&Bed::left>(bed, left), at, width, depth);
    };
    const auto averaged = [&](const Cut cut, const float3 color, const float width, const float depth) __attribute__((always_inline)) -> Cloth_sample {
        const auto tied = [&]() -> Bed {
            const float kept = metal::max(foundation.knot - cut.spent.value, 0.0F);
            const float2 steep = kept / knotted;
            const Cloth_sample flat =
                Cloth_sample::lying(yarn.fiber, color, float3(1.0F, 0.0F, 0.0F), float3(0.0F, 0.0F, 1.0F), metal::min(-5.0F / 9.0F * foundation.knot, -cut.spent.value), packing, 0U);
            const Cloth_sample knots = with<&Cloth_sample::power>(flat, flat.power + float3(32.0F / 45.0F * steep * steep, 0.0F));
            return {knots, standing(foundation.knot, cut.spent, width) * 2.0F * knotted.y / grid.pitch.y, 1.0F, kept};
        };
        const Bed bed = foundation.knot > 0.0F ? tied() : Bed{{}, 0.0F, 1.0F, 0.0F};
        return founded(with<&Bed::left>(bed, foundation.warp > 0.0F ? standing(foundation.knot + foundation.weft, cut.spent, width) : 1.0F), center, width, depth);
    };
    const auto searched = [&](const float2 at, const float width) {
        const Nap_lie lie = swept(at, width);
        const float astray = combed.astray(lie, Nap_ground::flat(stock_at(at, width)), longest * tallest, [&](const float2 step) { return swept(at + step, width); });
        const Tuft_growth most{lie.lean, nap.disorder + astray / 3.0F, longest * tallest, drawn ? metal::max(tufts.looped, carving.looped) : tufts.looped, nap.cover};
        return trod.around(at, grid, most, spun, width, seed);
    };

    const auto near = [&](const float2 point, const metal::float2x2 footprint) -> Cloth_sample {
        struct Canopy {
            Cloth_sample cloth;
            Dual<2> clear;
        };

        const float pixel = metal::max(metal::length(footprint[0]), metal::length(footprint[1]));
        const auto grown = [&](const float2 at, const uint4 key) {
            const Surface_location there = stock_at(at, pixel);
            return growing(worked_at(at, pixel), combed.rooted(there, Nap_ground::flat(there), key));
        };
        const auto shorn = [&](const Tuft tuft, const Tuft_strand strand) __attribute__((always_inline)) -> Tuft_strand {
            return walled ? strand.shortened(metal::saturate(safe_div(longest * ridging(strand.planted(tuft), pixel).value, tuft.growth.length))) : strand;
        };
        const Tuft_search search = searched(point, pixel);
        const Tuft_layers<> layers = search.highest(point, grown, shorn);
        const Cut here = cut_at(point, pixel);
        const Nap_lie lie = swept(point, pixel);
        const float crown = longest * here.length.value * lie.upright().value;
        const float contrast = metal::sqrt(search.share());
        const material_fiber fiber = with<&material_fiber::mottle>(yarn.fiber, yarn.fiber.mottle * contrast);
        const Canopy seen = search.descended(
            point,
            grown,
            layers,
            Canopy{{}, 1.0F},
            [&](const Canopy above, const Found_strand found) __attribute__((always_inline)) -> Canopy {
                const Tuft_strand strand = found.strand;
                const auto at = found.course;
                const float diameter = 2.0F * strand.radius;
                const material_yarn own = with<&material_yarn::fiber, &material_yarn::diameter, &material_yarn::plies, &material_yarn::shade, &material_yarn::wander>(
                    yarn, fiber, diameter, tufts.strands > 1U ? 0U : yarn.plies, yarn.shade * contrast, 0.0F);
                const float end = strand.looped ? 0.0F : metal::saturate(1.0F - fiber.diameter / diameter) * (1.0F - metal::smoothstep(0.0F, diameter * metal::rsqrt(strand.flatness), at.reached));
                const Yarn_path path{
                    .along = at.along,
                    .forward = at.beyond,
                    .across = at.across,
                    .heading = at.heading,
                    .lift = at.lift,
                    .flatness = strand.flatness,
                    .radius = at.radius,
                    .crest = at.held,
                    .key = strand.key,
                    .lay = at.lay,
                    .cut = end
                };
                const Yarn_section section = yarn_section(own, path, footprint).covered(strand.share);
                const auto laid = [&]() -> Canopy {
                    const Cloth_sample sample = shaded(shade_yarn_section(own, section, dyed(found.tuft, pixel), footprint), metal::max(crown - section.height.value, 0.0F));
                    const Dual<2> area = section.area();
                    return {above.cloth + with<&Cloth_sample::element>(sample, found.tuft.yarn) * (above.clear * area), above.clear * (1.0F - area)};
                };
                return section.cover > 0.0F && above.clear.value > 0.0F ? laid() : above;
            },
            shorn);
        const auto deeper = [&] {
            const float row = metal::floor(point.y / grid.pitch.y);
            const float3 tangent = metal::normalize(float3(lie.lean, 1.0F));
            const Cloth_sample rest = Cloth_sample::lying(yarn.fiber, blended(here, row + float2(0.0F, 1.0F)), tangent, float3(0.0F, 0.0F, 1.0F), layers.beneath, packing, 0U);
            return shaded(rest, metal::max(crown - layers.beneath, 0.0F)) * (seen.clear * (1.0F - layers.passed));
        };
        const Cloth_sample pile = layers.passed < 1.0F ? seen.cloth + deeper() : seen.cloth;
        const Dual<2> bare = seen.clear * layers.passed;
        return bare.value > 0.0F ? pile + rooted(point, pixel, crown) * bare : pile;
    };

    const auto far = [&](const float width) -> Cloth_sample {
        constexpr float turned = 0.40824829F;

        struct Shown {
            float3 color;
            float open;
            float height;
        };

        const Nap_tuft tuft = combed.tufted(held.stock, Nap_ground::flat(held.stock));
        const Cut whole_cut = cut_at(center, width);
        const float mean = whole_cut.length.value;
        const float grown = mean > 0.0F ? mean * mean / (mean * mean + whole_cut.length.variance) : 0.0F;
        const Cut cut{whole_cut.length * safe_div(1.0F, grown), whole_cut.inside, whole_cut.spent};
        const Dual<2> upright = tuft.lie.upright();
        const Dual<2> crown = longest * cut.length * upright;
        const float2 lean = tuft.lie.lean * safe_div(metal::sin(nap.turning), nap.turning, 1.0F);
        const float clumps = frequency_clamp(width / nap.clump);
        const Tuft_growth growth =
            with<&Tuft_growth::disorder>(growing(cut, lean), metal::length(float2(nap.disorder * metal::sqrt(1.0F - clumps * clumps), turned * nap.turning * metal::length(tuft.lie.lean))));
        const Tuft_canopy canopy = trod.canopy(center, across, grid, growth, crown * metal::mix(tufts.trodden, 1.0F, nap.cover), spun);
        const auto variation = [&](const uint stream, const float size, const float deviation) {
            const Dual<2> dye = gradient_noise(branch(seed, stream)).repeating(period, float2(size))(center, width);
            const float visible = metal::saturate(1.0F - dye.variance);
            return deviation * (dye.value - 0.5F * deviation * visible);
        };
        const float tone = variation(5U, metal::max(nap.clump, narrow), yarn.shade) + variation(4U, narrow, yarn.fiber.mottle);
        const float rows_seen = metal::max(1.0F, (metal::abs(held.stock.dx.y) + metal::abs(held.stock.dy.y)) / grid.pitch.y);
        const float3 color = blended(cut, center.y / grid.pitch.y + 0.5F * rows_seen * float2(-1.0F, 1.0F)) * metal::exp(tone);
        const Shown shown = canopy.descended(Shown{}, [&](const Shown sum, const float share, const float level) -> Shown {
            const float height = level * canopy.stand.value;
            const Cloth_sample at = shaded(with<&Cloth_sample::color>(Cloth_sample{}, color), metal::max(crown.value - height, 0.0F));
            return {sum.color + share * at.color, sum.open + share * at.open, sum.height + share * level};
        });
        const float filled = canopy.covered();
        const float whole = safe_div(1.0F, filled);
        const float strand = trod.width(yarn.diameter);
        const float dome = 0.5F * strand * (1.0F - tufts.compression) * (0.95F - 0.165F / metal::max(canopy.layers, 1.0F));
        const Dual<2> rise = canopy.stand * (shown.height * whole) * max(1.0F + tuft.rise * (tufts.unevenness * noise_reach), 0.0F) + dome;
        const float slope = metal::length(lean);
        const float2 way = safe_normalize(lean);
        const float coherence = (1.0F - growth.looped) * slope * metal::rsqrt(slope * slope + 2.0F * trod.disorder * trod.disorder + growth.disorder * growth.disorder + FLT_MIN);
        const float steep = metal::min(safe_div(canopy.lay.y, canopy.lay.x, 2.0F), 2.0F);
        const float rounding = yarn_rounding(with<&material_yarn::diameter>(yarn, strand), 1.0F - tufts.compression, 1.0F);
        const float along = steep * steep * coherence * coherence;
        const float around = 0.5F * (steep * steep - along + rounding);
        const float3 power(along * way.x * way.x + around, along * way.y * way.y + around, along * way.x * way.y);
        const material_fiber loose = with<&material_fiber::disorder>(yarn.fiber, metal::length(float2(yarn.fiber.disorder, 1.0F - coherence)));
        const float3 tangent = safe_normalize(float3(way * canopy.lay.x, canopy.lay.y));
        const Cloth_sample laid = Cloth_sample::lying(loose, shown.color * whole, tangent, metal::normalize(float3(-rise.slope, 1.0F)), rise, packing, 0U);
        const Dual<2> cover = canopy.ground * (filled * grown);
        return with<&Cloth_sample::power, &Cloth_sample::open>(laid, laid.power + power + float3(canopy.hidden, 0.0F), shown.open * whole) * cover
               + averaged(whole_cut, color, width, crown.value) * (1.0F - cover);
    };

    const float width = held.stock.footprint();
    const float beyond = metal::smoothstep(0.75F, 1.0F, searched(center, width).breadth);
    const Surface_state napped = hairs(sample_filtered_cloth<2U>(held.stock, narrow, near, far, beyond).over(held, foundation.knot + foundation.weft + foundation.warp));
    const Nap_lie lie = combed.tufted(held.stock, Nap_ground::flat(held.stock)).lie;
    const float bald = rubbed ? metal::saturate((metal::max(worn.stated() ? worn(held.stock).value : 0.0F, 0.0F) + abraded.value) / (longest * tallest)) : 0.0F;
    return napped.with<&Surface_state::surface, &Surface_state::pores, &Surface_state::pore_depth, &Surface_state::moisture, &Surface_state::wear>(
        Nap_lie{lie.lean * (1.0F - bald)}.combed(napped.surface, held.stock),
        max(napped.pores, 1.0F - packing),
        max(napped.pore_depth, longest * tallest * (1.0F - bald) + foundation.knot),
        Differential(max(napped.moisture.field(), wet)),
        metal::max3(napped.wear, matted, bald));
}

#endif
