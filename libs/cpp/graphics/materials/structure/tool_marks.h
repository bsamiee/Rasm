#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/rows.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "strands.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_scratch_grades = 4, material_cutter_teeth = 32, material_spot_overlap = 3 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_waviness {
    float amplitude PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Rise of a wave above the flat sheet") USUAL(0.0F, 0.0005F);
    float wavelength PARAMETER(parameter_unit_meter, 0.0001F, 10.0F, "Distance between waves across the lay") USUAL(0.001F, 0.5F);
    float stretch PARAMETER(parameter_unit_one, 0.01F, 100.0F, "Length of a wave along the lay over its width");
} material_waviness;

ROWS(material_waviness);

typedef struct material_cut {
    float feed PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Advance between passes of the edge, 0 cutting nothing") USUAL(0.00005F, 0.002F);
    float nose PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Radius at the tip of the edge") USUAL(0.0F, 0.6F);
    float flank PARAMETER(parameter_unit_one, 0.001F, 100.0F, "Steepest slope the sides of the edge leave") USUAL(0.2F, 2.0F);
    float crossing PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Angle between 2 sets of cuts, 0 cutting one");
    float heel PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Height of the ridges the trailing edge of a cutter takes off as it crosses back, over the whole ridge, 0 where the head leans clear")
        USUAL(0.0F, 0.3F);
    float runout PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Farthest one edge or stroke sits from the next in depth") USUAL(0.0F, 0.00001F);
    float proud PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Extra depth of the one tooth that stands out of the set, 0 for an even one") USUAL(0.0F, 0.0002F);
    float stroke PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Length of a stroke before the edge lifts, 0 for an edge that runs on, as a gouge, scraper or adze strikes") USUAL(0.0F, 0.6F);
    float lift PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Height the edge has risen by the ends of a stroke") USUAL(0.0F, 0.003F);
    float stray PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Farthest a stroke lands beside its place and leans from the lay, over the feed") USUAL(0.0F, 0.4F);
    float chatter PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Rise of the ripples a vibrating edge leaves along its path") USUAL(0.0F, 0.00001F);
    float chatter_wavelength PARAMETER(parameter_unit_meter, 0.0001F, 0.1F, "Distance the edge travels in one vibration") USUAL(0.0005F, 0.01F);
    float chatter_shift PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a vibration by which one cut lags the last, slanting the ripples") USUAL(0.05F, 0.4F);
    float burr PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Rise of the lip an edge turns up where its cut ends") USUAL(0.0F, 0.00003F);
    float burr_width PARAMETER(parameter_unit_meter, 0.000001F, 0.001F, "Width of that lip");
    uint32_t teeth PARAMETER(parameter_unit_one, 0, material_cutter_teeth, "Edges of the cutter, the runout repeating after as many cuts, 0 for cuts that differ at random");
    uint32_t interval PARAMETER(parameter_unit_one, 0, 4096, "Cuts from one score of the proud tooth to the next");
#ifdef __METAL_VERSION__
    auto tip() const -> float { return metal::max(nose * flank, FLT_MIN); }

    auto profile(const float side) const -> float { return flank * side * side / (metal::sqrt(side * side + tip() * tip()) + tip()); }

    auto ridge() const -> float { return profile(0.5F * feed) + (stroke > 0.0F ? lift : 0.0F); }
#endif
} material_cut;

