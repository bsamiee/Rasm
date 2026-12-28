#pragma once

#include "chipping.h"
#include "constituents.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"
#include "relief.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_fracture_divisions = 24, material_fracture_sheets = 6, material_fracture_branches = 4 };

#ifdef __METAL_VERSION__

#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"

constexpr constant uint sheet_layers = 6U;
constexpr constant float uniform_half_width = 1.7320508F;
constexpr constant float least_share = 1.0F / 256.0F;
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_attitude {
    float strike PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction of its trace on the face");
    float lean PARAMETER(parameter_unit_radian, -1.5708F, 1.5708F, "Lean from upright through the face");
    float rake PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Turn of its length within itself");
#ifdef __METAL_VERSION__
    auto operator()() const -> metal::float3x3;
#endif
} material_attitude;

typedef struct material_fracture_filling {
    material_constituent body MEANING("Mineral that filled the opening");
    material_constituent core MEANING("Mineral that filled what was left, the first one where it states none");
    material_constituent margin MEANING("Residue along the walls, of the mineral itself where it states none");
    packed_float3 alteration COLOR("Color the walls keep after alteration");
    float alteration_strength PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the wall it reaches at the filling");
    float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the host color a filling hides, 0 leaving a healed line the polish alone shows");
    float core_share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the opening filled last by the core, 0 for no core");
    float band PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Thickness of one band parallel to the walls, 0 for an even filling without feathering") USUAL(0.0005F, 0.01F);
    float banding PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Contrast of the residue bands within the body of a banded filling");
    float margin_width PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Mean thickness of the residue");
    float margin_spread PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Standard deviation of the logarithm of that thickness along a wall");
    float alteration_reach PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance alteration enters the walls");
    float alteration_spread PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Standard deviation of the logarithm of its strength along a wall");
    float alteration_scaling PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Exponent of its reach and strength against the opening of a generation over that of the oldest, 0 for walls altered alike")
        USUAL(0.0F, 1.5F);
    float open PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the section left empty above the filling, 0 filled to the face and 1 an open crack");
    float clarity PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Depth below the surface at which a filling still shows through its host");
    float batter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the opening its sloping walls take");
    float feathering PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Share of the opening over which the bands split around slivers of the host");
    float asymmetry PARAMETER(
        parameter_unit_one, 0.0F, 1.0F, "Difference between the walls, at 1 one of them crisp with all the residue and the other bare and fading, the crisp one facing the way the set is turned")
        USUAL(0.5F, 1.0F);
    float fade PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Distance an asymmetric filling fades into the host beyond its bare wall, 0 for none") USUAL(0.003F, 0.025F);
    float bead PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Usual length of a bead along the fracture, or of a grain across a wide one, 0 for no beads") USUAL(0.003F, 0.03F);
    float beading PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of opening, residue and core lost between beads, hairlines breaking up at 1") USUAL(0.3F, 1.0F);
#ifdef __METAL_VERSION__
    auto healed() const -> bool { return body.stated() && body.relief >= 0.0F && open <= 0.0F; }

    auto floor() const -> float { return metal::max(-body.relief, 0.0F); }

    auto bead_width() const -> float { return bead / 8.0F; }

    auto feathered_share() const -> float { return band > 0.0F ? feathering : 0.0F; }
#endif
} material_fracture_filling;

typedef struct material_fracture_network {
    material_fracture_walls walls;
    float across PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between the oldest fractures across the set") USUAL(0.01F, 2.0F);
    float along PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length of the oldest fractures, or of a fragment along the set") USUAL(0.01F, 4.0F);
    float down PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Their depth into the body, 0 for a surface alone") USUAL(0.01F, 4.0F);
    float closing PARAMETER(
        parameter_unit_one, 0.0F, 4.0F, "Exponent of the opening toward that depth, 0.5 for cracks held open by tension and 1 for a wedge, 0 for parallel walls anywhere in the body")
        USUAL(0.4F, 1.0F);
    material_attitude attitude MEANING("Direction of the set");
    float turn PARAMETER(parameter_unit_radian, 0.0F, 1.5F, "Spread of orientation about the set, sheets close together turning no farther than the distance between them allows");
    float spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Variation of spacing");
    float bend PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Bow of a fracture over its length");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the fractures that opened");
    float aperture PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Mean opening of the oldest fractures");
    float aperture_spread PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Standard deviation of the logarithm of openings before the available space limits them");
    float scaling PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Exponent of opening against length, 0.5 for cracks held at their ends and 1 for free ones");
    float bias PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Loss of opening in fractures lying across the set");
    float zone PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between zones of intense fracture, 0 for an even body") USUAL(0.1F, 2.0F);
    float zoning PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Contrast between those zones and the body between them");
    float finest PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between the youngest fractures, each ending on an older one, 0 for a set that parts nothing") USUAL(0.002F, 1.0F);
    float division PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the pieces that part again after each cut until the finest are reached");
    float maturity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Square junctions between the oldest pieces at 0, three walls at even angles at 1, as drying and cooling many times over leaves");
    float rounding PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Radius of worn fragment corners over fragment size, which leaves pockets at junctions");
    uint32_t sheets PARAMETER(parameter_unit_one, 0, material_fracture_sheets, "Generations of fractures that end inside the body and cross each other");
    float ratio PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Size of each generation of sheets over the one before, their lengths filling the span between, 0 for sheets of one length")
        USUAL(0.4F, 0.7F);
    float taper PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Exponent of closing toward an end or a fracture that stayed shut, 0.5 for an elastic crack, 0 for a blunt end") USUAL(0.3F, 1.0F);
    float step PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Sideways offset between segments of a sheet");
    float segment PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Length of a segment, 0 for an unbroken sheet") USUAL(0.02F, 0.5F);
    uint32_t branches PARAMETER(parameter_unit_one, 0, material_fracture_branches, "Branches of each sheet");
    float branch_angle PARAMETER(parameter_unit_radian, 0.0F, 1.2F, "Angle a branch leaves its sheet at");
    float branch_length PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Length of a branch over the length of its sheet");
    float arrest PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Step aside at a wall that parted the body before, over half the spacing, 0 crossing it in line and 1 ending there");
    float shortest PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Length at which a fracture opens, over the finest distance, 0 for any length") USUAL(0.4F, 1.0F);
    float coarsening PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Doublings of that length between the finest regions and the coarsest, where the youngest stayed shut") USUAL(0.0F, 2.0F);
    float gathered PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the body under bands of fractures, 0 for fractures all over") USUAL(0.0F, 0.5F);
    packed_float2 band PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length and width of such a band, along the set and across it") USUAL(0.015F, 2.0F);
    float fraying PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Border over which such a band thins out, over the deviation between places") USUAL(0.2F, 0.8F);
    uint32_t seed MEANING("Draw of the block");
#ifdef __METAL_VERSION__
    auto size() const -> float3 { return float3(across, along, closing > 0.0F ? 0.0F : down); }

    auto depth(const float extent) const -> float { return closing * down > 0.0F ? down * metal::min(extent, 1.0F) : INFINITY; }

    auto sized() const -> bool { return metal::min(across, along) > 0.0F; }

    auto active() const -> bool { return (sheets > 0U || finest > 0.0F) && sized(); }

    auto divides() const -> bool { return finest > 0.0F && sized(); }

    auto halvings() const -> float { return divides() ? metal::rint(metal::log2(across * along / (finest * finest) * (size().z > 0.0F ? down / finest : 1.0F))) : 0.0F; }

    auto spaced(const float scale) const -> material_fracture_network;

    auto sheet_limit() const -> float { return 0.125F * across; }

    auto fragment_limit() const -> float { return 0.25F * metal::min(across, along); }

    auto maximum_opening() const -> float { return metal::max(sheets > 0U ? sheet_limit() : 0.0F, divides() ? fragment_limit() : 0.0F); }
#endif
} material_fracture_network;

