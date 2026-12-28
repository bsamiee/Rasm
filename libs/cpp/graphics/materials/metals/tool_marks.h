#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_blow_grades = 8, material_abrasion_grades = 4, material_cutter_teeth = 32, material_spot_overlap = 3 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_undulation {
    float amplitude PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Rise of a wave above the flat sheet") USUAL(0.0F, 0.0005F);
    float wavelength PARAMETER(parameter_unit_meter, 0.0001F, 10.0F, "Distance between waves across the lay") USUAL(0.001F, 0.5F);
    float stretch PARAMETER(parameter_unit_one, 0.01F, 100.0F, "Length of a wave along the lay over its width");
} material_undulation;

typedef struct material_blows {
    float share PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Area under dents over the area struck, past 1 where they land on each other and 0 for none") USUAL(0.01F, 4.0F);
    float size PARAMETER(parameter_unit_meter, 0.00001F, 1.0F, "Length of the largest dent") USUAL(0.0001F, 0.03F);
    float least PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Smallest dent of a grade over its largest");
    float slope PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Steepest slope of a dent's wall, its depth being a quarter of that over its width, negative raising grains") USUAL(0.03F, 0.6F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that slope that differs from dent to dent");
    float softness PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Height over which the ridge between dents rounds off") USUAL(0.000001F, 0.00005F);
    float stretch PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Halvings of a dent's width against its length, 0 for a round one, as angular grit and a cross peen strike") USUAL(0.0F, 1.5F);
    float turn PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Farthest a long dent turns from the lay, every direction being equal at a quarter turn");
    float abundance PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Area under dents of the next grade, half as wide, over that of this one");
    float clustering PARAMETER(parameter_unit_one,
        0.0F,
        4.0F,
        "How far dents gather in clusters, as the fall of the logarithm of their number from a crowded place, which keeps the share above, to an average one, 0 striking evenly") USUAL(0.0F, 2.5F);
    float cluster PARAMETER(parameter_unit_meter, 0.00001F, 10.0F, "Distance between crowded places") USUAL(0.005F, 0.1F);
    uint32_t grades PARAMETER(parameter_unit_one, 0, material_blow_grades, "Halvings of the size");
#ifdef __METAL_VERSION__
    auto active() const -> bool { return grades > 0U && share > 0.0F && slope != 0.0F; }

    auto narrowing() const -> float { return metal::exp2(stretch); }

    auto depth() const -> float { return 0.25F * metal::abs(slope) * size / narrowing(); }

    auto crowding() const -> float;
#endif
} material_blows;

typedef struct material_cut {
    float feed PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Advance between passes of the edge, 0 cutting nothing") USUAL(0.00005F, 0.002F);
    float nose PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Radius at the tip of the edge") USUAL(0.0F, 0.003F);
    float flank PARAMETER(parameter_unit_one, 0.001F, 100.0F, "Steepest slope the sides of the edge leave") USUAL(0.2F, 2.0F);
    float crossing PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Angle between 2 sets of cuts, 0 cutting one");
    float heel PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Height of the ridges the trailing edge of a cutter takes off as it crosses back, over the whole ridge, 0 where the head leans clear")
        USUAL(0.0F, 0.3F);
    float runout PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Farthest one edge sits from the next in depth") USUAL(0.0F, 0.00001F);
    float chatter PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Rise of the ripples a vibrating edge leaves along its path") USUAL(0.0F, 0.00001F);
    float chatter_wavelength PARAMETER(parameter_unit_meter, 0.0001F, 0.1F, "Distance the edge travels in one vibration") USUAL(0.0005F, 0.01F);
    float chatter_shift PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a vibration by which one cut lags the last, slanting the ripples") USUAL(0.05F, 0.4F);
    float burr PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Rise of the lip an edge turns up where its cut ends") USUAL(0.0F, 0.00003F);
    float burr_width PARAMETER(parameter_unit_meter, 0.000001F, 0.001F, "Width of that lip");
    uint32_t teeth PARAMETER(parameter_unit_one, 0, material_cutter_teeth, "Edges of the cutter, the runout repeating after as many cuts, 0 for cuts that differ at random");
#ifdef __METAL_VERSION__
    auto tip() const -> float { return metal::max(nose * flank, FLT_MIN); }

    auto profile(const float side) const -> float { return flank * side * side / (metal::sqrt(side * side + tip() * tip()) + tip()); }

    auto ridge() const -> float { return profile(0.5F * feed); }
#endif
} material_cut;

