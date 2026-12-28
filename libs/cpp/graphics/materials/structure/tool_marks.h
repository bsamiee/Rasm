#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/paths.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "strands.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_scratch_grades = 4, material_cutter_teeth = 32, material_spot_overlap = 3 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(relief) material_waviness {
    float amplitude PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Rise of a wave above the flat sheet") USUAL(0.0F, 0.0005F);
    float wavelength PARAMETER(parameter_unit_meter, 0.0001F, 10.0F, "Distance between waves across the lay") USUAL(0.001F, 0.5F);
    float stretch PARAMETER(parameter_unit_one, 0.01F, 100.0F, "Length of a wave along the lay over its width");
} material_waviness;

ROWS(material_waviness);

typedef struct SUBJECT(relief) material_cut {
    float feed PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Advance between passes of the edge, 0 cutting nothing") USUAL(0.00005F, 0.002F);
    float nose PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Radius at the tip of the edge") USUAL(0.0F, 0.6F);
    float flat PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of the flat at that tip, as a chisel or a flat graver has") USUAL(0.0F, 0.01F);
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

    auto edge(const Dual<2> side) const -> Dual<2> {
        const float past = metal::max(metal::abs(side.value) - 0.5F * flat, 0.0F);
        const float nosed = metal::min(past, tip()) / tip();
        return side.mapped(flank * (past - nosed * tip() * (1.0F - 0.5F * nosed)), metal::sign(side.value) * flank * nosed, past > 0.0F && past < tip() ? flank / tip() : 0.0F);
    }

    auto opened(const Dual<2> depth) const -> Dual<2> {
        const float run = metal::max(depth.value, 0.0F) / flank;
        const bool nosed = run < 0.5F * tip();
        const float past = nosed ? metal::sqrt(2.0F * tip() * run) : run + 0.5F * tip();
        return depth.mapped(0.5F * flat + past, (nosed ? safe_div(tip(), past) : 1.0F) / flank);
    }

    auto ridge() const -> float { return edge(0.5F * feed).value + (stroke > 0.0F ? lift : 0.0F); }
#endif
} material_cut;

