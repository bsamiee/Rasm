#pragma once

#include "../stage.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_fracture_divisions = 24, material_fracture_sheets = 6, material_fracture_branches = 4 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_constituent {
    simd_float4 color COLOR("Color light leaves with, linear Rec.709");
    simd_float4 radius MEANING("Mean free path per channel in meters, and the share of light that scatters inside");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness the constituent takes under the finish of its host");
    float ior PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Refractive index of its surface");
    float metalness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the constituent that conducts");
    float relief PARAMETER(parameter_unit_meter, -0.1F, 0.1F, "Height it stands above its host, negative where it is lost");
} material_constituent;

typedef struct material_attitude {
    float strike PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction of its trace on the face");
    float lean PARAMETER(parameter_unit_radian, -1.5708F, 1.5708F, "Lean from upright through the face");
    float rake PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Turn of its length within itself");
#ifdef __METAL_VERSION__
    auto operator()() const -> metal::float3x3;
#endif
} material_attitude;

typedef struct material_fracture_walls {
    float amplitude PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance a wall strays from its plane over the reach");
    float reach PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Longest wavelength of the wall");
    float hurst PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Self-affine exponent, 0.8 for broken stone and 0.45 for sandstone");
    float ductility PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Facets with sharp kinks at 0 and flowing bends at 1");
} material_fracture_walls;

typedef struct material_fracture_filling {
    material_constituent body MEANING("Mineral that filled the opening");
    material_constituent core MEANING("Mineral that filled what was left");
    material_constituent margin MEANING("Residue along the walls");
    simd_float4 alteration COLOR("Color the walls keep after alteration, and its strength");
    float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the host color a filling hides, 0 leaving a healed line the polish alone shows");
    float core_share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the opening the core takes");
    float band PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Thickness of one band parallel to the walls, 0 for an even filling") USUAL(0.0005F, 0.01F);
    float banding PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Contrast between bands");
    float margin_width PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Mean thickness of the residue");
    float margin_spread PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Standard deviation of the logarithm of that thickness along a wall");
    float alteration_reach PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance alteration enters the walls");
    float alteration_spread PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Standard deviation of the logarithm of its strength along a wall");
    float clarity PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Depth below the surface at which a filling still shows through its host");
    float batter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the opening its sloping walls take");
    float feathering PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Share of the opening over which the filling splits into laminae that leave slivers of the host");
    float asymmetry PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Difference between the walls, at 1 one of them crisp with all the residue and the other bare and fading, the crisp one facing the way the set is turned") USUAL(0.5F, 1.0F);
    float fade PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Distance over which the filling fades into the rock beyond its bare wall, 0 for none") USUAL(0.003F, 0.025F);
    float bead PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Usual length of a bead along the fracture, or of a grain across a wide one, 0 for an even filling") USUAL(0.003F, 0.03F);
    float beading PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of opening, residue and core lost between beads, hairlines breaking up at 1") USUAL(0.3F, 1.0F);
} material_fracture_filling;

typedef struct ROLE(finish, 1.0F) material_fractures {
    material_fracture_filling filling;
    material_fracture_walls walls;
    float across PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between the oldest fractures across the set") USUAL(0.01F, 2.0F);
    float along PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length of the oldest fractures, or of a fragment along the set") USUAL(0.01F, 4.0F);
    float down PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Their depth into the body, 0 for a surface alone") USUAL(0.01F, 4.0F);
    material_attitude attitude MEANING("Direction of the set");
    float turn PARAMETER(parameter_unit_radian, 0.0F, 1.5F, "Spread of orientation about the set");
    float spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Variation of spacing");
    float bend PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Bow of a fracture over its length");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the fractures that opened");
    float aperture PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Mean opening of the oldest fractures");
    float aperture_spread PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Standard deviation of the logarithm of openings");
    float scaling PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Exponent of opening against length, 0.5 for cracks held at their ends and 1 for free ones");
    float bias PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Loss of opening in fractures lying across the set");
    float zone PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between zones of intense fracture, 0 for an even body") USUAL(0.1F, 2.0F);
    float zoning PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Contrast between those zones and the body between them");
    float slip PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Distance the sides slid over the opening");
    uint32_t divisions PARAMETER(parameter_unit_one, 0, material_fracture_divisions, "Times a fragment divides in two, each fracture ending on an older one");
    float division PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the fragments that divide again");
    float healing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "T junctions between the oldest fragments at 0, Y junctions between hexagons at 1");
    float rounding PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Radius of worn fragment corners over fragment size, which leaves pockets at junctions");
    float rotation PARAMETER(parameter_unit_radian, 0.0F, 3.14F, "Largest turn of a loose fragment");
    float curl PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Lift of fragment edges");
    float curl_reach PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Distance from the edge over which a fragment lifts, 0 for none") USUAL(0.001F, 0.05F);
    uint32_t sheets PARAMETER(parameter_unit_one, 0, material_fracture_sheets, "Generations of fractures that end inside the body and cross each other");
    float ratio PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Size of each generation of sheets over the one before, their lengths filling the span between, 0 for sheets of one length") USUAL(0.4F, 0.7F);
    float taper PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Exponent of closing toward an end or a fracture that stayed shut, 0.5 for an elastic crack, 0 for a blunt end") USUAL(0.3F, 1.0F);
    float step PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Sideways offset between segments of a sheet");
    float segment PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Length of a segment, 0 for an unbroken sheet") USUAL(0.02F, 0.5F);
    uint32_t branches PARAMETER(parameter_unit_one, 0, material_fracture_branches, "Branches of each sheet");
    float branch_angle PARAMETER(parameter_unit_radian, 0.0F, 1.2F, "Angle a branch leaves its sheet at");
    float branch_length PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Length of a branch over the length of its sheet");
    uint32_t seed MEANING("Draw of the block");
