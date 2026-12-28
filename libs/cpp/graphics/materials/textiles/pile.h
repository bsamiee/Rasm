#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/nap.h"
#include "graphics/materials/structure/tufts.h"
#include "graphics/shading/fields/pressing.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "hairs.h"
#include "yarn.h"
#include "yarn_order.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(pattern) material_swaths {
    float width PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Width of the bands a cleaner, shears or a hand laid the pile in, 0 for none") USUAL(0.02F, 0.4F);
    float lean PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Slope each band adds along its run, turned about in the next") USUAL(0.1F, 1.0F);
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the bands run in");
#ifdef __METAL_VERSION__
    auto laid(const Nap_lie lie, const float2 point, const float pixel) const -> Nap_lie;
    auto closing(const Pattern_period period) const -> material_swaths;
#endif
} material_swaths;

typedef struct SUBJECT(relief) material_carving {
    material_guide figure PARAMETER(parameter_unit_meter, -1.0F, 1.0F, "Distance from the edge of the drawing worked into the pile, below 0 inside. None where it follows no field");
    float length PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Length of the pile inside the drawing over the length around it") USUAL(0.2F, 1.0F);
    float looped PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of closed loops inside the drawing");
    float inlaid PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the tufts inside the drawing made of the second yarn");
    float groove PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of the groove shears cut along the edge of the drawing") USUAL(0.0F, 0.01F);
    float depth PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its length the pile loses in the middle of that groove") USUAL(0.2F, 0.7F);
} material_carving;

