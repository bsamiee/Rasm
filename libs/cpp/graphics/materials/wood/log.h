#pragma once

#include "../../shading/primitives.h"
#include "../stage.h"
#include "../structure/layering.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_whorl_branches = 8 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum material_wood : uint32_t { material_wood_grain, material_wood_knot, material_wood_joint, material_wood_rind } material_wood;

typedef enum material_match : uint32_t { material_match_slip, material_match_book, material_match_box, material_match_random, material_match_continuous } material_match;

// --- [CUT]

typedef struct ROLE(finish, 0.3F) material_sawing {
    simd_float2 leaf PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length and width of a leaf of veneer, 0 for a face in one piece") USUAL(0.0F, 3.0F);
    float distance PARAMETER(parameter_unit_meter, 0.0F, 2.0F, "Distance from the pith to the middle of the face") USUAL(0.02F, 0.3F);
    float angle PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Turn of the face away from the rings, 0 flat, 0.79 rift, 1.57 quarter");
    float heading PARAMETER(parameter_unit_radian, -1.5708F, 1.5708F, "Turn of the grain from the length of the board");
    float pitch PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Angle between the face and the stem, 0 along it and 1.57 for end grain");
    float crossing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the boards turned across the others, which shows their ends in the edge of a crossed stack");
    float arc PARAMETER(parameter_unit_per_meter, 0.0F, 100.0F, "Curvature of the path the knife takes, 0 slicing flat and 1 over the distance peeling the log");
    float feed PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Depth from one leaf to the next, or that a peel sinks in one turn") USUAL(0.0003F, 0.006F);
    float stem_scatter PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Height of the stem boards are cut from") USUAL(0.0F, 6.0F);
    float face_scatter PARAMETER(parameter_unit_meter, 0.0F, 2.0F, "Range of their places across the face") USUAL(0.0F, 0.3F);
    float pith_scatter PARAMETER(parameter_unit_meter, 0.0F, 2.0F, "Range of their distances from the pith") USUAL(0.0F, 0.3F);
    float turn_scatter PARAMETER(parameter_unit_radian, 0.0F, 6.2832F, "Range of their directions about the pith");
    material_match match;
    uint32_t seed MEANING("Draw of the boards");
    STAGE
} material_sawing;

// --- [ANATOMY]

typedef struct material_rays {
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Distance from one ray to the next along a line around the stem, 0 for none") USUAL(0.0001F, 0.01F);
    float height PARAMETER(parameter_unit_meter, 0.0F, 5.0F, "Median height along the stem") USUAL(0.0003F, 0.05F);
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Median width around the stem") USUAL(0.00001F, 0.0005F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Halvings and doublings their sizes reach either side of the median") USUAL(0.0F, 1.5F);
} material_rays;

typedef struct material_log_anatomy {
    packed_float3 heartwood COLOR("Mean color of planed heartwood, linear Rec.709");
    packed_float3 sapwood COLOR("Mean color of planed sapwood");
    packed_float3 extractive COLOR("Color of wood soaked in extractives");
    packed_float3 deposit COLOR("Color of the gum, chalk, resin or tyloses in a vessel");
    float earlywood_density PARAMETER(parameter_unit_one, 0.0F, 1.5F, "Density of the wood that opens a year over that of water") USUAL(0.25F, 1.0F);
    float latewood_density PARAMETER(parameter_unit_one, 0.0F, 1.5F, "Density of the wood that closes a year over that of water") USUAL(0.5F, 1.1F);
    float extractive_share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the planed heartwood extractives soak, which its mean color holds") USUAL(0.0F, 0.6F);
    float deposit_share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the depth of a vessel deposits fill");
    float ring PARAMETER(parameter_unit_meter, 0.0001F, 0.1F, "Mean width of a year") USUAL(0.0005F, 0.008F);
    float latewood PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mean share of a year its latewood takes") USUAL(0.05F, 0.7F);
    float onset PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a year over which earlywood turns into latewood") USUAL(0.02F, 0.8F);
    float affinity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the extractives that settle in latewood, whole years taking them at 0");
    float living PARAMETER(parameter_unit_meter, 0.0F, 5.0F, "Width of the sapwood under the bark") USUAL(0.01F, 0.1F);
    float earlywood_vessel PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Median diameter of a vessel, or resin canal, where a year opens") USUAL(0.00002F, 0.0004F);
    float latewood_vessel PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Median diameter of a vessel where a year closes") USUAL(0.00002F, 0.0004F);
    float vessel_spread PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Halvings and doublings their diameters reach either side of the median") USUAL(0.2F, 1.0F);
    float earlywood_crowding PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Vessels on a square millimeter where a year opens") USUAL(1.0F, 200.0F);
    float latewood_crowding PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Vessels on a square millimeter where a year closes") USUAL(1.0F, 200.0F);
    float rows PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Rows of earlywood vessels that open a year, 0 spreading them through it") USUAL(0.0F, 4.0F);
    float spiral PARAMETER(parameter_unit_radian, -0.7854F, 0.7854F, "Mean angle fibers wind about the stem") USUAL(-0.1F, 0.1F);
    float interlock PARAMETER(parameter_unit_radian, 0.0F, 0.7854F, "Angle fibers lean to either side of that mean in turn") USUAL(0.0F, 0.35F);
    float interlock_span PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Growth between two layers leaning the same way") USUAL(0.01F, 0.06F);
    float vessel_disorder PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Farthest a vessel stands from an even grid, in spacings") USUAL(0.1F, 0.3F);
    float vessel_weave PARAMETER(parameter_unit_one, 0.0F, 0.25F, "Distance a vessel weaves aside along the stem, in spacings") USUAL(0.0F, 0.2F);
    material_rays broad_rays;
    material_rays fine_rays;
#ifdef __METAL_VERSION__
    auto zone() const -> float;

    auto porous() const -> float;

    auto opening() const -> struct Vessels;

    auto closing() const -> struct Vessels;

    auto thickening(const float density) const -> float;

    auto tissue(const float ripe) const -> float3;
#endif
} material_log_anatomy;

