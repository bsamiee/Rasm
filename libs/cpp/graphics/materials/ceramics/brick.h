#pragma once

#include "graphics/materials/aggregates/matrix.h"
#include "graphics/materials/layouts/joints.h"
#include "graphics/materials/layouts/units.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/relief.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/texel.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/guides.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/outlines.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_firing_lots = 8 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.25F) material_forming {
    material_strands marks MEANING("Scratches of the wire, die or comb that shaped the face");
    material_strands creases MEANING("Folds and tears where clay closed over itself");
    material_spots sand MEANING("Sand of the mold bonded to the face");
    material_spots pores MEANING("Pits left where grains fell or burned out");
    float tear PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Distance marks and creases stray from their line as the clay tears") USUAL(0.0F, 0.004F);
    float swell PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Standard deviation of the face from flat") USUAL(0.0F, 0.002F);
    float reach PARAMETER(parameter_unit_meter, 0.001F, 1.0F, "Distance between swells") USUAL(0.02F, 0.1F);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Departure of marks, cracks and sandy patches each halving keeps") USUAL(0.4F, 0.7F);
    float cracked PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of units that cracked as they dried") USUAL(0.0F, 0.05F);
    float gape PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Width of a drying crack") USUAL(0.0002F, 0.001F);
    float variation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Variation in the strength of tool marks between units");
    float skin PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Thickness of clay worked by the tool, below which a tear exposes the body");
    uint32_t seed MEANING("Draw of the mold");
#ifdef __METAL_VERSION__
    auto shaped(const Surface_state held, const Dual<2> wear) const -> struct Formed_clay;
#endif
    STAGE
} material_forming;

typedef struct material_firing_lot {
    float weight PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Relative share of pieces from this lot");
    float heat PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Difference from the kiln's stated heat");
    float reduction PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the skin showing the oxygen-starved body color");
} material_firing_lot;

typedef struct material_kiln {
    packed_float3 soft TINT("Tint one step of heat too low");
    packed_float3 hard TINT("Tint one step of heat too high");
    packed_float3 heart TINT("Tint of the body beneath the skin, starved of air");
    float sintered PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the skin one step of heat too high") USUAL(0.15F, 0.85F);
    float flashed PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of units the flame reached") USUAL(0.0F, 0.4F);
    float heat PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Place of the batch in the kiln, too cool below 0");
    float spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of heat between units") USUAL(0.05F, 0.4F);
    float drift PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of heat across one unit") USUAL(0.05F, 0.4F);
    float strays PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of units burned hotter than the rest, each by its own part of a step") USUAL(0.0F, 0.15F);
    float flash PARAMETER(parameter_unit_one, -2.0F, 2.0F, "Heat the flame added where it licked a face") USUAL(0.0F, 1.0F);
    float front PARAMETER(parameter_unit_meter, 0.0001F, 0.5F, "Distance over which a licked patch fades") USUAL(0.005F, 0.05F);
    float reach PARAMETER(parameter_unit_meter, 0.001F, 1.0F, "Distance between licked patches") USUAL(0.05F, 0.2F);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Departure of heat and of a licked border each halving keeps") USUAL(0.4F, 0.7F);
    float rim PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Heat added at an arris") USUAL(-0.3F, 0.3F);
    float margin PARAMETER(parameter_unit_meter, 0.0001F, 0.1F, "Distance the heat of an arris reaches in") USUAL(0.002F, 0.02F);
    float stacked PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of units another one lay across in the kiln") USUAL(0.0F, 0.2F);
    float band PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Width of the band it covered") USUAL(0.05F, 0.12F);
    float shelter PARAMETER(parameter_unit_one, -2.0F, 2.0F, "Heat that band missed") USUAL(0.2F, 0.8F);
    material_population population MEANING("How lots and hotter pieces gather in a laid surface");
    material_firing_lot lots MEANING("Mixture of firing lots")[material_firing_lots];
    packed_float2 shrinkage PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Setback of each edge of a fully heated piece along and across its stock");
    packed_float2 bow PARAMETER(parameter_unit_meter, -0.02F, 0.02F, "Rise of the middle of a fully heated piece along and across its stock");
    uint32_t seed MEANING("Draw of the kiln");
#ifdef __METAL_VERSION__
    auto exposure(const uint element, const float2 center, const float2 period) const -> struct Kiln_exposure;
    auto distorted(const uint element, const float2 center, const float2 period) const -> Unit_distortion;
    auto distorted(const uint4 elements, const Point_lanes centers, const float2 period) const -> Point_lanes;
    auto fired(const Surface_state held, const struct Kiln_exposure kiln) const -> Surface_state;
#endif
} material_kiln;

