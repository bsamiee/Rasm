#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/materials/fibers/interlacing.h"
#include "graphics/materials/slots.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/primitives.h"
#include "yarn.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_cord_strands = 96, material_bar_cords = 4 };

// --- [TYPES] ---------------------------------------------------------------------------

// --- [CORDS]

typedef enum __attribute__((enum_extensibility(closed))) material_cord_lay : uint32_t {
    material_cord_lay_twisted MEANING("Strands wind round each other, as in rope, twine and wire rope"),
    material_cord_lay_braided MEANING("Half the strands wind one way round the cord and half the other, as in a sheath"),
    material_cord_lay_plaited MEANING("Each strand travels across a flat band and back")
} material_cord_lay;

typedef struct SUBJECT(form) material_cord_core {
    float diameter PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Diameter the strands close around, 0 where they fill the cord themselves");
    packed_float3 color COLOR("Color where it shows between strands, linear Rec.709");
    material_fiber fiber MEANING("Fibers it is spun from. A core of solid strands is of the substance they are");
} material_cord_core;

typedef struct SUBJECT(age) material_strand_wear {
    material_guide depth PARAMETER(
        parameter_unit_meter, 0.0F, 0.1F, "Depth rubbed off the highest places, by the value of a field, as a rail or a pulley does. One value everywhere where it follows no field");
    material_guide breaks PARAMETER(parameter_unit_per_meter, 0.0F, 1000.0F, "Breaks in a meter of strand beside those of rubbing, by the value of a field");
    float spread PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the natural logarithm of that depth between one strand and the next") USUAL(0.0F, 0.5F);
} material_strand_wear;

typedef struct SUBJECT(variation) material_strand_stretch {
    packed_float2 at PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Middle of the stretch. The strand lying there is the one it belongs to");
    float length PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length cut out or laid anew, 0 for the strand from end to end") USUAL(0.002F, 0.5F);
    uint32_t cord ENTRY("cords", "Cord laid in its place, none leaving it open");
    uint32_t strands PARAMETER(parameter_unit_one, 0, material_cord_strands, "Strands of the cord cut there from the one in view on, 0 for the whole cord");
    float bow PARAMETER(
        parameter_unit_meter, -0.1F, 0.1F, "Distance it gapes aside and half as far up where the tie that held it broke, to the left of its way below 0, 0 for a stretch cut out or laid anew")
        USUAL(-0.002F, 0.002F);
} material_strand_stretch;

ROWS(material_strand_stretch);

typedef struct SUBJECT(form) material_cord {
    material_yarn strand MEANING("Yarn, wire, rod or peel of one strand, solid wire of the substance before this stage. A cord of one strand is that yarn");
    material_yarn_dye_rows dyes MEANING("Colors the order names");
    material_yarn_order order MEANING("Colors of the strands in their order round the cord or across the band");
    material_cord_lay lay MEANING("Way the strands cross");
    uint32_t strands PARAMETER(
        parameter_unit_one, 0, material_cord_strands, "Strands in the cord. A single one is that yarn, or winds round the core where one is stated, showing it between its turns");
    uint32_t over PARAMETER(parameter_unit_one, 0, 16, "Strands one passes over before it passes under as many, in a braid or a plait");
    float turn PARAMETER(parameter_unit_meter, -10.0F, 10.0F, "Length of cord in which a strand comes back to its place, Z above 0") USUAL(0.005F, 0.2F);
    material_cord_core core;
    float clasp PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Thickness twisted strands part around at every crossing, as a pair of weavers around a stake");
    float compression PARAMETER(parameter_unit_one, 0.0F, 0.99F, "Thickness a strand loses to its width where others bear on it") USUAL(0.0F, 0.6F);
#ifdef __METAL_VERSION__
    auto formed() const -> struct Cord_form;
    auto whole(struct Cord_form form) const -> material_yarn;
    auto repeat() const -> float;
    auto strand_at(struct Cord_form form, float2 place) const -> float;
    auto sampled(const struct Cordage& work, const struct Cord_path& path, struct Cut_stretch cut, float2 point, metal::float2x2 footprint) const -> Cloth_sample;
    auto averaged(const struct Cordage& work, const struct Cord_path& path, float spacing, float span) const -> Cloth_sample;

private:
    auto laid() const -> bool { return turn != 0.0F && (strands > 1U || core.diameter > 0.0F); }

    auto wound() const -> bool { return strands < 2U; }

    auto winding() const -> material_cord_lay { return wound() ? material_cord_lay_twisted : lay; }

    auto count() const -> float { return float(metal::max(strands, 1U)); }

    auto circuit() const -> float { return winding() == material_cord_lay_braided ? 0.5F * count() : count(); }

    MEANING("Share of the core its strands hide") auto hiding(struct Cord_form form) const -> float;
    auto inner() const -> material_yarn;

    auto dyed(const float2 range) const -> float3 { return order_color(order, float3(strand.color), dyes, range); }

    auto level(float crossing, float number, float side) const -> float;
    auto phase(struct Cord_form form, float across) const -> float;
    auto numbered(struct Cord_form form, float2 place, float side) const -> float;
    auto strand_of(float number, float side) const -> float;
#endif
} material_cord;

ROWS(material_cord);

typedef struct SUBJECT(pattern) material_cord_run {
    uint32_t cord ENTRY("cords", "Cord of the run, none for a gap as wide as its rows");
    uint32_t count PARAMETER(parameter_unit_one, 0, 65535, "Rows of it side by side");
} material_cord_run;

ROWS(material_cord_run);

typedef struct SUBJECT(pattern) material_course_point {
    packed_float3 at PARAMETER(parameter_unit_one, -64.0F, 64.0F, "Place along, across and up");
} material_course_point;

ROWS(material_course_point);

typedef struct material_course {
    material_course_point_rows points MEANING("Points that draw the thread, at least 4. It keeps inside them and turns sharply where one repeats");
#ifdef __METAL_VERSION__
    auto point(const uint index) const -> float3 { return float3(points.first[index].at); }

    auto drawn() const -> bool { return points.count > 3U; }

    auto stride(float3 scale) const -> float;
    auto crown(float stride, float thickness) const -> struct Strand_crown;

    MEANING("What a thread this wide leaves in view at a place, over what the courses before it left. Round is the step after which it comes again, 0 for one that never does") auto met(
        float2 place, float3 scale, float half_width, float round, float ground, struct Course_view held) const -> struct Course_view;
#endif
} material_course;

ROWS(material_course);

// --- [PLAITING]

typedef struct SUBJECT(pattern) material_plait_way {
    material_strand_stretch_rows stretches MEANING("Stretches of single strands cut out, or mended with another cord");
    uint32_t cord ENTRY("cords", "Rod, cane, strip, rush or cord laid this way, none leaving the way out");
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the strands run in");
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance from one strand to the next, or from group to group") USUAL(0.001F, 0.05F);
    float shift PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Place of the first strand, in pitches");
    uint32_t grouped PARAMETER(parameter_unit_one, 0, 16, "Strands laid side by side in a group, below 2 for single ones");
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between the strands of a group");
    float crimp PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the bending these strands take where two ways cross, 0 for stiff stakes") USUAL(0.0F, 1.0F);
} material_plait_way;

ROWS(material_plait_way);

typedef struct ROLE(substance, 0.3F) material_plaiting {
    material_cord_rows cords MEANING("Cords the ways are laid from, and those that mend them");
    material_plait_way_rows ways MEANING("Ways the strands run, in the order they are laid");
    material_crossing_rows crossings MEANING("Order in which pairs of ways pass over and under each other");
    material_strand_wear wear;
    uint32_t seed SEED("Draw of the strands");
    STAGE
#ifdef __METAL_VERSION__
    auto spacings() const -> metal::array<shading_pattern_steps, 1>;

private:
    auto form(uint way) const -> struct Cord_form;
    auto strand(uint way) const -> struct Strand_way;
#endif
} material_plaiting;

// --- [NETTING]