typedef struct material_fracture_motion {
    float slip PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Distance the sides slid over the opening");
    float rotation PARAMETER(parameter_unit_radian, 0.0F, 3.14F, "Largest turn of the material carried by a divided fragment about its center");
    float rise PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Standard deviation of the height a loose piece came to rest at, more for smaller pieces") USUAL(0.0F, 0.01F);
    float tilt PARAMETER(parameter_unit_radian, 0.0F, 0.8F, "Standard deviation of its lean, more for smaller pieces") USUAL(0.0F, 0.1F);
    float curl PARAMETER(parameter_unit_meter, -0.05F, 0.05F, "Lift of fragment edges, below 0 a lip that wore down");
    float curl_reach PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Distance from the edge over which a fragment lifts, 0 for none") USUAL(0.001F, 0.05F);
} material_fracture_motion;

typedef struct ROLE(finish, 1.0F) material_fractures {
    material_fracture_network network;
    material_fracture_motion motion;
    material_fracture_filling filling;
    material_chipping chips MEANING("What broke off its lips");
#ifdef __METAL_VERSION__
    auto wall() const -> float { return filling.open <= 0.0F ? filling.floor() : network.closing > 0.0F ? network.down : 0.0F; }

    auto parted(const Surface_state held, const struct Fractured& found) const -> Surface_state;
#endif
    STAGE
} material_fractures;

#ifdef __METAL_VERSION__

struct Fracture_ground {
    Surface_location stock;
    Surface_pieces pieces{};
    float worn MEANING("Meters later events take off at this place") = 0.0F;

    Fracture_ground(const Surface_location at)
        : stock(at) {}

    Fracture_ground(const thread Surface_state& held)
        : stock(held.stock), pieces(held.pieces), worn(held.surroundings.worn.value) {}
};

struct Fracture_level {
    float distance MEANING("Meters from the middle of a fracture") = INFINITY;
    float3 pole MEANING("Direction away from it in the stock") = 0.0F;

    auto operator()(const Surface_location at) const -> Dual<2> { return {distance, at.differential(pole)}; }

    auto stopping(const float open) const -> Fracture_level {
        const float shut = safe_div(1.0F, 1.0F - open);
        return open < 1.0F ? Fracture_level{distance * shut, pole * shut} : Fracture_level{};
    }

    auto nearer(const Fracture_level other) const -> Fracture_level { return other.distance < distance ? other : *this; }
};

struct Fracture_approach {
    Fracture_level wall;
    Fracture_level shut MEANING("Nearest fracture that stayed shut, which this one closes toward");
    float scale MEANING("Meters over a unit of the distance the set measures") = 1.0F;
    float breadth MEANING("Meters of matter beside it that take up its opening") = 0.0F;
    float limit MEANING("Widest half opening the matter beside it leaves room for") = 0.0F;
    float span MEANING("Meters it runs") = 0.0F;
    float extent MEANING("Size over that of the oldest") = 1.0F;
    float pinch MEANING("Meters over which it closes toward one that stayed shut") = 0.0F;
    float closing MEANING("Share of the opening of its middle left at this place along it") = 1.0F;
    Dual<2> open MEANING("Share of it that opened");
    uint name = 0U;

    auto left() const -> float {
        const float remote = shut.distance < pinch ? shut.distance / pinch : 1.0F;
        return remote * (2.0F - remote);
    }

    auto left(const Surface_location at) const -> Dual<2>;
};

template <typename Number>
struct Fracture_course {
    Number center;
    Number climb;
    Number closing;
};

struct Fracture {
    Dual<2> distance;
    Dual_vector<3, 2> gradient;
    float scale;
    float span;
    Dual<2> opening;
    Dual<2> limit;
    float side;
    Dual<2> end;
    uint name;

    auto inverse_length() const -> Dual<2> { return safe_div(1.0F, length(gradient)); }

    auto direction() const -> Dual_vector<3, 2> { return gradient * inverse_length(); }
};

struct Fracture_frame {
    float3 at;
    float3 aside;
    metal::float3x3 rate;
    metal::array<metal::float2x3, 3> bend;
    float unseen_slope;
    metal::float3x3 axes;
    Surface_location stock;
    Unevenness<Dual<2>> texture;
    Unevenness<Dual<2>> gathering;
    float3 density;
    Dual<2> likely;
    Dual<2> aperture;
    float feathering;
    float widest;
    float blur;
    float influence;
    Dual<2> gap;
    uint seed;
    float worn;
    Dual<2> least = 0.0F;
    Dual<2> gathered = 1.0F;

    auto pixel() const -> metal::float2x3 { return rate * metal::float2x3(stock.dx, stock.dy); }

    auto curvature(const float3 gradient) const -> metal::float2x3 {
        const float3 direction = axes * gradient;
        return bend[0] * direction.x + bend[1] * direction.y + bend[2] * direction.z;
    }

    auto projected(const float value, const float3 gradient) const -> Dual<2> { return {value, gradient * pixel(), metal::transpose(metal::float2x3(stock.dx, stock.dy)) * curvature(gradient)}; }

    auto measured(const Fracture& found) const -> Dual<2> { return found.distance * found.scale + stock.hidden(2.0F * unseen_slope); }

    auto opening_factor(const material_fracture_network& set, const uint name) const -> Dual<2> {
        const auto varied = [&] {
            const float draw = normal_quantile(unit_draws(uint2(name << 16U)).x);
            const auto distribution = set.zone > 0.0F ? Unevenness<Dual<2>>{M_SQRT1_2_F * (draw + texture.standard), 0.5F + 0.5F * texture.seen} : Unevenness<Dual<2>>{draw};
            return distribution(set.aperture_spread);
        };
        return set.aperture_spread > 0.0F ? varied() : 1.0F;
    }
};

struct Fractured {
    Dual<2> edge;
    Dual<2> opening;
    Dual<2> presence;
    float altered;
    float3 normal;
    metal::float2x3 turning = metal::float2x3(0.0F);
    uint name;
    Surface_location stock;
    metal::float3x3 bend = metal::float3x3(0.0F);
    uint piece;
    Unevenness<Dual<2>> gathering;
    Dual<2> gap;
    Dual<2> side;
    float deep MEANING("Meters the crack in view reaches below the face") = INFINITY;
    float worn MEANING("Meters later events take off at this place") = 0.0F;
    Dual<2> unseen;
    float3 center = 0.0F;
    metal::float3x3 rotation = metal::float3x3(1.0F);
    Dual<2> settled;

    auto influence(const Dual<2> reach) const -> Dual<2> {
        const auto falloff = [&] {
            const Dual<2> remaining = exp(-max(edge, 0.0F) / reach);
            return remaining * smoothstep(least_share, 2.0F * least_share, remaining);
        };
        return reach.value > 0.0F && metal::isfinite(edge.value) ? falloff() : Dual<2>();
    }

    auto lift(const material_fracture_motion motion, const Dual<2> share) const -> Dual<2> { return motion.curl * influence(motion.curl_reach) * presence * share; }

    auto facing() const -> Dual<2> {
        const float3 area = metal::cross(stock.dx, stock.dy);
        const float3 pole = safe_normalize(area);
        const float level = metal::dot(normal, pole);
        const float3 along = (normal - level * pole) * safe_div(1.0F, metal::length(area));
        const auto rate = [&](const int i) { return metal::dot(along, metal::cross(bend[i], stock.dy) + metal::cross(stock.dx, bend[i + 1])); };
        return {level, pole * turning + float2(rate(0), rate(1))};
    }

    static auto contact_share(const Dual<2>& part) -> Dual<2> {
        const float spread = metal::fdim(part.value, part.value * part.value);
        return part.variance > spread ? with<&Dual<2>::variance, &Dual<2>::slope_covariance>(part, spread, part.slope_covariance * (spread / part.variance)) : part;
    }

    auto within(const Dual<2>& half_width, const Dual<2>& blend = 0.0F) const -> Dual<2> { return contact_share(band_coverage(edge + opening, half_width, blend)); }