typedef struct material_scratch_pattern {
    material_strands grooves MEANING("Widest grooves the grit leaves");
    float mesh PARAMETER(parameter_unit_one, 0.0F, 20000.0F, "Number of the mesh the grit passes, which sets the width and depth of those grooves, 0 where they state their own") USUAL(60.0F, 1200.0F);
    float abundance PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Area under the grooves of the next grade over that under these, a grade being the last one shrunk until their widths meet")
        USUAL(1.0F, 4.0F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the load between strips of the belt or wheel over its mean") USUAL(0.0F, 0.15F);
    float pad PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Width of the pad, the wheel or a strip of the belt, 0 for an even load") USUAL(0.005F, 0.15F);
    float lap PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a strip over which its pressure eases into that of the next") USUAL(0.1F, 0.5F);
    float stroke PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance a strip runs before the tool lifts and lands again, 0 running past the edge") USUAL(0.0F, 2.0F);
    uint32_t grades PARAMETER(parameter_unit_one, 0, material_scratch_grades, "Grades of grit from the widest grooves down, 0 leaving none");
#ifdef __METAL_VERSION__
    auto active() const -> bool { return grades > 0U && (mesh > 0.0F || grooves.depth != 0.0F) && grooves.density * grooves.length > 0.0F; }

    auto scored() const -> material_strands;

    auto alignment() const -> float {
        const float axial = safe_div(metal::sin(grooves.orientation_spread), grooves.orientation_spread, 1.0F);
        return metal::saturate(axial * axial);
    }
#endif
} material_scratch_pattern;

typedef struct material_lay {
    packed_float2 center PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Middle of a round lay") USUAL(-1.0F, 1.0F);
    material_waviness waver MEANING("Sideways stray of the path from its line, its waves measured across and along the feed");
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction of the strokes or of the feed");
    float sweep PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Radius of the arcs a rotating cutter or saw leaves, or the tightest a turned stroke bends to, 0 stroking straight") USUAL(0.0F, 0.6F);
    float spot PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Radius a round lay reaches, 0 laying strokes in one direction");
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between spots, or between lanes of a cutter, 0 laying one") USUAL(0.0F, 0.1F);
    float wander PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Farthest a spot lands from its place over the pitch, 0 set by a machine") USUAL(0.0F, 0.15F);
    float turn PARAMETER(parameter_unit_radian, 0.0F, 3.1416F, "Farthest the one stroke a spot holds turns from the lay, its marks sharing a heading and a bend, 0 for rings about its middle")
        USUAL(0.0F, 0.6F);
    float tilt PARAMETER(parameter_unit_one, 0.0F, 0.1F, "Steepest slope a spot or lane is cut at, each its own way") USUAL(0.0F, 0.005F);
    float repeat PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance along the lay after which marks strewn on it return, the turn of a roll, 0 for ones that never do") USUAL(0.0F, 2.5F);
} material_lay;

typedef struct material_tool_marks {
    material_cut cut MEANING("Edge of a mill, lathe, knurl, plane, gouge or graver");
    material_scratch_pattern grit MEANING("Grit of a belt, wheel, pad or mop, or the grind a roll prints");
    material_lay lay;
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the face the tool went over, 0 leaving the pass out");
    float removal PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Depth taken below the highest places the tool meets, 0 marking the face and taking nothing") USUAL(0.0F, 0.0002F);
    float bridging PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length over which the tool stays straight, spanning shorter hollows and following longer ones, 0 reaching everywhere as acid does")
        USUAL(0.001F, 0.2F);
#ifdef __METAL_VERSION__
    auto over(const struct Worked_relief met, const struct Surface_location at, const uint32_t seed, const float film = 0.0F, const float sinking = 1.0F, const Pattern_period period = {}) const
        -> struct Worked_face;

    auto steps() const -> Pattern_steps;
#endif
} material_tool_marks;

ROWS(material_tool_marks);

#ifdef __METAL_VERSION__

#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/gaussian_field.h"
#include "graphics/shading/fields/guides.h"
#include "graphics/shading/fields/noise.h"

struct Tool_frame {
    metal::float2x2 stated MEANING("Takes a place on the tile to its place in the frame of the steps as stated");
    int2 count MEANING("Times each step is taken before the tile comes round, 0 where it never does") = 0;

    static auto fitted(const Pattern_steps steps, const Pattern_period period) -> Tool_frame {
        const auto crossed = [&]() -> Tool_frame {
            const Repeating_lattice tile = repeating(steps, period);
            return {tile.stated, int2(int(shared_step(uint2(metal::abs(int2(tile.steps[0].x, tile.steps[1].x))))), tile.rows())};
        };
        const auto lined = [&]() -> Tool_frame {
            const Repeating_lines lines = repeating_lines(steps.along.x, period, steps.angle);
            return {lines.stated, int2(lines.count, 0)};
        };
        const bool closing = metal::any(period.length > 0.0F) && steps.along.x > 0.0F;
        return !closing ? Tool_frame{metal::transpose(rotation(steps.angle))} : steps.up.y > 0.0F ? crossed() : lined();
    }

    static auto wrapped(const float index, const int count) -> int { return Repeating_lines{metal::float2x2(1.0F), count}.wrapped(int(index)); }
};

struct Tool_path {
    Strand_guide guide;
    Strand_guide trailing;
    Dual<2> level;
    uint key;
    int2 cuts MEANING("Cuts of either set that differ before the tile comes round, 0 where they never do") = 0;
    Dual<2> weight MEANING("Share of its load the tool rests on this place, easing off toward the end of a stroke") = 1.0F;
    float turned MEANING("Radians the marks here are turned from their mean direction") = 0.0F;
    float fan MEANING("Farthest marks of one spot or lane turn from it") = 0.0F;
    float seen MEANING("Share of a spot or lane a pixel tells from the next") = 1.0F;

    auto gathered(const Dual<2> marks, const Surface_location at) const -> Dual<2>;
};

struct Edge_marks {
    Dual<2> height MEANING("Meters above the deepest cut");
    Dual<2> burr;
};

struct Scratched_face {
    Dual<2> relief;
    Dual<2> untouched = 1.0F;
    float intact = 1.0F;
};

struct Planed_relief {
    Dual<2> height MEANING("Meters of the face left, from the face before the first tool");
    Dual<2> above MEANING("Meters the face stood over the tool, below 0 where the tool passed over it");
    float reached MEANING("Share of the place the tool cut");
};

struct Worked_relief {
    Dual<2> height MEANING("Meters from the face before the first tool") = 0.0F;
    Dual<2> crest MEANING("Highest place left") = 0.0F;
    float depth MEANING("Depth of the deepest marks below it") = 0.0F;
    float breadth MEANING("Width of those marks, 0 where no tool states it, which every tool spans") = 0.0F;

    static auto found(const Surface_state held) -> Worked_relief { return {-held.recess, 0.0F, held.recess_extent.x, held.recess_extent.y}; }

    auto left(const Surface_state held) const -> Surface_state { return held.with<&Surface_state::recess, &Surface_state::recess_extent>(crest - height, float2(depth, breadth)); }

    auto followed(const float span) const -> float {
        constexpr float widest = 16.0F;
        const float ratio = metal::min(safe_div(span, breadth, widest), widest);
        return span > 0.0F ? metal::exp2(-ratio * ratio * (ratio * ratio)) : 1.0F;
    }

    auto standing(const float span) const -> Dual<2> { return (height - crest) * (1.0F - followed(span)); }

    auto planed(const float span, const Dual<2> cut) const -> Planed_relief;

    auto marked(const Dual<2> next, const Dual<2> lowered, const Dual<2> raised, const float deep, const float wide) const -> Worked_relief {
        const float left = metal::max(depth - lowered.value, 0.0F);
        return {next, crest - lowered + raised, left + deep, safe_div(breadth * left + wide * deep, left + deep, breadth)};
    }
};

struct Worked_face {
    Worked_relief relief MEANING("Holds the slopes a pixel hides inside these marks");
    Dual<2> pressed MEANING("Share of its full load the tool put on this place");
    float area MEANING("Share of the face that takes the shine of the tool");
    float grooved MEANING("Share of the face under grooves");
    float intact MEANING("Share of the film on it that is left");
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RELIEF]

static inline auto even_spread(const Surface_location at, const float power) -> float3 {
    return 0.5F * power * float3(metal::length_squared(at.dx), metal::length_squared(at.dy), metal::dot(at.dx, at.dy));
}

static inline auto directional_spread(const float2 slope, const float power) -> float3 { return power * float3(slope * slope, slope.x * slope.y); }

static inline auto hidden_across(const Strand_guide guide, const float power) -> Dual<2> {
    const auto metric = guide.metric();
    const float inside = (metal::length_squared(metric[0]) + metal::length_squared(metric[1])) / 12.0F;
    const float turned = guide.closed ? 0.5F * safe_div(inside, inside + guide.across.value * guide.across.value) : 0.0F;
    const auto slopes = Dual<2>::outer(metric[1], metric[1] * (1.0F - turned)) + Dual<2>::outer(metric[0], metric[0] * turned);
    return {0.0F, float2(0.0F), metal::float2x2(0.0F), 0.0F, slopes * power};
}

static inline auto undulating(const Strand_guide lay, const float wavelength, const float stretch, const uint field) -> Dual<2> {
    const Dual_vector<2, 2> point{{{lay.along / (wavelength * stretch), lay.across / wavelength}}};
    return gradient_noise(field)(placed(float2(0.0F), 1.0F).moved(point));
}

static inline auto undulating(const Strand_guide lay, const material_waviness wave, const uint field) -> Dual<2> {
    return wave.amplitude > 0.0F ? undulating(lay, wave.wavelength, wave.stretch, field) * wave.amplitude : Dual<2>(0.0F);
}

[[gnu::always_inline]] static inline auto undulating(const Surface_location at, const float direction, const float wavelength, const float stretch, const uint field, const Pattern_period period)
    -> Dual<2> {
    const float angle = stretch == 1.0F ? 0.0F : direction;
    const auto repeated = [&] {
        const Repeating_lattice tile = repeating(metal::float2x2(float2(wavelength * stretch, 0.0F), float2(0.0F, wavelength)), period, angle);
        const metal::float2x2 axes = metal::transpose(tile.inverse);
        const int2 taken = metal::abs(tile.steps[0]) + metal::abs(tile.steps[1]);
        const int area = metal::abs(tile.steps[0].x * tile.steps[1].y - tile.steps[0].y * tile.steps[1].x);
        const int2 columns = metal::abs(int2(tile.steps[0].x, tile.steps[1].x));
        const int2 rows = metal::abs(int2(tile.steps[0].y, tile.steps[1].y));
        const int2 alone = metal::any(taken == 0) ? taken : int2(0);
        const int2 cells = area > 0 ? area / int2(shared_step(uint2(rows)), shared_step(uint2(columns))) : alone;
        const Dual_vector<2, 2> point{{{plane_axis(at, axes[0]), plane_axis(at, axes[1])}}};
        return gradient_noise(field)(placed(float2(0.0F), 1.0F).tiled(cells).moved(point));
    };
    return metal::any(period.length > 0.0F) ? repeated() : undulating(straight_guide(at, angle), wavelength, stretch, field);
}

[[gnu::always_inline]] static inline auto undulating(const Surface_location at, const float direction, const material_waviness wave, const uint field, const Pattern_period period) -> Dual<2> {
    return wave.amplitude > 0.0F ? undulating(at, direction, wave.wavelength, wave.stretch, field, period) * wave.amplitude : Dual<2>(0.0F);
}

static inline auto grain_width(const float mesh) -> float { return mesh > 0.0F ? 0.0427F * metal::powr(mesh, -1.222F) : 0.0F; }

// --- [CONTACT]

inline auto Worked_relief::planed(const float span, const Dual<2> cut) const -> Planed_relief {
    const float carried = followed(span);
    const float spanned = 1.0F - carried;
    const Dual<2> above = (height - crest) * spanned + cut;
    const float reached = positive_share(above).value;
    const Dual<2> left = -positive_part(-above);
    const Dual<2> lowered = height - (above - left);
    const float kept = carried * (carried + 2.0F * spanned * (1.0F - reached));
    const float renewed = 2.0F * reached - 1.0F;
    const auto slopes = height.slope_covariance * kept + left.slope_covariance + cut.slope_covariance * renewed;
    return {{lowered.value, lowered.slope, lowered.curvature, metal::max(height.variance * kept + left.variance + cut.variance * renewed, 0.0F), slopes}, above, reached};
}

static inline auto loaded(const Dual<2> above, const float reach) -> Dual<2> {
    const Dual<2> load = saturate((positive_part(above + reach) - positive_part(above)) * (1.0F / reach)).without_unresolved_variance();
    const float part = load.value * (1.0F - load.value);
    return with<&Dual<2>::variance>(load, part * safe_div(above.variance, above.variance + part * reach * reach));
}

// --- [PATHS]

inline auto Tool_path::gathered(const Dual<2> marks, const Surface_location at) const -> Dual<2> {
    const metal::float2x2 steps(at.dx.xy, at.dy.xy);
    const auto averaged = [&] {
        const metal::float2x2 back = inverted(steps);
        const metal::float2x2 own = metal::transpose(back) * marks.slope_covariance * back;
        const float mean = 0.5F * (own[0].x + own[1].y);
        const float2 leaning(0.5F * (own[0].x - own[1].y), own[0].y);
        const float kept = metal::mix(safe_div(metal::sin(2.0F * fan), 2.0F * fan, 1.0F), 1.0F, seen * seen);
        const float2 mixed = kept * (rotation(-2.0F * turned * (1.0F - seen * seen)) * leaning);
        const metal::float2x2 joined(float2(mean + mixed.x, mixed.y), float2(mixed.y, mean - mixed.x));
        return with<&Dual<2>::slope_covariance>(marks, metal::transpose(steps) * joined * steps);
    };
    return seen < 1.0F && metal::abs(metal::determinant(steps)) > FLT_MIN ? averaged() : marks;
}

static inline auto rolled(const Surface_location at, const material_lay lay) -> Surface_location {
    const float3 heading(bearing(lay.direction), 0.0F);
    const float turns = lay.repeat > 0.0F ? metal::floor(metal::dot(at.point, heading) / lay.repeat) : 0.0F;
    return {at.point - heading * (turns * lay.repeat), at.dx, at.dy};
}

MEANING("Steps the cuts, lanes or spots of a tool come round at. A set of cuts alone steps across the lay, in a frame a quarter turn from it")

static inline auto tool_steps(const material_cut cut, const material_lay lay) -> Pattern_steps {
    const float set = cut.feed * float(metal::max(cut.teeth, 1U));
    const float lane = lay.sweep > 0.0F ? lay.pitch : 0.0F;
    const auto crossed = [&]() -> Pattern_steps {
        const float2 half_angle = bearing(0.5F * cut.crossing);
        const float2 side = 0.5F * set / half_angle.yx;
        return {side, float2(-side.x, side.y), lay.direction};
    };
    const auto single = [&](const float step) -> Pattern_steps { return {float2(step, 0.0F), float2(0.0F), lay.direction + M_PI_2_F}; };
    const auto arced = [&]() -> Pattern_steps { return set > 0.0F ? Pattern_steps{float2(set, 0.0F), float2(0.0F, lane), lay.direction} : single(lane); };
    const auto ruled = [&]() -> Pattern_steps { return set * cut.crossing > 0.0F ? crossed() : single(set); };
    return lay.spot > 0.0F ? Pattern_steps{float2(lay.pitch, 0.0F), float2(0.0F, lay.pitch), 0.0F} : lay.sweep > 0.0F ? arced() : ruled();
}

inline auto material_tool_marks::steps() const -> Pattern_steps { return share > 0.0F ? tool_steps(cut, lay) : Pattern_steps{}; }

[[gnu::always_inline]] static inline auto tool_path(const material_lay lay, const Surface_location at, const uint field, const Pattern_period period = {}, const material_cut cut = {}) -> Tool_path {
    const float seen = lay.pitch > 0.0F ? frequency_clamp(at.footprint() / lay.pitch) : 1.0F;
    const auto leaning = [&](const Surface_location own, const uint key) -> Dual<2> {
        const float4 draw = unit_draws(key, field, 0U, 1U);
        const auto leant = [&] { return plane_axis(own, bearing(math_tau * draw.x)) * (lay.tilt * metal::sqrt(draw.y) * seen) + at.hidden(0.5F * lay.tilt * lay.tilt, seen); };
        return lay.tilt > 0.0F ? leant() : Dual<2>();
    };
    const auto beside = [](const Surface_location from, const float2 middle) -> Surface_location { return {from.point - float3(middle, 0.0F), from.dx, from.dy, from.curvature}; };
    const auto spotted = [&]() -> Tool_path {
        struct Spot {
            float2 cell;
            float weight = 0.0F;
        };

        constexpr float easing = 0.6F;
        constexpr uint widest = 2U * (material_spot_overlap + 1U) + 1U;
        const Lattice_repeat repeat = Lattice_repeat::fitted(period, float2(lay.pitch));
        const float least = metal::min(repeat.pitch.x, repeat.pitch.y);
        const float2 origin = metal::floor((at.point.xy - lay.center) / repeat.pitch);
        const float radius = metal::min(lay.spot, float(material_spot_overlap) * least);
        const uint side = 2U * Steps<material_spot_overlap + 1>(metal::ceil(radius / least + lay.wander)).count + 1U;
        const auto key = [&](const float2 cell) { return pcg(uint3(as_type<uint2>(int2(repeat.wrapped(cell))), field)); };
        const auto middle = [&](const float2 cell) { return lay.center + repeat.pitch * (cell + 0.5F + (lay.wander > 0.0F ? lay.wander * (2.0F * unit_draws(key(cell)).yz - 1.0F) : float2(0.0F))); };
        const Spot top = fold(
            Steps<widest * widest>(side * side),
            Spot{origin},
            [&](const uint index, const Spot held) -> Spot {
                const float2 cell = origin + float(side / 2U) - float2(index % side, index / side);
                const float apart = metal::distance(at.point.xy, middle(cell)) / radius;
                const float bearing_down = apart < 1.0F ? (lay.turn > 0.0F ? (1.0F - metal::smoothstep(easing, 1.0F, apart)) * unit_draws(key(cell).x, field, 0U, 3U).x : 1.0F) : 0.0F;
                return bearing_down > held.weight ? Spot{cell, bearing_down} : held;
            },
            [&](const Spot held) { return lay.turn > 0.0F || held.weight <= 0.0F; });
        const float2 cell = top.cell;
        const float2 center = middle(cell);
        const uint own = key(cell).x;
        const Strand_guide turning = round_guide(at, center);
        const Dual<2> level = leaning(beside(at, center), own);
        const auto stroked = [&]() -> Tool_path {
            constexpr float mean_weight = 0.9F;
            const float2 draw = 2.0F * unit_draws(own, field, 0U, 2U).xy - 1.0F;
            const Strand_guide straight = straight_guide(beside(at, center), lay.direction + lay.turn * draw.x);
            const Strand_guide stroke = straight.steered(squared(straight.along) * (-0.5F * safe_div(draw.y, lay.sweep)));
            const Dual<2> weight = mix(Dual<2>(mean_weight), 1.0F - smoothstep(easing, 1.0F, turning.across / radius), Dual<2>(seen));
            return {.guide = stroke, .trailing = stroke, .level = level, .key = own, .weight = weight, .turned = lay.turn * draw.x, .fan = lay.turn, .seen = seen};
        };
        return lay.turn > 0.0F ? stroked() : Tool_path{.guide = turning, .trailing = turning, .level = level, .key = own, .fan = M_PI_2_F, .seen = seen};
    };
    const auto turned = [&]() -> Tool_path {
        const Strand_guide turning = round_guide(at, lay.center);
        return {turning, turning, Dual<2>(0.0F), field};
    };
    const auto led = [&]() -> Tool_path {
        const Pattern_steps steps = tool_steps(cut, lay);
        const Tool_frame frame = Tool_frame::fitted(steps, period);
        const metal::float2x2 axes = metal::transpose(frame.stated);
        const Dual<2> first = plane_axis(at, axes[0]);
        const Dual<2> second = plane_axis(at, axes[1]);
        const Strand_guide feed = steps.angle == lay.direction ? Strand_guide{first, second, false} : Strand_guide{-second, first, false};
        const int2 cuts = int(metal::max(cut.teeth, 1U)) * (steps.up.x < 0.0F ? frame.count : frame.count.xx);
        const auto laned = [&]() -> Tool_path {
            const float lane = lay.pitch > 0.0F ? metal::floor(feed.across.value / lay.pitch) : 0.0F;
            const uint key = branch(field, as_type<uint>(Tool_frame::wrapped(lane, cut.feed > 0.0F ? frame.count.y : frame.count.x)));
            const Surface_location local = beside(feed.location(), float2(lay.sweep * unit_draws(key).x, lay.pitch * (lane + 0.5F)));
            const float half_width = metal::min(0.5F * lay.pitch / lay.sweep, 1.0F);
            return {
                .guide = arc_guide(local, -M_PI_2_F, lay.sweep),
                .trailing = arc_guide(local, M_PI_2_F, lay.sweep),
                .level = leaning(local, key),
                .key = key,
                .cuts = cuts,
                .turned = metal::asin(metal::clamp(local.point.y / lay.sweep, -half_width, half_width)),
                .fan = metal::asin(half_width),
                .seen = seen
            };
        };
        return lay.sweep > 0.0F ? laned() : Tool_path{feed, feed, Dual<2>(0.0F), field, cuts};
    };
    const Tool_path path = lay.spot > 0.0F ? (lay.pitch > 0.0F ? spotted() : turned()) : led();
    const auto strayed = [&]() -> Tool_path {
        const Dual<2> stray = undulating(at, lay.direction, lay.waver, branch(path.key, 2U), period);
        return with<&Tool_path::guide, &Tool_path::trailing>(path, path.guide.steered(stray), path.trailing.steered(stray));
    };
    return lay.waver.amplitude > 0.0F ? strayed() : path;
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
    const uint teeth = metal::min(cut.teeth, uint(material_cutter_teeth));
    const auto guide_of = [&](const uint set) -> Strand_guide {
        const auto turned = rotation(float(sets - 1U) * (float(set) - 0.5F) * cut.crossing);
        const Strand_guide lead = path.guide;
        return set < sets ? Strand_guide{lead.along * turned[0].x + lead.across * turned[0].y, lead.along * turned[1].x + lead.across * turned[1].y, lead.closed} : path.trailing;
    };
    const bool stroking = cut.stroke > 0.0F && !path.guide.closed;
    const uint runs = stroking ? 2U : 1U;
    const auto cut_at = [&](const uint index) -> Dual<2> {
        const uint set = index / (3U * runs);
        const Strand_guide guide = guide_of(set);
        const float line = metal::floor(guide.across.value / cut.feed) + float(index / runs % 3U) - 1.0F;
        const int whole = Tool_frame::wrapped(line, set == 1U ? path.cuts.y : path.cuts.x);
        const uint own = as_type<uint>(whole);
        const Dual<2> side = guide.across - (line + 0.5F) * cut.feed;
        const auto edged = [&](const Dual<2> beside) { return (sqrt(squared(beside) + tip * tip) - tip) * cut.flank; };
        const auto toothed = [&] {
            const auto turned = [&](const uint count) { return Tool_frame::wrapped(float(whole), int(count)); };
            const float runout = cut.runout > 0.0F ? cut.runout * unit_draws(as_type<uint>(turned(teeth)), set, path.key).x : 0.0F;
            return edged(side) + (runout - (cut.interval > 0U && turned(cut.interval) == 0 ? cut.proud : 0.0F));
        };
        const auto stroked = [&] {
            const Dual<2> run = guide.along / cut.stroke + unit_draws(own, set, path.key, 1U).x;
            const float nearest = metal::floor(run.value - 0.5F) + float(index % runs);
            const float4 draw = unit_draws(own, as_type<uint>(int(nearest)), path.key, 2U + set);
            const Dual<2> place = 2.0F * (run - nearest) - 1.0F;
            const float2 stray = cut.stray * cut.feed * (2.0F * draw.xy - 1.0F);
            return edged(side + place * stray.y + stray.x) + squared(place) * cut.lift + cut.runout * draw.z;
        };
        const float lifted = set < sets ? 0.0F : (1.0F - cut.heel) * ridge;
        const Dual<2> profile = (stroking ? stroked() : toothed()) + lifted;
        const auto shaken = [&] {
            const float waves = math_tau / cut.chatter_wavelength;
            const Dual<2> phase = guide.along * (guide.closed ? math_tau * metal::round(waves * metal::abs(guide.across.value)) : waves) + math_tau * cut.chatter_shift * line;
            const Dual<2> visible = frequency_clamp(sqrt(phase.without_unresolved_variance().slope_energy()) / math_tau);
            const float sine = metal::sin(phase.value);
            return visible.value > 0.0F ? phase.mapped(sine, metal::cos(phase.value), -sine) * (0.5F * cut.chatter * visible) : Dual<2>();
        };
        return cut.chatter > 0.0F ? profile + shaken() : profile;
    };
    const Dual<2> metres = sqrt(path.guide.across.without_unresolved_variance().slope_energy());
    const Dual<2> visible = frequency_clamp(2.0F * metres / cut.feed);
    const auto machined = [&] {
        const uint directions = sets + uint(cut.heel > 0.0F);
        return fold(Steps<18>(3U * runs * directions), Cuts{}, [&](const uint index, const Cuts held) {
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
        return beside.value < 1.0F ? shape_coverage(beside * 2.0F - 1.0F, 2.0F) * (cut.burr * visible) : Dual<2>();
    };
    const Moments worn = fold(Steps<3U>(), Moments{}, [&](const uint index, const Moments sum) -> Moments {
        constexpr metal::array<float2, 3> quadrature{{{0.112701665F, 0.277777778F}, {0.5F, 0.444444444F}, {0.887298335F, 0.277777778F}}};
        const float height = cut.profile(0.5F * cut.feed * quadrature[index].x);
        return {sum.mean + quadrature[index].y * height, sum.square + quadrature[index].y * height * height};
    });
    const float lift = stroking ? cut.lift : 0.0F;
    const float mean = (sets > 1U ? 2.0F / 3.0F : 1.0F) * worn.mean + 0.5F * cut.runout + lift / 3.0F;
    const float variance =
        metal::max((sets > 1U ? 0.5F : 1.0F) * worn.square - (sets > 1U ? 4.0F / 9.0F : 1.0F) * worn.mean * worn.mean, 0.0F) + cut.runout * cut.runout / 12.0F + 4.0F / 45.0F * lift * lift;
    const float unseen = 1.0F - visible.value * visible.value;
    const float half_feed = 0.5F * cut.feed / tip;
    const float power = cut.flank * cut.flank * (1.0F - metal::atan(half_feed) / half_feed) * unseen;
    const float rising = safe_div(4.0F * lift, cut.stroke);
    const Dual<2> slopes = hidden_across(guide_of(0U), 0.5F * power) + hidden_across(guide_of(sets - 1U), 0.5F * power) + hidden(path.guide.along, rising * rising / 3.0F * unseen);
    const Dual<2> hiding(0.0F, float2(0.0F), metal::float2x2(0.0F), variance * unseen, slopes.slope_covariance);
    return {found.first * visible + mean * (1.0F - visible) + hiding, cut.burr > 0.0F && visible.value > 0.0F ? lip() : Dual<2>()};
}

// --- [GRIT]

inline auto material_scratch_pattern::scored() const -> material_strands {
    constexpr float2 bite(0.8F, 0.034F);
    const float2 cut = bite * grain_width(mesh);
    return mesh > 0.0F ? with<&material_strands::width, &material_strands::depth>(grooves, cut.x, -cut.y) : grooves;
}

[[gnu::always_inline]] static inline auto scratched(const material_scratch_pattern pattern, const Tool_path path, const float film, const Dual<2> contact, const float sinking = 1.0F)
    -> Scratched_face {
    constexpr float thinnest = 1.0e-8F;
    const material_strands scoring = pattern.scored();
    const material_strands grit = with<&material_strands::depth>(scoring, scoring.depth * sinking);
    const float spacing = metal::max(2.0F * grit.width_spread, 1.0F);
    const uint grades = pattern.abundance > 0.0F ? pattern.grades : metal::min(pattern.grades, 1U);
    const float order = pattern.alignment();
    const float2 normal = rotation(grit.orientation)[1];
    const Dual<2> place = (path.guide.closed ? path.guide.across : path.guide.along * normal.x + path.guide.across * normal.y) * safe_div(1.0F, pattern.pad) + 0.5F * pattern.lap;
    const float join = metal::rint(place.value);
    const auto pressed = [&] {
        constexpr float triangular_variance = 1.0F / 6.0F;
        constexpr float overlap = 9.0F / 35.0F;
        const Dual<2> visible = frequency_clamp(sqrt(place.without_unresolved_variance().slope_energy()));
        const auto stripped = [&] {
            const Dual<2> blend = shape_coverage(join - place, pattern.lap);
            const auto strip = [&](const float index) { return Dual<2>(triangular_quantile(unit_draws(as_type<uint>(int(index)), path.key, 3U).x)); };
            return mix(strip(join - 1.0F), strip(join), blend) * visible;
        };
        const float unseen = triangular_variance * (1.0F - overlap * pattern.lap) * (1.0F - visible.value * visible.value);
        const Dual<2> belt = (visible.value > 0.0F ? stripped() : Dual<2>()) + Dual<2>(0.0F, 0.0F, metal::float2x2(0.0F), unseen);
        const auto pad = [&] {
            const Dual<2> patch = undulating(path.guide, pattern.pad, 1.0F, branch(path.key, 4U));
            return belt * metal::sqrt(order) + patch * (metal::sqrt(triangular_variance * (1.0F - order)) / noise_deviation);
        };
        const Dual<2> load = (path.guide.closed || order >= 1.0F ? belt : pad()) * (pattern.unevenness * metal::rsqrt(triangular_variance));
        return exp(load + 0.5F * load.variance);
    };
    const auto lifted = [&] {
        const float ease = metal::max(pattern.lap * pattern.pad, grit.width);
        const float start = unit_draws(as_type<uint>(int(metal::floor(place.value))), path.key, 5U).x;
        const Dual<2> run = path.guide.along / pattern.stroke + start;
        const Dual<2> visible = frequency_clamp(sqrt(run.without_unresolved_variance().slope_energy()));
        const Dual<2> landed = smoothstep(0.0F, ease, abs(run - metal::rint(run.value)) * pattern.stroke);
        return mix(Dual<2>(metal::saturate(1.0F - ease / pattern.stroke)), landed, visible);
    };
    const bool varying = pattern.unevenness * pattern.pad > 0.0F;
    const Dual<2> steady = contact * (pattern.stroke > 0.0F && !path.guide.closed ? lifted() : Dual<2>(1.0F));
    const Dual<2> load = varying ? steady * pressed() : steady;
    const float core = metal::rsqrt(metal::max(Strand_section::conserving * grit.displaced, 1.0F));
    const auto metric = path.guide.metric();
    const float isotropic = 0.5F * (metal::length_squared(metric[0]) + metal::length_squared(metric[1]));
    const float pixel = metal::sqrt(metal::mix(isotropic, metal::length_squared(metric * normal), order));
    const float cover = metal::max(film, thinnest);
    return fold(Steps<material_scratch_grades>(grades), Scratched_face{}, [&](const uint grade, const Scratched_face held) -> Scratched_face {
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
            grit.density * (grade > 0U ? metal::powr(pattern.abundance, float(grade)) : 1.0F),
            pcg(uint3(grit.seed, path.key, grade)).x);
        const Strand_contact marks = grooves.template contact<material_strand_visits / material_scratch_grades>(path.guide);
        const Dual<2> erased = grit.effaced * (1.0F - held.untouched);
        const Dual<2> retained = 1.0F - erased;
        const float variance = erased.value * grit.effaced * held.untouched.value;
        const Dual<2> height = marks.height * load;
        const auto scoured = [&] {
            const float depth = -grooves.depth * load.value;
            const float through = depth > cover ? core * metal::sqrt(1.0F - metal::sqrt(cover / depth)) : 0.0F;
            const float visible = frequency_clamp(pixel / grooves.width);
            const float removed = through * marks.coverage();
            return visible > 0.0F ? metal::mix(removed, shape_coverage(height + cover).value, visible) : removed;
        };
        return {held.relief + height * retained + hidden(height, variance), held.untouched * Dual<2>(marks.clear, -marks.edge), grooves.depth < 0.0F ? held.intact * (1.0F - scoured()) : held.intact};
    });
}

// --- [PASSES]

[[gnu::always_inline]] inline auto material_tool_marks::over(
    const Worked_relief met, const Surface_location at, const uint seed, const float film, const float sinking, const Pattern_period period) const -> Worked_face {
    constexpr float finest = 1.0e-7F;
    const bool cutting = cut.feed > 0.0F;
    const bool grinding = grit.active();
    const bool leaning = lay.tilt > 0.0F && (lay.spot > 0.0F ? lay.pitch > 0.0F : lay.sweep > 0.0F);
    const Tool_path path = cutting || grinding || leaning ? tool_path(lay, at, seed, period, cut) : Tool_path{.key = seed};
    const auto returning = with<&material_scratch_pattern::grooves>(grit, with<&material_strands::repeat>(grit.grooves, metal::max(lay.repeat, grit.grooves.repeat)));
    const material_strands scoring = grit.scored();
    const float ridge = cutting ? cut.ridge() + cut.runout : 0.0F;
    const float groove = grinding ? metal::abs(scoring.depth) * sinking : 0.0F;
    const Dual<2> lowest = removal - path.level;
    const Edge_marks edge = cutting ? cut_by(cut, path, met.standing(bridging) + lowest) : Edge_marks{};
    const Planed_relief plane = met.planed(bridging, cutting ? lowest - path.gathered(edge.height, at) : lowest);
    const Dual<2> load = loaded(plane.above, metal::max(groove, finest)) * path.weight;
    const Scratched_face grooves = grinding ? scratched(returning, path, film, load, sinking) : Scratched_face{};
    const Dual<2> covered(share, float2(0.0F), metal::float2x2(0.0F), share * (1.0F - share));
    const float grooved = 1.0F - grooves.untouched.value;
    const float swept = cutting || !grinding ? 1.0F : metal::saturate(removal / metal::max(groove, finest));
    const float bared = removal > 0.0F ? positive_share(plane.above - film).value * swept : 0.0F;
    return {
        .relief = met.marked(mix(met.height, plane.height + path.gathered(grooves.relief, at) + edge.burr, covered),
            share * metal::max(removal - ridge, 0.0F),
            0.0F,
            metal::max(ridge, groove) * share,
            ridge >= groove ? cut.feed : scoring.width),
        .pressed = load * share,
        .area = load.value * share * metal::max(swept, grooved),
        .grooved = grooved,
        .intact = 1.0F - share * (1.0F - (1.0F - bared) * grooves.intact)
    };
}

#endif