#ifdef __METAL_VERSION__
    auto size() const -> float3 { return float3(across, along, down); }

    auto sized() const -> bool { return metal::min(across, along) > 0.0F; }

    auto divides() const -> bool { return divisions > 0U && sized(); }
#endif
    STAGE
} material_fractures;

#ifdef __METAL_VERSION__

#include "../../shading/hash.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint wander_octaves = 12U;
constexpr constant uint sheet_layers = 6U;
constexpr constant float brownian = 0.5F;
constexpr constant float uniform_half_width = 1.7320508F;
constexpr constant float least_share = 1.0F / 256.0F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Wander {
    float4 shift;
    metal::matrix<float, 3, 4> rate;
    float deviation = 1.0F;

    auto standard() const -> float4 { return shift / deviation; }
};

struct Fracture_frame {
    float3 at;
    metal::float3x3 rate;
    metal::float3x3 axes;
    Surface_location stock;
    float texture;
    float gathering;
    float zone;
    float blur;
    float influence;
    Dual<2> gap;

    auto measured(const float value, const float3 gradient) const -> Dual<2> {
        const float3 climb = gradient * rate;
        const float inverse = safe_div(1.0F, metal::length(gradient));
        return {value * inverse, float2(metal::dot(climb, stock.dx), metal::dot(climb, stock.dy)) * inverse};
    }
};

struct Fracture {
    float distance;
    float3 gradient;
    float length;
    float opening;
    float limit;
    float pinch;
    float side;
    float end;
    uint name;
};

struct Fractured {
    Dual<2> edge;
    float opening;
    float presence;
    float altered;
    float3 normal;
    uint name;
    Surface_location stock;
    uint piece;
    float closed = INFINITY;
    float gathering = 0.0F;
    float gap = 0.0F;
    float side = 0.0F;

    auto within(const float half_width, const float blend = 0.0F) const -> Dual<2> {
        const Dual<2> middle = edge + opening;
        return coverage(middle - half_width, blend) - coverage(middle + half_width, blend);
    }
};

struct Filled {
    material_constituent body;
    Dual<2> share;
    Dual<2> margin;
    Dual<2> rise;
    float3 kept;
};

struct Piece {
    float3 center;
    metal::float3x3 spread;
    uint identity;
    bool whole;

    auto variances() const -> float3 { return float3(spread[0].x, spread[1].y, spread[2].z); }

};

template <typename State>
struct Divided {
    Piece piece;
    State state;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DRAWS]

static inline auto keyed(const int4 key, const uint field) -> uint4 { return pcg(as_type<uint4>(key) + uint4(0U, 0U, 0U, field)); }

static inline auto drawn(const int4 key, const uint field) -> float4 { return unit_draws(keyed(key, field)); }

static inline auto signed_draws(const uint4 words) -> float4 { return 2.0F * unit_draws(words) - 1.0F; }

static inline auto lognormal(const float deviation, const float standard) -> float { return metal::exp(deviation * (standard - 0.5F * deviation)); }

// --- [ROUGHNESS]

static inline auto wander_deviation(const float hurst, const float ductility, const uint octaves) -> float {
    constexpr float straight = 1.0F / 3.0F;
    constexpr float crossed = 5.0F / 14.0F;
    constexpr float smooth = 181.0F / 462.0F;
    const float averaged = 2.0F * metal::mix(metal::mix(straight, crossed, ductility), metal::mix(crossed, smooth, ductility), ductility);
    const float kept = metal::exp2(-2.0F * hurst);
    const float total = kept < 1.0F ? (1.0F - metal::powr(kept, float(octaves))) / (1.0F - kept) : float(octaves);
    return metal::sqrt(averaged * averaged * averaged * total / 3.0F);
}