    auto joined(const Fractured& next, const float radius) const -> Fractured {
        const Dual<2> blend = radius * min(presence, next.presence);
        const bool nearer = next.edge.value < edge.value;
        const Fractured face =
            with<&Fractured::edge, &Fractured::opening, &Fractured::presence, &Fractured::altered, &Fractured::normal, &Fractured::turning, &Fractured::name, &Fractured::side, &Fractured::deep>(next,
                select(edge, next.edge, nearer),
                select(opening, next.opening, nearer),
                select(presence, next.presence, nearer),
                metal::max(altered, next.altered),
                metal::select(normal, next.normal, bool3(nearer)),
                nearer ? next.turning : turning,
                metal::select(name, next.name, nearer),
                select(side, next.side, nearer),
                metal::select(deep, next.deep, nearer));
        const auto rounded = [&] {
            const Dual<2> share = contact_share(0.5F + 0.5F * (edge - next.edge) / blend);
            const Dual<2> level = mix(edge, next.edge, share.value) - blend * (share.value * (1.0F - share.value));
            return with<&Fractured::edge, &Fractured::opening, &Fractured::presence, &Fractured::side>(face,
                with<&Dual<2>::curvature>(level, level.curvature - Dual<2>::outer(share.slope, 2.0F * blend.value * share.slope)),
                mix(opening, next.opening, share),
                mix(presence, next.presence, share),
                mix(side, next.side, share));
        };
        return blend.value > 0.0F && metal::abs(edge.value - next.edge.value) < blend.value ? rounded() : face;
    }
};

struct Fracture_slot {
    Dual<2> depth MEANING("Meters from the face down to what is seen in the crack");
    float light MEANING("Share of the light at the drawn depth that reaches the true one") = 1.0F;
    float seat MEANING("Width of the crack where its filling is seen, over that of its mouth") = 1.0F;
    float fine MEANING("The same for cracks finer than a pixel") = 1.0F;
};

struct Filled {
    material_constituent body;
    material_constituent residue;
    float opacity;
    Dual<2> share;
    Dual<2> margin;
    Dual<2> rise;
    float3 kept;
    float light;
    float worn MEANING("Share of the area that shows a broken lip");
};

struct Piece {
    float3 center;
    metal::float3x3 spread;
    uint identity;
    bool whole;
    uint divided;

    auto variances() const -> float3 { return float3(spread[0].x, spread[1].y, spread[2].z); }
};

template <typename State>
struct Divided {
    Piece piece;
    State state;
    Fracture_level shut;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COORDINATES]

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

inline auto material_fracture_network::spaced(const float scale) const -> material_fracture_network {
    const auto rough = with<&material_fracture_walls::amplitude, &material_fracture_walls::reach>(walls, scale * walls.amplitude, scale * walls.reach);
    return with<&material_fracture_network::walls,
        &material_fracture_network::across,
        &material_fracture_network::along,
        &material_fracture_network::down,
        &material_fracture_network::finest,
        &material_fracture_network::step,
        &material_fracture_network::segment,
        &material_fracture_network::band>(*this, rough, scale * across, scale * along, scale * down, scale * finest, scale * step, scale * segment, packed_float2(scale * float2(band)));
}

template <uint Most>
static inline auto patches(const Surface_location at, const float3 pitch, const uint seed) -> Unevenness<Dual<2>> {
    const float lasting = metal::exp2(-2.0F * brownian);
    const float whole = summed_octaves(lasting, float(Most));
    const float reached = metal::clamp(1.0F - metal::log2(metal::max((at * (1.0F / pitch)).footprint(), FLT_MIN)), 0.0F, float(Most));
    const Dual<2> level = fold(Steps<Most>(metal::ceil(reached)), Dual<2>(), [&](const uint octave, const Dual<2>& held) {
        const float amplitude = metal::exp2(-brownian * float(octave)) * metal::saturate(reached - float(octave));
        return held + undulation(at, pitch * metal::exp2(-float(octave)), branch(seed, octave)) * amplitude;
    });
    return {level / metal::sqrt(whole), summed_octaves(lasting, reached) / whole};
}

static inline auto widest_margin(const material_fracture_filling& filling) -> float { return filling.margin_width * metal::exp(filling.margin_spread); }

[[gnu::always_inline]] static inline auto framed(const material_fractures& cracks, const Fracture_ground ground, const float depth = 0.0F, const float footprint = 0.0F, const Dual<2> scale = 1.0F)
    -> Fracture_frame {
    const Surface_location stock = ground.stock;
    const auto& set = cracks.network;

    enum Stream : uint { walls = 1U, zones = 2U, textures = 3U, bands = 4U, arrests = 5U, beads = 6U };

    constexpr float swing = 0.53F;
    constexpr float mean_gap = 0.31F;
    constexpr float widest_standard = 3.0F;
    const material_fracture_filling& filling = cracks.filling;
    const float pixel = stock.footprint();
    const float blur = metal::max(pixel, footprint);
    const float broad = safe_div(blur, pixel, 1.0F);
    const Surface_location sample{stock.point, stock.dx * broad, stock.dy * broad};
    const metal::float2x2 step(1.0F / broad);
    const auto axes = set.attitude();
    const auto across = metal::transpose(axes);
    const Wander strayed = wander(stock.point, set.walls.reach, set.walls.hurst, set.walls.ductility, blur, branch(set.seed, walls));
    const auto drawn_over = [&](const uint stream) { return set.zone > 0.0F ? patches<2U>(sample, float3(set.zone), branch(set.seed, stream)) : Unevenness<Dual<2>>{}; };
    const auto textured = drawn_over(textures);
    const auto bent = [&](const uint axis) { return float3(uint3(0U, 1U, 2U) == axis) + set.walls.amplitude * strayed.rate[int(axis)].xyz; };
    const auto strung = [&] {
        const Dual<2> swell = saturate(undulation(sample, float3(filling.bead), branch(set.seed, beads)).pulled_back(step) + 1.0F);
        const float seen = metal::saturate(metal::log2(filling.bead / metal::max(blur, FLT_MIN)) - 1.0F);
        return ((1.0F - swell * swell * (3.0F - 2.0F * swell)) * seen + mean_gap * (1.0F - seen)) * filling.beading;
    };
    const uint met = set.arrest > 0.0F ? ground.pieces.met(cracks.wall()) : 0U;
    const float3 aside = met != 0U && set.arrest < 1.0F ? set.arrest * set.size() * (unit_draws(pcg(uint3(met, set.seed, arrests))) - 0.5F) : float3(0.0F);
    const float faded = metal::max3(filling.alteration_reach, filling.clarity, cracks.motion.curl_reach * float(cracks.motion.curl * scale.value != 0.0F));
    const auto span = metal::float2x3(stock.dx, stock.dy) * set.walls.amplitude;
    const auto bend = [&](const int axis) { return strayed.relief(axis).curvature * span; };
    const Fracture_frame frame{
        .at = across * (stock.point + set.walls.amplitude * strayed.shift.xyz) + aside,
        .aside = aside,
        .rate = across * metal::float3x3(bent(0U), bent(1U), bent(2U)),
        .bend = {{bend(0), bend(1), bend(2)}},
        .unseen_slope = set.walls.amplitude * set.walls.amplitude * strayed.unseen_slope,
        .axes = axes,
        .stock = stock,
        .texture = {textured.standard.pulled_back(step), textured.seen},
        .gathering = strayed.uneven(3, stock),
        .density = safe_div(float3(1.0F), set.size()),
        .likely = set.share * exp(set.zoning * swing * drawn_over(zones).standard.pulled_back(step)),
        .aperture = set.aperture * scale,
        .feathering = filling.feathered_share(),
        .widest = metal::exp(widest_standard * set.aperture_spread) * (1.0F + filling.feathered_share()),
        .blur = pixel,
        .influence = metal::max3(-metal::log(least_share) * faded, depth, cracks.chips.reach()) + widest_margin(filling) + (filling.asymmetry > 0.0F ? filling.fade : 0.0F) + blur,
        .gap = filling.beading * filling.bead > 0.0F ? strung() : 0.0F,
        .seed = met != 0U && set.arrest >= 1.0F ? branch(set.seed, met) : set.seed,
        .worn = ground.worn
    };
    const auto banded = [&] {
        const float2 band(set.band);
        const Dual_vector<3, 2> place{{{frame.projected(frame.at.y, float3(0.0F, 1.0F, 0.0F)) / band.x, frame.projected(frame.at.x, float3(1.0F, 0.0F, 0.0F)) / band.y, 0.0F}}};
        const Wander grain = wander<2U>(place.value(), 1.0F, brownian, 1.0F, blur / metal::min(band.x, band.y), branch(set.seed, bands));
        const Dual<2> standard = composed<2>(grain.relief(0), place) / grain.deviation;
        const Dual<2> covered = saturate(0.5F + (standard + normal_quantile(set.gathered)) / metal::max(set.fraying, FLT_EPSILON));
        return mix(Dual<2>(set.gathered), covered, grain.seen);
    };
    const bool grouped = set.gathered > 0.0F && set.gathered < 1.0F && metal::min(set.band.x, set.band.y) > 0.0F;
    const auto selected = [&] { return max(set.shortest * set.finest * exp(M_LN2_F * set.coarsening * saturate(0.5F + 0.5F * frame.gathering.standard)), FLT_EPSILON); };
    return with<&Fracture_frame::least, &Fracture_frame::gathered>(frame, set.shortest * set.finest > 0.0F ? selected() : Dual<2>(), grouped ? banded() : Dual<2>(1.0F));
}

