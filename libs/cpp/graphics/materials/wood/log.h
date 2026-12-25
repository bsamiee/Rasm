#pragma once

#include "../stage.h"
#include "../structure/layering.h"
#include "../structure/strands.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_whorl_branches = 8, material_ray_sizes = 2 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum material_wood : uint32_t { material_wood_grain, material_wood_knot, material_wood_joint } material_wood;

typedef enum material_match : uint32_t {
    material_match_slip,
    material_match_book,
    material_match_box,
    material_match_random,
    material_match_continuous
} material_match;

// --- [CUT]

typedef struct ROLE(finish, 0.3F) material_sawing {
    simd_float4 scatter MEANING("Range each board draws its place from: meters up the stem, across the face and away from the pith, then radians about it");
    simd_float2 leaf PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length and width of a leaf of veneer, 0 for a face in one piece") USUAL(0.0F, 3.0F);
    float distance PARAMETER(parameter_unit_meter, 0.0F, 2.0F, "Distance from the pith to the middle of the face") USUAL(0.02F, 0.3F);
    float angle PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Turn of the face away from the rings, 0 flat, 0.79 rift, 1.57 quarter");
    float heading PARAMETER(parameter_unit_radian, -1.5708F, 1.5708F, "Turn of the grain from the length of the board");
    float pitch PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Angle between the face and the stem, 0 along it and 1.57 for end grain");
    float arc PARAMETER(parameter_unit_per_meter, 0.0F, 100.0F, "Curvature of the path the knife takes, 0 slicing flat and 1 over the distance peeling the log");
    float feed PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Depth from one leaf to the next, or that a peel sinks in one turn") USUAL(0.0003F, 0.006F);
    material_match match;
    uint32_t seed MEANING("Draw of the boards");
    STAGE
} material_sawing;

// --- [ANATOMY]

typedef struct material_rays {
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Distance from one ray to the next along a line around the stem, 0 for none") USUAL(0.0001F, 0.01F);
    float height PARAMETER(parameter_unit_meter, 0.0F, 5.0F, "Median height along the stem") USUAL(0.0003F, 0.05F);
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Median width around the stem") USUAL(0.00001F, 0.0005F);
} material_rays;

typedef struct material_log_anatomy {
    simd_float4 heartwood COLOR("Color of planed heartwood, linear Rec.709, and the density of its earlywood over that of water");
    simd_float4 sapwood COLOR("Color of planed sapwood, and the density of latewood over that of water");
    simd_float4 extractive COLOR("Color of wood soaked in extractives, and the share of the heartwood it takes");
    simd_float4 deposit COLOR("Color of the gum, chalk or tyloses in a vessel, and the share of its depth they fill");
    material_rays rays MEANING("Broad rays, then the fine ones between them")[material_ray_sizes];
    float ring PARAMETER(parameter_unit_meter, 0.0001F, 0.1F, "Mean width of a year") USUAL(0.0005F, 0.008F);
    float latewood PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mean share of a year its latewood takes") USUAL(0.05F, 0.7F);
    float onset PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a year over which earlywood turns into latewood") USUAL(0.02F, 0.8F);
    float affinity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the extractives that settle in latewood, whole years taking them at 0");
    float living PARAMETER(parameter_unit_meter, 0.0F, 5.0F, "Width of the sapwood under the bark") USUAL(0.01F, 0.1F);
    simd_float2 vessel PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Median diameter of a vessel where a year opens and where it closes") USUAL(0.00002F, 0.0004F);
    simd_float2 crowding PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Vessels, or resin canals, on a square millimeter where a year opens and where it closes") USUAL(1.0F, 200.0F);
    float rows PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Rows of wide vessels that open a year, 0 spreading one size through it") USUAL(0.0F, 4.0F);
    float spiral PARAMETER(parameter_unit_radian, -0.7854F, 0.7854F, "Mean angle fibers wind about the stem") USUAL(-0.1F, 0.1F);
    float interlock PARAMETER(parameter_unit_radian, 0.0F, 0.7854F, "Angle fibers lean to either side of that mean in turn") USUAL(0.0F, 0.35F);
    float interlock_span PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Growth between two layers leaning the same way") USUAL(0.01F, 0.06F);
} material_log_anatomy;

