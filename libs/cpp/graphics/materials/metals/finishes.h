#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_undulation_count = 3, material_blow_causes = 2, material_blow_grades = 8, material_abrasion_grades = 4, material_cutter_teeth = 32, material_spot_overlap = 3 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_undulation {
    float amplitude PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Rise of a wave above the flat sheet") USUAL(0.0F, 0.0005F);
    float wavelength PARAMETER(parameter_unit_meter, 0.0001F, 10.0F, "Distance between waves across the lay") USUAL(0.001F, 0.5F);
    float stretch PARAMETER(parameter_unit_one, 0.01F, 100.0F, "Length of a wave along the lay over its width");
} material_undulation;

typedef struct material_blows {
    float share PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Area under dents over the area struck, past 1 where they land on each other and 0 for none") USUAL(0.01F, 4.0F);
    float size PARAMETER(parameter_unit_meter, 0.00001F, 1.0F, "Diameter of the largest dent") USUAL(0.0001F, 0.03F);
    float least PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Smallest dent of a grade over its largest");
    float slope PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Steepest slope of a dent's wall, its depth being a quarter of that over its width, negative raising grains") USUAL(0.03F, 0.6F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that slope that differs from dent to dent");
    float softness PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Height over which the ridge between dents rounds off") USUAL(0.000001F, 0.00005F);
    float abundance PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Area under dents of the next grade, half as wide, over that of this one");
    float clustering PARAMETER(parameter_unit_one,
        0.0F,
        4.0F,
        "How far dents gather in clusters, as the fall of the logarithm of their number from a crowded place, which keeps the share above, to an average one, 0 striking evenly") USUAL(0.0F, 2.5F);
    float cluster PARAMETER(parameter_unit_meter, 0.00001F, 10.0F, "Distance between crowded places") USUAL(0.005F, 0.1F);
    uint32_t grades PARAMETER(parameter_unit_one, 0, material_blow_grades, "Halvings of the size");
} material_blows;

typedef struct material_cut {
    float feed PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Advance between passes of the edge, 0 cutting nothing") USUAL(0.00005F, 0.002F);
    float nose PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Radius at the tip of the edge") USUAL(0.0F, 0.003F);
    float flank PARAMETER(parameter_unit_one, 0.001F, 100.0F, "Steepest slope the sides of the edge leave") USUAL(0.2F, 2.0F);
    float land PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height above the deepest cut at which the stock keeps its old face, 0 leaving none of it");
    float crossing PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Angle between 2 sets of passes, 0 cutting one");
    float runout PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Farthest one edge sits from the next in depth") USUAL(0.0F, 0.00001F);
    float chatter PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Rise of the ripples a vibrating edge leaves along its path") USUAL(0.0F, 0.00001F);
    float chatter_wavelength PARAMETER(parameter_unit_meter, 0.0001F, 0.1F, "Distance the edge travels in one vibration") USUAL(0.0005F, 0.01F);
    float chatter_shift PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a vibration by which one pass lags the last, slanting the ripples") USUAL(0.05F, 0.4F);
    float burr PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Rise of the lip an edge turns up where its cut ends") USUAL(0.0F, 0.00003F);
    float burr_width PARAMETER(parameter_unit_meter, 0.000001F, 0.001F, "Width of that lip");
    uint32_t teeth PARAMETER(parameter_unit_one, 0, material_cutter_teeth, "Edges of the cutter, the runout repeating after as many passes, 0 for passes that differ at random");
} material_cut;

typedef struct material_abrasion {
    material_strands grooves MEANING("Widest grooves the grit leaves");
    float abundance PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Area under the grooves of the next grade over that under these, a grade being the last one shrunk until their widths meet")
        USUAL(1.0F, 4.0F);
    float pressure PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Halvings and doublings of the depth between passes of the belt or wheel") USUAL(0.0F, 0.5F);
    float pass PARAMETER(parameter_unit_meter, 0.0001F, 10.0F, "Width of a pass") USUAL(0.005F, 0.15F);
    float lap PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a pass over which its pressure eases into that of the next") USUAL(0.1F, 0.5F);
    float loss PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Fraction of the clean metal's reflected light lost on the worked area, 0 for a bright finish");
    uint32_t grades PARAMETER(parameter_unit_one, 0, material_abrasion_grades, "Grades of grit from the widest grooves down, 0 leaving none");
#ifdef __METAL_VERSION__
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
} material_lay;