// --- [OPENING]

static inline auto openness(const Fracture_frame& frame, const uint name) -> Dual<2> {
    constexpr float fading = 0.25F;
    return Fractured::contact_share(saturate(0.5F + 0.5F * ((frame.likely - unit_draws(uint2(name)).x) / fading + frame.texture.standard)));
}

static inline auto openness(const Fracture_frame& frame, const uint name, const float span) -> Dual<2> {
    constexpr float2 opening_up(0.8F, 1.2F);
    const Dual<2> formed = frame.least.value > 0.0F ? smoothstep(opening_up.x, opening_up.y, span / frame.least) : Dual<2>(1.0F);
    return formed.value * frame.gathered.value > 0.0F ? openness(frame, name) * formed * frame.gathered : Dual<2>();
}

[[gnu::always_inline]] static inline auto approached(const Fracture_frame& frame, const float distance, const float3 gradient, const Fracture_approach near) -> Fracture_approach {
    const float3 climb = gradient * frame.rate;
    const float scale = safe_div(1.0F, metal::length(climb));
    return with<&Fracture_approach::wall, &Fracture_approach::scale>(near, Fracture_level{distance * scale, climb * scale}, scale);
}

inline auto Fracture_approach::left(const Surface_location at) const -> Dual<2> {
    const Dual<2> remote = shut.distance < pinch ? shut(at) / pinch : 1.0F;
    return Fractured::contact_share(remote.mapped(left(), 2.0F * (1.0F - remote.value), -2.0F));
}

template <typename Resolved>
[[gnu::always_inline]] static inline auto opened(
    const material_fractures& cracks, const Fracture_frame& frame, const Fracture_approach near, const Resolved resolved, const float radius, const Fractured& held) -> Fractured {
    const auto& set = cracks.network;
    const float distance = near.wall.distance;
    const Dual<2> open = near.open;
    const Fractured sound{.edge = INFINITY, .stock = held.stock, .bend = held.bend, .gathering = frame.gathering, .gap = frame.gap, .worn = frame.worn};
    const float3 facing = near.wall.pole * frame.axes;
    const float lean = metal::mix(1.0F, facing.x * facing.x, set.bias);
    const float generation = metal::powr(near.extent, set.scaling);
    const float mean = 0.5F * frame.aperture.value * generation * open.value * lean * metal::powr(metal::max(near.closing * near.left(), FLT_MIN), set.taper);
    const auto split = [&](const Dual<2>& factor) {
        const Fracture found = resolved();
        const Dual<2> left = near.left(frame.stock);
        const Dual<2> apart = frame.measured(found);
        const Dual<2> widest = min(0.5F * lean * found.opening * open * powr(max(left, FLT_MIN), set.taper) * factor, found.limit);
        const float bead_radius = 0.5F * cracks.filling.bead_width();
        const Dual<2> opening = widest.value > bead_radius ? widest - frame.gap * bead_radius : widest * (1.0F - frame.gap);
        const Dual<2> presence = open * left * found.end;
        const Dual<2> edge = apart - opening;
        const float aged = metal::powr(metal::min(generation, 1.0F), cracks.filling.alteration_scaling);
        const float altered = presence.value * aged * metal::exp(-safe_div(metal::max(edge.value, 0.0F), cracks.filling.alteration_reach * aged, INFINITY));
        const float3 gradient = found.gradient.value();
        const auto slopes = metal::transpose(metal::float3x2(found.gradient[0].slope, found.gradient[1].slope, found.gradient[2].slope));
        const float3 normal = near.wall.pole;
        const auto change = metal::transpose(frame.rate) * slopes + frame.curvature(gradient);
        const auto turning = (metal::float3x3(1.0F) - Dual<3>::outer(normal, normal)) * change * near.scale;
        return with<&Fractured::edge, &Fractured::opening, &Fractured::presence, &Fractured::altered, &Fractured::normal, &Fractured::turning, &Fractured::name, &Fractured::side, &Fractured::deep>(
            sound, edge, opening, presence, altered, normal, turning, found.name, found.side, set.depth(near.extent));
    };
    const auto moved = [&](const Fractured& face, const float wide) {
        const float inverse = 1.0F / near.breadth;
        const float rest = 1.0F - distance * inverse;
        const bool inside = wide * rest * rest > distance;
        const float carried = inside ? distance / wide : rest * rest;
        const float rate = inside ? 0.0F : -2.0F * inverse * rest;
        const float bend = inside ? 0.0F : 2.0F * inverse * inverse;
        const float3 along = frame.axes * float3(facing.y, -facing.x, 0.0F);
        const float3 push = wide * (near.wall.pole + along * (cracks.motion.slip * safe_div(1.0F, metal::length(facing.xy))));
        const float2 climb = frame.stock.differential(near.wall.pole);
        const Surface_location stock{held.stock.point - push * carried, held.stock.dx - push * (rate * climb.x), held.stock.dy - push * (rate * climb.y)};
        const metal::float3x3 turn(push * (bend * climb.x * climb.x), push * (bend * climb.x * climb.y), push * (bend * climb.y * climb.y));
        return with<&Fractured::stock, &Fractured::bend>(face, stock, held.bend - turn);
    };
    const auto parted = [&] {
        const bool reached = distance < mean * frame.widest + frame.influence + radius;
        const bool moves = mean > 0.0F && distance < near.breadth;
        const Dual<2> factor = reached || moves ? frame.opening_factor(set, near.name) : Dual<2>(1.0F);
        const Fractured face = reached ? split(factor) : sound;
        return moves ? moved(face, metal::min(mean * factor.value, near.limit)) : face;
    };
    return open.value > 0.0F ? parted() : sound;
}

// --- [SHEETS]

static inline auto stepped_aside(const float, const float2 jog) -> float { return jog.x; }

static inline auto stepped_aside(const Dual<2>& along, const float2 jog) -> Dual<2> { return along.mapped(jog.x, jog.y); }

