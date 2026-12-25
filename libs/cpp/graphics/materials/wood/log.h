#pragma once

#include "../stage.h"
#include "../structure/layering.h"
#include "../structure/strands.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum material_match : uint32_t { material_match_slip, material_match_book, material_match_box, material_match_random } material_match;

typedef enum material_wood : uint32_t { material_wood_grain, material_wood_knot, material_wood_joint } material_wood;

typedef struct material_sawing {
    simd_float4 scatter MEANING("Range each board draws its place from: meters up the stem, across the face and away from the pith, then radians about it");
    simd_float2 leaf PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length and width of a leaf of veneer, 0 for a face in one piece") USUAL(0.0F, 3.0F);
    float distance PARAMETER(parameter_unit_meter, 0.0F, 2.0F, "Distance from the pith to the middle of the face") USUAL(0.02F, 0.3F);
    float angle PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Turn of the face away from the rings, 0 flat, 0.79 rift, 1.57 quarter");
    float pitch PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Angle between the face and the stem, 0 along it and 1.57 for end grain");
    float arc PARAMETER(parameter_unit_per_meter, 0.0F, 100.0F, "Curvature of the path the knife takes, 0 slicing flat and 1 over the distance peeling the log");
    float feed PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Depth from one leaf to the next, or that a peel sinks in one turn") USUAL(0.0003F, 0.006F);
    material_match match;
    uint32_t seed MEANING("Draw of the boards");
    STAGE
} material_sawing;

typedef struct material_tissue {
    simd_float4 earlywood MEANING("Color of the wood that opens a ring, linear Rec.709, and the share of its volume that is cell wall");
    simd_float4 latewood MEANING("Color of the wood that closes a ring, and the share of its volume that is cell wall");
    simd_float4 sapwood MEANING("Color of the living wood under the bark, and the contrast its rings keep");
    simd_float4 extractive MEANING("Color of the wood soaked in extractives, and the mean share of the rings they fill");
    simd_float4 ray MEANING("Color of a ray, and the roughness of its face");
    simd_float4 knot MEANING("Color of a knot, and the share of it that color takes from the wood");
    float latewood_share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a ring its latewood takes") USUAL(0.05F, 0.7F);
    float onset PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a ring over which earlywood turns into latewood") USUAL(0.02F, 0.8F);
    float heartwood PARAMETER(parameter_unit_meter, -1.0F, 5.0F, "Distance from the pith to the sapwood") USUAL(0.0F, 0.5F);
    float boundary PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance over which heartwood gives way to sapwood") USUAL(0.0005F, 0.01F);
    float depth PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Extra absorption where fibers meet the face end on") USUAL(0.3F, 1.5F);
    float variety PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of absorption between boards") USUAL(0.0F, 0.2F);
    float clouding PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of absorption between clouds inside a board") USUAL(0.0F, 0.2F);
    float cloud PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Size of a cloud across the fibers");
} material_tissue;

typedef struct material_fibers {
    float width PARAMETER(parameter_unit_meter, 0.00001F, 0.01F, "Width of the widest bundle of fibers") USUAL(0.0003F, 0.003F);
    float length PARAMETER(parameter_unit_meter, 0.001F, 1.0F, "Distance along the stem a fiber or vessel lives through") USUAL(0.01F, 0.2F);
    float contrast PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of absorption between bundles") USUAL(0.02F, 0.2F);
    float relief PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Spread of height between cut bundles") USUAL(0.0F, 0.00002F);
    float hardness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of density between bundles, which wear, weather and fire bring out") USUAL(0.05F, 0.3F);
    float ior PARAMETER(parameter_unit_one, 1.0F, 2.5F, "Index of refraction of the cell walls") USUAL(1.5F, 1.56F);
    float swelling PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height solid wood stands above hollow wood after cutting") USUAL(0.0F, 0.0001F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness along a fiber") USUAL(0.25F, 0.6F);
    float slope PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Root mean square slope across the fibers, which stretches a highlight") USUAL(0.05F, 0.4F);
    float luster PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the tilt of the fibers a highlight follows");
    float spiral PARAMETER(parameter_unit_radian, -0.7854F, 0.7854F, "Mean angle fibers wind about the stem") USUAL(-0.1F, 0.1F);
    float interlock PARAMETER(parameter_unit_radian, 0.0F, 0.7854F, "Angle fibers lean to either side of that mean in turn") USUAL(0.0F, 0.35F);
    float interlock_span PARAMETER(parameter_unit_meter, 0.001F, 1.0F, "Growth between two layers leaning the same way") USUAL(0.01F, 0.06F);
} material_fibers;