typedef struct ROLE(finish, 0.1F) material_finish {
    material_undulation undulations[material_undulation_count];
    material_blows blows[material_blow_causes];
    material_cut cut;
    material_abrasion abrasion;
    material_lay lay;
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness inside the finest mark") USUAL(0.03F, 0.6F);
    float mottle PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Halvings and doublings of that roughness between patches") USUAL(0.0F, 0.3F);
    float mottle_size PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Distance between patches across the lay, up to 3 times that along a single direction of work") USUAL(0.005F, 0.1F);
    float haze PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light a wider lobe scatters");
    float haze_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Width of that lobe between the roughness and 1");
    float etch PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the grain relief the finish leaves open, 0 smearing the grains under");
    uint32_t seed MEANING("Draw of the workpiece");
#ifdef __METAL_VERSION__
    auto swell(const struct Surface_location at) const -> Dual<2>;
    auto worked(const struct Surface_state held, const Dual<2> waves, const float grain = 0.0F) const -> struct Surface_state;
#endif
    STAGE
} material_finish;

#ifdef __METAL_VERSION__

#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/noise.h"

struct Abrasive_contact {
    Tooled_relief relief{};
    float3 transverse = 0.0F;
    float2 area = 0.0F;
    Dual<2> untouched = 1.0F;
    float intact = 1.0F;
};

struct Tool_path {
    Strand_guide guide;
    Dual<2> level;
    uint key;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RELIEF]

static inline auto even_spread(const Surface_location at, const float power) -> float3 {
    return 0.5F * power * float3(metal::length_squared(at.dx), metal::length_squared(at.dy), metal::dot(at.dx, at.dy));
}

static inline auto directional_spread(const float2 slope, const float power) -> float3 { return power * float3(slope * slope, slope.x * slope.y); }

static inline auto undulating(const Strand_guide lay, const float wavelength, const float stretch, const uint field) -> Dual<2> {
    const Dual_vector<2, 2> point{{{lay.along / (wavelength * stretch), lay.across / wavelength}}};
    return gradient_noise(field)(placed(float2(0.0F), 1.0F).moved(point));
}

static inline auto undulating(const Strand_guide lay, const material_undulation wave, const uint field) -> Dual<2> {
    return wave.amplitude > 0.0F ? undulating(lay, wave.wavelength, wave.stretch, field) * wave.amplitude : Dual<2>(0.0F);
}

// --- [MACHINING_PATHS]

static inline auto tool_path(const material_lay lay, const Surface_location at, const uint field) -> Tool_path {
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
        return {round_guide(at, center), lay.tilt > 0.0F ? leaning(center, own) : Dual<2>(), own};
    };
    const auto laned = [&]() -> Tool_path {
        const float lane = lay.pitch > 0.0F ? metal::floor(feed.across.value / lay.pitch) : 0.0F;
        const uint key = branch(field, as_type<uint>(int(lane)));
        const float2 heading = bearing(lay.angle);
        const float2 middle = lay.sweep * unit_draws(pcg(uint3(key, 0U, 0U))).x * heading + lay.pitch * (lane + 0.5F) * float2(-heading.y, heading.x);
        return {swept_guide(Surface_location{at.point - float3(middle, 0.0F), at.dx, at.dy}, lay.angle - M_PI_2_F, lay.sweep), lay.tilt > 0.0F ? leaning(middle, key) : Dual<2>(), key};
    };
    const Tool_path path = lay.spot > 0.0F    ? (lay.pitch > 0.0F ? spotted() : Tool_path{round_guide(at, lay.center), Dual<2>(0.0F), field})
                           : lay.sweep > 0.0F ? laned()
                                              : Tool_path{feed, Dual<2>(0.0F), field};
    return lay.waver.amplitude > 0.0F ? Tool_path{path.guide.steered(undulating(feed, lay.waver, branch(path.key, 2U))), path.level, path.key} : path;
}