template <typename State, typename Step>
[[gnu::always_inline]] static inline auto sheets(const material_fracture_network& set, const Fracture_frame& frame, const uint generation, const State state, const Step step) -> State {
    enum Draw : int { shift, pose_of_patch, offset_of_segment = 3, first_fork };

    constexpr uint first_sheet = 8U;
    constexpr float crossing = 0.125F;
    const float ratio = metal::select(1.0F, set.ratio, set.ratio > 0.0F);
    const float scale = metal::powr(ratio, float(generation));
    const float3 size = scale * set.size();
    const float limit = scale * set.sheet_limit();
    const float3 held = float3(size > 0.0F);
    const float3 at = frame.at * frame.density / scale;
    const uint seed = branch(frame.seed, first_sheet + generation);
    const Dual<2> mean = frame.aperture * metal::powr(scale, set.scaling);
    const float forking = metal::tan(set.branch_angle);
    const float shifting = scale * set.step;
    const float branched = float(set.branches > 0U) * forking * set.branch_length;
    const float reached = metal::max(mean.value * (metal::exp(set.aperture_spread) * (1.0F + frame.feathering)) + frame.influence, 2.0F * limit);
    const float settled = 0.5F * (set.spread * size.x + (0.5F * set.bend + branched) * size.y + shifting) + metal::min(reached, size.x);
    const float arm = 0.5F * (size.y + size.z);
    const float leaning = metal::min(metal::tan(set.turn), metal::max(0.5F * float(sheet_layers) * size.x - settled, 0.0F) * safe_div(1.0F, arm));
    const float bound = safe_div(settled + leaning * arm, size.x);
    const float first = metal::ceil(at.x - 0.5F - metal::min(bound, 0.5F * float(sheet_layers)));
    return fold(Steps<sheet_layers>(float(set.sized()) * (metal::floor(at.x - 0.5F + bound) - first + 1.0F)), state, [&](const uint index, const State& found) {
        const int layer = int(first) + int(index);
        const float2 patch = at.yz + unit_draws(int4(layer, 0, 0, shift), seed).xy;
        const float2 cell = metal::floor(patch) * held.yz;
        const int4 key(layer, int2(cell), pose_of_patch);
        const uint4 words = hashed(key, seed);
        const uint name = mixed_word(words.z);
        const float4 draw = unit_draws(words);
        const float reach = 0.5F * metal::powr(ratio, draw.x);
        const float half_length = reach * size.y;
        const Dual<2> open = openness(frame, name, 2.0F * half_length);
        const auto grown = [&] {
            const float4 pose = signed_draws(words << 16U);
            const float2 inside = (patch - cell - 0.5F - (0.5F - reach) * pose.xy) * held.yz;
            const float2 run = inside * size.yz;
            const float shallow = safe_div(1.0F, reach * size.z);
            const float tilt = leaning * pose.z;
            const float dip = leaning * pose.w;
            const float bow = set.bend * (2.0F * draw.w - 1.0F) / half_length;
            const float middle = (float(layer) + 0.5F + set.spread * (draw.y - 0.5F)) * size.x;
            const auto stepped = [&] {
                const float segment = scale * set.segment;
                const float section = run.x / segment;
                const float whole = metal::floor(section);
                const auto offset = [&](const float end) { return shifting * (unit_draws(int4(layer, int(whole + end), int(cell.x), offset_of_segment), seed).x - 0.5F); };
                const float2 ends(offset(0.0F), offset(1.0F));
                const float jog = metal::saturate((section - whole - 1.0F) / crossing + 1.0F);
                return float2(metal::mix(ends.x, ends.y, jog), (ends.y - ends.x) * float(jog > 0.0F && jog < 1.0F) / (crossing * segment));
            };
            const float2 jog = shifting * set.segment > 0.0F ? stepped() : float2(0.0F);
            const auto sheet = [&]<typename Number>(const Number along, const Number down) -> Fracture_course<Number> {
                const auto level = along * (1.0F / half_length);
                const auto deep = down * shallow;
                return {along * along * (0.5F * bow) + along * tilt + down * dip + stepped_aside(along, jog) + middle, along * bow + (tilt + jog.y), 1.0F - deep * deep - level * level};
            };
            const auto visited = [&](const auto course, const State& before) {
                const Fracture_course<float> here = course(run.x, run.y);
                const auto passed = [&] {
                    const float offside = frame.at.x - here.center;
                    const float side = metal::copysign(1.0F, offside);
                    const float3 gradient = side * float3(1.0F, -here.climb, -dip * held.z);
                    const Fracture_approach near = approached(frame,
                        metal::abs(offside),
                        gradient,
                        {.breadth = 2.0F * limit * here.closing,
                            .limit = limit * here.closing,
                            .span = 2.0F * half_length,
                            .extent = 2.0F * reach * scale,
                            .closing = here.closing,
                            .open = open,
                            .name = name});
                    const auto resolved = [&] {
                        const Fracture_course<Dual<2>> whole = course(frame.projected(run.x, float3(0.0F, 1.0F, 0.0F)), frame.projected(run.y, float3(0.0F, 0.0F, held.z)));
                        return Fracture{
                            .distance = side * (frame.projected(frame.at.x, float3(1.0F, 0.0F, 0.0F)) - whole.center),
                            .gradient = {{{side, -side * whole.climb, -side * dip * held.z}}},
                            .scale = near.scale,
                            .span = 2.0F * half_length,
                            .opening = mean * metal::powr(2.0F * reach, set.scaling) * powr(whole.closing, set.taper),
                            .limit = limit * whole.closing,
                            .side = side,
                            .end = whole.closing,
                            .name = name
                        };
                    };
                    return step(near, resolved, before);
                };
                return here.closing > 0.0F ? passed() : before;
            };
            const State parent = visited(sheet, found);
            return fold(Steps<material_fracture_branches>(set.branch_length > 0.0F ? set.branches : 0U), parent, [&](const uint child, const State& before) {
                const float4 fork = signed_draws(hashed(int4(key.xyz, first_fork + int(child) + pose_of_patch), seed));
                const float heading = metal::copysign(1.0F, fork.x);
                const float root = 2.0F * metal::abs(fork.x) - 1.0F;
                const float2 smaller = 1.0F - (1.0F - ratio) * metal::abs(fork.yw);
                const float side = metal::copysign(forking, fork.z) * smaller.y;
                const float shortness = 1.0F / (2.0F * set.branch_length * half_length * smaller.x);
                const float travelled = (run.x - root * half_length) * heading;
                const auto forked = [&]<typename Number>(const Number along, const Number down) -> Fracture_course<Number> {
                    const auto stem = sheet(along, down);
                    const auto travel = (along - root * half_length) * heading;
                    const auto left = 1.0F - travel * shortness;
                    const auto deep = down * shallow;
                    return {stem.center + travel * (left + 1.0F) * (0.5F * side), stem.climb + left * (side * heading), left * (1.0F - root * root - deep * deep) * ratio};
                };
                return travelled > 0.0F && travelled * shortness < 1.0F ? visited(forked, before) : before;
            });
        };
        return open.value > 0.0F ? grown() : found;
    });
}

// --- [FRAGMENTATION]