typedef struct material_abrasion {
    material_strands grooves MEANING("Widest grooves the grit leaves");
    float abundance PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Area under the grooves of the next grade over that under these, a grade being the last one shrunk until their widths meet")
        USUAL(1.0F, 4.0F);
    float pressure PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Halvings and doublings of the depth between strips of the belt or wheel") USUAL(0.0F, 0.5F);
    float pass PARAMETER(parameter_unit_meter, 0.0001F, 10.0F, "Width of a strip") USUAL(0.005F, 0.15F);
    float lap PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a strip over which its pressure eases into that of the next") USUAL(0.1F, 0.5F);
    float stroke PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance a strip runs before the tool lifts and lands again, 0 running past the edge") USUAL(0.0F, 2.0F);
    float loss PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Fraction of the clean metal's reflected light lost on the worked area, 0 for a bright finish");
    uint32_t grades PARAMETER(parameter_unit_one, 0, material_abrasion_grades, "Grades of grit from the widest grooves down, 0 leaving none");
#ifdef __METAL_VERSION__
    auto active() const -> bool { return grades > 0U && grooves.depth != 0.0F && grooves.active(); }

    auto alignment() const -> float {
        const float axial = safe_div(metal::sin(grooves.orientation_spread), grooves.orientation_spread, 1.0F);
        return metal::saturate(axial * axial);
    }
#endif
} material_abrasion;

typedef struct material_lay {
    packed_float2 center PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Middle of a round lay") USUAL(-1.0F, 1.0F);
    material_undulation waver MEANING("Sideways stray of the path from its line, its waves measured across and along the feed");
    float angle PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction of the strokes or of the feed");
    float sweep PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Radius of the arcs a rotating cutter leaves, 0 stroking straight") USUAL(0.0F, 0.1F);
    float spot PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Radius a round lay reaches, 0 laying strokes in one direction");
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between spots, or between lanes of a cutter, 0 laying one") USUAL(0.0F, 0.1F);
    float wander PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Farthest a spot lands from its place over the pitch, 0 set by a machine") USUAL(0.0F, 0.15F);
    float tilt PARAMETER(parameter_unit_one, 0.0F, 0.1F, "Steepest slope a spot or lane is cut at, each its own way") USUAL(0.0F, 0.005F);
    float repeat PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance along the lay after which dents return, the turn of a roll, 0 for dents that never do") USUAL(0.0F, 2.5F);
} material_lay;

#ifdef __METAL_VERSION__

#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/noise.h"

struct Tool_path {
    Strand_guide guide;
    Strand_guide trailing;
    Dual<2> level;
    uint key;
};

struct Edge_marks {
    Dual<2> height;
    Dual<2> burr;
    float3 spread;
};

struct Abrasive_contact {
    Tooled_relief relief{};
    Dual<2> untouched = 1.0F;
    float intact = 1.0F;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RELIEF]

static inline auto even_spread(const Surface_location at, const float power) -> float3 {
    return 0.5F * power * float3(metal::length_squared(at.dx), metal::length_squared(at.dy), metal::dot(at.dx, at.dy));
}

static inline auto directional_spread(const float2 slope, const float power) -> float3 { return power * float3(slope * slope, slope.x * slope.y); }

static inline auto across_spread(const Strand_guide guide, const float power) -> float3 {
    const auto metric = guide.metric();
    const float3 across = directional_spread(metric[1], power);
    const float inside = (metal::length_squared(metric[0]) + metal::length_squared(metric[1])) / 12.0F;
    const float turned = safe_div(inside, inside + guide.across.value * guide.across.value);
    return guide.closed ? metal::mix(across, 0.5F * (across + directional_spread(metric[0], power)), turned) : across;
}