// --- [TOOLS]

static inline auto struck(const material_blows blow, const Surface_location at, const uint field) -> Tooled_relief {
    const float steepest = metal::abs(blow.slope);
    const float rate = safe_div(1.0F, blow.softness);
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
            return {high.value + blow.softness * metal::log(total), slope, weights.x * bend(high) + weights.y * bend(low)};
        };
        return rate > 0.0F && low.value > 0.0F ? rounded() : high;
    };
    const auto landed = [&](const Boolean_element<2> dent) {
        const float2 middle = (at.point.xy - dent.local.value() * dent.radius) / blow.cluster;
        return dent.draw.z < metal::exp(blow.clustering * (gradient_noise_slope(middle, branch(field, 64U)).w / noise_deviation - 1.0F));
    };
    const auto sunk = [&](const Tooled_relief before, const Boolean_element<2> dent) -> Tooled_relief {
        const Dual<2> inside = 1.0F - dot(dent.local, dent.local);
        const float deep = 0.5F * steepest * dent.radius * (1.0F - blow.spread * dent.draw.y);
        return inside.value > 0.0F && (blow.clustering <= 0.0F || landed(dent)) ? Tooled_relief{joined(before.height, inside * deep), before.spread} : before;
    };
    const auto dented = [&]() -> Tooled_relief {
        const float crowded = blow.clustering > 0.0F ? normal_survival(1.0F) + metal::exp(blow.clustering * (0.5F * blow.clustering - 1.0F)) * normal_survival(blow.clustering - 1.0F) : 1.0F;
        const float power = 0.5F * steepest * steepest * (1.0F - blow.spread + blow.spread * blow.spread / 3.0F);
        const auto gathered = [&](const Tooled_relief before, const Tooled_relief drawn, const Boolean_level grade) -> Tooled_relief {
            return {joined(before.height, drawn.height * grade.seen), before.spread + even_spread(at, power * shading::removed_share(grade.share * crowded) * grade.hidden())};
        };
        const Tooled_relief all =
            boolean_fold<2>(Boolean_model{.share = blow.share, .size = blow.size, .least = blow.least, .falloff = blow.abundance, .levels = blow.grades}, at, field, Tooled_relief{}, sunk, gathered);
        return {blow.slope > 0.0F ? -all.height : all.height, all.spread};
    };
    return blow.grades > 0U && blow.share > 0.0F && steepest > 0.0F ? dented() : Tooled_relief{};
}