typedef struct material_vessels {
    simd_float4 content MEANING("Color of what closes a vessel or settles in it, and the share of its depth that fills");
    float pitch PARAMETER(parameter_unit_meter, 0.00001F, 0.1F, "Distance between vessels") USUAL(0.0001F, 0.001F);
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the places that hold one");
    float opening PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Median diameter where a ring opens") USUAL(0.00005F, 0.0004F);
    float closing PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Median diameter where a ring closes") USUAL(0.00002F, 0.0002F);
    float zone PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Growth over which diameters pass from the first to the second, a wide ring keeping the same pores") USUAL(0.0005F, 0.1F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Halvings and doublings the diameters reach");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the light an open vessel returns") USUAL(0.7F, 1.0F);
} material_vessels;

typedef struct material_rays {
    float pitch PARAMETER(parameter_unit_meter, 0.00001F, 0.5F, "Distance between rays around the stem") USUAL(0.0002F, 0.01F);
    float height PARAMETER(parameter_unit_meter, 0.00001F, 5.0F, "Median height along the stem") USUAL(0.0005F, 0.05F);
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Median width around the stem") USUAL(0.00002F, 0.0005F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Halvings and doublings their sizes reach");
    float length PARAMETER(parameter_unit_meter, 0.0001F, 5.0F, "Growth a ray lives through") USUAL(0.01F, 0.1F);
    float stray PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance they bend aside on their way out") USUAL(0.0F, 0.003F);
    float reach PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Growth over which they bend") USUAL(0.005F, 0.05F);
} material_rays;

typedef struct material_swells {
    float amplitude PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Rise of a crest") USUAL(0.0F, 0.005F);
    float width PARAMETER(parameter_unit_meter, 0.0001F, 10.0F, "Distance between crests around the stem, stated at its radius") USUAL(0.01F, 0.3F);
    float length PARAMETER(parameter_unit_meter, 0.0001F, 10.0F, "Distance between crests along the stem") USUAL(0.005F, 1.0F);
    float persistence PARAMETER(parameter_unit_meter, 0.0001F, 10.0F, "Growth through which a crest lasts, no shorter than it is wide") USUAL(0.01F, 1.0F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Amplitude each halving of both distances keeps") USUAL(0.0F, 0.6F);
    uint32_t octaves PARAMETER(parameter_unit_one, 0U, 12U, "Halvings, none leaving the stem round");
} material_swells;

typedef struct material_branches {
    float spacing PARAMETER(parameter_unit_meter, 0.01F, 100.0F, "Height between whorls") USUAL(0.2F, 3.0F);
    uint32_t count PARAMETER(parameter_unit_one, 0U, 8U, "Branches in a whorl, 0 for a clear stem");
    float size PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Growth of a branch over that of the stem, near 1 for a fork") USUAL(0.05F, 0.3F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Halvings and doublings their sizes reach");
    float rise PARAMETER(parameter_unit_radian, -1.4F, 1.4F, "Angle a branch climbs from level") USUAL(0.1F, 1.2F);
    float lead PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Growth of the stem over that of the tip of a branch, which closes the rings of a knot into arcs") USUAL(0.03F, 0.2F);
    float life PARAMETER(parameter_unit_meter, 0.0F, 5.0F, "Distance along a branch at which it died, its knot being loose beyond") USUAL(0.05F, 0.5F);
    float shed PARAMETER(parameter_unit_meter, 0.0F, 5.0F, "Distance along a branch at which the stem grew over its stump") USUAL(0.1F, 1.0F);
    float collar PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Distance over which rings of stem and branch flow together, over the radius of the knot") USUAL(0.3F, 2.0F);
    float bark PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Bark a loose knot keeps") USUAL(0.0003F, 0.002F);
} material_branches;

typedef struct material_buds {
    float spacing PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Distance between buds over the stem") USUAL(0.004F, 0.03F);
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the places that hold one");
    float size PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of the dimple a bud leaves in every ring") USUAL(0.001F, 0.01F);
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Depth of that dimple") USUAL(0.0005F, 0.01F);
    float core PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Width of the dark pin at its middle over its size");
    float cluster PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Size of the clusters buds gather in");
    float clustering PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Contrast between those clusters and clear wood");
} material_buds;

typedef struct material_log {
    material_tissue tissue;
    material_sequence rings MEANING("Yearly growth, its layers graded by width of latewood, load of extractives and tone");
    material_swells swells MEANING("Undulation of the rings");
    material_swells figure MEANING("Waves of the fibers, short along the stem for curl");
    material_fibers fibers;
    material_vessels vessels;
    material_rays rays;
    material_branches branches;
    material_buds buds;
    float figure_angle PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Direction fibers wave in, 0 around the stem for curl and 1.57 outward for quilt");
    float taper PARAMETER(parameter_unit_one, 0.0F, 0.2F, "Radius a stem loses over its height") USUAL(0.003F, 0.03F);
    float sweep PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance the pith strays from a straight line") USUAL(0.002F, 0.05F);
    float sweep_span PARAMETER(parameter_unit_meter, 0.01F, 100.0F, "Height over which it strays") USUAL(0.3F, 4.0F);
    float radius PARAMETER(parameter_unit_meter, 0.001F, 5.0F, "Radius of the stem") USUAL(0.1F, 0.6F);
    uint32_t trees PARAMETER(parameter_unit_one, 1U, 1000000U, "Trees the boards come from");
    uint32_t seed MEANING("Draw of the trees");
#ifdef __METAL_VERSION__
    auto grown(const struct Surface_state held) const -> struct Grown;
#endif
    STAGE
} material_log;

