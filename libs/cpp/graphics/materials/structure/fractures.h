#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"
#include "relief.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_fracture_divisions = 24, material_fracture_sheets = 6, material_fracture_branches = 4 };

#ifdef __METAL_VERSION__
constexpr constant uint sheet_layers = 6U;
constexpr constant float uniform_half_width = 1.7320508F;
constexpr constant float least_share = 1.0F / 256.0F;
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_constituent {
    packed_float3 color COLOR("Color light leaves with, linear Rec.709");
    packed_float3 free_path PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Mean free path per channel");
    float scattering PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of light that scatters inside");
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
    auto bead_width() const -> float { return bead / 8.0F; }

    auto feathered_share() const -> float { return band > 0.0F ? feathering : 0.0F; }
#endif
} material_fracture_filling;

typedef struct material_fracture_network {
    material_fracture_walls walls;
    float across PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between the oldest fractures across the set") USUAL(0.01F, 2.0F);
    float along PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length of the oldest fractures, or of a fragment along the set") USUAL(0.01F, 4.0F);
    float down PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Their depth into the body, 0 for a surface alone") USUAL(0.01F, 4.0F);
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
    uint32_t divisions PARAMETER(parameter_unit_one, 0, material_fracture_divisions, "Times a fragment divides in two, each fracture ending on an older one");
    float division PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the fragments that divide again after each cut while divisions remain");
    float healing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "T junctions between the oldest fragments at 0, Y junctions between hexagons at 1");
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
    uint32_t seed MEANING("Draw of the block");
#ifdef __METAL_VERSION__
    auto size() const -> float3 { return float3(across, along, down); }

    auto sized() const -> bool { return metal::min(across, along) > 0.0F; }

    auto active() const -> bool { return (sheets > 0U || divisions > 0U) && sized(); }

    auto divides() const -> bool { return divisions > 0U && sized(); }

    auto sheet_limit() const -> float { return 0.125F * across; }

    auto fragment_limit() const -> float { return 0.25F * metal::min(across, along); }

    auto maximum_opening() const -> float { return metal::max(sheets > 0U ? sheet_limit() : 0.0F, divides() ? fragment_limit() : 0.0F); }
#endif
} material_fracture_network;

typedef struct material_fracture_motion {
    float slip PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Distance the sides slid over the opening");
    float rotation PARAMETER(parameter_unit_radian, 0.0F, 3.14F, "Largest turn of the material carried by a divided fragment about its center");
    float curl PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Lift of fragment edges");
    float curl_reach PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Distance from the edge over which a fragment lifts, 0 for none") USUAL(0.001F, 0.05F);
} material_fracture_motion;

typedef struct ROLE(finish, 1.0F) material_fractures {
    material_fracture_network network;
    material_fracture_motion motion;
    material_fracture_filling filling;
    STAGE
} material_fractures;

#ifdef __METAL_VERSION__

struct Fracture {
    Dual<2> distance;
    Dual_vector<3, 2> gradient;
    float span;
    Dual<2> opening;
    Dual<2> limit;
    float pinch;
    float side;
    Dual<2> end;
    uint name;

    auto inverse_length() const -> Dual<2> { return safe_div(1.0F, length(gradient)); }

    auto direction() const -> Dual_vector<3, 2> { return gradient * inverse_length(); }
};

struct Fracture_frame {
    float3 at;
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

    auto pixel() const -> metal::float2x3 { return rate * metal::float2x3(stock.dx, stock.dy); }

    auto curvature(const float3 gradient) const -> metal::float2x3 {
        const float3 direction = axes * gradient;
        return bend[0] * direction.x + bend[1] * direction.y + bend[2] * direction.z;
    }

    auto projected(const float value, const float3 gradient) const -> Dual<2> { return {value, gradient * pixel(), metal::transpose(metal::float2x3(stock.dx, stock.dy)) * curvature(gradient)}; }

    auto measured(const Fracture& found) const -> Dual<2> { return found.distance * found.inverse_length() + stock.hidden(2.0F * unseen_slope); }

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
    Dual<2> closed = INFINITY;
    Unevenness<Dual<2>> gathering;
    Dual<2> gap;
    Dual<2> side;
    Dual<2> unseen;
    float3 center = 0.0F;
    metal::float3x3 rotation = metal::float3x3(1.0F);