static inline auto cut_by(const material_cut cut, const Strand_guide path, const uint field) -> Tooled_relief {
    struct Passes {
        Dual<2> first;
        Dual<2> second;
    };

    const float tip = metal::max(cut.nose * cut.flank, FLT_MIN);
    const uint sets = cut.crossing > 0.0F ? 2U : 1U;
    const float teeth = float(metal::min(cut.teeth, uint(material_cutter_teeth)));
    const auto guide_of = [&](const uint set) -> Strand_guide {
        const auto turned = rotation(float(sets - 1U) * (float(set) - 0.5F) * cut.crossing);
        return {path.along * turned[0].x + path.across * turned[0].y, path.along * turned[1].x + path.across * turned[1].y, path.closed};
    };
    const auto pass_at = [&](const uint index) -> Dual<2> {
        const Strand_guide guide = guide_of(index / 3U);
        const float line = metal::floor(guide.across.value / cut.feed) + float(index % 3U) - 1.0F;
        const auto runout = [&] {
            const float tooth = teeth > 0.0F ? line - teeth * metal::floor(line / teeth) : line;
            return cut.runout * unit_draws(pcg(uint4(as_type<uint>(int(tooth)), index / 3U, field, 0U))).x;
        };
        const Dual<2> side = guide.across - (line + 0.5F) * cut.feed;
        const Dual<2> profile = (sqrt(squared(side) + tip * tip) - tip) * cut.flank + (cut.runout > 0.0F ? runout() : 0.0F);
        const auto shaken = [&] {
            const float waves = math_tau / cut.chatter_wavelength;
            const Dual<2> phase = guide.along * (guide.closed ? math_tau * metal::round(waves * metal::abs(guide.across.value)) : waves) + math_tau * cut.chatter_shift * line;
            const Dual<2> visible = noise_visibility(sqrt(phase.without_unresolved_variance().slope_energy()) / math_tau);
            const float sine = metal::sin(phase.value);
            return visible.value > 0.0F ? phase.mapped(sine, metal::cos(phase.value), -sine) * (0.5F * cut.chatter * visible) : Dual<2>();
        };
        return cut.chatter > 0.0F ? profile + shaken() : profile;
    };
    const Dual<2> metres = sqrt(path.across.without_unresolved_variance().slope_energy());
    const Dual<2> visible = noise_visibility(2.0F * metres / cut.feed);
    const auto machined = [&] {
        const Passes found = fold(Steps<6>(3U * sets), Passes{Dual<2>(cut.land > 0.0F ? cut.land : INFINITY), Dual<2>(INFINITY)}, [&](const uint index, const Passes held) {
            const Dual<2> next = pass_at(index);
            return next.value < held.first.value ? Passes{next, held.first} : next.value < held.second.value ? Passes{held.first, next} : held;
        });
        const auto lip = [&] {
            const Dual<2> gap = found.second - found.first;
            const Dual<2> beside = gap * safe_div(metres, sqrt(gap.without_unresolved_variance().slope_energy()) * cut.burr_width);
            return beside.value < 1.0F ? coverage(beside * 2.0F - 1.0F, 2.0F) * cut.burr : Dual<2>();
        };
        return (cut.burr > 0.0F ? found.first + lip() : found.first) * visible;
    };
    const float half_feed = 0.5F * cut.feed / tip;
    const float power = cut.flank * cut.flank * (1.0F - metal::atan(half_feed) / half_feed);
    const auto lie = [&](const uint set) { return directional_spread(guide_of(set).across.slope, 1.0F / float(sets)); };
    const float3 spread = (lie(0U) + (sets > 1U ? lie(1U) : float3(0.0F))) * (power * (1.0F - visible.value * visible.value));
    return {visible.value > 0.0F ? machined() : Dual<2>(), spread};
}