template <typename State, typename Step>
[[gnu::always_inline]] static inline auto network(const material_fracture_network& set, const Fracture_frame& frame, const State state, const Step step) -> Divided<State> {
    enum Draw : int { row_offset = 1, level_offset, first_face };

    constexpr uint cuts = 6U;
    constexpr float disorder = 0.1F;
    constexpr float3 precedence(4.0F, 2.0F, 1.0F);
    const float3 size = set.size();
    const float3 active_axes = float3(size > 0.0F);
    const float3 place = frame.at * frame.density;
    const float3 pixel = frame.blur * frame.density;
    const float lean = metal::tan(set.turn);
    const metal::float3x3 box = metal::float3x3(float3(active_axes.x, 0.0F, 0.0F), float3(0.0F, active_axes.y, 0.0F), float3(0.0F, 0.0F, active_axes.z)) / 12.0F;
    const auto basis = frame.pixel();
    const float shorter = metal::min(set.across, set.along);
    const auto walled = [&](const float distance, const float3 gradient, const float breadth, const float extent, const Fracture_level shut, const uint name) {
        const float span = extent * shorter;
        return approached(frame,
            distance,
            gradient,
            {.shut = shut, .breadth = breadth, .limit = extent * set.fragment_limit(), .span = span, .extent = extent, .pinch = 0.5F * span, .open = openness(frame, name, span), .name = name});
    };
    const auto parting = [&](const Fracture_approach near, const float distance, const Dual_vector<3, 2>& gradient, const float side) {
        const Dual<2> projected = frame.projected(distance, gradient.value());
        const auto change = metal::float3x2(gradient[0].slope, gradient[1].slope, gradient[2].slope);
        return Fracture{
            .distance = with<&Dual<2>::curvature>(projected, projected.curvature + change * basis),
            .gradient = gradient,
            .scale = near.scale,
            .span = near.span,
            .opening = frame.aperture * metal::powr(near.extent, set.scaling),
            .limit = near.limit,
            .side = side,
            .end = 1.0F,
            .name = near.name
        };
    };

    struct Block {
        float3 center;
        int3 cell;
        uint identity;
        float level;
        float radius;
    };

    const auto block_at = [&](const float middle, const int3 corner) {
        const int column = int(metal::floor(place.x - middle)) + corner.x;
        const float aside = unit_draws(int4(column, 0, 0, row_offset), frame.seed).x;
        const int row = int(metal::floor(place.y + aside - middle)) + corner.y;
        const float below = active_axes.z * unit_draws(int4(column, row, 0, level_offset), frame.seed).x;
        const int3 cell(column, row, int(metal::floor(place.z + below - middle * active_axes.z)) + corner.z);
        const uint4 words = hashed(int4(cell, 0), frame.seed);
        const float3 center = float3(cell) + (0.5F + disorder * set.maturity * set.spread * signed_draws(words << 16U).xyz) * active_axes - float3(0.0F, aside, below);
        const float3 offset = place - center;
        const float3 squared = offset * offset;
        const float square = metal::sqrt(metal::length(squared));
        return Block{center, cell, words.x, metal::mix(square, 0.5F * metal::length_squared(offset), set.maturity), square};
    };
    const auto fragment_from_block = [&](const Block home) { return Piece{.center = home.center, .spread = box, .identity = home.identity, .whole = false, .divided = 0U}; };
    const auto stacked = [&] {
        const Block home = block_at(0.0F, int3(0));
        const float3 local = place - home.center;
        const float3 side = metal::copysign(float3(1.0F), local);
        return fold(Steps<3U>(), Divided<State>{fragment_from_block(home), state, {}}, [&](const uint axis, const Divided<State>& before) {
            const int3 lanes = int3(0, 1, 2) - int(axis);
            const int3 cell = metal::select(metal::select(int3(0), home.cell, lanes < 0), home.cell + int3(side > 0.0F), lanes == 0);
            const auto faced_by = [&] {
                const float3 gradient = -side * float3(lanes == 0) * frame.density;
                const float distance = 0.5F - metal::abs(local[axis]);
                const uint name = hashed(int4(cell, first_face + int(axis)), frame.seed).x;
                const Fracture_approach near = walled(distance, gradient, 0.5F * size[axis], 1.0F, before.shut, name);
                const auto resolved = [&] { return parting(near, distance, Dual_vector<3, 2>::made([&](const int i) { return gradient[i]; }), -side[axis]); };
                return Divided<State>{before.piece, step(near, resolved, before.state), before.shut.nearer(near.wall.stopping(near.open.value))};
            };
            return active_axes[axis] > 0.0F ? faced_by() : before;
        });
    };
    const auto relaxed = [&] {
        constexpr uint most = 8U;
        const Steps<most> corners(4U << uint(active_axes.z));
        const auto blocks = collected<most>([&](const uint index) { return index < corners.count ? block_at(0.5F, int3(index & 1U, (index >> 1U) & 1U, index >> 2U)) : Block{.level = INFINITY}; });
        const uint own = fold(corners, 0U, [&](const uint index, const uint best) { return blocks[index].level < blocks[best].level ? index : best; });
        const Block home = blocks[own];
        const auto climbing = [&](const Block block) {
            const float3 offset = place - block.center;
            const float3 radial = offset * safe_div(1.0F, block.radius);
            return metal::mix(radial * radial * radial, offset, set.maturity);
        };
        const float3 inside = climbing(home);
        const auto walls = collected<most>([&](const uint index) {
            const Block other = blocks[index];
            const auto wall = [&] {
                const float breadth = 0.5F * metal::length((other.center - home.center) * size);
                return walled(other.level - home.level, (climbing(other) - inside) * frame.density, breadth, 1.0F, {}, other.identity ^ home.identity);
            };
            return index != own && index < corners.count ? wall() : Fracture_approach{};
        });
        const auto stopped = [&](const uint index) {
            return fold(corners, Fracture_level{}, [&](const uint other, const Fracture_level held) {
                const Fracture_level stop = walls[other].wall.stopping(walls[other].open.value);
                const auto beside = [&] { return held.nearer(stop.stopping(openness(frame, blocks[other].identity ^ blocks[index].identity, shorter).value)); };
                return other != index && stop.distance < metal::min(held.distance, walls[index].pinch) ? beside() : held;
            });
        };
        const auto coordinates = [&] { return Dual_vector<3, 2>::made([&](const int axis) { return frame.projected(place[axis], float3(int3(0, 1, 2) == axis) * frame.density); }); };
        const auto gradient = [&](const Block block) {
            const auto offset = coordinates() - block.center;
            const float inverse = safe_div(1.0F, block.radius);
            const float3 radial = offset.value() * inverse;
            const float3 direction = radial * radial * radial;
            const auto bend = (Dual<3>::diagonal(radial * radial) - Dual<3>::outer(direction, direction)) * (3.0F * inverse);
            const Dual<2> radius = composed<3>(Dual<3>(block.radius, direction, bend), coordinates());
            const auto unit = offset * radius.mapped(inverse, -inverse * inverse, 2.0F * inverse * inverse * inverse);
            return Dual_vector<3, 2>::made([&](const int axis) {
                const float component = radial[axis];
                return mix(unit[axis].mapped(direction[axis], 3.0F * component * component, 6.0F * component), offset[axis], set.maturity);
            });
        };
        return fold(corners, Divided<State>{fragment_from_block(home), state, {}}, [&](const uint index, const Divided<State>& before) {
            const auto faced_by = [&] {
                const Fracture_approach near = with<&Fracture_approach::shut>(walls[index], stopped(index));
                const auto resolved = [&] {
                    const float side = metal::copysign(1.0F, metal::dot(home.center - blocks[index].center, precedence));
                    return parting(near, blocks[index].level - home.level, (gradient(blocks[index]) - gradient(home)) * frame.density, side);
                };
                return Divided<State>{before.piece, step(near, resolved, before.state), before.shut.nearer(near.wall.stopping(near.open.value))};
            };
            return index != own ? faced_by() : before;
        });
    };
    const auto divided = [&] {
        return fold(
            Steps<material_fracture_divisions>(set.halvings()),
            set.maturity > 0.0F ? relaxed() : stacked(),
            [&](const uint generation, const Divided<State>& parent) {
                const uint4 words = pcg(uint4(parent.piece.identity, generation, frame.seed, cuts));
                const float4 draw = unit_draws(words);
                const float4 pose = signed_draws(words << 16U);
                const metal::float3x3 spread = parent.piece.spread;
                const float3 preference = parent.piece.variances() * (0.5F + draw.xyz);
                const float3 longest = float3(preference == metal::max3(preference.x, preference.y, preference.z));
                const float3 normal = metal::normalize((longest + lean * pose.xyz) * active_axes);
                const float3 reached = spread * normal;
                const float narrowness = metal::rsqrt(metal::dot(normal, reached));
                const float3 along = safe_normalize(metal::cross(normal, metal::select(float3(0.0F, 0.0F, 1.0F), pose.zxy, bool3(active_axes.z > 0.0F))));
                const float variance = metal::max(metal::dot(along, spread * along), FLT_MIN);
                const float shortness = metal::rsqrt(variance);
                const float breadth = variance * shortness;
                const float3 offset = place - parent.piece.center;
                const float run = metal::dot(along, offset) * shortness;
                const float bow = set.bend * pose.w / uniform_half_width;
                const float cut = set.spread * (draw.w - 0.5F);
                const float value = metal::dot(normal, offset) - uniform_half_width * cut * metal::dot(normal, reached) * narrowness + 0.5F * bow * breadth * (run * run - 1.0F);
                const float beside = metal::copysign(1.0F, value);
                const float narrowed = 0.5F * (1.0F - beside * cut);
                const metal::float3x3 taken = Dual<3>::outer(reached, reached * ((1.0F - narrowed * narrowed) * narrowness * narrowness));
                const Piece child{
                    .center = parent.piece.center + reached * (0.5F * uniform_half_width * (cut + beside) * narrowness),
                    .spread = spread - taken,
                    .identity = words.x + uint(value > 0.0F),
                    .whole = unit_draws(uint2(mixed_word(words.y))).x > set.division,
                    .divided = generation + 1U
                };
                const float level = metal::abs(value);
                const float3 climb = beside * (normal + bow * run * along) * frame.density;
                const Fracture_approach whole =
                    walled(level, climb, 2.0F * uniform_half_width * metal::dot(normal, reached) * narrowness * narrowed, 2.0F * uniform_half_width * breadth, parent.shut, mixed_word(words.z));
                const Fracture_approach near = with<&Fracture_approach::breadth>(whole, whole.breadth * whole.scale);
                const auto resolved = [&] {
                    const Dual<2> slope = bow * frame.projected(run, along * frame.density * shortness);
                    return parting(near, level, Dual_vector<3, 2>::made([&](const int axis) { return beside * (normal[axis] + slope * along[axis]) * frame.density[axis]; }), beside);
                };
                return Divided<State>{child, step(near, resolved, parent.state), parent.shut.nearer(near.wall.stopping(near.open.value))};
            },
            [&](const Divided<State>& parent) { return !parent.piece.whole && metal::all(parent.piece.variances() >= pixel * pixel * active_axes); });
    };
    return set.divides() ? divided() : Divided<State>{Piece{}, state, {}};
}

