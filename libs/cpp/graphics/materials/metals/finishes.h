#pragma once

#include "../stage.h"
#include "../structure/strands.h"
#include "../../shading/primitives.h"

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
    float abundance PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Area under the grooves of the next grade over that under these, a grade being the last one shrunk until their widths meet") USUAL(1.0F, 4.0F);
    float pressure PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Halvings and doublings of the depth between passes of the belt or wheel") USUAL(0.0F, 0.5F);
    float pass PARAMETER(parameter_unit_meter, 0.0001F, 10.0F, "Width of a pass") USUAL(0.005F, 0.15F);
    uint32_t grades PARAMETER(parameter_unit_one, 0, material_abrasion_grades, "Grades of grit from the widest grooves down, 0 leaving none");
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
    float mottle_size PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Distance between patches across the lay, 3 times that along it") USUAL(0.005F, 0.1F);
    float haze PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light a wider lobe scatters");
    float haze_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Width of that lobe between the roughness and 1");
    float etch PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the grain relief the finish leaves open, 0 smearing the grains under");
    uint32_t seed MEANING("Draw of the workpiece");
    STAGE
} material_finish;

#ifdef __METAL_VERSION__

#include "../../shading/gradient_noise.h"
#include "../../shading/strewing.h"

struct Tooled_relief {
    Dual<2> height;
    float3 spread;

    friend auto operator+(const Tooled_relief a, const Tooled_relief b) -> Tooled_relief { return {a.height + b.height, a.spread + b.spread}; }
};

struct Tool_path {
    Strand_guide guide;
    Dual<2> level;
    uint key;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RELIEF]

static inline auto even_spread(const Surface_location at, const float power) -> float3 { return 0.5F * power * float3(metal::length_squared(at.dx), metal::length_squared(at.dy), 0.0F); }

static inline auto undulating(const Strand_guide lay, const float wavelength, const float stretch, const uint field) -> Dual<2> {
    const Dual<2> along = lay.along / (wavelength * stretch);
    const Dual<2> across = lay.across / wavelength;
    const float4 noise = gradient_noise_slope(float2(along.value, across.value), field);
    return Dual<2>(noise.w, noise.x * along.slope + noise.y * across.slope) * noise_visibility(metal::max(metal::length(across.slope), metal::length(along.slope)));
}

static inline auto undulating(const Strand_guide lay, const material_undulation wave, const uint field) -> Dual<2> {
    return wave.amplitude > 0.0F ? undulating(lay, wave.wavelength, wave.stretch, field) * wave.amplitude : Dual<2>(0.0F);
}

// --- [PATHS]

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
        const auto middle = [&](const float2 cell) { return lay.center + lay.pitch * (cell + 0.5F + lay.wander * (2.0F * unit_draws(key(cell)).yz - 1.0F)); };
        const float2 top = fold(Steps<widest * widest>(side * side), float2(-INFINITY), [&](const uint index, const float2 held) {
            const float2 cell = origin + float2(index % side, index / side) - float(side / 2U);
            const bool later = cell.y > held.y || (cell.y == held.y && cell.x > held.x);
            return later && metal::distance(at.point.xy, middle(cell)) < radius ? cell : held;
        });
        const float2 cell = metal::isfinite(top.x) ? top : origin;
        const uint own = key(cell).x;
        return {round_guide(at, middle(cell)), leaning(middle(cell), own), own};
    };
    const auto laned = [&]() -> Tool_path {
        const float lane = lay.pitch > 0.0F ? metal::floor(feed.across.value / lay.pitch) : 0.0F;
        const uint key = branch(field, as_type<uint>(int(lane)));
        const float2 heading = bearing(lay.angle);
        const float2 middle = lay.sweep * unit_draws(pcg(uint3(key, 0U, 0U))).x * heading + lay.pitch * (lane + 0.5F) * float2(-heading.y, heading.x);
        return {swept_guide(Surface_location{at.point - float3(middle, 0.0F), at.dx, at.dy}, lay.angle - M_PI_2_F, lay.sweep), leaning(middle, key), key};
    };
    const Tool_path path = lay.spot > 0.0F ? (lay.pitch > 0.0F ? spotted() : Tool_path{round_guide(at, lay.center), Dual<2>(0.0F), field}) : lay.sweep > 0.0F ? laned() : Tool_path{feed, Dual<2>(0.0F), field};
    return {path.guide.steered(undulating(feed, lay.waver, branch(path.key, 2U))), path.level, path.key};
}