static inline auto undulating(const Strand_guide lay, const float wavelength, const float stretch, const uint field) -> Dual<2> {
    const Dual_vector<2, 2> point{{{lay.along / (wavelength * stretch), lay.across / wavelength}}};
    return gradient_noise(field)(placed(float2(0.0F), 1.0F).moved(point));
}

static inline auto undulating(const Strand_guide lay, const material_undulation wave, const uint field) -> Dual<2> {
    return wave.amplitude > 0.0F ? undulating(lay, wave.wavelength, wave.stretch, field) * wave.amplitude : Dual<2>(0.0F);
}

// --- [PATHS]

static inline auto rolled(const Surface_location at, const material_lay lay) -> Surface_location {
    const float3 heading(bearing(lay.angle), 0.0F);
    const float turns = lay.repeat > 0.0F ? metal::floor(metal::dot(at.point, heading) / lay.repeat) : 0.0F;
    return {at.point - heading * (turns * lay.repeat), at.dx, at.dy};
}

[[gnu::always_inline]] static inline auto tool_path(const material_lay lay, const Surface_location at, const uint field) -> Tool_path {
    const Strand_guide feed = straight_guide(at, lay.angle);
    const auto leaning = [&](const float2 middle, const uint key) -> Dual<2> {
        const float4 draw = unit_draws(pcg(uint4(key, field, 0U, 1U)));
        const float2 heading = bearing(math_tau * draw.x);
        return (plane_axis(at, heading) - metal::dot(middle, heading)) * (lay.tilt * metal::sqrt(draw.y));
    };
    const auto spotted = [&]() -> Tool_path {
        constexpr uint widest = 2U * (material_spot_overlap + 1U) + 1U;
        const float2 origin = metal::floor((at.point.xy - lay.center) / lay.pitch);
        const float radius = metal::min(lay.spot, float(material_spot_overlap) * lay.pitch);
        const uint side = 2U * Steps<material_spot_overlap + 1>(metal::ceil(radius / lay.pitch + lay.wander)).count + 1U;
        const auto key = [&](const float2 cell) { return pcg(uint3(as_type<uint2>(int2(cell)), field)); };
        const auto middle = [&](const float2 cell) { return lay.center + lay.pitch * (cell + 0.5F + (lay.wander > 0.0F ? lay.wander * (2.0F * unit_draws(key(cell)).yz - 1.0F) : float2(0.0F))); };
        const float2 top = fold(
            Steps<widest * widest>(side * side),
            float2(-INFINITY),
            [&](const uint index, const float2 held) {
                const float2 cell = origin + float(side / 2U) - float2(index % side, index / side);
                return metal::distance_squared(at.point.xy, middle(cell)) < radius * radius ? cell : held;
            },
            [](const float2 held) { return !metal::isfinite(held.x); });
        const float2 cell = metal::isfinite(top.x) ? top : origin;
        const float2 center = middle(cell);
        const uint own = key(cell).x;
        const Strand_guide turning = round_guide(at, center);
        return {turning, turning, lay.tilt > 0.0F ? leaning(center, own) : Dual<2>(), own};
    };
    const auto laned = [&]() -> Tool_path {
        const float lane = lay.pitch > 0.0F ? metal::floor(feed.across.value / lay.pitch) : 0.0F;
        const uint key = branch(field, as_type<uint>(int(lane)));
        const float2 heading = bearing(lay.angle);
        const float2 middle = lay.sweep * unit_draws(pcg(uint3(key, 0U, 0U))).x * heading + lay.pitch * (lane + 0.5F) * float2(-heading.y, heading.x);
        const Surface_location local{at.point - float3(middle, 0.0F), at.dx, at.dy};
        return {swept_guide(local, lay.angle - M_PI_2_F, lay.sweep), swept_guide(local, lay.angle + M_PI_2_F, lay.sweep), lay.tilt > 0.0F ? leaning(middle, key) : Dual<2>(), key};
    };
    const auto turned = [&]() -> Tool_path {
        const Strand_guide turning = round_guide(at, lay.center);
        return {turning, turning, Dual<2>(0.0F), field};
    };
    const Tool_path path = lay.spot > 0.0F ? (lay.pitch > 0.0F ? spotted() : turned()) : lay.sweep > 0.0F ? laned() : Tool_path{feed, feed, Dual<2>(0.0F), field};
    const auto strayed = [&]() -> Tool_path {
        const Dual<2> stray = undulating(feed, lay.waver, branch(path.key, 2U));
        return {path.guide.steered(stray), path.trailing.steered(stray), path.level, path.key};
    };
    return lay.waver.amplitude > 0.0F ? strayed() : path;
}