template <typename State, typename Step>
[[gnu::always_inline]] static inline auto fractures(const material_fracture_network& set, const Fracture_frame& frame, const State initial, const Step step) -> Divided<State> {
    const auto broken = network(set, frame, initial, [&](const Fracture_approach near, const auto resolved, const State& current) { return step(near, resolved, set.rounding * near.span, current); });
    const auto crossed = [&](const Fracture_approach near, const auto resolved, const State& current) { return step(near, resolved, 0.0F, current); };
    const State whole = fold(Steps<material_fracture_sheets>(set.sheets), broken.state, [&](const uint generation, const State& current) { return sheets(set, frame, generation, current, crossed); });
    return {broken.piece, whole, broken.shut};
}

[[gnu::always_inline]] static inline auto displaced(const material_fractures& cracks, const Fracture_frame& frame, const Piece& piece, const Fractured& found) -> Fractured {
    const auto& set = cracks.network;
    constexpr uint spins = 7U;
    constexpr uint settles = 9U;
    const float3 center = frame.axes * (piece.center * set.size() - frame.aside);
    const auto spun = [&] {
        const float4 pose = signed_draws(pcg(uint4(piece.identity, frame.seed, spins, 0U)));
        const auto spin = turned(safe_normalize(pose.xyz), cracks.motion.rotation * pose.w);
        const Surface_location stock{center + spin * (found.stock.point - center), spin * found.stock.dx, spin * found.stock.dy};
        return with<&Fractured::stock, &Fractured::bend, &Fractured::normal, &Fractured::turning, &Fractured::rotation>(
            found, stock, spin * found.bend, spin * found.normal, spin * found.turning, spin);
    };
    const uint remaining = Steps<material_fracture_divisions>(set.halvings()).count - piece.divided;
    const float3 variances = piece.variances();
    const float breadth = metal::sqrt(set.across * set.along * metal::sqrt(144.0F * variances.x * variances.y));
    const auto rested = [&] {
        const float4 draw = normal_quantile(unit_draws(pcg(uint4(piece.identity, frame.seed, settles, 0U))));
        const float grown = metal::sqrt(safe_div(metal::sqrt(set.across * set.along), breadth, 1.0F)) * frequency_clamp(safe_div(frame.blur, breadth));
        const float3 lean = frame.axes * float3(draw.yz, 0.0F) * (M_SQRT1_2_F * cracks.motion.tilt * grown);
        return Dual<2>(draw.x * cracks.motion.rise * grown + metal::dot(frame.stock.point - center, lean), frame.stock.differential(lean));
    };
    const auto finer = [&] {
        const Dual<2> opening = frame.aperture * metal::powr(breadth / metal::min(set.across, set.along), set.scaling);
        const float growth = set.division * metal::exp2(0.5F - 0.5F * set.scaling);
        const float total = summed_octaves(growth, float(remaining));
        const Dual<2> span = opening * total;
        const auto beaded = [&] {
            const float width = cracks.filling.bead_width();
            const auto broad = [&] {
                const float crossing = safe_div(2.0F * metal::log2(opening.value / width), set.scaling, float(remaining));
                const float wide = metal::min(metal::ceil(crossing), float(remaining));
                const float kept = summed_octaves(growth, wide);
                const Dual<2> between = opening * kept - width * summed_octaves(M_SQRT2_F * set.division, wide);
                return mix(span, between, frame.gap, kept / total);
            };
            return opening.value > width ? broad() : span * (1.0F - frame.gap);
        };
        const Dual<2> load = frame.likely * (frame.gap.value > 0.0F ? beaded() : span) / breadth;
        const float passed = metal::exp(-load.value);
        return load.mapped(shading::removed_share(load.value, passed), passed, -passed);
    };
    const bool loose = set.divides() && cracks.motion.rise + cracks.motion.tilt > 0.0F;
    return with<&Fractured::piece, &Fractured::unseen, &Fractured::center, &Fractured::settled>(
        set.divides() && cracks.motion.rotation > 0.0F ? spun() : found, piece.identity, set.divides() && !piece.whole && remaining > 0U ? finer() : 0.0F, center, loose ? rested() : Dual<2>());
}

[[gnu::always_inline]] static inline auto fractures(const material_fractures& set, const Fracture_ground ground, const Dual<2> scale = 1.0F, const float depth = 0.0F) -> Fractured {
    const Fracture_frame frame = framed(set, ground, depth, 0.0F, scale);
    const Fractured whole{.edge = INFINITY, .stock = ground.stock, .gathering = frame.gathering, .gap = frame.gap, .worn = ground.worn};
    const auto split = fractures(set.network, frame, whole, [&](const Fracture_approach near, const auto resolved, const float radius, const Fractured& current) {
        return current.joined(opened(set, frame, near, resolved, radius, current), radius);
    });
    return displaced(set, frame, split.piece, split.state);
}

// --- [FILLING]

static inline auto slotted(const material_fractures& set, const Fractured& found, const Dual<2>& blur, const Dual<2>& scale) -> Fracture_slot {
    constexpr float drawn = 2.0F;
    const material_fracture_network& network = set.network;
    const auto emptied = [&](const float deep) { return set.filling.open > 0.0F ? deep * (1.0F - metal::powr(1.0F - set.filling.open, 1.0F / (1.0F + network.closing))) : 0.0F; };
    const auto seated = [&](const float exposed, const float deep) { return deep < INFINITY ? metal::powr(metal::saturate(1.0F - exposed / deep), network.closing) : 1.0F; };
    const auto lit = [](const float width, const float deep) {
        const float floor = metal::min(deep, drawn * width);
        return deep < INFINITY ? metal::sqrt(safe_div(width * width + 4.0F * floor * floor, width * width + 4.0F * deep * deep, 1.0F)) : 0.0F;
    };
    const auto cut = [&] {
        const float width = 2.0F * found.opening.value;
        const float top = emptied(found.deep);
        const float floor = metal::min(top, drawn * width);
        const float run = 1.0F - metal::powr(1.0F - metal::min(floor / found.deep, 1.0F), network.closing);
        const Dual<2> cover = found.within((1.0F - 0.5F * run) * found.opening, run * found.opening);
        const auto walled = [&] {
            const Dual<2> across = max((found.edge + found.opening) / found.opening, FLT_EPSILON);
            return min(found.deep * (1.0F - powr(across, 1.0F / network.closing)), floor);
        };
        const float plain = metal::smoothstep(1.0F, 2.0F, safe_div(run * found.opening.value, blur.value));
        const Dual<2> level = mix(cover * floor, plain > 0.0F && found.edge.value < 0.0F ? walled() : Dual<2>(), plain);
        const float exposed = found.worn > 0.0F ? metal::max(level.value + found.worn, top) : top;
        return Fracture_slot{found.presence * level, 1.0F - found.presence.value * cover.value * (1.0F - lit(width, top)), seated(exposed, found.deep)};
    };
    const auto unresolved = [&](const Fracture_slot seen) {
        const float extent = network.finest / metal::sqrt(network.across * network.along);
        const float width = network.aperture * scale.value * metal::powr(extent, network.scaling);
        const float deep = network.depth(extent);
        const float top = emptied(deep);
        return Fracture_slot{
            mix(seen.depth, metal::min(top, drawn * width), found.unseen), seen.light * (1.0F - found.unseen.value * (1.0F - lit(width, top))), seen.seat, seated(metal::max(top, found.worn), deep)
        };
    };
    const Fracture_slot seen = found.presence.value * found.opening.value > 0.0F ? cut() : Fracture_slot{};
    return found.unseen.value > 0.0F ? unresolved(seen) : seen;
}