template <uint Passes>
static inline auto abraded(const material_abrasion abrasion, const Tool_path path, const float film) -> Abrasive_contact {
    const material_strands grit = abrasion.grooves;
    const float spacing = metal::max(2.0F * grit.width_spread, 1.0F);
    const uint grades = abrasion.abundance > 0.0F ? abrasion.grades : metal::min(abrasion.grades, 1U);
    const float order = abrasion.alignment();
    const auto heading = [&](const uint pass) { return grit.orientation + (float(pass) - 0.5F * float(Passes - 1U)) * grit.crossing; };
    const auto key = [&](const uint pass) { return pass == 0U ? path.key : branch(path.key, pass); };
    const auto normal = [&](const uint pass) { return rotation(heading(pass))[1]; };
    const auto pressure = [&](const uint pass) {
        constexpr float triangular_variance = 1.0F / 6.0F;
        constexpr float overlap = 9.0F / 35.0F;
        const float2 axis = normal(pass);
        const Dual<2> across = path.guide.closed ? path.guide.across : path.guide.along * axis.x + path.guide.across * axis.y;
        const Dual<2> place = across / abrasion.pass + 0.5F * abrasion.lap;
        const Dual<2> visible = noise_visibility(sqrt(place.without_unresolved_variance().slope_energy()));
        const auto pressed = [&] {
            const float join = metal::rint(place.value);
            const Dual<2> blend = coverage(join - place, abrasion.lap);
            const auto strip = [&](const float index) { return Dual<2>(triangular_quantile(unit_draws(pcg(uint3(as_type<uint>(int(index)), key(pass), 3U))).x)); };
            return mix(strip(join - 1.0F), strip(join), blend) * visible;
        };
        const float unseen = triangular_variance * (1.0F - overlap * abrasion.lap) * (1.0F - visible.value * visible.value);
        const Dual<2> belt = (visible.value > 0.0F ? pressed() : Dual<2>()) + Dual<2>(0.0F, 0.0F, metal::float2x2(0.0F), unseen);
        const auto pad = [&] {
            const Dual<2> patch = undulating(path.guide, abrasion.pass, 1.0F, branch(key(pass), 4U));
            return belt * metal::sqrt(order) + patch * (metal::sqrt(triangular_variance * (1.0F - order)) / noise_deviation);
        };
        const Dual<2> load = (path.guide.closed || order >= 1.0F ? belt : pad()) * (M_LN2_F * abrasion.pressure);
        return exp(load + 0.5F * load.variance);
    };
    const bool varying = abrasion.pressure > 0.0F && abrasion.pass > 0.0F;
    const Dual<2> first = varying ? pressure(0U) : Dual<2>(1.0F);
    const Dual<2> second = varying && Passes > 1U ? pressure(1U) : first;
    const float core = metal::rsqrt(metal::max(Strand_section::conserving * grit.displaced, 1.0F));
    const auto metric = path.guide.metric();
    const float isotropic = 0.5F * (metal::length_squared(metric[0]) + metal::length_squared(metric[1]));
    return fold(Steps<material_abrasion_grades>(grades), Abrasive_contact{}, [&](const uint grade, const Abrasive_contact before) {
        const float scale = metal::exp2(-spacing * float(grade));
        const float density = grit.density * (grade > 0U ? metal::powr(abrasion.abundance, float(grade)) : 1.0F) / float(Passes);
        return fold(Steps<Passes>(), before, [&](const uint index, const Abrasive_contact held) -> Abrasive_contact {
            const uint pass = Passes - index - 1U;
            const Dual<2> load = pass == 0U ? first : second;
            const auto grooves = with<&material_strands::length,
                &material_strands::width,
                &material_strands::depth,
                &material_strands::curvature,
                &material_strands::curvature_spread,
                &material_strands::orientation,
                &material_strands::crossing,
                &material_strands::density,
                &material_strands::seed>(grit,
                grit.length * scale,
                grit.width * scale,
                grit.depth * scale,
                grit.curvature / scale,
                grit.curvature_spread / scale,
                heading(pass),
                0.0F,
                density,
                pcg(uint3(grit.seed, key(pass), grade)).x);
            const Strand_contact marks = grooves.template drawn<material_strand_tooled / (Passes * material_abrasion_grades), Strand_contact, true>(path.guide);
            const Dual<2> erased = grit.effaced * (1.0F - held.untouched);
            const Dual<2> retained = 1.0F - erased;
            const float variance = erased.value * grit.effaced * held.untouched.value;
            const Dual<2> height = marks.height * load;
            const float3 spread = marks.spread * (squared(load).value * (retained.value * retained.value + variance)) + directional_spread(height.slope, variance);
            const auto scoured = [&] {
                const float pixel = metal::sqrt(metal::mix(isotropic, metal::length_squared(metric * normal(pass)), order));
                const float depth = -grooves.depth * load.value;
                const float through = depth > film ? core * metal::sqrt(1.0F - metal::sqrt(film / depth)) : 0.0F;
                const float visible = noise_visibility(pixel / grooves.width);
                const float removed = through * marks.coverage();
                return visible > 0.0F ? metal::mix(removed, coverage(height + film).value, visible) : removed;
            };
            return {
                held.relief + Tooled_relief{height * retained, spread},
                pass > 0U ? held.transverse + spread : held.transverse,
                held.area + float2(1U - pass, pass) * (marks.coverage() * retained.value),
                held.untouched * Dual<2>(marks.clear, -marks.edge),
                film > 0.0F && grooves.depth < 0.0F ? held.intact * (1.0F - scoured()) : held.intact
            };
        });
    });
}

// --- [FINISH]

inline auto material_finish::swell(const Surface_location at) const -> Dual<2> {
    const Strand_guide straight = straight_guide(at, lay.angle);
    return unrolled<0, material_undulation_count>(Dual<2>(0.0F), [&](const int index, const Dual<2> sum) { return sum + undulating(straight, undulations[index], branch(seed, 1U + uint(index))); });
}