    auto influence(const Dual<2> reach) const -> Dual<2> {
        const auto falloff = [&] {
            const Dual<2> remaining = exp(-max(edge, 0.0F) / reach);
            return remaining * smoothstep(least_share, 2.0F * least_share, remaining);
        };
        return reach.value > 0.0F && metal::isfinite(edge.value) ? falloff() : Dual<2>();
    }

    auto lift(const material_fracture_motion motion, const Dual<2> share) const -> Dual<2> { return motion.curl * influence(motion.curl_reach) * share; }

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
        const Fractured face = with<&Fractured::edge, &Fractured::opening, &Fractured::presence, &Fractured::altered, &Fractured::normal, &Fractured::turning, &Fractured::name, &Fractured::side>(next,
            select(edge, next.edge, nearer),
            select(opening, next.opening, nearer),
            select(presence, next.presence, nearer),
            metal::max(altered, next.altered),
            metal::select(normal, next.normal, bool3(nearer)),
            nearer ? next.turning : turning,
            metal::select(name, next.name, nearer),
            select(side, next.side, nearer));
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

struct Filled {
    material_constituent body;
    material_constituent residue;
    float opacity;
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
    uint divided;

    auto variances() const -> float3 { return float3(spread[0].x, spread[1].y, spread[2].z); }
};

template <typename State>
struct Divided {
    Piece piece;
    State state;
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

static inline auto framed(const material_fractures& cracks, const Surface_location stock, const float depth = 0.0F, const float footprint = 0.0F, const Dual<2> scale = 1.0F) -> Fracture_frame {
    const auto& set = cracks.network;

    enum Stream : uint { walls = 1U, zones = 2U, textures = 3U, beads = 6U };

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
    const float faded = metal::max3(filling.alteration_reach, filling.clarity, cracks.motion.curl_reach * float(cracks.motion.curl * scale.value > 0.0F));
    const auto span = metal::float2x3(stock.dx, stock.dy) * set.walls.amplitude;
    const auto bend = [&](const int axis) { return strayed.relief(axis).curvature * span; };
    return {
        .at = across * (stock.point + set.walls.amplitude * strayed.shift.xyz),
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
        .influence = metal::max(-metal::log(least_share) * faded, depth) + widest_margin(filling) + (filling.asymmetry > 0.0F ? filling.fade : 0.0F) + blur,
        .gap = filling.beading * filling.bead > 0.0F ? strung() : 0.0F
    };
}

// --- [OPENING]

static inline auto openness(const Fracture_frame& frame, const uint name) -> Dual<2> {
    constexpr float fading = 0.25F;
    return Fractured::contact_share(saturate(0.5F + 0.5F * ((frame.likely - unit_draws(uint2(name)).x) / fading + frame.texture.standard)));
}

static inline auto opened(const material_fractures& cracks, const Fracture_frame& frame, const Fracture& found, const float radius, const Fractured& held) -> Fractured {
    const auto& set = cracks.network;
    const Dual<2> distance = frame.measured(found);
    const Dual<2> open = openness(frame, found.name);
    const Dual<2> closed = open.value < 1.0F ? min(held.closed, distance / (1.0F - open)) : held.closed;
    const Fractured sound{.edge = INFINITY, .stock = held.stock, .bend = held.bend, .closed = closed, .gathering = frame.gathering, .gap = frame.gap};
    const Dual<2> remote = held.closed.value < found.pinch ? held.closed / found.pinch : 1.0F;
    const Dual<2> left = Fractured::contact_share(remote.mapped(remote.value * (2.0F - remote.value), 2.0F * (1.0F - remote.value), -2.0F));
    const auto split = [&](const Dual<2>& mean) {
        const Dual<2> widest = min(mean * frame.opening_factor(set, found.name), found.limit);
        const float bead_radius = 0.5F * cracks.filling.bead_width();
        const Dual<2> opening = widest.value > bead_radius ? widest - frame.gap * bead_radius : widest * (1.0F - frame.gap);
        const Dual<2> presence = open * left * found.end;
        const Dual<2> edge = distance - opening;
        const float altered = presence.value * metal::exp(-safe_div(metal::max(edge.value, 0.0F), cracks.filling.alteration_reach, INFINITY));
        const float3 gradient = found.gradient.value();
        const auto slopes = metal::transpose(metal::float3x2(found.gradient[0].slope, found.gradient[1].slope, found.gradient[2].slope));
        const float3 climb = gradient * frame.rate;
        const float3 normal = safe_normalize(climb);
        const auto change = metal::transpose(frame.rate) * slopes + frame.curvature(gradient);
        const auto turning = (metal::float3x3(1.0F) - Dual<3>::outer(normal, normal)) * change * safe_div(1.0F, metal::length(climb));
        return with<&Fractured::edge, &Fractured::opening, &Fractured::presence, &Fractured::altered, &Fractured::normal, &Fractured::turning, &Fractured::name, &Fractured::side>(
            sound, edge, opening, presence, altered, normal, turning, found.name, found.side);
    };
    const auto parted = [&] {
        const auto away = found.direction();
        const Dual<2> mean = 0.5F * found.opening * open * mix(1.0F, squared(away[0]), set.bias) * powr(max(left, FLT_MIN), set.taper);
        const float reached = mean.value * frame.widest + frame.influence + radius;
        const Fractured face = distance.value < reached ? split(mean) : sound;
        const auto moved = [&] {
            const Dual<2> carried = 1.0F - distance * (0.5F / found.limit);
            const Dual<2> span = length(away[0], away[1]);
            const auto travel = Dual_vector<3, 2>{{{away[1], -away[0], 0.0F}}} * (span.value > 0.0F ? cracks.motion.slip / span : 0.0F);
            const auto motion = frame.axes * ((away + travel) * (squared(carried) * mean));
            const auto rate = [&](const int axis) { return float3(motion[0].slope[axis], motion[1].slope[axis], motion[2].slope[axis]); };
            const auto bend = [&](const int i, const int j) { return float3(motion[0].curvature[i][j], motion[1].curvature[i][j], motion[2].curvature[i][j]); };
            const Surface_location stock{held.stock.point - motion.value(), held.stock.dx - rate(0), held.stock.dy - rate(1)};
            return with<&Fractured::stock, &Fractured::bend>(face, stock, held.bend - metal::float3x3(bend(0, 0), bend(0, 1), bend(1, 1)));
        };
        return distance.value < 2.0F * found.limit.value ? moved() : face;
    };
    return open.value > 0.0F ? parted() : sound;
}

// --- [SHEETS]

template <typename State, typename Step>
static inline auto sheets(const material_fracture_network& set, const Fracture_frame& frame, const uint generation, const State state, const Step step) -> State {
    enum Draw : int { shift, pose_of_patch, offset_of_segment = 3, first_fork };

    constexpr uint first_sheet = 8U;
    constexpr float crossing = 0.125F;
    const float ratio = metal::select(1.0F, set.ratio, set.ratio > 0.0F);
    const float scale = metal::powr(ratio, float(generation));
    const float3 size = scale * set.size();
    const float limit = scale * set.sheet_limit();
    const float3 held = float3(size > 0.0F);
    const float3 at = frame.at * frame.density / scale;
    const uint seed = branch(set.seed, first_sheet + generation);
    const Dual<2> mean = frame.aperture * metal::powr(scale, set.scaling);
    const float forking = metal::tan(set.branch_angle);
    const float shifting = scale * set.step;
    const float branched = float(set.branches > 0U) * forking * set.branch_length;
    const Dual<2> reached = max(mean * (metal::exp(set.aperture_spread) * (1.0F + frame.feathering)) + frame.influence, 2.0F * limit);
    const Dual<2> settled = 0.5F * (set.spread * size.x + (0.5F * set.bend + branched) * size.y + shifting) + min(reached, size.x);
    const float arm = 0.5F * (size.y + size.z);
    const Dual<2> leaning = min(metal::tan(set.turn), max(0.5F * float(sheet_layers) * size.x - settled, 0.0F) * safe_div(1.0F, arm));
    const float bound = safe_div(settled.value + leaning.value * arm, size.x);
    const float first = metal::ceil(at.x - 0.5F - metal::min(bound, 0.5F * float(sheet_layers)));
    const Dual<2> across = frame.projected(frame.at.x, float3(1.0F, 0.0F, 0.0F));
    return fold(Steps<sheet_layers>(float(set.sized()) * (metal::floor(at.x - 0.5F + bound) - first + 1.0F)), state, [&](const uint index, const State& found) {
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
            const float half_length = reach * size.y;
            const Dual<2> along = frame.projected(inside.x * size.y, float3(0.0F, 1.0F, 0.0F));
            const Dual<2> down = frame.projected(inside.y * size.z, float3(0.0F, 0.0F, held.z));
            const Dual<2> depth = down * safe_div(1.0F, reach * size.z);
            const Dual<2> tilt = leaning * pose.z;
            const Dual<2> dip = leaning * pose.w;
            const float bow = set.bend * (2.0F * draw.w - 1.0F) / half_length;
            const auto stepped = [&] {
                const float segment = scale * set.segment;
                const float section = along.value / segment;
                const float whole = metal::floor(section);
                const auto offset = [&](const float end) { return shifting * (drawn(int4(layer, int(whole + end), int(cell.x), offset_of_segment), seed).x - 0.5F); };
                const float2 ends(offset(0.0F), offset(1.0F));
                const float jog = metal::saturate((section - whole - 1.0F) / crossing + 1.0F);
                return float2(metal::mix(ends.x, ends.y, jog), (ends.y - ends.x) * float(jog > 0.0F && jog < 1.0F) / (crossing * segment));
            };
            const float2 jog = shifting * set.segment > 0.0F ? stepped() : float2(0.0F);
            const Dual<2> path = (float(layer) + 0.5F + set.spread * (draw.y - 0.5F)) * size.x + tilt * along + dip * down + 0.5F * bow * squared(along) + along.mapped(jog.x, jog.y);
            const Dual<2> slope = tilt + bow * along + jog.y;
            const auto traced = [&](const Dual<2>& center, const Dual<2>& climb, const Dual<2>& closing, const State& before) {
                const auto opening = [&] {
                    const Dual<2> offside = across - center;
                    const float side = metal::copysign(1.0F, offside.value);
                    return Fracture{
                        .distance = side * offside,
                        .gradient = {{{side, -side * climb, -side * dip * held.z}}},
                        .span = 2.0F * half_length,
                        .opening = mean * metal::powr(2.0F * reach, set.scaling) * powr(closing, set.taper),
                        .limit = limit * closing,
                        .pinch = 0.0F,
                        .side = side,
                        .end = closing,
                        .name = name
                    };
                };
                return closing.value > 0.0F ? step(opening(), before) : before;
            };
            const Dual<2> remaining = 1.0F - squared(depth);
            const State parent = traced(path, slope, remaining - squared(along / half_length), found);
            return fold(Steps<material_fracture_branches>(set.branch_length > 0.0F ? set.branches : 0U), parent, [&](const uint child, const State& before) {
                const float4 fork = signed_draws(keyed(int4(key.xyz, first_fork + int(child) + pose_of_patch), seed));
                const float heading = metal::copysign(1.0F, fork.x);
                const float root = 2.0F * metal::abs(fork.x) - 1.0F;
                const float2 smaller = 1.0F - (1.0F - ratio) * metal::abs(fork.yw);
                const Dual<2> travel = (along - root * half_length) * heading;
                const Dual<2> left = 1.0F - travel / (2.0F * set.branch_length * half_length * smaller.x);
                const float side = metal::copysign(forking, fork.z) * smaller.y;
                return travel.value > 0.0F && left.value > 0.0F ? traced(path + 0.5F * side * travel * (1.0F + left), slope + side * heading * left, ratio * left * (remaining - root * root), before)
                                                                : before;
            });
        };
        return openness(frame, name).value > 0.0F ? grown() : found;
    });
}

// --- [FRAGMENTATION]

template <typename State, typename Step>
static inline auto network(const material_fracture_network& set, const Fracture_frame& frame, const State state, const Step step) -> Divided<State> {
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
    const auto parting = [&](const float distance, const Dual_vector<3, 2>& gradient, const float extent, const float side, const bool abutting, const uint name) {
        const float length = extent * metal::min(set.across, set.along);
        const Dual<2> projected = frame.projected(distance, gradient.value());
        const auto change = metal::float3x2(gradient[0].slope, gradient[1].slope, gradient[2].slope);
        return Fracture{
            .distance = with<&Dual<2>::curvature>(projected, projected.curvature + change * basis),
            .gradient = gradient,
            .span = length,
            .opening = frame.aperture * metal::powr(extent, set.scaling),
            .limit = extent * set.fragment_limit(),
            .pinch = 0.5F * length * float(abutting),
            .side = side,
            .end = 1.0F,
            .name = name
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
        const float aside = drawn(int4(column, 0, 0, row_offset), set.seed).x;
        const int row = int(metal::floor(place.y + aside - middle)) + corner.y;
        const float below = active_axes.z * drawn(int4(column, row, 0, level_offset), set.seed).x;
        const int3 cell(column, row, int(metal::floor(place.z + below - middle * active_axes.z)) + corner.z);
        const uint4 words = keyed(int4(cell, 0), set.seed);
        const float3 center = float3(cell) + (0.5F + disorder * set.healing * set.spread * signed_draws(words << 16U).xyz) * active_axes - float3(0.0F, aside, below);
        const float3 offset = place - center;
        const float3 squared = offset * offset;
        const float square = metal::sqrt(metal::length(squared));
        return Block{center, cell, words.x, metal::mix(square, 0.5F * metal::length_squared(offset), set.healing), square};
    };
    const auto fragment_from_block = [&](const Block home) { return Piece{.center = home.center, .spread = box, .identity = home.identity, .whole = false, .divided = 0U}; };
    const auto stacked = [&] {
        const Block home = block_at(0.0F, int3(0));
        const float3 local = place - home.center;
        const float3 side = metal::copysign(float3(1.0F), local);
        const State faced = fold(Steps<3U>(), state, [&](const uint axis, const State& before) {
            const int3 lanes = int3(0, 1, 2) - int(axis);
            const int3 cell = metal::select(metal::select(int3(0), home.cell, lanes < 0), home.cell + int3(side > 0.0F), lanes == 0);
            const auto faced_by = [&] {
                const float3 gradient = -side * float3(lanes == 0) * frame.density;
                return parting(
                    0.5F - metal::abs(local[axis]), Dual_vector<3, 2>::made([&](const int i) { return gradient[i]; }), 1.0F, -side[axis], true, keyed(int4(cell, first_face + int(axis)), set.seed).x);
            };
            return active_axes[axis] > 0.0F ? step(faced_by(), before) : before;
        });
        return Divided<State>{fragment_from_block(home), faced};
    };
    const auto relaxed = [&] {
        const Steps<8U> corners(4U << uint(active_axes.z));
        const auto neighbor = [&](const uint index) { return block_at(0.5F, int3(index & 1U, (index >> 1U) & 1U, index >> 2U)); };
        const Block home = fold(corners, Block{.level = INFINITY}, [&](const uint index, const Block best) {
            const Block other = neighbor(index);
            return other.level < best.level ? other : best;
        });
        const auto coordinates = Dual_vector<3, 2>::made([&](const int axis) { return frame.projected(place[axis], float3(int3(0, 1, 2) == axis) * frame.density); });
        const auto gradient = [&](const Block& block) {
            const auto offset = coordinates - block.center;
            const float inverse = safe_div(1.0F, block.radius);
            const float3 radial = offset.value() * inverse;
            const float3 direction = radial * radial * radial;
            const auto bend = (Dual<3>::diagonal(radial * radial) - Dual<3>::outer(direction, direction)) * (3.0F * inverse);
            const Dual<2> radius = composed<3>(Dual<3>(block.radius, direction, bend), coordinates);
            const auto unit = offset * radius.mapped(inverse, -inverse * inverse, 2.0F * inverse * inverse * inverse);
            return Dual_vector<3, 2>::made([&](const int axis) {
                const float component = radial[axis];
                return mix(unit[axis].mapped(direction[axis], 3.0F * component * component, 6.0F * component), offset[axis], set.healing);
            });
        };
        const auto inside = gradient(home);
        const State walled = fold(corners, state, [&](const uint index, const State& before) {
            const Block other = neighbor(index);
            const auto wall = [&] {
                const auto rise = (gradient(other) - inside) * frame.density;
                return parting(other.level - home.level, rise, 1.0F, metal::copysign(1.0F, metal::dot(home.center - other.center, precedence)), false, other.identity ^ home.identity);
            };
            return other.identity != home.identity ? step(wall(), before) : before;
        });
        return Divided<State>{fragment_from_block(home), walled};
    };
    const auto divided = [&] {
        return fold(
            Steps<material_fracture_divisions>(set.divisions),
            set.healing > 0.0F ? relaxed() : stacked(),
            [&](const uint generation, const Divided<State>& parent) {
                const uint4 words = pcg(uint4(parent.piece.identity, generation, set.seed, cuts));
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
                const Dual<2> slope = bow * frame.projected(run, along * frame.density * shortness);
                const auto gradient = Dual_vector<3, 2>::made([&](const int axis) { return beside * (normal[axis] + slope * along[axis]) * frame.density[axis]; });
                return Divided<State>{child, step(parting(metal::abs(value), gradient, 2.0F * uniform_half_width * breadth, beside, true, mixed_word(words.z)), parent.state)};
            },
            [&](const Divided<State>& parent) { return !parent.piece.whole && metal::all(parent.piece.variances() >= pixel * pixel * active_axes); });
    };
    return set.divides() ? divided() : Divided<State>{Piece{}, state};
}

template <typename State, typename Step>
static inline auto fractures(const material_fracture_network& set, const Fracture_frame& frame, const State initial, const Step step) -> Divided<State> {
    const auto broken = network(set, frame, initial, [&](const Fracture& at, const State& current) { return step(at, set.rounding * at.span, current); });
    const auto crossed = [&](const Fracture& at, const State& current) { return step(at, 0.0F, current); };
    return {
        broken.piece, fold(Steps<material_fracture_sheets>(set.sheets), broken.state, [&](const uint generation, const State& current) { return sheets(set, frame, generation, current, crossed); })
    };
}

static inline auto displaced(const material_fractures& cracks, const Fracture_frame& frame, const Piece& piece, const Fractured& found) -> Fractured {
    const auto& set = cracks.network;
    constexpr uint spins = 7U;
    const float3 center = frame.axes * (piece.center * set.size());
    const auto spun = [&] {
        const float4 pose = signed_draws(pcg(uint4(piece.identity, set.seed, spins, 0U)));
        const auto spin = turned(safe_normalize(pose.xyz), cracks.motion.rotation * pose.w);
        const Surface_location stock{center + spin * (found.stock.point - center), spin * found.stock.dx, spin * found.stock.dy};
        return with<&Fractured::stock, &Fractured::bend, &Fractured::normal, &Fractured::turning, &Fractured::rotation>(
            found, stock, spin * found.bend, spin * found.normal, spin * found.turning, spin);
    };
    const uint remaining = Steps<material_fracture_divisions>(set.divisions).count - piece.divided;
    const auto finer = [&] {
        const float3 variances = piece.variances();
        const float breadth = metal::sqrt(set.across * set.along * metal::sqrt(144.0F * variances.x * variances.y));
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
    return with<&Fractured::piece, &Fractured::unseen, &Fractured::center>(
        set.divides() && cracks.motion.rotation > 0.0F ? spun() : found, piece.identity, set.divides() && !piece.whole && remaining > 0U ? finer() : 0.0F, center);
}

static inline auto fractures(const material_fractures& set, const Surface_location stock, const Dual<2> scale = 1.0F, const float depth = 0.0F) -> Fractured {
    const Fracture_frame frame = framed(set, stock, depth, 0.0F, scale);
    const Fractured whole{.edge = INFINITY, .stock = stock, .gathering = frame.gathering, .gap = frame.gap};
    const auto [piece, found] =
        fractures(set.network, frame, whole, [&](const Fracture& at, const float radius, const Fractured& current) { return current.joined(opened(set, frame, at, radius, current), radius); });
    return displaced(set, frame, piece, found);
}

// --- [FILLING]

static inline auto mingled(const material_constituent first, const material_constituent second, const float share) -> material_constituent {
    const auto mixed = [&](const auto a, const auto b) { return metal::mix(a, b, share); };
    const auto absorbed = [](const float3 color) { return metal::log(metal::max(color, FLT_MIN)); };
    return {
        .color = metal::exp(mixed(absorbed(first.color), absorbed(second.color))),
        .free_path = mixed(float3(first.free_path), float3(second.free_path)),
        .scattering = mixed(first.scattering, second.scattering),
        .roughness = mixed(first.roughness, second.roughness),
        .ior = mixed(first.ior, second.ior),
        .metalness = mixed(first.metalness, second.metalness),
        .relief = mixed(first.relief, second.relief)
    };
}

static inline auto stated(const material_constituent part) -> bool { return part.ior > 0.0F; }

static inline auto stated(const material_constituent part, const material_constituent otherwise) -> material_constituent { return stated(part) ? part : otherwise; }

static inline auto surfaced(const material_constituent made, const metal_surface_properties surface = dielectric_surface()) -> metal_surface_properties {
    return with<&metal_surface_properties::base,
        &metal_surface_properties::conductor,
        &metal_surface_properties::subsurface,
        &metal_surface_properties::subsurface_radius,
        &metal_surface_properties::roughness,
        &metal_surface_properties::ior>(
        surface, float4(made.color, 1.0F), float4(made.color, made.metalness), float4(made.color, made.scattering), float4(made.free_path, 0.0F), made.roughness, made.ior);
}

static inline auto filled(const material_fractures& set, const Fractured& found, const Dual<2> scale = 1.0F) -> Filled {
    constexpr uint laminae = 5U;
    constexpr float thinning = 1.0F / 24.0F;
    constexpr float grouping = 4.0F;
    const material_fracture_filling& filling = set.filling;
    const material_constituent mineral = stated(filling.body, stated(filling.core, filling.margin));
    const material_constituent residual = stated(filling.margin, mineral);
    const material_constituent interior = stated(filling.core, mineral);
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
    const Dual<2> depth = found.opening.value > FLT_MIN ? saturate(-torn.edge / found.opening) : 0.0F;
    const Dual<2> granular = safe_div(filling.bead, max(filling.bead, found.opening));
    const Dual<2> core = filling.core_share > 0.0F ? saturate(filling.core_share + depth - 1.0F + layered[1] + granular * (filling.beading - 2.0F * found.gap)) : 0.0F;
    const auto seam = [&] { return max(torn.within(found.opening + residue) - torn.within(max(found.opening - residue, 0.0F)), 0.0F); };
    const Dual<2> drawn_share = max(near ? torn.within((1.0F - 0.5F * batter) * found.opening, batter * found.opening) : 0.0F, beyond);
    const Dual<2> share = mix(drawn_share, 1.0F, found.unseen);
    const Dual<2> margin = near && residue.value > 0.0F && stated(residual) ? seam() : 0.0F;
    const Dual<2> lift = found.lift(set.motion, scale);
    const Dual<2> band = saturate(filling.banding * layered[2]);
    const material_constituent body = share.value > 0.0F ? mingled(mingled(mineral, residual, band.value), interior, core.value) : mineral;
    const Dual<2> relief = mix(mix(mineral.relief, residual.relief, band), interior.relief, core);
    const Dual<2> rise = share * relief + margin * residual.relief + lift;
    return {
        body,
        residual,
        filling.opacity * float(stated(mineral)),
        share,
        margin,
        rise,
        metal::mix(float3(1.0F), float3(filling.alteration), metal::saturate(filling.alteration_strength * found.altered * found.gathering(filling.alteration_spread).value))
    };
}

static inline auto mineralized(const Surface_state& host, const Filled& vein, const uint2 kinds) -> Surface_state {
    const auto kept = [&](const float4 color) { return float4(color.rgb * vein.kept, color.a); };
    const auto walls = with<&metal_surface_properties::base, &metal_surface_properties::subsurface>(host.surface, kept(host.surface.base), kept(host.surface.subsurface));
    const auto altered = host.with<&Surface_state::surface>(walls);
    const auto laid = [&] {
        const auto body = with<&metal_surface_properties::roughness>(phase_mixed(walls, surfaced(vein.body), vein.opacity), vein.body.roughness);
        return altered.replaced(body, vein.share, kinds.x).replaced(surfaced(vein.residue), vein.margin, kinds.y);
    };
    return (stated(vein.body) ? laid() : altered).raised(vein.rise);
}

template <typename Older>
static inline auto fractured(const material_fractures& set, const Fractured& found, const Surface_state& held, const Older older, const Dual<2> scale = 1.0F) -> Surface_state {
    const Surface_state host = older(held.with<&Surface_state::stock, &Surface_state::element>(found.stock, set.network.divides() ? found.piece : held.element));
    return mineralized(host.with<&Surface_state::stock>(held.stock), filled(set, found, scale), uint2(1U, 2U));
}

template <typename Older>
static inline auto fractured(const material_fractures& set, const Surface_state& held, const Older older, const Dual<2> scale = 1.0F) -> Surface_state {
    return fractured(set, fractures(set, held.stock, scale), held, older, scale);
}

inline auto material_fractures::operator()(const Surface_state held) const -> Surface_state {
    return fractured(*this, held, [](const Surface_state older) { return older; });
}

#endif