typedef struct ROLE(substance, 0.1F) SUBJECT(form) material_pile {
    material_yarn yarn MEANING("Yarn a tuft or a loop is made of");
    material_tufts tufts;
    material_nap nap MEANING("Length and lie of the pile, tufts within a clump leaning together");
    material_swaths swaths;
    field_pressing wale MEANING("Ridge the pile is cut to across its rows, in meters, its depth standing for a full length of pile. None leaves it level");
    material_carving carving;
    material_hairs hairs;
    packed_float3 backing COLOR("Color of the ground cloth, linear Rec.709");
    simd_float2 weave PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Distance between the yarns of that cloth, 0 for a plain sheet") USUAL(0.0003F, 0.004F);
    packed_float3 heather COLOR("Color of a second yarn");
    float heather_share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the tufts made of it");
    float heather_run PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Length of yarn before that color changes back along a row, 0 for single tufts") USUAL(0.0F, 0.5F);
    material_yarn_order rows MEANING("Order of the second yarn along the rows, none for its usual color");
    material_yarn_dye_rows dyes MEANING("Dyes the order names");
    float matted PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far feet have pressed the pile to its trodden length and tangled its strands");
    float wet PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Water held between the fibers, which draws the tips of a tuft into points");
    uint32_t seed SEED("Draw of the pile");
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

inline auto material_swaths::laid(const Nap_lie lie, const float2 point, const float pixel) const -> Nap_lie {
    constexpr float border = 0.15F;
    const auto banded = [&]() -> Nap_lie {
        const float2 way = bearing(direction);
        const float2 side(-way.y, way.x);
        const float phase = metal::dot(point, side) / width;
        const float swing = metal::sinpi(phase);
        const float size = metal::rsqrt(swing * swing + border * border);
        const float strength = lean * frequency_clamp(pixel / width) * metal::sqrt(1.0F + border * border);
        const float turning = strength * M_PI_F * metal::cospi(phase) * border * border * size * size * size / width;
        return {lie.lean + way * (strength * swing * size), lie.change + Dual<2>::outer(way * turning, side)};
    };
    return width * lean > 0.0F ? banded() : lie;
}

inline auto material_swaths::closing(const Pattern_period period) const -> material_swaths {
    const auto fitted = [&]() -> material_swaths {
        const Repeating_lattice tile = repeating(metal::float2x2(float2(2.0F * width, 0.0F), float2(0.0F)), period, direction + M_PI_2_F);
        const float2 across = metal::transpose(tile.stated)[0];
        return with<&material_swaths::width, &material_swaths::direction>(*this, width / metal::length(across), metal::precise::atan2(across.y, across.x) - M_PI_2_F);
    };
    return width * lean > 0.0F && metal::any(period.length > 0.0F) ? fitted() : *this;
}

inline auto material_pile::operator()(const Surface_state held) const -> Surface_state {
    const uint row_yarns = uint(order_extent(rows).yarns);
    const bool ridged = wale.pitch.x > 0.0F && wale.depth != 0.0F;
    const float abreast = ridged ? metal::max(metal::rint(wale.pitch.x / tufts.pitch.x), 1.0F) : 1.0F;
    const Lattice_repeat grid = Lattice_repeat::fitted(held.period, tufts.pitch, float2(abreast, float(yarn_repeat(2U, row_yarns))));
    const field_pressing ridge = with<&field_pressing::pitch>(wale, packed_float2(abreast * grid.pitch.x, 0.0F));
    const float narrow = metal::min(grid.pitch.x, grid.pitch.y);
    const bool drawn = carving.figure.field != 0U;
    const material_tufts trod = with<&material_tufts::bunched, &material_tufts::disorder, &material_tufts::droop, &material_tufts::crimp>(
        tufts, metal::max(tufts.bunched, wet), tufts.disorder + matted, metal::mix(tufts.droop, 1.0F, matted), metal::length(float2(tufts.crimp * (1.0F + matted), yarn.wander)));
    const float longest = nap.length * metal::mix(1.0F, tufts.trodden, matted);
    const Tuft_yarn spun{yarn.diameter, yarn.looseness, yarn.fiber.diameter};
    const float crowding = trod.crowding(yarn.diameter, grid.pitch);
    const float packing = 0.5F * yarn.fiber.roundness * yarn.fiber.roundness;
    const float2 center = held.stock.point.xy;
    const metal::float2x2 across(held.stock.dx.xy, held.stock.dy.xy);

    struct Cut {
        Dual<2> length;
        float inside;
    };

    const auto cut_at = [&](const float2 at, const float width) -> Cut {
        const auto carved = [&]() -> Cut {
            const Surface_location there = held.stock.shifted(float3(at - center, 0.0F)).widened(width / held.stock.footprint());
            const Dual<2> edge = carving.figure(there);
            const Dual<2> inside = plane_field(there, shape_coverage(edge));
            const auto grooved = [&] {
                const float reach = 0.5F * metal::max(carving.groove, width);
                const Dual<2> away = abs(plane_field(there, edge)) * (1.0F / reach);
                return 1.0F - (carving.depth * carving.groove / (2.0F * reach)) * (1.0F - smoothstep(0.0F, 1.0F, away));
            };
            const Dual<2> shorn = mix(Dual<2>(1.0F), carving.length, inside);
            return {carving.groove * carving.depth > 0.0F ? shorn * grooved() : shorn, inside.value};
        };
        const auto ridging = [&] {
            const Dual<2> rise = ridge(Dual<2>(at.x, float2(width, 0.0F)), Dual<2>(at.y, float2(0.0F, width)), ridge.corners.first);
            return max(rise.pulled_back(metal::float2x2(1.0F / width)) * (1.0F / nap.length), 0.0F);
        };
        const Cut worked = drawn ? carved() : Cut{1.0F, 0.0F};
        return ridged ? Cut{worked.length * ridging(), worked.inside} : worked;
    };
    const float2 period = held.period.length;
    const material_swaths bands = swaths.closing(held.period);
    const auto swept = [&](const float2 at, const float width) { return bands.laid(nap.lying(at, width, period), at, width); };
    const auto lying = [&](const float2 at, const float width) { return nap.tufted(at, width, swept(at, width), period); };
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
        const bool second = stretch < heather_share || (drawn && own.x < carving.inlaid * cut_at(tuft.center, width).inside);
        const float3 color = second ? order_color(rows, float3(heather), dyes, tuft.place.y + float2(0.0F, 1.0F)) : float3(yarn.color);
        return color * lognormal(yarn.shade, normal_quantile(own.y));
    };
    const auto blended = [&](const Cut cut, const float2 range) {
        const float share = 1.0F - (1.0F - heather_share) * (1.0F - carving.inlaid * cut.inside);
        return average_yarn_color(yarn, metal::mix(float3(yarn.color), order_color(rows, float3(heather), dyes, range), share));
    };
    const auto shaded = [&](const Cloth_sample sample, const float depth) {
        const float lost = nap.hollow * (1.0F - strand_sky_view(crowding * depth));
        const float3 color = metal::saturate(sample.color);
        const float brightest = metal::max3(color.r, color.g, color.b);
        const float kept = metal::max(1.0F - brightest * lost, FLT_EPSILON);
        return with<&Cloth_sample::color, &Cloth_sample::open>(sample, color * (kept / metal::max(1.0F - color * lost, FLT_EPSILON)), metal::saturate((1.0F - lost) / kept));
    };
    const auto ground = [&](const float2 at, const float width, const float depth) {
        const float finest = metal::min(weave.x, weave.y);
        const float seen = finest > 0.0F ? frequency_clamp(width / finest) : 0.0F;
        const auto woven = [&] { return (0.25F * finest * seen) * (cospi(Dual<2>::variable(at.x, 0) / weave.x) * cospi(Dual<2>::variable(at.y, 1) / weave.y)); };
        const Dual<2> rise = seen > 0.0F ? woven() : Dual<2>();
        const float hidden = finest > 0.0F ? 0.0625F * (0.25F * M_PI_F * M_PI_F) * (1.0F - seen * seen) : 0.0F;
        const Cloth_sample cloth = Cloth_sample::lying(yarn.fiber, float3(backing), float3(1.0F, 0.0F, 0.0F), metal::normalize(float3(-rise.slope, 1.0F)), rise, packing, 0U);
        return shaded(with<&Cloth_sample::power>(cloth, cloth.power + float3(hidden, hidden, 0.0F)), depth);
    };
    const auto searched = [&](const float2 at, const float width) {
        const float peak = ridged ? metal::max(drawn_section(ridge.corners.first, ridge.corners.count, 0.0F).levels().y * ridge.depth / nap.length, 0.0F) : 1.0F;
        const float tallest = peak * (drawn ? metal::max(carving.length, 1.0F) : 1.0F);
        const Tuft_growth most{swept(at, width).lean, nap.disorder, longest * tallest, drawn ? metal::max(tufts.looped, carving.looped) : tufts.looped, nap.cover};
        return trod.around(at, grid, most, spun, width, seed);
    };

    const auto near = [&](const float2 point, const metal::float2x2 footprint) -> Cloth_sample {
        struct Canopy {
            Cloth_sample cloth;
            Dual<2> clear;
        };

        const float pixel = metal::max(metal::length(footprint[0]), metal::length(footprint[1]));
        const auto grown = [&](const float2 at, const uint4) { return growing(cut_at(at, pixel), lying(at, pixel).lie.lean); };
        const Tuft_search search = searched(point, pixel);
        const Tuft_layers<> layers = search.highest(point, grown);
        const Cut here = cut_at(point, pixel);
        const Nap_lie lie = swept(point, pixel);
        const float crown = longest * here.length.value * lie.upright().value;
        const float contrast = metal::sqrt(search.share());
        const material_fiber fiber = with<&material_fiber::mottle>(yarn.fiber, yarn.fiber.mottle * contrast);
        const Canopy seen = search.descended(point, grown, layers, Canopy{{}, 1.0F}, [&](const Canopy above, const Found_strand found) __attribute__((always_inline)) -> Canopy {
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
        });
        const auto deeper = [&] {
            const float row = metal::floor(point.y / grid.pitch.y);
            const float3 tangent = metal::normalize(float3(lie.lean, 1.0F));
            const Cloth_sample rest = Cloth_sample::lying(yarn.fiber, blended(here, row + float2(0.0F, 1.0F)), tangent, float3(0.0F, 0.0F, 1.0F), layers.beneath, packing, 0U);
            return shaded(rest, metal::max(crown - layers.beneath, 0.0F)) * (seen.clear * (1.0F - layers.passed));
        };
        const Cloth_sample pile = layers.passed < 1.0F ? seen.cloth + deeper() : seen.cloth;
        const Dual<2> bare = seen.clear * layers.passed;
        return bare.value > 0.0F ? pile + ground(point, pixel, crown) * bare : pile;
    };

    const auto far = [&](const float width) -> Cloth_sample {
        struct Shown {
            float3 color;
            float open;
            float height;
        };

        const Nap_tuft tuft = lying(center, width);
        const Cut whole_cut = cut_at(center, width);
        const float mean = whole_cut.length.value;
        const float standing = mean > 0.0F ? mean * mean / (mean * mean + whole_cut.length.variance) : 1.0F;
        const Cut cut{whole_cut.length * safe_div(1.0F, standing), whole_cut.inside};
        const Dual<2> upright = tuft.lie.upright();
        const Dual<2> crown = longest * cut.length * upright;
        const float2 lean = tuft.lie.lean;
        const float clumps = frequency_clamp(width / nap.clump);
        const Tuft_growth growth = with<&Tuft_growth::disorder>(growing(cut, lean), nap.disorder * metal::sqrt(1.0F - clumps * clumps));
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
        const Dual<2> cover = canopy.ground * (filled * standing);
        return with<&Cloth_sample::power, &Cloth_sample::open>(laid, laid.power + power + float3(canopy.hidden, 0.0F), shown.open * whole) * cover
               + ground(center, width, crown.value) * (1.0F - cover);
    };

    const float width = held.stock.footprint();
    const float beyond = metal::smoothstep(0.75F, 1.0F, searched(center, width).breadth);
    const Surface_state napped = hairs(sample_filtered_cloth<2U>(held.stock, narrow, near, far, beyond).over(held, 0.0F));
    const Nap_lie lie = lying(center, width).lie;
    const metal::float3x3 axes = surface_axes(held.stock);
    const float3 leaning(lie.lean * lie.upright().value, 0.0F);
    const auto surface = with<&metal_surface_properties::fuzz_lean>(napped.surface, float2(metal::dot(axes[0], leaning), metal::dot(axes[1], leaning)));
    return napped.with<&Surface_state::surface, &Surface_state::pores, &Surface_state::pore_depth, &Surface_state::moisture, &Surface_state::wear>(
        surface, max(napped.pores, 1.0F - packing), max(napped.pore_depth, longest), Differential(max(napped.moisture.field(), wet)), metal::max(napped.wear, matted));
}

#endif