// --- [TREE]

typedef struct material_branches {
    packed_float3 color COLOR("Color of branch wood soaked in resin");
    float stain PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a knot that resin soaks, half as much at its middle");
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Height between whorls") USUAL(0.2F, 3.0F);
    float stagger PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Departure of a whorl from its height over the spacing") USUAL(0.1F, 0.4F);
    uint32_t count PARAMETER(parameter_unit_one, 0U, 8U, "Branches in a whorl, 0 for a clear stem");
    float size PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Growth of a branch over that of the stem, near 1 for a fork") USUAL(0.05F, 0.3F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Halvings and doublings their sizes reach");
    float rise PARAMETER(parameter_unit_radian, -1.4F, 1.4F, "Angle a branch climbs from level") USUAL(0.1F, 1.2F);
    float lead PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Growth of the stem over that of the tip of a branch, which closes the rings of a knot into arcs") USUAL(0.03F, 0.2F);
    float life PARAMETER(parameter_unit_meter, 0.0F, 5.0F, "Distance along a branch at which it died, its knot being loose beyond") USUAL(0.05F, 0.5F);
    float shed PARAMETER(parameter_unit_meter, 0.0F, 5.0F, "Distance along a branch at which the stem grew over its stump") USUAL(0.1F, 1.0F);
    float collar PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Distance over which rings of stem and branch flow together, over the radius of the knot") USUAL(0.5F, 3.0F);
    float bark PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Bark a loose knot keeps") USUAL(0.0003F, 0.002F);
} material_branches;

typedef struct material_years {
    material_rhythm rhythm MEANING("Years on years, thickness and extent in mean years");
    material_variation latewood MEANING("Share of latewood");
    material_variation extractives MEANING("Load of extractives");
    material_variation density MEANING("Strength of latewood");
} material_years;

typedef struct material_stem {
    material_years years MEANING("Good and bad years");
    material_fold swells MEANING("Undulation of the bark while it grew");
    material_branches branches;
    float radius PARAMETER(parameter_unit_meter, 0.001F, 5.0F, "Radius under the bark") USUAL(0.1F, 0.6F);
    float taper PARAMETER(parameter_unit_one, 0.0F, 0.2F, "Radius lost over height") USUAL(0.003F, 0.03F);
    float eccentricity PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Growth on the favored side over the mean, which moves the pith off center") USUAL(0.0F, 0.3F);
    float sweep PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance the pith strays from a straight line") USUAL(0.002F, 0.05F);
    float sweep_span PARAMETER(parameter_unit_meter, 0.01F, 100.0F, "Height over which it strays") USUAL(0.3F, 4.0F);
} material_stem;

typedef struct material_buds {
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between buds over the bark, 0 for none") USUAL(0.004F, 0.03F);
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the places that hold one");
    float size PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of the dimple a bud leaves in every year") USUAL(0.001F, 0.01F);
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Depth of that dimple") USUAL(0.0005F, 0.01F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Halvings and doublings their sizes reach either side of that width") USUAL(0.0F, 1.0F);
    float core PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Width of the dark pin at its middle over its size");
    float cluster PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Size of the clusters buds gather in, 0 spreading them evenly");
    float clustering PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Contrast between those clusters and clear wood");
    float swelling PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height the years rise where buds crowd, which curls the grain around a cluster") USUAL(0.0F, 0.02F);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Departure of a pin's outline from round, over its size");
} material_buds;

typedef struct material_fibers {
    float bundle PARAMETER(parameter_unit_meter, 0.00001F, 0.01F, "Width of the widest bundle of fibers") USUAL(0.0003F, 0.003F);
    float length PARAMETER(parameter_unit_meter, 0.001F, 1.0F, "Length of a bundle, and of the run a vessel keeps before it weaves aside") USUAL(0.01F, 0.2F);
    float persistence PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Contrast each halving of their width keeps") USUAL(0.4F, 0.8F);
    float contrast PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of density between bundles") USUAL(0.02F, 0.3F);
    float fray PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Distance a bundle strays through the years, which frays their edges on a face") USUAL(0.0F, 0.0005F);
    float swelling PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height solid wood stands above hollow wood once cut") USUAL(0.0F, 0.0001F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness along a cut fiber") USUAL(0.25F, 0.6F);
    float diffuse_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the diffuse light of a cut fiber") USUAL(0.2F, 0.8F);
    float slope PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Root mean square slope across the walls of cut fibers, which stretches a highlight") USUAL(0.05F, 0.6F);
    float luster PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the tilt of the fibers a highlight follows");
    float variety PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of absorption between boards") USUAL(0.0F, 0.3F);
    float soaking PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Spread of extractives between boards") USUAL(0.0F, 0.6F);
    float clouding PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of absorption between clouds inside a board") USUAL(0.0F, 0.2F);
    float cloud PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Width of a cloud") USUAL(0.02F, 0.2F);
    float cloud_length PARAMETER(parameter_unit_one, 0.1F, 100.0F, "Length of a cloud along the stem over its width") USUAL(1.0F, 10.0F);
} material_fibers;

typedef struct material_log_grain {
    material_fold waves MEANING("Waves of the fibers, short along the stem for curl");
    material_buds buds;
    material_fibers fibers;
    float direction PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Direction fibers wave in, 0 around the stem for curl and 1.57 outward for quilt");
} material_log_grain;