#ifdef __METAL_VERSION__

struct Stem {
    Dual<3> growth;
    Dual<3> along;
    Dual<3> across;
    Dual<3> through;
    float knot = 0.0F;
    float bark = 0.0F;
    float pin = 0.0F;
};

struct Section {
    Dual<2> growth;
    Dual<2> along;
    Dual<2> across;
    Dual<2> through;

    auto radius() const -> float { return metal::max(metal::length(float2(across.value, through.value)), 1e-5F); }

    auto outward() const -> float2 { return float2(across.value, through.value) / radius(); }

    auto pixel() const -> float { return metal::max(metal::length(across.slope), metal::length(through.slope)); }

    auto turn() const -> Dual<2> {
        const float rate = 1.0F / (math_tau * radius() * radius());
        return {metal::precise::atan2(through.value, across.value) / math_tau, (across.value * through.slope - through.value * across.slope) * rate};
    }
};

struct Opening {
    float share = 0.0F;
    Dual<2> depth;

    auto weighed(const float weight) const -> Opening { return {share * weight, depth * weight}; }

    friend auto operator+(const Opening a, const Opening b) -> Opening { return {a.share + b.share, a.depth + b.depth}; }
};

struct Grown {
    Surface_state state;
    Section section;
    Dual<2> density;
    Opening pore;
    float solid;