typedef struct ROLE(substance, 0.3F) SUBJECT(pattern) material_netting {
    material_cord_rows cords MEANING("Twine, cord or braid the net is made of, and those that mend it. The first is the one it is tied from");
    material_course_rows knot MEANING("Courses of the cords through a knot, across, down and up in thicknesses of the cord. None where bars are braided or twisted into each other");
    material_strand_stretch_rows stretches MEANING("Stretches of single bars cut out, or mended with another cord");
    material_strand_wear wear;
    material_guide tears PARAMETER(parameter_unit_meter, -1.0F, 1.0F, "Distance from the edge of a tear, below 0 inside. Bars cut there hang from the knot they keep. None where it follows no field");
    float bar PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Length of a bar from the middle of one knot to the next") USUAL(0.005F, 0.15F);
    float hanging PARAMETER(parameter_unit_one, 0.05F, 0.99F, "Width of a mesh over its width stretched flat, square at 0.7071") USUAL(0.4F, 0.8F);
    float upright PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Length of an upright bar over that of a slanting one, 0 for meshes of four sides and above it for six") USUAL(0.0F, 1.0F);
    float heading PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction across the meshes. The net hangs a quarter turn from it");
    float slack PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Sag in the middle of a bar over its length") USUAL(0.0F, 0.08F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 0.3F, "Standard deviation of a knot from its place, in bars") USUAL(0.0F, 0.03F);
    simd_float2 exit PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Distance across and down from the middle of a knot at which its cords leave, in thicknesses");
    uint32_t doubled PARAMETER(parameter_unit_one, 0, material_bar_cords, "Cords side by side in a bar, at least 1");
    float parting PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Distance between the cords of a bar, in thicknesses");
    uint32_t seed SEED("Draw of the knots");
    STAGE
#ifdef __METAL_VERSION__
    auto half_mesh() const -> float3 { return bar * float3(hanging, metal::sqrt(1.0F - hanging * hanging), upright); }

    auto spacings() const -> metal::array<shading_pattern_steps, 1> {
        const float3 half_way = half_mesh();
        return {{{float2(half_way.x, half_way.y + half_way.z), float2(-half_way.x, half_way.y + half_way.z), heading}}};
    }
#endif
} material_netting;

// --- [LASHING]

typedef struct ROLE(finish, 0.5F) SUBJECT(pattern) material_lashing {
    material_cord cord MEANING("Twine, rope, wire or peel that ties a row of poles");
    uint32_t turns PARAMETER(parameter_unit_one, 0, 64, "Turns laid side by side, 0 for none");
    uint32_t crossed PARAMETER(parameter_unit_one, 0, 1, "1 where as many turns cross back over the first");
    float spacing PARAMETER(parameter_unit_meter, 0.001F, 100.0F, "Distance from one lashing to the next along the poles") USUAL(0.2F, 1.5F);
    float heading PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the poles run in");
    float lean PARAMETER(parameter_unit_radian, 0.0F, 1.4F, "Angle the turns climb at as they cross a pole") USUAL(0.0F, 0.9F);
    float stray PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Farthest a lashing sits from its line on each pole, over the width of a turn") USUAL(0.0F, 1.0F);
    uint32_t seed SEED("Draw of the lashings");
#ifdef __METAL_VERSION__
    auto spacings() const -> metal::array<shading_pattern_steps, 1>;
#endif
    STAGE
} material_lashing;

#ifdef __METAL_VERSION__

// --- [COURSES]

struct Cord_form {
    float radius;
    float depth;
    float breadth;
    float rise;
    float slant;
    float mean MEANING("Half its width as an eye meets it from afar, the hollows between its strands taken off");
};

struct Course_view {
    float cover = 0.0F;
    float height MEANING("Meters its middle stands at") = 0.0F;
    float2 way MEANING("Its direction. Of a mean, the cosine and sine of twice it, shorter the more its directions differ") = 0.0F;
};

struct Strand_crown {
    float place MEANING("Meters along the cord to the nearest place it stands highest") = 0.0F;
    float top MEANING("Height it reaches there") = 0.0F;
    float spacing MEANING("Meters from one such place to the next, 0 where none is near") = 0.0F;
    uint key = 0U;
};

struct Cord_path {
    Dual<2> along;
    Dual<2> across = 0.0F;
    float2 heading;
    Dual<2> lift = 0.0F;
    Dual<2> left MEANING("Meters to the end of the cord, below 0 past it") = 0x1p20F;
    float ground MEANING("Height below which it is out of sight") = -0x1p20F;
    float sunk MEANING("Meters it lies below the crowns beside it, which shade it") = 0.0F;
    float number MEANING("Its number among those beside it, which its dyes follow") = 0.0F;
    uint key;
    float pitch MEANING("Meters to the one beside it, 0 for one alone") = 0.0F;
    float round MEANING("Meters after which the cord comes back to its start on a tile, 0 for never") = 0.0F;
    Strand_crown crown = {};
};

struct Cut_stretch {
    Dual<2> apart MEANING("Meters along the cord beyond the ends of the stretch, below 0 inside it") = 0x1p20F;
    uint cord = 0U;
    uint strands = 0U;
    float length = 0.0F;
    float2 place MEANING("Middle of the stretch along and across the cord") = 0.0F;

    auto mended() const -> bool { return cord > 0U && apart.value < 0.0F; }
};

struct Strand_place {
    uint key;
    float strand MEANING("Number of the strand in its cord, below 0 for the core");
    Dual<2> along MEANING("Meters along the cord");
    float across MEANING("Place across the strand from -1 to 1");
    float thickness;
    bool cut MEANING("Whether a stretch of the cord concerns this strand");
    Strand_crown crown;
};

struct Cordage {
    material_cord_rows cords;
    material_cord_run_rows turns;
    material_strand_wear wear;
    Surface_location at;
    float2 period;
    float2 crown MEANING("Height of the highest strand, then the meters an uneven one stands above it");
    Dual<2> rubbed MEANING("Meters rubbed off at the texel, its slope along the axes of the cloth");
    bool worn;
    uint seed;

    [[gnu::always_inline]] static auto of(
        const material_cord_rows cords, const material_cord_run_rows turns, const material_strand_wear& wear, const Surface_state& held, const float2 crown, const uint seed) -> Cordage {
        const Surface_location at = held.stock;
        const Dual<2> depth = max(held.surroundings.worn, 0.0F) + wear.depth(at);
        return {cords, turns, wear, at, held.period.on(at).length, crown, plane_field(at, depth), depth.value > 0.0F || wear.depth.stated() || wear.breaks.stated(), seed};
    }

    static auto cycle(const material_cord_run_rows turns) -> float {
        return sequence_length(turns.count, [&](const uint index) { return float(turns.first[index].count); });
    }

    MEANING("Entry of the cord a row takes, counted from 1, 0 for a gap") auto named(const float number) const -> uint {
        const float round = cycle(turns);
        const auto counted = [&](const uint index) { return float(turns.first[index].count); };
        return round > 0.0F ? turns.first[weighted_index(Steps<field_rows_limit>(turns.count), (wrapped(number, round) + 0.5F) / round, round, counted)].cord : 1U;
    }

    auto width(const uint named) const -> float {
        const auto covered = [&](const device material_cord& cord) { return 2.0F * cord.formed().mean * average_yarn_width(cord.strand) / cord.strand.diameter; };
        return named - 1U < cords.count ? covered(cords.first[named - 1U]) : 0.0F;
    }

    MEANING("Middle of a stretch along and across a strand, from the place sampled") auto placed(
        const material_strand_stretch stretch, const Dual<2> along, const Dual<2> across, const float2 point) const -> float2 {
        const float2 way = float2(stretch.at) - point;
        const float2 nearest = way - period * metal::rint(safe_div(way, period));
        return {along.value + metal::dot(along.slope, nearest), across.value + metal::dot(across.slope, nearest)};
    }

    MEANING("The stretch cut out of the strand along these two coordinates, which reaches this far to either side") auto cut(
        const material_strand_stretch_rows stretches, const Dual<2>& along, const Dual<2> across, const float beside, const float2 point) const -> Cut_stretch {
        return fold(Steps<field_rows_limit>(stretches.count), Cut_stretch{}, [&](const uint index, const Cut_stretch held) {
            const material_strand_stretch stretch = stretches.first[index];
            const float2 place = placed(stretch, along, across, point);
            const Dual<2> apart = stretch.length > 0.0F ? abs(along - place.x) - 0.5F * stretch.length : Dual<2>(-0x1p20F);
            return stretch.bow == 0.0F && metal::abs(place.y) < beside && apart.value < held.apart.value ? Cut_stretch{apart, stretch.cord, stretch.strands, stretch.length, place} : held;
        });
    }

    MEANING("Farthest any of those stretches bows") static auto gaping(const material_strand_stretch_rows stretches) -> float {
        return fold(Steps<field_rows_limit>(stretches.count), 0.0F, [&](const uint index, const float most) { return metal::max(most, metal::abs(stretches.first[index].bow)); });
    }

    MEANING("A path that bows aside and up along the stretches whose tie broke") [[gnu::always_inline]] auto loosened(
        const material_strand_stretch_rows stretches, const Cord_path& path, const float beside, const float2 point) const -> Cord_path {
        return by_reference([&]() __attribute__((always_inline)) -> Cord_path {
            const Dual<2> aside = fold(Steps<field_rows_limit>(stretches.count), Dual<2>(), [&](const uint index, const Dual<2> held) {
                const material_strand_stretch stretch = stretches.first[index];
                const float2 place = placed(stretch, path.along, path.across, point);
                const bool met = stretch.bow != 0.0F && metal::abs(place.y) < beside && metal::abs(path.along.value - place.x) < 0.5F * stretch.length;
                return met ? held + squared(cospi((path.along - place.x) * (1.0F / stretch.length))) * stretch.bow : held;
            });
            const auto bowed = [&]() __attribute__((always_inline)) {
                const float slope = metal::dot(aside.slope, path.along.slope) * safe_div(1.0F, metal::length_squared(path.along.slope));
                const float narrowing = metal::rsqrt(1.0F + slope * slope);
                const float2 heading = narrowing * (path.heading + slope * float2(-path.heading.y, path.heading.x));
                return with<&Cord_path::across, &Cord_path::heading, &Cord_path::lift>(path, (path.across - aside) * narrowing, heading, path.lift + abs(aside) * 0.5F);
            };
            return aside.value != 0.0F ? bowed() : path;
        });
    }

