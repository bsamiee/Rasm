#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/materials/aggregates/marks.h"
#include "graphics/materials/fibers/strands.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/paths.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/section.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#include "graphics/shading/surfaces/sheets.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_scratch_grades = 4, material_cutter_teeth = 32 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(relief) material_waviness {
    float amplitude PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Rise of a wave above the flat sheet") USUAL(0.0F, 0.0005F);
    float wavelength PARAMETER(parameter_unit_meter, 0.0001F, 10.0F, "Distance between waves across the lay") USUAL(0.001F, 0.5F);
    float stretch PARAMETER(parameter_unit_one, 0.01F, 100.0F, "Length of a wave along the lay over its width");
#ifdef __METAL_VERSION__
    MEANING("Its rise there, for a lay in that direction") auto operator()(const Surface_location& at, const float direction, const uint32_t field) const -> Dual<2>;
#endif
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
    MEANING("Height its edge leaves beside the middle of a cut, round to the slope of the flanks and straight from there") auto edge(const Dual<2> side) const -> Dual<2> {
        const float past = metal::max(metal::abs(side.value) - 0.5F * flat, 0.0F);
        const float limit = tip();
        const float round = metal::min(past, limit);
        const float sine = safe_div(round, nose);
        const float upright = metal::sqrt(metal::max(1.0F - sine * sine, FLT_EPSILON));
        const bool nosed = past > 0.0F && past < limit;
        const float steep = nosed ? sine / upright : past > 0.0F ? flank : 0.0F;
        return side.mapped(round * sine / (1.0F + upright) + flank * (past - round), metal::copysign(steep, side.value), nosed ? 1.0F / (nose * upright * upright * upright) : 0.0F);
    }

    MEANING("Half its width at a depth") auto opened(const Dual<2> depth) const -> Dual<2> {
        const float sunk = metal::max(depth.value, 0.0F);
        const float upright = metal::rsqrt(1.0F + flank * flank);
        const float limit = tip();
        const float round = limit * flank * upright / (1.0F + upright);
        const bool nosed = sunk < round;
        const float past = nosed ? metal::sqrt(sunk * (2.0F * nose - sunk)) : limit + (sunk - round) / flank;
        return depth.mapped(0.5F * flat + past, nosed ? safe_div(nose - sunk, past) : 1.0F / flank);
    }

    auto ridge() const -> float { return edge(0.5F * feed).value + (stroke > 0.0F ? lift : 0.0F); }

    struct Marks {
        Dual<2> height MEANING("Meters above the deepest cut");
        Dual<2> burr;
    };

    auto marks(const struct Tool_path& path, const Dual<2> stock) const -> Marks;

private:
    MEANING("Way out from the middle at which its nose is as steep as its flanks") auto tip() const -> float { return nose * flank * metal::rsqrt(1.0F + flank * flank); }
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

    MEANING("Meters across a grain that passes the mesh") auto grain() const -> float { return mesh > 0.0F ? 0.0427F * metal::powr(mesh, -1.222F) : 0.0F; }

    auto scored() const -> material_strands {
        const float2 stated = mesh > 0.0F ? grain() * float2(bite) * float2(1.0F, -1.0F) : float2(grooves.width, grooves.depth);
        return with<&material_strands::width, &material_strands::depth>(grooves, stated.x, stated.y);
    }

    auto pressed(const struct Tool_path& path) const -> Dual<2>;

    auto landed(const struct Tool_path& path) const -> Dual<2>;

    MEANING("How far its grooves keep to one direction, 0 for a tool that leaves none, as water, acid and a hand") auto alignment() const -> float {
        const float axial = grooves.length > 0.0F ? sinc(grooves.orientation_spread * M_1_PI_F) : 0.0F;
        return metal::saturate(axial * axial);
    }

private:
    auto strips(const Strand_guide& guide) const -> Dual<2>;
#endif
} material_scratch_pattern;

typedef struct SUBJECT(relief) material_lay {
    field_stroke path MEANING("Drawing the tool follows ahead of every other way, laid over the whole work even where each board or block has a frame of its own. Its strokes are cut in the order "
                              "they are drawn, each as wide as it says, or all as wide as the tool where none does. One that states what it encloses is cleared inside");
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
#ifdef __METAL_VERSION__
    MEANING("The place of the first turn of a roll that a place of a later one repeats") auto rolled(const Surface_location at) const -> Surface_location;
#endif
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
    struct Reach;

    struct Scratches {
        Dual<2> relief;
        Dual<2> untouched = 1.0F;
        float intact = 1.0F;
        float width = 0.0F;
    };

    auto depth() const -> float { return removal > 0.0F ? removal : ridge(); }

    auto ridge() const -> float { return cut.feed > 0.0F ? cut.ridge() + cut.runout : 0.0F; }

    MEANING("What is drawn as wide as this tool takes it, felt so far beside its edge") auto drawn(const Surface_location at, const float beside) const -> struct Drawn_stroke;

    auto along(const struct Drawn_stroke& way, const Surface_location at, const uint32_t field) const -> struct Tool_path;

    MEANING("Way of the tool over the frame its work lies in, which closes on a tile of its own, or along a drawing, which lies over the whole work") auto path(
        const Surface_state& held, const Surface_location& ground, const uint32_t field) const -> struct Tool_path;

    auto reached(const struct Tool_contact& met, const struct Tool_path& path, const Dual<2>& load, const Surface_location& at) const -> Reach;

    auto left(const struct Tool_contact& met, const struct Tool_path& path, const Reach& reach, const Dual<2> face, const float groove = 0.0F, const float width = 0.0F) const -> struct Worked_relief;

    auto scratched(const struct Tool_path& path, const material_strands& stated, const float film, const Dual<2> contact, const Dual<2> sinking) const -> Scratches;

    auto over(const struct Tool_contact& met, const struct Tool_path& path, const Surface_location& at, const float film = 0.0F) const -> struct Worked_face;

    MEANING("Steps its cuts, lanes or spots come round at. A set of cuts alone steps across the lay, in a frame a quarter turn from it") auto steps() const -> shading_pattern_steps;

private:
    auto yielded(const Dual<2> matter) const -> Dual<2>;
#endif
} material_tool_marks;

ROWS(material_tool_marks);

typedef struct SUBJECT(age) material_abrasive {
    material_tool_marks tool MEANING("Stone, pad, brush, blast, water, acid, foot or wheel. Water and acid state no grit and bare each mineral as it broke");
    float tearing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the borders between grains it tears open, half as deep as its grit is wide") USUAL(0.0F, 0.3F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the broken skin in its scratches, a mirror staying between scratches too shallow to scatter light") USUAL(0.3F, 0.7F);
    float whitening PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Depth of a mark whose crushed floor scatters as much light again as the sound matter, 0 for one that crushes none")
        USUAL(0.00001F, 0.0005F);
} material_abrasive;

ROWS(material_abrasive);

typedef struct ROLE(wear, 0.5F) SUBJECT(age) material_abrasion {
    material_loss_sizes sizes MEANING("Areas of concentrated wear, as under feet or rain. A tool with a uniform load states none");
    material_abrasive_rows passes MEANING("Grinding stones, pads, brushes, blasts, acid, feet and wheels in the order they met the face");
    float load PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Share of every pass this place took, as a stroke, a picture or a path of traffic drives it") USUAL(0.0F, 2.0F);
    float years PARAMETER(
        parameter_unit_year, 0.0F, 100000.0F, "Years it went on for, each taking the depths of the passes and none before the face was laid, so a repair stays sharp. 0 for work done once")
        USUAL(0.0F, 200.0F);
    uint32_t seed SEED("Draw of the load, the scratches and the torn borders");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share reached by a broken pass, 0 for continuous contact");
#ifdef __METAL_VERSION__

private:
    auto met(const Surface_state& held) const -> struct Tool_contact;

    template <bool Finish>
    auto worked(const Surface_state& held, const struct Tool_contact& met) const -> struct Abraded;

public:
#endif
    MARKS
} material_abrasion;

static_assert(sizeof(material_abrasion) == 56U && alignof(material_abrasion) == 8U);