// --- [TREE]

typedef struct material_branches {
    simd_float4 color COLOR("Color of branch wood soaked in resin, and the share of it that color takes from the wood");
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Height between whorls") USUAL(0.2F, 3.0F);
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

typedef struct material_stem {
    material_sequence years MEANING("Good and bad years, thickness and extent in mean years, graded by share of latewood, load of extractives and strength of latewood");
    material_fold swells MEANING("Undulation of the bark while it grew");
    material_branches branches;
    float radius PARAMETER(parameter_unit_meter, 0.001F, 5.0F, "Radius under the bark") USUAL(0.1F, 0.6F);
    float taper PARAMETER(parameter_unit_one, 0.0F, 0.2F, "Radius lost over height") USUAL(0.003F, 0.03F);
    float eccentricity PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Growth on the favored side over the mean, which moves the pith off center") USUAL(0.0F, 0.3F);
    float sweep PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance the pith strays from a straight line") USUAL(0.002F, 0.05F);
    float sweep_span PARAMETER(parameter_unit_meter, 0.01F, 100.0F, "Height over which it strays") USUAL(0.3F, 4.0F);
} material_stem;

typedef struct material_buds {
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between buds over the bark") USUAL(0.004F, 0.03F);
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the places that hold one");
    float size PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of the dimple a bud leaves in every year") USUAL(0.001F, 0.01F);
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Depth of that dimple") USUAL(0.0005F, 0.01F);
    float core PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Width of the dark pin at its middle over its size");
    float cluster PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Size of the clusters buds gather in");
    float clustering PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Contrast between those clusters and clear wood");
} material_buds;

typedef struct material_fibers {
    float bundle PARAMETER(parameter_unit_meter, 0.00001F, 0.01F, "Width of the widest bundle of fibers") USUAL(0.0003F, 0.003F);
    float length PARAMETER(parameter_unit_meter, 0.001F, 1.0F, "Length of a bundle, and of the run a vessel keeps before it weaves aside") USUAL(0.01F, 0.2F);
    float contrast PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of density between bundles") USUAL(0.02F, 0.3F);
    float fray PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Distance a bundle strays through the years, which frays their edges on a face") USUAL(0.0F, 0.0005F);
    float swelling PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height solid wood stands above hollow wood once cut") USUAL(0.0F, 0.0001F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness along a cut fiber") USUAL(0.25F, 0.6F);
    float slope PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Root mean square slope across the walls of cut fibers, which stretches a highlight") USUAL(0.05F, 0.6F);
    float luster PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the tilt of the fibers a highlight follows");
    float variety PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of absorption between boards") USUAL(0.0F, 0.3F);
    float clouding PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of absorption between clouds inside a board") USUAL(0.0F, 0.2F);
    float cloud PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Width of a cloud") USUAL(0.02F, 0.2F);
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

// --- [SECTION]

struct Stem_point {
    Dual<3> growth;
    Dual<3> along;
    Dual<3> across;
    Dual<3> through;
    float knot = 0.0F;
    float bark = 0.0F;
    float pin = 0.0F;
};

struct Grain_point {
    Dual<2> growth;
    Dual<2> along;
    Dual<2> across;
    Dual<2> through;

    auto section() const -> float2 { return float2(across.value, through.value); }

    auto radius() const -> float { return metal::max(metal::length(section()), FLT_EPSILON); }

    auto pixel() const -> float { return metal::max(metal::length(across.slope), metal::length(through.slope)); }

    auto turn() const -> Dual<2> {
        const float squared = radius() * radius();
        return {metal::precise::atan2(through.value, across.value) / math_tau, (across.value * through.slope - through.value * across.slope) / (math_tau * squared)};
    }

    auto leaning(const float lean, const float reference) const -> Grain_point {
        const Dual<2> shift = (along - reference) * lean;
        const float2 outward = section() / radius();
        return {growth, along, across - shift * outward.y, through + shift * outward.x};
    }
};

struct Opening {
    float share = 0.0F;
    Dual<2> depth = 0.0F;

    friend auto operator*(const Opening a, const float weight) -> Opening { return {a.share * weight, a.depth * weight}; }

    friend auto operator+(const Opening a, const Opening b) -> Opening { return {a.share + b.share, a.depth + b.depth}; }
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

// --- [STATISTICS]

static inline auto absorbance(const float3 color) -> float3 { return -metal::log(metal::max(color, FLT_MIN)); }

static inline auto fourth_mean(const float a, const float b, const float share) -> float {
    const float2 squared(a * a, b * b);
    return metal::sqrt(metal::sqrt(metal::mix(squared.x * squared.x, squared.y * squared.y, share)));
}

static inline auto overlap(const float middle, const float width, const float reach) -> float {
    const float2 ends = metal::clamp(middle + float2(-0.5F, 0.5F) * width, -reach, reach);
    return (ends.y - ends.x) / width;
}

static inline auto segment_area(const float2 at, const float radius) -> float2 {
    const float2 held = metal::clamp(at / radius, -1.0F, 1.0F);
    return 0.5F * radius * radius * (held * metal::sqrt(1.0F - held * held) + metal::asin(held));
}

static inline auto risen(const material_fold wave, const Strata_point at, const uint field) -> Dual<3> { return unfolded(wave, at, field).depth - at.depth; }

// --- [CUTTING]

inline auto material_sawing::operator()(const Surface_state held) const -> Surface_state {
    const Surface_location face = held.stock;
    const bool drawn = match == material_match_random;
    const float2 cell = metal::select(float2(0.0F), metal::floor(face.point.xy / leaf), leaf > 0.0F);
    const float2 odd = cell - 2.0F * metal::floor(0.5F * cell);
    const float2 facing = 1.0F - 2.0F * odd * float2(match == material_match_box, match == material_match_box || match == material_match_book);
    const uint key = drawn ? hashed(int4(int2(cell), as_type<int>(held.element), 0), seed).x : held.element;
    const float4 place = scatter * (unit_draws(int4(as_type<int>(key), 0, 0, 0), seed) - float4(0.0F, 0.5F, 0.5F, 0.5F));
    const auto grained = rotation(-heading);
    const auto spread = [&](const float2 step) { return grained * (facing * step); };
    const float2 local = spread(face.point.xy - metal::select(float2(0.0F), (cell + 0.5F) * leaf, leaf > 0.0F));

    const float run = local.y + place.y;
    const float turn = run * arc;
    const float2 outward = bearing(M_PI_2_F - turn);
    const float2 onward(outward.y, -outward.x);
    const float height = face.point.z - feed * turn / math_tau;
    const float2 path = run * safe_div(metal::sin(0.5F * turn), 0.5F * turn, 1.0F) * bearing(-0.5F * turn) + height * outward;
    const float2 stride = (1.0F + arc * height) * onward - (feed * arc / math_tau) * outward;
    const float2 lean = bearing(pitch);
    const auto skew = rotation(angle);
    const auto azimuth = rotation(place.w);
    const float radial = distance + place.z - (drawn ? 0.0F : feed * (cell.x + 2.0F * cell.y));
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
    constexpr float least = 0.6F;
    constexpr float range = 0.8F;
    const float count = metal::max(metal::rint(math_tau * radius / buds.spacing), 3.0F);
    const Dual<3> squared = stem.across * stem.across + stem.through * stem.through;
    const Dual<3> around(metal::precise::atan2(stem.through.value, stem.across.value) * count / math_tau, (stem.across.value * stem.through.slope - stem.through.value * stem.across.slope) * (count / (math_tau * squared.value)));
    const Dual<3> along = stem.along / buds.spacing;
    const float2 first = metal::floor(float2(along.value, around.value) - 0.5F);
    const float3 spot(stem.along.value, float2(stem.across.value, stem.through.value) * (radius * metal::rsqrt(squared.value)));
    const float crowd = gradient_noise(field).scaled(1.0F / buds.cluster)(spot).value / noise_deviation;
    const float likely = buds.share * metal::exp(buds.clustering * (crowd - 0.5F * buds.clustering));
    return fold(Steps<4U>(), stem, [&](const uint index, const Stem_point held) {
        const float2 cell = first + float2(index & 1U, index >> 1U);
        const float4 draw = unit_draws(int4(int(cell.x), int(cell.y - count * metal::floor(cell.y / count)), 0, 0), field);
        const float size = least + range * draw.z;
        const auto offset = [&](const Dual<3> axis, const float corner, const float shift) { return (axis - (corner + 0.25F + 0.5F * shift)) * (2.0F * buds.spacing / (buds.size * size)); };
        const Dual<3> u = offset(along, cell.x, draw.x);
        const Dual<3> v = offset(around, cell.y, draw.y);
        const Dual<3> apart = u * u + v * v;
        const float rim = (buds.core - metal::sqrt(apart.value)) * 0.5F * buds.size * size;
        const float pin = buds.core > 0.0F ? metal::saturate(0.5F + rim / pixel) : 0.0F;
        return draw.w < likely ? Stem_point{held.growth + exp(-apart) * (buds.depth * size), held.along, held.across, held.through, held.knot, held.bark, metal::max(held.pin, pin)} : held;
    });
}

static inline auto branched(const material_branches set, const Stem_point stem, const Surface_location stock, const uint field) -> Stem_point {
    constexpr float influence = 6.0F;
    const Dual<3> x = stem.along;
    const Dual<3> y = stem.across;
    const Dual<3> z = stem.through;
    const int first = int(metal::floor(x.value / set.spacing - 0.5F));
    const float2 climb = bearing(set.rise);
    return fold(Steps<2U * material_whorl_branches>(2U * set.count), stem, [&](const uint index, const Stem_point held) {
        const int whorl = first + int(index & 1U);
        const float limb = float(index >> 1U);
        const float4 shared = unit_draws(int4(whorl, 0, 0, 0), field);
        const float4 draw = unit_draws(int4(whorl, int(index >> 1U), 0, 1), field);
        const float2 heading = bearing(math_tau * (shared.x + (limb + 0.5F * draw.x) / float(set.count)));
        const float size = set.size * metal::exp2(set.spread * triangular_quantile(draw.y));
        const float life = set.life * (0.5F + draw.z);
        const float shed = metal::max(set.shed * (0.5F + draw.w), life);
        const Dual<3> up = x - (float(whorl) + 0.5F + 0.25F * (shared.y + 0.25F * draw.x)) * set.spacing;
        const Dual<3> out = y * heading.x + z * heading.y;
        const Dual<3> side = z * heading.x - y * heading.y;
        const Dual<3> run = up * climb.y + out * climb.x;
        const Dual<3> rise = up * climb.x - out * climb.y;
        const Dual<3> radius = max(length(side, rise), FLT_EPSILON);
        const Dual<3> reach = min(run, life) * (size * (climb.x - set.lead));
        const float blend = set.collar * reach.value / size;
        const bool present = run.value > 0.0F && radius.value < reach.value * influence && run.value < shed + influence * reach.value;

        const auto joined = [&]() -> Stem_point {
            const bool live = run.value < life;
            const bool stump = run.value < shed;
            const Dual<3> scar = max(run - shed, 0.0F) / reach.value;
            const Dual<3> healed = exp(-scar * scar);
            const Dual<3> gap = (reach - radius) / size;
            const Dual<3> open = select(min(gap, 0.0F), gap, stump);
            const Dual<3> share = saturate(open / (2.0F * blend) + 0.5F);
            const Dual<3> merged = held.growth - (share * open + share * (Dual<3>(1.0F) - share) * blend) * healed;
            const Dual<2> rim = along(radius - reach, stock);
            const bool within = stump && rim.value < 0.0F;
            const Dual<3> aside = side * reach * reach / max(side * side + rise * rise * (climb.x * climb.x), reach * reach) * healed;
            return {within && !live ? radius / size : merged,
                select(held.along, run, within),
                select(held.across + aside * heading.y, side, within),
                select(held.through - aside * heading.x, rise, within),
                metal::max(held.knot, stump ? coverage(rim).value : 0.0F),
                metal::max(held.bark, stump && !live ? coverage(abs(rim - 0.5F * set.bark) - 0.5F * set.bark).value : 0.0F),
                held.pin};
        };
        return present ? joined() : held;
    });
}

static inline auto standing(const material_log tree, const Surface_location at, const uint field) -> Stem_point {
    const material_stem stem = tree.stem;
    const metal::float2x3 pixel(at.dx, at.dy);
    const Dual<3> x = Dual<3>::variable(at.point.x, 0);
    const auto strayed = [&](const int axis) {
        const auto height = Place<1, 3, true>{{{{x, Dual<3>(0.0F)}}}, pixel, int2(0), 0U, 0U}.scaled(float2(1.0F / stem.sweep_span));
        return Dual<3>::variable(at.point[axis], axis) - gradient_noise(branch(field, uint(axis)))(height) * (stem.sweep / noise_deviation);
    };
    const Dual<3> y = strayed(1);
    const Dual<3> z = strayed(2);
    const Strata_point solid{y, z, x, 0.0F, pixel};
    const Dual<3> radius = max(length(y, z), FLT_EPSILON);
    const Dual<3> grown = radius + y * stem.eccentricity + x * stem.taper + risen(stem.swells, solid, branch(field, 3U)) * min(radius / stem.swells.wavelength, 1.0F);
    const Stem_point clear{grown, x, y, z};
    const Stem_point dimpled = tree.grain.buds.share > 0.0F ? budded(tree.grain.buds, clear, stem.radius, at.footprint(), branch(field, 4U)) : clear;
    const Dual<3> scale = dimpled.growth / radius;
    const Dual<3> wave = risen(tree.grain.waves, solid, branch(field, 5U)) / radius;
    const float2 way = bearing(tree.grain.direction);
    const Stem_point waved{dimpled.growth, x, y * scale + (y * way.y + z * way.x) * wave, z * scale + (z * way.y - y * way.x) * wave, 0.0F, 0.0F, dimpled.pin};
    return stem.branches.count > 0U ? branched(stem.branches, waved, at, branch(field, 6U)) : waved;
}

// --- [CELLS]

struct Vessels {
    float2 diameter;
    float zone;
    float pitch;
    float length;
    float2 share;

    static auto of(const material_log_anatomy wood, const float length) -> Vessels {
        constexpr float square_millimeter = 1e-6F;
        const float pitch = metal::sqrt(square_millimeter / metal::max(wood.crowding.x, FLT_EPSILON));
        return {wood.vessel, wood.rows > 0.0F ? wood.rows * pitch : INFINITY, pitch, length, M_PI_4_F * wood.vessel * wood.vessel * wood.crowding / square_millimeter};
    }

    auto open(const float since) const -> float { return 1.0F - metal::smoothstep(0.7F, 1.3F, since / zone); }
};

static inline auto vessels_cut(const Vessels set, const Grain_point at, const float2 facing, const float opened, const float year, const uint field) -> Opening {
    constexpr float spread = 0.4F;
    constexpr float weave = 0.2F;
    constexpr float shallowest = 0.6F;
    const float slant = metal::length(facing);
    const float2 down = slant > FLT_EPSILON ? facing / slant : float2(0.0F, 1.0F);
    const Dual<2> height = at.across * down.x + at.through * down.y;
    const Dual<2> aside = at.across * down.y - at.through * down.x;
    const float2 width = metal::max(float2(metal::length(aside.slope), metal::length(height.slope)), FLT_EPSILON * set.pitch);
    const float2 place = at.section();
    const float2 outward = place / at.radius();
    const float2 first = metal::floor(place / set.pitch - 0.5F);
    return fold(Steps<4U>(), Opening{}, [&](const uint index, const Opening held) {
        const float2 cell = first + float2(index & 1U, index >> 1U);
        const metal::float2x4 draw = paired_draws(hashed(int4(int2(cell), 0, 0), field));
        const float2 middle = (cell + 0.25F + 0.5F * draw[0].xy + weave * bearing(math_tau * (at.along.value / set.length * (0.5F + draw[1].x) + draw[1].y))) * set.pitch;
        const float2 apart = place - middle;
        const float2 local(apart.x * down.y - apart.y * down.x, metal::dot(apart, down));
        const float since = opened - metal::dot(apart, outward);
        const float early = set.open(since < 0.0F ? since + year : since);
        const float radius = 0.5F * metal::mix(set.diameter.y, set.diameter.x, early) * metal::exp2(spread * triangular_quantile(draw[0].z));
        const bool touched = radius > 0.0F && metal::all(metal::abs(local) < radius + 0.5F * width);
        const auto cut = [&]() -> Opening {
            const float2 levels = segment_area(local.y + float2(-0.5F, 0.5F) * width.y, radius);
            const float chord = metal::clamp((levels.y - levels.x) / width.y, 0.0F, radius);
            const float2 ends = metal::clamp(local.x + float2(-0.5F, 0.5F) * width.x, -chord, chord);
            const float level = metal::clamp(local.y, -radius, radius);
            const float2 walls = segment_area(ends, radius);
            const float2 inside(local.x - 0.5F * width.x > -chord, local.x + 0.5F * width.x < chord);
            const float2 floors = inside * metal::max(metal::sqrt(metal::max(radius * radius - ends * ends, 0.0F)) + level, 0.0F);
            const float scale = 1.0F / (width.x * metal::max(slant, shallowest));
            return {(ends.y - ends.x) / width.x, Dual<2>(metal::max(walls.y - walls.x + level * (ends.y - ends.x), 0.0F) * scale, aside.slope * ((floors.y - floors.x) * scale))};
        };
        return touched ? held + cut() : held;
    });
}

static inline auto rays_cut(const material_rays set, const Grain_point at, const uint field) -> Opening {
    constexpr float spread = 1.0F;
    constexpr float tallest = 2.0F;
    constexpr float proportion = 4.0F;
    const float span = proportion * set.height;
    const float pitch = set.pitch / tallest;
    const float seen = noise_visibility(0.5F * at.pixel() / pitch);
    const Opening mean{metal::min(2.0F / 3.0F * set.width * bounded_moment(spread) / set.pitch, 1.0F), 0.0F};
    const Dual<2> turn = at.turn();
    const float radius = at.radius();
    const auto near = [&] {
        return fold(Steps<8U>(), Opening{}, [&](const uint index, const Opening held) {
            const float shift = 0.5F * float(index & 1U);
            const float band = metal::floor(at.growth.value / span + shift);
            const float start = (band - shift + 0.5F) * span;
            const float count = metal::max(metal::rint(math_tau * metal::max(start, pitch) / pitch), 4.0F);
            const Dual<2> column = turn * count;
            const float arc = math_tau * radius / count;
            const float width = metal::max(metal::length(column.slope) * arc, FLT_EPSILON * pitch);
            const float place = metal::floor(column.value - 0.5F) + float((index >> 1U) & 1U);
            const int3 key(int(place - count * metal::floor(place / count)), int(2.0F * band) + int(index & 1U), 0);
            const float level = at.along.value / (tallest * set.height) + unit_draws(int4(key, -1), field).x;
            const float row = metal::floor(level - 0.5F) + float(index >> 2U);
            const float4 draw = unit_draws(int4(key.xy, int(row), 0), field);
            const float size = metal::exp2(spread * triangular_quantile(draw.z));
            const float rise = (level - row - 0.25F - 0.5F * draw.y) * 2.0F * tallest / size;
            const float reach = 0.5F * set.width * size * metal::max(1.0F - rise * rise, 0.0F);
            const float side = (column.value - place - 0.25F - 0.5F * draw.x) * arc;
            const bool alive = draw.w > metal::abs(2.0F * (at.growth.value - start) / span);
            const float share = alive ? overlap(side, width, reach) : 0.0F;
            const float2 walls = metal::max(reach - metal::abs(side + float2(-0.5F, 0.5F) * width), 0.0F);
            return share > 0.0F ? held + Opening{share, Dual<2>(0.5F * share * reach, column.slope * (arc * (walls.y - walls.x) / width))} : held;
        });
    };
    return set.pitch <= 0.0F ? Opening{} : seen > 0.0F ? near() * seen + mean * (1.0F - seen) : mean;
}

// --- [YEARS]

static inline auto latewood(const float onset, const Dual<2> place, const float share) -> Dual<2> {
    const float span = metal::max(onset, FLT_EPSILON);
    const float start = 1.0F - share - 0.5F * span;
    const float width = metal::max(metal::length(place.slope), FLT_EPSILON);
    const auto level = [&](const float at) { return metal::smoothstep(start, start + span, metal::fract(at)); };
    const auto total = [&](const float at) {
        const float t = metal::saturate((at - start) / span);
        return span * t * t * t * (1.0F - 0.5F * t) + metal::max(at - start - span, 0.0F);
    };
    const auto summed = [&](const float at) { return metal::floor(at) * total(1.0F) + total(metal::fract(at)); };
    const float2 ends = place.value + float2(-0.5F, 0.5F) * width;
    return {(summed(ends.y) - summed(ends.x)) / width, place.slope * ((level(ends.y) - level(ends.x)) / width)};
}

inline auto material_log::grown(const Surface_state held) const -> Grown {
    const uint tree = branch(seed, held.element % (metal::min(trees, 1000000U) + 1U));
    const Surface_location at = held.stock;
    const float3 normal = safe_normalize(metal::cross(at.dx, at.dy));
    const Stem_point point = standing(*this, at, tree);
    const Grain_point straight{along(point.growth, at), along(point.along, at), along(point.across, at), along(point.through, at)};

    // --- [FIBERS]
    const float3 outward = safe_normalize(point.growth.slope);
    const float3 grained = safe_normalize(metal::cross(point.across.slope, point.through.slope));
    const float swing = wood.interlock > 0.0F ? wood.interlock * metal::sin(math_tau * (point.growth.value / wood.interlock_span + gradient_noise(branch(tree, 11U))(point.growth.value / wood.interlock_span).value)) : 0.0F;
    const float lean = metal::tan(wood.spiral + swing);
    const float block = metal::rint(point.along.value / grain.fibers.length) * grain.fibers.length;
    const Grain_point wound = lean != 0.0F ? straight.leaning(lean, block) : straight;
    const float3 fiber = safe_normalize(grained + lean * metal::cross(outward, grained));
    const Place<3, 2, true> strand{{{{wound.along * (1.0F / grain.fibers.length), wound.across * (1.0F / grain.fibers.bundle), wound.through * (1.0F / grain.fibers.bundle)}}}, metal::float2x2(1.0F), int3(0), 0U, 0U};
    const Dual<2> bundle = fbm(branch(tree, 13U), {2.0F, 0.7F, 2.0F})(strand) * (1.0F / noise_deviation);

    // --- [YEARS]
    const Strata_point years{point.across * (1.0F / wood.ring), point.growth * (1.0F / wood.ring), point.along * (1.0F / wood.ring), point.through * (1.0F / wood.ring), metal::float2x3(at.dx, at.dy)};
    const Layer year = layer(stem.years, years, branch(tree, 10U));
    const float width = year.thickness * wood.ring;
    const float share = metal::saturate(wood.latewood * year.grade.x);
    const Dual<2> frayed = along(year.place, at) + bundle * (grain.fibers.fray / width);
    const Dual<2> late = mix(Dual<2>(share), latewood(wood.onset, frayed, share), Dual<2>(year.resolved));

    // --- [CELLS]
    const Vessels vessels = Vessels::of(wood, grain.fibers.length);
    const float opened = year.place.value * width;
    const float seen = noise_visibility(0.5F * straight.pixel() / vessels.pitch);
    const float early = wood.rows > 0.0F ? metal::mix(metal::min(vessels.zone / wood.ring, 1.0F), vessels.open(opened), year.resolved) : 1.0F;
    const Opening mean{metal::min(metal::mix(vessels.share.y, vessels.share.x, early), 1.0F), 0.0F};
    const float2 facing(metal::dot(normal, safe_normalize(point.across.slope)), metal::dot(normal, safe_normalize(point.through.slope)));
    const Opening cut = seen > 0.0F && mean.share > 0.0F ? vessels_cut(vessels, wound, facing, opened, width, branch(tree, 12U)) * seen + mean * (1.0F - seen) : mean;
    const Opening ray = fold(Steps<material_ray_sizes>(), Opening{}, [&](const uint index, const Opening sum) { return sum + rays_cut(wood.rays[index], straight, branch(tree, 14U + index)); });
    const float radiating = metal::saturate(ray.share) * (1.0F - point.knot);
    const float tissue = 1.0F - radiating;
    const Opening pore{metal::saturate(cut.share) * tissue, cut.depth * tissue};

    // --- [COLOR]
    constexpr float wall_density = 1.5F;
    const float gravity = metal::mix(wood.heartwood.a, wood.sapwood.a, late.value * year.grade.z);
    const float usual = metal::mix(wood.heartwood.a, wood.sapwood.a, wood.latewood);
    const float solid = metal::saturate(metal::mix(gravity, wood.sapwood.a, point.knot) / wall_density);
    const Dual<3> spot[] = {point.along, point.across, point.through};
    const float cloud = grain.fibers.clouding * gradient_noise(branch(tree, 15U)).scaled(float3(0.25F, 1.0F, 1.0F) / grain.fibers.cloud)(float3(spot[0].value, spot[1].value, spot[2].value)).value / noise_deviation;
    const float ripe = coverage(straight.growth - (stem.radius - wood.living) + cloud * wood.ring).value;
    const float soaked = metal::saturate(wood.extractive.a * year.grade.y * metal::mix(1.0F, late.value / metal::max(share, FLT_EPSILON), wood.affinity)) * ripe;
    const float3 body = metal::mix(absorbance(wood.sapwood.rgb), absorbance(wood.heartwood.rgb), ripe) * (gravity / usual);
    const float3 filled = metal::mix(body, absorbance(wood.extractive.rgb), soaked);
    const float resinous = metal::max(point.knot * stem.branches.color.a, point.pin);
    const float3 knotted = metal::mix(filled, absorbance(stem.branches.color.rgb), resinous) * (1.0F + point.bark);
    const float board = grain.fibers.variety * triangular_quantile(unit_draws(int4(as_type<int>(held.element), 1, 0, 0), tree).x);
    const float3 pigment = knotted * metal::exp(board + cloud + grain.fibers.contrast * bundle.value);
    const float3 tint = metal::exp(-pigment);
    const float3 axis = safe_normalize(metal::mix(fiber, outward, radiating));
    const float dive = metal::dot(axis, normal);
    const float hollow = (1.0F - solid) * metal::abs(dive);
    const float3 cavity = tint * tint;
    const float3 lined = metal::mix(cavity, wood.deposit.rgb, wood.deposit.a);
    const float3 color = metal::mix(metal::mix(tint, cavity, hollow), lined, pore.share);

    // --- [SURFACE]
    constexpr float cellulose_ior = 1.53F;
    const float3 aside = safe_normalize(metal::cross(normal, axis));
    const float2 climb(metal::dot(aside, at.dx), metal::dot(aside, at.dy));
    const float walls = grain.fibers.slope * (1.0F - solid);
    const float3 tilt = grain.fibers.luster * dive * (axis - dive * normal);
    auto cut_face = held.surface;
    cut_face.base = float4(color, 1.0F);
    cut_face.ior = cellulose_ior;
    cut_face.roughness = fourth_mean(grain.fibers.roughness, 1.0F, pore.share);
    const Dual<2> relief = (late - share) * grain.fibers.swelling - pore.depth * (1.0F - wood.deposit.a) + Dual<2>(0.0F, float2(metal::dot(tilt, at.dx), metal::dot(tilt, at.dy)));
    const auto finished = roughened(cut_face, walls * walls * float3(climb * climb, climb.x * climb.y), at);
    const Dual<2> density = mix(late + bundle * grain.fibers.contrast, Dual<2>(1.0F), Dual<2>(point.knot));
    return {held.replaced(finished, 1.0F, point.knot > 0.5F ? material_wood_knot : material_wood_grain).with<&Surface_state::pores>(pore.share).raised(relief), straight, density, pore, solid};
}

inline auto material_log::operator()(const Surface_state held) const -> Surface_state { return grown(held).state; }

#endif