template <uint Most = wander_octaves>
static inline auto wander(const float3 at, const float reach, const float hurst, const float ductility, const float blur, const uint seed) -> Wander {
    constexpr float quintic = 30.0F;
    const float resolved = metal::log2(reach / metal::max(blur, FLT_MIN));
    return fold(Steps<Most>(metal::ceil(resolved)), Wander{float4(0.0F), metal::matrix<float, 3, 4>(0.0F), wander_deviation(hurst, ductility, Most)}, [&](const uint octave, const Wander held) {
        const float frequency = metal::exp2(float(octave)) / reach;
        const uint3 words = pcg(uint3(seed, octave, 0U));
        const float3 point = at * frequency + unit_draws(words);
        const float3 whole = metal::floor(point);
        const float3 local = point - whole;
        const float3 slope = local * (1.0F - local);
        const float3 rise = metal::mix(local, smootherstep(local), ductility);
        const float3 rate = metal::mix(float3(1.0F), quintic * slope * slope, ductility) * frequency;
        const float gain = metal::saturate(resolved - float(octave)) * metal::exp2(-hurst * float(octave));
        return fold(Steps<8U>(), held, [&](const uint index, const Wander sum) {
            const int3 corner = int3(index & 1U, (index >> 1U) & 1U, index >> 2U);
            const float3 upper = float3(corner);
            const float3 share = metal::mix(1.0F - rise, rise, upper);
            const float4 draw = gain * signed_draws(keyed(int4(int3(whole) + corner, 0), words.x));
            const float3 change = rate * (2.0F * upper - 1.0F) * share.yxx * share.zzy;
            return Wander{sum.shift + share.x * share.y * share.z * draw, sum.rate + metal::matrix<float, 3, 4>(draw * change.x, draw * change.y, draw * change.z), sum.deviation};
        });
    });
}

template <uint Most = wander_octaves>
static inline auto broken_face(const material_fracture_walls walls, const Surface_location at, const uint seed) -> Dual<3> {
    const Wander face = wander<Most>(at.point, walls.reach, walls.hurst, walls.ductility, at.footprint(), seed);
    return Dual<3>(face.shift.x, float3(face.rate[0].x, face.rate[1].x, face.rate[2].x)) * walls.amplitude;
}

static inline auto turned(const float3 axis, const float angle) -> metal::float3x3 {
    const float2 turn = bearing(angle);
    const float3 rest = (1.0F - turn.x) * axis;
    const float3 side = turn.y * axis;
    return metal::float3x3(rest * axis.x + float3(turn.x, side.z, -side.y), rest * axis.y + float3(-side.z, turn.x, side.x), rest * axis.z + float3(side.y, -side.x, turn.x));
}

inline auto material_attitude::operator()() const -> metal::float3x3 {
    const metal::float3x3 face(1.0F);
    return turned(face[2], strike) * turned(face[0], lean) * turned(face[1], rake) * metal::float3x3(face[1], face[0], -face[2]);
}

static inline auto widest_margin(const material_fracture_filling filling) -> float { return filling.margin_width * metal::exp(filling.margin_spread); }

static inline auto framed(const material_fractures& set, const Surface_location stock) -> Fracture_frame {
    enum Stream : uint { walls = 1U, zones = 2U, beads = 6U };
    constexpr uint bead_octaves = 2U;
    constexpr float mean_gap = 0.31F;
    const material_fracture_filling filling = set.filling;
    const float blur = stock.footprint();
    const auto axes = set.attitude();
    const auto across = metal::transpose(axes);
    const Wander strayed = wander(stock.point, set.walls.reach, set.walls.hurst, set.walls.ductility, blur, branch(set.seed, walls));
    const Wander slow = wander<3U>(stock.point, set.zone, brownian, 1.0F, blur, branch(set.seed, zones));
    const auto bent = [&](const uint axis) { return float3(uint3(0U, 1U, 2U) == axis) + set.walls.amplitude * strayed.rate[int(axis)].xyz; };
    const auto strung = [&] {
        const float reach = filling.bead / float(bead_octaves);
        const Dual<3> field = broken_face<bead_octaves>({.amplitude = 1.0F / wander_deviation(brownian, 1.0F, bead_octaves), .reach = reach, .hurst = brownian, .ductility = 1.0F}, stock, branch(set.seed, beads));
        const Dual<2> swell = saturate(along(field, stock) + 1.0F);
        const float seen = metal::saturate(metal::log2(reach / metal::max(blur, FLT_MIN)));
        return ((1.0F - swell * swell * (3.0F - 2.0F * swell)) * seen + mean_gap * (1.0F - seen)) * filling.beading;
    };
    const float faded = metal::max3(filling.alteration_reach, filling.clarity, set.curl_reach * float(set.curl > 0.0F));
    return {.at = across * (stock.point + set.walls.amplitude * strayed.shift.xyz),
        .rate = across * metal::float3x3(bent(0U), bent(1U), bent(2U)),
        .axes = axes,
        .stock = stock,
        .texture = slow.standard().y,
        .gathering = strayed.standard().w,
        .zone = set.zoning * slow.shift.x,
        .blur = blur,
        .influence = -metal::log(least_share) * faded + widest_margin(filling) + filling.asymmetry * filling.fade + blur,
        .gap = filling.beading * filling.bead > 0.0F ? strung() : 0.0F};
}