// --- [BLOWS]

inline auto material_blows::crowding() const -> float {
    return clustering > 0.0F ? normal_survival(1.0F) + metal::exp(clustering * (0.5F * clustering - 1.0F)) * normal_survival(clustering - 1.0F) : 1.0F;
}

[[gnu::always_inline]] static inline auto struck(const material_blows blow, const Surface_location at, const uint field, const float angle = 0.0F) -> Tooled_relief {
    const float steepest = metal::abs(blow.slope);
    const float rate = safe_div(1.0F, blow.softness);
    const float narrowing = blow.narrowing();
    const auto joined = [&](const Dual<2> first, const Dual<2> second) {
        const bool deeper = second.value > first.value;
        const Dual<2> high = select(first, second, deeper);
        const Dual<2> low = select(second, first, deeper);
        const auto rounded = [&]() -> Dual<2> {
            const float2 scaled = metal::exp(float2(low.value - high.value, -high.value) * rate);
            const float total = 1.0F + (scaled.x - scaled.y);
            const float2 weights = float2(1.0F, scaled.x) / total;
            const float2 slope = weights.x * high.slope + weights.y * low.slope;
            const auto bend = [&](const Dual<2> dent) { return dent.curvature + Dual<2>::outer(dent.slope, (dent.slope - slope) * rate); };
            return {high.value + blow.softness * metal::log(total), slope, weights.x * bend(high) + weights.y * bend(low), high.variance};
        };
        return rate > 0.0F && low.value > 0.0F ? rounded() : high;
    };
    const auto landed = [&](const Boolean_element<2> dent) {
        const float2 middle = (at.point.xy - dent.local.value() * dent.radius) / blow.cluster;
        return dent.draw.z < metal::exp(blow.clustering * (gradient_noise_slope(middle, branch(field, 64U)).w / noise_deviation - 1.0F));
    };
    const auto sunk = [&](const Tooled_relief before, const Boolean_element<2> dent) -> Tooled_relief {
        const auto lying = [&] {
            const auto local = rotation(-angle - blow.turn * (2.0F * dent.draw.w - 1.0F)) * dent.local;
            return squared(local[0]) + squared(local[1]) * (narrowing * narrowing);
        };
        const Dual<2> inside = 1.0F - (narrowing > 1.0F ? lying() : dot(dent.local, dent.local));
        const float deep = 0.5F * steepest * dent.radius / narrowing * (1.0F - blow.spread * dent.draw.y);
        return inside.value > 0.0F && (blow.clustering <= 0.0F || landed(dent)) ? Tooled_relief{joined(before.height, inside * deep), before.spread} : before;
    };
    const auto dented = [&]() -> Tooled_relief {
        const float crowding = blow.crowding();
        const float flatness = 1.0F / (narrowing * narrowing);
        const float power = 0.25F * steepest * steepest * (1.0F + flatness) * (1.0F - blow.spread + blow.spread * blow.spread / 3.0F);
        const float order = (1.0F - flatness) / (1.0F + flatness) * safe_div(metal::sin(2.0F * blow.turn), 2.0F * blow.turn, 1.0F);
        const float2 heading = bearing(angle);
        const float3 lie = 0.5F * (directional_spread(at.differential(float3(heading, 0.0F)), 1.0F - order) + directional_spread(at.differential(float3(-heading.y, heading.x, 0.0F)), 1.0F + order));
        const auto gathered = [&](const Tooled_relief before, const Tooled_relief drawn, const Boolean_level grade) -> Tooled_relief {
            const float cover = grade.share * crowding / narrowing;
            const float deep = 0.5F * steepest * grade.radius / narrowing * (1.0F - 0.5F * blow.spread);
            const float sinking = 1.0F - shading::survival_integral(cover);
            const float second = metal::max(1.0F - safe_div(2.0F * sinking, cover, 1.0F), 0.0F);
            const Dual<2> room = max(1.0F - before.height * safe_div(1.0F, deep), 0.0F);
            const Dual<2> unseen(0.0F, 0.0F, metal::float2x2(0.0F), metal::max(second - sinking * sinking, 0.0F) * deep * deep * grade.hidden());
            return {
                joined(before.height, drawn.height * grade.seen) + room * (deep * sinking * (1.0F - grade.seen)) + unseen,
                before.spread + lie * (power * shading::removed_share(cover) * grade.hidden())
            };
        };
        const Tooled_relief all =
            boolean_fold<2>(Boolean_model{.share = blow.share * narrowing, .size = blow.size, .least = blow.least, .falloff = blow.abundance, .levels = blow.grades}, at, field, Tooled_relief{}, sunk, gathered);
        return {blow.slope > 0.0F ? -all.height : all.height, all.spread};
    };
    return blow.active() ? dented() : Tooled_relief{};
}