    auto limit(const float2 point, const float share, const float above = 0.0F) const -> Dual<2> {
        const Dual<2> lost = max(0.0F, Dual<2>(rubbed.value + metal::dot(rubbed.slope, point - at.point.xy), rubbed.slope)) * share;
        return crown.x + above - lost + max(0.0F, crown.y - lost);
    }

    auto state(material_strand_break breaking, Cut_stretch cut, Strand_place place, float2 heading, float2 point, float pixel) const -> Strand_state;
    auto missing(material_strand_break breaking, float thickness, float spacing) const -> float;
    auto dyed(const material_yarn& yarn, float3 own, const Cord_path& path, Dual<2> along, float2 heading, float2 point, float span) const -> float3;

    MEANING("Strings a cord along a path over what already lies there") [[gnu::always_inline]] auto strung(
        const Cloth_sample& below, const uint named, const Cut_stretch cut, const Cord_path& path, const float2 point, const metal::float2x2 footprint) const -> Cloth_sample;

    MEANING("Strings a cord through the points of a course, each placed in meters from the point sampled") template <typename Placed>
    [[gnu::always_inline]] auto strung(
        const Cloth_sample below, const uint named, const material_course course, const Placed placed, const float stride, const Cord_path& path, const float2 point, const metal::float2x2 footprint)
        const -> Cloth_sample;

    auto averaged(const uint named, const Cord_path& path, const float spacing, const float span) const -> Cloth_sample {
        return named - 1U < cords.count ? cords.first[named - 1U].averaged(*this, path, spacing, span) : Cloth_sample{};
    }

    MEANING("The same for a cord that turns back over itself, by the mean of twice its direction against the path") auto averaged(
        const uint named, const Cord_path& path, const float2 turned, const float spacing, const float span) const -> Cloth_sample {
        const float alike = metal::min(metal::length(turned), 1.0F);
        const auto way = rotation(alike > 0.0F ? bearing(0.5F * metal::precise::atan2(turned.y, turned.x)) : float2(1.0F, 0.0F));
        const auto one = [&](const float2 heading) { return averaged(named, with<&Cord_path::heading>(path, rotation(path.heading) * heading), spacing, span); };
        return one(way[0]) * (0.5F + 0.5F * alike) + one(way[1]) * (0.5F - 0.5F * alike);
    }

    MEANING("Lays the finished work on the surface, or stands it alone with its openings") template <bool Open, typename Near, typename Far>
    [[gnu::always_inline]] auto laid(const Surface_state& held, const float finest, const Near near, const Far far) const -> Surface_state {
        const Cloth_sample sample = sample_filtered_cloth<3U>(at, finest, seed, near, far);
        const float softness = 0.2F * finest;
        const float level = sample.resolved().height;
        const float touched = worn ? metal::saturate(rubbed.value / softness) * metal::smoothstep(-softness, 0.0F, level - limit(at.point.xy, 1.0F).value) * metal::saturate(sample.cover) : 0.0F;
        const Surface_state done = Open ? sample.over(held, 0.0F) : sample.bedded(held);
        return done.with<&Surface_state::wear>(metal::max(done.wear, touched));
    }
};

struct Laid_row {
    float number MEANING("Its number in the tile, the same in every repeat");
    Dual<2> along;
    Dual<2> across;
    uint4 draw;
};

struct Laid_rows {
    Strand_lap lap MEANING("How the rows come round on the tile");
    metal::float2x2 axes;
    float step;
    float pitch;
    float slide;

    MEANING("Rows a pitch apart whose steps move on by the slide from one to the next, and whose order comes back after a cycle of them") static auto fitted(
        const float direction, const float step, const float pitch, const Pattern_period period, const float slide = 0.0F, const float cycle = 1.0F) -> Laid_rows {
        const Repeating_lattice repeat = repeating(metal::float2x2(float2(step, 0.0F), float2(slide, pitch) * cycle), period, direction);
        const float length = metal::length(repeat.cell[0]);
        const float2 along = repeat.cell[0] / length;
        const Strand_lap lap = Strand_lap::of(metal::float2x2(float2(repeat.steps[0]), float2(repeat.steps[1])), length, cycle);
        return {lap, rotation(along), length, metal::determinant(repeat.cell) / (length * cycle), metal::dot(repeat.cell[1], along) / cycle};
    }

    auto below(const float2 point, const float offset) const -> float { return metal::floor(metal::dot(point, axes[1]) / pitch - offset); }

    auto row(const float2 point, const float number, const float offset, const uint seed) const -> Laid_row {
        const float2 home = lap.homed(number);
        const float2 local = point * axes;
        return {home.x, {local.x - number * slide + home.y, axes[0]}, {local.y - (number + offset) * pitch, axes[1]}, pcg(uint4(as_type<uint>(int(home.x)), seed, 0U, 9U))};
    }
};