// --- [OPENING]

static inline auto openness(const material_fractures& set, const Fracture_frame frame, const uint name) -> float {
    constexpr float fading = 0.25F;
    return metal::saturate(0.5F + 0.5F * ((set.share * metal::exp(frame.zone) - unit_draws(uint2(name)).x) / fading + frame.texture));
}

static inline auto opened(const material_fractures& set, const Fracture_frame frame, const Fracture found, const float radius, const Fractured held) -> Fractured {
    constexpr float widest_standard = 3.0F;
    constexpr float slenderness = 1.0F / 16.0F;
    const Dual<2> distance = frame.measured(found.distance, found.gradient);
    const float open = openness(set, frame, found.name);
    const float remote = metal::saturate(safe_div(held.closed, found.pinch, 1.0F));
    const float left = remote * (2.0F - remote);
    const auto joined = [&](const float mean) {
        const float standard = M_SQRT1_2_F * (normal_quantile(unit_draws(uint2(found.name << 16U)).x) + frame.texture);
        const float widest = metal::min(mean * lognormal(set.aperture_spread, standard), found.limit);
        const Dual<2> opening = widest - frame.gap * metal::min(widest, slenderness * set.filling.bead);
        const float presence = open * left * found.end;
        const Dual<2> edge = distance - opening;
        const float blend = radius * metal::min(presence, held.presence);
        const float share = blend > 0.0F ? metal::saturate(0.5F + 0.5F * (held.edge.value - edge.value) / blend) : float(edge.value < held.edge.value);
        const auto between = [&](const auto before, const auto after) { return share <= 0.0F ? before : share >= 1.0F ? after : metal::mix(before, after, share); };
        const Dual<2> merged(between(held.edge.value, edge.value) - blend * share * (1.0F - share), between(held.edge.slope, edge.slope));
        const float altered = presence * metal::exp(-safe_div(metal::max(edge.value, 0.0F), set.filling.alteration_reach, INFINITY));
        const bool nearer = share > 0.5F;
        return with<&Fractured::edge, &Fractured::opening, &Fractured::presence, &Fractured::altered, &Fractured::normal, &Fractured::name, &Fractured::side>(
            held, merged, between(held.opening, opening.value), between(held.presence, presence), metal::max(held.altered, altered), metal::select(held.normal, safe_normalize(found.gradient * frame.rate), bool3(nearer)), metal::select(held.name, found.name, nearer), between(held.side, found.side));
    };
    const auto parted = [&] {
        const float3 away = safe_normalize(found.gradient);
        const float3 travel = safe_normalize(metal::cross(away, float3(0.0F, 0.0F, 1.0F)));
        const float mean = 0.5F * found.opening * open * metal::mix(1.0F, away.x * away.x, set.bias) * metal::powr(metal::max(left, FLT_MIN), set.taper);
        const float reached = mean * metal::exp(widest_standard * set.aperture_spread) * (1.0F + set.filling.feathering) + frame.influence + radius;
        const float carried = 1.0F - metal::saturate(distance.value / (2.0F * found.limit));
        const float3 eased = frame.axes * (mean * carried * carried * (away + set.slip * travel));
        return with<&Fractured::stock>(distance.value < reached ? joined(mean) : held, Surface_location{held.stock.point - eased, held.stock.dx, held.stock.dy});
    };
    return with<&Fractured::closed>(open > 0.0F ? parted() : held, metal::min(held.closed, distance.value / metal::max(1.0F - open, FLT_MIN)));
}

// --- [SHEETS]

