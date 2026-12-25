#pragma once

#include "../stage.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_fracture_divisions = 24, material_fracture_sheets = 6, material_fracture_branches = 4 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_constituent {
    simd_float4 color MEANING("Color light leaves with, linear Rec.709");
    simd_float4 radius MEANING("Mean free path per channel in meters, and the share of light that scatters inside");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness the constituent takes under the finish of its host");
    float ior PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Refractive index of its surface");
    float metalness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the constituent that conducts");
    float relief PARAMETER(parameter_unit_meter, -0.1F, 0.1F, "Height it stands above its host, negative where it is lost");
} material_constituent;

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
    simd_float4 alteration MEANING("Color the walls keep after alteration, and its strength");
    float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the host color a filling hides, 0 leaving a healed line the polish alone shows");
    float core_share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the opening the core takes");
    float band PARAMETER(parameter_unit_meter, 0.0001F, 0.1F, "Thickness of one band parallel to the walls");
    float banding PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Contrast between bands");
    float margin_width PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Mean thickness of the residue");
    float margin_spread PARAMETER(parameter_unit_one, 0.0F, 4.0F, "How unevenly the residue gathers along a wall");
    float alteration_reach PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance alteration enters the walls");
    float alteration_spread PARAMETER(parameter_unit_one, 0.0F, 4.0F, "How unevenly alteration gathers");
    float clarity PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Depth below the surface at which a filling still shows through its host");
    float batter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the opening its sloping walls take");
    float feathering PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Share of the opening over which the filling splits into laminae that leave slivers of the host");
} material_fracture_filling;

typedef struct material_fractures {
    material_fracture_filling filling;
    material_fracture_walls walls;
    packed_float3 spacing MEANING("Distance in meters between the oldest fractures across the set, along it and down it, 0 down for a surface alone");
    packed_float3 orientation MEANING("Strike on the face, lean from upright through it and rake along the fracture, in radians");
    float turn PARAMETER(parameter_unit_radian, 0.0F, 1.5F, "Spread of orientation about the set");
    float spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Variation of spacing");
    float bend PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Bow of a fracture over its length");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the fractures that opened");
    float aperture PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Mean opening of the oldest fractures");
    float aperture_spread PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Standard deviation of the logarithm of openings");
    float scaling PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Exponent of opening against length, 0.5 for cracks held at their ends and 1 for free ones");
    float bias PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Loss of opening in fractures lying across the set");
    float zone PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance between zones of intense fracture");
    float zoning PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Contrast between those zones and the body between them");
    float slip PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Distance the sides slid over the opening");
    uint32_t divisions PARAMETER(parameter_unit_one, 0, material_fracture_divisions, "Times a fragment divides in two, each fracture ending on an older one");
    float division PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the fragments that divide again");
    float healing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "T junctions at 0, Y junctions between hexagons at 1");
    float rounding PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Radius of worn fragment corners over fragment size, which leaves pockets at junctions");
    float rotation PARAMETER(parameter_unit_radian, 0.0F, 3.14F, "Largest turn of a loose fragment");
    float curl PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Lift of fragment edges");
    float curl_reach PARAMETER(parameter_unit_meter, 0.0001F, 0.5F, "Distance from the edge over which a fragment lifts");
    uint32_t sheets PARAMETER(parameter_unit_one, 0, material_fracture_sheets, "Generations of fractures that end inside the body and cross each other");
    float ratio PARAMETER(parameter_unit_one, 0.1F, 0.9F, "Size of each generation of sheets over the one before");
    float taper PARAMETER(parameter_unit_one, 0.1F, 4.0F, "Exponent of closing toward an end, 0.5 for an elastic crack");
    float step PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Sideways offset between segments of a sheet");
    float segment PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Length of a segment");
    uint32_t branches PARAMETER(parameter_unit_one, 0, material_fracture_branches, "Branches of each sheet");
    float branch_angle PARAMETER(parameter_unit_radian, 0.0F, 1.2F, "Angle a branch leaves its sheet at");
    float branch_length PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Length of a branch over the length of its sheet");
    uint32_t seed MEANING("Draw of the block");
    STAGE
} material_fractures;