typedef struct SUBJECT(relief) material_scratch_pattern {
    material_strands grooves MEANING("Widest grooves the grit leaves");
    float mesh PARAMETER(parameter_unit_one, 0.0F, 20000.0F, "Number of the mesh the grit passes, which sets the width and depth of those grooves, 0 where they state their own") USUAL(24.0F, 3000.0F);
    packed_float2 bite PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Width and depth of such a groove in marble or metal over the width of its grain. A round grain leaves twice the root of the depth")
        USUAL(0.01F, 0.8F);
    float hardness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mohs over 10 of those grains: 1 for diamond, 0.95 for silicon carbide, 0.7 for the sand under a sole, 0 for ones nothing blunts")
        USUAL(0.6F, 1.0F);
    float abundance PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Area under the grooves of the next grade over that under these, a grade being the last one shrunk until their widths meet")
        USUAL(1.0F, 4.0F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the load over its mean between strips of a belt or places under a pad, a groove deepening by its root")
        USUAL(0.0F, 0.5F);
    float pad PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Width of the pad, the wheel, a strip of the belt or a path, 0 for an even load") USUAL(0.005F, 2.0F);
    float lap PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a strip over which its pressure eases into that of the next") USUAL(0.1F, 0.5F);
    float stroke PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance a strip runs before the tool lifts and lands again, 0 running past the edge") USUAL(0.0F, 2.0F);
    uint32_t grades PARAMETER(parameter_unit_one, 0, material_scratch_grades, "Grades of grit from the widest grooves down, 0 leaving none");
#ifdef __METAL_VERSION__
    auto active() const -> bool { return grades > 0U && (mesh > 0.0F || grooves.depth != 0.0F) && grooves.density * grooves.length > 0.0F; }

    auto scored() const -> material_strands;

    auto strips(const Strand_guide guide) const -> Dual<2>;

    auto pressed(const struct Tool_path path) const -> Dual<2>;

    auto landed(const struct Tool_path path) const -> Dual<2>;

    auto alignment() const -> float {
        const float axial = safe_div(metal::sin(grooves.orientation_spread), grooves.orientation_spread, 1.0F);
        return metal::saturate(axial * axial);
    }
#endif
} material_scratch_pattern;

typedef struct SUBJECT(relief) material_lay {
    field_stroke path MEANING("Drawn line the tool follows ahead of every other way, its strokes in the order they are cut. Each is as wide as its waypoints say, and a line with no width as wide as "
                              "the tool cuts it");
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
    float easing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its depth the tool gives up where the pen that drew the line bore lightest, 0 for one depth and 1 to follow the pressure");
    uint32_t enclosed PARAMETER(parameter_unit_one, 0, 1, "1 to clear what a closed line has on its left, 0 to cut along the line");
} material_lay;

typedef struct SUBJECT(relief) material_tool_marks {
    material_cut cut MEANING("Edge of a mill, lathe, knurl, saw, plane, gouge, chisel or graver");
    material_scratch_pattern grit MEANING("Grit of a belt, wheel, stone, pad, mop, brush or sole, or the grind a roll prints");
    material_lay lay MEANING("Path of the tool over the face");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the face the tool went over, 0 leaving the pass out");
    float removal PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Depth taken below the highest places the tool meets, 0 taking no more than the marks of its edge or its grit") USUAL(0.0F, 0.0065F);
    float reference PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mohs over 10 of the matter that depth is stated for, 0 for a tool held there until any body is that much lower and level")
        USUAL(0.0F, 0.7F);
    float selectivity PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Power of its hardness by which matter resists, 0 giving way alike, 1.7 under grains and higher in acid") USUAL(0.0F, 4.0F);
    float bridging PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length over which the tool stays straight, holding narrower grains and hollows to one level, 0 reaching everywhere as acid does")
        USUAL(0.0F, 0.3F);
#ifdef __METAL_VERSION__
    auto depth() const -> float { return removal > 0.0F ? removal : ridge(); }

    auto ridge() const -> float { return cut.feed > 0.0F ? cut.ridge() + cut.runout : 0.0F; }

    auto yielded(const Dual<2> matter) const -> Dual<2>;

    auto path(const struct Surface_location at, const uint32_t seed, const Pattern_period period = {}) const -> struct Tool_path;

    auto reached(const struct Tool_contact met, const struct Tool_path path, const Dual<2> load, const struct Surface_location at) const -> struct Tool_reach;

    auto left(const struct Tool_contact met, const struct Tool_reach reach, const Dual<2> face, const float deep = 0.0F, const float wide = 0.0F) const -> struct Worked_relief;

    template <uint Visits = material_strand_visits / material_scratch_grades>
    auto scratched(const struct Tool_path path, const float film, const Dual<2> contact, const Dual<2> sinking) const -> struct Scratched_face;

    auto over(const struct Tool_contact met, const struct Tool_path path, const struct Surface_location at, const float film = 0.0F) const -> struct Worked_face;

    auto over(const struct Tool_contact met, const struct Surface_location at, const uint32_t seed, const float film = 0.0F, const Pattern_period period = {}) const -> struct Worked_face;

    auto steps() const -> Pattern_steps;
#endif
} material_tool_marks;

ROWS(material_tool_marks);

#ifdef __METAL_VERSION__

#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/section.h"
#include "graphics/shading/fields/shapes.h"

struct Drawn_way {
    Dual<2> edge MEANING("Meters past the edge of what is drawn, below 0 inside it") = INFINITY;
    Dual<2> along = 0.0F;
    Dual<2> breadth MEANING("Half the width of the line, infinite for a figure") = INFINITY;
    Dual<2> load MEANING("Share of its depth the tool keeps there") = 1.0F;
    Stroke_place seen{};
    field_nearest line{};
};

struct Tool_path {
    Strand_guide guide;
    Strand_guide trailing;
    Dual<2> level;
    uint key;
    int2 cuts MEANING("Cuts of either set that differ before the tile comes round, 0 where they never do") = 0;
    float last MEANING("Number of the last cut toward the edge of what is drawn") = INFINITY;
    float breadth MEANING("Meters across what is drawn there") = 0.0F;
    float steepness MEANING("Height of the marks over that of the edge, below 1 for a line drawn wider than it is") = 1.0F;
    Dual<2> weight MEANING("Share of its load the tool rests on this place, easing off toward the end of a stroke") = 1.0F;
    float turned MEANING("Radians the marks here are turned from their mean direction") = 0.0F;
    float fan MEANING("Farthest marks of one spot or lane turn from it") = 0.0F;
    float seen MEANING("Share of a spot or lane a pixel tells from the next") = 1.0F;

    auto ruled() const -> bool { return metal::isfinite(last); }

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

struct Tool_contact {
    Worked_relief relief MEANING("Face the tool meets"){};
    Dual<2> hardness MEANING("Mohs over 10 of the matter under it") = material_texel_unformed().hardness;
    Dual<2> body MEANING("The same for the whole face, which a tool wider than its grains feels") = hardness.without_unresolved_variance();
    Dual<2> edge MEANING("Meters to the border of this grain, negative inside, the lowest number where none is in reach") = -FLT_MAX;
    float breadth MEANING("Width of the grain in meters") = INFINITY;
    bool distinct MEANING("False where the pixel holds many such grains") = true;
    float crest MEANING("Sum of both curvatures of the face over the breadth of a loaded tool, per meter, which bears harder on an arris") = 0.0F;

    Tool_contact(const Worked_relief met = {})
        : relief(met) {}

    auto whole(const Surface_state held) const -> Tool_contact {
        const Dual<2> even = held.body_hardness > 0.0F ? Dual<2>(held.body_hardness) : held.hardness.without_unresolved_variance();
        return with<&Tool_contact::hardness, &Tool_contact::body>(*this, even, even);
    }

    auto grained(const Surface_state held) const -> Tool_contact {
        const Tool_contact even = whole(held);
        const float bare = 1.0F - held.surface.coat.a;
        const bool shown = bare > 0.5F;
        const float wide = shown ? held.constituent_breadth : INFINITY;
        return with<&Tool_contact::hardness, &Tool_contact::edge, &Tool_contact::breadth, &Tool_contact::distinct>(
            even, mix(even.body, held.hardness, bare), shown ? held.constituent_edge : Dual<2>(-FLT_MAX), wide, wide > held.site.footprint());
    }

    auto bordered(const float reach) const -> Dual<2>;
};

struct Tool_reach {
    Planed_relief plane;
    Dual<2> burr;
    Dual<2> proud MEANING("Meters that stand over the line of the face, which a tool that only rubs leaves");
    Dual<2> lowered MEANING("Meters the tool came down");
    Dual<2> planed MEANING("Meters the highest places came down with it, 0 beside a drawn line, which leaves them standing");
    Dual<2> sunk MEANING("Meters it sank into the matter here");
    Dual<2> sinking MEANING("Depth its grains sink here over the stated one");

    auto face() const -> Dual<2> { return plane.height + proud; }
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

static inline auto hidden_across(const Strand_guide guide, const float power) -> Dual<2> {
    const auto metric = guide.metric();
    const float inside = (metal::length_squared(metric[0]) + metal::length_squared(metric[1])) / 12.0F;
    const float turned = guide.closed ? 0.5F * safe_div(inside, inside + guide.across.value * guide.across.value) : 0.0F;
    const auto slopes = Dual<2>::outer(metric[1], metric[1] * (1.0F - turned)) + Dual<2>::outer(metric[0], metric[0] * turned);
    return {0.0F, float2(0.0F), metal::float2x2(0.0F), 0.0F, slopes * power};
}

static inline auto undulating(const Strand_guide lay, const float wavelength, const float stretch, const uint field) -> Dual<2> {
    const Dual_vector<2, 2> point{{{lay.along / (wavelength * stretch), lay.across / wavelength}}};
    return perlin_noise(field)(placed(float2(0.0F), 1.0F).moved(point));
}

[[gnu::always_inline]] static inline auto undulating(const Surface_location at, const float direction, const float wavelength, const float stretch, const uint field, const Pattern_period period)
    -> Dual<2> {
    const Repeating_lattice tile = repeating(metal::float2x2(float2(wavelength * stretch, 0.0F), float2(0.0F, wavelength)), period, stretch == 1.0F ? 0.0F : direction);
    const metal::float2x2 axes = metal::transpose(tile.inverse);
    const int2 taken = metal::abs(tile.steps[0]) + metal::abs(tile.steps[1]);
    const int area = metal::abs(tile.steps[0].x * tile.steps[1].y - tile.steps[0].y * tile.steps[1].x);
    const int2 alone = metal::any(taken == 0) ? taken : int2(0);
    const Dual_vector<2, 2> point{{{plane_axis(at, axes[0]), plane_axis(at, axes[1])}}};
    return perlin_noise(field)(placed(float2(0.0F), 1.0F).tiled(area > 0 ? area / int2(tile.rows(), tile.columns()) : alone).moved(point));
}

[[gnu::always_inline]] static inline auto undulating(const Surface_location at, const float direction, const material_waviness wave, const uint field, const Pattern_period period) -> Dual<2> {
    return wave.amplitude > 0.0F ? undulating(at, direction, wave.wavelength, wave.stretch, field, period) * wave.amplitude : Dual<2>(0.0F);
}

static inline auto grain_width(const float mesh) -> float { return mesh > 0.0F ? 0.0427F * metal::powr(mesh, -1.222F) : 0.0F; }

// --- [CONTACT]

MEANING("Line a face was laid or last planed to, which a chip or a dent leaves alone") static inline auto face_line(const Surface_state held) -> Dual<2> {
    return (metal::isfinite(held.bed.value) ? held.bed.without_unresolved_variance() : Dual<2>()) - held.leveled.field();
}

MEANING("Frame a face is worked in, that of its board or block where one is laid") static inline auto worked_frame(const Surface_state held) -> Surface_location {
    return held.unit.own.element != 0U ? held.unit.within : held.site;
}

MEANING("Surface as an event met it, from the one that is left without what it took") [[gnu::always_inline]] static inline auto restored(const Surface_state held, const Dual<2> taken)
    -> Surface_state {
    const auto met = [&](const Dual<2> left, const float shown) -> Dual<2> {
        return {
            left.value + taken.value,
            left.slope + taken.slope,
            left.curvature + taken.curvature,
            metal::fdim(left.variance, taken.variance * shown),
            left.slope_covariance - taken.slope_covariance * shown
        };
    };
    return held.with<&Surface_state::height, &Surface_state::coat>(met(held.height, 1.0F - held.surface.coat.a), met(held.coat, 1.0F));
}

MEANING("How much more matter gives way than matter of the stated hardness, alike where none is stated") static inline auto yielding(const Dual<2> hardness, const float reference, const float power)
    -> Dual<2> {
    constexpr float softest = 0.05F;
    return reference > 0.0F ? powr(reference / max(hardness, softest), power) : Dual<2>(1.0F);
}

inline auto material_tool_marks::yielded(const Dual<2> matter) const -> Dual<2> {
    constexpr float calcite = 0.3F;
    constexpr float sharp = 0.8F;
    constexpr float indenting = 3.0F;
    constexpr float blunting = 2.5F;
    const float varied = 1.0F + 0.5F * selectivity * (selectivity + 1.0F) * safe_div(matter.variance, matter.value * matter.value);
    const Dual<2> cutting = grit.hardness > 0.0F ? powr(min(yielding(matter, grit.hardness, indenting) * sharp, 1.0F), blunting) : Dual<2>(1.0F);
    return yielding(matter, calcite, selectivity) * cutting * varied;
}

inline auto Tool_contact::bordered(const float reach) const -> Dual<2> {
    const float width = breadth / reach;
    const auto near = [&] {
        const Dual<2> depth = min(max(-edge, 0.0F), breadth) / reach;
        return (exp(-depth) + exp(depth - width)) / (1.0F + metal::exp(-width));
    };
    const auto mean = [&] { return Dual<2>(safe_div(2.0F * metal::precise::tanh(0.5F * width), width, 1.0F)); };
    return reach <= 0.0F || (distinct && edge.value == -FLT_MAX) ? Dual<2>() : distinct ? near() : mean();
}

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
    return at.shifted(-heading * (turns * lay.repeat));
}

MEANING("Steps the cuts, lanes or spots of a tool come round at. A set of cuts alone steps across the lay, in a frame a quarter turn from it") static inline auto tool_steps(
    const material_cut cut, const material_lay lay) -> Pattern_steps {
    const float set = cut.feed * float(metal::max(cut.teeth, 1U));
    const float lane = lay.sweep > 0.0F ? lay.pitch : 0.0F;
    const auto crossed = [&]() -> Pattern_steps {
        const float2 half_angle = bearing(0.5F * cut.crossing);
        const float2 side = 0.5F * set / half_angle.yx;
        return {side, float2(-side.x, side.y), lay.direction};
    };
    const auto single = [&](const float step) -> Pattern_steps { return {float2(step, 0.0F), float2(0.0F), lay.direction + M_PI_2_F}; };
    const auto stroked = [&]() -> Pattern_steps { return {float2(cut.stroke, 0.0F), float2(0.0F, cut.feed), lay.direction}; };
    const auto arced = [&]() -> Pattern_steps { return set > 0.0F ? Pattern_steps{float2(set, 0.0F), float2(0.0F, lane), lay.direction} : single(lane); };
    const auto ruled = [&]() -> Pattern_steps { return set * cut.crossing > 0.0F ? crossed() : set * cut.stroke > 0.0F ? stroked() : single(set); };
    return lay.spot > 0.0F ? Pattern_steps{float2(lay.pitch, 0.0F), float2(0.0F, lay.pitch), 0.0F} : lay.sweep > 0.0F ? arced() : ruled();
}

inline auto material_tool_marks::steps() const -> Pattern_steps {
    return share <= 0.0F ? Pattern_steps{} : lay.path.waypoints.count > 0U ? Pattern_steps{float2(lay.path.period.x, 0.0F), float2(0.0F, lay.path.period.y), 0.0F} : tool_steps(cut, lay);
}

[[gnu::always_inline]] static inline auto drawn_way(const material_lay lay, const material_cut cut, const float deepest, const Surface_location at, const float within) -> Drawn_way {
    const bool enclosed = lay.enclosed != 0U;
    const float reach = enclosed ? INFINITY : within + cut.opened(Dual<2>(deepest)).value;
    const Path_tree tree = lay.path.tree();
    const Stroke_place seen = lay.path.nearest(tree, at.point, float3(0.0F), reach);
    const auto found = [&]() -> Drawn_way {
        const field_nearest line = tree.answer(seen.point, seen.place);
        const float2 change = tree.swelling(seen.place);
        const float2 run = at.differential(float3(line.heading));
        const bool wide = lay.path.width * (line.width + metal::abs(change.x)) > 0.0F;
        const Dual<2> across(line.distance, at.differential(float3(line.direction)));
        const Dual<2> load = 1.0F - lay.easing * (1.0F - Dual<2>(line.pressure, change.y * run));
        const Dual<2> breadth = wide ? Dual<2>(line.width, change.x * run) * lay.path.width : cut.opened(load * deepest);
        return {.edge = enclosed ? across : abs(across) - breadth, .along = Dual<2>(line.along, run), .breadth = enclosed ? Dual<2>(INFINITY) : breadth, .load = load, .seen = seen, .line = line};
    };
    return seen.place.found() ? found() : Drawn_way{.edge = reach, .seen = seen};
}

MEANING("Way of a tool inside what is drawn. A line under a pixel wide is cut a pixel wide and as much shallower, its volume kept and the slope that hides stated")

[[gnu::always_inline]] static inline auto
drawn_path(const Drawn_way way, const material_cut cut, const float deepest, const Surface_location at, const uint field) -> Tool_path {
    const uint key = branch(field, way.line.contour);
    const float pixel = at.footprint();
    const bool lined = metal::isfinite(way.breadth.value);
    const float across = 2.0F * (lined ? way.breadth.value : metal::max(-way.edge.value, 0.0F));
    const auto edged = [&]() -> Tool_path {
        const float thin = lined ? metal::saturate(safe_div(way.breadth.value, pixel, 1.0F)) : 1.0F;
        const Dual<2> full = way.load * deepest;
        const Dual<2> sink = lined ? min(full, cut.edge(way.breadth)) : full;
        const Dual<2> opened = cut.opened(sink);
        const Dual<2> past = lined ? way.edge + way.breadth - max(way.breadth, pixel) : way.edge;
        const float steep = lined ? safe_div(sink.value, way.breadth.value) : 0.0F;
        const Strand_guide guide{way.along, past * (past.value < 0.0F ? thin : 1.0F) + opened + 0.5F * cut.feed, false};
        return {
            .guide = guide,
            .trailing = guide,
            .level = deepest - sink * thin + hidden(way.edge, steep * steep * thin * (1.0F - thin * thin * thin)),
            .key = key,
            .last = 0.0F,
            .breadth = metal::max(across, 2.0F * opened.value),
            .steepness = thin,
            .weight = thin
        };
    };
    const auto rubbed = [&]() -> Tool_path {
        const Dual<2> rest = way.load * shape_coverage(way.edge);
        const Strand_guide guide{way.along, way.edge, false};
        return {.guide = guide, .trailing = guide, .level = deepest * (1.0F - rest), .key = key, .last = 0.0F, .breadth = across, .weight = rest};
    };
    return cut.feed > 0.0F ? edged() : rubbed();
}

[[gnu::always_inline]] static inline auto tool_path(
    const material_lay lay, const Surface_location at, const uint field, const Pattern_period period = {}, const material_cut cut = {}, const float deepest = 0.0F) -> Tool_path {
    const float seen = lay.pitch > 0.0F ? frequency_clamp(at.footprint() / lay.pitch) : 1.0F;
    const auto leaning = [&](const Surface_location own, const uint key) -> Dual<2> {
        const float4 draw = unit_draws(key, field, 0U, 1U);
        const auto leant = [&] { return plane_axis(own, bearing(math_tau * draw.x)) * (lay.tilt * metal::sqrt(draw.y) * seen) + at.hidden(0.5F * lay.tilt * lay.tilt, seen); };
        return lay.tilt > 0.0F ? leant() : Dual<2>();
    };
    const auto beside = [](const Surface_location from, const float2 middle) { return from.shifted(-float3(middle, 0.0F)); };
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
        const Repeating_lattice frame = repeating(steps, period);
        const int2 count(frame.columns(), frame.rows());
        const metal::float2x2 axes = metal::transpose(frame.stated);
        const metal::float2x2 ahead = steps.angle == lay.direction ? axes : metal::float2x2(-axes[1], axes[0]);
        const Strand_guide feed = Strand_guide{plane_axis(at, ahead[0]), plane_axis(at, ahead[1]), false}.closing(period, ahead);
        const bool stroked = lay.sweep <= 0.0F && steps.up.x == 0.0F && steps.up.y > 0.0F;
        const int2 cuts = stroked ? count.yy : int(metal::max(cut.teeth, 1U)) * (steps.up.x < 0.0F ? count : count.xx);
        const auto laned = [&]() -> Tool_path {
            const float lane = lay.pitch > 0.0F ? metal::floor(feed.across.value / lay.pitch) : 0.0F;
            const uint key = branch(field, as_type<uint>(wrapped_index(int(lane), cut.feed > 0.0F ? count.y : count.x)));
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
    const auto drawn = [&]() -> Tool_path { return drawn_path(drawn_way(lay, cut, deepest, at, 2.0F * cut.burr_width + at.footprint()), cut, deepest, at, field); };
    const Tool_path path = lay.path.waypoints.count > 0U ? drawn() : lay.spot > 0.0F ? (lay.pitch > 0.0F ? spotted() : turned()) : led();
    const auto strayed = [&]() -> Tool_path {
        const Dual<2> stray = undulating(at, lay.direction, lay.waver, branch(path.key, 2U), period);
        return with<&Tool_path::guide, &Tool_path::trailing>(path, path.guide.steered(stray), path.trailing.steered(stray));
    };
    return lay.waver.amplitude > 0.0F ? strayed() : path;
}

// --- [EDGES]

static inline auto cut_section(const material_cut cut) {
    const float room = metal::max(0.5F * (cut.feed - cut.flat), 0.0F);
    const float nosed = metal::min(cut.tip(), room);
    const float reach = 0.5F * nosed / cut.feed;
    const float place = 0.5F * cut.flat / cut.feed + reach;
    const float crest = metal::min(cut.flank, safe_div(room, cut.nose, cut.flank)) * (room - 0.5F * nosed);
    const auto corners = [=](const uint index) {
        return index == 0U ? field_section_corner{} : index == 2U ? field_section_corner{0.5F, crest, 0.0F} : field_section_corner{index == 1U ? place : 1.0F - place, 0.0F, reach};
    };
    return repeated(drawn_section(corners, 4U));
}

[[gnu::always_inline]] static inline auto cut_by(const material_cut cut, const Tool_path path, const Dual<2> stock) -> Edge_marks {
    struct Cuts {
        Dual<2> first = INFINITY;
        Dual<2> second = INFINITY;
    };

    const float ridge = cut.ridge();
    const uint sets = cut.crossing > 0.0F ? 2U : 1U;
    const uint teeth = metal::min(cut.teeth, uint(material_cutter_teeth));
    const auto guide_of = [&](const uint set) -> Strand_guide {
        const auto turned = rotation(float(sets - 1U) * (float(set) - 0.5F) * cut.crossing);
        const Strand_guide lead = path.guide;
        const auto own = [&] {
            return with<&Strand_guide::along, &Strand_guide::across, &Strand_guide::tile>(
                lead, lead.along * turned[0].x + lead.across * turned[0].y, lead.along * turned[1].x + lead.across * turned[1].y, metal::transpose(turned) * lead.tile);
        };
        return set < sets ? own() : path.trailing;
    };
    const bool stroking = cut.stroke > 0.0F && !path.guide.closed;
    const uint runs = stroking ? 2U : 1U;
    const auto cut_at = [&](const uint index) -> Dual<2> {
        const uint set = index / (3U * runs);
        const Strand_guide guide = guide_of(set);
        const float line = metal::min(metal::floor(guide.across.value / cut.feed), path.last) + float(index / runs % 3U) - 1.0F;
        const int whole = wrapped_index(int(line), set == 1U ? path.cuts.y : path.cuts.x);
        const uint own = as_type<uint>(whole);
        const Dual<2> side = guide.across - (line + 0.5F) * cut.feed;
        const auto toothed = [&] {
            const auto turned = [&](const uint count) { return wrapped_index(whole, int(count)); };
            const float runout = cut.runout > 0.0F ? cut.runout * unit_draws(as_type<uint>(turned(teeth)), set, path.key).x : 0.0F;
            return cut.edge(side) + (runout - (cut.interval > 0U && turned(cut.interval) == 0 ? cut.proud : 0.0F));
        };
        const auto stroked = [&] {
            const Dual<2> run = guide.along / cut.stroke + unit_draws(own, set, path.key, 1U).x;
            const float nearest = metal::floor(run.value - 0.5F) + float(index % runs);
            const auto returned = [&] { return guide.fitted(metal::float2x2(float2(cut.stroke, 0.0F), float2(0.0F, cut.feed))).wrapped(int2(int(nearest), int(line))); };
            const int2 stroke = sets == 1U && metal::any(guide.repeats()) ? returned() : int2(int(nearest), whole);
            const float4 draw = unit_draws(as_type<uint>(stroke.y), as_type<uint>(stroke.x), path.key, 2U + set);
            const Dual<2> place = 2.0F * (run - nearest) - 1.0F;
            const float2 stray = cut.stray * cut.feed * (2.0F * draw.xy - 1.0F);
            return cut.edge(side + place * stray.y + stray.x) + squared(place) * cut.lift + cut.runout * draw.z;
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
        return line > path.last ? Dual<2>(INFINITY) : cut.chatter > 0.0F ? profile + shaken() : profile;
    };
    const Dual<2> metres = sqrt(path.guide.across.without_unresolved_variance().slope_energy());
    const bool walled = path.guide.across.value > (path.last + 0.5F) * cut.feed;
    const Dual<2> visible = walled ? Dual<2>(1.0F) : frequency_clamp(2.0F * metres / cut.feed);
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
    const Response<float> worn = cut_section(cut).whole();
    const float deeper = sets > 1U ? Normal_excess::of(0.0F, metal::sqrt(2.0F * worn.variance) + FLT_MIN).mean : 0.0F;
    const float lift = stroking ? cut.lift : 0.0F;
    const float mean = worn.level - deeper + 0.5F * cut.runout + lift / 3.0F;
    const float variance = metal::fdim(worn.variance, deeper * deeper) + cut.runout * cut.runout / 12.0F + 4.0F / 45.0F * lift * lift;
    const float unseen = 1.0F - visible.value * visible.value;
    const float power = worn.slope_variance / (cut.feed * cut.feed) * unseen;
    const float rising = safe_div(4.0F * lift, cut.stroke);
    const Dual<2> slopes = hidden_across(guide_of(0U), 0.5F * power) + hidden_across(guide_of(sets - 1U), 0.5F * power) + hidden(path.guide.along, rising * rising / 3.0F * unseen);
    const Dual<2> hiding(0.0F, float2(0.0F), metal::float2x2(0.0F), variance * unseen, slopes.slope_covariance);
    return {found.first * visible + mean * (1.0F - visible) + hiding, cut.burr > 0.0F && visible.value > 0.0F ? lip() : Dual<2>()};
}

// --- [GRIT]

inline auto material_scratch_pattern::scored() const -> material_strands {
    const float2 stated = mesh > 0.0F ? grain_width(mesh) * float2(bite) * float2(1.0F, -1.0F) : float2(grooves.width, grooves.depth);
    return with<&material_strands::width, &material_strands::depth>(grooves, stated.x, stated.y);
}

inline auto material_scratch_pattern::strips(const Strand_guide guide) const -> Dual<2> {
    const float2 normal = rotation(grooves.orientation)[1];
    return (guide.closed ? guide.across : guide.along * normal.x + guide.across * normal.y) * safe_div(1.0F, pad) + 0.5F * lap;
}

inline auto material_scratch_pattern::pressed(const Tool_path path) const -> Dual<2> {
    constexpr float overlap = 9.0F / 35.0F;
    constexpr float triangular = 2.4494897F;
    const auto borne = [&] {
        const float order = path.guide.closed ? 1.0F : alignment();
        const Dual<2> place = strips(path.guide);
        const float join = metal::rint(place.value);
        const Dual<2> visible = frequency_clamp(sqrt(place.without_unresolved_variance().slope_energy()));
        const auto stripped = [&] {
            const auto strip = [&](const float index) { return Dual<2>(triangular * triangular_quantile(unit_draws(as_type<uint>(int(index)), path.key, 3U).x)); };
            return mix(strip(join - 1.0F), strip(join), shape_coverage(join - place, lap)) * visible;
        };
        const float unseen = (1.0F - overlap * lap) * (1.0F - visible.value * visible.value);
        const Dual<2> belt = (visible.value > 0.0F ? stripped() : Dual<2>()) + Dual<2>(0.0F, 0.0F, metal::float2x2(0.0F), unseen);
        return uneven(order < 1.0F ? belt * metal::sqrt(order) + undulation(path.guide.location(), pad, branch(path.key, 4U)) * metal::sqrt(1.0F - order) : belt, unevenness);
    };
    return pad * unevenness > 0.0F ? borne() : Dual<2>(1.0F);
}

inline auto material_scratch_pattern::landed(const Tool_path path) const -> Dual<2> {
    const auto lifted = [&] {
        const float ease = metal::max(lap * pad, scored().width);
        const float start = unit_draws(as_type<uint>(int(metal::floor(strips(path.guide).value))), path.key, 5U).x;
        const Dual<2> run = path.guide.along / stroke + start;
        const Dual<2> visible = frequency_clamp(sqrt(run.without_unresolved_variance().slope_energy()));
        return mix(Dual<2>(metal::saturate(1.0F - ease / stroke)), smoothstep(0.0F, ease, abs(run - metal::rint(run.value)) * stroke), visible);
    };
    return stroke > 0.0F && !path.guide.closed ? lifted() : Dual<2>(1.0F);
}

template <uint Visits>
[[gnu::always_inline]] inline auto material_tool_marks::scratched(const Tool_path path, const float film, const Dual<2> contact, const Dual<2> sinking) const -> Scratched_face {
    constexpr float thinnest = 1.0e-8F;
    const material_strands stated = grit.scored();
    const material_strands scoring = with<&material_strands::width, &material_strands::repeat>(stated, stated.width * metal::sqrt(sinking.value), metal::max(lay.repeat, stated.repeat));
    const float spacing = metal::max(2.0F * scoring.width_spread, 1.0F);
    const uint grades = grit.abundance > 0.0F ? grit.grades : metal::min(grit.grades, 1U);
    const Dual<2> load = contact * sinking;
    const float core = metal::rsqrt(metal::max(Strand_section::conserving * scoring.displaced, 1.0F));
    const auto metric = path.guide.metric();
    const float isotropic = 0.5F * (metal::length_squared(metric[0]) + metal::length_squared(metric[1]));
    const float pixel = metal::sqrt(metal::mix(isotropic, metal::length_squared(metric * rotation(scoring.orientation)[1]), grit.alignment()));
    const float cover = metal::max(film, thinnest);
    return fold(Steps<material_scratch_grades>(grades), Scratched_face{}, [&](const uint grade, const Scratched_face held) -> Scratched_face {
        const float scale = metal::exp2(-spacing * float(grade));
        const auto grooves = with<&material_strands::length,
            &material_strands::width,
            &material_strands::depth,
            &material_strands::curvature,
            &material_strands::curvature_spread,
            &material_strands::density,
            &material_strands::seed>(scoring,
            scoring.length * scale,
            scoring.width * scale,
            scoring.depth * scale,
            scoring.curvature / scale,
            scoring.curvature_spread / scale,
            scoring.density * (grade > 0U ? metal::powr(grit.abundance, float(grade)) : 1.0F),
            pcg(uint3(scoring.seed, path.key, grade)).x);
        const Strand_sample marks = grooves.template sampled<Visits>(path.guide);
        const Dual<2> erased = scoring.effaced * (1.0F - held.untouched);
        const Dual<2> retained = 1.0F - erased;
        const float variance = erased.value * scoring.effaced * held.untouched.value;
        const Dual<2> height = marks.height * load;
        const auto scoured = [&] {
            const float deep = -grooves.depth * load.value;
            const float through = deep > cover ? core * metal::sqrt(1.0F - metal::sqrt(cover / deep)) : 0.0F;
            const float visible = frequency_clamp(pixel / grooves.width);
            const float removed = through * marks.coverage();
            return visible > 0.0F ? metal::mix(removed, shape_coverage(height + cover).value, visible) : removed;
        };
        return {held.relief + height * retained + hidden(height, variance), held.untouched * Dual<2>(marks.clear, -marks.edge), grooves.depth < 0.0F ? held.intact * (1.0F - scoured()) : held.intact};
    });
}

// --- [PASSES]

[[gnu::always_inline]] inline auto material_tool_marks::path(const Surface_location at, const uint seed, const Pattern_period period) const -> Tool_path {
    const bool leaning = lay.tilt > 0.0F && (lay.spot > 0.0F ? lay.pitch > 0.0F : lay.sweep > 0.0F);
    const bool led = cut.feed > 0.0F || grit.active() || grit.pad * grit.unevenness > 0.0F || leaning || lay.path.waypoints.count > 0U;
    const Tool_path way = led ? tool_path(lay, at, seed, period, cut, depth()) : Tool_path{.key = seed};
    return with<&Tool_path::weight>(way, way.weight * grit.landed(way));
}

[[gnu::always_inline]] inline auto material_tool_marks::reached(const Tool_contact met, const Tool_path path, const Dual<2> load, const Surface_location at) const -> Tool_reach {
    constexpr float lightest = 1.0e-4F;
    constexpr float sharpest = 2.0F;
    const bool cutting = cut.feed > 0.0F;
    const bool leveling = reference <= 0.0F;
    const bool choosing = selectivity > 0.0F || grit.hardness > 0.0F;
    const Dual<2> own = choosing ? yielded(met.hardness) : Dual<2>(1.0F);
    const Dual<2> whole = choosing ? yielded(met.body) : Dual<2>(1.0F);
    const Dual<2> bearing_down = load * grit.pressed(path) * metal::exp(metal::clamp(0.25F * bridging * met.crest, -sharpest, sharpest));
    const Dual<2> lowered = (leveling ? load : bearing_down * whole / yielded(reference)) * depth();
    const Dual<2> sunk = lowered * mix(own / whole, 1.0F, met.bordered(bridging));
    const Dual<2> proud = leveling ? Dual<2>() : max((met.relief.height - met.relief.crest).without_unresolved_variance(), 0.0F);
    const Worked_relief resting = with<&Worked_relief::height>(met.relief, met.relief.height - proud);
    const Dual<2> lowest = sunk - path.level;
    const Edge_marks edge = cutting ? cut_by(cut, path, (resting.standing(bridging) + lowest) * safe_div(1.0F, path.steepness)) : Edge_marks{};
    return {
        .plane = resting.planed(bridging, cutting ? lowest - path.gathered(edge.height, at) * path.steepness : lowest),
        .burr = edge.burr * path.steepness,
        .proud = proud,
        .lowered = lowered,
        .planed = path.ruled() ? Dual<2>() : max(lowered - ridge(), 0.0F),
        .sunk = sunk,
        .sinking = sqrt(max(bearing_down * own, lightest))
    };
}

[[gnu::always_inline]] inline auto material_tool_marks::left(const Tool_contact met, const Tool_reach reach, const Dual<2> face, const float deep, const float wide) const -> Worked_relief {
    constexpr float finest = 1.0e-7F;
    constexpr float widest = 1.0e3F;
    const float dished = metal::abs(reach.lowered.value - reach.sunk.value);
    const bool dishing = dished > metal::max(deep, finest);
    const Dual<2> covered(share, float2(0.0F), metal::float2x2(0.0F), share * (1.0F - share));
    return met.relief.marked(mix(met.relief.height, face, covered), reach.planed * share, 0.0F, (dishing ? dished : deep) * share, dishing ? metal::min(met.breadth, widest) : wide);
}

[[gnu::always_inline]] inline auto material_tool_marks::over(const Tool_contact met, const Tool_path path, const Surface_location at, const float film) const -> Worked_face {
    constexpr float finest = 1.0e-7F;
    const bool cutting = cut.feed > 0.0F;
    const bool grinding = grit.active();
    const Tool_reach reach = reached(met, path, 1.0F, at);
    const material_strands scoring = grit.scored();
    const float groove = grinding ? metal::abs(scoring.depth) * reach.sinking.value : 0.0F;
    const Dual<2> load = loaded(reach.plane.above, metal::max(groove, finest)) * path.weight;
    const Scratched_face grooves = grinding ? scratched(path, film, load, reach.sinking) : Scratched_face{};
    const float grooved = 1.0F - grooves.untouched.value;
    const float swept = cutting || !grinding ? 1.0F : metal::saturate(removal / metal::max(groove, finest));
    const float bared = depth() > 0.0F ? positive_share(reach.plane.above - film).value * swept : 0.0F;
    const float crossing = scoring.effaced * metal::min(safe_div(groove, met.relief.depth), 1.0F);
    const Dual<2> crest = met.relief.crest - reach.planed;
    const bool ruled = path.ruled();
    const Dual<2> standing = reach.face() - crest;
    const Dual<2> kept = standing * (1.0F - crossing * (1.0F - grooves.untouched)) + hidden(standing, crossing * crossing * grooved * grooves.untouched.value);
    return {
        .relief = left(met,
            reach,
            crest + kept + path.gathered(grooves.relief, at) + reach.burr,
            ruled ? depth() - path.level.value : metal::max(ridge(), groove),
            ruled               ? path.breadth
            : ridge() >= groove ? cut.feed
                                : scoring.width),
        .pressed = load * share,
        .area = load.value * share * metal::max(swept, grooved),
        .grooved = grooved,
        .intact = 1.0F - share * (1.0F - (1.0F - bared) * grooves.intact)
    };
}

[[gnu::always_inline]] inline auto material_tool_marks::over(const Tool_contact met, const Surface_location at, const uint seed, const float film, const Pattern_period period) const -> Worked_face {
    return over(met, path(at, seed, period), at, film);
}

MEANING("Face a list of tools leaves, each cutting through the marks before it, all of them led round by the same turn") [[gnu::always_inline]] static inline auto worked_by(
    const material_tool_marks_rows tools, const Tool_contact met, const Surface_location at, const uint seed, const float turn = 0.0F, const Pattern_period period = {}) -> Worked_relief {
    return fold(Steps<field_rows_limit>(tools.count), met.relief, [&](const uint index, const Worked_relief before) -> Worked_relief {
        const material_tool_marks stated = tools.first[index];
        const auto led = with<&material_tool_marks::lay>(stated, with<&material_lay::direction>(stated.lay, stated.lay.direction + turn));
        return stated.share > 0.0F ? led.over(with<&Tool_contact::relief>(met, before), at, branch(seed, index), 0.0F, period).relief : before;
    });
}

#endif