template <typename State, typename Step>
static inline auto sheets(const material_fractures& set, const Fracture_frame frame, const uint generation, const State state, const Step step) -> State {
    enum Draw : int { shift, pose_of_patch, offset_of_segment = 3, first_fork };
    constexpr uint first_sheet = 8U;
    constexpr float crossing = 0.125F;
    constexpr float widest = 0.125F;
    const float ratio = metal::select(1.0F, set.ratio, set.ratio > 0.0F);
    const float scale = metal::powr(ratio, float(generation));
    const float3 size = scale * set.size();
    const float3 held = float3(size > 0.0F);
    const float3 at = safe_div(frame.at, size);
    const uint seed = branch(set.seed, first_sheet + generation);
    const float mean = set.aperture * metal::powr(scale, set.scaling);
    const float2 leaning = metal::tan(float2(set.turn, set.branch_angle));
    const float shifting = scale * set.step;
    const float branched = float(set.branches > 0U) * leaning.y * set.branch_length;
    const float stray = 0.5F * (leaning.x * (size.y + size.z) + (0.5F * set.bend + branched) * size.y + shifting);
    const float reached = metal::max(mean * metal::exp(set.aperture_spread) * (1.0F + set.filling.feathering) + frame.influence, 2.0F * widest * size.x);
    const float bound = 0.5F * set.spread + safe_div(metal::min(reached, size.x) + stray, size.x);
    const float first = metal::ceil(at.x - 0.5F - metal::min(bound, 0.5F * float(sheet_layers)));
    return fold(Steps<sheet_layers>(float(set.sized()) * (metal::floor(at.x - 0.5F + bound) - first + 1.0F)), state, [&](const uint index, const State found) {
        const int layer = int(first) + int(index);
        const float2 patch = at.yz + drawn(int4(layer, 0, 0, shift), seed).xy;
        const float2 cell = metal::floor(patch) * held.yz;
        const int4 key(layer, int2(cell), pose_of_patch);
        const uint4 words = keyed(key, seed);
        const uint name = mixed_word(words.z);
        const auto grown = [&] {
            const float4 draw = unit_draws(words);
            const float4 pose = signed_draws(words << 16U);
            const float reach = 0.5F * metal::powr(ratio, draw.x);
            const float2 inside = (patch - cell - 0.5F - (0.5F - reach) * pose.xy) * held.yz;
            const float2 place = inside * size.yz;
            const float half_length = reach * size.y;
            const float2 slope = leaning.x * pose.zw;
            const float bow = set.bend * (2.0F * draw.w - 1.0F) / half_length;
            const auto stepped = [&] {
                const float segment = scale * set.segment;
                const float section = place.x / segment;
                const float whole = metal::floor(section);
                const auto offset = [&](const float end) { return shifting * (drawn(int4(layer, int(whole + end), int(cell.x), offset_of_segment), seed).x - 0.5F); };
                const float2 ends(offset(0.0F), offset(1.0F));
                const float jog = metal::saturate((section - whole - 1.0F) / crossing + 1.0F);
                return float2(metal::mix(ends.x, ends.y, jog), (ends.y - ends.x) * float(jog > 0.0F && jog < 1.0F) / (crossing * segment));
            };
            const float2 path = float2((float(layer) + 0.5F + set.spread * (draw.y - 0.5F)) * size.x + metal::dot(slope, place) + 0.5F * bow * place.x * place.x, slope.x + bow * place.x) + (shifting * set.segment > 0.0F ? stepped() : float2(0.0F));
            const auto traced = [&](const float2 center, const float closing, const State before) {
                const float offside = frame.at.x - center.x;
                const float side = metal::copysign(1.0F, offside);
                const auto opening = [&] {
                    return Fracture{.distance = metal::abs(offside),
                        .gradient = side * float3(1.0F, -center.y, -slope.y),
                        .length = 2.0F * half_length,
                        .opening = mean * metal::powr(2.0F * reach, set.scaling) * metal::powr(closing, set.taper),
                        .limit = widest * size.x * closing,
                        .pinch = 0.0F,
                        .side = side,
                        .end = closing,
                        .name = name};
                };
                return closing > 0.0F ? step(opening(), before) : before;
            };
            const State parent = traced(path, 1.0F - metal::length_squared(inside / reach), found);
            return fold(Steps<material_fracture_branches>(set.branches), parent, [&](const uint child, const State before) {
                const float4 fork = signed_draws(keyed(int4(key.xyz, first_fork + int(child) + pose_of_patch), seed));
                const float heading = metal::copysign(1.0F, fork.x);
                const float2 root(2.0F * metal::abs(fork.x) - 1.0F, inside.y / reach);
                const float2 smaller = 1.0F - (1.0F - ratio) * metal::abs(fork.yw);
                const float travel = (place.x - root.x * half_length) * heading;
                const float left = 1.0F - travel / (2.0F * set.branch_length * half_length * smaller.x);
                const float side = metal::copysign(leaning.y, fork.z) * smaller.y;
                return travel > 0.0F && left > 0.0F ? traced(path + side * float2(0.5F * travel * (1.0F + left), heading * left), ratio * left * (1.0F - metal::length_squared(root)), before) : before;
            });
        };
        return openness(set, frame, name) > 0.0F ? grown() : found;
    });
}

// --- [DIVISION]