inline auto material_finish::worked(const Surface_state held, const Dual<2> waves, const float grain) const -> Surface_state {
    struct Dents {
        Tooled_relief relief;
        float facets;
    };

    constexpr float patch_stretch = 3.0F;
    const Surface_location at = held.stock;
    const material_strands grit = abrasion.grooves;
    const bool brushing = abrasion.grades > 0U && grit.depth != 0.0F && grit.active();
    const bool tilted = lay.tilt > 0.0F && (lay.spot > 0.0F ? lay.pitch > 0.0F : lay.sweep > 0.0F);
    const Tool_path path = brushing || cut.feed > 0.0F || tilted ? tool_path(lay, at, branch(seed, 0U)) : Tool_path{};
    const Dents dents = fold(Steps<material_blow_causes>(), Dents{{path.level + waves, even_spread(at, grain * grain)}, 0.0F}, [&](const uint index, const Dents sum) -> Dents {
        const material_blows blow = blows[index];
        const float facets = blow.slope != 0.0F ? metal::max(sum.facets, blow.share / (M_PI_4_F * blow.size * blow.size)) : sum.facets;
        return {sum.relief + struck(blow, at, branch(seed, 8U + index)), facets};
    });
    const Tooled_relief machined = cut.feed > 0.0F ? dents.relief + cut_by(cut, path.guide, path.key) : dents.relief;
    const float film = held.surface.film_thickness * 1.0e-6F;
    const auto brushed = [&] { return grit.crossing > 0.0F ? abraded<2U>(abrasion, path, film) : abraded<1U>(abrasion, path, film); };
    const Abrasive_contact contact = brushing ? brushed() : Abrasive_contact{};
    const Tooled_relief relief = machined + contact.relief;
    const auto mottled = [&] {
        const float stretch = metal::mix(1.0F, patch_stretch, abrasion.alignment() * metal::abs(metal::cos(grit.crossing)));
        const Dual<2> patches = undulating(straight_guide(at, lay.angle + grit.orientation), mottle_size, stretch, branch(seed, 16U)) * mottle;
        return metal::saturate(roughness * metal::exp2(patches.value + 2.0F * M_LN2_F * patches.variance));
    };
    const float smooth = mottle > 0.0F && mottle_size > 0.0F ? mottled() : roughness;
    const float removed = held.surface.conductor.a > 0.0F ? (1.0F - contact.intact) * metal::min(held.oxide, 1.0F - held.surface.conductor.a) : 0.0F;
    const float4 conductor = held.surface.conductor + float4(0.0F, 0.0F, 0.0F, removed);
    const float reflected = held.surface.conductor_weight * (conductor.a > 0.0F ? 1.0F - abrasion.loss * (1.0F - contact.untouched.value) : 1.0F);
    const auto surface = with<&metal_surface_properties::roughness,
        &metal_surface_properties::anisotropy,
        &metal_surface_properties::haze,
        &metal_surface_properties::haze_spread,
        &metal_surface_properties::haze_crossing,
        &metal_surface_properties::conductor,
        &metal_surface_properties::conductor_weight,
        &metal_surface_properties::film_weight>(held.surface, smooth, float2(0.0F), haze, haze_spread, 0.0F, conductor, reflected, held.surface.film_weight * contact.intact);
    const auto crossed = [&] {
        const float share = safe_div(contact.area.y, contact.area.x + contact.area.y);
        const auto pass = [&](const float3 spread, const float area) { return roughened(surface, machined.spread + safe_div(spread, float3(area)), at); };
        return phase_mixed(pass(contact.relief.spread - contact.transverse, 1.0F - share), pass(contact.transverse, share), share);
    };
    const auto finished = brushing && grit.crossing > 0.0F ? crossed() : roughened(surface, relief.spread, at);
    return held.with<&Surface_state::surface, &Surface_state::oxide, &Surface_state::glint_density, &Surface_state::glint_roughness>(finished, held.oxide - removed, dents.facets, smooth)
        .raised(relief.height);
}

inline auto material_finish::operator()(const Surface_state held) const -> Surface_state {
    const float grain = held.surface.roughness * held.surface.roughness * etch * held.surface.conductor.a;
    return worked(held, swell(held.stock), grain);
}

#endif