typedef struct ROLE(finish, 0.5F) material_firing {
    material_kiln kiln;
    packed_float2 blank PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length and width of green stock fired without a layout, 0 for an uncut surface");
    STAGE
} material_firing;

typedef struct material_perforations {
    uint32_t columns PARAMETER(parameter_unit_one, 0, 64, "Openings across a face, 0 for solid stock");
    uint32_t rows PARAMETER(parameter_unit_one, 0, 64, "Openings up a face, 0 for solid stock");
    packed_float2 size PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Width and height of each opening");
    packed_float2 pitch PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between opening centers");
    float corner PARAMETER(parameter_unit_meter, 0.0F, 0.25F, "Radius at the corners of each opening");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Depth of the opening through the piece, 0 for solid stock");
    float bevel PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Width of the transition from the face to the bore");
#ifdef __METAL_VERSION__
    auto opening(const Laid_unit laid) const -> Dual<2>;
#endif
} material_perforations;

typedef struct ROLE(substance, 1.0F) material_brick {
    material_units units;
    material_matrix clay;
    material_forming forming;
    material_kiln firing;
    material_pointing pointing;
    material_perforations perforations;
    STAGE
} material_brick;

#ifdef __METAL_VERSION__

struct Formed_clay {
    Surface_state state;
    Dual<2> wear;
};

struct Kiln_exposure {
    float heat;
    float reduction;
    float4 face;
    float2 setting;