typedef struct ROLE(substance, 0.3F) material_log {
    material_log_anatomy wood;
    material_stem stem;
    material_log_grain grain;
    uint32_t trees PARAMETER(parameter_unit_one, 0U, 1000000U, "Further trees the boards come from");
    uint32_t seed MEANING("Draw of the trees");
#ifdef __METAL_VERSION__
    auto grown(const struct Surface_state held) const -> struct Grown;
#endif
    STAGE
} material_log;

#ifdef __METAL_VERSION__

#include "../../shading/pigment.h"
#include "../structure/relief.h"
#include "../structure/strands.h"

constexpr constant float wall_density = 1.54F;
constexpr constant float cellulose_index = 1.53F;
constexpr constant float vessel_element = 0.0005F;

// --- [SECTION]

struct Grain_point {
    Dual<2> growth;
    Dual<2> along;
    Dual<2> across;
    Dual<2> through;

    auto section() const -> float2 { return float2(across.value, through.value); }

    auto pixel() const -> float { return metal::max(metal::length(across.slope), metal::length(through.slope)); }

    auto location() const -> Surface_location {
        const metal::float2x3 steps = metal::transpose(metal::float3x2(along.slope, across.slope, through.slope));
        return {float3(along.value, section()), steps[0], steps[1]};
    }

    auto leaning(const float lean, const float reference) const -> Grain_point {
        const Dual<2> shift = (along - reference) * lean;
        const float2 outward = safe_normalize(section());
        return {growth, along, across - shift * outward.y, through + shift * outward.x};
    }
};

struct Stem_point {
    Dual<3> growth;
    Dual<3> along;
    Dual<3> across;
    Dual<3> through;
    float knot = 0.0F;
    float bark = 0.0F;
    float resin = 0.0F;

    auto on(const Surface_location face) const -> Grain_point { return {::along(growth, face), ::along(along, face), ::along(across, face), ::along(through, face)}; }
};

struct Opening {
    float share = 0.0F;
    Dual<2> depth = 0.0F;

    friend auto operator*(const Opening a, const float weight) -> Opening { return {a.share * weight, a.depth * weight}; }

    friend auto operator+(const Opening a, const Opening b) -> Opening { return {a.share + b.share, a.depth + b.depth}; }
};

struct Fibers {
    Grain_point wound;
    Dual<2> bundle;
    float3 heading;
    float3 outward;
};

struct Closing {
    Step_shape shape;
    float share;

    static auto of(const float share, const float onset) -> Closing {
        const float span = metal::max(metal::min(onset, 2.0F * metal::min(share, 1.0F - share)), FLT_EPSILON);
        const float start = 1.0F - share - 0.5F * span;
        return {{start, start + span}, share};
    }

    auto at(const float place) const -> float { return shape.integral(metal::fract(place)).z; }

    auto averaged(const Dual<2> place) const -> Dual<2> {
        constexpr float ramp = 12.0F;
        const float width = metal::max(metal::length(place.slope), FLT_EPSILON);
        const auto summed = [&](const float to) { return metal::floor(to) * float4(shape.integral(1.0F).xy, 0.0F, 0.0F) + shape.integral(metal::fract(to)); };
        const float4 mean = (summed(place.value + 0.5F * width) - summed(place.value - 0.5F * width)) / width;
        const float2 slope = place.slope * mean.z;
        const float lost = metal::max(mean.y - mean.x * mean.x, 0.0F);
        return {mean.x, slope, metal::float2x2(0.0F), lost, metal::max(ramp * lost - metal::length_squared(slope), 0.0F)};
    }
};

struct Year {
    Dual<2> place;
    Dual<2> late;
    float share;
    float width;
    float resolved;
    float4 grade;
};

struct Grown {
    Surface_state state;
    Grain_point grain;
    Dual<2> density;
    Opening pore;
    float solid;

    auto softness() const -> Dual<2> { return Dual<2>(1.0F) - density; }