    auto softness() const -> Dual<2> { return Dual<2>(1.0F) - density; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [STATISTICS]

static inline auto standard_noise(const Noise_point at, const uint field) -> float {
    constexpr float deviation = 0.28F;
    return gradient_noise(at, field) / deviation;
}

static inline auto fourth_mean(const float a, const float b, const float share) -> float {
    const float2 squared(a * a, b * b);
    return metal::sqrt(metal::sqrt(metal::mix(squared.x * squared.x, squared.y * squared.y, share)));
}

static inline auto absorbance(const float3 color) -> float3 { return -metal::log(metal::max(color, FLT_MIN)); }

static inline auto overlap(const float middle, const float width, const float reach) -> float {
    const float2 ends = metal::clamp(middle + float2(-0.5F, 0.5F) * width, -reach, reach);
    return (ends.y - ends.x) / width;
}

static inline auto segment_area(const float2 at, const float radius) -> float2 {
    const float2 held = metal::clamp(at / radius, -1.0F, 1.0F);
    return 0.5F * radius * radius * (held * metal::sqrt(1.0F - held * held) + metal::asin(held));
}

static inline auto drifted(const Dual<3> at, const uint field) -> Dual<3> {
    const float4 noise = gradient_noise_slope(Noise_point(at.value), field);
    return at.mapped(noise.w, noise.x);
}

template <typename State, typename Step>
static inline auto overlapping(const float place, const float span, const State state, const Step step) -> State {
    return fold(0U, 2U, 1U, state, [&](const uint family, const State held) {
        const float shift = 0.5F * float(family);
        const float index = metal::floor(place / span + shift);
        const float offset = place - (index + 0.5F - shift) * span;
        return step(int(2.0F * index) + int(family), offset, metal::abs(2.0F * offset / span), held);
    });
}

// --- [CUTTING]

inline auto material_sawing::operator()(const Surface_state held) const -> Surface_state {
    const Surface_location face = held.stock;
    const bool2 sliced = leaf > 0.0F;
    const float2 cell = metal::select(float2(0.0F), metal::floor(face.point.xy / leaf), sliced);
    const float2 odd = cell - 2.0F * metal::floor(0.5F * cell);
    const float2 facing = 1.0F - 2.0F * odd * float2(match == material_match_box, match == material_match_box || match == material_match_book);
    const uint key = match == material_match_random ? hashed(int4(int2(cell), as_type<int>(held.element), 0), seed).x : held.element;
    const float4 place = scatter * (unit_draws(int4(as_type<int>(key), 0, 0, 0), seed) - float4(0.0F, 0.5F, 0.5F, 0.5F));
    const float2 local = facing * metal::select(face.point.xy, face.point.xy - (cell + 0.5F) * leaf, sliced);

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
    const auto seated = [&](const float3 step) { return float3(step.x * lean.x - step.z * lean.y, skew * float2(step.y, step.x * lean.y + step.z * lean.x)); };
    const float radial = distance + place.z - feed * (cell.x + 2.0F * cell.y) * float(match != material_match_random);
    const auto stemward = [&](const float3 step, const float2 middle) { return float3(step.x, azimuth * (step.yz + middle)); };
    const auto carried = [&](const float3 step) { return stemward(seated(float3(facing.x * step.x, facing.y * step.y * stride + step.z * outward)), float2(0.0F)); };
    return held.with<&Surface_state::stock, &Surface_state::element>(
        Surface_location{stemward(seated(float3(local.x, path)) + float3(place.x, 0.0F, 0.0F), float2(0.0F, radial)), carried(face.dx), carried(face.dy)}, key);
}

// --- [GROWTH]

static inline auto swollen(const material_swells swells, const Dual<3> x, const Dual<3> y, const Dual<3> z, const Dual<3> radius, const float stem, const float pixel, const uint field) -> Dual<3> {
    struct Octave {
        Dual<3> rise;
        float amplitude;
        float frequency;
    };

    const float held = metal::min(swells.width / swells.persistence, 1.0F);
    const Dual<3> ring = (radius * held + stem * (1.0F - held)) / radius;
    const Dual<3> across = y * ring / swells.width;
    const Dual<3> through = z * ring / swells.width;
    const Dual<3> along = x / swells.length;
    const Dual<3> calm = min(radius / swells.width, 1.0F);
    return fold(0U, swells.octaves, 1U, Octave{0.0F, swells.amplitude, 1.0F}, [&](const uint octave, const Octave sum) {
        const float4 noise = gradient_noise_slope(float3(along.value, across.value, through.value) * sum.frequency, branch(field, octave));
        const float seen = noise_visibility(pixel * sum.frequency / metal::min(swells.width, swells.length));
        return Octave{sum.rise + Dual<3>(noise.w, metal::float3x3(along.slope, across.slope, through.slope) * noise.xyz * sum.frequency) * (calm * (sum.amplitude * seen)), sum.amplitude * swells.roughness, 2.0F * sum.frequency};
    }).rise;
}

static inline auto budded(const material_buds buds, const Stem stem, const float radius, const float pixel, const uint field) -> Stem {
    const float count = metal::max(metal::rint(math_tau * radius / buds.spacing), 3.0F);
    const Dual<3> squared = stem.across * stem.across + stem.through * stem.through;
    const Dual<3> around(metal::precise::atan2(stem.through.value, stem.across.value) * count / math_tau, (stem.across.value * stem.through.slope - stem.through.value * stem.across.slope) * (count / (math_tau * squared.value)));
    const Dual<3> along = stem.along / buds.spacing;
    const float2 first = metal::floor(float2(along.value, around.value) - 0.5F);
    const float crowd = gradient_noise(float3(stem.along.value, float2(stem.across.value, stem.through.value) * (radius / metal::sqrt(squared.value))) / buds.cluster, branch(field, 1U));
    const float likely = buds.share * metal::exp(buds.clustering * (3.0F * crowd - 0.35F * buds.clustering));
    return fold(0U, 4U, 1U, stem, [&](const uint index, const Stem held) {
        const float2 cell = first + float2(index & 1U, index >> 1U);
        const float4 draw = unit_draws(int4(int(cell.x), int(cell.y - count * metal::floor(cell.y / count)), 0, 0), field);
        const float size = buds.size * (0.6F + 0.8F * draw.z);
        const auto offset = [&](const Dual<3> axis, const float corner, const float shift) { return (axis - (corner + 0.25F + 0.5F * shift)) * (2.0F * buds.spacing / size); };
        const Dual<3> u = offset(along, cell.x, draw.x);
        const Dual<3> v = offset(around, cell.y, draw.y);
        const Dual<3> apart = u * u + v * v;
        const float pin = metal::saturate(0.5F + (buds.core - metal::sqrt(apart.value)) * 0.5F * size / (pixel + 0.15F * buds.core * size));
        return draw.w < likely ? Stem{held.growth + exp(-apart) * (buds.depth * size / buds.size), held.along, held.across, held.through, held.knot, held.bark, metal::max(held.pin, pin * float(buds.core > 0.0F))} : held;
    });
}

static inline auto branched(const material_branches set, const Stem stem, const Surface_location stock, const uint field) -> Stem {
    const Dual<3> x = stem.along;
    const Dual<3> y = stem.across;
    const Dual<3> z = stem.through;
    const int first = int(metal::floor(x.value / set.spacing - 0.5F));
    const float2 climb = bearing(set.rise);
    return fold(0U, 2U * set.count, 1U, stem, [&](const uint index, const Stem held) {
        const int whorl = first + int(index / set.count);
        const uint limb = index % set.count;
        const float4 shared = unit_draws(int4(whorl, 0, 0, 0), field);
        const float4 draw = unit_draws(int4(whorl, int(limb), 0, 1), field);
        const float2 heading = bearing(math_tau * (shared.x + (float(limb) + 0.6F * (draw.x - 0.5F)) / float(set.count)));
        const float size = set.size * metal::exp2(set.spread * triangular_quantile(draw.y));
        const float life = set.life * (0.5F + draw.z);
        const float shed = metal::max(set.shed * (0.5F + draw.w), life);
        const Dual<3> up = x - (float(whorl) + 0.5F + 0.35F * (shared.y - 0.5F) + 0.1F * (draw.x - 0.5F)) * set.spacing;
        const Dual<3> out = y * heading.x + z * heading.y;
        const Dual<3> side = z * heading.x - y * heading.y;
        const Dual<3> run = up * climb.y + out * climb.x;
        const Dual<3> rise = up * climb.x - out * climb.y;
        const Dual<3> radius = max(length(side, rise), 1e-6F);
        const Dual<3> reach = min(run, life) * (size * (climb.x - set.lead));
        const float blend = set.collar * reach.value / size;
        const bool present = run.value > 0.0F && radius.value < reach.value * (6.0F + set.collar) && run.value < shed + 6.0F * reach.value;

        const auto joined = [&]() -> Stem {
            const Dual<3> scar = max(run - shed, 0.0F) / reach.value;
            const Dual<3> healed = exp(-scar * scar);
            const Dual<3> gap = (reach - radius) / size;
            const Dual<3> open = select(gap, min(gap, 0.0F), run.value > shed);
            const Dual<3> share = saturate(open / (2.0F * blend) + 0.5F);
            const Dual<3> merged = held.growth - (share * open + share * (Dual<3>(1.0F) - share) * blend) * healed;
            const bool live = run.value < life;
            const Dual<2> rim = along(radius - reach, stock);
            const bool within = rim.value < 0.0F && run.value < shed;
            const Dual<3> aside = side * reach * reach / max(side * side + rise * rise * (climb.x * climb.x), reach * reach) * healed;
            const float knot = run.value < shed ? coverage(rim).value : 0.0F;
            const float bark = live || run.value > shed ? 0.0F : coverage(abs(rim - 0.5F * set.bark) - 0.5F * set.bark).value;
            return {within && !live ? radius / size : merged,
                select(held.along, run, within),
                select(held.across + aside * heading.y, side, within),
                select(held.through - aside * heading.x, rise, within),
                metal::max(held.knot, knot),
                metal::max(held.bark, bark),
                held.pin};
        };
        return present ? joined() : held;
    });
}

static inline auto standing(const material_log tree, const Surface_location at, const uint field) -> Stem {
    const float pixel = at.footprint();
    const Dual<3> x = Dual<3>::variable(at.point.x, 0);
    const Dual<3> height = x / tree.sweep_span;
    const Dual<3> y = Dual<3>::variable(at.point.y, 1) - drifted(height, branch(field, 1U)) * tree.sweep;
    const Dual<3> z = Dual<3>::variable(at.point.z, 2) - drifted(height, branch(field, 2U)) * tree.sweep;
    const Dual<3> radius = max(length(y, z), 1e-5F);
    const Dual<3> growth = radius + x * tree.taper + swollen(tree.swells, x, y, z, radius, tree.radius, pixel, branch(field, 3U));
    const Stem clear{growth, x, y, z};
    const Stem dimpled = tree.buds.share > 0.0F ? budded(tree.buds, clear, tree.radius, pixel, branch(field, 4U)) : clear;
    const Dual<3> scale = dimpled.growth / radius;
    const Dual<3> wave = swollen(tree.figure, x, y, z, radius, tree.radius, pixel, branch(field, 5U));
    const float2 way = bearing(tree.figure_angle);
    const Stem figured{dimpled.growth, x, y * scale + (y * way.y + z * way.x) / radius * wave, z * scale + (z * way.y - y * way.x) / radius * wave, 0.0F, 0.0F, dimpled.pin};
    return tree.branches.count > 0U ? branched(tree.branches, figured, at, branch(field, 6U)) : figured;
}

// --- [CELLS]

static inline auto vessels_cut(const material_vessels set, const Section at, const float2 facing, const float opened, const float thickness, const int window, const float near, const uint field) -> Opening {
    constexpr float shallowest = 0.6F;
    const float slant = metal::length(facing);
    const float2 down = slant > FLT_EPSILON ? facing / slant : float2(0.0F, 1.0F);
    const float steep = metal::max(slant, shallowest);
    const Dual<2> height = at.across * down.x + at.through * down.y;
    const Dual<2> aside = at.across * down.y - at.through * down.x;
    const float2 width = metal::max(float2(metal::length(aside.slope), metal::length(height.slope)), 1e-4F * set.pitch);
    const float2 outward = at.outward();
    const float2 place(at.across.value, at.through.value);
    const float2 first = metal::floor(place / set.pitch - 0.5F);
    return fold(0U, 4U, 1U, Opening{}, [&](const uint index, const Opening held) {
        const float2 cell = first + float2(index & 1U, index >> 1U);
        const uint4 words = hashed(int4(int2(cell), window, 0), field);
        const float4 draw = unit_draws(words << 16U);
        const float span = unit_draws(words & 0xFFFF0000U).x;
        const float2 middle = (cell + 0.2F + 0.6F * draw.xy) * set.pitch;
        const float since = opened + metal::dot(middle - place, outward);
        const float diameter = metal::mix(set.opening, set.closing, metal::smoothstep(0.7F, 1.3F, safe_div(since < 0.0F ? since + thickness : since, set.zone, INFINITY)));
        const float tip = near / span;
        const float radius = metal::min(0.5F * diameter * metal::exp2(set.spread * triangular_quantile(draw.z)), 0.6F * set.pitch) * metal::sqrt(metal::saturate(1.0F - tip * tip));
        const float2 apart = place - middle;
        const float2 local(apart.x * down.y - apart.y * down.x, metal::dot(apart, down));
        const bool touched = draw.w < set.share && radius > 0.0F && metal::all(metal::abs(local) < radius + 0.5F * width);
        const auto cut = [&]() -> Opening {
            const float2 levels = segment_area(local.y + float2(-0.5F, 0.5F) * width.y, radius);
            const float chord = metal::clamp((levels.y - levels.x) / width.y, 0.0F, radius);
            const float2 ends = metal::clamp(local.x + float2(-0.5F, 0.5F) * width.x, -chord, chord);
            const float level = metal::clamp(local.y, -radius, radius);
            const float2 walls = segment_area(ends, radius);
            const float2 floors = metal::max(metal::sqrt(metal::max(radius * radius - ends * ends, 0.0F)) + level, 0.0F) * float2(local.x - 0.5F * width.x > -chord, local.x + 0.5F * width.x < chord);
            const float scale = 1.0F / (width.x * steep);
            return {(ends.y - ends.x) / width.x, Dual<2>(metal::max(walls.y - walls.x + level * (ends.y - ends.x), 0.0F) * scale, aside.slope * ((floors.y - floors.x) * scale))};
        };
        return touched ? held + cut() : held;
    });
}

static inline auto rays_cut(const material_rays set, const Section at, const float pixel, const uint field) -> Opening {
    const float seen = noise_visibility(0.5F * pixel / set.pitch);
    const float tallest = set.height * metal::exp2(set.spread);
    const float moment = bounded_moment(set.spread);
    const auto near = [&] {
        const float radius = at.radius();
        const float strayed = set.stray > 0.0F ? set.stray * gradient_noise(float3(0.5F * at.along.value, at.across.value, at.through.value) / set.reach, branch(field, 1U)) : 0.0F;
        const Dual<2> turn = at.turn() + strayed / (math_tau * radius);
        return overlapping(at.growth.value, 2.0F * set.length, Opening{}, [&](const int band, const float, const float distance, const Opening held) {
            const float count = metal::max(metal::rint(math_tau * metal::max((0.5F * float(band) + 0.5F) * 2.0F * set.length, set.pitch) / set.pitch), 4.0F);
            const Dual<2> column = turn * count;
            const Dual<2> row = at.along / tallest;
            const float first = metal::floor(column.value - 0.5F);
            const float arc = math_tau * radius / count;
            const float width = metal::max(metal::length(column.slope) * arc, 1e-7F);
            return fold(0U, 4U, 1U, held, [&](const uint index, const Opening sum) {
                const float place = first + float(index & 1U);
                const int key = int(place - count * metal::floor(place / count));
                const float level = row.value + unit_draws(int4(key, band, 0, 1), field).x;
                const float cell = metal::floor(level - 0.5F) + float(index >> 1U);
                const float4 draw = unit_draws(int4(key, band, int(cell), 0), field);
                const float size = metal::exp2(set.spread * triangular_quantile(draw.z));
                const float rise = (level - cell - 0.25F - 0.5F * draw.y) * 2.0F * tallest / (set.height * size);
                const float reach = 0.5F * set.width * size * metal::max(1.0F - rise * rise, 0.0F);
                const float side = (column.value - place - 0.25F - 0.5F * draw.x) * arc;
                const float share = draw.w > distance ? overlap(side, width, reach) : 0.0F;
                const float2 sides = metal::max(reach - metal::abs(side + float2(-0.5F, 0.5F) * width), 0.0F);
                return share > 0.0F ? sum + Opening{share, Dual<2>(share * 0.5F * reach, column.slope * (arc * (sides.y - sides.x) / width))} : sum;
            });
        });
    };
    const Opening mean{metal::min(2.0F / 3.0F * set.width * set.height * moment / (set.pitch * tallest), 1.0F), 0.0F};
    return seen > 0.0F ? near().weighed(seen) + mean.weighed(1.0F - seen) : mean;
}

static inline auto bundled(const material_fibers set, const Section at, const uint field) -> Dual<2> {
    constexpr uint halvings = 3U;
    constexpr float persistence = 0.7F;
    constexpr float deviation = 0.28F;
    constexpr float energy = 1.0F + persistence * persistence * (1.0F + persistence * persistence);
    const float pixel = at.pixel() / set.width;
    return fold(0U, halvings, 1U, Dual<2>(0.0F), [&](const uint octave, const Dual<2> sum) {
        const float frequency = metal::exp2(float(octave));
        const float gain = metal::powr(persistence, float(octave));
        const float seen = noise_visibility(pixel * frequency);
        const auto drawn = [&] {
            const float4 noise = gradient_noise_slope(float3(at.along.value / set.length * 2.0F, at.across.value / set.width, at.through.value / set.width) * frequency, branch(field, octave));
            return Dual<2>(noise.w, (at.along.slope * (noise.x / set.length * 2.0F) + at.across.slope * (noise.y / set.width) + at.through.slope * (noise.z / set.width)) * frequency) * (gain * seen * metal::rsqrt(energy) / deviation);
        };
        return seen > 0.0F ? sum + drawn() : sum;
    });
}

// --- [WOOD]

static inline auto latewood(const material_tissue tissue, const Dual<2> place, const float share) -> Dual<2> {
    const float onset = metal::max(tissue.onset, 1e-3F);
    const float start = 1.0F - share - 0.5F * onset;
    const float width = metal::max(metal::length(place.slope), 1e-4F);
    const auto level = [&](const float at) { return metal::smoothstep(start, start + onset, at); };
    const auto total = [&](const float at) {
        const float t = metal::saturate((at - start) / onset);
        return onset * t * t * t * (1.0F - 0.5F * t) + metal::max(at - start - onset, 0.0F);
    };
    const auto summed = [&](const float at) { return metal::floor(at) * total(1.0F) + total(metal::fract(at)); };
    const float2 ends = place.value + float2(-0.5F, 0.5F) * width;
    return {(summed(ends.y) - summed(ends.x)) / width, place.slope * ((level(metal::fract(ends.y)) - level(metal::fract(ends.x))) / width)};
}

inline auto material_log::grown(const Surface_state held) const -> Grown {
    const uint tree = trees > 1U ? branch(seed, held.element % trees) : seed;
    const Surface_location at = held.stock;
    const float pixel = at.footprint();
    const float3 normal = safe_normalize(metal::cross(at.dx, at.dy));
    const Stem stem = standing(*this, at, tree);

    // --- [RINGS]
    const Strata_point strata{stem.across, stem.growth, stem.along * (swells.width / swells.length), stem.through, pixel};
    const Layer ring = layer(rings, strata, at, branch(tree, 10U));
    const Dual<2> place = along(ring.place, at);
    const float share = metal::saturate(tissue.latewood_share * metal::mix(1.0F, ring.grade.x, ring.resolved));
    const Dual<2> density = mix(Dual<2>(tissue.latewood_share), latewood(tissue, place, share), Dual<2>(ring.resolved));

    // --- [FIBERS]
    const float3 outward = safe_normalize(stem.growth.slope);
    const float3 grain = safe_normalize(metal::cross(stem.across.slope, stem.through.slope));
    const float leaning = fibers.interlock > 0.0F ? fibers.interlock * metal::sin(math_tau * (stem.growth.value / fibers.interlock_span + gradient_noise(float2(stem.growth.value, 0.1F * stem.along.value) / fibers.interlock_span, branch(tree, 11U)))) : 0.0F;
    const float lean = metal::tan(fibers.spiral + leaning);
    const float3 fiber = safe_normalize(grain + lean * metal::cross(outward, grain));
    const Section section{along(stem.growth, at), along(stem.along, at), along(stem.across, at), along(stem.through, at)};
    const float2 facing(metal::dot(normal, safe_normalize(stem.across.slope)), metal::dot(normal, safe_normalize(stem.through.slope)));

    // --- [CELLS]
    struct Cells {
        Opening pore;
        Dual<2> bundle;
    };

    const float opened = ring.place.value * ring.thickness;
    const float crowding = section.pixel() / vessels.pitch;
    const float seen = noise_visibility(0.5F * crowding);
    const float4 whole = float4(vessels.opening, vessels.closing, metal::min(vessels.zone / rings.thickness, 1.0F), M_PI_4_F * vessels.share * bounded_moment(vessels.spread) / (vessels.pitch * vessels.pitch));
    const float porous = metal::mix(whole.y * whole.y, whole.x * whole.x, metal::mix(whole.z, metal::saturate(1.0F - metal::smoothstep(0.7F, 1.3F, safe_div(opened, vessels.zone, INFINITY))), ring.resolved)) * whole.w;
    const Cells cells = overlapping(stem.along.value, fibers.length, Cells{Opening{metal::min(porous, 1.0F), 0.0F}.weighed(1.0F - seen), 0.0F}, [&](const int window, const float offset, const float near, const Cells sum) {
        const Dual<2> shift = (section.along - (section.along.value - offset)) * lean;
        const float2 radial = section.outward();
        const Section straight{section.growth, section.along, section.across - shift * radial.y, section.through + shift * radial.x};
        const auto cut = [&] { return vessels_cut(vessels, straight, facing, opened, ring.thickness, window, near, branch(tree, 12U)).weighed(seen); };
        const bool open = seen > 0.0F && metal::max(vessels.opening, vessels.closing) > 0.0F;
        return Cells{open ? sum.pore + cut() : sum.pore, sum.bundle + bundled(fibers, straight, branch(branch(tree, 13U), as_type<uint>(window))) * metal::sqrt(1.0F - near)};
    });
    const float gathered = metal::max(1.0F + (1.0F - seen) * cells.bundle.value * metal::rsqrt(metal::max(vessels.share * crowding, 1.0F)), 0.0F);
    const Opening ray = rays.width > 0.0F && stem.knot < 1.0F ? rays_cut(rays, section, pixel, branch(tree, 14U)).weighed(1.0F - stem.knot) : Opening{};
    const float radiating = metal::saturate(ray.share);
    const Opening pore{metal::saturate(cells.pore.share * gathered) * (1.0F - radiating), cells.pore.depth * (1.0F - radiating)};

    // --- [COLOR]
    const float clouds = standard_noise(float3(stem.along.value * swells.width / swells.length, stem.across.value, stem.through.value) / tissue.cloud, branch(tree, 15U));
    const float ripe = metal::saturate((tissue.heartwood + tissue.boundary * clouds - stem.growth.value) / metal::max(tissue.boundary, pixel) + 0.5F);
    const float3 early = absorbance(tissue.earlywood.rgb);
    const float3 late = absorbance(tissue.latewood.rgb);
    const float3 ringed = metal::mix(early, late, density.value);
    const float load = metal::saturate(tissue.extractive.a * metal::mix(1.0F, ring.grade.y, ring.resolved));
    const float3 heart = metal::mix(ringed, absorbance(tissue.extractive.rgb), load);
    const float3 sap = absorbance(tissue.sapwood.rgb) + tissue.sapwood.a * (ringed - metal::mix(early, late, tissue.latewood_share));
    const float3 stained = metal::mix(sap, heart, ripe);
    const float3 knotted = metal::mix(stained, absorbance(tissue.knot.rgb), tissue.knot.a * metal::max(stem.knot, stem.pin));
    const float3 barked = metal::mix(knotted, 2.0F * absorbance(tissue.knot.rgb), stem.bark);
    const float3 axis = safe_normalize(metal::mix(fiber, outward, radiating));
    const float dive = metal::dot(axis, normal);
    const float board = triangular_quantile(unit_draws(int4(as_type<int>(held.element), 1, 0, 0), tree).x);
    const float toned = ring.resolved * rings.contrast.z * (ring.grade.z - 1.0F);
    const float strength = metal::exp(tissue.variety * board + tissue.clouding * clouds + fibers.contrast * cells.bundle.value + toned) * (1.0F + tissue.depth * dive * dive);
    const float3 body = metal::mix(barked, absorbance(tissue.ray.rgb), radiating) * strength;
    const float3 color = metal::mix(metal::exp(-body), vessels.content.rgb, pore.share);

    // --- [SURFACE]
    const float solid = metal::mix(tissue.earlywood.a, tissue.latewood.a, density.value);
    auto wood = held.surface;
    wood.base = float4(color, 1.0F);
    wood.ior = fibers.ior;
    wood.roughness = fourth_mean(fourth_mean(fibers.roughness, tissue.ray.a, radiating), vessels.roughness, pore.share);
    const float3 aside = safe_normalize(metal::cross(normal, axis));
    const float2 climb(metal::dot(aside, at.dx), metal::dot(aside, at.dy));
    const float spread = fibers.slope * fibers.slope * (1.0F - radiating);
    const float3 tilt = fibers.luster * dive * (axis - dive * normal);
    const Dual<2> shine(0.0F, float2(metal::dot(tilt, at.dx), metal::dot(tilt, at.dy)));
    const Dual<2> relief = (density - tissue.latewood_share) * fibers.swelling + cells.bundle * fibers.relief - pore.depth * (1.0F - vessels.content.a);
    return {held.replaced(roughened(wood, spread * float3(climb * climb, climb.x * climb.y), at), 1.0F, uint(stem.knot > 0.5F ? material_wood_knot : material_wood_grain)).with<&Surface_state::pores>(pore.share).raised(relief + shine), section, (density + cells.bundle * fibers.hardness) * (1.0F - stem.knot) + stem.knot, pore, solid};
}

inline auto material_log::operator()(const Surface_state held) const -> Surface_state { return grown(held).state; }

#endif