static inline auto parting(const material_fractures& set, const float distance, const float3 gradient, const float extent, const float side, const bool abutting, const uint name) -> Fracture {
    const float length = extent * metal::min(set.across, set.along);
    return {.distance = distance, .gradient = gradient, .length = length, .opening = set.aperture * metal::powr(extent, set.scaling), .limit = 0.25F * length, .pinch = 0.5F * length * float(abutting), .side = side, .end = 1.0F, .name = name};
}

template <typename State, typename Step>
static inline auto network(const material_fractures& set, const Fracture_frame frame, const State state, const Step step) -> Divided<State> {
    enum Draw : int { row_offset = 1, level_offset, first_face };
    constexpr uint cuts = 6U;
    constexpr float disorder = 0.1F;
    constexpr float3 precedence(4.0F, 2.0F, 1.0F);
    const float3 size = set.size();
    const float3 held = float3(size > 0.0F);
    const float3 place = safe_div(frame.at, size);
    const float3 pixel = safe_div(float3(frame.blur), size);
    const float lean = metal::tan(set.turn);
    const metal::float3x3 box = metal::float3x3(float3(held.x, 0.0F, 0.0F), float3(0.0F, held.y, 0.0F), float3(0.0F, 0.0F, held.z)) / 12.0F;

    struct Block {
        float3 center;
        int3 cell;
        uint identity;
        float4 level;
    };

    const auto block_at = [&](const float middle, const int3 corner) {
        const int column = int(metal::floor(place.x - middle)) + corner.x;
        const float aside = drawn(int4(column, 0, 0, row_offset), set.seed).x;
        const int row = int(metal::floor(place.y + aside - middle)) + corner.y;
        const float below = held.z * drawn(int4(column, row, 0, level_offset), set.seed).x;
        const int3 cell(column, row, int(metal::floor(place.z + below - middle * held.z)) + corner.z);
        const uint4 words = keyed(int4(cell, 0), set.seed);
        const float3 center = float3(cell) + (0.5F + disorder * set.healing * set.spread * signed_draws(words << 16U).xyz) * held - float3(0.0F, aside, below);
        const float3 offset = place - center;
        const float3 squared = offset * offset;
        const float square = metal::sqrt(metal::length(squared));
        const float4 squares(safe_div(squared * offset, float3(square * square * square)), square);
        return Block{center, cell, words.x, metal::mix(squares, float4(offset, 0.5F * metal::length_squared(offset)), set.healing)};
    };
    const auto stacked = [&] {
        const Block home = block_at(0.0F, int3(0));
        const float3 local = place - home.center;
        const float3 side = metal::copysign(float3(1.0F), local);
        const State faced = fold(Steps<3U>(), state, [&](const uint axis, const State before) {
            const int3 lanes = int3(0, 1, 2) - int(axis);
            const int3 cell = metal::select(metal::select(int3(0), home.cell, lanes < 0), home.cell + int3(side > 0.0F), lanes == 0);
            const auto faced_by = [&] { return parting(set, 0.5F - metal::abs(local[axis]), safe_div(-side * float3(lanes == 0), size), 1.0F, -side[axis], true, keyed(int4(cell, first_face + int(axis)), set.seed).x); };
            return held[axis] > 0.0F ? step(faced_by(), before) : before;
        });
        return Divided<State>{{home.center, box, home.identity, false}, faced};
    };
    const auto relaxed = [&] {
        const Steps<8U> corners(4U << uint(held.z));
        const auto neighbor = [&](const uint index) { return block_at(0.5F, int3(index & 1U, (index >> 1U) & 1U, index >> 2U)); };
        const auto around = [&](const auto... index) { return metal::array<Block, sizeof...(index)>{{neighbor(index)...}}; }(0U, 1U, 2U, 3U, 4U, 5U, 6U, 7U);
        const Block home = around[fold(corners, 0U, [&](const uint index, const uint best) { return metal::select(best, index, around[index].level.w < around[best].level.w); })];
        const State walled = fold(corners, state, [&](const uint index, const State before) {
            const Block other = around[index];
            const auto wall = [&] {
                const float4 rise = other.level - home.level;
                return parting(set, rise.w, safe_div(float3(rise.xyz), size), 1.0F, metal::copysign(1.0F, metal::dot(home.center - other.center, precedence)), false, other.identity ^ home.identity);
            };
            return other.identity != home.identity ? step(wall(), before) : before;
        });
        return Divided<State>{{home.center, box, home.identity, false}, walled};
    };
    const auto divided = [&] {
        return fold(Steps<material_fracture_divisions>(set.divisions), set.healing > 0.0F ? relaxed() : stacked(), [&](const uint generation, const Divided<State> parent) {
            const uint4 words = pcg(uint4(parent.piece.identity, generation, set.seed, cuts));
            const float4 draw = unit_draws(words);
            const float4 pose = signed_draws(words << 16U);
            const metal::float3x3 spread = parent.piece.spread;
            const float3 preference = parent.piece.variances() * (0.5F + draw.xyz);
            const float3 longest = float3(preference == metal::max3(preference.x, preference.y, preference.z));
            const float3 normal = metal::normalize((longest + lean * pose.xyz) * held);
            const float3 reached = spread * normal;
            const float deviation = metal::sqrt(metal::dot(normal, reached));
            const float3 along = safe_normalize(metal::cross(normal, metal::select(float3(0.0F, 0.0F, 1.0F), pose.zxy, bool3(held.z > 0.0F))));
            const float breadth = metal::sqrt(metal::max(metal::dot(along, spread * along), FLT_MIN));
            const float3 offset = place - parent.piece.center;
            const float run = metal::dot(along, offset) / breadth;
            const float bow = set.bend * pose.w / uniform_half_width;
            const float cut = set.spread * (draw.w - 0.5F);
            const float value = metal::dot(normal, offset) - uniform_half_width * cut * deviation + 0.5F * bow * breadth * (run * run - 1.0F);
            const float beside = metal::copysign(1.0F, value);
            const float narrowed = 0.5F * (1.0F - beside * cut);
            const metal::float3x3 taken = Dual<3>::outer(reached, reached * ((1.0F - narrowed * narrowed) / (deviation * deviation)));
            const Piece child{parent.piece.center + reached * (0.5F * uniform_half_width * (cut + beside) / deviation), spread - taken, words.x + uint(value > 0.0F), float(mixed_word(words.y)) * 0x1p-32F > set.division};
            const float3 gradient = beside * (normal + bow * run * along);
            return Divided<State>{child, step(parting(set, metal::abs(value), safe_div(gradient, size), 2.0F * uniform_half_width * breadth, beside, true, mixed_word(words.z)), parent.state)};
        }, [&](const Divided<State> parent) { return !parent.piece.whole && metal::all(parent.piece.variances() >= pixel * pixel * held); });
    };
    return set.divides() ? divided() : Divided<State>{Piece{}, state};
}