struct Net_knot {
    float2 place;
    uint4 key;
    float clear MEANING("Meters to the nearest tear, below 0 inside it");
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [STACKING]

static inline auto stacked(const Cloth_sample& first, const Cloth_sample& second, const metal::float2x2 footprint) -> Cloth_sample {
    const auto met = [&] {
        const Cloth_sample a = first.resolved();
        const Cloth_sample b = second.resolved();
        const Dual<2> gap(a.height - b.height, a.grade - b.grade);
        const Dual<2> upper = smoothstep(-0.5F, 0.5F, gap / metal::max(strand_width(gap, footprint).value, FLT_EPSILON));
        return first * (1.0F - (1.0F - upper) * second.area()) + second * (1.0F - upper * first.area());
    };
    return first.cover > 0.0F && second.cover > 0.0F ? met() : first + second;
}

// --- [WEAR]

[[gnu::always_inline]] inline auto Cordage::state(
    const material_strand_break breaking, const Cut_stretch cut, const Strand_place place, const float2 heading, const float2 point, const float pixel) const -> Strand_state {
    return by_reference([&]() __attribute__((always_inline)) -> Strand_state {
        const bool mended = cut.mended();
        const Dual<2> edge = mended ? -cut.apart : cut.strands > 0U && cut.length > 0.0F ? abs(place.along - cut.place.x) - 0.5F * cut.length : cut.apart;
        const Dual<2> opened = mended || place.cut ? edge : Dual<2>(0x1p20F);
        const bool rubbing = worn && !mended;
        const auto told = [&]() __attribute__((always_inline)) -> Strand_state {
            const float share = lognormal(wear.spread, normal_quantile(unit_draws(pcg(uint3(place.key, 0U, 12U))).x));
            const float4 draw = unit_draws(pcg(uint4(place.key, place.crown.key, 1U, 12U)));
            const auto parted = [&]() -> Dual<2> {
                const float2 crest = point + heading * (place.crown.place - place.along.value);
                const auto there = with<&Surface_location::point>(at, float3(crest, at.point.z));
                const float lost = metal::max(rubbed.value - wear.depth(at).value, 0.0F) + wear.depth(there).value;
                const bool through = breaking.strength > 0.0F && lost * share - metal::max(crown.x - place.crown.top, 0.0F) > breaking.strength * place.thickness;
                const bool snapped = draw.x < -expm1(-wear.breaks(there).value * place.crown.spacing);
                return through || snapped ? abs(place.along - place.crown.place) - breaking.recoil * (0.5F + draw.y) : Dual<2>(0x1p20F);
            };
            const Dual<2> apart = min(opened, rubbing && place.crown.spacing > 0.0F ? parted() : Dual<2>(0x1p20F));
            const Dual<2> left = rubbing ? limit(point, share, metal::max(place.crown.top - crown.x, 0.0F)) : Dual<2>(0x1p20F);
            const float fray = breaking.fray * float(opened.value > apart.value || cut.cord == 0U);
            const auto ended = [&]() __attribute__((always_inline)) {
                const float way = metal::sign(place.along.value - place.crown.place);
                return with<&Strand_state::limit>(with<&material_strand_break::fray>(breaking, fray).ended(apart, place.across, place.key, way, pixel), left);
            };
            return apart.value < fray + pixel ? by_reference(ended) : Strand_state{.limit = left};
        };
        return rubbing || opened.value < breaking.fray + pixel ? told() : Strand_state{};
    });
}

inline auto Cordage::missing(const material_strand_break breaking, const float thickness, const float spacing) const -> float {
    const float reserve = breaking.strength * rubbed.value > 0.0F ? metal::log(breaking.strength * thickness / rubbed.value) : INFINITY;
    const float through = wear.spread > 0.0F ? normal_survival(reserve / wear.spread + 0.5F * wear.spread) : float(reserve < 0.0F);
    const auto gone = [&] { return (1.0F - (1.0F - through) * metal::exp(-wear.breaks(at).value * spacing)) * metal::saturate(2.0F * breaking.recoil / spacing); };
    return worn && spacing > 0.0F ? gone() : 0.0F;
}

// --- [DYES]

inline auto Cordage::dyed(const material_yarn& yarn, const float3 own, const Cord_path& path, const Dual<2> along, const float2 heading, const float2 point, const float span) const -> float3 {
    const float2 aside(-path.heading.y, path.heading.x);
    const auto counted = [&] { return (repeating(yarn.dyeing.steps(1.0F), Pattern_period(float2(path.round, 0.0F))).inverse * float2(along.value, path.number + 0.5F)).x; };
    return yarn.dyeing(own, yarn.dyeing.stretches.count > 0U ? counted() : 0.0F, at, point - aside * path.across.value, metal::float2x2(heading, aside * path.pitch), path.number, span, seed);
}

// --- [CORDS]

inline auto material_cord::formed() const -> Cord_form {
    const float squash = metal::sqrt(1.0F - compression);
    const float thickness = strand.diameter * squash;
    const float width = strand.diameter / squash;
    const float length = metal::abs(turn);
    const auto twisted = [&]() -> Cord_form {
        const float step = math_tau / circuit();
        const float drawn = math_tau * thickness / length;
        const float tight = metal::min(drawn * drawn, 0.9F * step * step);
        const float opposed = metal::sqrt(1.5F * metal::fdim(tight, 4.0F));
        const float start = strands > 2U ? metal::min(0.5F * tight / metal::tan(0.5F * step), metal::sqrt(tight)) : opposed;
        const float gap = fold(Steps<3U>(start > 0.0F ? 3U : 0U), start, [&](const uint, const float held) {
            const float lean = metal::tan(0.5F * (step - held));
            return metal::clamp(held - (held * (held + 2.0F * lean) - tight) / (2.0F * (held + lean) - held * (1.0F + lean * lean)), 0.0F, step);
        });
        const float leaning = length / math_tau * metal::sqrt(metal::max(tight - gap * gap, 0.0F)) / (2.0F * metal::sin(0.5F * (step - gap)));
        const float radius = metal::max(wound() ? 0.0F : leaning, 0.5F * (core.diameter + thickness));
        const float depth = metal::max(radius, 0.5F * (clasp + thickness));
        const float outer = 0.5F * (wound() ? thickness : strand.diameter);
        const float hollowed = wound() ? 1.0F : 2.0F * metal::sin(0.5F * step) / step;
        return {radius, depth, radius + outer, depth + outer, metal::length(float2(1.0F, math_tau * radius / length)), radius * hollowed + outer};
    };
    const auto crossing = [&]() -> Cord_form {
        const auto crossed = [&] {
            const float filled = circuit() * width;
            return filled * length / metal::sqrt(metal::max(length * length - filled * filled, 0.01F * length * length));
        };
        switch (winding()) {
        case material_cord_lay_twisted:
            return twisted();
        case material_cord_lay_braided: {
            const float radius = metal::max(crossed() / math_tau, core.diameter > 0.0F ? 0.5F * core.diameter + thickness : 0.0F);
            return {radius, radius, radius + thickness, radius + thickness, metal::length(float2(1.0F, math_tau * radius / length)), radius + thickness};
        }
        case material_cord_lay_plaited: {
            const float path = crossed();
            const float breadth = 0.25F * path + 0.5F * width;
            return {0.25F * path, 0.5F * thickness, breadth, thickness, metal::length(float2(1.0F, path / length)), breadth};
        }
        }
    };
    return laid() ? crossing() : Cord_form{0.0F, 0.0F, 0.5F * width, 0.5F * thickness, 1.0F, 0.5F * width};
}

inline auto material_cord::hiding(const Cord_form form) const -> float {
    const float width = strand.diameter * (wound() ? metal::rsqrt(1.0F - compression) : 1.0F);
    return laid() && winding() == material_cord_lay_twisted && core.diameter > 0.0F ? metal::min(count() * width * form.slant / (math_tau * form.radius), 1.0F) : 1.0F;
}

[[gnu::always_inline]] inline auto material_cord::inner() const -> material_yarn {
    return with<&material_yarn::color, &material_yarn::fiber, &material_yarn::diameter, &material_yarn::reach, &material_yarn::drift>(
        material_yarn{}, core.color, core.fiber, core.diameter, 1.0F, 1.0F);
}

[[gnu::always_inline]] inline auto material_cord::whole(const Cord_form form) const -> material_yarn {
    const float whole_diameter = 2.0F * form.rise;
    return laid() ? with<&material_yarn::color, &material_yarn::diameter, &material_yarn::plies, &material_yarn::ply_twist>(
                        strand, packed_float3(metal::mix(float3(core.color), dyed(float2(0.0F, count())), hiding(form))), whole_diameter, metal::min(strands, uint(material_yarn_plies)), 1.0F / turn)
                  : strand;
}

MEANING("Length of cord after which it looks the same again") inline auto material_cord::repeat() const -> float {
    return laid() ? metal::abs(turn) : safe_div(1.0F, metal::abs(strand.ply_twist), strand.reach);
}

inline auto material_cord::level(const float crossing, const float number, const float side) const -> float {
    const float run = float(metal::max(over, 1U));
    const auto banded = [&] {
        const float whole = circuit();
        const float place = wrapped(crossing, 2.0F * whole);
        const bool forward = place < whole;
        const float rank = (forward ? place : 2.0F * whole - place) - 1.0F;
        return place == 0.0F || place == whole ? 0.0F : (wrapped(rank, 2.0F * run) < run) == forward ? 1.0F : -1.0F;
    };
    switch (winding()) {
    case material_cord_lay_twisted:
        return 0.0F;
    case material_cord_lay_braided:
        return (wrapped(2.0F * number - crossing, 2.0F * run) < run) == (side > 0.0F) ? 1.0F : -1.0F;
    case material_cord_lay_plaited:
        return banded();
    }
}

inline auto material_cord::phase(const Cord_form form, const float across) const -> float {
    const float lateral = metal::clamp(across / form.radius, -1.0F, 1.0F);
    const float sharpness = 1.0F - 1.0F / count();
    const auto banded = [&] { return metal::acos(metal::clamp(-metal::sin(lateral * metal::asin(sharpness)) / sharpness, -1.0F, 1.0F)); };
    return (winding() == material_cord_lay_plaited ? banded() : metal::asin(lateral)) / math_tau;
}

inline auto material_cord::numbered(const Cord_form form, const float2 place, const float side) const -> float { return metal::rint((side * phase(form, place.y) - place.x / turn) * circuit()); }

inline auto material_cord::strand_of(const float number, const float side) const -> float {
    return wrapped(number, circuit()) + (winding() == material_cord_lay_braided && side < 0.0F ? circuit() : 0.0F);
}

inline auto material_cord::strand_at(const Cord_form form, const float2 place) const -> float {
    const auto raised = [&](const float side) {
        const float number = numbered(form, place, side);
        return level(metal::rint(2.0F * (place.x / turn * circuit() + number)), number, side);
    };
    const auto found = [&] {
        const float side = winding() != material_cord_lay_twisted && raised(-1.0F) > raised(1.0F) ? -1.0F : 1.0F;
        return strand_of(numbered(form, place, side), side);
    };
    return laid() ? found() : 0.0F;
}

[[gnu::noinline]] inline auto material_cord::sampled(const Cordage& work, const Cord_path& path, const Cut_stretch cut, const float2 point, const metal::float2x2 footprint) const -> Cloth_sample {
    constexpr uint beside = 3U;
    const Cord_form form = formed();
    const float flatness = 1.0F - compression;
    const float half_width = 0.5F * strand.diameter * metal::rsqrt(flatness);
    const float pixel = footprint_width(footprint);
    const float first = cut.strands > 0U ? strand_at(form, cut.place) : 0.0F;
    const auto concerned = [&](const float number) { return cut.strands == 0U || (number >= 0.0F && wrapped(number - first, count()) < float(cut.strands)); };
    const auto dyed_at = [&](const material_yarn& yarn, const float3 own, const float2 heading) {
        return work.dyed(yarn, own, path, path.along, heading, point, pixel * metal::length(path.along.slope));
    };

    const auto alone = [&](const material_yarn& yarn, const float squash, const float number, const Strand_crown crown) {
        const float radius = 0.5F * yarn.diameter;
        const float pressed = metal::sqrt(squash);
        const Yarn_path own{
            .along = path.along, .across = path.across, .heading = path.heading, .lift = path.lift, .flatness = squash, .radius = radius, .key = path.key, .pitch = path.pitch, .round = path.round
        };
        const Strand_place place{path.key, number, path.along, path.across.value * pressed / radius, 2.0F * radius * pressed, concerned(number), crown};
        const Yarn_section section = work.state(strand.breaking, cut, place, path.heading, point, pixel).section(yarn, own, place.thickness, footprint);
        const float depth = metal::max(path.lift.value + form.rise - section.height.value + section.flank.sunk, 0.0F);
        const float aperture = path.pitch - metal::min(form.breadth, 0.5F * path.pitch) - metal::abs(path.across.value);
        const float shadow = path.pitch > 0.0F ? fiber_horizon(depth, metal::max(aperture, 0.5F * pixel)) : 0.0F;
        return section.cover > 0.0F ? shade_yarn_section(yarn, section, dyed_at(yarn, float3(yarn.color), path.heading), footprint).sheltered(shadow) * section.area() : Cloth_sample{};
    };

    const auto crossed = [&] {
        const bool flat = winding() == material_cord_lay_plaited;
        const bool both = winding() != material_cord_lay_twisted;
        const float whole_circuit = circuit();
        const float squash = both || wound() ? flatness : 1.0F;
        const float thickness = strand.diameter * metal::sqrt(squash);
        const float bearing_height = both ? 0.5F * thickness : 0.0F;
        const float sharpness = 1.0F - 1.0F / count();
        const float sharpest = metal::asin(sharpness);
        const float rate = math_tau / turn;

        const auto course = [&](const Dual<2> t, const float number, const float side) __attribute__((always_inline)) -> Yarn_crest {
            return by_reference([&]() __attribute__((always_inline)) -> Yarn_crest {
                const Dual<2> phase = t * (1.0F / turn) + number / whole_circuit;
                const Dual<2> place = phase * (2.0F * whole_circuit);
                const float whole = metal::floor(place.value);
                const Dual<2> part = place - whole;
                const float2 levels(level(whole, number, side), level(whole + 1.0F, number, side));
                const float change = bearing_height * (levels.y - levels.x);
                const Dual<2> raised = bearing_height * levels.x + change * (0.5F - 0.5F * cospi(part));
                const Dual<2> climb = (change * M_PI_F * whole_circuit / turn) * cospi(part - 0.5F);
                const float spin = flat ? math_tau : side * math_tau;
                const auto swing = bearing(spin * phase);
                const Dual<2> cosine = swing[0];
                const Dual<2> sine = swing[1];
                const auto banded = [&]() __attribute__((always_inline)) -> Yarn_crest {
                    const Dual<2> bend = sharpness * cosine;
                    const float reach = form.radius / sharpest;
                    return {t, -reach * asin(bend), raised, 0.5F * strand.diameter, 1.0F, (reach * sharpness * rate) * sine / sqrt(1.0F - squared(bend)), climb};
                };
                const auto rounded = [&]() __attribute__((always_inline)) -> Yarn_crest {
                    const Dual<2> reach = form.radius + raised;
                    const Dual<2> facing = sqrt(squared(cosine) + (squash * squash) * squared(sine));
                    const float turning = side * rate;
                    const float parted = form.depth / form.radius;
                    return {
                        t,
                        reach * sine,
                        parted * reach * cosine,
                        0.5F * strand.diameter * facing,
                        1.0F,
                        climb * sine + turning * reach * cosine,
                        parted * (climb * cosine - turning * reach * sine),
                        (0.5F * strand.diameter * (squash * squash - 1.0F) * turning) * sine * cosine / facing
                    };
                };
                return flat ? banded() : rounded();
            });
        };
        const auto crown_of = [&](const float number, const float side) -> Strand_crown {
            const float turns = path.along.value / turn + number / whole_circuit;
            const auto raised = [&]() -> float2 {
                const float place = turns * 2.0F * whole_circuit;
                const float below = metal::floor(place);
                const bool2 high(level(below, number, side) > 0.0F, level(below + 1.0F, number, side) > 0.0F);
                const float nearest = metal::all(high) ? metal::rint(place) : high.x ? below : below + 1.0F;
                return float2(0.5F * nearest / whole_circuit, metal::any(high) ? float(metal::max(over, 1U)) / whole_circuit : 0.0F);
            };
            const float2 stand = flat ? raised() : float2(metal::rint(turns), 1.0F);
            return {(stand.x - number / whole_circuit) * turn, path.lift.value + form.rise, stand.y * metal::abs(turn), as_type<uint>(int(metal::rint(2.0F * whole_circuit * stand.x)))};
        };

        const float2 site(path.along.value, path.across.value);
        const float reach = half_width * (1.0F + strand.looseness) + pixel;
        const auto side_of = [](const uint index) { return index < beside ? 1.0F : -1.0F; };
        const auto number_of = [&](const uint index) { return numbered(form, site, side_of(index)) + float(index % beside) - 1.0F; };
        const auto traced = [&](const uint index) __attribute__((always_inline)) {
            const float side = side_of(index);
            const float number = number_of(index);
            const auto followed = [&]() __attribute__((always_inline)) {
                const float own = strand_of(number, side);
                const Yarn_path found = sample_yarn_crest<6U>([&](const Dual<2> t) __attribute__((always_inline)) { return course(t, number, side); },
                    path.along,
                    path.across,
                    path.along.value - reach,
                    2.0F * reach,
                    form.slant,
                    squash,
                    footprint,
                    pcg(uint3(path.key, uint(own), 8U)).x);
                const Strand_place place{found.key, own, found.along / form.slant, found.across.value * metal::sqrt(squash) / found.radius.value, thickness, concerned(own), crown_of(number, side)};
                return work.state(strand.breaking, cut, place, path.heading, point, pixel)
                    .section(strand,
                        with<&Yarn_path::heading, &Yarn_path::lift, &Yarn_path::round, &Yarn_path::pitch>(
                            found, rotation(path.heading) * found.heading, found.lift + path.lift, path.round * form.slant, thickness),
                        thickness,
                        footprint);
            };
            const bool seen = (index < beside || both) && metal::abs(course(path.along.value, number, side).y.value - path.across.value) < 1.25F * reach * form.slant;
            return seen ? by_reference<true>(followed) : Yarn_section{};
        };
        const auto sections = collected<2U * beside>(traced);
        const float crest = path.lift.value + form.rise;
        const Cloth_sample outer = composite_yarn_sections<beside>(
            sections,
            [&](const uint index) {
                const float place = strand_of(number_of(index), side_of(index));
                const auto& own = sections[index];
                const float3 color = dyed_at(strand, dyed(float2(place, place + 1.0F)), own.heading);
                return shade_yarn_section(strand, own, color, footprint, fiber_horizon(metal::fdim(crest, own.height.value), 2.0F * half_width));
            },
            footprint);
        const auto filled = [&] { return outer + alone(inner(), 1.0F, -1.0F, {}) * (1.0F - outer.area()); };
        return core.diameter > 0.0F && outer.cover < 1.0F ? filled() : outer;
    };
    const bool reached = metal::abs(path.across.value) < form.breadth * (1.0F + strand.looseness + 4.0F * strand.unevenness) + strand.wander * strand.diameter * 4.0F
                                                             + Strand_state::splay * half_width * float(strand.breaking.fray > 0.0F) + pixel;
    return !laid() ? alone(strand, flatness, 0.0F, path.crown) : reached ? crossed() : Cloth_sample{};
}

inline auto material_cord::averaged(const Cordage& work, const Cord_path& path, const float spacing, const float span) const -> Cloth_sample {
    constexpr float flank = 0.95F;
    const Cord_form form = formed();
    const float rubbed = work.worn ? work.rubbed.value : 0.0F;
    const bool laid_round = laid() && winding() != material_cord_lay_plaited;
    const bool both = laid() && winding() != material_cord_lay_twisted;
    const auto worn = with<&material_yarn::abrasion>(strand, strand.abrasion + rubbed);
    const float3 color = work.dyed(strand, laid() ? dyed(float2(0.0F, count())) : float3(strand.color), path, path.along, path.heading, work.at.point.xy, span);
    const float steepness = metal::copysign(metal::sqrt(form.slant * form.slant - 1.0F), turn) * (laid_round ? M_2_PI_F : 1.0F);
    const auto one = [&](const float side) { return average_yarn_appearance(worn, color, rotation(path.heading) * metal::normalize(float2(1.0F, side * steepness)), 0.0F, compression); };
    const float hidden_core = hiding(form);
    const Cloth_sample strands_seen = both ? one(1.0F) * 0.5F + one(-1.0F) * 0.5F : one(1.0F);
    const Cloth_sample mean = hidden_core < 1.0F ? strands_seen * hidden_core + average_yarn_appearance(inner(), float3(core.color), path.heading, 0.0F, 0.0F) * (1.0F - hidden_core) : strands_seen;
    const float2 aside(-path.heading.y, path.heading.x);
    const float rounded = laid_round ? metal::atanh(flank) / flank - 1.0F : 0.0F;
    const float lost = metal::min((2.0F / 3.0F) * worn.abrasion, 0.25F * strand.diameter);
    const float hollow = (1.0F - M_PI_4_F) * form.rise;
    const float between = path.pitch > 0.0F ? fiber_horizon(hollow, metal::max(path.pitch - 0.5F * form.breadth, form.breadth)) : 0.0F;
    const float grooved = laid() ? 0.5F * fiber_horizon(0.5F * strand.diameter, strand.diameter) : between;
    const float left = 1.0F - work.missing(strand.breaking, 2.0F * form.rise, spacing);
    return with<&Cloth_sample::power, &Cloth_sample::height, &Cloth_sample::open>(
               mean, mean.power + rounded * float3(aside * aside, aside.x * aside.y), path.lift.value + form.rise - hollow - lost, mean.open * (1.0F - grooved))
           * left;
}

// --- [STRINGING]

inline auto Cordage::strung(const Cloth_sample& below, const uint named, const Cut_stretch cut, const Cord_path& path, const float2 point, const metal::float2x2 footprint) const -> Cloth_sample {
    const float edge = 0.5F * footprint_width(footprint);
    const uint entry = (cut.mended() ? cut.cord : named) - 1U;
    const auto seen = [&] {
        const Cloth_sample cord = cords.first[entry].sampled(*this, path, cut, point, footprint);
        return stacked(below, with<&Cloth_sample::open>(cord, cord.open * (1.0F - fiber_horizon(path.sunk, path.pitch))) * smoothstep(-edge, edge, path.left), footprint);
    };
    return entry < cords.count && path.left.value > -edge ? seen() : below;
}

inline auto material_course::stride(const float3 scale) const -> float {
    const Steps<field_rows_limit> steps(metal::subsat(points.count, 3U));
    const auto measured = [&](const uint index, const float held) { return held + metal::distance(scale * point(index + 1U), scale * point(index + 2U)); };
    return fold(steps, 0.0F, measured) / float(metal::max(steps.count, 1U));
}

inline auto material_course::met(const float2 place, const float3 scale, const float half_width, const float round, const float ground, const Course_view held) const -> Course_view {
    constexpr uint chords = 2U;
    const auto passed = [&](const uint chord) {
        const uint first = chord / chords;
        const float3 whole = (point(first) + 4.0F * point(first + 1U) + point(first + 2U)) / 6.0F;
        const auto halfway = [&] { return (point(first) + 23.0F * (point(first + 1U) + point(first + 2U)) + point(first + 3U)) / 48.0F; };
        return scale * (chord % chords > 0U ? halfway() : whole);
    };
    return fold(Steps<chords * field_rows_limit>(chords * metal::subsat(points.count, 3U)), held, [&](const uint index, const Course_view above) -> Course_view {
        const float3 from = passed(index);
        const float3 span = passed(index + 1U) - from;
        const float2 apart = place - from.xy;
        const float2 local(apart.x - round * metal::rint(safe_div(apart.x - 0.5F * span.x, round)), apart.y);
        const float share = metal::saturate(safe_div(metal::dot(local, span.xy), metal::length_squared(span.xy)));
        const float height = from.z + share * span.z;
        const float cover = metal::smoothstep(-0.5F, 0.5F, 1.0F - metal::distance(local, share * span.xy) / half_width) * metal::smoothstep(-half_width, 0.0F, height - ground);
        const bool shown = cover > 0.5F && (above.cover <= 0.5F || height > above.height);
        return {metal::max(above.cover, cover), shown ? height : above.height, shown ? safe_normalize(span.xy) : above.way};
    });
}

MEANING("Mean view of a box about its middle. Threads share the places where the course has the same dimensions across the group") template <uint Places, typename Met, typename... Dimensions>
static inline auto course_mean(const float2 box, const Met met, const Dimensions... dimensions) -> Course_view {
    const auto same = [](const auto size) { return metal::simd_all(metal::all(size == metal::simd_broadcast_first(size))); };
    const bool together = same(box) && (same(dimensions) && ...);
    const Worker worker = together ? Worker::active() : Worker{0U, 1U};
    const float4 part = fold_share<Places>(Places, worker, float4(0.0F), [&](const uint index, const float4 held) {
        const Course_view own = met(box * (fibonacci_point(index, Places, float2(0.5F)).square.yx - 0.5F));
        const float2 doubled = rotation(own.way) * own.way;
        return held + own.cover * float4(1.0F, own.height, doubled);
    });
    const float4 sum = together ? metal::simd_sum(part) : part;
    return {sum.x / float(Places), safe_div(sum.y, sum.x), safe_div(sum.zw, float2(sum.x))};
}

inline auto material_course::crown(const float stride, const float thickness) const -> Strand_crown {
    const uint highest = fold(Steps<field_rows_limit>(points.count), 0U, [&](const uint index, const uint held) { return point(index).z > point(held).z ? index : held; });
    return {(float(highest) - 1.0F) * stride, (points.count > 0U ? point(highest).z + 0.5F : 0.0F) * thickness, float(points.count) * stride, highest};
}

template <typename Placed>
[[gnu::always_inline]] inline auto Cordage::strung(
    const Cloth_sample below, const uint named, const material_course course, const Placed placed, const float stride, const Cord_path& path, const float2 point, const metal::float2x2 footprint) const
    -> Cloth_sample {
    return by_reference([&]() __attribute__((always_inline)) -> Cloth_sample {
        constexpr uint window = 4U;
        const uint spans = metal::subsat(course.points.count, 3U);
        const auto threaded = [&] {
            const device material_cord& cord = cords.first[named - 1U];
            const Cord_form form = cord.formed();
            const material_yarn yarn = cord.whole(form);
            const float flatness = 1.0F - cord.compression;
            const float thickness = 2.0F * form.rise;
            const float pixel = footprint_width(footprint);
            const float reach = 0.5F * yarn.diameter * (1.0F + yarn.looseness) * metal::rsqrt(flatness) + pixel;
            const auto drawn = [&](const uint index, const Cloth_sample stack) {
                const uint start = index * window;
                const uint length = metal::min(window, spans - start);
                const auto corners = collected<window + 3U>([&](const uint corner) -> float3 { return placed(course.point(start + metal::min(corner, length + 2U))); });
                const float4 box = fold(Steps<window + 3U>(), float4(INFINITY, INFINITY, -INFINITY, -INFINITY), [&](const uint corner, const float4 held) {
                    return float4(metal::min(held.xy, corners[corner].xy), metal::max(held.zw, corners[corner].xy));
                });
                const auto curve = [&](const Dual<2> t) __attribute__((always_inline)) -> Yarn_crest {
                    const uint first = metal::min(uint(metal::max(t.value - float(start), 0.0F)), length - 1U);
                    const float f = t.value - float(start + first);
                    const metal::float4x3 near(corners[first], corners[first + 1U], corners[first + 2U], corners[first + 3U]);
                    const metal::float3x3 bent = near * Cubic_bspline{}(f);
                    const float3 jerk = near * float4(-1.0F, 3.0F, -3.0F, 1.0F);
                    const auto lane = [&](const int axis) { return t.mapped(bent[0][axis], bent[1][axis], bent[2][axis]); };
                    const auto change = [&](const int axis) { return t.mapped(bent[1][axis], bent[2][axis], jerk[axis]); };
                    return {lane(0), lane(1), lane(2), 0.5F * yarn.diameter, change(0), change(1), change(2)};
                };
                const auto followed = [&]() __attribute__((always_inline)) {
                    const Dual<2> x(0.0F, float2(1.0F, 0.0F));
                    const Dual<2> y(0.0F, float2(0.0F, 1.0F));
                    const Yarn_path found = sample_yarn_crest<2U * window>(curve, x, y, float(start), float(length), stride, flatness, footprint, path.key);
                    const Yarn_path own = with<&Yarn_path::lift>(found, found.lift + path.lift);
                    const Strand_place place{path.key, 0.0F, own.along, own.across.value * metal::sqrt(flatness) / own.radius.value, thickness, false, path.crown};
                    const Yarn_section section = state(cord.strand.breaking, {}, place, own.heading, point, pixel).section(yarn, own, thickness, footprint);
                    const Yarn_section seen = section.covered(smoothstep(-0.5F * yarn.diameter, 0.0F, own.lift - path.ground));
                    const auto shaded = [&] {
                        const float3 color = dyed(yarn, float3(yarn.color), path, path.along + own.along, own.heading, point, pixel);
                        return shade_yarn_section(yarn, seen, color, footprint) * seen.area();
                    };
                    return seen.cover > 0.0F ? stacked(stack, shaded(), footprint) : stack;
                };
                return metal::all(box.xy < reach) && metal::all(box.zw > -reach) ? followed() : stack;
            };
            return fold(Steps<field_rows_limit / window>((spans + window - 1U) / window), below, drawn);
        };
        return named - 1U < cords.count && spans > 0U ? threaded() : below;
    });
}

// --- [PLAITING]

inline auto material_plaiting::form(const uint way) const -> Cord_form {
    const uint named = ways.first[way].cord;
    return named > 0U && named <= cords.count ? cords.first[named - 1U].formed() : Cord_form{};
}

inline auto material_plaiting::strand(const uint way) const -> Strand_way {
    const material_plait_way own = ways.first[way];
    const float rise = form(way).rise;
    return rise * own.pitch > 0.0F
               ? Strand_way{.direction = own.direction, .pitch = own.pitch, .shift = own.shift, .spacing = own.spacing, .members = metal::max(own.grouped, 1U), .rise = rise, .crimp = own.crimp}
               : Strand_way{};
}

inline auto material_plaiting::spacings() const -> metal::array<shading_pattern_steps, 1> {
    const metal::float2x2 cell = strand_crossings(ways.count, [&](const uint way) { return strand(way); }, crossings, Pattern_period{}).repeat();
    return {{{cell[0], cell[1], 0.0F}}};
}

[[gnu::always_inline]] inline auto material_plaiting::operator()(const Surface_state held) const -> Surface_state {
    constexpr uint beside = 6U;
    constexpr float loosest = 1.3F;
    const auto weave = strand_crossings(ways.count, [&](const uint way) { return strand(way); }, crossings, held.period.on(held.stock));
    const auto yarn_of = [&](const uint way) -> const device material_yarn& { return cords.first[ways.first[way].cord - 1U].strand; };
    const float finest = weave.folded(INFINITY, [&](const float least, const uint way, const Strand_way) { return metal::min(least, yarn_of(way).diameter); });
    const float2 highest = weave.folded(float2(0.0F),
        [&](const float2 reached, const uint way, const Strand_way own) { return metal::max(reached, own.rise * float2(1.0F, 3.0F * yarn_of(way).unevenness) + float2(weave.bends(way).y, 0.0F)); });
    const Cordage work = Cordage::of(cords, {}, wear, held, highest, seed);

    const auto near = [&](const float2 point, const metal::float2x2 footprint) {
        const float pixel = footprint_width(footprint);
        const auto reach = [&](const uint way) { return loosest * form(way).breadth + Cordage::gaping(ways.first[way].stretches) + pixel; };
        const auto laid = [&](const Cloth_sample below, const Crossing_strand& strand) {
            const Strand_way own = weave.way_of(strand.way);
            const float2 heading = own.turn()[0];
            const float between = own.members > 1U ? own.spacing : own.pitch;
            const Strand_lap lap = weave.lap(strand.way);
            const float2 home = lap.homed(strand.number);
            const Dual<2> along = strand.along + home.y;
            const Dual<2> lift = strand.met.lift(strand.along);
            const Crossing_contact nearest = strand.met.nearest(strand.along.value);
            const Crossing_contact other = nearest.place == strand.met.before.place ? strand.met.after : strand.met.before;
            const Crossing_contact high = nearest.side > 0.0F ? nearest : other;
            const auto crown = [&]() -> Strand_crown {
                const Strand_way beyond = weave.way_of(high.way);
                const float apart = beyond.pitch / (float(beyond.members) * metal::abs(metal::dot(heading, beyond.turn()[1])));
                return {high.place + home.y, high.lift + own.rise, apart, pcg(uint3(high.way, weave.numbered(high.way, high.number), 14U)).x};
            };
            const Cord_path path{
                .along = along,
                .across = strand.across,
                .heading = heading,
                .lift = lift,
                .sunk = metal::max(own.rise - lift.value, 0.0F),
                .number = home.x,
                .key = pcg(uint4(as_type<uint>(int(home.x)), seed, strand.way, 10U)).x,
                .pitch = between,
                .round = lap.round,
                .crown = high.side > 0.0F ? crown() : Strand_crown{}
            };
            const material_strand_stretch_rows stretches = ways.first[strand.way].stretches;
            const Cut_stretch cut = work.cut(stretches, along, strand.across, 0.5F * between, point);
            return work.strung(below, ways.first[strand.way].cord, cut, work.loosened(stretches, path, 0.5F * between, point), point, footprint);
        };
        return weave.walked<beside>(Cloth_sample{}, weave.stated * point, weave.stated, reach, laid);
    };
    const auto far = [&](const float width) {
        const auto covered = [&](const uint way) __attribute__((always_inline)) {
            const Strand_way own = weave.way_of(way);
            return metal::saturate(2.0F * form(way).mean * float(own.members) / own.pitch);
        };
        return weave.shown(Cloth_sample{}, covered, [&](const Cloth_sample sum, const uint way, const float share) {
            const Strand_way own = weave.way_of(way);
            const float2 heading = own.turn()[0];
            const Cord_path path{.along = metal::dot(weave.stated * held.stock.point.xy, heading), .heading = heading, .key = seed};
            return sum + work.averaged(ways.first[way].cord, path, own.pitch, width) * share;
        });
    };
    return work.laid<true>(held, finest, near, far);
}

// --- [NETTING]

[[gnu::always_inline]] inline auto material_netting::operator()(const Surface_state held) const -> Surface_state {
    constexpr uint kinds = 3U;
    constexpr uint falls = 3U;
    constexpr float swing = 0.35F;
    constexpr float uncut = 0x1p20F;
    constexpr float margin = 2.0F;
    const auto tied = [&]() __attribute__((always_inline)) {
        const Cord_form form = cords.first[0].formed();
        const float thickness = 2.0F * form.rise;
        const auto turn = rotation(heading);
        const float3 half_way = half_mesh();
        const Repeating_lattice lattice = repeating(spacings()[0], held.period.on(held.stock));
        const metal::float2x2 mesh = lattice.cell;
        const float middle = 0.5F * half_way.z / (half_way.y + half_way.z);
        const uint lanes = metal::clamp(doubled, 1U, uint(material_bar_cords));
        const bool torn = tears.stated();
        const float2 clearance = knot.count > 0U ? exit * thickness : float2(0.0F);
        const float highest = fold(Steps<field_rows_limit>(knot.count), form.rise, [&](const uint index, const float most) { return metal::max(most, knot.first[index].crown(1.0F, thickness).top); });
        const Cordage work = Cordage::of(cords, {}, wear, held, float2(highest, 1.5F * cords.first[0].strand.unevenness * thickness), seed);

        const auto torn_at = [&](const float2 place) { return torn ? tears.mean(float3(place, held.stock.point.z), metal::float2x2(thickness)) : uncut; };
        const auto knotted = [&](const int2 site, const bool upper) -> Net_knot {
            const bool apart = upper && upright > 0.0F;
            const uint4 key = pcg(uint4(as_type<uint2>(lattice.wrapped(site)), seed, 11U + uint(apart)));
            const float2 place = mesh * (float2(site) + (apart ? middle : 0.0F)) + unevenness * bar * normal_quantile(unit_draws(key).xy);
            return {place, key, torn_at(place)};
        };
        const auto stepped = [](const uint kind, const bool end) { return end ? int2(kind == 0U, kind == 1U) : int2(0); };
        const auto ending = [&](const uint kind, const bool end) { return float2(stepped(kind, end)) + ((kind < 2U) != end ? middle : 0.0F); };
        const auto knot_at = [&](const uint kind, const bool end, const int2 site) { return knotted(site + stepped(kind, end), (kind < 2U) != end); };

        const auto near = [&](const float2 point, const metal::float2x2 footprint) {
            const float2 place = lattice.inverse * point;
            const float pixel = footprint_width(footprint);

            const auto stretched = [&](const uint index, const Cloth_sample below) {
                const uint kind = index % kinds;
                const uint turned = index / kinds;
                const bool whole_bar = turned == 0U;
                const bool end = !whole_bar && turned % 2U == 0U;
                const float fall = float(metal::subsat(turned, 1U) / 2U);
                const auto above = [&](const float drop) { return int2(metal::rint(place - ending(kind, end) - lattice.inverse * (turn[1] * (0.5F * bar * drop)))); };
                const int2 site = whole_bar ? int2(metal::rint(place - 0.5F * (ending(kind, false) + ending(kind, true)))) : above(fall);
                const Net_knot from = knot_at(kind, end, site);
                const Net_knot to = knot_at(kind, !end, site);
                const bool again = fall > 0.0F && metal::all(above(fall) == above(fall - 1.0F));
                const bool shown = from.clear > 0.0F && (to.clear > 0.0F) == whole_bar && !again && (kind < 2U || upright > 0.0F);
                const float whole = metal::distance(to.place, from.place);
                const float2 way = whole_bar ? to.place - from.place : turn * bearing(M_PI_2_F + swing * normal_quantile(unit_draws(to.key).z)) * whole;
                const float2 left = turn * (clearance * metal::sign(way * turn));
                const float2 span = way - left * (whole_bar ? 2.0F : 1.0F);
                const float length = metal::length(span);
                const auto axes = rotation(safe_normalize(span));
                const float2 local = (point - from.place - left) * axes;
                const Dual<2> along(local.x, axes[0]);
                const auto laid = [&](const uint lane, const Cloth_sample stack) {
                    const Dual<2> share = saturate(along / length);
                    const Dual<2> across(local.y - (float(lane) - 0.5F * float(lanes - 1U)) * parting * thickness, axes[1]);
                    const float beside = 0.5F * metal::max(parting, 1.0F) * thickness;
                    const Cut_stretch cut = whole_bar ? work.cut(stretches, along, across, beside, point) : Cut_stretch{.apart = whole * safe_div(from.clear, from.clear - to.clear) - along};
                    const Cord_path path{
                        .along = along,
                        .across = across - (4.0F * slack * length * metal::dot(axes[1], turn[1])) * share * (1.0F - share),
                        .heading = axes[0],
                        .lift = whole_bar ? 0.0F : thickness,
                        .left = min(along, length - along),
                        .number = float(lanes * kind + lane),
                        .key = branch(from.key.z, material_bar_cords * kind + lane)
                    };
                    return work.strung(stack, 1U, cut, whole_bar ? work.loosened(stretches, path, beside, point) : path, point, footprint);
                };
                const bool met = shown && length > 0.0F && metal::abs(local.x - 0.5F * length) < 0.5F * length + pixel;
                return met ? fold(Steps<material_bar_cords>(lanes), below, laid) : below;
            };
            constexpr uint every = kinds * (1U + 2U * falls);
            const Cloth_sample bars = fold(Steps<every>(torn && torn_at(point) < 2.0F * bar ? every : kinds), Cloth_sample{}, stretched);

            const auto tied_in = [&](const uint phase, const Cloth_sample below) {
                const Net_knot own = knotted(int2(metal::rint(place - (phase > 0U ? middle : 0.0F))), phase > 0U);
                const float2 local = (point - own.place) * turn;
                const auto placed = [&](const float3 at) { return float3(own.place - point + turn * (at.xy * thickness), at.z * thickness); };
                const auto followed = [&](const uint index, const Cloth_sample stack) {
                    const material_course course = knot.first[index];
                    const float stride = course.stride(float3(thickness));
                    return work.strung(
                        stack, 1U, course, placed, stride, {.along = 0.0F, .heading = turn[0], .key = pcg(uint3(own.key.x, index, 1U)).x, .crown = course.crown(stride, thickness)}, point, footprint);
                };
                return own.clear > 0.0F && metal::all(metal::abs(local) < (exit + margin) * thickness + pixel) ? fold(Steps<field_rows_limit>(knot.count), below, followed) : below;
            };
            return knot.count > 0U ? fold(Steps<2U>(upright > 0.0F ? 2U : 1U), bars, tied_in) : bars;
        };
        const auto far = [&](const float) __attribute__((always_inline)) {
            const float2 knots = 2.0F * clearance;
            const float2 box = knots + 2.0F * margin * thickness;
            const float2 slanting = half_way.xy - knots;
            const float standing = metal::max(half_way.z - knots.y, 0.0F);
            const float2 way = safe_normalize(slanting);
            const float step = parting * thickness;
            const float last = float(lanes - 1U);
            const auto bar_cover = [&](const float2 at, const float2 axis, const float span) {
                const float2 local = at * rotation(axis);
                const float lane = metal::clamp(metal::rint(safe_div(local.y, step) + 0.5F * last), 0.0F, last);
                const float across = local.y - step * (lane - 0.5F * last);
                return local.x > 0.0F && local.x < 0.5F * span ? metal::smoothstep(-0.5F, 0.5F, 1.0F - metal::abs(across) / form.mean) : 0.0F;
            };
            const auto tied_in = [&](const float2 place) {
                const Course_view tied_here = fold(Steps<field_rows_limit>(knot.count), Course_view{}, [&](const uint index, const Course_view before) {
                    return knot.first[index].met(place, float3(thickness), form.mean, 0.0F, -uncut, before);
                });
                const float2 corner = metal::abs(place) - 0.5F * knots;
                const float diagonal = bar_cover(corner, way, metal::length(slanting));
                const float overlap = upright > 0.0F ? 0.5F * (diagonal + bar_cover(float2(place.x, corner.y), float2(0.0F, 1.0F), standing)) : diagonal;
                return with<&Course_view::cover>(tied_here, tied_here.cover * (1.0F - overlap));
            };
            const Course_view tying = knot.count > 0U ? course_mean<128U>(box, tied_in, float4(half_way, last), float3(thickness, form.mean, step)) : Course_view{};
            const float strands = metal::min(2.0F * form.mean * float(lanes), 2.0F * form.mean + last * step);
            const float knotted_over = tying.cover * box.x * box.y * (upright > 0.0F ? 2.0F : 1.0F);
            const float covered = strands * (2.0F * metal::length(slanting) + standing) + knotted_over;
            const float shown = safe_div(1.0F, metal::max(metal::abs(metal::determinant(mesh)), covered));
            const auto mean = [&](const float2 axis, const float length) {
                return work.averaged(1U, {.along = 0.0F, .heading = turn * axis, .key = seed}, bar, float(field_rows_limit) * bar) * (strands * length * shown);
            };
            const Cloth_sample knotted_in = work.averaged(1U, {.along = 0.0F, .heading = turn[0], .lift = tying.height, .key = seed}, tying.way, bar, float(field_rows_limit) * bar);
            const Cloth_sample whole_net =
                mean(way, metal::length(slanting)) + mean(float2(-way.x, way.y), metal::length(slanting)) + mean(float2(0.0F, 1.0F), standing) + knotted_in * (knotted_over * shown);
            const Dual<2> left = torn ? plane_field(held.stock, shape_coverage(-tears.edge(held.stock))) : Dual<2>(1.0F);
            return whole_net * left;
        };
        return work.laid<true>(held, cords.first[0].strand.diameter, near, far);
    };
    return cords.count > 0U && bar > 0.0F ? by_reference(tied) : held;
}

// --- [LASHING]

inline auto material_lashing::spacings() const -> metal::array<shading_pattern_steps, 1> { return {{{float2(cord.repeat(), 0.0F), float2(0.0F, spacing), heading + M_PI_2_F}}}; }

[[gnu::always_inline]] inline auto material_lashing::operator()(const Surface_state held) const -> Surface_state {
    const auto tied = [&]() __attribute__((always_inline)) {
        const Cord_form form = cord.formed();
        const float width = 2.0F * form.breadth;
        const float strand = cord.strand.diameter;
        const shading_pattern_steps ties = spacings()[0];
        const Laid_rows rows = Laid_rows::fitted(ties.angle, ties.along.x, ties.up.y, held.period);
        const Surface_state faced = held.with<&Surface_state::stock>(held.site);
        const Cordage work = Cordage::of({}, {}, {}, faced, float2(form.rise, 0.0F), seed);
        const metal::float2x2 steps(held.site.dx.xy, held.site.dy.xy);
        const float2 run = rows.axes[0] * steps;
        const Surface_location pole = held.unit.within;
        const float rate = safe_div(metal::dot(float2(pole.dx.y, pole.dy.y), run), metal::length_squared(run));
        const float middle = metal::dot(held.site.point.xy, rows.axes[0]) - safe_div(pole.point.y, rate);
        const float2 climb = bearing(lean);
        const float tangent = climb.y / climb.x;
        const float half_turns = 0.5F * float(turns);
        const auto tie_at = [&](const float2 point) { return rows.row(point, rows.below(point, 0.0F), 0.5F, seed); };

        const auto near = [&](const float2 point, const metal::float2x2 footprint) {
            const Laid_row tie = tie_at(point);
            const Dual<2> beside(metal::dot(point, rows.axes[0]) - middle, rows.axes[0]);
            const float jitter = stray * width * (2.0F * unit_draws(tie.draw.x, held.element, 1U).x - 1.0F);
            const auto wound = [&](const uint layer) {
                const float side = 1.0F - 2.0F * float(layer);
                const Dual<2> offset = tie.across - jitter - beside * (side * tangent);
                const float slot = metal::floor(offset.value / width + half_turns - 0.5F);
                const Dual<2> lift = layer == 0U && crossed != 0U ? saturate(1.0F - abs(beside) * (tangent / (half_turns * width))) * (2.0F * form.rise) : Dual<2>();
                const auto laid = [&](const float place) {
                    const Cord_path path{
                        .along = tie.along * climb.x + tie.across * (side * climb.y),
                        .across = (offset - (place + 0.5F - half_turns) * width) * climb.x,
                        .heading = rows.axes * float2(climb.x, side * climb.y),
                        .lift = lift,
                        .number = place,
                        .key = pcg(uint3(tie.draw.y, layer, uint(place))).x,
                        .pitch = width
                    };
                    return place >= 0.0F && place < float(turns) ? cord.sampled(work, path, {}, point, footprint) : Cloth_sample{};
                };
                return stacked(laid(slot), laid(slot + 1.0F), footprint);
            };
            return crossed != 0U ? stacked(wound(0U), wound(1U), footprint) : wound(0U);
        };
        const auto far = [&](const float pixel) {
            const float band = outline_coverage(tie_at(held.site.point.xy).across.pulled_back(steps), 2.0F * half_turns * width).value;
            return cord.averaged(work, {.along = 0.0F, .heading = rows.axes[0], .key = seed}, 0.0F, pixel)
                   * metal::mix(metal::min(2.0F * half_turns * width / rows.pitch, 1.0F), band, frequency_clamp(pixel / rows.pitch));
        };
        return work.laid<false>(faced, metal::min(width, strand), near, far).with<&Surface_state::stock>(held.stock);
    };
    return turns > 0U && spacing * cord.strand.diameter > 0.0F ? by_reference(tied) : held;
}

#endif