    auto resurfaced(const Surface_state next) const -> Grown { return {next, grain, density, pore, solid}; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LIGHT]

static inline auto fourth_mean(const float a, const float b, const float share) -> float {
    const float2 squared(a * a, b * b);
    return metal::sqrt(metal::sqrt(metal::mix(squared.x * squared.x, squared.y * squared.y, share)));
}

static inline auto lumen_mouth(const float slant, const float depth) -> float { return metal::mix(1.0F / (1.0F + 4.0F * depth), M_2_PI_F, slant); }

static inline auto lumen_light(const float3 wall, const float mouth) -> float3 { return wall * mouth / (1.0F - wall * (1.0F - mouth)); }

static inline auto between_lumens(const float3 mean, const float mouth, const float open, const float dark) -> float3 {
    const float3 linear = 1.0F - open + open * (1.0F - dark) * mouth + mean * (1.0F - mouth);
    return 2.0F * mean / (linear + metal::sqrt(metal::max(linear * linear - 4.0F * (1.0F - open) * (1.0F - mouth) * mean, 0.0F)));
}

// --- [CUTTING]

inline auto material_sawing::operator()(const Surface_state held) const -> Surface_state {
    const Surface_location face = held.stock;
    const bool drawn = match == material_match_random;
    const bool2 leaved = leaf > 0.0F;
    const float2 cell = metal::select(float2(0.0F), metal::floor(face.point.xy / leaf), leaved);
    const float2 odd = cell - 2.0F * metal::floor(0.5F * cell);
    const float2 facing = 1.0F - 2.0F * odd * float2(match == material_match_box, match == material_match_box || match == material_match_book);
    const uint key = drawn ? hashed(int4(int2(cell), as_type<int>(held.element), 0), seed).x : held.element;
    const float4 place = float4(stem_scatter, face_scatter, pith_scatter, turn_scatter) * (unit_draws(int4(as_type<int>(key), 0, 0, 0), seed) - float4(0.0F, 0.5F, 0.5F, 0.5F));
    const auto grained = rotation(-heading);
    const auto spread = [&](const float2 step) { return grained * (facing * step); };
    const float2 local = spread(face.point.xy - metal::select(float2(0.0F), (cell + 0.5F) * leaf, leaved));

    const float run = local.y + place.y;
    const float turn = run * arc;
    const float2 outward = bearing(M_PI_2_F - turn);
    const float2 onward(outward.y, -outward.x);
    const float height = face.point.z - feed * turn / math_tau;
    const float2 path = run * safe_div(metal::sin(0.5F * turn), 0.5F * turn, 1.0F) * bearing(-0.5F * turn) + height * outward;
    const float2 stride = (1.0F + arc * height) * onward - (feed * arc / math_tau) * outward;
    const float2 lean = bearing(pitch + M_PI_2_F * float(unit_draws(int4(as_type<int>(key), 1, 0, 0), seed).x < crossing));
    const auto skew = rotation(angle);
    const auto azimuth = rotation(place.w);
    const float radial = distance + place.z - feed * (cell.x + 2.0F * cell.y) * float(!drawn);
    const auto seated = [&](const float2 along, const float2 path_step, const float2 middle) {
        const float3 step(along.x, path_step);
        return float3(step.x * lean.x - step.z * lean.y, azimuth * (skew * float2(step.y, step.x * lean.y + step.z * lean.x) + middle));
    };
    const auto carried = [&](const float3 step) {
        const float2 travel = spread(step.xy);
        return seated(travel, travel.y * stride + step.z * outward, float2(0.0F));
    };
    const float3 point = seated(local, path, float2(0.0F, radial)) + float3(place.x, 0.0F, 0.0F);
    return held.with<&Surface_state::stock, &Surface_state::element>(Surface_location{point, carried(face.dx), carried(face.dy)}, key);
}

// --- [GROWTH]

static inline auto budded(const material_buds buds, const Stem_point stem, const float radius, const float pixel, const uint field) -> Stem_point {
    const float count = metal::max(metal::rint(math_tau * radius / buds.spacing), 3.0F);
    const Dual<3> around = turn(stem.across, stem.through) * count;
    const Dual<3> along = stem.along / buds.spacing;
    const float2 first = metal::floor(float2(along.value, around.value) - 0.5F);
    const float3 spot(stem.along.value, safe_normalize(float2(stem.across.value, stem.through.value)) * radius);
    const float clustering = buds.cluster > 0.0F ? buds.clustering : 0.0F;
    const auto crowded = gradient_noise(field).scaled(safe_div(1.0F, buds.cluster))(spot);
    const float2 tangent = float2(spot.z, -spot.y) / radius;
    const float likely = buds.share * metal::exp(clustering * (crowded.value / noise_deviation - 0.5F * clustering));
    const float lobed = buds.raggedness > 0.0F ? buds.raggedness * gradient_noise(branch(field, 1U)).scaled(2.0F / buds.size)(spot).value / noise_deviation : 0.0F;
    const auto swollen = [&] {
        const float stretch = radius / metal::max(metal::length(float2(stem.across.value, stem.through.value)), FLT_EPSILON);
        const float3 grade = crowded.slope * float3(1.0F, stretch, stretch) * (clustering / noise_deviation);
        const Dual<3> near = (stem.along - stem.along.value) * grade.x + (stem.across - stem.across.value) * grade.y + (stem.through - stem.through.value) * grade.z;
        return with<&Stem_point::growth>(stem, stem.growth + buds.swelling * (1.0F - 1.0F / (1.0F + likely * exp(near))));
    };
    return fold(Steps<4U>(), buds.swelling > 0.0F ? swollen() : stem, [&](const uint index, const Stem_point held) {
        const float2 cell = first + float2(index & 1U, index >> 1U);
        const float4 draw = unit_draws(int4(int(cell.x), int(cell.y - count * metal::floor(cell.y / count)), 0, 0), field);
        const float size = metal::exp2(buds.spread * triangular_quantile(draw.z));
        const auto offset = [&](const Dual<3> axis, const float corner, const float shift) { return (axis - (corner + 0.25F + 0.5F * shift)) * (2.0F * buds.spacing / (buds.size * size)); };
        const auto dimpled = [&]() -> Stem_point {
            const Dual<3> u = offset(along, cell.x, draw.x);
            const Dual<3> v = offset(around, cell.y, draw.y);
            const Dual<3> apart = squared(u) + squared(v);
            const float rim = (buds.core * (1.0F + lobed) - metal::sqrt(apart.value)) * 0.5F * buds.size * size;
            const float pin = buds.core > 0.0F ? metal::saturate(0.5F + rim / pixel) : 0.0F;
            const Dual<3> parting = exp(-apart);
            const Dual<3> aside = v * parting * (0.5F * buds.size * size);
            return {held.growth + parting * (buds.depth * size), held.along, held.across + aside * tangent.x, held.through + aside * tangent.y, held.knot, held.bark, metal::max(held.resin, pin)};
        };
        return draw.w * (1.0F + likely) < likely ? dimpled() : held;
    });
}

static inline auto branched(const material_branches set, const Stem_point stem, const float eccentricity, const Surface_location stock, const uint field) -> Stem_point {
    constexpr float influence = 5.0F;
    const float2 climb = bearing(set.rise);
    const float tallest = set.size * metal::exp2(set.spread) * (1.0F + influence * set.collar);
    const float reached = metal::length(float2(stem.across.value, stem.through.value));
    const int first = int(metal::floor((stem.along.value - reached * climb.y / climb.x) / set.spacing - 0.5F));
    return fold(Steps<2U>(), stem, [&](const uint next, const Stem_point below) {
        const int whorl = first + int(next);
        const float4 shared = unit_draws(int4(whorl, 0, 0, 0), field);
        const float base = (float(whorl) + 0.5F + set.stagger * (shared.y - 0.5F)) * set.spacing;
        const bool beside = metal::abs(stem.along.value - base - reached * climb.y / climb.x) < tallest * reached + 0.5F * set.stagger * set.stagger * set.spacing;
        return fold(Steps<material_whorl_branches>(beside ? set.count : 0U), below, [&](const uint limb, const Stem_point held) {
            const float4 draw = unit_draws(int4(whorl, int(limb), 0, 1), field);
            const float2 heading = bearing(math_tau * (shared.x + (float(limb) + 0.5F * draw.x) / float(set.count)));
            const float size = set.size * metal::exp2(set.spread * triangular_quantile(draw.y));
            const float life = set.life * (0.5F + draw.z);
            const float shed = metal::max(set.shed * (0.5F + draw.w), life);
            const float seat = base + set.stagger * set.stagger * (draw.x - 0.5F) * set.spacing;
            const float growth = size * (climb.x - set.lead);
            const float2 plan = float2(stem.across.value * heading.x + stem.through.value * heading.y, stem.through.value * heading.x - stem.across.value * heading.y);
            const float2 stalk((stem.along.value - seat) * climb.y + plan.x * climb.x, (stem.along.value - seat) * climb.x - plan.x * climb.y);
            const float thick = metal::min(stalk.x, life) * growth;
            const bool present = stalk.x > 0.0F && metal::length(float2(plan.y, stalk.y)) + stalk.y * eccentricity < thick * (1.0F + influence * set.collar) && stalk.x < shed + influence * thick;

            const auto joined = [&]() -> Stem_point {
                const Dual<3> up = stem.along - seat;
                const Dual<3> out = stem.across * heading.x + stem.through * heading.y;
                const Dual<3> side = stem.through * heading.x - stem.across * heading.y;
                const Dual<3> run = up * climb.y + out * climb.x;
                const Dual<3> rise = up * climb.x - out * climb.y;
                const Dual<3> radius = max(length(side, rise) + rise * eccentricity, FLT_EPSILON);
                const Dual<3> reach = min(run, life) * growth;
                const Dual<3> flow = reach * set.collar;
                const bool live = run.value < life;
                const Dual<3> scar = max(run - shed, 0.0F) / reach.value;
                const Dual<3> healed = exp(-squared(scar));
                const Dual<3> beyond = radius - reach;
                const Dual<3> lift = flow.value > 0.0F ? flow * exp(-max(beyond, 0.0F) / flow) * healed * 0.5F : Dual<3>(0.0F);
                const Dual<2> rim = along(length(radius, max(run - (shed - reach.value), 0.0F)) - reach, stock);
                const bool within = run.value < shed && rim.value < 0.0F;
                const float knot = run.value < shed ? coverage(rim).value : 0.0F;
                const float bark = run.value < shed && !live ? coverage(abs(rim - 0.5F * set.bark) - 0.5F * set.bark).value : 0.0F;
                const float ripening = metal::min(radius.value / reach.value, 1.0F);
                const Dual<3> aside = side * squared(reach) / max(squared(side) + squared(rise) * (climb.x * climb.x), squared(reach)) * healed;
                return {
                    !within ? held.growth - lift
                    : live  ? held.growth - lift + beyond / size
                            : radius / size,
                    select(held.along, run, within),
                    select(held.across + aside * heading.y, side, within),
                    select(held.through - aside * heading.x, rise, within),
                    metal::max(held.knot, knot),
                    metal::max(held.bark, bark),
                    metal::max(held.resin, metal::max(knot * set.stain * metal::mix(0.5F, 1.0F, ripening * ripening), bark))
                };
            };
            return present ? joined() : held;
        });
    });
}

static inline auto standing(const material_log tree, const Surface_location at, const uint field) -> Stem_point {
    const material_stem stem = tree.stem;
    const metal::float2x3 pixel(at.dx, at.dy);
    const Dual<3> x = Dual<3>::variable(at.point.x, 0);
    const Place<1, 3, true> height{{{{x * (1.0F / stem.sweep_span), Dual<3>()}}}, pixel, int2(0), 0U, 0U};
    const auto strayed = [&](const int axis) { return Dual<3>::variable(at.point[axis], axis) - gradient_noise(branch(field, uint(axis)))(height) * (stem.sweep / noise_deviation); };
    const Dual<3> y = strayed(1);
    const Dual<3> z = strayed(2);
    const Strata_point solid{y, z, x, 0.0F, pixel};
    const auto risen = [&](const material_fold wave, const uint index) { return unfolded(wave, solid, branch(field, index)).depth - solid.depth; };
    const Dual<3> radius = max(length(y, z), FLT_EPSILON);
    const Dual<3> ring = radius + y * stem.eccentricity + risen(stem.swells, 3U) * min(radius / stem.swells.wavelength, 1.0F);
    const Stem_point clear{ring, x, y, z};
    const Stem_point dimpled =
        metal::min3(tree.grain.buds.share, tree.grain.buds.spacing, tree.grain.buds.size) > 0.0F ? budded(tree.grain.buds, clear, stem.radius, at.footprint(), branch(field, 4U)) : clear;
    const Dual<3> scale = dimpled.growth / radius;
    const Dual<3> wave = risen(tree.grain.waves, 5U) / radius;
    const float2 way = bearing(tree.grain.direction);
    const Stem_point waved{dimpled.growth + x * stem.taper, x, y * scale + (y * way.y + z * way.x) * wave, z * scale + (z * way.y - y * way.x) * wave, 0.0F, 0.0F, dimpled.resin};
    return stem.branches.count > 0U ? branched(stem.branches, waved, stem.eccentricity, at, branch(field, 6U)) : waved;
}

// --- [VESSELS]

struct Vessels {
    float diameter;
    float crowding;
    float spread;
    float disorder;
    float weave;