static inline auto fractures(const material_fractures& set, const Surface_location stock) -> Fractured {
    constexpr uint spins = 7U;
    const Fracture_frame frame = framed(set, stock);
    const Fractured whole{.edge = INFINITY, .stock = stock, .gathering = frame.gathering, .gap = frame.gap.value};
    const Divided<Fractured> broken = network(set, frame, whole, [&](const Fracture at, const Fractured held) { return opened(set, frame, at, set.rounding * at.length, held); });
    const auto crossed = [&](const Fracture at, const Fractured held) { return opened(set, frame, at, 0.0F, held); };
    const Fractured found = fold(Steps<material_fracture_sheets>(set.sheets), broken.state, [&](const uint generation, const Fractured held) { return sheets(set, frame, generation, held, crossed); });
    const auto spun = [&] {
        const float4 pose = signed_draws(pcg(uint4(broken.piece.identity, set.seed, spins, 0U)));
        const float3 center = frame.axes * (broken.piece.center * set.size());
        const auto spin = turned(safe_normalize(pose.xyz), set.rotation * pose.w);
        return with<&Fractured::stock, &Fractured::normal>(found, Surface_location{center + spin * (found.stock.point - center), spin * stock.dx, spin * stock.dy}, spin * found.normal);
    };
    return with<&Fractured::piece>(set.divides() && set.rotation > 0.0F ? spun() : found, broken.piece.identity);
}

// --- [FILLING]

static inline auto mingled(const material_constituent first, const material_constituent second, const float share) -> material_constituent {
    const auto mixed = [&](const auto a, const auto b) { return metal::mix(a, b, share); };
    const auto absorbed = [](const float4 color) { return metal::log(metal::max(color, FLT_MIN)); };
    return {metal::exp(mixed(absorbed(first.color), absorbed(second.color))), mixed(first.radius, second.radius), mixed(first.roughness, second.roughness), mixed(first.ior, second.ior), mixed(first.metalness, second.metalness), mixed(first.relief, second.relief)};
}

static inline auto surfaced(const material_constituent made, const metal_surface_properties surface = dielectric_surface()) -> metal_surface_properties {
    return with<&metal_surface_properties::base, &metal_surface_properties::conductor, &metal_surface_properties::subsurface, &metal_surface_properties::subsurface_radius, &metal_surface_properties::roughness, &metal_surface_properties::ior>(
        surface, float4(made.color.rgb, 1.0F), float4(made.color.rgb, made.metalness), float4(made.color.rgb, made.radius.a), float4(made.radius.rgb, 0.0F), made.roughness, made.ior);
}

