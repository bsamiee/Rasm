#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/materials/fibers/nap.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/section.h"
#include "graphics/shading/primitives.h"
#include "hairs.h"
#include "yarn.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#include "graphics/shading/textures.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(relief) material_carving {
    material_guide figure PARAMETER(parameter_unit_meter, -1.0F, 1.0F, "Distance from the edge of the drawing worked into the pile, below 0 inside. None where it follows no field");
    float length PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Length of the pile inside the drawing over the length around it") USUAL(0.2F, 1.0F);
    float looped PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of closed loops inside the drawing");
    float inlaid PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the tufts inside the drawing made of the second yarn");
    float groove PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of the groove shears cut along the edge of the drawing") USUAL(0.0F, 0.01F);
    float depth PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its length the pile loses in the middle of that groove") USUAL(0.2F, 0.7F);
} material_carving;

typedef struct SUBJECT(form) material_knot {
    float height PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Height it stands over the two warps it is tied to, 0 for a pile woven, tufted or glued in") USUAL(0.0F, 0.003F);
    float gap PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Width of the wefts in view between two rows of them") USUAL(0.0002F, 0.002F);
    float sunk PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far the second of its warps was drawn behind the first. The knot shows two like knobs at 0 and only the first at 1");
#ifdef __METAL_VERSION__
    MEANING("Share of its breadth the first knob covers") auto front() const -> float { return 0.5F + 0.5F * sunk; }

    MEANING("Mean height, and steepness squared across and along the row, over those of a single knob") auto means() const -> float3 {
        const float left = 1.0F - sunk;
        return {0.5F * (1.0F + sunk + left * left), 1.0F / front() + 2.0F * left, 0.5F * (1.0F + sunk + left * left * left)};
    }
#endif
} material_knot;