[[gnu::always_inline]] static inline auto filled(const material_fractures& set, const Fractured& found, const Dual<2> scale = 1.0F) -> Filled {
    constexpr uint laminae = 5U;
    constexpr uint splinters = 20U;
    constexpr float thinning = 1.0F / 24.0F;
    constexpr float grouping = 4.0F;
    const material_fracture_filling& filling = set.filling;
    const material_constituent mineral = filling.body.stated() ? filling.body : filling.core.stated() ? filling.core : filling.margin;
    const material_constituent residual = filling.margin.stated() ? filling.margin : mineral;
    const material_constituent interior = filling.core.stated() ? filling.core : mineral;
    const Dual<2> blur = found.stock.footprint(found.bend);
    const Dual<2> split = filling.feathered_share() * found.opening;
    const Dual<2> bare = found.presence.value > 0.0F ? coverage((found.edge + found.opening) * found.side) * filling.asymmetry : 0.0F;
    const Dual<2> batter = filling.batter * (1.0F - filling.asymmetry + bare);
    const Dual<2> residue = 0.5F * (1.0F - bare) * (1.0F - found.gap) * min(found.presence * filling.margin_width * found.gathering(filling.margin_spread), widest_margin(filling));
    const bool near = found.presence.value > 0.0F && found.edge.value < residue.value + split.value + blur.value;
    const Dual<2> reach = filling.clarity > 0.0F && found.edge.value > 0.0F ? filling.clarity * found.facing() : 0.0F;
    const auto visible = [&] {
        const Dual<2> fraction = found.opening.value >= blur.value ? 1.0F : found.opening / blur;
        return 0.5F * found.presence * fraction * exp(found.edge / reach);
    };
    const Dual<2> shown = reach.value < -FLT_MIN ? visible() : 0.0F;
    const auto fading = [&] {
        const Dual<2> left = saturate(1.0F - max(found.edge, 0.0F) / filling.fade);
        return left * left * bare * (found.presence * (1.0F - found.gap));
    };
    const Dual<2> beyond = max(bare.value > 0.0F && filling.fade > 0.0F && found.edge.value < filling.fade ? fading() : 0.0F, shown);
    const auto laminated = [&] {
        const auto position = [&](const int axis) {
            const auto curvature = metal::float2x2(found.bend[0][axis], found.bend[1][axis], found.bend[1][axis], found.bend[2][axis]);
            return thinning * Dual<2>(found.stock.point[axis], float2(found.stock.dx[axis], found.stock.dy[axis]), curvature);
        };
        const auto at = Dual_vector<3, 2>{{{found.edge, position(0), position(1)}}} * (1.0F / filling.band);
        const Dual<2> pixel = blur / filling.band;
        const Wander bands = wander<5U>(at.value(), grouping, brownian, 1.0F, pixel.value, branch(set.network.seed ^ found.name, laminae));
        return Dual_vector<3, 2>::made([&](const int lane) { return composed<3>(bands.relief(lane + 1), at) + pixel.mapped(0.0F, bands.blur_rate[lane + 1]); });
    };
    const bool banded = filling.band > 0.0F && (filling.banding > 0.0F || filling.feathering > 0.0F || filling.core_share > 0.0F);
    const auto layered = banded && (near || beyond.value > least_share) ? laminated() : Dual_vector<3, 2>{};
    const Fractured torn = with<&Fractured::edge>(found, found.edge + split * min(max(layered[0], -1.0F), 1.0F));
    const Fracture_slot slot = filling.open > 0.0F || found.worn * set.network.closing > 0.0F ? slotted(set, found, blur, scale) : Fracture_slot{};
    const Dual<2> seat = slot.seat * found.opening;
    const Dual<2> depth = found.opening.value > FLT_MIN ? saturate(-torn.edge / found.opening) : 0.0F;
    const Dual<2> granular = safe_div(filling.bead, max(filling.bead, found.opening));
    const Dual<2> core = filling.core_share > 0.0F ? saturate(filling.core_share + depth - 1.0F + layered[1] + granular * (filling.beading - 2.0F * found.gap)) : 0.0F;
    const auto seam = [&] { return max(torn.within(seat + residue) - torn.within(max(seat - residue, 0.0F)), 0.0F); };
    const Dual<2> drawn_share = max(near ? torn.within((1.0F - 0.5F * batter) * seat, batter * seat) : 0.0F, beyond);
    const Dual<2> share = mix(drawn_share, slot.fine, found.unseen);
    const Dual<2> margin = near && residue.value > 0.0F && residual.stated() ? seam() : 0.0F;
    const Dual<2> lift = found.lift(set.motion, scale);
    const Dual<2> band = saturate(filling.banding * layered[2]);
    const material_constituent body = share.value > 0.0F ? mixed<Mixing::intimate>(mixed<Mixing::intimate>(mineral, residual, band.value), interior, core.value) : mineral;
    const Dual<2> relief = mix(mix(mineral.relief, residual.relief, band), interior.relief, core);
    const Dual<2> face = found.presence.value > 0.0F ? found.presence * coverage(-found.edge) : Dual<2>();
    const Chipped chip = set.chips.lost(-found.edge, face, found.stock, branch(set.network.seed, splinters));
    const Dual<2> rise = share * relief + margin * residual.relief + lift + (1.0F - share) * (found.settled * scale) - slot.depth - chip.loss;
    return {
        body,
        residual,
        filling.opacity * float(mineral.stated()),
        share,
        margin,
        rise,
        metal::mix(float3(1.0F), float3(filling.alteration), metal::saturate(filling.alteration_strength * found.altered * found.gathering(filling.alteration_spread).value)),
        slot.light,
        chip.share.value
    };
}

[[gnu::always_inline]] static inline auto mineralized(const Surface_state& host, const Filled& vein, const uint2 kinds) -> Surface_state {
    const auto kept = [&](const float4 color) { return float4(color.rgb * vein.kept, color.a); };
    const auto walls = with<&metal_surface_properties::base, &metal_surface_properties::subsurface>(host.surface, kept(host.surface.base), kept(host.surface.subsurface));
    const auto altered = host.with<&Surface_state::surface>(walls);
    const auto laid = [&] {
        const auto body = with<&metal_surface_properties::roughness>(phase_mixed(walls, vein.body.surface(), vein.opacity), vein.body.roughness);
        return altered.replaced(body, vein.share, kinds.x).replaced(vein.residue.surface(), vein.margin, kinds.y);
    };
    return (vein.body.stated() ? laid() : altered).with<&Surface_state::local_visibility, &Surface_state::wear>(host.local_visibility * vein.light, metal::max(host.wear, vein.worn)).raised(vein.rise);
}

[[gnu::always_inline]] inline auto material_fractures::parted(const Surface_state held, const Fractured& found) const -> Surface_state {
    const bool loose = network.divides() && !filling.healed();
    return held.with<&Surface_state::stock, &Surface_state::pieces>(found.stock, loose ? held.pieces.parted(found.piece, wall()) : held.pieces);
}

template <typename Older>
[[gnu::always_inline]] static inline auto fractured(const material_fractures& set, const Fractured& found, const Surface_state& held, const Older older, const Dual<2> scale = 1.0F) -> Surface_state {
    const Surface_state host = older(set.parted(held, found));
    return mineralized(host.with<&Surface_state::stock>(held.stock), filled(set, found, scale), uint2(1U, 2U));
}

template <typename Older>
[[gnu::always_inline]] static inline auto fractured(const material_fractures& set, const Surface_state& held, const Older older, const Dual<2> scale = 1.0F) -> Surface_state {
    return fractured(set, fractures(set, held, scale), held, older, scale);
}

[[gnu::always_inline]] inline auto material_fractures::operator()(const Surface_state held) const -> Surface_state {
    return fractured(*this, held, [](const Surface_state older) { return older; });
}

#endif