// --- [TOOLS]

static inline auto struck(const material_blows blow, const Surface_location at, const uint field) -> Tooled_relief {
    constexpr float sharpest = 64.0F;

    struct Struck {
        Dual<2> load;
        float3 spread;
    };

    const float steepest = metal::abs(blow.slope);
    const float rate = metal::min(1.0F / blow.softness, 4.0F * sharpest / (steepest * blow.size));
    const float power = 0.5F * steepest * steepest * (1.0F - blow.spread + blow.spread * blow.spread / 3.0F);
    const auto sunk = [&](const Struck before, const Strewn<2> dent) -> Struck {
        const Dual<2> inside = 1.0F - dot(dent.local, dent.local);
        const float deep = 0.5F * steepest * dent.radius * (1.0F - blow.spread * dent.draw.y);
        return inside.value > 0.0F ? Struck{before.load + exp(inside * (deep * rate)) - 1.0F, before.spread} : before;
    };
    const auto gathered = [&](const Struck before, const Struck drawn, const Strewn_level grade) -> Struck {
        return {before.load + drawn.load * grade.seen, before.spread + even_spread(at, power * (1.0F - metal::exp(-grade.share)) * (1.0F - grade.seen * grade.seen))};
    };
    const auto dented = [&]() -> Tooled_relief {
        const Struck all = strewn<2>(Strewing{.share = blow.share, .size = blow.size, .least = blow.least, .falloff = blow.abundance, .levels = blow.grades}, at, field, Struck{Dual<2>(0.0F), float3(0.0F)}, sunk, gathered);
        const Dual<2> total = all.load + 1.0F;
        const float side = -metal::copysign(1.0F / rate, blow.slope);
        return {total.mapped(side * metal::log(total.value), side / total.value, -side / (total.value * total.value)), all.spread};
    };
    return blow.share > 0.0F && steepest > 0.0F ? dented() : Tooled_relief{Dual<2>(0.0F), float3(0.0F)};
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
        const float tooth = teeth > 0.0F ? line - teeth * metal::floor(line / teeth) : line;
        const Dual<2> side = guide.across - (line + 0.5F) * cut.feed;
        const Dual<2> profile = (sqrt(side * side + tip * tip) - tip) * cut.flank + cut.runout * unit_draws(pcg(uint4(as_type<uint>(int(tooth)), index / 3U, field, 0U))).x;
        const auto shaken = [&] {
            const float waves = math_tau / cut.chatter_wavelength;
            const Dual<2> phase = guide.along * (guide.closed ? math_tau * metal::round(waves * metal::abs(guide.across.value)) : waves) + math_tau * cut.chatter_shift * line;
            const float sine = metal::sin(phase.value);
            return phase.mapped(sine, metal::cos(phase.value), -sine) * (0.5F * cut.chatter * noise_visibility(metal::length(phase.slope) / math_tau));
        };
        return cut.chatter > 0.0F ? profile + shaken() : profile;
    };
    const Passes found = fold(Steps<6>(3U * sets), Passes{Dual<2>(cut.land > 0.0F ? cut.land : INFINITY), Dual<2>(INFINITY)}, [&](const uint index, const Passes held) {
        const Dual<2> next = pass_at(index);
        return next.value < held.first.value ? Passes{next, held.first} : next.value < held.second.value ? Passes{held.first, next} : held;
    });
    const Dual<2> gap = found.second - found.first;
    const float metres = metal::length(path.across.slope);
    const Dual<2> beside = gap * safe_div(metres, metal::length(gap.slope) * cut.burr_width);
    const Dual<2> lip = cut.burr > 0.0F && beside.value < 1.0F ? coverage(beside * 2.0F - 1.0F, 2.0F) * cut.burr : Dual<2>(0.0F);
    const float half_feed = 0.5F * cut.feed / tip;
    const float power = cut.flank * cut.flank * (1.0F - metal::atan(half_feed) / half_feed);
    const float visible = noise_visibility(2.0F * metres / cut.feed);
    const auto lie = [&](const uint set) {
        const float2 grade = guide_of(set).across.slope;
        return float3(grade * grade, grade.x * grade.y) / float(sets);
    };
    const float3 spread = (lie(0U) + (sets > 1U ? lie(1U) : float3(0.0F))) * (power * (1.0F - visible * visible));
    return {(found.first + lip) * visible, spread};
}