// --- [EDGES]

[[gnu::always_inline]] static inline auto cut_by(const material_cut cut, const Tool_path path, const Dual<2> stock) -> Edge_marks {
    struct Cuts {
        Dual<2> first = INFINITY;
        Dual<2> second = INFINITY;
    };

    struct Moments {
        float mean = 0.0F;
        float square = 0.0F;
    };

    const float tip = cut.tip();
    const float ridge = cut.ridge();
    const uint sets = cut.crossing > 0.0F ? 2U : 1U;
    const float teeth = float(metal::min(cut.teeth, uint(material_cutter_teeth)));
    const auto guide_of = [&](const uint set) -> Strand_guide {
        const auto turned = rotation(float(sets - 1U) * (float(set) - 0.5F) * cut.crossing);
        const Strand_guide lead = path.guide;
        return set < sets ? Strand_guide{lead.along * turned[0].x + lead.across * turned[0].y, lead.along * turned[1].x + lead.across * turned[1].y, lead.closed} : path.trailing;
    };
    const auto cut_at = [&](const uint index) -> Dual<2> {
        const uint set = index / 3U;
        const Strand_guide guide = guide_of(set);
        const float line = metal::floor(guide.across.value / cut.feed) + float(index % 3U) - 1.0F;
        const auto runout = [&] {
            const float tooth = teeth > 0.0F ? line - teeth * metal::floor(line / teeth) : line;
            return cut.runout * unit_draws(pcg(uint4(as_type<uint>(int(tooth)), set, path.key, 0U))).x;
        };
        const Dual<2> side = guide.across - (line + 0.5F) * cut.feed;
        const float lifted = set < sets ? 0.0F : (1.0F - cut.heel) * ridge;
        const Dual<2> profile = (sqrt(squared(side) + tip * tip) - tip) * cut.flank + (cut.runout > 0.0F ? runout() : 0.0F) + lifted;
        const auto shaken = [&] {
            const float waves = math_tau / cut.chatter_wavelength;
            const Dual<2> phase = guide.along * (guide.closed ? math_tau * metal::round(waves * metal::abs(guide.across.value)) : waves) + math_tau * cut.chatter_shift * line;
            const Dual<2> visible = noise_visibility(sqrt(phase.without_unresolved_variance().slope_energy()) / math_tau);
            const float sine = metal::sin(phase.value);
            return visible.value > 0.0F ? phase.mapped(sine, metal::cos(phase.value), -sine) * (0.5F * cut.chatter * visible) : Dual<2>();
        };
        return cut.chatter > 0.0F ? profile + shaken() : profile;
    };
    const Dual<2> metres = sqrt(path.guide.across.without_unresolved_variance().slope_energy());
    const Dual<2> visible = noise_visibility(2.0F * metres / cut.feed);
    const auto machined = [&] {
        const uint directions = sets + uint(cut.heel > 0.0F);
        return fold(Steps<9>(3U * directions), Cuts{}, [&](const uint index, const Cuts held) {
            const Dual<2> next = cut_at(index);
            return next.value < held.first.value ? Cuts{next, held.first} : next.value < held.second.value ? Cuts{held.first, next} : held;
        });
    };
    const Cuts found = visible.value > 0.0F ? machined() : Cuts{0.0F, INFINITY};
    const auto lip = [&] {
        const Dual<2> old = stock.without_unresolved_variance();
        const bool kept = old.value < found.first.value;
        const Dual<2> gap = (kept ? found.first : min(found.second, old)) - (kept ? old : found.first);
        const Dual<2> beside = gap * safe_div(metres, sqrt(gap.slope_energy()) * cut.burr_width, 0x1p60F);
        return beside.value < 1.0F ? coverage(beside * 2.0F - 1.0F, 2.0F) * (cut.burr * visible) : Dual<2>();
    };
    const Moments worn = fold(Steps<3U>(), Moments{}, [&](const uint index, const Moments sum) -> Moments {
        constexpr metal::array<float2, 3> quadrature{{{0.112701665F, 0.277777778F}, {0.5F, 0.444444444F}, {0.887298335F, 0.277777778F}}};
        const float height = cut.profile(0.5F * cut.feed * quadrature[index].x);
        return {sum.mean + quadrature[index].y * height, sum.square + quadrature[index].y * height * height};
    });
    const float mean = (sets > 1U ? 2.0F / 3.0F : 1.0F) * worn.mean + 0.5F * cut.runout;
    const float variance = metal::max((sets > 1U ? 0.5F : 1.0F) * worn.square - (sets > 1U ? 4.0F / 9.0F : 1.0F) * worn.mean * worn.mean, 0.0F) + cut.runout * cut.runout / 12.0F;
    const float hidden = 1.0F - visible.value * visible.value;
    const float half_feed = 0.5F * cut.feed / tip;
    const float power = cut.flank * cut.flank * (1.0F - metal::atan(half_feed) / half_feed) * hidden;
    const float3 spread = 0.5F * (across_spread(guide_of(0U), power) + across_spread(guide_of(sets - 1U), power));
    const Dual<2> height = found.first * visible + mean * (1.0F - visible);
    return {with<&Dual<2>::variance>(height, height.variance + variance * hidden), cut.burr > 0.0F && visible.value > 0.0F ? lip() : Dual<2>(), spread};
}