    auto pitch() const -> float { return metal::sqrt(1.0e-6F / crowding); }

    auto share() const -> float { return M_PI_4_F * 1.0e+6F * diameter * diameter * bounded_moment(2.0F * spread) * crowding; }
};

template <typename Present>
static inline auto vessels_cut(const Vessels set, const Grain_point at, const float2 facing, const float run, const uint field, const Present present) -> Opening {
    const float pitch = set.pitch();
    const float slant = metal::length(facing);
    const float2 down = slant > FLT_EPSILON ? facing / slant : float2(0.0F, 1.0F);
    const Dual<2> height = at.across * down.x + at.through * down.y;
    const Dual<2> aside = at.across * down.y - at.through * down.x;
    const float2 width = metal::max(float2(metal::length(aside.slope), metal::length(height.slope)), FLT_EPSILON * pitch);
    const float2 place = at.section();
    const float2 first = metal::floor(place / pitch - 0.5F);
    return fold(Steps<4U>(), Opening{}, [&](const uint index, const Opening held) {
        const float2 cell = first + float2(index & 1U, index >> 1U);
        const metal::float2x4 draw = paired_draws(hashed(int4(int2(cell), 0, 0), field));
        const float2 middle = (cell + 0.5F + set.disorder * (2.0F * draw[0].xy - 1.0F) + set.weave * bearing(math_tau * (at.along.value / run * (0.5F + draw[1].x) + draw[1].y))) * pitch;
        const float2 apart = place - middle;
        const float2 local(apart.x * down.y - apart.y * down.x, metal::dot(apart, down));
        const float radius = 0.5F * set.diameter * metal::exp2(set.spread * triangular_quantile(draw[0].z));
        const bool touched = metal::all(metal::abs(local) < radius + 0.5F * width) && draw[0].w < present(metal::length(middle) - metal::length(place));
        const auto cut = [&]() -> Opening {
            const auto area = [&](const float2 to) {
                const float2 reached = metal::clamp(to / radius, -1.0F, 1.0F);
                return 0.5F * radius * radius * (reached * metal::sqrt(1.0F - reached * reached) + metal::asin(reached));
            };
            const float2 levels = area(local.y + float2(-0.5F, 0.5F) * width.y);
            const float chord = metal::clamp((levels.y - levels.x) / width.y, 0.0F, radius);
            const float2 edges = local.x + float2(-0.5F, 0.5F) * width.x;
            const float2 ends = metal::clamp(edges, -chord, chord);
            const float level = metal::clamp(local.y, -radius, radius);
            const float2 walls = area(ends);
            const float2 floors = float2(ends == edges) * metal::max(metal::sqrt(metal::max(radius * radius - ends * ends, 0.0F)) + level, 0.0F);
            const float scale = 1.0F / (width.x * metal::max(slant, set.diameter / vessel_element));
            return {(ends.y - ends.x) / width.x, Dual<2>(metal::max(walls.y - walls.x + level * (ends.y - ends.x), 0.0F) * scale, aside.slope * ((floors.y - floors.x) * scale))};
        };
        return touched ? held + cut() : held;
    });
}

static inline auto vesselled(const material_log_anatomy wood, const Grain_point at, const Year year, const float2 facing, const float run, const uint field) -> Opening {
    const Closing closed = Closing::of(metal::saturate(1.0F - wood.zone() / year.width), wood.onset);
    const float late = metal::mix(1.0F - wood.porous(), closed.averaged(year.place).value, year.resolved);
    const auto population = [&](const Vessels set, const float share, const uint stream, const auto present) -> Opening {
        const float seen = noise_visibility(at.pixel() / set.pitch());
        const Opening mean{set.share() * share, 0.0F};
        return seen * share > 0.0F || (seen > 0.0F && year.resolved > 0.0F) ? vessels_cut(set, at, facing, run, branch(field, stream), present) * seen + mean * (1.0F - seen) : mean;
    };
    const auto after = [&](const float beyond) { return closed.at(year.place.value + beyond / year.width); };
    const Opening wide = wood.earlywood_crowding > 0.0F ? population(wood.opening(), 1.0F - late, 0U, [&](const float beyond) { return 1.0F - after(beyond); }) : Opening{};
    return wood.latewood_crowding * wood.rows > 0.0F ? wide + population(wood.closing(), late, 1U, after) : wide;
}

// --- [RAYS]

static inline auto rays_cut(const material_rays set, const Grain_point at, const uint field) -> Opening {
    constexpr float golden = 0.618034F;
    const float tallest = metal::exp2(set.spread);
    const float pitch = set.pitch / tallest;
    const auto cut = [&] {
        const Dual<2> around = turn(at.across, at.through);
        const float radius = metal::length(at.section());
        const float crowded = metal::max(metal::length(around.slope) * math_tau * radius / pitch, metal::length(at.along.slope) / set.height);
        const float seen = noise_visibility(0.5F * crowded);
        const Opening mean{metal::min(2.0F / 3.0F * set.width * bounded_moment(2.0F * set.spread) / set.pitch, 1.0F), 0.0F};
        const float doublings = metal::log2(metal::max(radius / pitch, 1.0F));
        constexpr float2 shift(0.0F, 0.5F);
        const float2 bands = metal::floor(doublings + shift);
        const float2 births = bands - shift + 0.5F;
        const float2 counts = metal::rint(math_tau * metal::exp2(births));
        const float2 kept = metal::abs(2.0F * (doublings - births));
        const auto near = [&] {
            return fold(Steps<8U>(), Opening{}, [&](const uint index, const Opening held) {
                const uint lane = index & 1U;
                const float count = counts[lane];
                const Dual<2> column = around * count;
                const float arc = math_tau * radius / count;
                const float width = metal::max(metal::length(column.slope) * arc, FLT_EPSILON * pitch);
                const float place = metal::floor(column.value - 0.5F) + float((index >> 1U) & 1U);
                const float wrapped = place - count * metal::floor(place / count);
                const float level = at.along.value / (tallest * set.height) + golden * wrapped;
                const float row = metal::floor(level - 0.5F) + float(index >> 2U);
                const float4 draw = unit_draws(int4(int(wrapped), int(2.0F * bands[lane]) + int(lane), int(row), 0), field);
                const float size = metal::exp2(set.spread * triangular_quantile(draw.z));
                const float rise = (level - row - 0.25F - 0.5F * draw.y) * 2.0F * tallest / size;
                const float reach = 0.5F * set.width * size * metal::max(1.0F - rise * rise, 0.0F);
                const float2 edges = (column.value - place - 0.25F - 0.5F * draw.x) * arc + float2(-0.5F, 0.5F) * width;
                const float2 ends = metal::clamp(edges, -reach, reach);
                const float share = (ends.y - ends.x) / width;
                const float2 walls = metal::max(reach - metal::abs(edges), 0.0F);
                return share > 0.0F && draw.w > kept[lane] ? held + Opening{share, Dual<2>(0.5F * share * reach, column.slope * (arc * (walls.y - walls.x) / width))} : held;
            });
        };
        return seen > 0.0F ? near() * seen + mean * (1.0F - seen) : mean;
    };
    return set.pitch * set.height * set.width > 0.0F ? cut() : Opening{};
}

// --- [FIBERS]

static inline auto spun(const material_log_anatomy wood, const material_fibers fibers, const Stem_point point, const Grain_point straight, const uint field) -> Fibers {
    constexpr float2 staggering(0.618034F, 0.754878F);
    const float3 outward = safe_normalize(point.growth.slope);
    const float3 grained = safe_normalize(metal::cross(point.across.slope, point.through.slope));
    const float layers = safe_div(point.growth.value, wood.interlock_span);
    const float swing = wood.interlock > 0.0F ? wood.interlock * metal::sin(math_tau * (layers + gradient_noise(branch(field, 1U))(layers).value)) : 0.0F;
    const float lean = metal::tan(wood.spiral + swing);
    const float strip = fibers.bundle + metal::tan(metal::abs(wood.spiral) + wood.interlock) * fibers.length;
    const float stagger = metal::dot(metal::floor(straight.section() / strip), staggering);
    const Grain_point wound = straight.leaning(lean, (metal::rint(point.along.value / fibers.length + stagger) - stagger) * fibers.length);
    return {
        wound,
        ruggedness(wound.location(), float3(fibers.length, fibers.bundle, fibers.bundle), fibers.persistence, branch(field, 2U)),
        safe_normalize(grained + lean * metal::cross(outward, grained)),
        outward
    };
}

// --- [YEARS]

inline auto material_log_anatomy::zone() const -> float { return rows > 0.0F ? rows * metal::sqrt(1.0e-6F / earlywood_crowding) : INFINITY; }

inline auto material_log_anatomy::porous() const -> float { return metal::min(zone() / ring, 1.0F); }

inline auto material_log_anatomy::opening() const -> Vessels { return {earlywood_vessel, earlywood_crowding, vessel_spread, vessel_disorder, vessel_weave}; }

inline auto material_log_anatomy::closing() const -> Vessels { return {latewood_vessel, latewood_crowding, vessel_spread, vessel_disorder, vessel_weave}; }

static inline auto dated(const material_log_anatomy wood, const material_years years, const Stem_point point, const Dual<2> stray, const Surface_location at, const uint field) -> Year {
    const float rate = 1.0F / wood.ring;
    const Layer year = layer(years.rhythm,
        Gradings::of(years.latewood, years.extractives, years.density),
        {point.across * rate, point.growth * rate, point.along * rate, point.through * rate, metal::float2x3(at.dx, at.dy)},
        field);
    const float share = metal::saturate(wood.latewood * year.grade.x);
    const Closing closed = Closing::of(share, wood.onset);
    const Dual<2> place = along(year.place, at) + stray * (1.0F / year.thickness);
    const Dual<2> hidden = closed.averaged(Dual<2>(0.0F, 1.0F / FLT_EPSILON));
    return {place, mix(hidden, closed.averaged(place), Dual<2>(year.resolved)), share, year.thickness, year.resolved, year.grade};
}

// --- [TONE]

inline auto material_log_anatomy::thickening(const float density) const -> float {
    const auto absorbing = [](const float dense) { return dense / (wall_density - dense); };
    return absorbing(metal::min(density, 0.5F * (latewood_density + wall_density))) / absorbing(metal::mix(earlywood_density, latewood_density, latewood));
}

inline auto material_log_anatomy::tissue(const float ripe) const -> float3 {
    constexpr float darkest = 0x1p-10F;
    const float open = metal::saturate(metal::mix(closing().share(), opening().share(), porous()));
    const float soaked = ripe * extractive_share;
    const float3 planed = metal::mix(float3(sapwood), float3(heartwood), ripe) - open * deposit_share * float3(deposit);
    const float3 body = between_lumens(metal::max(planed, 0.0F), M_2_PI_F, open, deposit_share);
    const float3 clear = absorption_ratio(metal::clamp((body - soaked * float3(extractive)) / metal::max(1.0F - soaked, darkest), darkest, 1.0F));
    const auto toned = [&](const float3 ratio) {
        return metal::mix(deep_reflectance(ratio * thickening(earlywood_density), float3(1.0F)), deep_reflectance(ratio * thickening(latewood_density), float3(1.0F)), latewood);
    };
    return fold(Steps<3U>(), clear, [&](const uint, const float3 ratio) { return ratio * safe_div(clear, absorption_ratio(toned(ratio)), float3(1.0F)); });
}

inline auto material_log::grown(const Surface_state held) const -> Grown {
    const uint tree = branch(seed, held.element % (metal::min(trees, 1000000U) + 1U));
    const Surface_location at = held.stock;
    const float3 normal = safe_normalize(metal::cross(at.dx, at.dy));
    const Stem_point point = standing(*this, at, tree);
    const Grain_point straight = point.on(at);
    const material_fibers fibers = grain.fibers;
    const Fibers strand = spun(wood, fibers, point, straight, branch(tree, 10U));
    const Year year = dated(wood, stem.years, point, strand.bundle * fibers.fray, at, branch(tree, 11U));

    // --- [CELLS]
    const float2 facing(metal::dot(normal, safe_normalize(point.across.slope)), metal::dot(normal, safe_normalize(point.through.slope)));
    const Dual<2> swerve = strand.bundle * (0.25F * wood.earlywood_vessel);
    const Grain_point bent{straight.growth, straight.along, straight.across - swerve * strand.outward.z, straight.through + swerve * strand.outward.y};
    const Opening ray = rays_cut(wood.broad_rays, bent, branch(tree, 13U)) + rays_cut(wood.fine_rays, bent, branch(tree, 14U));
    const float radiating = metal::saturate(ray.share) * (1.0F - point.knot);
    const Opening cut = vesselled(wood, strand.wound, year, facing, fibers.length, branch(tree, 12U));
    const Opening pore{metal::saturate(cut.share) * (1.0F - radiating), cut.depth * (1.0F - radiating)};

    // --- [COLOR]
    const float3 spot(point.along.value, point.across.value, point.through.value);
    const float cloud = fibers.clouding * gradient_noise(branch(tree, 15U)).scaled(float3(1.0F / fibers.cloud_length, 1.0F, 1.0F) / fibers.cloud)(spot).value / noise_deviation;
    const float2 board = float2(fibers.variety, fibers.soaking) * triangular_quantile(unit_draws(int4(as_type<int>(held.element), 1, 0, 0), tree).xy);
    const float usual = metal::mix(wood.earlywood_density, wood.latewood_density, wood.latewood);
    const float gravity = metal::mix(metal::mix(wood.earlywood_density, wood.latewood_density, year.late.value * year.grade.z), usual, radiating);
    const float solid = metal::saturate(metal::mix(gravity, wood.latewood_density, metal::max(point.knot, radiating)) / wall_density);
    const float ripe = coverage(straight.growth - (stem.radius - wood.living) + cloud * wood.ring, wood.ring).value;
    const float taken = metal::saturate(ripe * wood.extractive_share * year.grade.y * metal::exp(board.y) * metal::mix(1.0F, year.late.value / metal::max(year.share, FLT_EPSILON), wood.affinity))
                        * (1.0F - point.resin);
    const float3 clear = metal::mix(wood.tissue(ripe), absorption_ratio(float3(stem.branches.color)), point.resin) * wood.thickening(gravity) * (1.0F + point.bark);
    const float shade = metal::exp(board.x + cloud + fibers.contrast * strand.bundle.value);
    const float3 tint = metal::mix(deep_reflectance(clear * shade, float3(1.0F)), deep_reflectance(absorption_ratio(float3(wood.extractive)) * shade, float3(1.0F)), taken);

    // --- [SURFACE]
    const float3 axis = safe_normalize(metal::mix(strand.heading, strand.outward, radiating));
    const float dive = metal::dot(axis, normal);
    const float2 climb = at.differential(safe_normalize(metal::cross(normal, axis)));
    const float walls = fibers.slope * (1.0F - solid);
    const float3 tilt = fibers.luster * dive * (axis - dive * normal);
    const float mouth = lumen_mouth(metal::length(facing), safe_div(vessel_element, wood.earlywood_vessel));
    const float3 sawn = metal::mix(tint, lumen_light(tint, lumen_mouth(0.0F, 1.0F)), (1.0F - usual / wall_density) * metal::abs(dive));
    const auto face = with<&metal_surface_properties::base, &metal_surface_properties::ior, &metal_surface_properties::roughness, &metal_surface_properties::diffuse_roughness>(
        held.surface, float4(sawn, 1.0F), cellulose_index, fibers.roughness, fibers.diffuse_roughness);
    const auto lumen = with<&metal_surface_properties::base, &metal_surface_properties::specular, &metal_surface_properties::roughness>(
        face, float4(metal::mix(lumen_light(tint, mouth), float3(wood.deposit), wood.deposit_share), 1.0F), float4(face.specular.rgb, face.specular.a * mouth), 1.0F);
    const auto finished = phase_mixed(roughened(face, walls * walls * float3(climb * climb, climb.x * climb.y), at), lumen, pore.share);
    const Dual<2> relief = (year.late - year.share) * fibers.swelling - pore.depth * (1.0F - wood.deposit_share) + Dual<2>(0.0F, at.differential(tilt));
    const Dual<2> density = mix(year.late + strand.bundle * fibers.contrast, Dual<2>(1.0F), Dual<2>(point.knot));
    return {
        held.with<&Surface_state::surface, &Surface_state::constituent, &Surface_state::pores>(finished, uint(point.knot > 0.5F ? material_wood_knot : material_wood_grain), pore.share).raised(relief),
        straight,
        density,
        pore,
        solid
    };
}

inline auto material_log::operator()(const Surface_state held) const -> Surface_state { return grown(held).state; }

#endif