static inline auto abraded(const material_abrasion abrasion, const Tool_path path) -> Tooled_relief {
    const float finer = metal::exp2(-metal::max(2.0F * abrasion.grooves.width_spread, 1.0F));
    const float strip = unit_draws(pcg(uint3(as_type<uint>(int(metal::floor(path.guide.across.value / abrasion.pass))), path.key, 3U))).x;
    const float press = metal::exp2(abrasion.pressure * bounded_draw(strip));
    return fold(Steps<material_abrasion_grades>(abrasion.grades), Tooled_relief{Dual<2>(0.0F), float3(0.0F)}, [&](const uint grade, const Tooled_relief sum) {
        const float scale = metal::powr(finer, float(grade));
        material_strands grooves = abrasion.grooves;
        grooves.length *= scale;
        grooves.width *= scale;
        grooves.depth *= scale;
        grooves.curvature /= scale;
        grooves.curvature_spread /= scale;
        grooves.density *= metal::powr(abrasion.abundance, float(grade));
        grooves.seed = pcg(uint3(grooves.seed, path.key, grade)).x;
        const Strand_sample marks = grooves.drawn<uint(material_strand_candidates) / uint(material_abrasion_grades)>(path.guide);
        return sum + Tooled_relief{marks.height * press, marks.spread * (press * press)};
    });
}