// --- [GRIT]

[[gnu::always_inline]] static inline auto abraded(const material_abrasion abrasion, const Tool_path path, const float film, const Dual<2> contact) -> Abrasive_contact {
    constexpr float thinnest = 1.0e-8F;
    const material_strands grit = abrasion.grooves;
    const float spacing = metal::max(2.0F * grit.width_spread, 1.0F);
    const uint grades = abrasion.abundance > 0.0F ? abrasion.grades : metal::min(abrasion.grades, 1U);
    const float order = abrasion.alignment();
    const float2 normal = rotation(grit.orientation)[1];
    const Dual<2> place = (path.guide.closed ? path.guide.across : path.guide.along * normal.x + path.guide.across * normal.y) * safe_div(1.0F, abrasion.pass) + 0.5F * abrasion.lap;
    const float join = metal::rint(place.value);
    const auto pressed = [&] {
        constexpr float triangular_variance = 1.0F / 6.0F;
        constexpr float overlap = 9.0F / 35.0F;
        const Dual<2> visible = noise_visibility(sqrt(place.without_unresolved_variance().slope_energy()));
        const auto stripped = [&] {
            const Dual<2> blend = coverage(join - place, abrasion.lap);
            const auto strip = [&](const float index) { return Dual<2>(triangular_quantile(unit_draws(pcg(uint3(as_type<uint>(int(index)), path.key, 3U))).x)); };
            return mix(strip(join - 1.0F), strip(join), blend) * visible;
        };
        const float unseen = triangular_variance * (1.0F - overlap * abrasion.lap) * (1.0F - visible.value * visible.value);
        const Dual<2> belt = (visible.value > 0.0F ? stripped() : Dual<2>()) + Dual<2>(0.0F, 0.0F, metal::float2x2(0.0F), unseen);
        const auto pad = [&] {
            const Dual<2> patch = undulating(path.guide, abrasion.pass, 1.0F, branch(path.key, 4U));
            return belt * metal::sqrt(order) + patch * (metal::sqrt(triangular_variance * (1.0F - order)) / noise_deviation);
        };
        const Dual<2> load = (path.guide.closed || order >= 1.0F ? belt : pad()) * (M_LN2_F * abrasion.pressure);
        return exp(load + 0.5F * load.variance);
    };
    const auto lifted = [&] {
        const float ease = metal::max(abrasion.lap * abrasion.pass, grit.width);
        const float start = unit_draws(pcg(uint3(as_type<uint>(int(metal::floor(place.value))), path.key, 5U))).x;
        const Dual<2> run = path.guide.along / abrasion.stroke + start;
        const Dual<2> visible = noise_visibility(sqrt(run.without_unresolved_variance().slope_energy()));
        const Dual<2> landed = smoothstep(0.0F, ease, abs(run - metal::rint(run.value)) * abrasion.stroke);
        return mix(Dual<2>(metal::saturate(1.0F - ease / abrasion.stroke)), landed, visible);
    };
    const bool varying = abrasion.pressure > 0.0F && abrasion.pass > 0.0F;
    const Dual<2> steady = contact * (abrasion.stroke > 0.0F && !path.guide.closed ? lifted() : Dual<2>(1.0F));
    const Dual<2> load = varying ? steady * pressed() : steady;
    const float core = metal::rsqrt(metal::max(Strand_section::conserving * grit.displaced, 1.0F));
    const auto metric = path.guide.metric();
    const float isotropic = 0.5F * (metal::length_squared(metric[0]) + metal::length_squared(metric[1]));
    const float pixel = metal::sqrt(metal::mix(isotropic, metal::length_squared(metric * normal), order));
    const float cover = metal::max(film, thinnest);
    return fold(Steps<material_abrasion_grades>(grades), Abrasive_contact{}, [&](const uint grade, const Abrasive_contact held) -> Abrasive_contact {
        const float scale = metal::exp2(-spacing * float(grade));
        const auto grooves = with<&material_strands::length,
            &material_strands::width,
            &material_strands::depth,
            &material_strands::curvature,
            &material_strands::curvature_spread,
            &material_strands::density,
            &material_strands::seed>(grit,
            grit.length * scale,
            grit.width * scale,
            grit.depth * scale,
            grit.curvature / scale,
            grit.curvature_spread / scale,
            grit.density * (grade > 0U ? metal::powr(abrasion.abundance, float(grade)) : 1.0F),
            pcg(uint3(grit.seed, path.key, grade)).x);
        const Strand_contact marks = grooves.template drawn<material_strand_tooled / material_abrasion_grades, Strand_contact, true>(path.guide);
        const Dual<2> erased = grit.effaced * (1.0F - held.untouched);
        const Dual<2> retained = 1.0F - erased;
        const float variance = erased.value * grit.effaced * held.untouched.value;
        const Dual<2> height = marks.height * load;
        const float3 spread = marks.spread * (squared(load).value * (retained.value * retained.value + variance)) + directional_spread(height.slope, variance);
        const auto scoured = [&] {
            const float depth = -grooves.depth * load.value;
            const float through = depth > cover ? core * metal::sqrt(1.0F - metal::sqrt(cover / depth)) : 0.0F;
            const float visible = noise_visibility(pixel / grooves.width);
            const float removed = through * marks.coverage();
            return visible > 0.0F ? metal::mix(removed, coverage(height + cover).value, visible) : removed;
        };
        return {held.relief + Tooled_relief{height * retained, spread}, held.untouched * Dual<2>(marks.clear, -marks.edge), grooves.depth < 0.0F ? held.intact * (1.0F - scoured()) : held.intact};
    });
}

#endif