typedef struct ROLE(wear, 0.1F) SUBJECT(age) material_scratches {
    material_strands strokes;
    material_lay lay MEANING("Way the strokes run over the face");
    packed_float3 splinters COLOR("Color of crushed matter left in a stroke, linear Rec.709");
    float filling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the stroke that matter fills");
    float reference PARAMETER(
        parameter_unit_one, 0.0F, 1.0F, "Hardness of the matter their depth is stated for, Mohs over 10, softer matter scored deeper and harder less, 0 for strokes alike in everything")
        USUAL(0.0F, 0.7F);
#ifdef __METAL_VERSION__

private:
    [[gnu::always_inline]] auto cut(const Surface_state& held) const -> struct Strand_sample;

public:
#endif
    MARKS
} material_scratches;

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Tool_path {
    Strand_guide guide;
    Strand_guide trailing MEANING("Way of the trailing edge where a cutter crosses back over its cuts, the same for any other tool") = guide;
    Dual<2> level = 0.0F;
    uint key = 0U;
    int2 cuts MEANING("Cuts of either set that differ before the tile comes round, 0 where they never do") = 0;
    float last MEANING("Number of the last cut toward the edge of what is drawn") = INFINITY;
    float breadth MEANING("Meters across what is drawn there") = 0.0F;
    float steepness MEANING("Height of the marks over that of the edge, below 1 for a line drawn wider than it is") = 1.0F;
    Dual<2> weight MEANING("Share of its load the tool rests on this place, easing off toward the end of a stroke") = 1.0F;
    float turned MEANING("Radians the marks here are turned from their mean direction") = 0.0F;
    float fan MEANING("Farthest marks of one spot or lane turn from it") = 0.0F;
    float seen MEANING("Share of a spot or lane a pixel tells from the next") = 1.0F;

    auto ruled() const -> bool { return metal::isfinite(last); }

    auto gathered(const Dual<2> marks, const Surface_location& at) const -> Dual<2> {
        const auto steps = at.plane_jacobian();
        const auto averaged = [&] {
            const metal::float2x2 back = inverted(steps);
            const metal::float2x2 own = metal::transpose(back) * marks.slope_covariance * back;
            const float mean = 0.5F * (own[0].x + own[1].y);
            const float2 leaning(0.5F * (own[0].x - own[1].y), own[0].y);
            const float kept = metal::mix(sinc(2.0F * M_1_PI_F * fan), 1.0F, seen * seen);
            const float2 mixed = kept * (rotation(-2.0F * turned * (1.0F - seen * seen)) * leaning);
            const metal::float2x2 joined(float2(mean + mixed.x, mixed.y), float2(mixed.y, mean - mixed.x));
            return with<&Dual<2>::slope_covariance>(marks, metal::transpose(steps) * joined * steps);
        };
        return seen < 1.0F && metal::abs(metal::determinant(steps)) > FLT_MIN ? averaged() : marks;
    }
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

    static auto found(const Surface_state& held) -> Worked_relief { return {-held.recess, 0.0F, held.recess_extent.x, held.recess_extent.y}; }

    [[gnu::always_inline]] auto left(const Surface_state& held) const -> Surface_state {
        return held.with<&Surface_state::recess, &Surface_state::recess_extent>(crest - height, float2(depth, breadth));
    }

    MEANING("A surface with marks of that depth and breadth sunk into its face, or matter raised on it") [[gnu::always_inline]] static auto sunk(
        const Surface_state& held, const Dual<2> rise, const float deep, const float wide) -> Surface_state {
        const Worked_relief met = found(held);
        return met.marked(met.height + rise, 0.0F, 0.0F, deep, wide).left(held).raised(rise);
    }

    auto standing(const float span) const -> Dual<2> { return (height - crest) * (1.0F - followed(span)); }

    auto planed(const float span, const Dual<2> cut) const -> Planed_relief {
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

    auto marked(const Dual<2>& next, const Dual<2> lowered, const Dual<2> raised, const float deep, const float wide) const -> Worked_relief {
        const float left = metal::max(depth - lowered.value, 0.0F);
        return {next, crest - lowered + raised, left + deep, safe_div(breadth * left + wide * deep, left + deep, breadth)};
    }

private:
    auto followed(const float span) const -> float {
        constexpr float widest = 16.0F;
        const float ratio = metal::min(safe_div(span, breadth, widest), widest);
        return span > 0.0F ? metal::exp2(-ratio * ratio * (ratio * ratio)) : 1.0F;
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
    Dual<2> rind MEANING("Meters of that matter before the tool meets another") = INFINITY;
    Dual<2> core MEANING("Mohs over 10 of the one it meets there") = hardness;

    Tool_contact(const Worked_relief met = {})
        : relief(met) {}

    MEANING("Over what a rind left of itself, or on the body it covered") [[gnu::always_inline]] auto clad(const Surface_state& held) const -> Tool_contact {
        const Dual<2> left = held.rind.left(held.taken.field());
        const bool kept = left.value > 0.0F;
        const Dual<2> outer = (kept ? held.rind.hardness : held.rind.core).field();
        return held.rind.stated() && held.surface.coat.a < 0.5F
                   ? with<&Tool_contact::hardness, &Tool_contact::body, &Tool_contact::rind, &Tool_contact::core>(*this, outer, outer, kept ? left : Dual<2>(INFINITY), held.rind.core.field())
                   : *this;
    }

    [[gnu::always_inline]] auto whole(const Surface_state& held) const -> Tool_contact {
        const Dual<2> even = bulk(held);
        return with<&Tool_contact::hardness, &Tool_contact::body>(*this, even, even).clad(held);
    }

    MEANING("As a later tool meets it, once so much more was taken") [[gnu::always_inline]] auto after(const Worked_relief met, const Dual<2> taken) const -> Tool_contact {
        const Dual<2> left = rind - taken;
        const auto deeper = with<&Tool_contact::relief>(*this, met);
        const auto lessened = [&]() __attribute__((always_inline)) {
            const bool kept = left.value > 0.0F;
            return with<&Tool_contact::hardness, &Tool_contact::body, &Tool_contact::rind>(deeper, kept ? hardness : core, kept ? body : core, kept ? left : Dual<2>(INFINITY));
        };
        return metal::isfinite(rind.value) ? lessened() : deeper;
    }

    [[gnu::always_inline]] auto grained(const Surface_state& held) const -> Tool_contact {
        const Dual<2> even = bulk(held);
        const float bare = 1.0F - held.surface.coat.a;
        const bool shown = bare > 0.5F;
        const float wide = shown ? held.constituent_breadth : INFINITY;
        const auto parted = with<&Tool_contact::hardness, &Tool_contact::body, &Tool_contact::edge, &Tool_contact::breadth, &Tool_contact::distinct>(
            *this, mix(even, held.hardness, bare), even, shown ? held.constituent_edge : Dual<2>(-FLT_MAX), wide, wide > held.site.footprint());
        return parted.clad(held);
    }

    auto bordered(const float reach) const -> Dual<2> {
        const float width = breadth / reach;
        const auto near = [&] {
            const Dual<2> inward = max(-edge, 0.0F);
            const auto across = [&] {
                const Dual<2> depth = min(inward, breadth);
                return (exp(-depth / reach) + exp((depth - breadth) / reach)) / (1.0F + metal::exp(-width));
            };
            return breadth < FLT_MAX ? across() : exp(-inward / reach);
        };
        return reach <= 0.0F || (distinct && edge.value == -FLT_MAX) ? Dual<2>() : distinct ? near() : Dual<2>(safe_div(2.0F * metal::precise::tanh(0.5F * width), width, 1.0F));
    }

private:
    static auto bulk(const Surface_state& held) -> Dual<2> { return held.body_hardness > 0.0F ? Dual<2>(held.body_hardness) : held.hardness.without_unresolved_variance(); }
};

struct material_tool_marks::Reach {
    Planed_relief plane;
    Dual<2> penetration MEANING("Depth the pressure can remove on the share it reaches");
    Dual<2> burr;
    Dual<2> proud MEANING("Meters that stand over the line of the face, which a tool that only rubs leaves");
    Dual<2> planed MEANING("Meters the highest places came down with the tool, 0 beside a drawn line, which leaves them standing");
    float dished MEANING("Meters it sank into the matter here beyond where it came down, or short of it");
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

struct Abraded {
    Worked_relief relief MEANING("Face the tools leave, without the scratches that can be told apart"){};
    Dual<2> loss MEANING("Meters taken from this matter");
    float coverage MEANING("Share of the face the tools took it from, 1 where they reached all of it, however little went") = 0.0F;
    float renewed MEANING("Share of the face whose finish is now that of the tools") = 0.0F;
    float scattered MEANING("Share whose highlight broken skin spreads") = 0.0F;
    float crushed MEANING("Light the crushed skin scatters over that of the sound matter") = 0.0F;
    float roughness MEANING("Roughness of the broken skin") = 0.5F;
    float scratch MEANING("Meters the deepest scratches left standing reach down") = 0.0F;
    uint scratcher MEANING("Place in the list of the tool that cut them") = 0U;
    float2 splinter MEANING("Width in meters of the splinters torn at a border, and the share of the borders that lost them") = 0.0F;

    [[gnu::always_inline]] auto finished(const shading_surface_properties& surface, const material_tool_marks::Scratches cut = {}, const Surface_location at = {}) const -> shading_surface_properties {
        return by_reference([&]() __attribute__((always_inline)) -> shading_surface_properties {
            constexpr float mirrorless = 0.99F;
            const auto worked = [&]() __attribute__((always_inline)) {
                const Dual<2> tilted = metric_relief(at, cut.relief);
                const float unseen = tilted.slope_variance();
                const float crossed = (1.0F - cut.untouched.value) * safe_div(unseen, unseen + metal::length_squared(tilted.slope));
                const float matte = metal::saturate(scattered / renewed);
                const float mirror = 1.0F - matte;
                const float broad = 1.0F - mirror * (1.0F - crossed);
                const float core = metal::min(surface.roughness, roughness);
                const float skin_variance = roughness_variance(roughness);
                const float lobe = variance_roughness(safe_div(matte * skin_variance + mirror * crossed * roughness_variance(core), broad, skin_variance));
                const float pale = crushed / renewed;
                const float bare = 1.0F - surface.coat.a;
                const bool flashing = surface.haze.a * surface.haze_within > 0.0F;
                const bool dull = flashing || broad > mirrorless;
                const auto scratched = [&](const float4 color) { return float4(metal::mix(color.rgb, reflectance_scaled(color.rgb, float3(1.0F), float3(1.0F + pale)), bare), color.a); };
                const auto skin = with<&shading_surface_properties::base,
                    &shading_surface_properties::subsurface,
                    &shading_surface_properties::subsurface_radius,
                    &shading_surface_properties::roughness,
                    &shading_surface_properties::anisotropy,
                    &shading_surface_properties::haze,
                    &shading_surface_properties::haze_roughness,
                    &shading_surface_properties::haze_anisotropy,
                    &shading_surface_properties::coat_roughness,
                    &shading_surface_properties::coat_anisotropy>(surface,
                    scratched(surface.base),
                    scratched(surface.subsurface),
                    surface.subsurface_radius / float4(float3(1.0F + pale * bare), 1.0F),
                    metal::mix(surface.roughness, dull ? lobe : core, bare),
                    surface.anisotropy * (1.0F - bare),
                    metal::mix(surface.haze, float4(float3(1.0F), dull ? 0.0F : broad), flashing ? 0.0F : bare),
                    metal::mix(surface.haze_roughness, lobe, flashing ? 0.0F : bare),
                    surface.haze_anisotropy * (flashing ? 1.0F : 1.0F - bare),
                    mixed_roughness(metal::min(surface.coat_roughness, roughness), roughness, matte),
                    float2(0.0F));
                const auto grooved = [&]() __attribute__((always_inline)) {
                    const auto body = widened(skin, tilted.slope_covariance * (1.0F / broad));
                    const auto coat = widened(skin, tilted.slope_covariance);
                    const auto met = dull ? body : skin;
                    return with<&shading_surface_properties::roughness,
                        &shading_surface_properties::anisotropy,
                        &shading_surface_properties::coat_roughness,
                        &shading_surface_properties::coat_anisotropy>(body, met.roughness, met.anisotropy, coat.coat_roughness, coat.coat_anisotropy);
                };
                return phase_mixed(surface, unseen * broad > 0.0F ? grooved() : skin, metal::min(renewed, 1.0F));
            };
            return renewed > 0.0F ? worked() : surface;
        });
    }

    MEANING("The same finish over as much of what is being formed as lies there") [[gnu::always_inline]] auto seen(const Local_loss taken) const -> Abraded {
        const float part = safe_div(taken.over(renewed), renewed, 1.0F);
        return with<&Abraded::renewed, &Abraded::scattered, &Abraded::crushed>(*this, renewed * part, scattered * part, crushed * part);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RELIEF]

inline auto material_waviness::operator()(const Surface_location& at, const float direction, const uint field) const -> Dual<2> {
    return amplitude > 0.0F ? undulation(lay_axes(direction, 1.0F) * at, wavelength * float3(stretch, 1.0F, 1.0F), field) * (amplitude / noise_reach) : Dual<2>();
}

// --- [CONTACT]

MEANING("Line a face was laid or last planed to, which a chip or a dent leaves alone") static inline auto face_line(const Surface_state& held) -> Dual<2> {
    return (metal::isfinite(held.bed.value) ? held.bed.without_unresolved_variance() : Dual<2>()) - held.leveled.field();
}

MEANING("Frame a face is worked in, that of its board or block where one is laid") static inline auto worked_frame(const Surface_state& held) -> Surface_location {
    return held.unit.own.element != 0U ? held.unit.within : held.site;
}

MEANING("Surface as an event met it, from the one that is left without what it took. What earlier events took from it stays counted") [[gnu::always_inline]] static inline auto restored(
    const Surface_state& held, const Dual<2> taken) -> Surface_state {
    return held.with<&Surface_state::height, &Surface_state::coat, &Surface_state::taken>(
        filled_up(held.height, taken, 1.0F - held.surface.coat.a), filled_up(held.coat, taken, 1.0F), held.taken.field() - taken);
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

static inline auto loaded(const Dual<2> above, const float reach) -> Dual<2> {
    const Dual<2> load = saturate((positive_part(above + reach) - positive_part(above)) * (1.0F / reach)).without_unresolved_variance();
    const float part = load.value * (1.0F - load.value);
    return with<&Dual<2>::variance>(load, part * safe_div(above.variance, above.variance + part * reach * reach));
}

// --- [PATHS]

inline auto material_lay::rolled(const Surface_location at) const -> Surface_location {
    const float3 heading(bearing(direction), 0.0F);
    const float turns = repeat > 0.0F ? metal::floor(metal::dot(at.point, heading) / repeat) : 0.0F;
    return at.shifted(-heading * (turns * repeat));
}

inline auto material_tool_marks::steps() const -> shading_pattern_steps {
    const float set = cut.feed * float(metal::max(cut.teeth, 1U));
    const bool swept = lay.sweep > 0.0F;
    const auto crossed = [&]() -> shading_pattern_steps {
        const float2 half_angle = bearing(0.5F * cut.crossing);
        const float2 side = 0.5F * set / half_angle.yx;
        return {side, float2(-side.x, side.y), lay.direction};
    };
    const auto ruled = [&] {
        const bool paired = swept ? set > 0.0F : set * cut.stroke > 0.0F;
        const float2 pitch = swept ? float2(set, lay.pitch) : float2(cut.stroke, cut.feed);
        return !swept && set * cut.crossing > 0.0F ? crossed() : paired ? grid_steps(pitch, lay.direction) : grid_steps(float2(swept ? lay.pitch : set, 0.0F), lay.direction + M_PI_2_F);
    };
    return share <= 0.0F ? shading_pattern_steps{} : lay.path.waypoints.count > 0U ? grid_steps(float2(lay.path.period)) : lay.spot > 0.0F ? grid_steps(float2(lay.pitch)) : ruled();
}

[[gnu::always_inline]] inline auto material_tool_marks::drawn(const Surface_location at, const float beside) const -> Drawn_stroke {
    return by_reference([&]() __attribute__((always_inline)) -> Drawn_stroke {
        const auto taken = [&](const Dual<2> load) { return cut.feed > 0.0F ? cut.opened(load * depth()) : Dual<2>(0.5F * grit.pad); };
        const Path_tree tree = lay.path.tree();
        const Drawn_stroke seen = lay.path.drawn(tree, at, beside + taken(1.0F).value);
        const bool bare = lay.path.enclosed == 0U && lay.path.width * tree.widest() <= 0.0F && seen.seen.place.found();
        const Dual<2> own = bare ? taken(1.0F - lay.easing * (1.0F - seen.pressure)) : seen.breadth;
        return bare ? with<&Drawn_stroke::edge, &Drawn_stroke::breadth>(seen, seen.edge - own, own) : seen;
    });
}

MEANING("Way of a tool inside what is drawn. A line under a pixel wide is cut a pixel wide and as much shallower, its volume kept and the slope that hides stated. The cut runs out where the body "
        "turns away from the side it was drawn on") [[gnu::always_inline]] inline auto
material_tool_marks::along(const Drawn_stroke& way, const Surface_location at, const uint field) const -> Tool_path {
    return by_reference([&]() __attribute__((always_inline)) -> Tool_path {
        const uint key = branch(field, way.line.contour);
        const float deepest = depth();
        const float pixel = at.footprint();
        const bool lined = metal::isfinite(way.breadth.value);
        const float across = 2.0F * (lined ? way.breadth.value : metal::max(-way.edge.value, 0.0F));
        const Dual<2> load = 1.0F - lay.easing * (1.0F - way.pressure);
        const auto edged = [&]() __attribute__((always_inline)) -> Tool_path {
            const float thin = lined ? metal::saturate(safe_div(way.breadth.value, pixel, 1.0F)) : 1.0F;
            const float steepness = thin * way.upright;
            const Dual<2> full = load * deepest;
            const Dual<2> sink = lined ? min(full, cut.edge(way.breadth)) : full;
            const Dual<2> opened = cut.opened(sink);
            const Dual<2> past = lined ? way.edge + way.breadth - max(way.breadth, pixel) : way.edge;
            const float steep = lined ? way.upright * safe_div(sink.value, way.breadth.value) : 0.0F;
            const Strand_guide guide{way.along, past * (past.value < 0.0F ? thin : 1.0F) + opened + 0.5F * cut.feed, false};
            return {
                .guide = guide,
                .level = deepest - sink * steepness + unresolved_slopes(way.edge, steep * steep * thin * (1.0F - thin * thin * thin)),
                .key = key,
                .last = 0.0F,
                .breadth = metal::max(across, 2.0F * opened.value),
                .steepness = steepness,
                .weight = steepness
            };
        };
        const auto rubbed = [&]() __attribute__((always_inline)) -> Tool_path {
            const float ease = grit.lap * (lined ? way.breadth.value : grit.pad);
            const Dual<2> rest = load * shape_coverage(way.edge + 0.5F * ease, ease) * way.upright;
            const Strand_guide guide{way.along, way.edge, false};
            return {.guide = guide, .level = deepest * (1.0F - rest), .key = key, .last = 0.0F, .breadth = across, .weight = rest};
        };
        return cut.feed > 0.0F ? edged() : rubbed();
    });
}

[[gnu::always_inline]] inline auto material_tool_marks::path(const Surface_state& held, const Surface_location& ground, const uint field) const -> Tool_path {
    const bool following = lay.path.waypoints.count > 0U;
    const bool tilted = lay.tilt > 0.0F && (lay.spot > 0.0F ? lay.pitch > 0.0F : lay.sweep > 0.0F);
    const bool marked = cut.feed > 0.0F || grit.active() || grit.pad * grit.unevenness > 0.0F;
    const Surface_location at = following ? held.site : ground;
    const Pattern_period tile = held.period;
    const auto taken = [&]() __attribute__((always_inline)) -> Tool_path {
        const Pattern_period period = tile.on(at);
        const float seen = lay.pitch > 0.0F ? frequency_clamp(at.footprint() / lay.pitch) : 1.0F;
        const auto leaning = [&](const Surface_location& own, const uint key) -> Dual<2> {
            const float4 draw = unit_draws(key, field, 0U, 1U);
            const auto leant = [&] { return plane_axis(own, bearing(math_tau * draw.x)) * (lay.tilt * metal::sqrt(draw.y) * seen) + at.unresolved_slopes(0.5F * lay.tilt * lay.tilt, seen); };
            return lay.tilt > 0.0F ? leant() : Dual<2>();
        };
        const auto beside = [](const Surface_location& from, const float2 middle) { return from.shifted(-float3(middle, 0.0F)); };
        const auto spotted = [&]() __attribute__((always_inline)) -> Tool_path {
            struct Spot {
                float2 cell;
                float weight = 0.0F;
            };

            constexpr float easing = 0.6F;
            constexpr uint overlap = 3U;
            constexpr uint widest = 2U * (overlap + 1U) + 1U;
            const Lattice_repeat repeat = Lattice_repeat::fitted(period, float2(lay.pitch));
            const float least = metal::min(repeat.pitch.x, repeat.pitch.y);
            const float2 origin = metal::floor((at.point.xy - lay.center) / repeat.pitch);
            const float radius = metal::min(lay.spot, float(overlap) * least);
            const uint side = 2U * Steps<overlap + 1U>(metal::ceil(radius / least + lay.wander)).count + 1U;
            const auto key = [&](const float2 cell) { return pcg(uint3(as_type<uint2>(int2(repeat.wrapped(cell))), field)); };
            const auto middle = [&](const float2 cell) {
                return lay.center + repeat.pitch * (cell + 0.5F + (lay.wander > 0.0F ? lay.wander * (2.0F * unit_draws(key(cell)).yz - 1.0F) : float2(0.0F)));
            };
            const Spot top = fold(
                Steps<widest * widest>(side * side),
                Spot{origin},
                [&](const uint index, const Spot best) -> Spot {
                    const float2 cell = origin + float(side / 2U) - float2(index % side, index / side);
                    const float apart = metal::distance(at.point.xy, middle(cell)) / radius;
                    const float bearing_down = apart < 1.0F ? (lay.turn > 0.0F ? (1.0F - metal::smoothstep(easing, 1.0F, apart)) * unit_draws(key(cell).x, field, 0U, 3U).x : 1.0F) : 0.0F;
                    return bearing_down > best.weight ? Spot{cell, bearing_down} : best;
                },
                [&](const Spot best) { return lay.turn > 0.0F || best.weight <= 0.0F; });
            const float2 center = middle(top.cell);
            const uint own = key(top.cell).x;
            const Strand_guide turning = round_guide(at, center);
            const Dual<2> level = leaning(beside(at, center), own);
            const auto stroked = [&]() __attribute__((always_inline)) -> Tool_path {
                constexpr float mean_weight = 0.9F;
                const float2 draw = 2.0F * unit_draws(own, field, 0U, 2U).xy - 1.0F;
                const Strand_guide straight = straight_guide(beside(at, center), lay.direction + lay.turn * draw.x);
                const Strand_guide stroke = straight.steered(squared(straight.along) * (-0.5F * safe_div(draw.y, lay.sweep)));
                const Dual<2> weight = mix(Dual<2>(mean_weight), 1.0F - smoothstep(easing, 1.0F, turning.across / radius), Dual<2>(seen));
                return {.guide = stroke, .level = level, .key = own, .weight = weight, .turned = lay.turn * draw.x, .fan = lay.turn, .seen = seen};
            };
            return lay.turn > 0.0F ? stroked() : Tool_path{.guide = turning, .level = level, .key = own, .fan = M_PI_2_F, .seen = seen};
        };
        const auto turned = [&]() __attribute__((always_inline)) -> Tool_path { return {.guide = round_guide(at, lay.center), .key = field}; };
        const auto led = [&]() __attribute__((always_inline)) -> Tool_path {
            const shading_pattern_steps stated = steps();
            const Repeating_lattice frame = repeating(stated, period);
            const int2 count(frame.columns(), frame.rows());
            const metal::float2x2 axes = metal::transpose(frame.stated);
            const metal::float2x2 ahead = stated.angle == lay.direction ? axes : metal::float2x2(-axes[1], axes[0]);
            const Strand_guide feed = straight_guide(at, ahead, period);
            const bool stroked = lay.sweep <= 0.0F && stated.up.x == 0.0F && stated.up.y > 0.0F;
            const int2 cuts = stroked ? count.yy : int(metal::max(cut.teeth, 1U)) * (stated.up.x < 0.0F ? count : count.xx);
            const auto laned = [&]() __attribute__((always_inline)) -> Tool_path {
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
            return lay.sweep > 0.0F ? laned() : Tool_path{.guide = feed, .key = field, .cuts = cuts};
        };
        const Tool_path way = following ? along(drawn(at, 2.0F * cut.burr_width + at.footprint()), at, field) : lay.spot > 0.0F ? (lay.pitch > 0.0F ? spotted() : turned()) : led();
        const Dual<2> stray = lay.waver(at, lay.direction, branch(way.key, 2U));
        const Tool_path strayed = with<&Tool_path::guide, &Tool_path::trailing>(way, way.guide.steered(stray), way.trailing.steered(stray));
        return with<&Tool_path::weight>(strayed, strayed.weight * grit.landed(strayed));
    };
    return following || tilted || marked ? by_reference<true>(taken) : Tool_path{.key = field};
}

// --- [EDGES]

inline auto material_cut::marks(const Tool_path& path, const Dual<2> stock) const -> Marks {
    struct Cuts {
        Dual<2> first = INFINITY;
        Dual<2> second = INFINITY;
    };

    const uint sets = crossing > 0.0F ? 2U : 1U;
    const uint edges = metal::min(teeth, uint(material_cutter_teeth));
    const auto guide_of = [&](const uint set) __attribute__((always_inline)) -> Strand_guide {
        const auto& lead = path.guide;
        const auto turned = rotation((float(set) - 0.5F) * crossing);
        return set >= sets  ? path.trailing
               : sets == 1U ? lead
                            : with<&Strand_guide::along, &Strand_guide::across, &Strand_guide::tile>(
                                  lead, lead.along * turned[0].x + lead.across * turned[0].y, lead.along * turned[1].x + lead.across * turned[1].y, metal::transpose(turned) * lead.tile);
    };
    const bool stroking = stroke > 0.0F && !path.guide.closed;
    const bool toothing = !stroking && edges > 0U;
    const uint runs = stroking ? 2U : 1U;
    const float2 step(stroke, feed);
    const auto strokes_of = [&](const Strand_guide& guide) { return metal::float2x2(guide.tile[0] / step, guide.tile[1] / step); };
    const auto shaken = [&](const Strand_guide& guide, const Dual<2> line, const float shift) -> Dual<2> {
        const float waves = math_tau / chatter_wavelength;
        const float power = 0.125F * chatter * chatter;
        const Dual<2> phase = guide.along * (guide.closed ? math_tau * metal::round(waves * metal::abs(guide.across.value)) : waves) + line * (math_tau * shift);
        const Dual<2> seen = frequency_clamp(phase.resolved_span() / math_tau);
        const Dual<2> rippled = seen.value > 0.0F ? sin(phase) * (0.5F * chatter * seen) : Dual<2>();
        return seen.value < 1.0F ? rippled + with<&Dual<2>::variance>(unresolved_slopes(phase, power, seen.value), power * (1.0F - seen.value * seen.value)) : rippled;
    };
    const Dual<2> metres = path.guide.across.resolved_span();
    const bool walled = path.guide.across.value > (path.last + 0.5F) * feed;
    const Dual<2> visible = walled ? Dual<2>(1.0F) : frequency_clamp(2.0F * metres / feed);
    const auto machined = [&] {
        const auto closing = [&](const uint set) { return stroking ? lattice_tiling(strokes_of(guide_of(set))).laid : metal::float2x2(1.0F); };
        const metal::float2x2 first_laid = closing(0U);
        const metal::float2x2 second_laid = sets > 1U ? closing(1U) : first_laid;
        const auto cut_at = [&](const uint index) -> Dual<2> {
            const uint set = index / (3U * runs);
            const Strand_guide guide = guide_of(set);
            const float line = metal::min(metal::floor(guide.across.value / feed), path.last) + float(index / runs % 3U) - 1.0F;
            const int whole = wrapped_index(int(line), path.cuts[int(set == 1U)]);
            const uint own = as_type<uint>(whole);
            const Dual<2> side = guide.across - (line + 0.5F) * feed;
            const auto toothed = [&] {
                const auto turned = [&](const uint count) { return wrapped_index(whole, int(count)); };
                const float standing = runout > 0.0F ? runout * unit_draws(as_type<uint>(turned(edges)), set, path.key).x : 0.0F;
                return edge(side) + (standing - (interval > 0U && turned(interval) == 0 ? proud : 0.0F));
            };
            const auto stroked = [&] {
                const metal::float2x2 sides = strokes_of(guide);
                const metal::float2x2 laid = set > 0U ? second_laid : first_laid;
                const Dual<2> run = guide.along * (laid[0].x / step.x) + guide.across * (laid[1].x / step.y) + unit_draws(own, set, path.key, 1U).x;
                const float nearest = metal::floor(run.value - 0.5F) + float(index % runs);
                const int2 landed = Repeating_lattice::homeward<long>(int2(int(nearest), int(line)), int2(metal::rint(laid * sides[0])), int2(metal::rint(laid * sides[1])));
                const float4 draw = unit_draws(as_type<uint>(landed.y), as_type<uint>(landed.x), path.key, 2U + set);
                const Dual<2> place = 2.0F * (run - nearest) - 1.0F;
                const float2 beside = stray * feed * (2.0F * draw.xy - 1.0F);
                return edge(side + place * beside.y + beside.x) + squared(place) * lift + runout * draw.z;
            };
            const float lifted = set < sets ? 0.0F : (1.0F - heel) * ridge();
            const Dual<2> profile = (stroking ? stroked() : toothed()) + lifted;
            return line > path.last ? Dual<2>(INFINITY) : chatter > 0.0F ? profile + shaken(guide, line, chatter_shift) : profile;
        };
        const uint directions = sets + uint(heel > 0.0F);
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
        const Dual<2> beside = gap * safe_div(metres, sqrt(gap.slope_energy()) * burr_width, 0x1p60F);
        return beside.value < 1.0F ? shape_coverage(beside * 2.0F - 1.0F, 2.0F) * (burr * visible) : Dual<2>();
    };
    const auto faded = [&] {
        const auto averaged = [&] {
            const float room = metal::max(0.5F * (feed - flat), 0.0F);
            const float nosed = metal::min(tip(), room);
            const float sine = safe_div(nosed, nose);
            const float place = (0.5F * flat + nosed / (1.0F + metal::sqrt(metal::max(1.0F - sine * sine, 0.0F)))) / feed;
            const float crest = edge(0.5F * feed).value / feed;
            const float radius = nose / feed;
            const auto corners = [=](const uint index) {
                return index == 0U ? field_section_corner{} : index == 2U ? field_section_corner{0.5F, crest, 0.0F} : field_section_corner{index == 1U ? place : 1.0F - place, 0.0F, radius};
            };
            return drawn_section(corners, 4U).laps().whole();
        };
        const auto rowed = [&](const uint set) -> Dual<2> {
            const Strand_guide guide = guide_of(set);
            const Dual<2> place = guide.across.without_unresolved_variance() / feed - 0.5F;
            const int line = int(metal::min(metal::rint(place.value), path.last));
            const Dual<2> turn = place + float(wrapped_index(line, path.cuts[int(set == 1U)]) - line);
            const auto pulsed = [&](const uint index, const uint period) {
                const float part = 1.0F / float(period);
                const Dual<2> from = turn - float(index);
                const Dual<2> seen = period > 1U ? frequency_clamp(metres * (2.0F * part / feed)) : Dual<2>();
                const float unresolved = part * (1.0F - part) * (1.0F - seen.value * seen.value);
                return mix(Dual<2>(part), shape_coverage(abs(from - metal::rint(from.value * part) * float(period)) - 0.5F), seen) + Dual<2>(0.0F, 0.0F, metal::float2x2(0.0F), unresolved);
            };
            const auto toothed = [&] {
                return fold(Steps<material_cutter_teeth>(edges), Dual<2>(), [&](const uint index, const Dual<2> sum) {
                    return sum + pulsed(index, edges) * (runout * (unit_draws(index, set, path.key).x - 0.5F));
                });
            };
            const Dual<2> uneven = toothing && runout > 0.0F ? toothed() : Dual<2>();
            const Dual<2> rippled = chatter > 0.0F ? shaken(guide, place, chatter_shift - metal::rint(chatter_shift)) : Dual<2>();
            const Dual<2> scored = !stroking && interval > 0U && proud > 0.0F ? pulsed(0U, interval) * proud : Dual<2>();
            return (uneven + rippled) * (1.0F / float(sets)) - scored;
        };
        const Response<float> worn = averaged();
        const float deeper = sets > 1U ? Normal_excess::of(0.0F, feed * metal::sqrt(2.0F * worn.variance) + FLT_MIN).mean : 0.0F;
        const float risen = stroking ? lift : 0.0F;
        const float mean = feed * worn.level - deeper + 0.5F * runout + risen / 3.0F;
        const float variance = metal::fdim(feed * feed * worn.variance, deeper * deeper) + (toothing ? 0.0F : runout * runout / 12.0F) + 4.0F / 45.0F * risen * risen;
        const float unseen = 1.0F - visible.value * visible.value;
        const float power = worn.slope_variance * unseen;
        const float rising = safe_div(4.0F * risen, stroke);
        const Dual<2> slopes =
            unresolved_slopes(guide_of(0U).across, 0.5F * power) + unresolved_slopes(guide_of(sets - 1U).across, 0.5F * power) + unresolved_slopes(path.guide.along, rising * rising / 3.0F * unseen);
        const Dual<2> hiding = with<&Dual<2>::variance>(slopes, variance * unseen);
        const auto crowded = [&] { return sets > 1U ? rowed(0U) + rowed(1U) : rowed(0U); };
        const Dual<2> far = visible.value < 1.0F ? crowded() + mean : Dual<2>(mean);
        return found.first * visible + far * (1.0F - visible) + hiding;
    };
    return {walled ? found.first : faded(), burr > 0.0F && visible.value > 0.0F ? lip() : Dual<2>()};
}

// --- [GRIT]

inline auto material_scratch_pattern::strips(const Strand_guide& guide) const -> Dual<2> {
    const float2 normal = rotation(grooves.orientation)[1];
    return (guide.closed ? guide.across : guide.along * normal.x + guide.across * normal.y) * safe_div(1.0F, pad) + 0.5F * lap;
}

inline auto material_scratch_pattern::pressed(const Tool_path& path) const -> Dual<2> {
    constexpr float overlap = 9.0F / 35.0F;
    const auto borne = [&] {
        const float order = path.guide.closed ? 1.0F : alignment();
        const Dual<2> place = strips(path.guide);
        const float join = metal::rint(place.value);
        const Dual<2> visible = frequency_clamp(place.resolved_span());
        const auto stripped = [&] {
            const auto strip = [&](const float index) { return Dual<2>(triangular_draw(unit_draws(as_type<uint>(int(index)), path.key, 3U).x)); };
            return mix(strip(join - 1.0F), strip(join), shape_coverage(join - place, lap)) * visible;
        };
        const float unseen = (1.0F - overlap * lap) * (1.0F - visible.value * visible.value);
        const Dual<2> belt = (visible.value > 0.0F ? stripped() : Dual<2>()) + Dual<2>(0.0F, 0.0F, metal::float2x2(0.0F), unseen);
        return uneven(order < 1.0F ? belt * metal::sqrt(order) + undulation(path.guide.location(), pad, branch(path.key, 4U)) * metal::sqrt(1.0F - order) : belt, unevenness);
    };
    return pad * unevenness > 0.0F ? borne() : Dual<2>(1.0F);
}

inline auto material_scratch_pattern::landed(const Tool_path& path) const -> Dual<2> {
    const auto lifted = [&] {
        const float ease = metal::max(lap * pad, scored().width);
        const float start = unit_draws(as_type<uint>(int(metal::floor(strips(path.guide).value))), path.key, 5U).x;
        const Dual<2> run = path.guide.along / stroke + start;
        const Dual<2> visible = frequency_clamp(run.resolved_span());
        return mix(Dual<2>(metal::saturate(1.0F - ease / stroke)), smoothstep(0.0F, ease, abs(run - metal::rint(run.value)) * stroke), visible);
    };
    return stroke > 0.0F && !path.guide.closed ? lifted() : Dual<2>(1.0F);
}

inline auto material_tool_marks::scratched(const Tool_path& path, const material_strands& stated, const float film, const Dual<2> contact, const Dual<2> sinking) const -> Scratches {
    constexpr float thinnest = 1.0e-8F;
    const float wider = metal::sqrt(sinking.value);
    const material_strands scoring =
        with<&material_strands::width, &material_strands::density, &material_strands::repeat>(stated, stated.width * wider, stated.density * wider, metal::max(lay.repeat, stated.repeat));
    const float spacing = metal::max(2.0F * scoring.width_spread, 1.0F);
    const uint grades = grit.abundance > 0.0F ? grit.grades : metal::min(grit.grades, 1U);
    const Dual<2> load = contact * sinking;
    const float core = metal::rsqrt(metal::max(Strand_section::conserving * scoring.displaced, 1.0F));
    const auto metric = path.guide.metric();
    const float isotropic = 0.5F * (metal::length_squared(metric[0]) + metal::length_squared(metric[1]));
    const float pixel = metal::sqrt(metal::mix(isotropic, metal::length_squared(metric * rotation(scoring.orientation)[1]), grit.alignment()));
    const float cover = metal::max(film, thinnest);
    return fold(Steps<material_scratch_grades>(grades), Scratches{}, [&](const uint grade, const Scratches held) -> Scratches {
        const float scale = metal::exp2(-spacing * float(grade));
        const float crowding = grade > 0U ? metal::powr(grit.abundance, float(grade)) : 1.0F;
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
            scoring.density * crowding,
            pcg(uint3(scoring.seed, path.key, grade)).x);
        const Strand_sample marks = grooves.sampled(path.guide);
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
        return {
            held.relief + height * retained + unresolved_slopes(height, variance),
            held.untouched * Dual<2>(marks.clear, -marks.edge),
            grooves.depth < 0.0F ? held.intact * (1.0F - scoured()) : held.intact,
            scoring.width
        };
    });
}

// --- [PASSES]

[[gnu::always_inline]] inline auto material_tool_marks::reached(const Tool_contact& met, const Tool_path& path, const Dual<2>& load, const Surface_location& at) const -> Reach {
    return by_reference<true>([&]() __attribute__((always_inline)) -> Reach {
        constexpr float lightest = 1.0e-4F;
        constexpr float sharpest = 2.0F;
        const bool cutting = cut.feed > 0.0F;
        const bool leveling = reference <= 0.0F;
        const bool choosing = selectivity > 0.0F || grit.hardness > 0.0F;
        const Dual<2> own = choosing ? yielded(met.hardness) : Dual<2>(1.0F);
        const Dual<2> whole = choosing && !leveling ? yielded(met.body) : Dual<2>(1.0F);
        const Dual<2> bearing_down = load * grit.pressed(path) * metal::exp(metal::clamp(0.25F * bridging * met.crest, -sharpest, sharpest));
        const bool clad = choosing && !leveling && metal::isfinite(met.rind.value);
        const Dual<2> beneath = clad ? yielded(met.core) : own;
        const Dual<2> blended = leveling || !choosing ? whole : mix(own, whole, met.bordered(bridging));
        const Dual<2> given = (leveling ? load : bearing_down / yielded(reference)) * depth();
        const auto passed = [&](const Dual<2> response) {
            const Dual<2> taken = given * response;
            return clad && taken.value > met.rind.value ? met.rind + (taken - met.rind) * (beneath / response) : taken;
        };
        const Dual<2> lowered = passed(whole);
        const Dual<2> sunk = passed(blended);
        const bool through = clad && sunk.value > met.rind.value;
        const Dual<2> proud = leveling ? Dual<2>() : max((met.relief.height - met.relief.crest).without_unresolved_variance(), 0.0F);
        const Worked_relief resting = with<&Worked_relief::height>(met.relief, met.relief.height - proud);
        const Dual<2> lowest = sunk - path.level;
        const material_cut::Marks edge = cutting ? cut.marks(path, (resting.standing(bridging) + lowest) * safe_div(1.0F, path.steepness)) : material_cut::Marks{};
        return {
            .plane = resting.planed(bridging, cutting ? lowest - path.gathered(edge.height, at) * path.steepness : lowest),
            .penetration = sunk.without_unresolved_variance(),
            .burr = edge.burr * path.steepness,
            .proud = proud,
            .planed = path.ruled() ? Dual<2>() : max(lowered - ridge(), 0.0F),
            .dished = metal::abs(lowered.value - sunk.value),
            .sinking = sqrt(max(bearing_down * (through ? beneath : own), lightest))
        };
    });
}

[[gnu::always_inline]] inline auto material_tool_marks::left(const Tool_contact& met, const Tool_path& path, const Reach& reach, const Dual<2> face, const float groove, const float width) const
    -> Worked_relief {
    return by_reference([&]() __attribute__((always_inline)) -> Worked_relief {
        constexpr float finest = 1.0e-7F;
        constexpr float widest = 1.0e3F;
        const float ridged = path.ruled() ? 0.0F : ridge();
        const float deep = path.ruled() ? depth() - path.level.value : metal::max(ridged, groove);
        const float wide = path.ruled() ? path.breadth : ridged >= groove ? cut.feed : width;
        const bool dishing = reach.dished > metal::max(deep, finest);
        return met.relief.marked(
            mix(met.relief.height, face, binary_coverage(share)), reach.planed * share, 0.0F, (dishing ? reach.dished : deep) * share, dishing ? metal::min(met.breadth, widest) : wide);
    });
}

[[gnu::always_inline]] inline auto material_tool_marks::over(const Tool_contact& met, const Tool_path& path, const Surface_location& at, const float film) const -> Worked_face {
    return by_reference([&]() __attribute__((always_inline)) -> Worked_face {
        constexpr float finest = 1.0e-7F;
        constexpr float atom = 1.0e-10F;
        const bool cutting = cut.feed > 0.0F;
        const bool grinding = grit.active();
        const Reach reach = reached(met, path, 1.0F, at);
        const material_strands scoring = grinding ? grit.scored() : material_strands{};
        const float groove = grinding ? metal::abs(scoring.depth) * reach.sinking.value : 0.0F;
        const Dual<2> touched = loaded(reach.plane.above, metal::max(groove, finest));
        const Dual<2> load = touched * path.weight;
        const Scratches grooves = grinding ? scratched(path, scoring, film, load, reach.sinking) : Scratches{};
        const float grooved = 1.0F - grooves.untouched.value;
        const float weight = path.weight.value;
        const float swept = cutting || (removal <= 0.0F && !grinding) ? weight : metal::saturate(removal * weight / metal::max(groove, finest));
        const float bared = positive_share(reach.plane.above - metal::max(film, atom)).value * swept;
        const float crossing = scoring.effaced * metal::min(safe_div(groove, met.relief.depth), 1.0F);
        const Dual<2> crest = met.relief.crest - reach.planed;
        const Dual<2> standing = reach.face() - crest;
        const Dual<2> kept = standing * (1.0F - crossing * (1.0F - grooves.untouched)) + unresolved_slopes(standing, crossing * crossing * grooved * grooves.untouched.value);
        const Dual<2> face = crest + kept + (grinding ? path.gathered(grooves.relief, at) : Dual<2>());
        return {
            .relief = left(met, path, reach, face + reach.burr, groove, scoring.width),
            .pressed = load * share,
            .area = touched.value * share * metal::max(swept, weight * grooved),
            .grooved = grooved,
            .intact = 1.0F - share * (1.0F - (1.0F - bared) * grooves.intact)
        };
    });
}

MEANING("Face a list of tools leaves, each cutting through the marks before it, all of them led round by the same turn") [[gnu::always_inline]] static inline auto worked_by(
    const material_tool_marks_rows tools, const Surface_state& held, const Tool_contact& met, const Surface_location frame, const uint seed, const float turn = 0.0F) -> Worked_relief {
    return fold(Steps<field_rows_limit>(tools.count), met.relief, [&](const uint index, const Worked_relief before) -> Worked_relief {
        const material_tool_marks stated = tools.first[index];
        const auto led = with<&material_tool_marks::lay>(stated, with<&material_lay::direction>(stated.lay, stated.lay.direction + turn));
        return stated.share > 0.0F ? led.over(met.after(before, max(met.relief.height - before.height, 0.0F)), led.path(held, frame, branch(seed, index)), frame).relief : before;
    });
}

// --- [ABRASION]

template <bool Finish>
[[gnu::always_inline]] inline auto material_abrasion::worked(const Surface_state& held, const Tool_contact& met) const -> Abraded {
    return by_reference<!Finish>([&]() __attribute__((always_inline)) -> Abraded {
        struct Splintered {
            float radius;

            auto feature() const -> float { return 1.0F; }

            auto integral(const float x) const -> float4 {
                const float level = metal::saturate(x);
                const float depth = metal::min(level, radius);
                const float cut = depth / radius;
                const float past = level - depth;
                const float loss = depth * cut * (1.0F - cut / 3.0F) + past;
                const float mean = depth * depth * cut * ((4.0F - cut) / 12.0F) + past * (loss - 0.5F * past);
                const float power = depth * depth * depth * cut * ((5.0F - cut) / 60.0F) + past * (mean - 0.5F * past * (loss - past / 3.0F));
                const float full = metal::max(x - 1.0F, 0.0F);
                return float4(mean + full * loss, 2.0F * (power + full * mean), loss, x < 1.0F ? domed(cut) : 0.0F);
            }

            auto steepness(const float x) const -> float { return integral(x).z; }

            auto bend(const float x) const -> float { return x > 0.0F && x < 1.0F ? 2.0F * metal::saturate(1.0F - x / radius) / radius : 0.0F; }
        };

        constexpr float run = 6.0F;
        const auto wear = [&] {
            const Dual<2> load_here = sizes.rate(held);
            const Dual<2> places = sizes.field(held.site, seed);
            return share > 0.0F ? patches(places, saturate(share * load_here)) : load_here * uneven(places, sizes.contrast);
        };
        const Dual<2> variable = sizes.most > 0.0F ? wear() : Dual<2>(1.0F);
        const Dual<2> whole = load * variable * (years > 0.0F ? metal::min(years, held.age) : 1.0F);
        const Abraded cut = fold(Steps<field_rows_limit>(passes.count), Abraded{.relief = met.relief}, [&](const uint index, const Abraded& before) __attribute__((always_inline)) {
            const auto& pass = passes.first[index];
            const material_tool_marks tool = pass.tool;
            const auto passed = [&]() __attribute__((always_inline)) -> Abraded {
                const Tool_contact contact = met.after(before.relief, before.loss);
                const Tool_path path = tool.path(held, held.site, branch(seed, index));
                const material_tool_marks::Reach reach = tool.reached(contact, path, whole, held.site);
                const Dual<2> protruding = positive_part(reach.plane.above).without_unresolved_variance();
                const bool rubbing = tool.reference > 0.0F && tool.cut.feed <= 0.0F && !path.ruled();
                const Dual<2> gone = rubbing ? min(protruding, reach.penetration * reach.plane.reached) : protruding;
                const Dual<2> taken = gone * tool.share;
                const float touched = tool.share * reach.plane.reached;
                const float2 torn(metal::max(before.splinter.x - taken.value, 0.0F), before.splinter.y);
                const float2 tearing(0.5F * tool.grit.grain(), pass.tearing);
                const Abraded next{
                    .relief = tool.left(contact, path, reach, reach.face() + reach.burr),
                    .loss = before.loss + taken,
                    .coverage = metal::mix(before.coverage, 1.0F, touched),
                    .splinter = tearing.y > 0.0F && tearing.x >= torn.x ? tearing : torn
                };
                if constexpr (Finish) {
                    constexpr float dissolved = 1.0e-5F;
                    constexpr float finer_relief = 7.15e-5F;
                    constexpr float phase = 1.6156e7F;
                    const float depth = safe_div(gone.value, reach.plane.reached);
                    const float scoring = -tool.grit.scored().depth;
                    const bool gritty = tool.grit.mesh > 0.0F || scoring > 0.0F;
                    const float scratched = gritty ? scoring * reach.sinking.value : dissolved;
                    const float kept = metal::saturate(1.0F - safe_div(depth, before.scratch, INFINITY));
                    const float made = touched * (1.0F - kept * kept) * -expm1(-safe_div(depth, scratched, INFINITY));
                    const float spread = phase * finer_relief * metal::sqrt(scratched);
                    const float scattering = gritty ? -expm1(-spread * spread) : 1.0F;
                    const float remaining_light = before.scattered * (1.0F - made);
                    const float scattered = scattering * made;
                    const float matte = remaining_light + scattered;
                    const float previous = roughness_variance(before.roughness);
                    const float variance = safe_div(remaining_light * previous + scattered * roughness_variance(pass.roughness), matte, previous);
                    const float remaining = metal::max(before.scratch - taken.value, 0.0F);
                    const float scored = scratched * made;
                    const bool deepest = scored >= remaining;
                    return with<&Abraded::renewed, &Abraded::scattered, &Abraded::crushed, &Abraded::roughness, &Abraded::scratch, &Abraded::scratcher>(next,
                        metal::mix(before.renewed, 1.0F, made),
                        matte,
                        metal::mix(before.crushed, safe_div(gritty ? scratched : tool.ridge(), pass.whitening), made),
                        variance_roughness(variance),
                        deepest ? scored : remaining,
                        deepest ? index : before.scratcher);
                } else {
                    return next;
                }
            };
            return tool.share * tool.depth() * whole.value > 0.0F ? passed() : before;
        });
        const float width = cut.splinter.x;
        const float splintered = cut.splinter.y;
        const auto torn = [&]() __attribute__((always_inline)) {
            const bool strewn = splintered < 1.0F;
            const Dual<2> field = strewn ? undulation(held.stock, run * width, branch(seed, passes.count)) + normal_quantile(splintered) : Dual<2>(1.0F);
            const Dual<2> opening = strewn ? ramp_form().averaged(field) : field;
            const Dual<2> depth = opening.value <= 0.0F ? Dual<2>()
                                  : met.distinct        ? crowned(1.0F)(met.edge / (opening.value * width)) * opening
                                                        : Profile<Splintered>{{0.5F * met.breadth / width}}.averaged(field);
            const Dual<2> chipped = depth * width;
            return with<&Abraded::relief, &Abraded::loss, &Abraded::renewed, &Abraded::scattered>(cut,
                with<&Worked_relief::height>(cut.relief, cut.relief.height - chipped),
                cut.loss + chipped,
                metal::mix(cut.renewed, 1.0F, depth.value),
                metal::mix(cut.scattered, 1.0F, depth.value));
        };
        return width * splintered > 0.0F && met.edge.value > -FLT_MAX ? torn() : cut;
    });
}

[[gnu::always_inline]] inline auto material_abrasion::met(const Surface_state& held) const -> Tool_contact {
    const float span = fold(Steps<field_rows_limit>(passes.count), 0.0F, [&](const uint index, const float widest) {
        const auto& tool = passes.first[index].tool;
        return tool.reference > 0.0F ? metal::max(widest, tool.bridging) : widest;
    });
    const auto surveyed = [&] {
        const auto& around = held.surroundings;
        const float2 weighed = unrolled<0, material_shape_scales>(float2(0.0F), [&](const int scale, const float2 sum) __attribute__((always_inline)) {
            const float reach = around.narrowest * metal::exp2(float(material_shape_octaves * scale));
            const float2 convexity = around.shapes[uint(scale)].convexity;
            return sum + metal::abs(convexity.x + convexity.y) * reach * reach * float2(reach, 1.0F);
        });
        const float2 convexity = around.shape(span).convexity;
        return float2(2.0F * safe_div(weighed.x, weighed.y), convexity.x + convexity.y);
    };
    const float2 shape = span > 0.0F ? surveyed() : float2(0.0F);
    const Dual<2> line = face_line(held);
    const Dual<2> ground = held.height - line;
    const Dual<2> face = held.coat - line;
    const float level = metal::max(ground.value, metal::min(face.value, 0.0F));
    const float2 extent = held.recess_extent;
    const Worked_relief relief{
        .height = with<&Dual<2>::value>(ground.value > 0.0F ? ground : face, level),
        .depth = metal::max(metal::abs(level), extent.x),
        .breadth = extent.x > 0.0F && extent.x >= metal::abs(level) ? extent.y : shape.x
    };
    return with<&Tool_contact::crest>(Tool_contact(relief), shape.y);
}

[[gnu::always_inline]] inline auto material_abrasion::lost(const Surface_state held) const -> Surface_loss {
    const Tool_contact face = met(held).whole(held);
    const Abraded own = worked<false>(held, face);
    return {with<&Dual<2>::variance, &Dual<2>::slope_covariance>(own.loss, metal::fdim(own.relief.height.variance, face.relief.height.variance), own.relief.height.slope_covariance), own.coverage};
}

[[gnu::always_inline]] inline auto material_abrasion::operator()(const Surface_state held, const Local_loss taken) const -> Surface_state {
    const Surface_state found = restored(held, taken.depth);
    const Abraded own = worked<true>(held, met(found).grained(found));
    const float bare = 1.0F - held.surface.coat.a;
    const float solid = 1.0F - held.opened().value * safe_div(held.pore_depth.value, held.pore_depth.value + own.scratch);
    const bool scored = own.scratch * solid > 0.0F && passes.first[own.scratcher].tool.grit.active();
    const auto drawn = [&]() __attribute__((always_inline)) {
        const material_tool_marks tool = passes.first[own.scratcher].tool;
        const material_strands scoring = tool.grit.scored();
        const float sinking = -own.scratch / scoring.depth;
        const Tool_path path = tool.path(held, held.site, branch(seed, own.scratcher));
        const auto marks = tool.scratched(path, scoring, 0.0F, path.weight, sinking);
        return with<&material_tool_marks::Scratches::relief>(marks, path.gathered(marks.relief, held.site));
    };
    const auto detail = scored ? drawn() : material_tool_marks::Scratches{};
    const Dual<2> marks = detail.relief.without_unresolved_variance() * solid;
    const Dual<2> moved = (taken.depth - own.loss).without_unresolved_variance() + marks;
    const Worked_relief relief = scored ? own.relief.marked(own.relief.height + marks, 0.0F, 0.0F, own.scratch, detail.width) : own.relief;
    const auto face = with<&Abraded::renewed, &Abraded::scattered, &Abraded::crushed>(own, own.renewed * solid, own.scattered * solid, own.crushed * solid).seen(taken);
    const auto left = [&](const Dual<2> before, const Dual<2> hidden, const float portion) {
        return with<&Dual<2>::variance, &Dual<2>::slope_covariance>(before + moved * portion, hidden.variance, hidden.slope_covariance);
    };
    return relief.left(held).with<&Surface_state::surface, &Surface_state::wear, &Surface_state::leveled, &Surface_state::height, &Surface_state::coat>(face.finished(held.surface, detail, held.site),
        metal::max(held.wear, face.renewed),
        held.leveled.field() - own.relief.crest,
        left(held.height, held.coat.value > held.height.value ? found.height : own.relief.height, bare),
        left(held.coat, own.relief.height, 1.0F));
}

// --- [SCRATCHES]

[[gnu::always_inline]] inline auto material_scratches::cut(const Surface_state& held) const -> Strand_sample {
    return by_reference([&]() __attribute__((always_inline)) -> Strand_sample {
        constexpr float sinking = 0.85F;
        constexpr float widths = 40.0F;
        constexpr float straying = 0.5F;

        struct Bearing_down {
            float run MEANING("Meters over which a hand bears harder and lets go");

            MEANING("Stray of the pressure from its mean at that place of a stroke, and how much of its variance shows there") auto operator()(
                const Dual<2>, const Dual<2>& along, const Dual<2>, const uint key) const -> Strand_texture {
                const float seen = frequency_clamp(metal::length(along.slope) / run);
                return {.tone = straying * seen * Strand_sway::drawn(key, along.value / run).value.x, .drift = seen * seen};
            }
        };

        const material_tool_marks tool{.grit = {.grooves = strokes, .grades = 1U}, .lay = lay, .share = 1.0F};
        const Tool_path path = tool.path(held, held.site, strokes.seed);
        const Strand_sample marks = strokes.sampled<4U * material_strand_visits>(path.guide, Bearing_down{widths * strokes.width});
        const float shares = safe_div(1.0F, marks.coverage());
        const float pressed = metal::max(1.0F + shares * marks.texture.tone, 0.0F);
        const float uneven = straying * straying * (1.0F - shares * marks.texture.drift);
        const Dual<2> hidden(0.0F, 0.0F, metal::float2x2(0.0F), uneven * marks.height.variance, uneven * marks.height.slope_covariance);
        return with<&Strand_sample::height, &Strand_sample::clear, &Strand_sample::edge>(marks,
            path.gathered(marks.height * pressed + hidden, held.site) * path.weight * yielding(held.hardness.without_unresolved_variance(), reference, sinking),
            metal::saturate(1.0F - marks.coverage() * pressed),
            marks.edge * pressed);
    });
}

[[gnu::always_inline]] inline auto material_scratches::lost(const Surface_state held) const -> Surface_loss {
    const Strand_sample marks = cut(held);
    return {max(-marks.height, 0.0F), marks.coverage()};
}

[[gnu::always_inline]] inline auto material_scratches::operator()(const Surface_state held, const Local_loss taken) const -> Surface_state {
    const Strand_sample marks = cut(held);
    const Dual<2> rise = (taken.depth + marks.height).without_unresolved_variance();
    return held.with<&Surface_state::height, &Surface_state::coat>(held.height + rise * (1.0F - held.surface.coat.a), held.coat + rise)
        .replaced(graphics::shading::lying_on(held.surface, beneath(held.surface, float3(splinters)), graphics::shading::grain_light(float3(splinters), 0.0F)),
            taken.over(filling * marks.coverage()),
            held.constituent,
            held.pores);
}

#endif