inline auto material_finish::operator()(const Surface_state held) const -> Surface_state {
    constexpr float patch_stretch = 3.0F;
    const Surface_location at = held.stock;
    const Strand_guide straight = straight_guide(at, lay.angle);
    const Tool_path path = tool_path(lay, at, branch(seed, 0U));
    const Dual<2> waves = fold(Steps<material_undulation_count>(), path.level, [&](const uint index, const Dual<2> sum) { return sum + undulating(straight, undulations[index], branch(seed, 1U + index)); });
    const Tooled_relief dents = fold(Steps<material_blow_causes>(), Tooled_relief{waves, float3(0.0F)}, [&](const uint index, const Tooled_relief sum) { return sum + struck(blows[index], at, branch(seed, 8U + index)); });
    const Tooled_relief relief = (cut.feed > 0.0F ? dents + cut_by(cut, path.guide, path.key) : dents) + abraded(abrasion, path);

    auto surface = held.surface;
    surface.roughness = metal::saturate(roughness * metal::exp2(mottle * undulating(straight, mottle_size, patch_stretch, branch(seed, 16U)).value));
    surface.anisotropy = float2(0.0F);
    surface.haze = haze;
    surface.haze_spread = haze_spread;
    return held.with<&Surface_state::surface>(roughened(surface, relief.spread, at)).raised(relief.height);
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

// --- [WAVES]

PRESET material_undulation material_undulation_sheet = {.amplitude = 4.5e-4F, .wavelength = 0.25F, .stretch = 2.0F};
PRESET material_undulation material_undulation_cladding = {.amplitude = 0.0024F, .wavelength = 0.45F, .stretch = 1.6F};
PRESET material_undulation material_undulation_buffed = {.amplitude = 2.0e-5F, .wavelength = 0.03F, .stretch = 1.5F};
PRESET material_undulation material_undulation_uneven = {.amplitude = 1.5e-4F, .wavelength = 0.03F, .stretch = 1.0F};

// --- [GROOVES]

PRESET material_strands material_strands_belt = {.length = 0.06F, .length_spread = 1.0F, .width = 1.2e-4F, .width_spread = 1.0F, .depth = -3.0e-6F, .depth_spread = 1.2F, .curvature_spread = 0.1F, .orientation_spread = 0.03F, .density = 0.14F, .density_spread = 0.5F, .taper = 0.5F, .displaced = 0.5F, .effaced = 0.7F, .seed = 1U};
PRESET material_strands material_strands_long_belt = {.length = 0.3F, .length_spread = 1.0F, .width = 1.4e-4F, .width_spread = 1.0F, .depth = -3.6e-6F, .depth_spread = 1.2F, .orientation_spread = 0.002F, .density = 0.14F, .density_spread = 0.5F, .taper = 0.4F, .displaced = 0.5F, .effaced = 0.7F, .seed = 1U};
PRESET material_strands material_strands_roll = {.length = 0.8F, .length_spread = 1.0F, .width = 8.0e-5F, .width_spread = 1.0F, .depth = -2.6e-6F, .depth_spread = 1.0F, .orientation_spread = 5.0e-4F, .density = 0.14F, .density_spread = 0.5F, .taper = 0.5F, .displaced = 0.3F, .effaced = 0.7F, .seed = 1U};
PRESET material_strands material_strands_pad = {.length = 0.02F, .length_spread = 1.0F, .width = 1.0e-4F, .width_spread = 1.0F, .depth = -2.4e-6F, .depth_spread = 1.2F, .curvature = 10.0F, .curvature_spread = 40.0F, .orientation_spread = 3.1416F, .density = 0.1F, .density_spread = 0.5F, .taper = 0.7F, .displaced = 0.5F, .effaced = 0.7F, .seed = 1U};
PRESET material_strands material_strands_wheel = {.length = 0.035F, .length_spread = 1.0F, .width = 1.2e-4F, .width_spread = 1.0F, .depth = -3.2e-6F, .depth_spread = 1.2F, .orientation_spread = 0.01F, .density = 0.14F, .density_spread = 0.5F, .taper = 0.5F, .displaced = 0.5F, .effaced = 0.7F, .seed = 1U};
PRESET material_strands material_strands_crossed = {.length = 0.05F, .length_spread = 1.0F, .width = 1.4e-4F, .width_spread = 1.0F, .depth = -3.2e-6F, .depth_spread = 1.2F, .curvature_spread = 0.3F, .orientation_spread = 0.03F, .crossing = 1.5708F, .density = 0.14F, .density_spread = 0.5F, .taper = 0.5F, .displaced = 0.5F, .effaced = 0.7F, .seed = 1U};
PRESET material_strands material_strands_sleeks = {.length = 0.012F, .length_spread = 1.5F, .width = 8.0e-6F, .width_spread = 1.0F, .depth = -8.0e-8F, .depth_spread = 1.5F, .curvature_spread = 40.0F, .orientation_spread = 3.1416F, .density = 0.005F, .density_spread = 1.0F, .taper = 0.8F, .displaced = 0.5F, .seed = 1U};

// --- [FINISHES]

PRESET material_finish material_finish_mirror = {.undulations = {material_undulation_sheet, material_undulation_buffed}, .abrasion = {.grooves = material_strands_sleeks, .pass = 1.0F, .grades = 1U},
    .roughness = 0.055F, .mottle = 0.3F, .mottle_size = 0.03F, .haze = 0.03F, .haze_spread = 0.38F, .seed = 11U};
PRESET material_finish material_finish_rolled = {.undulations = {material_undulation_sheet, material_undulation_buffed}, .abrasion = {.grooves = material_strands_roll, .abundance = 3.0F, .pressure = 0.3F, .pass = 0.03F, .grades = 3U},
    .roughness = 0.2F, .mottle = 0.1F, .mottle_size = 0.04F, .haze = 0.1F, .haze_spread = 0.2F, .etch = 0.1F, .seed = 12U};
PRESET material_finish material_finish_polished_grain = {.undulations = {material_undulation_sheet, material_undulation_buffed}, .abrasion = {.grooves = {.length = 0.03F, .length_spread = 1.5F, .width = 3.0e-5F, .width_spread = 1.0F, .depth = -2.5e-7F, .depth_spread = 1.2F, .orientation_spread = 0.03F, .density = 0.4F, .density_spread = 0.5F, .taper = 0.7F, .displaced = 0.5F, .effaced = 0.7F, .seed = 1U}, .abundance = 2.0F, .pressure = 0.2F, .pass = 0.08F, .grades = 2U},
    .roughness = 0.12F, .mottle = 0.12F, .mottle_size = 0.03F, .haze = 0.06F, .haze_spread = 0.3F, .seed = 26U};
PRESET material_finish material_finish_scuffed = {.undulations = {material_undulation_sheet, material_undulation_buffed}, .abrasion = {.grooves = {.length = 0.018F, .length_spread = 2.0F, .width = 9.0e-5F, .width_spread = 1.5F, .depth = -2.0e-6F, .depth_spread = 1.5F, .curvature_spread = 20.0F, .orientation_spread = 3.1416F, .density = 0.05F, .density_spread = 2.0F, .taper = 0.6F, .displaced = 0.5F, .effaced = 0.6F, .seed = 1U}, .abundance = 2.0F, .pass = 1.0F, .grades = 3U},
    .roughness = 0.13F, .mottle = 0.9F, .mottle_size = 0.05F, .haze = 0.15F, .haze_spread = 0.3F, .seed = 27U};
PRESET material_finish material_finish_satin = {.undulations = {material_undulation_sheet}, .abrasion = {.grooves = material_strands_belt, .abundance = 2.5F, .pressure = 0.2F, .pass = 0.09F, .grades = 4U},
    .roughness = 0.18F, .mottle = 0.12F, .mottle_size = 0.012F, .haze = 0.1F, .haze_spread = 0.3F, .seed = 13U};
PRESET material_finish material_finish_hairline = {.undulations = {material_undulation_sheet}, .abrasion = {.grooves = material_strands_long_belt, .abundance = 2.5F, .pressure = 0.2F, .pass = 0.12F, .grades = 4U},
    .roughness = 0.16F, .mottle = 0.1F, .mottle_size = 0.012F, .haze = 0.1F, .haze_spread = 0.3F, .seed = 14U};
PRESET material_finish material_finish_radial = {.undulations = {material_undulation_sheet}, .abrasion = {.grooves = material_strands_wheel, .abundance = 2.5F, .pressure = 0.4F, .pass = 0.006F, .grades = 4U},
    .lay = {.center = {0.15F, 0.15F}, .spot = 100.0F}, .roughness = 0.16F, .mottle = 0.08F, .mottle_size = 0.03F, .haze = 0.1F, .haze_spread = 0.3F, .seed = 15U};
PRESET material_finish material_finish_crosshatched = {.undulations = {material_undulation_sheet}, .abrasion = {.grooves = material_strands_crossed, .abundance = 2.5F, .pressure = 0.2F, .pass = 0.05F, .grades = 4U},
    .roughness = 0.16F, .mottle = 0.1F, .mottle_size = 0.02F, .haze = 0.1F, .haze_spread = 0.3F, .seed = 16U};
PRESET material_finish material_finish_angel_hair = {.undulations = {material_undulation_sheet}, .abrasion = {.grooves = material_strands_pad, .abundance = 2.5F, .pass = 1.0F, .grades = 4U},
    .roughness = 0.18F, .mottle = 0.1F, .mottle_size = 0.03F, .haze = 0.1F, .haze_spread = 0.3F, .seed = 17U};
PRESET material_finish material_finish_bead_blasted = {.undulations = {material_undulation_sheet}, .blows = {{.share = 3.0F, .size = 1.6e-4F, .least = 0.35F, .slope = 0.22F, .spread = 0.6F, .softness = 8.0e-7F, .abundance = 1.0F, .grades = 2U}},
    .roughness = 0.26F, .mottle = 0.08F, .mottle_size = 0.03F, .haze = 0.15F, .haze_spread = 0.3F, .etch = 0.15F, .seed = 18U};
PRESET material_finish material_finish_grit_blasted = {.undulations = {material_undulation_sheet}, .blows = {{.share = 3.0F, .size = 8.0e-4F, .least = 0.3F, .slope = 0.36F, .spread = 0.7F, .softness = 5.0e-6F, .abundance = 0.9F, .grades = 4U}},
    .roughness = 0.34F, .mottle = 0.08F, .mottle_size = 0.03F, .haze = 0.2F, .haze_spread = 0.3F, .seed = 24U};
PRESET material_finish material_finish_cast = {.undulations = {{.amplitude = 6.0e-4F, .wavelength = 0.12F, .stretch = 1.0F}, material_undulation_uneven, {.amplitude = 5.0e-5F, .wavelength = 0.006F, .stretch = 1.0F}},
    .blows = {{.share = 2.5F, .size = 6.0e-4F, .least = 0.3F, .slope = -0.34F, .spread = 0.8F, .softness = 1.2e-5F, .abundance = 0.8F, .grades = 3U}, {.share = 0.012F, .size = 0.0022F, .least = 0.15F, .slope = 1.4F, .spread = 0.8F, .softness = 2.0e-5F, .abundance = 1.0F, .grades = 4U}},
    .roughness = 0.34F, .mottle = 0.15F, .mottle_size = 0.01F, .haze = 0.2F, .haze_spread = 0.35F, .etch = 0.05F, .seed = 19U};
PRESET material_finish material_finish_hammered = {.undulations = {{.amplitude = 8.0e-4F, .wavelength = 0.12F, .stretch = 1.0F}}, .blows = {{.share = 4.0F, .size = 0.019F, .least = 0.75F, .slope = 0.085F, .spread = 0.35F, .softness = 2.5e-5F, .abundance = 1.0F, .grades = 1U}},
    .abrasion = {.grooves = material_strands_sleeks, .pass = 1.0F, .grades = 1U}, .roughness = 0.13F, .mottle = 0.2F, .mottle_size = 0.01F, .haze = 0.08F, .haze_spread = 0.25F, .seed = 20U};
PRESET material_finish material_finish_milled = {.cut = {.feed = 8.0e-4F, .nose = 0.006F, .flank = 0.7F, .runout = 5.0e-6F, .chatter = 1.5e-6F, .chatter_wavelength = 0.0035F, .chatter_shift = 0.2F, .burr = 2.0e-6F, .burr_width = 6.0e-5F, .teeth = 6U},
    .abrasion = {.grooves = material_strands_wheel, .abundance = 2.5F, .pass = 0.01F, .grades = 1U}, .lay = {.waver = {.amplitude = 1.0e-5F, .wavelength = 0.004F, .stretch = 1.0F}, .sweep = 0.04F, .pitch = 0.058F, .tilt = 0.001F},
    .roughness = 0.16F, .mottle = 0.06F, .mottle_size = 0.02F, .haze = 0.1F, .haze_spread = 0.3F, .seed = 21U};
PRESET material_finish material_finish_turned = {.cut = {.feed = 2.0e-4F, .nose = 8.0e-4F, .flank = 0.6F, .runout = 1.0e-6F, .chatter = 6.0e-7F, .chatter_wavelength = 0.004F, .chatter_shift = 0.3F},
    .lay = {.center = {0.05F, 0.05F}, .waver = {.amplitude = 6.0e-6F, .wavelength = 0.003F, .stretch = 1.0F}, .spot = 100.0F}, .roughness = 0.16F, .haze = 0.08F, .haze_spread = 0.3F, .mottle_size = 0.02F, .seed = 25U};
PRESET material_finish material_finish_knurled = {.cut = {.feed = 0.0016F, .nose = 8.0e-5F, .flank = 1.0F, .land = 6.0e-4F, .crossing = 1.0472F, .runout = 2.0e-5F, .burr = 2.0e-5F, .burr_width = 7.0e-5F},
    .abrasion = {.grooves = material_strands_sleeks, .pass = 1.0F, .grades = 1U}, .lay = {.waver = {.amplitude = 6.0e-5F, .wavelength = 0.012F, .stretch = 1.0F}},
    .roughness = 0.24F, .mottle = 0.2F, .mottle_size = 0.006F, .haze = 0.1F, .haze_spread = 0.3F, .seed = 22U};
PRESET material_finish material_finish_engine_turned = {.abrasion = {.grooves = material_strands_wheel, .abundance = 2.5F, .pressure = 0.5F, .pass = 0.0015F, .grades = 4U}, .lay = {.spot = 0.0095F, .pitch = 0.0125F, .wander = 0.035F, .tilt = 0.004F},
    .roughness = 0.15F, .mottle = 0.08F, .mottle_size = 0.02F, .haze = 0.1F, .haze_spread = 0.3F, .seed = 23U};