static inline auto filled(const material_fractures& set, const Fractured& found) -> Filled {
    constexpr uint laminae = 5U;
    constexpr float thinning = 1.0F / 24.0F;
    constexpr float grouping = 4.0F;
    const material_fracture_filling filling = set.filling;
    const float blur = found.stock.footprint();
    const float split = filling.feathering * found.opening;
    const Dual<2> bare = found.presence > 0.0F ? coverage((found.edge + found.opening) * found.side) * filling.asymmetry : 0.0F;
    const float batter = filling.batter * (1.0F - filling.asymmetry + bare.value);
    const float residue = 0.5F * (1.0F - bare.value) * (1.0F - found.gap) * metal::min(found.presence * filling.margin_width * lognormal(filling.margin_spread, found.gathering), widest_margin(filling));
    const bool near = found.presence > 0.0F && found.edge.value < residue + split + blur;
    const float facing = metal::dot(found.normal, safe_normalize(metal::cross(found.stock.dx, found.stock.dy)));
    const float shown = facing < 0.0F && found.edge.value > 0.0F ? 0.5F * found.presence * metal::saturate(found.opening / blur) * metal::exp(safe_div(found.edge.value, filling.clarity * facing, -INFINITY)) : 0.0F;
    const auto fading = [&] {
        const Dual<2> left = saturate(1.0F - max(found.edge, 0.0F) / filling.fade);
        return left * left * bare * (found.presence * (1.0F - found.gap));
    };
    const Dual<2> beyond = max(bare.value > 0.0F && filling.fade > 0.0F && found.edge.value < filling.fade ? fading() : 0.0F, shown);
    const auto laminated = [&] { return wander<5U>(float3(found.edge.value, thinning * found.stock.point.xy) / filling.band, grouping, brownian, 1.0F, blur / filling.band, branch(set.seed ^ found.name, laminae)).shift; };
    const float4 layered = filling.band > 0.0F && (near || beyond.value > least_share) ? laminated() : float4(0.0F);
    const Fractured torn = with<&Fractured::edge>(found, found.edge + split * metal::clamp(layered.y, -1.0F, 1.0F));
    const float depth = metal::saturate(-safe_div(torn.edge.value, found.opening));
    const float core = metal::saturate(filling.core_share + depth - 1.0F + layered.z + filling.beading - 2.0F * found.gap) * float(filling.core_share > 0.0F);
    const auto seam = [&] { return max(torn.within(found.opening + residue) - torn.within(metal::max(found.opening - residue, 0.0F)), 0.0F); };
    const Dual<2> share = max(near ? torn.within((1.0F - 0.5F * batter) * found.opening, batter * found.opening) : 0.0F, beyond);
    const Dual<2> margin = near && residue > 0.0F ? seam() : 0.0F;
    const float steep = safe_div(1.0F, set.curl_reach);
    const Dual<2> lift = (exp(min(max(found.edge, 0.0F), -metal::log(least_share) * set.curl_reach) * -steep) - least_share) * (set.curl * set.curl_reach * steep);
    const material_constituent body = share.value > 0.0F ? mingled(mingled(filling.body, filling.margin, metal::saturate(filling.banding * layered.w)), filling.core, core) : filling.body;
    const Dual<2> rise = share * body.relief + margin * filling.margin.relief + lift;
    return {body, share, margin, rise, metal::mix(float3(1.0F), filling.alteration.rgb, metal::saturate(filling.alteration.a * found.altered * lognormal(filling.alteration_spread, found.gathering)))};
}

template <typename Older>
static inline auto fractured(const material_fractures& set, const Surface_state held, const Older older) -> Surface_state {
    const Fractured found = fractures(set, held.stock);
    const Surface_state host = older(held.with<&Surface_state::stock, &Surface_state::element>(found.stock, set.divides() ? found.piece : held.element));
    const Filled vein = filled(set, found);
    const auto kept = [&](const float4 color) { return float4(color.rgb * vein.kept, color.a); };
    const auto walls = with<&metal_surface_properties::base, &metal_surface_properties::subsurface>(host.surface, kept(host.surface.base), kept(host.surface.subsurface));
    const auto body = with<&metal_surface_properties::roughness>(phase_mixed(walls, surfaced(vein.body), set.filling.opacity), vein.body.roughness);
    return host.with<&Surface_state::surface, &Surface_state::stock>(walls, held.stock).replaced(body, vein.share, 1U).replaced(surfaced(set.filling.margin), vein.margin, 2U).raised(vein.rise);
}

inline auto material_fractures::operator()(const Surface_state held) const -> Surface_state {
    const material_fractures set = *this;
    return fractured(set, held, [](const Surface_state older) { return older; });
}

#endif