    auto distortion(const material_kiln& kiln) const -> Unit_distortion {
        const float closed = metal::saturate(heat);
        return {float2(kiln.shrinkage) * closed, float2(kiln.bow) * closed};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FORMING]

inline auto material_forming::shaped(const Surface_state held, const Dual<2> wear) const -> Formed_clay {
    const Dual<2> formed = 1.0F - wear;
    const Strand_guide face = straight_guide(held.stock, 0.0F);
    const float4 dried = unit_draws(int4(as_type<int>(held.element), 1, 0, 0), seed);
    const Dual<2> strength = metal::mix(1.0F, 2.0F * dried.z, variation) * formed;
    const auto tooled = [&](const material_strands strands) {
        const uint stream = branch(strands.seed, held.element);
        const Dual<2> stray = tear > 0.0F ? ruggedness(held.stock, 2.0F * farthest_deviation * strands.length, raggedness, branch(stream, 1U)) * tear : Dual<2>();
        const Dual<2> drag = undulation(held.stock, strands.length, branch(stream, 2U));
        const Dual<2> pressure = exp(drag * variation);
        const Tooled_relief mark = strands.drawn<material_strand_tooled, Tooled_relief>(face.steered(stray));
        return Tooled_relief{mark.height * pressure, mark.spread * (pressure.value * pressure.value)};
    };
    const auto split = [&] {
        const float apart = 2.0F * farthest_deviation * metal::max(reach, finest_relief);
        const Dual<2> across = plane_axis(held.stock, bearing(math_tau * dried.y));
        const Dual<2> distance = across - apart * metal::rint(across.value / apart) + ruggedness(held.stock, farthest_deviation * reach, raggedness, branch(seed, 4U)) * tear;
        return power_cap(distance * (2.0F / gape), 1.0F, true) * (-0.5F * gape * farthest_deviation);
    };
    const Tooled_relief struck = (marks.active() ? tooled(marks) : Tooled_relief{}) + (creases.active() ? tooled(creases) : Tooled_relief{});
    const Dual<2> breakage = dried.x < cracked && gape > 0.0F ? split() : Dual<2>();
    const Dual<2> displaced = struck.height * strength + breakage;
    const Dual<2> swell_relief = swell > 0.0F ? ruggedness(held.stock, reach, raggedness, branch(seed, 1U)) * swell : Dual<2>();
    const Dual<2> exposed = skin > 0.0F ? mix(wear, 1.0F, unit_coverage(displaced + skin)) : wear;
    const auto surface = roughened(held.surface, struck.spread * (strength.value * strength.value), held.stock);
    const Surface_state face_clay = held.with<&Surface_state::surface, &Surface_state::wear>(surface, exposed.value).raised(displaced + swell_relief);
    const auto sanded = [&] {
        const Dual<2> patch = (1.0F - exposed) * exceeding(ruggedness(held.stock, reach, raggedness, branch(seed, 5U)), -0.4F, 1.5F);
        return sand.settled(face_clay, patch);
    };
    return {pores.settled(sand.share > 0.0F && sand.size > 0.0F ? sanded() : face_clay, formed), exposed};
}

inline auto material_forming::operator()(const Surface_state held) const -> Surface_state { return shaped(held, held.wear).state; }

// --- [FIRING]

inline auto material_kiln::exposure(const uint element, const float2 center, const float2 period) const -> Kiln_exposure {
    const int unit = as_type<int>(element);
    const float4 draw = unit_draws(int4(unit, 0, 0, 0), seed);
    const float4 other = unit_draws(int4(unit, 2, 0, 0), seed);
    const auto ranked = [&](const float own, const uint stream) { return population.rank(own, center, period, branch(seed, stream)); };
    const Steps<material_firing_lots> batches;
    const auto weight = [&](const uint index) { return lots[index].weight; };
    const float total = fold(batches, 0.0F, [&](const uint index, const float sum) { return sum + weight(index); });
    const material_firing_lot lot = total > 0.0F ? lots[weighted_index(batches, ranked(other.y, 6U), total, weight)] : material_firing_lot{};
    const float stray = strays > 0.0F ? metal::max(1.0F - ranked(draw.z, 7U) / strays, 0.0F) : 0.0F;
    const float temperature = heat + lot.heat + spread * normal_quantile(draw.x) + stray;
    return {temperature, lot.reduction, draw, other.xz};
}

inline auto material_kiln::distorted(const uint element, const float2 center, const float2 period) const -> Unit_distortion {
    return metal::any(float2(shrinkage) > 0.0F || float2(bow) != 0.0F) ? exposure(element, center, period).distortion(*this) : Unit_distortion{};
}

inline auto material_kiln::distorted(const uint4 elements, const Point_lanes centers, const float2 period) const -> Point_lanes {
    const auto heated = [&] {
        const uint4 roots = mixed_word(cell_root(seed) + elements);
        const auto draws = [&](const uint stream) { return mixed_word(mixed_word(mixed_word(roots + stream))); };
        const uint4 draw = draws(0U);
        const auto ranked = [&](const float4 own, const uint stream) {
            const auto grouped = [&] {
                const auto [repeats, pitch] = Lattice_repeat::fitted(period, float2(population.reach));
                const float4 x = centers.x / pitch.x;
                const float4 y = centers.y / pitch.y;
                const auto index = [](const float4 coordinate, const float repeat, const uint end) {
                    const uint4 cells = wrap_hash_cell<uint4>(metal::floor(coordinate)) + end;
                    return as_type<uint4>(wrapped_cell<true>(as_type<int4>(cells), int4(int(repeat))));
                };
                const uint field = cell_root(branch(seed, stream));
                const uint4 left = mixed_word(field + index(x, repeats.x, 0U));
                const uint4 right = mixed_word(field + index(x, repeats.x, 1U));
                const uint4 low = index(y, repeats.y, 0U);
                const uint4 high = index(y, repeats.y, 1U);
                const auto sample = [](const uint4 column, const uint4 row) { return normal_quantile(unit_draws(cell_word(mixed_word(column + row), 0))); };
                const float4 u = repeats.x == 1.0F ? float4(0.0F) : smootherstep(x - metal::floor(x));
                const float4 v = repeats.y == 1.0F ? float4(0.0F) : smootherstep(y - metal::floor(y));
                const float4 a = (1.0F - v) * (1.0F - u);
                const float4 b = (1.0F - v) * u;
                const float4 c = v * (1.0F - u);
                const float4 d = v * u;
                const float4 sum = a * sample(left, low) + b * sample(right, low) + c * sample(left, high) + d * sample(right, high);
                const float4 local = sum / metal::sqrt(a * a + b * b + c * c + d * d);
                const float4 independent = metal::sqrt(metal::max(1.0F - population.coherence * population.coherence, 0.0F)) * normal_quantile(own);
                return normal_survival(-(population.coherence * local + independent));
            };
            return population.reach > 0.0F && population.coherence > 0.0F ? grouped() : own;
        };
        const Steps<material_firing_lots> batches;
        const float total = fold(batches, 0.0F, [&](const uint index, const float sum) { return sum + lots[index].weight; });
        const auto allotted = [&] {
            struct Batch {
                float weight;
                float4 heat;
            };

            const float4 target = metal::min(ranked(unit_draws(cell_word(draws(2U), 1)), 6U), 1.0F - FLT_EPSILON) * total;
            return fold(batches, Batch{}, [&](const uint index, const Batch held) {
                const material_firing_lot lot = lots[index];
                return Batch{held.weight + lot.weight, metal::select(held.heat, float4(lot.heat), lot.weight > 0.0F && held.weight <= target)};
            }).heat;
        };
        const float4 lot = total > 0.0F ? allotted() : float4(0.0F);
        const float4 stray = strays > 0.0F ? metal::max(1.0F - ranked(unit_draws(cell_word(draw, 2)), 7U) / strays, 0.0F) : float4(0.0F);
        const float4 temperature = heat + lot + spread * normal_quantile(unit_draws(cell_word(draw, 0))) + stray;
        return Point_lanes::along(float2(shrinkage), metal::saturate(temperature));
    };
    return metal::any(float2(shrinkage) > 0.0F) ? heated() : Point_lanes{};
}

inline auto material_kiln::fired(const Surface_state held, const Kiln_exposure kiln) const -> Surface_state {
    const float season = metal::max(reach, finest_relief);
    const float across = drift > 0.0F ? drift * ruggedness(held.stock, season, raggedness, branch(seed, 1U)).value : 0.0F;
    const auto licked = [&] {
        const float from = front / season;
        return flash * exceeding(ruggedness(held.stock, season, raggedness, branch(seed, 2U)), 0.5F * from - normal_quantile(kiln.face.y), from).value;
    };
    const auto scorched = [&] {
        const float reach_in = margin * uneven(undulation(held.stock, farthest_deviation * margin, branch(seed, 3U)))(raggedness);
        return rim * metal::exp(metal::min(held.edge.value, 0.0F) / reach_in);
    };
    const auto covered = [&] {
        const Dual<2> along = plane_axis(held.stock, bearing(math_tau * kiln.setting.y)) / (2.0F * band);
        const float transition = front / (2.0F * band);
        const Blur blur = Blur::of(along.slope, along.variance + transition * transition / 12.0F);
        return shelter * wave_form(0.0F, 0.5F, 0.0F).averaged(along.value - metal::rint(along.value) + 0.25F, blur).level;
    };
    const float skinned =
        (kiln.face.w < flashed && flash != 0.0F ? licked() : 0.0F) + (rim != 0.0F && margin > 0.0F ? scorched() : 0.0F) - (band > 0.0F && kiln.setting.x < stacked ? covered() : 0.0F);
    const float hotter = metal::clamp(kiln.heat + across + skinned * (1.0F - held.wear), -1.0F, 1.0F);
    const auto tint_or_neutral = [](const float3 tint) { return metal::any(tint > 0.0F) ? metal::max(tint, FLT_MIN) : float3(1.0F); };
    const float3 cool = metal::log(tint_or_neutral(float3(soft)));
    const float3 hot = metal::log(tint_or_neutral(float3(hard)));
    const float3 tint = metal::exp(0.5F * hotter * (hot - cool + hotter * (hot + cool)));
    const float closed = metal::max(hotter, 0.0F) * (1.0F - held.wear);
    const float3 body = tinted(held.surface.base.rgb, tint * metal::mix(float3(1.0F), tint_or_neutral(float3(heart)), metal::mix(kiln.reduction, 1.0F, held.wear)));
    const auto surface =
        with<&metal_surface_properties::base, &metal_surface_properties::roughness>(held.surface, float4(body, held.surface.base.a), metal::mix(held.surface.roughness, sintered, closed));
    return held.with<&Surface_state::surface, &Surface_state::pores>(surface, held.pores * (1.0F - closed));
}

inline auto material_firing::operator()(const Surface_state held) const -> Surface_state {
    const auto cut = [&] {
        const auto [count, pitch] = Lattice_repeat::fitted(held.period, metal::max(float2(blank), finest_relief));
        const Lattice<2> grid = Lattice<2>::at(held.stock.point.xy / pitch, int2(count));
        const float2 center = (grid.origin + 0.5F) * pitch;
        const Surface_location within{float3((grid.local - 0.5F) * pitch, held.stock.point.z), held.stock.dx, held.stock.dy};
        const uint piece = held.element > 0U ? held.element : metal::max(hashed(grid.neighbor<true>(int2(0)), kiln.seed).x, 1U);
        const Kiln_exposure exposure = kiln.exposure(piece, center, held.period.length);
        const Unit_distortion shape = exposure.distortion(kiln);
        const material_crown warp{.rise = shape.bow, .fullness = 2.0F, .share = 1.0F, .rolls = 1U};
        const auto inset = [&](const Dual_vector<2, 2> normal) { return abs(normal[0]) * shape.shrinkage.x + abs(normal[1]) * shape.shrinkage.y; };
        const bool shaped = held.edge.value > material_texel_unformed().edge_distance;
        const Surface_corner corner = shaped ? held.corner : unit_box(within, 0.5F * pitch, inset, uint2(piece, kiln.seed));
        const Dual<2> edge = shaped ? held.edge + inset(unit_normal(held.stock, held.edge)) : corner.distance();
        return kiln.fired(held.with<&Surface_state::edge, &Surface_state::corner, &Surface_state::element>(edge, corner, piece).raised(warp.raised(within, 0.5F * pitch)), exposure);
    };
    const auto formed = [&] {
        const auto batch = with<&material_kiln::population>(kiln, held.element > 0U ? material_population{} : kiln.population);
        const uint piece = held.element > 0U ? held.element : held.surroundings.region;
        return kiln.fired(held, batch.exposure(piece, held.site.point.xy, held.period.length));
    };
    return metal::all(float2(blank) > 0.0F) && !metal::isfinite(held.bed.value) ? cut() : formed();
}

// --- [PERFORATIONS]

inline auto material_perforations::opening(const Laid_unit laid) const -> Dual<2> {
    const auto bore = [&] {
        const float2 dimensions = float2(size);
        const float2 repeat = metal::max(float2(pitch), dimensions);
        const float2 limit = (float2(columns, rows) - 1.0F) * 0.5F;
        const float2 index = metal::clamp(metal::rint(laid.within.point.xy / repeat + limit) - limit, -limit, limit);
        const Surface_location local{laid.within.point - float3(index * repeat, 0.0F), laid.within.dx, laid.within.dy};
        const float radius = metal::min(corner, 0.5F * metal::min(dimensions.x, dimensions.y));
        const auto side = [&](const float2 axis) { return abs(plane_axis(local, axis)) - (0.5F * metal::dot(dimensions, axis) - radius); };
        const Dual<2> edge = corner_distance(side(float2(1.0F, 0.0F)), side(float2(0.0F, 1.0F))) - radius;
        const float2 span = laid.within.span().xy / repeat;
        const float seen = noise_visibility(metal::max(span.x, span.y));
        const auto mean = [&] {
            const float area = dimensions.x * dimensions.y - (4.0F - M_PI_F) * radius * radius;
            const float2 half_array = (limit + 0.5F) * repeat;
            const auto inside = [&](const float2 axis) {
                const Dual<2> across = plane_axis(laid.within, axis);
                const float end = metal::dot(half_array, axis);
                return band_coverage(across, end);
            };
            return inside(float2(1.0F, 0.0F)) * inside(float2(0.0F, 1.0F)) * (area / (repeat.x * repeat.y));
        };
        const Dual<2> cavity = coverage(edge, bevel);
        return unit_coverage(laid.state.edge) * (seen < 1.0F ? mix(mean(), cavity, seen) : cavity);
    };
    return columns > 0U && rows > 0U && size.x > 0.0F && size.y > 0.0F && depth > 0.0F ? bore() : Dual<2>();
}

// --- [MASONRY]

inline auto material_brick::operator()(const Surface_state held) const -> Surface_state {
    const Laid_unit laid = units.laid(held, [&](const auto key, const auto center, const float2 period) { return firing.distorted(key, center, period); });
    const Kiln_exposure kiln = firing.exposure(laid.state.element, laid.center, laid.period);
    const Dual<2> hole = perforations.opening(laid);
    const Dual<2> wear = mix(laid.wear, 1.0F, hole);
    const Formed_clay piece = forming.shaped(clay.formed(laid.state, {.wear = wear}).surface(), wear);
    const Surface_state wall = firing.fired(piece.state, kiln) >> pointing;
    return laid.clipped(wall.raised(-hole * perforations.depth), 1.0F - hole.value);
}

#endif