#ifdef __METAL_VERSION__

#include "../../shading/hash.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint wander_octaves = 12U;
constexpr constant uint sheet_layers = 6U;
constexpr constant float wander_variance = 8.0F / 81.0F;
constexpr constant float half_extent = 1.7320508F;
constexpr constant float least_share = 1.0F / 256.0F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Wander {
    float4 shift;
    metal::matrix<float, 3, 4> rate;
};

struct Fracture_frame {
    float3 at;
    metal::float3x3 rate;
    metal::float3x3 axes;
    Surface_location stock;
    float texture;
    float zone;
    float blur;
    float influence;

    auto measured(const float value, const float3 gradient) const -> Dual<2> {
        const float3 climb = gradient * rate;
        const float inverse = safe_div(1.0F, metal::length(gradient));
        return {value * inverse, float2(metal::dot(climb, stock.dx), metal::dot(climb, stock.dy)) * inverse};
    }

    auto normal(const float3 gradient) const -> float3 { return safe_normalize(gradient * rate); }
};

struct Fracture {
    float distance;
    float3 gradient;
    float length;
    float opening;
    float limit;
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

    auto filled(const float batter) const -> Dual<2> {
        return max(coverage(edge + Dual<2>(0.5F * batter * opening), batter * opening) - coverage(edge + Dual<2>(2.0F * opening)), Dual<2>(0.0F));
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

    auto extent() const -> float { return 2.0F * half_extent * metal::sqrt(metal::max3(spread[0].x, spread[1].y, spread[2].z)); }
};

template <typename State>
struct Divided {
    Piece piece;
    State state;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DRAWS]

static inline auto drawn(const int4 key, const uint field) -> float4 { return unit_draws(pcg(as_type<uint4>(key) + uint4(0U, 0U, 0U, field))); }

static inline auto signed_draws(const uint4 words) -> float4 { return 2.0F * unit_draws(words) - 1.0F; }

static inline auto lognormal(const float deviation, const float standard, const float variance = 1.0F) -> float { return metal::exp(deviation * (standard - 0.5F * deviation * variance)); }

// --- [ROUGHNESS]

template <uint Most = wander_octaves>
static inline auto wander(const float3 at, const float reach, const float hurst, const float ductility, const float blur, const uint seed) -> Wander {
    const float resolved = metal::log2(reach / metal::max(blur, FLT_MIN));
    return fold(Steps<Most>(metal::ceil(resolved)), Wander{float4(0.0F), metal::matrix<float, 3, 4>(0.0F)}, [&](const uint octave, const Wander held) {
        const float frequency = metal::exp2(float(octave)) / reach;
        const uint field = branch(seed, octave);
        const float3 point = at * frequency + drawn(int4(0), field).xyz;
        const float3 whole = metal::floor(point);
        const float3 local = point - whole;
        const float3 slope = local * (1.0F - local);
        const float3 rise = metal::mix(local, smootherstep(local), ductility);
        const float3 rate = metal::mix(float3(1.0F), 30.0F * slope * slope, ductility) * frequency;
        const float gain = metal::saturate(resolved - float(octave)) * metal::exp2(-hurst * float(octave));
        return fold(Steps<8U>(), held, [&](const uint index, const Wander sum) {
            const int3 corner = int3(index & 1U, (index >> 1U) & 1U, index >> 2U);
            const float3 upper = float3(corner);
            const float3 share = metal::mix(1.0F - rise, rise, upper);
            const float4 draw = gain * signed_draws(pcg(as_type<uint4>(int4(int3(whole) + corner, 0)) + uint4(0U, 0U, 0U, field)));
            const float3 change = rate * (2.0F * upper - 1.0F) * share.yxx * share.zzy;
            return Wander{sum.shift + share.x * share.y * share.z * draw, sum.rate + metal::matrix<float, 3, 4>(draw * change.x, draw * change.y, draw * change.z)};
        });
    });
}

static inline auto broken_face(const material_fracture_walls walls, const Surface_location at, const uint seed) -> Dual<3> {
    const Wander face = wander(at.point, walls.reach, walls.hurst, walls.ductility, at.footprint(), seed);
    return Dual<3>(face.shift.x, float3(face.rate[0].x, face.rate[1].x, face.rate[2].x)) * walls.amplitude;
}

static inline auto fracture_axes(const float3 orientation) -> metal::float3x3 {
    const float2 strike = bearing(orientation.x);
    const float2 dip = bearing(orientation.y);
    const float2 rake = bearing(orientation.z);
    const float3 along(strike, 0.0F);
    const float3 across(-strike.y * dip.x, strike.x * dip.x, dip.y);
    const float3 down = metal::cross(across, along);
    return metal::float3x3(across, rake.x * along + rake.y * down, rake.x * down - rake.y * along);
}

static inline auto turned(const float3 axis, const float angle) -> metal::float3x3 {
    const float2 turn = bearing(angle);
    const float3 rest = (1.0F - turn.x) * axis;
    const float3 side = turn.y * axis;
    return metal::float3x3(rest * axis.x + float3(turn.x, side.z, -side.y), rest * axis.y + float3(-side.z, turn.x, side.x), rest * axis.z + float3(side.y, -side.x, turn.x));
}

static inline auto framed(const thread material_fractures& set, const Surface_location stock) -> Fracture_frame {
    const float blur = stock.footprint();
    const auto axes = fracture_axes(float3(set.orientation));
    const auto across = metal::transpose(axes);
    const Wander strayed = wander(stock.point, set.walls.reach, set.walls.hurst, set.walls.ductility, blur, branch(set.seed, 1U));
    const float4 slow = wander<3U>(stock.point, set.zone, 0.5F, 1.0F, blur, branch(set.seed, 2U)).shift;
    const auto bent = [&](const uint axis) { return float3(uint3(0U, 1U, 2U) == axis) + set.walls.amplitude * strayed.rate[axis].xyz; };
    const material_fracture_filling filling = set.filling;
    const float influence = -metal::log(least_share) * metal::max(metal::max(filling.alteration_reach, filling.clarity), set.curl > 0.0F ? set.curl_reach : 0.0F) + filling.margin_width * metal::exp(filling.margin_spread) + blur;
    return {across * (stock.point + set.walls.amplitude * strayed.shift.xyz), across * metal::float3x3(bent(0U), bent(1U), bent(2U)), axes, stock, slow.y, set.zoning * slow.x, blur, influence};
}

// --- [OPENING]

static inline auto opened(const thread material_fractures& set, const Fracture_frame frame, const Fracture found, const float radius, const Fractured held) -> Fractured {
    constexpr float widest_standard = 3.0F;
    constexpr float fading = 0.25F;
    const Dual<2> distance = frame.measured(found.distance, found.gradient);
    const float4 draw = unit_draws(pcg(uint4(found.name, set.seed, 3U, 0U)));
    const float3 away = safe_normalize(found.gradient);
    const float presence = metal::saturate(0.5F + (set.share * metal::exp(frame.zone) - draw.x + 2.0F * fading * frame.texture) / (2.0F * fading));
    const float mean = 0.5F * found.opening * metal::mix(1.0F, away.x * away.x, set.bias) * presence;
    const auto joined = [&] {
        const float along = metal::saturate(2.0F * held.closed / found.length);
        const float closing = along < 1.0F ? metal::powr(metal::max(along * (2.0F - along), FLT_MIN), set.taper) : 1.0F;
        const float standard = M_SQRT1_2_F * normal_quantile(draw.y) + M_SQRT1_2_F * metal::rsqrt(wander_variance) * frame.texture;
        const float opening = metal::min(mean * lognormal(set.aperture_spread, standard), found.limit) * closing;
        const Dual<2> edge = distance - Dual<2>(opening);
        const float blend = radius * metal::min(presence, held.presence);
        const float share = blend > 0.0F ? metal::saturate(0.5F + 0.5F * (held.edge.value - edge.value) / blend) : float(edge.value < held.edge.value);
        const auto between = [&](const auto before, const auto after) { return share <= 0.0F ? before : share >= 1.0F ? after : metal::mix(before, after, share); };
        const Dual<2> merged(between(held.edge.value, edge.value) - blend * share * (1.0F - share), between(held.edge.slope, edge.slope));
        const bool nearer = share > 0.5F;
        const float altered = presence * metal::exp(-safe_div(metal::max(edge.value, 0.0F), set.filling.alteration_reach, INFINITY));
        return Fractured{merged, between(held.opening, opening), between(held.presence, presence), metal::max(held.altered, altered), nearer ? frame.normal(found.gradient) : held.normal, nearer ? found.name : held.name, held.stock, held.piece, held.closed};
    };
    const auto parted = [&] {
        const float reached = mean * metal::exp(widest_standard * set.aperture_spread) + frame.influence + radius;
        const float3 along = safe_normalize(metal::cross(away, float3(0.0F, 0.0F, 1.0F)));
        const float3 eased = frame.axes * (mean * metal::exp(-distance.value / found.length) * (away + set.slip * along));
        Fractured next = distance.value < reached ? joined() : held;
        next.stock.point = held.stock.point - eased;
        return next;
    };
    return presence > 0.0F ? parted() : Fractured{held.edge, held.opening, held.presence, held.altered, held.normal, held.name, held.stock, held.piece, metal::min(held.closed, distance.value)};
}

// --- [SHEETS]

template <typename State, typename Step>
static inline auto sheets(const thread material_fractures& set, const Fracture_frame frame, const uint generation, const State state, const Step step) -> State {
    constexpr float crossing = 0.125F;
    const float scale = metal::powr(set.ratio, float(generation));
    const float3 size = scale * float3(set.spacing);
    const float3 held = float3(size > 0.0F);
    const float3 at = safe_div(frame.at, size);
    const uint seed = branch(set.seed, 8U + generation);
    const float mean = set.aperture * metal::powr(scale, set.scaling);
    const float2 leaning = metal::tan(float2(set.turn, set.branch_angle));
    const float segment = metal::max(set.segment * scale, FLT_MIN);
    const float branched = set.branches > 0U ? leaning.y * set.branch_length : 0.0F;
    const float stray = 0.5F * leaning.x * (size.y + size.z) + 0.125F * set.bend * size.y + 0.5F * set.step * scale + 0.5F * branched * size.y;
    const float bound = 0.5F * set.spread + safe_div(metal::min(mean * metal::exp(set.aperture_spread) + frame.influence, size.x) + stray, size.x);
    const float first = metal::ceil(at.x - 0.5F - metal::min(bound, 0.5F * float(sheet_layers)));
    return fold(Steps<sheet_layers>(metal::floor(at.x - 0.5F + bound) - first + 1.0F), state, [&](const uint index, const State found) {
        const int layer = int(first) + int(index);
        const float4 shift = drawn(int4(layer, 0, 0, 0), seed);
        const float2 patch = at.yz + shift.xy;
        const float2 cell = metal::floor(patch) * held.yz;
        const int4 key(layer, int2(cell), 1);
        const auto grown = [&] {
            const float4 draw = drawn(key, seed);
            const float4 pose = 2.0F * drawn(key + int4(0, 0, 0, 1), seed) - 1.0F;
            const float reach = 0.5F * metal::powr(set.ratio, draw.x);
            const float2 inside = (patch - cell - 0.5F - (0.5F - reach) * pose.xy) * held.yz;
            const float2 place = inside * size.yz;
            const float half_length = reach * size.y;
            const float section = place.x / segment;
            const float whole = metal::floor(section);
            const auto offset = [&](const float at_segment) { return set.step * scale * (drawn(int4(layer, int(at_segment), int(cell.x), 3), seed).x - 0.5F); };
            const float2 ends = set.step > 0.0F ? float2(offset(whole), offset(whole + 1.0F)) : float2(0.0F);
            const float jog = metal::saturate((section - whole - 1.0F) / crossing + 1.0F);
            const float2 slope = leaning.x * pose.zw;
            const float bow = set.bend * (2.0F * draw.w - 1.0F) / half_length;
            const float path = (float(layer) + 0.5F + set.spread * (draw.y - 0.5F)) * size.x + metal::dot(slope, place) + 0.5F * bow * place.x * place.x + metal::mix(ends.x, ends.y, jog);
            const float climb = slope.x + bow * place.x + (ends.y - ends.x) * float(jog > 0.0F && jog < 1.0F) / (crossing * segment);
            const float width = mean * metal::powr(2.0F * reach, set.scaling);
            const uint name = as_type<uint>(draw.z);
            const auto traced = [&](const float center, const float rise, const float closing, const uint own, const State before) {
                const float offside = frame.at.x - center;
                const float side = metal::copysign(1.0F, offside);
                return closing > 0.0F ? step(Fracture{metal::abs(offside), side * float3(1.0F, -rise, -slope.y), 2.0F * half_length, width * metal::powr(closing, set.taper), 0.25F * size.x * closing, own}, before) : before;
            };
            const State parent = traced(path, climb, 1.0F - metal::length_squared(inside / reach), name, found);
            return fold(Steps<material_fracture_branches>(set.branches), parent, [&](const uint child, const State before) {
                const float4 fork = 2.0F * drawn(key + int4(0, 0, 0, 4 + int(child)), seed) - 1.0F;
                const float heading = metal::copysign(1.0F, fork.x);
                const float start = (2.0F * metal::abs(fork.x) - 1.0F) * half_length;
                const float travel = (place.x - start) * heading;
                const float left = 1.0F - travel / (2.0F * set.branch_length * half_length * metal::mix(set.ratio, 1.0F, metal::abs(fork.y)));
                const float side = metal::copysign(leaning.y, fork.z) * metal::mix(set.ratio, 1.0F, metal::abs(fork.w));
                const float root = 1.0F - metal::length_squared(float2(start / half_length, inside.y / reach));
                return travel > 0.0F && left > 0.0F ? traced(path + side * travel * 0.5F * (1.0F + left), climb + side * heading * left, set.ratio * root * left, name ^ (child + 1U), before) : before;
            });
        };
        return shift.w < set.share * metal::exp(frame.zone) ? grown() : found;
    });
}

// --- [DIVISION]

template <typename State, typename Step>
static inline auto divided(const thread material_fractures& set, const Fracture_frame frame, const float3 place, const State state, const Step step) -> Divided<State> {
    const float3 size = float3(set.spacing);
    const float3 held = float3(size > 0.0F);
    const float lean = metal::tan(set.turn);
    const int column = int(metal::floor(place.x));
    const float aside = drawn(int4(column, 0, 0, 1), set.seed).x;
    const int row = int(metal::floor(place.y + aside));
    const float below = held.z * drawn(int4(column, row, 0, 2), set.seed).x;
    const int3 cell(column, row, int(metal::floor(place.z + below)));
    const Piece block{float3(cell) + 0.5F * held - float3(0.0F, aside, below), metal::float3x3(float3(held.x, 0.0F, 0.0F), float3(0.0F, held.y, 0.0F), float3(0.0F, 0.0F, held.z)) / 12.0F, pcg(uint4(as_type<uint3>(cell), set.seed)).x, false};
    const float3 local = place - block.center;
    const float3 side = metal::copysign(float3(1.0F), local);
    const int3 beyond = cell + int3(side > 0.0F);
    const State faced = fold(Steps<3U>(), state, [&](const uint turn, const State before) {
        const uint axis = 2U - turn;
        const int3 name(axis == 0U ? beyond.x : column, axis == 0U ? 0 : axis == 1U ? beyond.y : row, axis == 2U ? beyond.z : 0);
        return held[axis] > 0.0F ? step(0.5F - metal::abs(local[axis]), -side * float3(uint3(0U, 1U, 2U) == axis), 1.0F, pcg(uint4(as_type<uint3>(name), set.seed + 3U + axis)).x, before) : before;
    });
    const float3 pixel = safe_div(float3(frame.blur), size);
    return fold(Steps<material_fracture_divisions>(set.divisions), Divided<State>{block, faced}, [&](const uint generation, const Divided<State> parent) {
        const uint4 words = pcg(uint4(parent.piece.identity, generation, set.seed, 6U));
        const float4 draw = unit_draws(words);
        const float4 pose = signed_draws(pcg(words));
        const metal::float3x3 spread = parent.piece.spread;
        const float3 preference = float3(spread[0].x, spread[1].y, spread[2].z) * (0.5F + draw.xyz);
        const float3 longest = float3(preference == metal::max3(preference.x, preference.y, preference.z));
        const float3 normal = metal::normalize((longest + lean * pose.xyz) * held);
        const float3 reached = spread * normal;
        const float deviation = metal::sqrt(metal::dot(normal, reached));
        const float3 along = safe_normalize(metal::cross(normal, held.z > 0.0F ? pose.zxy : float3(0.0F, 0.0F, 1.0F)));
        const float breadth = metal::sqrt(metal::max(metal::dot(along, spread * along), FLT_MIN));
        const float3 offset = place - parent.piece.center;
        const float run = metal::dot(along, offset) / breadth;
        const float bow = set.bend * pose.w / half_extent;
        const float cut = set.spread * (draw.w - 0.5F);
        const float value = metal::dot(normal, offset) - half_extent * cut * deviation + 0.5F * bow * breadth * (run * run - 1.0F);
        const float beside = metal::copysign(1.0F, value);
        const float narrowed = 0.5F * (1.0F - beside * cut);
        const metal::float3x3 taken = Dual<3>::outer(reached, reached * ((1.0F - narrowed * narrowed) / (deviation * deviation)));
        const Piece child{parent.piece.center + reached * (0.5F * half_extent * (cut + beside) / deviation), spread - taken, words.x + uint(value > 0.0F), draw.y > set.division * metal::exp(frame.zone)};
        return Divided<State>{child, step(metal::abs(value), beside * (normal + bow * run * along), 2.0F * half_extent * breadth, words.z, parent.state)};
    }, [&](const Divided<State> parent) {
        const float3 variances(parent.piece.spread[0].x, parent.piece.spread[1].y, parent.piece.spread[2].z);
        return !parent.piece.whole && metal::all(variances >= pixel * pixel * held);
    });
}

template <typename State, typename Step>
static inline auto network(const thread material_fractures& set, const Fracture_frame frame, const State state, const Step step) -> Divided<State> {
    const float3 size = float3(set.spacing);
    const float least = metal::min(size.x, size.y);
    const float3 place = safe_div(frame.at, size);
    const auto fracture = [&](const float distance, const float3 gradient, const float extent, const uint name) {
        return Fracture{distance, safe_div(gradient, size), extent * least, set.aperture * metal::powr(extent, set.scaling), 0.25F * extent * least, name};
    };
    const auto plain = [&] {
        return divided(set, frame, place, state, [&](const float distance, const float3 gradient, const float extent, const uint name, const State before) { return step(fracture(distance, gradient, extent, name), before); });
    };

    struct Bounds {
        float2 distances;
        float3 nearest;
        float3 second;
    };

    const auto healed = [&] {
        const auto own = divided(set, frame, place, Bounds{float2(INFINITY), place, place}, [&](const float distance, const float3 gradient, const float, const uint, const Bounds near) {
            const float3 mirrored = place - gradient * (2.0F * distance / metal::max(metal::length_squared(gradient), FLT_MIN));
            return distance < near.distances.x ? Bounds{float2(distance, near.distances.x), mirrored, near.nearest} : distance < near.distances.y ? Bounds{float2(near.distances.x, distance), near.nearest, mirrored} : near;
        });
        const auto beyond = [&](const float3 mirrored) { return divided(set, frame, mirrored, 0U, [](const float, const float3, const float, const uint, const uint none) { return none; }).piece; };
        const metal::array<Piece, 3> pieces{{own.piece, beyond(own.state.nearest), beyond(own.state.second)}};
        const auto rise = [&](const uint index) { return (place - pieces[index].center) / pieces[index].extent(); };
        const auto order = [&](const uint index) { return 0.5F * metal::dot(place - pieces[index].center, rise(index)); };
        const float3 orders = metal::mix(float3(0.0F, own.state.distances), float3(order(0U), order(1U), order(2U)), set.healing);
        const float lowest = metal::min3(orders.x, orders.y, orders.z);
        const uint nearest = orders.x == lowest ? 0U : orders.y == lowest ? 1U : 2U;
        const State walled = fold(Steps<3U>(), state, [&](const uint index, const State before) {
            return pieces[index].identity != pieces[nearest].identity ? step(fracture(orders[index] - lowest, rise(index) - rise(nearest), pieces[nearest].extent(), pieces[index].identity ^ pieces[nearest].identity), before) : before;
        });
        return Divided<State>{pieces[nearest], walled};
    };
    return set.healing > 0.0F ? healed() : plain();
}

static inline auto fractures(const thread material_fractures& set, const Surface_location stock) -> Fractured {
    const Fracture_frame frame = framed(set, stock);
    const Fractured whole{Dual<2>(INFINITY), 0.0F, 0.0F, 0.0F, float3(0.0F), 0U, stock, 0U};
    const auto parted = [&] {
        const auto found = network(set, frame, whole, [&](const Fracture at, const Fractured held) { return opened(set, frame, at, set.rounding * at.length, held); });
        const float4 pose = signed_draws(pcg(uint4(found.piece.identity, set.seed, 7U, 0U)));
        const float3 center = frame.axes * (found.piece.center * float3(set.spacing));
        const auto spin = turned(safe_normalize(pose.xyz), set.rotation * pose.w);
        Fractured made = found.state;
        made.stock = {center + spin * (made.stock.point - center), spin * stock.dx, spin * stock.dy};
        made.piece = found.piece.identity;
        made.closed = INFINITY;
        return made;
    };
    return fold(Steps<material_fracture_sheets>(set.sheets), set.divisions > 0U ? parted() : whole, [&](const uint generation, const Fractured held) {
        return sheets(set, frame, generation, held, [&](const Fracture at, const Fractured sum) { return opened(set, frame, at, 0.0F, sum); });
    });
}

// --- [FILLING]

static inline auto mingled(const material_constituent first, const material_constituent second, const float share) -> material_constituent {
    const auto mixed = [&](const auto a, const auto b) { return metal::mix(a, b, share); };
    const auto absorbed = [](const float4 color) { return metal::log(metal::max(color, FLT_MIN)); };
    return {metal::exp(mixed(absorbed(first.color), absorbed(second.color))), mixed(first.radius, second.radius), mixed(first.roughness, second.roughness), mixed(first.ior, second.ior), mixed(first.metalness, second.metalness), mixed(first.relief, second.relief)};
}

static inline auto surfaced(const material_constituent made, metal_surface_properties surface = dielectric_surface()) -> metal_surface_properties {
    surface.base = float4(made.color.rgb, 1.0F);
    surface.conductor = float4(made.color.rgb, made.metalness);
    surface.subsurface = float4(made.color.rgb, made.radius.a);
    surface.subsurface_radius = float4(made.radius.rgb, 0.0F);
    surface.roughness = made.roughness;
    surface.ior = made.ior;
    return surface;
}

static inline auto filled(const thread material_fractures& set, const thread Fractured& found) -> Filled {
    constexpr float thinning = 1.0F / 24.0F;
    const material_fracture_filling filling = set.filling;
    const float blur = found.stock.footprint();
    const float residue = filling.margin_width * metal::exp(filling.margin_spread);
    const bool altered = filling.alteration.a * found.altered > least_share;
    const bool seamed = residue > 0.0F && found.edge.value < residue + blur;
    const float4 gathered = altered || seamed ? wander<5U>(found.stock.point, set.walls.reach, 0.5F, 0.5F, blur, branch(set.seed, 4U)).shift : float4(0.0F);
    const auto uneven = [&](const float deviation, const float field) { return lognormal(deviation, metal::rsqrt(wander_variance) * field); };
    const float split = filling.feathering * found.opening;
    const bool inside = found.presence > 0.0F && found.edge.value < split + blur;
    const float3 laminae = float3(found.edge.value, thinning * found.stock.point.xy) / filling.band;
    const float4 layered = inside ? wander<5U>(laminae, 4.0F, 0.5F, 1.0F, blur / filling.band, branch(set.seed ^ found.name, 5U)).shift : float4(0.0F);
    Fractured torn = found;
    torn.edge = found.edge + Dual<2>(split * layered.y);
    const float thickness = seamed ? 0.5F * filling.margin_width * found.presence * uneven(filling.margin_spread, gathered.x) : 0.0F;
    const float facing = metal::dot(found.normal, safe_normalize(metal::cross(found.stock.dx, found.stock.dy)));
    const float shown = facing < 0.0F && found.edge.value > 0.0F ? 0.5F * found.presence * metal::saturate(found.opening / blur) * metal::exp(safe_div(found.edge.value, filling.clarity * facing, -INFINITY)) : 0.0F;
    const float depth = metal::saturate(-safe_div(torn.edge.value, found.opening));
    const float core = metal::saturate(filling.core_share + depth - 1.0F + layered.z) * float(filling.core_share > 0.0F);
    const Dual<2> share = max(torn.filled(filling.batter), Dual<2>(shown));
    const Dual<2> margin = thickness > 0.0F ? max(coverage(torn.edge - Dual<2>(thickness)) - coverage(torn.edge + Dual<2>(thickness)), Dual<2>(0.0F)) : Dual<2>(0.0F);
    const auto lifted = [&] { return exp(max(found.edge, Dual<2>(0.0F)) * Dual<2>(-1.0F / set.curl_reach)) * Dual<2>(set.curl); };
    const material_constituent body = share.value > 0.0F ? mingled(mingled(filling.body, filling.margin, metal::saturate(filling.banding * layered.w)), filling.core, core) : filling.body;
    return {body,
        share,
        margin,
        share * Dual<2>(body.relief) + margin * Dual<2>(filling.margin.relief) + (set.curl > 0.0F && found.edge.value < INFINITY ? lifted() : Dual<2>(0.0F)),
        altered ? metal::mix(float3(1.0F), filling.alteration.rgb, metal::saturate(filling.alteration.a * found.altered * uneven(filling.alteration_spread, gathered.y))) : float3(1.0F)};
}

template <typename Older>
static inline auto fractured(const thread material_fractures& set, const Surface_state held, const Older older) -> Surface_state {
    const Fractured found = fractures(set, held.stock);
    const Surface_state host = older(held.with<&Surface_state::stock, &Surface_state::element>(found.stock, set.divisions > 0U ? found.piece : held.element));
    const Filled vein = filled(set, found);
    auto walls = host.surface;
    walls.base.rgb *= vein.kept;
    walls.subsurface.rgb *= vein.kept;
    auto body = phase_mixed(walls, surfaced(vein.body), set.filling.opacity);
    body.roughness = vein.body.roughness;
    return host.with<&Surface_state::surface, &Surface_state::stock>(walls, held.stock).replaced(body, vein.share, 1U).replaced(surfaced(set.filling.margin), vein.margin, 2U).raised(vein.rise);
}

inline auto material_fractures::operator()(const Surface_state held) const -> Surface_state {
    const material_fractures set = *this;
    return fractured(set, held, [](const Surface_state older) { return older; });
}

#endif