typedef struct ROLE(finish, 0.1F) SUBJECT(form) material_pile {
    material_yarn yarn MEANING("Yarn a tuft or a loop is made of");
    material_tufts tufts;
    material_nap nap MEANING("Length and lie of the pile, tufts within a clump leaning together");
    field_pressing wale MEANING("Ridge the pile is cut to across its rows, in meters, its depth standing for a full length of pile. None leaves it level");
    material_carving carving;
    material_hairs hairs;
    material_knot knot MEANING("Knots that tie it to the warps under it");
    float heather_share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the tufts made of a second yarn");
    material_yarn_order rows MEANING("Dyes of that second yarn, row after row");
    material_yarn_dye_rows dyes MEANING("Dyes the rows name");
    float batch PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Median breadth of the bands of rows tied from one batch of wool, each color in batches of its own, 0 for wool alike throughout")
        USUAL(0.005F, 0.1F);
    float batch_shade PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of tone between one batch and the next") USUAL(0.01F, 0.1F);
    material_guide worn PARAMETER(
        parameter_unit_meter, 0.0F, 0.3F, "Depth feet have rubbed off from the tips down: the pile, then its knots, until the cloth it stands on lies bare. None leaves it whole");
    float matted PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far feet have pressed the pile to its trodden length and tangled its strands");
    float wet PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Water held between the fibers, which draws the tips of a tuft into points");
    float following PARAMETER(
        parameter_unit_one, 0.0F, 1.0F, "Share of the relief of its ground the pile rises and falls with: 0 for tufts bound between its threads, 1 for fibers raised from the face of them");
    uint32_t seed SEED("Draw of the pile");
    uint32_t reserved;
#ifdef __METAL_VERSION__
    auto ridged() const -> bool { return wale.pitch.x > 0.0F && wale.depth != 0.0F; }

    auto ribs() const -> float2 { return ridged() ? metal::max(metal::rint(float2(wale.pitch.x / tufts.pitch.x, tufts.pitch.x / wale.pitch.x)), 1.0F) : float2(1.0F); }

    MEANING("Distance between tufts as they fill the wales, which keep their own") auto pitch() const -> float2 {
        return ridged() ? float2(wale.pitch.x * ribs().y / ribs().x, tufts.pitch.y) : float2(tufts.pitch);
    }

    MEANING("Tufts across and along the rows after which the pile comes round again") auto repeat() const -> float2 { return float2(ribs().x, float(yarn_repeat(2U, uint(order_count(rows))))); }

    MEANING("Tone of the wool that far along the bands of rows, over its mean, as the mean of a strip") auto batched(
        const float place, const float width, const Pattern_period tile, const uint dye) const -> float {
        constexpr float median = 3.0F;
        constexpr uint changes = 6U;
        constexpr uint cells = 4U;
        constexpr uint places = 4U;
        const auto drawn = [&] {
            const Lattice_repeat bands = Lattice_repeat::fitted(tile, float2(1.0F, median * batch));
            const auto deviation = [&](const float at) {
                const float cell = metal::floor(at / bands.pitch.y);
                return fold(Steps<cells * changes>(), float2(-INFINITY, 0.0F), [&](const uint index, const float2 latest) {
                    const float number = cell - float(index / changes);
                    const float4 draw = unit_draws(bands.key(float2(0.0F, number), branch(seed, dye), 33U + index % changes));
                    const float begun = (number + draw.x) * bands.pitch.y;
                    return draw.y * float(changes) < median * M_LN2_F && begun <= at && begun > latest.x ? float2(begun, normal_quantile(draw.z)) : latest;
                }).y;
            };
            const Steps<places> strip(width > pitch().y ? places : 1U);
            const float mean =
                fold(strip, 0.0F, [&](const uint index, const float sum) { return sum + deviation(place + width * ((float(index) + 0.5F) / float(strip.count) - 0.5F)) / float(strip.count); });
            return lognormal(batch_shade * frequency_clamp(width / (float(places * places) * batch)), mean);
        };
        return batch * batch_shade > 0.0F ? drawn() : 1.0F;
    }

    auto fed() const -> float { return metal::max(2.0F * nap.length / tufts.pitch.y + tufts.reach, 1.0F); }

    auto spacings() const -> metal::array<shading_pattern_steps, 3> {
        const float2 drawn(1.0F, 1.0F / fed());
        const shading_pattern_steps dyed = yarn.dyeing.steps(pitch().x, true);
        const shading_pattern_steps bands{float2(nap.swaths.active() ? 2.0F * nap.swaths.width : 0.0F, 0.0F), float2(0.0F), nap.swaths.direction + M_PI_2_F};
        return {{grid_steps(pitch() * repeat()), bands, shading_pattern_steps{float2(dyed.along) * drawn, float2(dyed.up) * drawn, 0.0F}}};
    }
#endif
    STAGE
} material_pile;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto material_pile::operator()(const Surface_state held) const -> Surface_state {
    const bool walled = ridged() && nap.length > 0.0F;
    const float2 rib = ribs();
    const Pattern_period tile = held.period.on(held.stock);
    const Lattice_repeat grid = Lattice_repeat::fitted(tile, pitch(), repeat());
    const Repeating_lattice stretches = repeating(spacings()[2], tile);
    const float wide = rib.x * grid.pitch.x / rib.y;
    const field_pressing ridge =
        with<&field_pressing::pitch, &field_pressing::origin>(wale, packed_float2(wide, 0.0F), packed_float2(wale.origin.x + metal::fract(0.5F * (rib.y - 1.0F)) * wide, wale.origin.y));
    const float narrow = metal::min(grid.pitch.x, grid.pitch.y);
    const bool drawn = carving.figure.stated();
    const material_nap combed = nap.closing(tile).wetted(wet);
    const material_tufts soaked = tufts.wetted(wet);
    const material_tufts trod = with<&material_tufts::disorder, &material_tufts::droop, &material_tufts::crimp>(
        soaked, soaked.disorder + matted, metal::mix(soaked.droop, 1.0F, matted), metal::length(float2(soaked.crimp * (1.0F + matted), yarn.wander)));
    const float longest = nap.length * metal::mix(1.0F, tufts.trodden, matted);
    const Tuft_yarn spun{yarn.diameter, yarn.looseness, yarn.fiber.diameter};
    const float crowding = trod.crowding(yarn.diameter, grid.pitch);
    const float packing = 0.5F * yarn.fiber.roundness * yarn.fiber.roundness;
    const float peak = longest <= 0.0F ? 0.0F : walled ? metal::max(ridge.levels(ridge.corners.first).y * ridge.depth / nap.length, 0.0F) : 1.0F;
    const float tallest = peak * (drawn ? metal::max(carving.length, 1.0F) : 1.0F);
    const float2 center = held.stock.point.xy;

    const auto planed = [](const Surface_location& there, const Dual<2> field) { return with<&Dual<2>::variance>(plane_field(there, field), field.variance); };
    const Dual<2> abraded = planed(held.stock, held.surroundings.worn);
    const bool rubbed = worn.stated() || abraded.value > 0.0F;

    struct Cut {
        Dual<2> length;
        float inside;
    };

    const auto stock_at = [&](const float2 at, const float width) { return held.stock.shifted(float3(at - center, 0.0F)).widened(safe_div(width, held.stock.footprint(), 1.0F)); };
    const auto ground_at = [&](const float2 at, const float width) __attribute__((always_inline)) { return Nap_ground::over(held, stock_at(at, width)); };
    const auto rubbed_off = [&](const Surface_location& there) -> Dual<2> {
        const Dual<2> taken = with<&Dual<2>::value>(abraded, abraded.value + metal::dot(abraded.slope, there.point.xy - center));
        return max(taken, 0.0F) + max(worn.stated() ? planed(there, worn(there)) : Dual<2>(), 0.0F);
    };
    const auto knots_left = [&](const Surface_location& there) { return knot.height - (rubbed ? max(rubbed_off(there) - longest * tallest, 0.0F) : Dual<2>()); };
    const auto worked_at = [&](const float2 at, const float width) -> Cut {
        const Surface_location there = stock_at(at, width);
        const auto carved = [&]() -> Cut {
            const Dual<2> edge = carving.figure(there);
            const Dual<2> inside = plane_field(there, shape_coverage(edge));
            const auto grooved = [&]() __attribute__((always_inline)) {
                const float reach = 0.5F * metal::max(carving.groove, width);
                const Dual<2> away = abs(plane_field(there, edge)) * (1.0F / reach);
                return 1.0F - (carving.depth * carving.groove / (2.0F * reach)) * (1.0F - smoothstep(0.0F, 1.0F, away));
            };
            const Dual<2> shorn = mix(Dual<2>(1.0F), carving.length, inside);
            return {(carving.groove * carving.depth > 0.0F ? shorn * grooved() : shorn) * peak, inside.value};
        };
        const Cut whole = drawn ? carved() : Cut{peak, 0.0F};
        return rubbed && longest > 0.0F ? Cut{min(whole.length, max(tallest - rubbed_off(there) * (1.0F / longest), 0.0F)), whole.inside} : whole;
    };
    const auto ridging = [&](const float2 at, const float width) { return ridge(Dual<2>(at.x, float2(width, 0.0F)), Dual<2>(at.y, float2(0.0F, width)), ridge.corners.first) * (1.0F / nap.length); };
    const auto cut_at = [&](const float2 at, const float width) -> Cut {
        const Cut worked = worked_at(at, width);
        const auto lowered = [&]() __attribute__((always_inline)) {
            const Dual<2> shears = worked.length.pulled_back(metal::float2x2(width));
            return max(shears - positive_part(shears - ridging(at, width)), 0.0F).pulled_back(metal::float2x2(1.0F / width));
        };
        return walled ? Cut{lowered(), worked.inside} : worked;
    };
    const auto swept = [&](const float2 at, const float width) { return combed.lying(ground_at(at, width)); };
    const auto looped = [&](const Cut cut) { return metal::mix(tufts.looped, carving.looped, cut.inside); };
    const auto second_share = [&](const float inside) { return 1.0F - (1.0F - heather_share) * (1.0F - carving.inlaid * inside); };
    const auto spun_at = [&](const float2 at, const float lane, const float width) {
        const metal::float2x2 way(float2(0.0F, 1.0F / fed()), float2(grid.pitch.x, 0.0F));
        return yarn.dyeing(yarn.color, (stretches.inverse * at).x, held.stock, at, way, grid.wrapped(float2(lane, 0.0F)).x, width * fed(), seed);
    };
    const auto dyed = [&](const Tuft tuft, const float width) {
        const float2 draw = unit_draws(tuft.key.x, seed, 9U).xy;
        const float3 plain = spun_at(tuft.center, tuft.place.x, 0.0F);
        const bool second = draw.x < second_share(drawn ? worked_at(tuft.center, width).inside : 0.0F);
        const float batches = batched((tuft.place.y + 0.5F) * grid.pitch.y, 0.0F, tile, uint(second));
        return (second ? order_color(rows, plain, dyes, tuft.place.y + float2(0.0F, 1.0F)) : plain) * (batches * lognormal(yarn.shade, normal_quantile(draw.y)));
    };
    const auto blended = [&](const Cut cut, const float2 at, const float width) {
        const float2 row = at / grid.pitch;
        const float3 plain = spun_at(at, metal::floor(row.x), width);
        const float3 other = order_color(rows, plain, dyes, row.y + 0.5F * metal::max(width / grid.pitch.y, 1.0F) * float2(-1.0F, 1.0F));
        const float2 batches(batched(at.y, width, tile, 0U), batched(at.y, width, tile, 1U));
        return average_yarn_color(yarn, metal::mix(plain * batches.x, other * batches.y, second_share(cut.inside)));
    };
    const auto shaded = [&](const Cloth_sample sample, const float depth) {
        const float lost = nap.lost(crowding * depth);
        const float3 color = metal::saturate(sample.color);
        const float brightest = metal::max3(color.r, color.g, color.b);
        const float kept = metal::max(1.0F - brightest * lost, FLT_EPSILON);
        return with<&Cloth_sample::color, &Cloth_sample::open>(sample, color * (kept / metal::max(1.0F - color * lost, FLT_EPSILON)), metal::saturate((1.0F - lost) / kept));
    };

    const float2 knotted = 0.5F * float2(grid.pitch.x, metal::max(grid.pitch.y - knot.gap, 0.25F * grid.pitch.y));
    const auto tied = [&](const float2 at, const float width, const float depth) -> Cloth_sample {
        const Tuft own = trod.over(at, grid, seed);
        const float2 away = (at - trod.middle(own.place) * grid.pitch) / knotted;
        const bool second = knot.sunk < 1.0F && away.x > knot.sunk;
        const float breadth = second ? 1.0F - knot.front() : knot.front();
        const Dual<2> x((away.x + float(!second) - knot.front()) / breadth, float2(1.0F / (breadth * knotted.x), 0.0F));
        const Dual<2> y(away.y, float2(0.0F, 1.0F / knotted.y));
        const float left = knots_left(stock_at(own.center, width)).value;
        const auto stood = [&]() -> Cloth_sample {
            const Dual<2> rise = min(max(1.0F - squared(x), 0.0F) * max(1.0F - squared(y), 0.0F) * (second ? knot.height * (1.0F - knot.sunk) : knot.height), Dual<2>(left));
            const Cloth_sample yarns = Cloth_sample::lying(yarn.fiber, dyed(own, width), metal::normalize(float3(1.0F, 0.0F, rise.slope.x)), slope_normal(rise.slope), rise, packing, own.key.x);
            return shaded(yarns, depth) * smoothstep(-0.5F, 0.5F, (1.0F - abs(y)) * (knotted.y / width));
        };
        return left > 0.0F ? stood() : Cloth_sample{};
    };
    const auto tied_afar = [&](const float3 color, const float width, const float depth) -> Cloth_sample {
        const Dual<2> kept = knots_left(held.stock);
        const float spread = 1.75F * metal::sqrt(kept.variance + metal::length_squared(kept.slope) * width * width / 12.0F);
        const float2 steep = metal::max(kept.value, 0.0F) / knotted;
        const float height = metal::clamp(kept.value, 0.0F, 4.0F / 9.0F * knot.means().x * knot.height);
        const Cloth_sample flat = Cloth_sample::lying(yarn.fiber, color, float3(1.0F, 0.0F, 0.0F), float3(0.0F, 0.0F, 1.0F), height, packing, 0U);
        const Cloth_sample yarns = with<&Cloth_sample::power>(flat, flat.power + float3(32.0F / 45.0F * steep * steep * knot.means().yz, 0.0F));
        return shaded(yarns, depth) * Dual<2>((spread > 0.0F ? metal::smoothstep(-spread, spread, kept.value) : float(kept.value > 0.0F)) * 2.0F * knotted.y / grid.pitch.y);
    };
    const auto sheltering = [&](const Cloth_sample pile, const float depth) { return with<&Cloth_sample::open>(pile, pile.open - metal::max(1.0F - pile.cover, 0.0F) * nap.lost(crowding * depth)); };
    const auto searched = [&](const float2 at, const float width) __attribute__((always_inline)) {
        const Tuft_growth most = combed.farthest(
            swept(at, width), ground_at(at, width), longest * tallest, drawn ? metal::max(tufts.looped, carving.looped) : tufts.looped, [&](const float2 step) { return swept(at + step, width); });
        return trod.around(at, grid, most, spun, width, seed);
    };

    const auto near = [&](const float2 point, const metal::float2x2 footprint) -> Cloth_sample {
        const float pixel = footprint_width(footprint);
        const auto grown = [&](const float2 at, const uint4 key) {
            const Cut cut = worked_at(at, pixel);
            const Tuft_growth whole = combed.rooted(ground_at(at, pixel), key, longest * tallest, looped(cut));
            return with<&Tuft_growth::cut>(whole, cut.length.value < tallest ? longest * cut.length.value : INFINITY);
        };
        const auto shorn = [&](const Tuft& tuft, const Tuft_strand& strand) __attribute__((always_inline)) -> Tuft_strand {
            const float level = metal::min(tuft.growth.cut, walled ? longest * ridging(strand.planted(tuft), pixel).value : INFINITY);
            return level < strand.length ? strand.shortened(metal::max(level, 0.0F) / strand.length) : strand;
        };
        const Tuft_search search = searched(point, pixel);
        const Tuft_layers<> layers = search.highest(point, grown, shorn);
        const Cut here = cut_at(point, pixel);
        const Nap_lie lie = swept(point, pixel);
        const float crown = longest * here.length.value * lie.upright().value;
        const float contrast = metal::sqrt(search.share());
        const material_fiber fiber = with<&material_fiber::mottle>(yarn.fiber, yarn.fiber.mottle * contrast);
        const Cloth_sample seen = search.descended(
            point,
            grown,
            layers,
            Cloth_sample{},
            [&](const Cloth_sample above, const Found_strand& found) -> Cloth_sample {
                const auto& strand = found.strand;
                const auto& at = found.course;
                const float diameter = 2.0F * strand.radius;
                const material_yarn own = with<&material_yarn::fiber, &material_yarn::diameter, &material_yarn::plies, &material_yarn::shade, &material_yarn::wander>(
                    yarn, fiber, diameter, tufts.strands > 1U ? 0U : yarn.plies, yarn.shade * contrast, 0.0F);
                const float end = strand.looped ? 0.0F : metal::saturate(1.0F - fiber.diameter / diameter) * (1.0F - metal::smoothstep(0.0F, diameter * metal::rsqrt(strand.flatness), at.reached));
                const Yarn_path path{
                    .along = at.along,
                    .forward = at.beyond,
                    .across = at.across,
                    .heading = at.heading,
                    .lift = at.lift + knot.height,
                    .flatness = strand.flatness,
                    .radius = at.radius,
                    .crest = at.held,
                    .key = strand.key,
                    .lay = at.lay,
                    .cut = end
                };
                const Yarn_section section = yarn_section(own, path, footprint).covered(strand.share);
                const auto laid = [&]() -> Cloth_sample {
                    const Cloth_sample sample = shaded(shade_yarn_section(own, section, dyed(found.tuft, pixel), footprint), metal::max(knot.height + crown - section.height.value, 0.0F));
                    return above + with<&Cloth_sample::element>(sample, found.tuft.yarn) * ((1.0F - above.area()) * section.area());
                };
                return section.cover > 0.0F && above.cover < 1.0F ? laid() : above;
            },
            shorn);
        const Dual<2> clear = 1.0F - seen.area();
        const auto deeper = [&] {
            const float3 tangent = metal::normalize(float3(lie.lean, 1.0F));
            const Cloth_sample rest = Cloth_sample::lying(yarn.fiber, blended(here, point, pixel), tangent, float3(0.0F, 0.0F, 1.0F), knot.height + layers.beneath, packing, 0U);
            return shaded(rest, metal::max(crown - layers.beneath, 0.0F)) * (clear * (1.0F - layers.passed));
        };
        const Cloth_sample pile = layers.passed < 1.0F ? seen + deeper() : seen;
        const Dual<2> bare = clear * layers.passed;
        return sheltering(bare.value * knot.height > 0.0F ? pile + tied(point, pixel, crown) * bare : pile, crown);
    };

    const Nap_tuft tuft = combed.tufted(Nap_ground::over(held, held.stock));
    const auto far = [&](const float width) -> Cloth_sample {
        const Cut whole_cut = cut_at(center, width);
        const auto filling = [](const Dual<2> length) { return length.value > 0.0F ? length.value * length.value / (length.value * length.value + length.variance) : 0.0F; };
        const auto footed = [&] {
            const Dual<2> rise = ridging(center, width) * (1.0F / peak);
            return metal::max(filling(rise), metal::min(rise.value + 3.0F * (rise.value * (1.0F - rise.value) - rise.variance), 1.0F));
        };
        const float grown = whole_cut.length.value > 0.0F ? metal::max(filling(whole_cut.length), walled ? footed() : 0.0F) : 0.0F;
        const Cut cut{whole_cut.length * safe_div(1.0F, grown), whole_cut.inside};
        const Dual<2> upright = tuft.lie.upright();
        const Dual<2> crown = longest * cut.length * upright;
        const Tuft_growth growth = combed.averaged(tuft.lie, frequency_clamp(width / nap.clump), longest * tallest, looped(cut));
        const Dual<2> length = whole_cut.length;
        const float apart = walled ? metal::sqrt(metal::max(safe_div((length.value * length.value + length.variance) * grown, length.value * length.value) - 1.0F, 0.0F)) : 0.0F;
        const float reached = walled ? metal::min(grown + 1.8F * trod.disorder * crown.value / wide, 1.0F) : grown;
        const auto variation = [&](const uint stream, const float size, const float deviation) {
            const Dual<2> dye = gradient_noise(branch(seed, stream)).repeating(tile.length, float2(size))(center, width);
            const float visible = metal::saturate(1.0F - dye.variance);
            return deviation * (dye.value - 0.5F * deviation * visible);
        };
        const float tone = variation(5U, metal::max(nap.clump, narrow), yarn.shade) + variation(4U, narrow, yarn.fiber.mottle);
        const float3 color = blended(cut, center, width) * metal::exp(tone);
        const float strand = trod.width(yarn.diameter);
        const float rounding = yarn_rounding(with<&material_yarn::diameter>(yarn, strand), 1.0F - tufts.compression, 1.0F);
        const auto raised = [&](const float part) -> Cloth_sample {
            const Dual<2> top = crown * part;
            const Tuft_canopy dense = trod.canopy(center, metal::float2x2(held.stock.dx.xy, held.stock.dy.xy), grid, growth, top, spun);
            const Tuft_canopy canopy = with<&Tuft_canopy::layers>(dense, dense.layers * safe_div(grown, reached));
            const float slope = metal::length(canopy.lean);
            const float2 way = safe_normalize(canopy.lean);
            const float coherence = (1.0F - growth.looped) * slope * metal::rsqrt(slope * slope + 2.0F * trod.disorder * trod.disorder + growth.disorder * growth.disorder * canopy.mingled + FLT_MIN);
            const material_fiber loose = with<&material_fiber::disorder>(yarn.fiber, metal::length(float2(yarn.fiber.disorder, 1.0F - coherence)));
            const Cloth_sample shown = canopy.descended(Cloth_sample{}, [&](const Cloth_sample sum, const float share, const float level) -> Cloth_sample {
                const Cloth_sample plain = with<&Cloth_sample::color, &Cloth_sample::height>(Cloth_sample{}, color, level);
                return sum + shaded(plain, metal::max(top.value - level * canopy.stand.value, 0.0F)) * Dual<2>(share);
            });
            const float filled = canopy.covered();
            const float whole = safe_div(1.0F, filled);
            const float dome = 0.5F * strand * (1.0F - tufts.compression) * (0.95F - 0.165F / metal::max(canopy.layers, 1.0F));
            const Dual<2> rise = canopy.stand * (shown.height * whole) * max(1.0F + tuft.rise * (tufts.unevenness * noise_reach), 0.0F) + dome + knot.height;
            const float steep = metal::min(safe_div(canopy.lay.y, canopy.lay.x, 2.0F), 2.0F);
            const float along = steep * steep * coherence * coherence;
            const float around = 0.5F * (steep * steep - along + rounding);
            const float3 power(along * way.x * way.x + around, along * way.y * way.y + around, along * way.x * way.y);
            const float3 tangent = safe_normalize(float3(way * canopy.lay.x, canopy.lay.y));
            const Cloth_sample laid = Cloth_sample::lying(loose, shown.color * whole, tangent, metal::normalize(float3(-rise.slope, 1.0F)), rise, packing, 0U);
            return with<&Cloth_sample::power, &Cloth_sample::open>(laid, laid.power + power + float3(canopy.hidden, 0.0F), shown.open * whole) * (canopy.ground * (filled * reached));
        };
        const Cloth_sample pile = apart > 0.02F ? (raised(metal::max(1.0F - apart, 0.0F)) + raised(1.0F + apart)) * Dual<2>(0.5F) : raised(1.0F);
        return sheltering(knot.height > 0.0F ? pile + tied_afar(color, width, crown.value) * (1.0F - pile.area()) : pile, crown.value);
    };

    const float width = held.stock.footprint();
    const float beyond = metal::smoothstep(0.75F, 1.0F, searched(center, width).breadth);
    const Cloth_sample pile = sample_filtered_cloth<2U>(held.stock, narrow, seed, near, far, beyond);
    const Dual<2> area = saturate(Dual<2>(pile.cover, held.stock.differential(float3(pile.edge, 0.0F))));
    const Dual<2> foot = metal::isfinite(held.bed.value) ? mix(held.height, mix(held.bed, held.height, following), area) : held.height;
    const float bald = rubbed && tallest > 0.0F ? metal::saturate(rubbed_off(held.stock).value / (longest * tallest)) : 0.0F;
    const float standing = tallest > 0.0F ? 1.0F - bald : 0.0F;
    const Surface_state napped = with<&material_hairs::fuzz>(hairs, hairs.fuzz * standing)(pile.bedded(held.with<&Surface_state::height, &Surface_state::coat>(foot, foot)));
    const float4 sheen = napped.surface.fuzz;
    const float leaning = metal::max(sheen.a, area.value * standing);
    const auto combing =
        with<&shading_surface_properties::fuzz, &shading_surface_properties::thickness>(napped.surface, float4(sheen.rgb * safe_div(sheen.a, leaning), leaning), held.surface.thickness + knot.height);
    return napped.with<&Surface_state::surface, &Surface_state::pores, &Surface_state::pore_depth, &Surface_state::moisture, &Surface_state::wear>(
        Nap_lie{tuft.lie.lean * standing}.combed(combing, held.stock),
        max(napped.pores, 1.0F - packing),
        max(napped.pore_depth, longest * tallest * standing + knot.height),
        Differential(max(napped.moisture.field(), wet)),
        metal::max3(napped.wear, matted, bald));
}

#endif
