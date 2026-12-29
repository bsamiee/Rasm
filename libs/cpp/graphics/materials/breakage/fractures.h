#pragma once

#include "chipping.h"
#include "data/parameters/vectors.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/layering.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/fields/star_crack.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "detachment.h"
#include "graphics/shading/fields/cellular.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_fracture_sheets = 6, material_fracture_branches = 4 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(pattern) material_fracture_filling {
    material_constituent body MEANING("Mineral that filled the opening");
    material_constituent core MEANING("Mineral that filled what was left, the first one where it states none");
    material_constituent margin MEANING("Residue along the walls, of the mineral itself where it states none");
    packed_float3 alteration TINT("Color of an altered wall over its own, below 1 where it darkened and above 1 where it bleached");
    float alteration_strength PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Share of the wall it reaches at the filling, over 1 where it stays whole some way in, so small pieces change right through")
        USUAL(0.0F, 1.0F);
    float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the host color a filling hides, 0 leaving a healed line the polish alone shows");
    float core_share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the opening filled last by the core, 0 for no core");
    float meeting PARAMETER(parameter_unit_one,
        -1.0F,
        1.0F,
        "Where the bands grown from both walls met, 0 in the middle of the opening and 1 at the wall that faces the way the set is turned, so the core lies beside the body in place of within it");
    float band PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Thickness of one band parallel to the walls, 0 for an even filling without feathering") USUAL(0.0005F, 0.01F);
    float banding PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Contrast of the residue bands within the body of a banded filling");
    float margin_width PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Mean thickness of the residue");
    float margin_spread PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Standard deviation of the logarithm of that thickness along a wall");
    float alteration_reach PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance alteration enters the walls");
    float alteration_spread PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Standard deviation of the logarithm of its strength along a wall");
    float alteration_scaling PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Exponent of its reach and strength against the opening of a generation over that of the oldest, 0 for walls altered alike")
        USUAL(0.0F, 1.5F);
    float open PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the section left empty above the filling, 0 filled to the face and 1 an open crack");
    float adhesion PARAMETER(
        parameter_unit_one, 0.0F, 4.0F, "Toughness of its hold on the walls over that of the body. A later crack ends on it below a quarter, as on soot, and runs on through it above")
        USUAL(0.0F, 1.0F);
    float clarity PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Depth below the surface at which a filling still shows through its host");
    float batter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the opening its sloping walls take");
    float feathering PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Share of the opening over which the bands split around slivers of the host");
    float asymmetry PARAMETER(
        parameter_unit_one, 0.0F, 1.0F, "Difference between the walls, at 1 one of them crisp with all the residue and the other bare and fading, the crisp one facing the way the set is turned")
        USUAL(0.5F, 1.0F);
    float fade PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Distance an asymmetric filling fades into the host beyond its bare wall, 0 for none") USUAL(0.003F, 0.025F);
    float bead PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Usual length of a bead along the fracture, or of a grain across a wide one, 0 for no beads") USUAL(0.003F, 0.03F);
    float beading PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of opening, residue and core lost between beads, hairlines breaking up at 1") USUAL(0.3F, 1.0F);
    float rise PARAMETER(parameter_unit_meter, -0.1F, 0.1F, "Height the filling stands above its walls, below 0 where it sank or wore away") USUAL(-0.005F, 0.002F);
    float core_rise PARAMETER(parameter_unit_meter, -0.1F, 0.1F, "Height the core stands above them") USUAL(-0.005F, 0.002F);
    float margin_rise PARAMETER(parameter_unit_meter, -0.1F, 0.1F, "Height the residue stands above them") USUAL(-0.002F, 0.001F);
#ifdef __METAL_VERSION__
    MEANING("Meters from the face down to the top of what fills a crack of that depth") auto emptied(const float deep, const float closing) const -> float {
        return open > 0.0F ? deep * (1.0F - metal::powr(1.0F - open, 1.0F / (1.0F + closing))) : 0.0F;
    }

    auto bead_width() const -> float { return bead / 8.0F; }

    auto feathered_share() const -> float { return band > 0.0F ? feathering : 0.0F; }

    auto widest_margin() const -> float { return margin_width * metal::exp(margin_spread); }
#endif
} material_fracture_filling;

typedef struct SUBJECT(pattern) material_fracture_network {
    material_roughness walls MEANING("Departure of a wall from its plane");
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between the oldest fractures across the set") USUAL(0.01F, 2.0F);
    float length PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length of the oldest fractures, or of a fragment along the set") USUAL(0.01F, 4.0F);
    float depth PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Their depth into the body, 0 for a surface alone") USUAL(0.01F, 4.0F);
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
    float mismatch PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance from crest to crest below which the rises of its two walls are not the same, 0 for walls that would fit together again")
        USUAL(0.001F, 0.05F);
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
    float flare PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Opening a sheet gains toward one end and loses toward the other, over that of its middle, 0 for ends alike");
    float ligament PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its length a sheet has yet to run. A later stage with the same seed and less of it runs the same line on");
    float step PARAMETER(
        parameter_unit_meter, 0.0F, 1.0F, "Sideways offset of successive segments. They join along the run where older sheets arrest it, and thin toward one another where they overlap")
        USUAL(0.0F, 0.3F);
    float segment PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Length of a segment, 0 for an unbroken sheet") USUAL(0.02F, 0.5F);
    uint32_t branches PARAMETER(parameter_unit_one, 0, material_fracture_branches, "Branches of each sheet");
    float branch_angle PARAMETER(parameter_unit_radian, 0.0F, 1.2F, "Angle a branch leaves its sheet at");
    float branch_length PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Length of a branch over the length of its sheet");
    float arrest PARAMETER(parameter_unit_one,
        0.0F,
        1.0F,
        "Hold of older fractures on these, 0 for crossing them in line and 1 for ending on their walls. Between the two they step aside at a "
        "wall that parted the body, by up to that share of half the spacing, and that share of them stops on the first older sheet along the path from its flaw");
    float curving PARAMETER(
        parameter_unit_one, 0.0F, 1.0F, "Distance from an older fracture over which a younger one curves to end on it squarely, over the finest distance, 0 for one that runs in straight")
        USUAL(0.2F, 0.5F);
    float fringe PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance from the edges of its piece over which fractures that run along them die out by 2.72, 0 for fractures all over the body")
        USUAL(0.01F, 0.3F);
    float shortest PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Length at which a fracture opens, over the finest distance, 0 for any length") USUAL(0.4F, 1.0F);
    float coarsening PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Doublings of that length between the finest regions and the coarsest, where the youngest stayed shut") USUAL(0.0F, 2.0F);
    material_patches bands MEANING("Share of the body fractures gather in, 0 or 1 for fractures all over, and the shape of those places, whose direction is turned from that of the set");
    uint32_t seed SEED("Draw of the block");
#ifdef __METAL_VERSION__
    auto size() const -> float3 { return float3(spacing, length, closing > 0.0F ? 0.0F : depth); }

    auto bottom(const float extent) const -> float { return closing * depth > 0.0F ? depth * metal::min(extent, 1.0F) : INFINITY; }

    auto sized() const -> bool { return metal::min(spacing, length) > 0.0F; }

    auto generations() const -> Steps<material_fracture_sheets> { return Steps<material_fracture_sheets>(sized() && ligament < 1.0F ? sheets : 0U); }

    auto active() const -> bool { return generations().count > 0U || divides(); }

    auto divides() const -> bool { return finest > 0.0F && sized(); }

    MEANING("Size of a generation of sheets over the oldest") auto scale(const uint generation) const -> float { return ratio > 0.0F ? metal::powr(ratio, float(generation)) : 1.0F; }

    MEANING("Size of its youngest cracks over that of the oldest") auto youngest() const -> float { return divides() ? finest / metal::sqrt(spacing * length) : scale(metal::subsat(sheets, 1U)); }

    MEANING("Standard deviation of half the distance between two walls whose rises longer than the mismatch are the same") auto unmatched() const -> float {
        return mismatch * walls.wavelength > 0.0F ? M_SQRT1_2_F * walls.amplitude * metal::powr(metal::min(mismatch / walls.wavelength, 1.0F), walls.hurst) : 0.0F;
    }

    auto banded() const -> bool { return bands.share > 0.0F && bands.share < 1.0F && bands.size > 0.0F; }

    auto halvings(const float part) const -> float { return divides() ? metal::log2(part * spacing * length / (finest * finest) * (size().z > 0.0F ? depth / finest : 1.0F)) : 0.0F; }

    auto breadth(const float part) const -> float { return metal::sqrt(spacing * length * metal::powr(part, size().z > 0.0F ? 2.0F / 3.0F : 1.0F)); }

    MEANING("Meters a crack swerves that far from an older one, to end on it squarely, and the change of it") auto swerved(const float away) const -> float2 {
        const float reach = curving * (divides() ? finest : spacing);
        const float near = safe_div(away, reach, 1.0F);
        const float left = 1.0F - near;
        return near < 1.0F ? float2(reach * near * left * left, left * (1.0F - 3.0F * near)) : float2(0.0F);
    }

    auto spaced(const float scale) const -> material_fracture_network;
#endif
} material_fracture_network;

typedef struct SUBJECT(motion) material_fracture_motion {
    float slip PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Distance the sides slid over the opening");
    float offset PARAMETER(parameter_unit_meter, -10.0F, 10.0F, "Distance the two sides of a sheet moved along each other, falling to 0 at its ends, below 0 the other way") USUAL(0.0F, 0.02F);
    float rotation PARAMETER(parameter_unit_radian, 0.0F, 3.14F, "Largest turn of the material carried by a divided fragment about its center");
    float rise PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Standard deviation of the height a loose piece came to rest at, more for smaller pieces") USUAL(0.0F, 0.01F);
    float tilt PARAMETER(parameter_unit_radian, 0.0F, 0.8F, "Standard deviation of its lean, more for smaller pieces") USUAL(0.0F, 0.1F);
    float curl PARAMETER(parameter_unit_meter, -0.05F, 0.05F, "Lift of fragment edges, below 0 a lip that wore down");
    float curl_reach PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Distance from the edge over which a fragment lifts, 0 for none") USUAL(0.001F, 0.05F);
#ifdef __METAL_VERSION__
    auto spin(const uint key, const uint seed, const float free = 1.0F) const -> metal::float3x3 {
        const float4 pose = signed_draws(pcg(uint4(key, seed, 7U, 0U)));
        return turned(safe_normalize(pose.xyz), rotation * free * pose.w);
    }

    auto rested(const Surface_location& at, const float3 center, const metal::float3x3 axes, const uint key, const uint seed) const -> Dual<2> {
        const float4 draw = normal_quantile(unit_draws(key, seed, 9U));
        const float3 lean = axes * float3(draw.yz, 0.0F) * (M_SQRT1_2_F * tilt);
        return at.shifted(-center).along(lean) + draw.x * rise;
    }
#endif
} material_fracture_motion;

typedef struct ROLE(finish, 1.0F) SUBJECT(pattern) material_fractures {
    material_fracture_network network;
    material_fracture_motion motion;
    material_fracture_filling filling;
    material_chipping chips MEANING("What broke off its lips");
    field_star_crack star MEANING("Cracks that ran out from a blow beside those of the set, whose aperture, depth, walls and filling they share. Its place lies on the wall");
    material_guide lift PARAMETER(
        parameter_unit_meter, -1.0F, 1.0F, "Height the ground pushed up under a loose piece, as over a root or an ice lens, read at its middle and leaning it with the slope there");
#ifdef __METAL_VERSION__
    MEANING("Meters below the face to which its walls stop a later crack, infinite where they part the whole body and 0 where the filling binds them") auto standing() const -> float {
        constexpr float deflecting = 0.25F;
        const float deep = network.bottom(1.0F);
        return filling.adhesion < deflecting ? deep : filling.emptied(deep, network.closing) + metal::max(-filling.rise, 0.0F);
    }

    auto parted(const Surface_state& held, const struct Fractured& found) const -> Surface_state;

    auto sealed(const Surface_state& body, const Surface_state& before, const struct Filled& vein) const -> Surface_state;

    auto finished(const Surface_state& held, const Surface_state& found, const struct Fractured& crack, const Dual<2> scale, const Local_loss& taken) const -> Surface_state;
#endif
    BREAK
} material_fractures;

typedef struct ROLE(finish, 1.0F) SUBJECT(age) material_shrinkage {
    material_fractures pattern MEANING("Plan of the cracks, drawn at any size: how plates part, stray and settle, what lies in a crack and how its lips broke. The law below brings it to scale, opens "
                                       "it and gives its depth and curl");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Depth of the layer that dried, cooled or cured, which sets how far apart it cracks, 0 for a sound one") USUAL(0.0003F, 0.1F);
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between its youngest cracks were the layer one centimeter deep") USUAL(0.03F, 0.3F);
    float growth PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Exponent of that distance against the depth, 1 for a coat its ground grips and two thirds for a deep layer that dries from its face")
        USUAL(0.6F, 1.0F);
    float closest PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Distance between cracks that opened and shut many times, over the depth of the layer, and the least the first ones leave")
        USUAL(3.0F, 10.0F);
    float loss PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Breadth the layer lost over its own once it had shrunk through") USUAL(0.0005F, 0.12F);
    float shrunk PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that loss reached so far, which can follow the age, the heat or any other field of the surface");
    float drying PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the loss that waits for water to leave its pores, 1 for mud, clay and lime, 0 for lava, glaze, resin and paint");
    float curl PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the loss the top of a plate took beyond its foot, which lifts its edges");
    float loosened PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Distance from its edge over which a plate came free of the ground and could lift, over the depth of the layer") USUAL(1.0F, 30.0F);
    float cycles PARAMETER(parameter_unit_one, 0.0F, 10000.0F, "Times it swelled and shrank again, which turns square corners into six-sided plates and closes the distance between cracks")
        USUAL(0.0F, 30.0F);
    float ripening PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Times after which half that turn is done") USUAL(3.0F, 10.0F);
    float curl_spread PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the logarithm of the radius it curls to, as its thickness and its drying differ from place to place")
        USUAL(0.0F, 1.2F);
    float curl_patch PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance along an edge over which that radius changes, 0 for one radius everywhere") USUAL(0.01F, 0.1F);
    float seams PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the edges it meets that it drew back from, as the wall of a print, the side of a brick or a frame") USUAL(0.0F, 0.7F);
#ifdef __METAL_VERSION__
    auto active(const float layer) const -> bool { return layer * spacing * loss > 0.0F && pattern.network.active(); }

    auto reached(const Surface_state& held, const Dual<2>& pressed) const -> Dual<2> { return saturate(pressed * (1.0F - drying * held.moisture.field())); }

    auto reached(const Surface_state& held) const -> Dual<2> { return reached(held, shrunk); }

    auto cracks(const float layer, const uint piece = 0U) const -> material_fractures;

    auto split(const thread material_fractures& set, const thread struct Fracture_ground& ground, const Dual<2>& reached, const float beyond = 0.0F) const -> struct Fractured;

    auto broken(const Surface_state& held, const Dual<2>& pressed) const -> Surface_state;
#endif
    BREAK
} material_shrinkage;

#ifdef __METAL_VERSION__

struct Fracture_ground {
    Surface_location stock MEANING("Place in what cracked, the raw block of a body or the finished wall");
    Surface_pieces pieces{};
    float worn MEANING("Meters later events take off at this place") = 0.0F;
    Dual<2> edge MEANING("Meters to the edge of the piece in view, negative inside it") = -INFINITY;
    Dual<2> gap MEANING("Meters across the joint, and from inside a unit to the one beside it") = 0.0F;
    Surface_unit unit MEANING("Unit laid here and the one beside it, which a crack can go round"){};
    Dual<2> sparser MEANING("Doublings of the length at which a crack opens here, as a film cracks farther apart where it lies thick") = 0.0F;

    Fracture_ground(const Surface_location& at)
        : stock(at) {}

    Fracture_ground(const Surface_state& held)
        : Fracture_ground(held, held.stock) {}

    Fracture_ground(const Surface_state& held, const Surface_location at, const Surface_unit& laid = {})
        : stock(at), pieces(held.pieces), worn(held.surroundings.worn.value), edge(held.edge), gap(held.gap), unit(laid) {}

    [[gnu::always_inline]] static auto on(const Surface_state& held, const Surface_unit& laid, const float worn) -> Fracture_ground {
        const bool apart = held.unit.own.element != 0U && held.gap_depth != 0.0F && !held.unit.parts();
        return with<&Fracture_ground::pieces, &Fracture_ground::worn>(Fracture_ground{held, held.site, laid}, apart ? held.pieces.parted(held.unit.piece(held.edge)) : held.pieces, worn);
    }
};

struct Fractured {
    struct Slot {
        Dual<2> depth MEANING("Meters from the face down to what is seen in the crack");
        float light MEANING("Share of the light at the drawn depth that reaches the true one") = 1.0F;
        float seat MEANING("Width of the crack where its filling is seen, over that of its mouth") = 1.0F;
        float fine MEANING("The same for cracks finer than a pixel") = 1.0F;
    };

    Dual<2> edge;
    Dual<2> opening;
    Dual<2> presence;
    float3 normal;
    Surface_location stock;
    Dual<2> gathering;
    Dual<2> gap;
    Dual<2> side;
    Dual<2> unseen;
    Dual<2> settled MEANING("Meters a loose piece came to rest above the face, running to the one beside it across the wall between them");
    Dual<2> bend MEANING("Radius its plates curl to here over the mean one") = 1.0F;
    float altered;
    uint name;
    uint piece;
    float deep MEANING("Meters the crack in view reaches below the face") = INFINITY;
    float worn MEANING("Meters later events take off at this place") = 0.0F;
    Surface_wall nearest MEANING("Middle of the nearest crack that stands open"){};
    Surface_piece shape MEANING("That piece as a later crack meets it"){};

    template <typename At>
    [[gnu::always_inline]] static auto border(const Cellular<Euclidean_norm, At, 1U>& cell, const Dual<2> gap) -> Dual<2> {
        const float mean = cell.border_mean();
        return cell.at.resolved(cell.border_spectrum(mean, 0.5F * mean * mean), [&]() __attribute__((always_inline)) { return cell.lifted(max(gap, 0.0F)); });
    }

    auto influence(const Dual<2> reach) const -> Dual<2> {
        const auto falloff = [&] {
            const Dual<2> remaining = exp(-max(edge, 0.0F) / reach);
            return remaining * smoothstep(least_share, 2.0F * least_share, remaining);
        };
        return reach.value > 0.0F && metal::isfinite(edge.value) ? falloff() : Dual<2>();
    }

    MEANING("Meters a loosened plate stands up that near its edge, never more than what came loose") auto curled(const material_fracture_motion motion, const Dual<2> near) const -> Dual<2> {
        return bend.value != 1.0F ? min(near * motion.curl / bend, motion.curl_reach) : near * motion.curl;
    }

    auto lift(const material_fracture_motion motion, const Dual<2> share) const -> Dual<2> { return curled(motion, influence(motion.curl_reach)) * presence * share; }

    MEANING("The variance of a covered fraction, including the linear change across a pixel, cannot exceed that of open and shut areas at that fraction") static auto contact_share(const Dual<2>& part)
        -> Dual<2> {
        const float spread = metal::fdim(part.value, part.value * part.value);
        const float power = part.pixel_variance();
        return power > spread ? part.mapped(part.value, metal::sqrt(spread / power)) : part;
    }

    auto within(const Dual<2>& half_width, const Dual<2>& blend = 0.0F) const -> Dual<2> {
        const Dual<2> middle = edge + opening;
        const float hidden = 12.0F * (middle.variance + half_width.variance);
        const Dual<2> band = hidden > 0.0F ? sqrt(squared(blend) + hidden) : blend;
        return contact_share(outline_coverage(middle, 2.0F * half_width, band));
    }

    [[gnu::always_inline]] auto joined(const Fractured& next, const float radius) const -> Fractured {
        return by_reference([&]() __attribute__((always_inline)) -> Fractured {
            const Dual<2> blend = radius * min(presence, next.presence);
            const bool nearer = next.edge.value < edge.value;
            const Fractured face =
                with<&Fractured::altered, &Fractured::nearest, &Fractured::stock>(nearer ? next : *this, metal::max(altered, next.altered), nearest.nearer(next.nearest), next.stock);
            const auto rounded = [&]() __attribute__((always_inline)) {
                const Dual<2> share = contact_share(0.5F + 0.5F * (edge - next.edge) / blend);
                const Dual<2> pocket = blend * share * (1.0F - share);
                return with<&Fractured::edge, &Fractured::opening, &Fractured::presence, &Fractured::side>(
                    face, mix(edge, next.edge, share) - pocket, mix(opening, next.opening, share) + pocket, mix(presence, next.presence, share), mix(side, next.side, share));
            };
            return blend.value > 0.0F && metal::abs(edge.value - next.edge.value) < blend.value ? rounded() : face;
        });
    }
};

struct Fracture_frame {
    struct Level {
        float distance MEANING("Meters from the middle of a fracture") = INFINITY;
        float3 pole MEANING("Direction away from it in the stock") = 0.0F;
        bool jointed MEANING("It runs in a joint here") = false;

        auto operator()(const Surface_location place) const -> Dual<2> { return with<&Dual<2>::value>(place.along(pole), distance); }

        auto standing(const Surface_location& place) const -> Surface_wall {
            constexpr float flattest = 0x1p-6F;
            const float upright = metal::dot(pole, place.normal());
            const float across = metal::max(metal::sqrt(metal::max(1.0F - upright * upright, 0.0F)), flattest);
            return {(*this)(place).mapped(distance / across, 1.0F / across), metal::precise::atan2(-upright, across)};
        }

        auto stopping(const float open) const -> Level {
            const float shut = safe_div(1.0F, 1.0F - open);
            return open < 1.0F ? Level{distance * shut, pole * shut} : Level{};
        }

        static auto scaled(const float offside, const float3 climb) -> Level {
            const float scale = safe_div(1.0F, metal::length(climb));
            return {offside * scale, climb * scale};
        }

        auto nearer(const Level other) const -> Level { return other.distance < distance ? other : *this; }
    };

    struct Unit {
        float3 place MEANING("Middle of a laid unit, in the axes of the set");
        float3 half_length;
        float3 half_height;
        float2 adhesion MEANING("Strength of the mortar along it and at its ends, over its own");

        auto split(const float offside, const float3 across) const -> bool {
            const float2 reach = metal::abs(float2(metal::dot(half_length, across), metal::dot(half_height, across)));
            const float2 lengths(metal::length(half_length), metal::length(half_height));
            const float2 facing = reach * reach / metal::max(lengths * lengths, FLT_MIN);
            const float endwise = safe_div(facing.x, facing.x + facing.y);
            const float run = 2.0F * lengths.x * lengths.y / metal::max3(reach.x, reach.y, FLT_MIN);
            const float sideways = 2.0F * (reach.x + reach.y - metal::abs(offside));
            return metal::dot(adhesion, metal::mix(float2(run, sideways), float2(sideways, run), endwise)) > run;
        }
    };

    struct Route {
        float own MEANING("Side of the fracture the unit in view went to") = 1.0F;
        float side MEANING("Side this place is on") = 1.0F;
        bool seen MEANING("It runs in the joint or through the unit") = true;
        bool jointed MEANING("It runs in the joint here") = false;
        bool2 broken MEANING("Unit in view and the one beside it that it or an older one cut, whose parts go on apart") = false;
        bool2 gone MEANING("Units an older one or this one left on its other side") = false;

        static auto straight(const float offside) -> Route {
            const float side = metal::copysign(1.0F, offside);
            return {side, side};
        }
    };

    struct Approach {
        Route route;
        Level wall;
        Level line MEANING("Course of the fracture itself, which its walls leave where it goes round a unit");
        Level shut MEANING("Nearest fracture that stayed shut, which this one closes toward");
        float3 ending MEANING("Change of its closing with the place") = 0.0F;
        float3 flaring MEANING("The same for its width") = 0.0F;
        float breadth MEANING("Meters of matter beside it that take up its opening") = 0.0F;
        float limit MEANING("Widest half opening the matter beside its middle leaves room for") = 0.0F;
        float span MEANING("Meters it runs") = 0.0F;
        float extent MEANING("Size over that of the oldest") = 1.0F;
        float pinch MEANING("Meters over which it closes toward one that stayed shut") = 0.0F;
        float closing MEANING("Share of the opening of its middle left at this place along it") = 1.0F;
        float width MEANING("Opening here over that of its middle, from one end to the other") = 1.0F;
        float slide MEANING("Meters beside it over which the slide of its sides dies out, 0 where they cannot slide") = 0.0F;
        Dual<2> open MEANING("Share of it that opened");
        float3 middle MEANING("From this place to its middle in the axes of the set, 0 where it has none") = 0.0F;
        uint name = 0U;
    };

    struct Piece {
        static constexpr constant float half_width MEANING("Half the breadth of an even block, in deviations of it") = 1.7320508F;
        static constexpr constant float box MEANING("Square of that breadth over the variance") = 12.0F;

        static auto shaped(const Surface_location& at, const metal::float2x3 reciprocal, const uint key, const float3 middle, const metal::float2x2 spread, const Surface_wall wall) -> Surface_piece {
            return {.key = key, .middle = metal::packed_float2((middle - at.point) * reciprocal), .spread = metal::packed_float3(float3(spread[0].x, spread[1].y, spread[0].y)), .wall = wall};
        }

        static auto shard(const Surface_location& at, const uint key, const float2 center, const metal::float2x2 sides, const Surface_wall wall) -> Surface_piece {
            const auto reciprocal = reciprocal_steps(at);
            const metal::float2x2 steps(float3(sides[0], 0.0F) * reciprocal, float3(sides[1], 0.0F) * reciprocal);
            return shaped(at, reciprocal, key, float3(center, at.point.z), steps * metal::transpose(steps) * (1.0F / box), wall);
        }

        struct Block {
            float3 center MEANING("Its middle, over the size of the oldest");
            uint key MEANING("Draw of the cracks that part it again");
            float share MEANING("Its size over that of the oldest");
        };

        Block own;
        Block loose MEANING("What came loose with it, which can hold several no open wall goes round");
        metal::float3x3 spread MEANING("Variance of its breadth in the measure of its middle");
        bool whole MEANING("Nothing parts it again");
        Level wall MEANING("Nearest open wall around it");

        auto diagonal() const -> float3 { return float3(spread[0].x, spread[1].y, spread[2].z); }

        auto joined() const -> bool { return loose.key != own.key; }

        [[gnu::always_inline]] static auto undivided(const Block block, const metal::float3x3 spread, const material_fracture_network& set) -> Piece {
            return {block, block, spread, set.halvings(block.share) < 0.5F, {}};
        }
    };

    template <typename State>
    struct Divided {
        Piece piece;
        State state;
        Level shut;
        float3 place MEANING("Place over the size of the oldest, bent so that what is straight here curves into the walls passed so far");
        metal::float3x3 rate MEANING("Its change with the place in the axes of the set");
        Route route MEANING("Side of the last wall this place lies on, and where its units went so far");
        bool parted MEANING("That wall came open") = false;
    };

    float3 at;
    float3 aside;
    float3 density;
    float3 inward MEANING("Direction from the joint into the unit in view");
    metal::float3x3 rate;
    metal::float3x3 axes;
    metal::float3x3 stated MEANING("Takes a place in a set the tile closed to one in the set as stated") = metal::float3x3(1.0F);
    metal::array<metal::float2x3, 3> bend;
    Surface_location stock;
    metal::array<Unit, 2> units MEANING("Unit in view and the one beside it");
    Piece left MEANING("Piece an older set left here, its size 0 where this one lays out its own");
    metal::float2x2 sides MEANING("Of the tile, across the set and along it, 0 for an open one") = metal::float2x2(0.0F);
    Lattice_tiling tiling MEANING("Cells of the set the tile comes round on") = {metal::float2x2(1.0F), int2(0), 0};
    Dual<2> texture;
    Dual<2> gathering;
    Dual<2> likely;
    Dual<2> aperture;
    Dual<2> parting MEANING("Meters half the distance between two walls departs from the opening");
    Dual<2> gap;
    Dual<2> joint MEANING("Meters from the middle of the joint into the unit in view");
    Dual<2> stray MEANING("Meters a fracture keeps off that middle");
    Dual<2> least = 0.0F;
    Dual<2> gathered = 1.0F;
    float unseen_slope;
    float feathering;
    float widest;
    float blur;
    float influence;
    uint seed;
    float worn;
    float detour MEANING("Meters a fracture can lie from the joint it runs in, 0 where it goes round nothing");
    int columns MEANING("Cells across the set after which one comes round in every row") = 0;
    bool sheared MEANING("The sides of a sheet slid, which moves matter far beside it");

    template <typename Away>
    [[gnu::always_inline]] auto routed(const float offside, const float3 across, const Away away, const Route before) const -> Route {
        return by_reference([&]() __attribute__((always_inline)) -> Route {
            const auto parted = [&]() -> Route {
                const float steep = safe_div(1.0F, metal::length(across));
                const float3 heading = across * steep;
                const float2 beside(away(units[0]), away(units[1]));
                const bool2 split = before.broken || bool2(units[0].split(beside.x * steep, heading), units[1].split(beside.y * steep, heading));
                const float2 went = metal::copysign(float2(1.0F), metal::select(beside, float2(offside), split));
                const float2 taken = metal::select(went, went.yx, before.gone);
                const bool through = before.gone.x ? split.y : split.x;
                const float level = joint.value * taken.x - stray.value;
                const bool jointed = taken.x != taken.y && (!through || metal::abs(level) < metal::abs(offside) * steep);
                const float side = jointed ? metal::copysign(1.0F, level) : taken.x;
                return {taken.x, side, through || jointed, jointed, split, before.gone || (!split && went != side)};
            };
            return detour > 0.0F ? parted() : Route::straight(offside);
        });
    }

    [[gnu::always_inline]] auto approached(const Route route, const float offside, const float3 gradient, const Approach near) const -> Approach {
        const Level line = Level::scaled(metal::max(route.side * offside, 0.0F), route.side * gradient * rate);
        const Level wall = route.jointed ? Level{in_joint(route).value, inward * (route.own * route.side), true} : route.seen ? line : Level{};
        return with<&Approach::route, &Approach::wall, &Approach::line, &Approach::ending, &Approach::flaring>(near, route, wall, line, near.ending * rate, near.flaring * rate);
    }

    [[gnu::always_inline]] auto beyond(const Level wall) const -> Fracture_frame {
        const metal::array<Unit, 2> turned{{units[wall.jointed ? 1U : 0U], units[wall.jointed ? 0U : 1U]}};
        return with<&Fracture_frame::at, &Fracture_frame::units, &Fracture_frame::joint>(*this, at - rate * (wall.pole * (2.0F * wall.distance + blur)), turned, Dual<2>(INFINITY));
    }

    auto in_joint(const Route route) const -> Dual<2> { return (joint * route.own - stray) * route.side; }

    auto projected(const float value, const float3 climb) const -> Dual<2> {
        const metal::float2x3 steps(stock.dx, stock.dy);
        return {value, climb * steps, metal::transpose(steps) * (bend[0] * climb.x + bend[1] * climb.y + bend[2] * climb.z) + stock.bent(climb)};
    }

    auto homed(const int column) const -> int { return wrapped_index(column, columns); }

    auto homed(const int2 cell) const -> int2 {
        const int turns = tiling.period.y > 0 ? int(metal::floor(float(cell.y) / float(tiling.period.y))) : 0;
        return int2(wrapped_index(cell.x - turns * tiling.slant, tiling.period.x), wrapped_index(cell.y, tiling.period.y));
    }

    auto has_tile() const -> bool { return left.own.share <= 0.0F && (metal::any(sides[0] != 0.0F) || metal::any(sides[1] != 0.0F)); }

    static auto drawn(const Lattice_tiling whole, const float2 size) -> metal::float2x2 {
        const float2 cells = safe_div(float2(1.0F), size);
        return metal::float2x2(whole.laid[0] * size * cells.x, whole.laid[1] * size * cells.y);
    }

    [[gnu::always_inline]] auto closed(const float3 size) const -> Fracture_frame {
        return by_reference([&]() __attribute__((always_inline)) -> Fracture_frame {
            const auto spaced = [](const metal::float2x2 plane) { return metal::float3x3(float3(plane[0], 0.0F), float3(plane[1], 0.0F), float3(0.0F, 0.0F, 1.0F)); };
            const auto fitted = [&]() __attribute__((always_inline)) {
                const float2 cells = safe_div(float2(1.0F), size.xy);
                const Lattice_tiling whole = lattice_tiling(metal::float2x2(sides[0] * cells, sides[1] * cells));
                const auto plane = drawn(whole, size.xy);
                const auto laid = spaced(plane);
                const auto moved = [&](const Unit unit) { return with<&Unit::place>(unit, laid * unit.place); };
                const metal::array<Unit, 2> beside{{moved(units[0]), moved(units[1])}};
                return with<&Fracture_frame::at, &Fracture_frame::rate, &Fracture_frame::units, &Fracture_frame::stated, &Fracture_frame::tiling, &Fracture_frame::columns>(
                    *this, laid * at, laid * rate, beside, spaced(inverted(plane)), whole, int(shared_step(uint2(metal::abs(int2(whole.slant, whole.period.x))))));
            };
            return has_tile() ? fitted() : *this;
        });
    }

    MEANING("Share of a crack that opened, by its draw and its length") auto openness(const uint name, const float span) const -> Dual<2> {
        constexpr float2 opening_up(0.8F, 1.2F);
        const float fading = metal::clamp(metal::min(likely.value, 1.0F - likely.value), FLT_EPSILON, 0.25F);
        const Dual<2> formed = (least.value > 0.0F ? smoothstep(opening_up.x, opening_up.y, span / least) : Dual<2>(1.0F)) * gathered;
        const auto stood = [&] { return Fractured::contact_share(saturate(0.5F + 0.5F * ((likely - unit_draws(uint2(name)).x) / fading + texture))); };
        return formed.value > 0.0F ? stood() * formed : Dual<2>();
    }

    MEANING("Half the opening of a crack of that size over the oldest, where so much of it is left") auto half_open(const material_fracture_network& set, const float extent, const float part) const
        -> float {
        return 0.5F * aperture.value * metal::powr(extent, set.scaling) * metal::powr(metal::max(part, FLT_MIN), set.taper);
    }

    MEANING("Opening of one crack over the mean of its size") auto varied(const material_fracture_network& set, const uint name) const -> Dual<2> {
        const Dual<2> draw = normal_quantile(unit_draws(uint2(name << 16U)).x);
        return uneven(set.zone > 0.0F ? M_SQRT1_2_F * (texture + draw) : draw, set.aperture_spread);
    }

    MEANING("Matter no crack reaches") [[gnu::always_inline]] auto sound(const Surface_location place, const Surface_wall nearest = {}) const -> Fractured {
        return {.edge = INFINITY, .stock = place, .gathering = gathering, .gap = gap, .worn = worn, .nearest = nearest};
    }

    [[gnu::always_inline]] static auto of(const material_fractures& cracks, const Fracture_ground ground, const float depth = 0.0F, const float footprint = 0.0F, const Dual<2> scale = 1.0F)
        -> Fracture_frame;

    MEANING("Walks every crack near the place, the blocks and their divisions first and then the sheets. The step takes a crack, the radius of its corners and the state") template <typename State,
        typename Step>
    auto fractures(const material_fracture_network& set, const State initial, const Step step) const -> Divided<State>;

    MEANING("Share left at this place of a younger crack whose middle lies that far away, where it ends on the sheets of this set it meets on the way") auto halted(
        const material_fracture_network& set, const float3 away, const float hold, const uint younger) const -> float;

private:
    template <typename State, typename Step>
    auto sheets(const material_fracture_network& set, const uint generation, const State state, const Step step) const -> State;
};

struct Fracture_hold {
    metal::float2x2 sides MEANING("Of the tile, across the set and along it, 0 for an open one");
    packed_float3x3 axes;
    metal::packed_float3 at;
    metal::packed_float3 point MEANING("Place in the stock its frame was laid out at");
    metal::packed_float2 texture MEANING("Its value and its variance");
    float likely;
    float aperture;
    float parting;
    float feathering;
    float blur;
    float influence;
    float detour;
    float least;
    float gathered;
    uint seed;
    uint sheared;

    [[gnu::always_inline]] static auto of(const Fracture_frame& frame) -> Fracture_hold {
        return by_reference([&]() __attribute__((always_inline)) -> Fracture_hold {
            return {
                .sides = frame.left.own.share > 0.0F ? metal::float2x2(0.0F) : frame.sides,
                .axes = {metal::packed_float3(frame.axes[0]), metal::packed_float3(frame.axes[1]), metal::packed_float3(frame.axes[2])},
                .at = metal::packed_float3(frame.at),
                .point = metal::packed_float3(frame.stock.point),
                .texture = metal::packed_float2(frame.texture.value, frame.texture.variance),
                .likely = frame.likely.value,
                .aperture = frame.aperture.value,
                .parting = frame.parting.value,
                .feathering = frame.feathering,
                .blur = frame.blur,
                .influence = frame.influence,
                .detour = frame.detour,
                .least = frame.least.value,
                .gathered = frame.gathered.value,
                .seed = frame.seed,
                .sheared = uint(frame.sheared)
            };
        });
    }

    MEANING("Share left of a younger crack whose middle lies that far away, as its frame would give it") auto halted(
        const material_fracture_network& set, const float3 away, const float hold, const uint younger) const -> float {
        const Fracture_frame frame{
            .at = float3(at),
            .axes = transform(axes),
            .sides = sides,
            .texture = Dual<2>(texture[0], float2(0.0F), metal::float2x2(0.0F), texture[1]),
            .likely = likely,
            .aperture = aperture,
            .parting = parting,
            .least = least,
            .gathered = gathered,
            .feathering = feathering,
            .blur = blur,
            .influence = influence,
            .seed = seed,
            .detour = detour,
            .sheared = sheared != 0U
        };
        return frame.halted(set, away, hold, younger);
    }
};

struct Fracture_sheets {
    static constexpr constant uint layers = 6U;

    enum Draw : int { shift, pose_of_patch, offset_of_segment = 3, first_fork };

    struct Course {
        float center MEANING("Where a fracture lies across the set");
        float climb MEANING("Change of that along it");
        float closing;
        float2 ending MEANING("Change of its closing along it and down");
        float width;
    };

    struct Sheet {
        int4 key;
        uint name;
        float2 run MEANING("Meters from its middle to the place it was sought at, along it and down");
        float half_length;
        float run_out MEANING("Share of its length it has run");
        float middle MEANING("Meters across the set");
        float bow;
        float tilt;
        float dip;
        uint seed;
        float step;
        float segment;
        bool connected;
        float origin MEANING("Where it started, measured along its course from the middle");
        float flaw;
        float shallow;
        float flare;
        Dual<2> open;

        MEANING("Sheets of the first age run freely. Those of the second grow until they reach one of the first") auto older() const -> bool { return (name & 1U) == 0U; }

        auto span() const -> float { return 2.0F * half_length * run_out; }

        auto inverse() const -> float { return 1.0F / (half_length * run_out); }

        auto stepped(const float along) const -> float3 {
            const auto joined = [&] {
                const float crossing = connected ? 1.0F : 0.125F;
                const float section = along / segment;
                const float whole = metal::floor(section);
                const auto offset = [&](const int end) { return step * (unit_draws(int4(key.x, int(whole) + end, key.y, offset_of_segment), seed).x - 0.5F); };
                const float2 ends(offset(0), offset(1));
                const float over = metal::saturate((section - whole - 1.0F) / crossing + 1.0F);
                const float steep = (ends.y - ends.x) / (crossing * segment);
                const float thin = connected ? 1.0F : 1.0F - 4.0F * over * (1.0F - over) * metal::min(metal::abs(steep), 1.0F);
                return float3(metal::mix(ends.x, ends.y, over), steep * float(connected || (over > 0.0F && over < 1.0F)), thin);
            };
            return step * segment > 0.0F ? joined() : float3(0.0F, 0.0F, 1.0F);
        }

        auto course(const float2 to) const -> Course {
            const float3 jog = stepped(to.x);
            const float level = to.x * inverse() - flaw / run_out;
            const float deep = to.y * shallow;
            return {
                to.x * (0.5F * bow * to.x + tilt) + to.y * dip + jog.x + middle,
                to.x * bow + tilt + jog.y,
                (1.0F - deep * deep - level * level) * jog.z,
                float2(level * inverse(), deep * shallow) * (-2.0F * jog.z),
                level * flare + 1.0F
            };
        }
    };

    Fracture_frame frame MEANING("Closed to whole cells of this generation");
    float3 size MEANING("Of the cell a sheet lies in, across the set, along it and down");
    float scale MEANING("Its size over that of the oldest");
    float ratio;
    uint seed;
    float leaning MEANING("Greatest slope of a sheet in the set");
    float bound MEANING("Cells a sheet can lie off its layer");

    [[gnu::always_inline]] static auto of(const Fracture_frame& set_out, const material_fracture_network& set, const uint generation) -> Fracture_sheets;

    template <typename Path>
    MEANING("Whether the path from a flaw reaches this place before running into an older sheet") auto reaches(
        const material_fracture_network& set, const int layer, const Sheet& own, const float2 place, const float start, const float finish, const float curvature, const Path path) const -> bool;

    auto reaches(const material_fracture_network& set, const int layer, const Sheet& own, const float2 place, const float2 run) const -> bool {
        return reaches(set, layer, own, place, own.origin, run.x, own.bow, [&](const float2 to) { return own.course(float2(to.x, run.y)); });
    }

    auto extent(const Sheet& sheet) const -> float { return sheet.span() / size.y * scale; }

    MEANING("Sheet of a layer at that place along the set and down it") auto at(const material_fracture_network& set, const int layer, const float2 place) const -> Sheet;
};

struct Filled {
    material_constituent body;
    material_constituent residue;
    float opacity;
    Dual<2> share;
    Dual<2> margin;
    Dual<2> rise MEANING("Meters it, the lips and a loose piece stand over the face, what was lost left out");
    Dual<2> crest MEANING("Height of the mineral itself, by its bands and core");
    float edged MEANING("Height of the residue itself");
    float3 kept;
    float light;
    float worn MEANING("Share of the area that shows a broken lip");
    Dual<2> taken MEANING("Meters the crack and its chips took off the face");
    float struck MEANING("Share of the area either opened");

    [[gnu::always_inline]] auto loss(const Surface_location stood) const -> Surface_loss { return {taken, struck, stood}; }

    MEANING("The same vein over as much of what is being formed as lies there. Its heights go on by the texel") [[gnu::always_inline]] auto seen(const Local_loss lost) const -> Filled {
        const Dual<2> filling = share * (1.0F - margin);
        const Dual<2> filled = lost.over(filling);
        const Dual<2> rim = lost.over(filling + margin) - filled;
        return with<&Filled::share, &Filled::margin, &Filled::light, &Filled::worn>(*this, safe_div(filled, 1.0F - rim), rim, 1.0F - lost.over(1.0F - light), lost.over(worn));
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COORDINATES]

[[gnu::always_inline]] inline auto material_fracture_network::spaced(const float scale) const -> material_fracture_network {
    return by_reference([&]() __attribute__((always_inline)) -> material_fracture_network {
        const auto rougher =
            with<&material_roughness::amplitude, &material_roughness::wavelength, &material_roughness::finest>(walls, scale * walls.amplitude, scale * walls.wavelength, scale * walls.finest);
        const auto wider = with<&material_patches::size, &material_patches::finest, &material_patches::border>(bands, scale * bands.size, scale * bands.finest, scale * bands.border);
        return with<&material_fracture_network::walls,
            &material_fracture_network::spacing,
            &material_fracture_network::length,
            &material_fracture_network::depth,
            &material_fracture_network::mismatch,
            &material_fracture_network::finest,
            &material_fracture_network::step,
            &material_fracture_network::segment,
            &material_fracture_network::fringe,
            &material_fracture_network::bands>(*this, rougher, scale * spacing, scale * length, scale * depth, scale * mismatch, scale * finest, scale * step, scale * segment, scale * fringe, wider);
    });
}

[[gnu::always_inline]] inline auto Fracture_frame::of(const material_fractures& cracks, const Fracture_ground ground, const float depth, const float footprint, const Dual<2> scale) -> Fracture_frame {
    return by_reference([&]() __attribute__((always_inline)) -> Fracture_frame {
        const Surface_location location = ground.stock;
        const auto& set = cracks.network;

        enum Stream : uint { walls = 1U, zones = 2U, textures = 3U, bands = 4U, arrests = 5U, beads = 6U, mismatches = 7U };

        constexpr float swing = 0.53F;
        constexpr float mean_gap = 0.31F;
        constexpr float widest_standard = 3.0F;
        constexpr float keeping = 0.06F;
        const material_fracture_filling& filling = cracks.filling;
        const float pixel = location.footprint();
        const float resolution = metal::max(pixel, footprint);
        const float broad = safe_div(resolution, pixel, 1.0F);
        const Surface_location sample = location.widened(broad);
        const metal::float2x2 step(1.0F / broad);
        const auto reciprocal = reciprocal_steps(location);
        const float3 indoors = safe_normalize(reciprocal * -ground.edge.slope);
        const bool fringed = set.fringe > 0.0F && metal::isfinite(ground.edge.value) && metal::any(indoors != 0.0F);
        const auto bordering = [&] {
            const float3 outward = location.normal();
            return metal::float3x3(indoors, metal::cross(indoors, outward), -outward);
        };
        const auto orientation = fringed ? bordering() : set.attitude();
        const auto across = metal::transpose(orientation);
        const uint wall_seed = branch(set.seed, walls);
        const auto strayed = Dual_vector<3, 3>::made([&](const int axis) { return set.walls.volume(sample, branch(wall_seed, uint(axis))); });
        const float unmatched = set.unmatched();
        const auto pinched = [&]() __attribute__((always_inline)) {
            return unmatched * rough<4U>(sample, metal::min(set.mismatch, set.walls.wavelength) / patch_distance, set.walls.hurst, branch(set.seed, mismatches)).pulled_back(step);
        };
        const auto drawn_over = [&](const uint stream) __attribute__((always_inline)) { return rough<2U>(sample, float3(set.zone), brownian, branch(set.seed, stream)).pulled_back(step); };
        const auto bent = [&](const int axis) { return float3(int3(0, 1, 2) == axis) + float3(strayed[0].slope[axis], strayed[1].slope[axis], strayed[2].slope[axis]); };
        const auto strung = [&] {
            const Dual<2> swell = saturate(undulation(sample, float3(filling.bead), branch(set.seed, beads)).pulled_back(step) + 1.0F);
            const float seen = metal::saturate(metal::log2(filling.bead / metal::max(resolution, FLT_MIN)) - 1.0F);
            return ((1.0F - swell * swell * (3.0F - 2.0F * swell)) * seen + mean_gap * (1.0F - seen)) * filling.beading;
        };
        const Surface_piece met = set.arrest > 0.0F ? ground.pieces.met(set.bottom(1.0F)) : Surface_piece{};
        const bool stopped = met.key != 0U && set.arrest >= 1.0F;
        const float3 stepping = met.key != 0U && !stopped ? set.arrest * set.size() * (unit_draws(met.key, set.seed, arrests).xyz - 0.5F) : float3(0.0F);
        const float3 shift = fringed ? stepping - float3(ground.edge.value + metal::dot(indoors, location.point), 0.0F, 0.0F) : stepping;
        const float3 frequency = safe_div(float3(1.0F), set.size());
        const uint drawn = stopped ? branch(set.seed, met.key) : fringed ? branch(set.seed, ground.unit.own.element) : set.seed;
        const float faded = metal::max3(filling.alteration_reach, filling.clarity, cracks.motion.curl_reach * float(cracks.motion.curl * scale.value != 0.0F));
        const metal::float2x3 tangents(location.dx, location.dy);
        const auto curvature = [&](const int axis) { return strayed[axis].curvature * tangents; };

        const float2 swerve = stopped ? set.swerved(metal::max(met.wall.distance.value, 0.0F)) : float2(0.0F);
        const float3 inside = safe_normalize(across * (reciprocal * float2(met.wall.distance.slope)));
        const auto remaining = [&]() __attribute__((always_inline)) {
            const metal::float2x2 steps((frequency * (across * location.dx)).xy, (frequency * (across * location.dy)).xy);
            const metal::float2x2 breadths(float2(met.spread[0], met.spread[2]), float2(met.spread[2], met.spread[1]));
            const float share = Piece::box * metal::abs(metal::determinant(steps)) * metal::sqrt(metal::max(metal::determinant(breadths), 0.0F));
            const float upright = float(frequency.z > 0.0F);
            const float3 middle = frequency * (across * (location.point + location.dx * met.middle[0] + location.dy * met.middle[1]));
            const auto spread = steps * breadths * metal::transpose(steps);
            const metal::float3x3 breadth(float3(spread[0], 0.0F), float3(spread[1], 0.0F), float3(0.0F, 0.0F, upright / Piece::box));
            return Piece::undivided({float3(middle.xy, upright * (metal::floor(middle.z) + 0.5F)), drawn, share}, breadth, set);
        };
        const Piece resumed = stopped && !fringed && set.divides() && met.shaped() ? remaining() : Piece{};

        const Surface_unit& laid = ground.unit;
        const float4 adhesion(laid.adhesion);
        const bool beside = laid.neighbor.element != 0U;
        const bool rounds = set.active() && laid.own.element != 0U && (metal::any(adhesion.xy < 1.0F) || (beside && metal::any(adhesion.zw < 1.0F)));
        const auto unit_at = [&](const float3 center, const float3 half_extent, const float3 along, const float2 strength) {
            const float2 period = location.period().xy;
            const float2 away = float2(center.x, -center.y) - location.point.xy;
            const float3 middle(location.point.xy + away - period * metal::rint(safe_div(away, period)), location.point.z);
            const float3 lengthwise(along.x, -along.y, 0.0F);
            const float reach = metal::max(half_extent.x, half_extent.y);
            const auto swayed = [&] {
                const Surface_location whole = with<&Surface_location::point>(location, middle).widened(safe_div(metal::max(resolution, reach), pixel, 1.0F));
                return lanes_of<3, float>([&](const int axis) { return set.walls.volume(whole, branch(wall_seed, uint(axis))).value; });
            };
            return Unit{
                across * (set.walls.active() ? middle + swayed() : middle) + shift,
                across * (lengthwise * half_extent.x),
                across * (float3(-lengthwise.y, lengthwise.x, 0.0F) * half_extent.y),
                strength
            };
        };
        const Unit own = rounds ? unit_at(float3(laid.center), float3(laid.half_extent), float3(laid.along), adhesion.xy) : Unit{};
        const Unit other = rounds && beside ? unit_at(float3(laid.neighbor_center), float3(laid.neighbor_half_extent), float3(laid.neighbor_along), adhesion.zw) : own;
        const Dual<2> seam = rounds ? 0.5F * (ground.gap - max(ground.edge, 0.0F) - ground.edge) : Dual<2>();
        const Dual<2> uneven_wall = set.walls.wavelength > 0.0F ? rough<4U>(sample, set.walls.wavelength / patch_distance, set.walls.hurst, branch(wall_seed, 3U)).pulled_back(step) : Dual<2>();

        const float3 straight = across * (location.point + strayed.value()) + shift;
        const Dual<2> bordered = fringed ? (ground.edge.value < 0.0F ? exp(ground.edge * (1.0F / set.fringe)) : Dual<2>()) : Dual<2>(1.0F);
        const auto banded = [&]() __attribute__((always_inline)) {
            const auto places = with<&material_patches::seed>(set.bands, branch(branch(set.seed, bands), set.bands.seed));
            return places(metal::transpose(metal::float3x3(orientation[1], orientation[0], orientation[2])) * sample).pulled_back(step);
        };
        const auto selected = [&]() __attribute__((always_inline)) {
            return max(set.shortest * set.finest * exp(M_LN2_F * (set.coarsening * saturate(0.5F + 0.5F * uneven_wall) + ground.sparser)), FLT_EPSILON);
        };
        return {
            .at = straight - inside * swerve.x,
            .aside = shift,
            .density = frequency,
            .inward = rounds ? safe_normalize(reciprocal * seam.slope) : float3(0.0F),
            .rate = (metal::float3x3(1.0F) - Dual<3>::outer(inside, inside * swerve.y)) * across * metal::float3x3(bent(0), bent(1), bent(2)),
            .axes = orientation,
            .bend = {{curvature(0), curvature(1), curvature(2)}},
            .stock = location,
            .units = {{own, other}},
            .left = resumed.own.share > 0.0F && resumed.own.share <= (set.maturity > 0.0F ? 1.0F : 2.0F) ? resumed : Piece{},
            .sides = fringed ? metal::float2x2(0.0F) : (across * location).tile(),
            .texture = set.zone > 0.0F ? drawn_over(textures) : Dual<2>(),
            .gathering = uneven_wall,
            .likely = bordered * set.share * (set.zoning * set.zone > 0.0F ? uneven(drawn_over(zones), set.zoning * swing) : Dual<2>(1.0F)),
            .aperture = set.aperture * scale,
            .parting = unmatched > 0.0F ? pinched() * scale : Dual<2>(),
            .gap = filling.beading * filling.bead > 0.0F ? strung() : 0.0F,
            .joint = seam,
            .stray = rounds ? uneven_wall * (ground.gap + min(ground.edge, 0.0F)) * keeping : Dual<2>(),
            .least = set.shortest * set.finest > 0.0F ? selected() : Dual<2>(),
            .gathered = set.banded() ? banded() : Dual<2>(1.0F),
            .unseen_slope = broad > 1.0F ? 0.0F : strayed[0].slope_variance() / 3.0F,
            .feathering = filling.feathered_share(),
            .widest = metal::exp(widest_standard * set.aperture_spread) * (1.0F + filling.feathered_share()),
            .blur = pixel,
            .influence = metal::max3(-metal::log(least_share) * faded, depth, cracks.chips.reach()) + filling.widest_margin() + (filling.asymmetry > 0.0F ? filling.fade : 0.0F)
                         + widest_standard * unmatched + resolution,
            .seed = drawn,
            .worn = ground.worn,
            .detour = rounds ? metal::max(metal::length(own.place - straight), metal::length(other.place - straight)) : 0.0F,
            .sheared = cracks.motion.offset != 0.0F
        };
    });
}

// --- [OPENING]

[[gnu::always_inline]] static inline auto opened(const material_fractures& cracks, const Fracture_frame& frame, const Fracture_frame::Approach near, const float radius, const Fractured& held)
    -> Fractured {
    return by_reference([&]() __attribute__((always_inline)) -> Fractured {
        constexpr float rubbed = 0.15F;
        const auto& set = cracks.network;
        const Dual<2> open = near.open;
        const float remote = near.shut.distance < near.pinch ? near.shut.distance / near.pinch : 1.0F;
        const float left = remote * (2.0F - remote);
        const bool standing = open.value * left > 0.5F;
        const Fractured sound = frame.sound(held.stock,
            standing ? with<&Surface_wall::depth, &Surface_wall::share>(near.wall.standing(frame.stock), set.bottom(near.extent), metal::saturate(open.value * left * near.closing)) : Surface_wall{});
        const float3 facing = near.line.pole * frame.axes;
        const float3 sliding = frame.axes * float3(facing.y, -facing.x, 0.0F) * safe_div(1.0F, metal::length(facing.xy));
        const float generation = metal::powr(near.extent, set.scaling);
        const float closed = metal::powr(metal::max(near.closing * left, FLT_MIN), set.taper);
        const float bias = metal::mix(1.0F, facing.x * facing.x, set.bias);
        const float kind = 0.5F * generation * bias;
        const float mean = frame.half_open(set, near.extent, near.closing * left) * bias * open.value * near.width;
        const float shear = near.slide > 0.0F ? 0.5F * cracks.motion.offset * open.value * closed : 0.0F;
        const float mouth = near.route.jointed ? metal::max(metal::dot(near.line.pole + sliding * (cracks.motion.slip + safe_div(shear, mean)), near.wall.pole), rubbed) : 1.0F;
        const auto split = [&](const Dual<2>& factor) __attribute__((always_inline)) {
            const Dual<2> kept = remote < 1.0F ? Fractured::contact_share((near.shut(frame.stock) / near.pinch).mapped(left, 2.0F * (1.0F - remote), -2.0F)) : Dual<2>(1.0F);
            const Dual<2> end = frame.projected(near.closing, near.ending);
            const Dual<2> apart = (near.route.jointed ? frame.in_joint(near.route) : frame.projected(near.wall.distance, near.wall.pole)) + frame.stock.unresolved_slopes(2.0F * frame.unseen_slope);
            const Dual<2> whole = frame.aperture * frame.projected(near.width, near.flaring) * powr(max(kept * end, FLT_MIN), set.taper) * open;
            const Dual<2> gaping = kind * mouth * whole * factor;
            const Dual<2> widest = min(set.mismatch > 0.0F ? max(gaping + frame.parting * kept * end, 0.0F) : gaping, near.limit * end);
            const Dual<2> opening = widest - frame.gap * min(widest, 0.5F * cracks.filling.bead_width());
            const Dual<2> presence = open * kept * end;
            const Dual<2> edge = apart - opening;
            const float aged = metal::powr(metal::min(generation, 1.0F), cracks.filling.alteration_scaling);
            const float altered = presence.value * aged * metal::exp(-safe_div(metal::max(edge.value, 0.0F), cracks.filling.alteration_reach * aged, INFINITY));
            return with<&Fractured::edge, &Fractured::opening, &Fractured::presence, &Fractured::altered, &Fractured::normal, &Fractured::name, &Fractured::side, &Fractured::deep>(
                sound, edge, opening, presence, altered, near.wall.pole, near.name, near.route.side, set.bottom(near.extent));
        };
        const auto moved = [&](const Fractured& face, const float wide) __attribute__((always_inline)) {
            const Dual<2> away = near.line(frame.stock);
            const auto falloff = [&](const float reach, const float scale, const float limit) {
                const float rate = safe_div(1.0F, reach);
                const float rest = metal::max(1.0F - away.value * rate, 0.0F);
                return limit > 0.0F && limit * rest * rest > away.value ? Dual<2>(away.value / limit)
                                                                        : away.mapped(scale * rest * rest, -2.0F * scale * rate * rest, rest > 0.0F ? 2.0F * scale * rate * rate : 0.0F);
            };
            const Dual<2> spread = falloff(near.breadth, 1.0F, near.route.jointed ? 0.0F : wide);
            return with<&Fractured::stock>(face, held.stock.moved(wide * (near.line.pole + sliding * cracks.motion.slip), -spread).moved(sliding, -falloff(near.slide, shear, 0.0F)));
        };
        const auto parted = [&]() __attribute__((always_inline)) {
            const bool reached = near.wall.distance < mean * metal::max(mouth, 1.0F) * frame.widest + frame.influence + radius;
            const bool moves = (mean > 0.0F && near.line.distance < near.breadth) || (shear != 0.0F && near.line.distance < near.slide);
            const Dual<2> factor = set.aperture_spread > 0.0F && (reached || moves) ? frame.varied(set, near.name) : Dual<2>(1.0F);
            const Fractured face = reached ? split(factor) : sound;
            return moves ? moved(face, metal::min(mean * factor.value, near.limit * near.closing)) : face;
        };
        return open.value > 0.0F ? parted() : sound;
    });
}

// --- [SHEETS]

[[gnu::always_inline]] inline auto Fracture_sheets::of(const Fracture_frame& set_out, const material_fracture_network& set, const uint generation) -> Fracture_sheets {
    return by_reference([&]() __attribute__((always_inline)) -> Fracture_sheets {
        constexpr uint first_sheet = 8U;
        const float smaller = set.scale(generation);
        const float3 cell = smaller * set.size();
        const Fracture_frame closed = set_out.closed(cell);
        const float branched = float(set.branches > 0U) * metal::tan(set.branch_angle) * set.branch_length;
        const float mean = closed.aperture.value * metal::powr(smaller, set.scaling);
        const float opened_up = mean * (metal::exp(set.aperture_spread) * (1.0F + closed.feathering) * (1.0F + metal::abs(set.flare))) + closed.influence;
        const float reached = metal::max(metal::max3(opened_up, 0.25F * cell.x, closed.sheared ? 0.5F * cell.y : 0.0F), closed.detour);
        const float settled = 0.5F * (set.spread * cell.x + (0.5F * set.bend + branched) * cell.y + smaller * set.step) + metal::min(reached, cell.x);
        const float arm = 0.5F * (cell.y + cell.z);
        const float slope = metal::min(metal::tan(set.turn), metal::max(0.5F * float(layers) * cell.x - settled, 0.0F) * safe_div(1.0F, arm));
        return {closed, cell, smaller, metal::select(1.0F, set.ratio, set.ratio > 0.0F), branch(closed.seed, first_sheet + generation), slope, safe_div(settled + slope * arm, cell.x)};
    });
}

[[gnu::always_inline]] inline auto Fracture_sheets::at(const material_fracture_network& set, const int layer, const float2 place) const -> Sheet {
    return by_reference([&]() __attribute__((always_inline)) -> Sheet {
        const float2 held = float2(size.yz > 0.0F);
        const float2 patch = place * safe_div(float2(1.0F), size.yz) + unit_draws(int4(frame.homed(layer), 0, 0, shift), seed).xy;
        const float2 cell = metal::floor(patch) * held;
        const int4 key(frame.homed(int2(layer, int(cell.x))), int(cell.y), pose_of_patch);
        const uint4 words = hashed(key, seed);
        const uint name = shading_mixed_word(words.z);
        const float4 draw = unit_draws(words);
        const float4 pose = signed_draws(words << 16U);
        const float run_out = 1.0F - set.ligament;
        const float reach = 0.5F * metal::powr(ratio, draw.x);
        const float half_length = reach * size.y;
        const float2 run = (patch - cell - 0.5F - (0.5F - reach) * pose.xy) * held * size.yz;
        return {
            .key = key,
            .name = name,
            .run = run,
            .half_length = half_length,
            .run_out = run_out,
            .middle = (float(layer) + 0.5F + set.spread * (draw.y - 0.5F)) * size.x,
            .bow = safe_div(set.bend * (2.0F * draw.w - 1.0F), half_length),
            .tilt = leaning * pose.z,
            .dip = leaning * pose.w,
            .seed = seed,
            .step = scale * set.step,
            .segment = scale * set.segment,
            .connected = set.arrest > 0.0F,
            .origin = half_length * (2.0F * draw.z - 1.0F),
            .flaw = set.ligament * (2.0F * draw.z - 1.0F),
            .shallow = safe_div(1.0F, reach * size.z),
            .flare = set.flare,
            .open = frame.openness(name, 2.0F * half_length * run_out)
        };
    });
}

template <typename Path>
[[gnu::always_inline]] inline auto Fracture_sheets::reaches(
    const material_fracture_network& set, const int layer, const Sheet& own, const float2 place, const float start, const float finish, const float curvature, const Path path) const -> bool {
    const float distance = metal::abs(finish - start);
    const float way = metal::copysign(1.0F, finish - start);
    const float length = own.step * own.segment > 0.0F ? own.segment : 0.0F;
    const int beside = int(metal::min(float(layers), metal::floor(2.0F * bound)));
    const auto clear = [](const bool left) { return left; };
    const auto across = [&](const uint index, const bool) __attribute__((always_inline)) {
        const int adjacent = layer + (int(index / 2U) + 1) * ((index & 1U) > 0U ? -1 : 1);
        const auto found = [&](const float along) __attribute__((always_inline)) { return at(set, adjacent, place + float2(along - own.run.x, 0.0F)); };
        const Sheet first = found(start);
        const Sheet last = found(finish);
        const auto unbroken = [&](const Sheet& other, const float along) __attribute__((always_inline)) {
            const float offset = other.run.x - along;
            const auto passed = [&]() __attribute__((always_inline)) {
                const float2 phases = 1.0F - metal::fract(safe_div(way * float2(start, start + offset), float2(length)));
                const float2 bends(metal::min(phases.x, phases.y), metal::max(phases.x, phases.y));
                const auto knot = [&](const uint i) { return i == 0U ? 0.0F : metal::min(distance, length > 0.0F ? (float((i - 1U) / 2U) + bends[(i - 1U) & 1U]) * length : distance); };
                const auto between = [&](const uint i, const bool) {
                    const float lo = knot(i);
                    const float hi = knot(i + 1U);
                    const float reach = 0.5F * (hi - lo);
                    const float mid = start + way * (lo + reach);
                    const Course young = path(float2(mid, own.run.y));
                    const auto course_at = [&](const float at_run) { return other.course(float2(at_run + offset, other.run.y)); };
                    const Course old = course_at(mid);
                    const float3 difference(0.5F * (curvature - other.bow), 0.5F * (young.climb - old.climb), young.center - old.center);
                    const auto crossed = [&] {
                        const Quadratic_roots roots = quadratic_roots(difference);
                        const auto cuts = [&](const float root) { return metal::abs(root) <= reach && course_at(mid + root).closing > 0.0F; };
                        return roots.discriminant >= 0.0F && (cuts(roots.at.x) || cuts(roots.at.y));
                    };
                    return !(reach > 0.0F && metal::any(metal::abs(difference.xy) > 0.0F) && crossed());
                };
                return fold(Steps<field_rows_limit>(1.0F + 2.0F * metal::ceil(safe_div(distance, length))), true, between, clear);
            };
            const bool holds = other.older() && other.open.value > 0.5F && unit_draws(uint2(own.name, other.name)).x < set.arrest;
            return !holds || passed();
        };
        const bool same = first.name == last.name && way * (last.run.x - first.run.x) >= 0.0F;
        return unbroken(first, start) && (same || unbroken(last, finish));
    };
    return !own.connected || own.older() || distance <= 0.0F || fold(Steps<2U * layers>(uint(2 * beside)), true, across, clear);
}

template <typename State, typename Step>
[[gnu::always_inline]] inline auto Fracture_frame::sheets(const material_fracture_network& set, const uint generation, const State state, const Step step) const -> State {
    return by_reference([&]() __attribute__((always_inline)) -> State {
        const float2 cell = set.scale(generation) * set.size().xy;
        const float seen = cell.x * cell.y > 0.0F ? frequency_clamp(blur / cell.x) : 0.0F;
        const auto swept = [&]() __attribute__((always_inline)) {
            const Fracture_sheets laid = Fracture_sheets::of(*this, set, generation);
            const auto& frame = laid.frame;
            const float3 size = laid.size;
            const float limit = 0.125F * size.x;
            const float3 held = float3(size > 0.0F);
            const uint forks = set.branch_length > 0.0F ? set.branches : 0U;
            const float forking = forks > 0U ? metal::tan(set.branch_angle) : 0.0F;
            const float column = safe_div(frame.at.x, size.x) - 0.5F;
            const float first = metal::ceil(column - metal::min(laid.bound, 0.5F * float(Fracture_sheets::layers)));
            return fold(Steps<Fracture_sheets::layers>(metal::floor(column + laid.bound) - first + 1.0F), state, [&](const uint index, const State& found) __attribute__((always_inline)) {
                const int layer = int(first) + int(index);
                const Fracture_sheets::Sheet sheet = laid.at(set, layer, frame.at.yz);
                const Dual<2> open = sheet.open * metal::sqrt(seen);
                const auto visited = [&](const auto course, const float start, const float curvature, const State& before) __attribute__((always_inline)) {
                    const Fracture_sheets::Course here = course(sheet.run);
                    const auto passed = [&]() __attribute__((always_inline)) {
                        const float offside = frame.at.x - here.center;
                        const float3 across(1.0F, -here.climb, -sheet.dip * held.z);
                        const Route route = frame.routed(offside, across, [&](const Unit& unit) { return unit.place.x - course(sheet.run + (unit.place.yz - frame.at.yz) * held.yz).center; }, {});
                        const Approach near{
                            .ending = float3(0.0F, here.ending * float2(1.0F, held.z)),
                            .flaring = float3(0.0F, sheet.inverse() * set.flare, 0.0F),
                            .breadth = 2.0F * limit * here.closing,
                            .limit = limit,
                            .span = sheet.span(),
                            .extent = laid.extent(sheet),
                            .closing = here.closing,
                            .width = here.width,
                            .slide = metal::min(0.5F * sheet.span(), size.x),
                            .open = open,
                            .middle = frame.stated * float3(sheet.middle + sheet.stepped(0.0F).x - frame.at.x, -sheet.run * held.yz),
                            .name = sheet.name
                        };
                        return step(frame.approached(route, offside, across, near), 0.0F, before);
                    };
                    return here.closing > 0.0F && laid.reaches(set, layer, sheet, frame.at.yz, start, sheet.run.x, curvature, course) ? passed() : before;
                };
                const Steps<material_fracture_branches + 1U> stems(open.value * sheet.run_out > 0.0F ? forks + 1U : 0U);
                return fold(stems, found, [&](const uint child, const State& before) __attribute__((always_inline)) {
                    const bool whole = child == 0U;
                    const float4 fork = whole ? float4(0.0F) : signed_draws(hashed(int4(sheet.key.xyz, Fracture_sheets::first_fork + int(child) - 1 + Fracture_sheets::pose_of_patch), laid.seed));
                    const float heading = metal::copysign(1.0F, fork.x);
                    const float root = 2.0F * metal::abs(fork.x) - 1.0F;
                    const float2 smaller = 1.0F - (1.0F - laid.ratio) * metal::abs(fork.yw);
                    const float side = metal::copysign(forking, fork.z) * smaller.y;
                    const float shortness = safe_div(1.0F, 2.0F * set.branch_length * sheet.half_length * smaller.x);
                    const float fork_at = root * sheet.half_length;
                    const float travelled = (sheet.run.x - fork_at) * heading;
                    const float begun = (root - sheet.flaw) / sheet.run_out;
                    const auto forked = [&](const Fracture_sheets::Course stem, const float2 to) -> Fracture_sheets::Course {
                        const float travel = (to.x - fork_at) * heading;
                        const float rest = 1.0F - travel * shortness;
                        const float deep = to.y * sheet.shallow;
                        const float base = 1.0F - begun * begun - deep * deep;
                        return {
                            stem.center + travel * (rest + 1.0F) * (0.5F * side),
                            stem.climb + rest * (side * heading),
                            rest * base * laid.ratio,
                            float2(heading * shortness * base, 2.0F * deep * sheet.shallow * rest) * -laid.ratio,
                            stem.width
                        };
                    };
                    const auto course = [&](const float2 to) {
                        const Fracture_sheets::Course stem = sheet.course(to);
                        return whole ? stem : forked(stem, to);
                    };
                    const bool growing = whole || (travelled > 0.0F && travelled * shortness < 1.0F && laid.reaches(set, layer, sheet, frame.at.yz, float2(fork_at, sheet.run.y)));
                    return growing ? visited(course, whole ? sheet.origin : fork_at, whole ? sheet.bow : sheet.bow - side * shortness, before) : before;
                });
            });
        };
        return seen > 0.0F ? swept() : state;
    });
}

inline auto Fracture_frame::halted(const material_fracture_network& set, const float3 away, const float hold, const uint younger) const -> float {
    const float3 beyond = at + metal::transpose(axes) * away;
    const auto passed = [&](const uint generation, const float kept) {
        const Fracture_sheets laid = Fracture_sheets::of(*this, set, generation);
        const float3 here = laid.frame.at;
        const float3 middle = has_tile() ? float3(drawn(laid.frame.tiling, laid.size.xy) * beyond.xy, beyond.z) : beyond;
        const float2 held = float2(laid.size.yz > 0.0F);
        const float heading = middle.x < here.x ? 1.0F : -1.0F;
        const float2 columns_between = heading * (safe_div(float2(middle.x, here.x), float2(laid.size.x)) - 0.5F) + laid.bound * float2(-1.0F, 1.0F);
        const float first = metal::ceil(columns_between.x);
        return fold(
            Steps<2U * Fracture_sheets::layers>(float(laid.size.x * laid.size.y > 0.0F) * (metal::floor(columns_between.y) - first + 1.0F)),
            kept,
            [&](const uint index, const float before) {
                const int layer = int(heading * (first + float(index)));
                const float3 reached = metal::mix(middle, here, metal::saturate(safe_div((float(layer) + 0.5F) * laid.size.x - middle.x, here.x - middle.x)));
                const Fracture_sheets::Sheet sheet = laid.at(set, layer, reached.yz);
                const auto run_at = [&](const float3 place) { return sheet.run + (place.yz - reached.yz) * held; };
                const float begun = middle.x - sheet.course(run_at(middle)).center;
                const float ended = here.x - sheet.course(run_at(here)).center;
                const float3 crossing = metal::mix(middle, here, metal::saturate(safe_div(begun, begun - ended)));
                const float2 along = run_at(crossing);
                const Fracture_sheets::Course met = sheet.course(along);
                const auto walled = [&] {
                    const float mean = laid.frame.half_open(set, laid.extent(sheet), met.closing) * met.width * sheet.open.value;
                    const float wall = mean * laid.frame.varied(set, sheet.name).value + laid.frame.parting.value * met.closing;
                    const float clear = metal::copysign(1.0F, begun) * ended - metal::clamp(wall, 0.0F, 0.125F * laid.size.x * met.closing);
                    return before * metal::saturate(0.5F + clear / metal::max(laid.frame.blur, FLT_MIN));
                };
                const bool holding = met.closing > 0.0F && sheet.open.value > 0.5F && unit_draws(uint2(younger, sheet.name)).x < hold;
                return holding && laid.reaches(set, layer, sheet, float2(reached.y, crossing.z), along) ? walled() : before;
            },
            [](const float before) { return before > 0.0F; });
    };
    return fold(set.generations(), 1.0F, passed, [](const float kept) { return kept > 0.0F; });
}

// --- [FRAGMENTATION]

template <typename State, typename Step>
[[gnu::always_inline]] inline auto Fracture_frame::fractures(const material_fracture_network& set, const State initial, const Step step) const -> Divided<State> {
    return by_reference([&]() __attribute__((always_inline)) -> Divided<State> {
        const auto divide = [&]() __attribute__((always_inline)) {
            enum Draw : int { row_offset = 1, first_face = 3 };

            constexpr uint cuts = 6U;
            constexpr float disorder = 0.1F;
            constexpr float3 precedence(4.0F, 2.0F, 1.0F);
            const float3 size = set.size();
            const Fracture_frame frame = closed(size);
            const float3 active_axes = float3(size > 0.0F);
            const float3 place = frame.at * frame.density;
            const float3 pixel = frame.blur * frame.density;
            const float lean = metal::tan(set.turn);
            const float shorter = metal::min(set.spacing, set.length);
            const float shortest = set.shortest * set.finest * metal::exp2(0.5F * set.coarsening);

            const auto cut = [&](const Divided<State>& before, const float offside, const float3 gradient, const auto away, const Level shut, const float breadth, const float extent, const uint name)
                                 __attribute__((always_inline)) {
                                     const float span = extent * shorter;
                                     const Route route = frame.routed(offside, gradient, [&](const Unit& unit) { return away(unit.place * frame.density); }, before.route);
                                     const Approach wall{
                                         .shut = shut, .breadth = breadth, .limit = 0.25F * span, .span = span, .extent = extent, .pinch = 0.5F * span, .open = frame.openness(name, span), .name = name
                                     };
                                     const Approach near = frame.approached(route, offside, gradient, wall);
                                     const bool parted = !set.banded() && span >= shortest && unit_draws(uint2(name)).x <= set.share;
                                     const float2 swerve = parted && frame.detour <= 0.0F ? set.swerved(near.line.distance) : float2(0.0F);
                                     const float3 pole = safe_normalize(route.side * gradient);
                                     return Divided<State>{
                                         parted ? with<&Piece::wall>(before.piece, before.piece.wall.nearer(near.wall)) : before.piece,
                                         step(near, set.rounding * span, before.state),
                                         before.shut.nearer(near.wall.stopping(near.open.value)),
                                         before.place - pole * frame.density * swerve.x,
                                         before.rate - Dual<3>::outer(pole * frame.density, pole * swerve.y),
                                         route,
                                         parted
                                     };
                                 };
            const auto started = [&](const Piece& piece) __attribute__((always_inline)) { return Divided<State>{piece, initial, {}, place, Dual<3>::diagonal(frame.density), {}}; };
            const auto oldest = [&](const Piece::Block block) __attribute__((always_inline)) { return Piece::undivided(block, Dual<3>::diagonal(active_axes / Piece::box), set); };

            const auto stacked = [&]() __attribute__((always_inline)) {
                struct Course {
                    Divided<State> walled;
                    int3 cell;
                    float3 shift;
                };

                const Course home = fold(Steps<3U>(), Course{started({}), int3(0), float3(0.0F)}, [&](const uint axis, const Course before) __attribute__((always_inline)) {
                    const auto faced = [&]() __attribute__((always_inline)) {
                        const int3 lanes = int3(0, 1, 2) - int(axis);
                        const int3 lane = int3(lanes == 0);
                        const float along = place[axis] + before.shift[axis];
                        const float line = metal::rint(along);
                        const int3 met = before.cell + lane * int(line);
                        const auto away = [&](const float3 point) { return point[axis] + before.shift[axis] - line; };
                        const auto homed = [&](const int3 point) { return axis == 0U ? int3(frame.homed(point.x), 0, 0) : int3(frame.homed(point.xy), point.z); };
                        const uint name = hashed(int4(homed(met), first_face + int(axis)), frame.seed).x;
                        const Divided<State> walled = cut(before.walled, along - line, float3(lane) * frame.density, away, before.walled.shut, 0.5F * size[axis], 1.0F, name);
                        const int3 cell = met - lane * int(walled.route.side < 0.0F);
                        const float3 next = float3(lanes == 1) * active_axes * unit_draws(int4(homed(cell), row_offset + int(axis)), frame.seed).x;
                        return Course{walled, cell, before.shift + next};
                    };
                    return active_axes[axis] > 0.0F ? faced() : before;
                });
                const Piece block = oldest({float3(home.cell) + 0.5F * active_axes - home.shift, hashed(int4(frame.homed(home.cell.xy), home.cell.z, 0), frame.seed).x, 1.0F});
                return with<&Divided<State>::piece>(home.walled, with<&Piece::wall>(block, home.walled.piece.wall));
            };
            const auto relaxed = [&]() __attribute__((always_inline)) {
                constexpr uint most = 8U;
                const Steps<most> corners(4U << uint(active_axes.z));
                const auto blocks = collected<most>([&](const uint index) {
                    const auto laid = [&] {
                        const int column = int(metal::floor(place.x - 0.5F)) + int(index & 1U);
                        const float moved = unit_draws(int4(frame.homed(column), 0, 0, row_offset), frame.seed).x;
                        const int row = int(metal::floor(place.y + moved - 0.5F)) + int((index >> 1U) & 1U);
                        const float below = active_axes.z * unit_draws(int4(frame.homed(int2(column, row)), 0, row_offset + 1), frame.seed).x;
                        const int3 cell(column, row, int(metal::floor(place.z + below - 0.5F * active_axes.z)) + int(index >> 2U));
                        const uint4 words = hashed(int4(frame.homed(cell.xy), cell.z, 0), frame.seed);
                        return Piece::Block{float3(cell) + (0.5F + disorder * set.maturity * set.spread * signed_draws(words << 16U).xyz) * active_axes - float3(0.0F, moved, below), words.x, 1.0F};
                    };
                    return index < corners.count ? laid() : Piece::Block{};
                });
                const auto measured = [&](const float3 offset) {
                    const float level = metal::sqrt(metal::length(offset * offset));
                    const float3 radial = offset * safe_div(1.0F, level);
                    return metal::mix(float4(radial * radial * radial, level), float4(offset, 0.5F * metal::length_squared(offset)), set.maturity);
                };
                const auto levels = collected<most>([&](const uint index) { return index < corners.count ? measured(place - blocks[index].center) : float4(0.0F); });
                const auto nearest = [&](const auto level) { return fold(corners, 0U, [&](const uint index, const uint best) { return level(index) < level(best) ? index : best; }); };
                const auto level = [&](const uint index, const float3 point) { return measured(point - blocks[index].center).w; };
                const auto apart = [&](const uint from, const uint to, const float3 point) { return level(to, point) - level(from, point); };
                const auto gradient = [&](const uint from, const uint to) { return (levels[to].xyz - levels[from].xyz) * frame.density; };
                const uint here = nearest([&](const uint index) { return levels[index].w; });
                const auto housed = [&] {
                    const uint whole = nearest([&](const uint index) { return level(index, frame.units[0].place * frame.density); });
                    const auto away = [&](const Unit& unit) { return apart(whole, here, unit.place * frame.density); };
                    const Route route = frame.routed(levels[here].w - levels[whole].w, gradient(whole, here), away, {});
                    return route.own > 0.0F ? whole : here;
                };
                const uint own = frame.detour > 0.0F ? housed() : here;
                const auto shutting = collected<most>([&](const uint index) {
                    const auto wall = [&] {
                        return Level::scaled(levels[index].w - levels[own].w, gradient(own, index) * frame.rate).stopping(frame.openness(blocks[index].key ^ blocks[own].key, shorter).value);
                    };
                    return index != own && index < corners.count ? wall() : Level{};
                });
                const auto stopped = [&](const uint index) {
                    return fold(corners, Level{}, [&](const uint other, const Level held) {
                        const auto beside = [&] { return held.nearer(shutting[other].stopping(frame.openness(blocks[other].key ^ blocks[index].key, shorter).value)); };
                        return other != index && shutting[other].distance < metal::min(held.distance, 0.5F * shorter) ? beside() : held;
                    });
                };
                const Divided<State> walled = fold(corners, started(oldest(blocks[own])), [&](const uint index, const Divided<State>& before) __attribute__((always_inline)) {
                    const auto faced = [&]() __attribute__((always_inline)) {
                        const float3 between = blocks[own].center - blocks[index].center;
                        const float way = metal::copysign(1.0F, metal::dot(between, precedence));
                        const auto away = [&](const float3 point) __attribute__((always_inline)) { return way * apart(own, index, point); };
                        return cut(before,
                            way * (levels[index].w - levels[own].w),
                            way * gradient(own, index),
                            away,
                            stopped(index),
                            0.5F * metal::length(between * size),
                            1.0F,
                            blocks[index].key ^ blocks[own].key);
                    };
                    return index != own ? faced() : before;
                });
                return with<&Divided<State>::route>(walled, with<&Route::gone>(walled.route, bool2(false, metal::any(walled.route.gone))));
            };
            const auto divided = [&](const uint generation, const Divided<State>& parent) __attribute__((always_inline)) {
                const Piece& piece = parent.piece;
                const uint4 words = pcg(uint4(piece.own.key, generation, frame.seed, cuts));
                const float4 draw = unit_draws(words);
                const float4 pose = signed_draws(words << 16U);
                const float3 preference = piece.diagonal() * (0.5F + draw.xyz);
                const float3 longest = float3(preference == metal::max3(preference.x, preference.y, preference.z));
                const float3 normal = metal::normalize((longest + lean * pose.xyz) * active_axes);
                const float3 reached = piece.spread * normal;
                const float width_squared = metal::dot(normal, reached);
                const float narrowness = metal::rsqrt(width_squared);
                const float half_width = Piece::half_width * width_squared * narrowness;
                const float3 along = safe_normalize(metal::cross(normal, metal::select(float3(0.0F, 0.0F, 1.0F), pose.zxy, bool3(active_axes.z > 0.0F))));
                const float variance = metal::max(metal::dot(along, piece.spread * along), FLT_MIN);
                const float shortness = metal::rsqrt(variance);
                const float bow = set.bend * pose.w / Piece::half_width;
                const float uneven_cut = set.spread * (draw.w - 0.5F);
                const auto run = [&](const float3 point) { return metal::dot(along, point - piece.own.center) * shortness; };
                const auto away = [&](const float3 point) __attribute__((always_inline)) {
                    const float distance = run(point);
                    return metal::dot(normal, point - piece.own.center) - half_width * uneven_cut + 0.5F * bow * variance * shortness * (distance * distance - 1.0F);
                };
                const float offside = away(parent.place);
                const float breadth = half_width * (1.0F - metal::sign(offside) * uneven_cut) * safe_div(1.0F, metal::length(normal * frame.density));
                const Divided<State> next = cut(parent,
                    offside,
                    (normal + bow * run(parent.place) * along) * parent.rate,
                    away,
                    parent.shut,
                    breadth,
                    2.0F * Piece::half_width * variance * shortness,
                    shading_mixed_word(words.z));
                const float side = next.route.side;
                const float narrowed = 0.5F * (1.0F - side * uneven_cut);
                const Piece::Block freed{piece.own.center + reached * (0.5F * Piece::half_width * (uneven_cut + side) * narrowness), words.x + uint(side > 0.0F), piece.own.share * narrowed};
                const Piece child{
                    .own = freed,
                    .loose = next.parted && !piece.joined() ? freed : piece.loose,
                    .spread = piece.spread - Dual<3>::outer(reached, reached * ((1.0F - narrowed * narrowed) * narrowness * narrowness)),
                    .whole = unit_draws(uint2(shading_mixed_word(words.y))).x > set.division || set.halvings(freed.share) < 0.5F,
                    .wall = next.piece.wall
                };
                return with<&Divided<State>::piece>(next, child);
            };
            const auto seen = [&](const Divided<State>& parent) { return !parent.piece.whole && metal::all(parent.piece.diagonal() >= pixel * pixel * active_axes); };
            const auto first = [&]() __attribute__((always_inline)) { return set.maturity > 0.0F ? relaxed() : stacked(); };
            return fold(Steps<24U>(), frame.left.own.share > 0.0F ? started(frame.left) : first(), divided, seen);
        };
        const Divided<State> broken = set.divides() ? divide() : Divided<State>{.state = initial};
        const State whole = fold(set.generations(), broken.state, [&](const uint generation, const State& current) __attribute__((always_inline)) { return sheets(set, generation, current, step); });
        return with<&Divided<State>::state>(broken, whole);
    });
}

// --- [CRACKS_AT_A_PLACE]

MEANING("Reads every crack at a place. The last argument gives the share left there of the crack of a name whose middle lies that far away") template <bool Struck = false, typename... Halting>
[[gnu::always_inline]] static inline auto fractures(const material_fractures& cracks, const Fracture_ground ground, const Dual<2> scale = 1.0F, const float depth = 0.0F, const Halting... halting)
    -> Fractured {
    return by_reference<true>([&]() __attribute__((always_inline)) -> Fractured {
        struct Walk {
            Fracture_frame::Divided<Fractured> own;
            Fracture_frame::Piece beside MEANING("Piece across the nearest wall, where that wall is close enough to show the step between the two");
            bool near = true;
        };

        const auto& set = cracks.network;
        const Fracture_frame frame = Fracture_frame::of(cracks, ground, depth, 0.0F, scale);
        const Fractured whole = frame.sound(ground.stock);
        const bool settles = cracks.motion.rise + cracks.motion.tilt > 0.0F || cracks.lift.stated();
        const auto walked = [&](const uint pass, const Walk held) __attribute__((always_inline)) {
            const bool first = pass == 0U;
            const Fracture_frame here = first ? frame : frame.beyond(held.own.piece.wall);
            const auto lines = with<&material_fracture_network::sheets>(set, first ? set.sheets : 0U);
            const auto met = here.fractures(lines, whole, [&](const Fracture_frame::Approach near, const float radius, const Fractured& current) __attribute__((always_inline)) {
                const auto joined = [&]() __attribute__((always_inline)) {
                    const float slid = here.sheared ? near.slide : 0.0F;
                    const bool close = near.wall.distance < metal::max3(near.breadth, slid, here.aperture.value * here.widest + here.influence + radius);
                    const auto kept = with<&Fracture_frame::Approach::open>(near, (near.open * ... * (close ? halting(here.axes * near.middle, near.name) : 1.0F)));
                    return current.joined(opened(cracks, here, kept, radius, current), radius);
                };
                return first ? joined() : current;
            });
            return first ? Walk{met, {}, met.piece.wall.distance <= metal::length(float2(met.state.opening.value, 0.5F * frame.blur))} : Walk{held.own, met.piece, false};
        };
        const Walk walk = fold(Steps<2U>(set.divides() && settles ? 2U : 1U), Walk{}, walked, [](const Walk& held) { return held.near; });
        const Fracture_frame::Piece piece = walk.own.piece;
        const Fractured met = walk.own.state;

        const Surface_location stock = frame.stock;
        const auto reciprocal = reciprocal_steps(stock);

        // --- [PIECES]

        const auto spun = [&](const Fractured& held, const float3 center, const uint key, const float free) __attribute__((always_inline)) {
            const auto spin = cracks.motion.spin(key, frame.seed, free);
            const Surface_location carried = (spin * held.stock.shifted(-center)).shifted(center);
            return with<&Fractured::stock, &Fractured::normal>(held, carried, spin * held.normal);
        };
        const auto rested = [&](const uint key, const float3 center, const float wide, const float grown, const metal::float3x3 axes) {
            const Dual<2> drawn = cracks.motion.rested(stock, center, axes, key, frame.seed) * grown;
            const auto lifted = [&] {
                const Dual<2> under = cracks.lift(with<&Surface_location::point>(stock.widened(metal::max(safe_div(wide, frame.blur), 1.0F)), center));
                const float2 slope = under.slope * safe_div(frame.blur, metal::max(wide, frame.blur));
                return Dual<2>(under.value + metal::dot((stock.point - center) * reciprocal, slope), slope);
            };
            return cracks.lift.stated() ? drawn + lifted() : drawn;
        };
        const auto parted = [&]() __attribute__((always_inline)) {
            const auto stated = frame.axes * frame.closed(set.size()).stated * Dual<3>::diagonal(set.size());
            const auto placed = [&](const float3 middle) { return stated * middle - frame.axes * frame.aside; };
            const auto raised = [&](const Fracture_frame::Piece::Block loose) {
                const float wide = set.breadth(loose.share);
                const float grown = metal::sqrt(safe_div(set.breadth(1.0F), wide, 1.0F));
                return plate_relief(rested(loose.key, placed(loose.center), wide, grown, frame.axes), frequency_clamp(safe_div(frame.blur, wide)));
            };
            const auto settled = [&] {
                const Dual<2> own = raised(piece.loose);
                const auto stepped = [&] { return mix(own, raised(walk.beside.loose), shape_coverage(piece.wall.standing(stock).distance.field(), 2.0F * met.opening)); };
                return walk.beside.loose.key != 0U && walk.beside.loose.key != piece.loose.key ? stepped() : own;
            };
            const float remaining = metal::rint(metal::max(set.halvings(piece.own.share), 0.0F));
            const auto finer = [&] {
                const float breadth = set.breadth(piece.own.share);
                const Dual<2> opening = frame.aperture * metal::powr(breadth / metal::min(set.spacing, set.length), set.scaling);
                const float growth = set.division * metal::exp2(0.5F - 0.5F * set.scaling);
                const Dual<2> span = (opening - frame.gap * min(opening, cracks.filling.bead_width())) * summed_octaves(growth, remaining);
                return -expm1(-frame.likely * span / breadth);
            };
            const auto rows = metal::transpose(reciprocal) * stated;
            const metal::float2x2 spread = piece.joined() ? metal::float2x2(0.0F) : rows * piece.spread * metal::transpose(rows);
            return with<&Fractured::piece, &Fractured::shape, &Fractured::unseen, &Fractured::settled>(
                cracks.motion.rotation > 0.0F ? spun(met, placed(piece.loose.center), piece.loose.key, 1.0F) : met,
                piece.loose.key,
                Fracture_frame::Piece::shaped(stock, reciprocal, piece.loose.key, placed(piece.own.center), spread, piece.wall.standing(stock)),
                !piece.whole && remaining > 0.0F ? finer() : 0.0F,
                settles ? settled() : Dual<2>());
        };
        const auto crowded = [&](const uint generation, const Dual<2> held) __attribute__((always_inline)) {
            const float apart = set.scale(generation) * set.spacing;
            const float run = metal::sqrt(set.scale(1U)) * (1.0F - set.ligament) / (1.0F + 0.5F * set.taper);
            const float hidden = (1.0F - frequency_clamp(frame.blur / apart)) * run * metal::powr(set.scale(generation), set.scaling) / apart;
            return 1.0F - (1.0F - held) * exp(min(frame.likely, 1.0F) * frame.gathered * frame.aperture * -hidden);
        };
        const Fractured laid = set.divides() ? parted() : met;
        const Fractured split = with<&Fractured::unseen>(laid, fold(set.generations(), laid.unseen, crowded));

        // --- [BLOWS]

        const auto struck = [&]() __attribute__((always_inline)) {
            const Crack_place star = cracks.star.at(frame.seed, with<&Surface_location::point>(stock, frame.axes * (frame.at - frame.aside)));
            const auto run = [&](const Fractured held, const Dual<2> away, const Dual<2> left, const float room, const float extent, const float side, const uint name) __attribute__((always_inline)) {
                return by_reference([&]() __attribute__((always_inline)) {
                    const auto entered = [&]() __attribute__((always_inline)) {
                        const Fracture_frame::Approach near{
                            .ending = reciprocal * left.slope * frame.axes,
                            .breadth = 0.5F * room,
                            .limit = 0.25F * room,
                            .span = room,
                            .extent = extent,
                            .closing = left.value,
                            .slide = 0.5F * room,
                            .open = 1.0F,
                            .name = name
                        };
                        const float3 across = side * (reciprocal * away.slope * frame.axes);
                        return held.joined(opened(cracks, frame, frame.approached(Fracture_frame::Route::straight(side), side * away.value, across, near), 0.0F, held), 0.0F);
                    };
                    return left.value > 0.0F && metal::isfinite(away.value) ? entered() : held;
                });
            };
            const auto radial = [&](const Fractured held, const Radial_crack crack, const Dual<2> away, const float side)
                                    __attribute__((always_inline)) { return crack.open(star.radius.value) ? run(held, away, crack.left(star.radius), star.breadth.x, 1.0F, side, crack.key) : held; };
            const auto ring = [&](const Fractured held, const Dual<2> away, const float side) __attribute__((always_inline)) {
                return run(held, away, 1.0F, star.breadth.y, metal::min(star.breadth.x / (cracks.star.length > 0.0F ? cracks.star.length : cracks.star.reach), 1.0F), side, star.sector.star);
            };
            const Fractured shattered = ring(ring(radial(radial(split, star.sector.low, star.low, 1.0F), star.sector.high, star.high, -1.0F), star.inner, 1.0F), star.outer, -1.0F);
            const auto sharded = [&]() __attribute__((always_inline)) {
                const Shard own = cracks.star.shard(frame.seed, star.address);
                const float3 center(own.middle, stock.point.z);
                const float wide = metal::sqrt(metal::abs(metal::determinant(own.sides)));
                const Dual<2> free = star.free * frequency_clamp(safe_div(frame.blur, wide, 1.0F));
                const Surface_piece shard = Fracture_frame::Piece::shard(stock, star.shard, own.middle, own.sides, shattered.nearest);
                const auto moved = [&]() __attribute__((always_inline)) { return spun(shattered, center, star.shard, free.value); };
                const Dual<2> rise = settles ? rested(star.shard, center, wide, 1.0F, metal::float3x3(1.0F)) * free : Dual<2>();
                return with<&Fractured::shape, &Fractured::piece, &Fractured::settled>(cracks.motion.rotation > 0.0F ? moved() : shattered, shard, star.shard, split.settled + rise);
            };
            return star.parts() ? sharded() : shattered;
        };
        return Struck && cracks.star.radials > 0U && cracks.star.active() ? struck() : split;
    });
}

// --- [FILLING]

[[gnu::noinline]] static inline auto slotted(const material_fractures& set, const Fractured& found, const Dual<2>& blur, const Dual<2>& scale) -> Fractured::Slot {
    constexpr float drawn = 2.0F;
    const material_fracture_network& network = set.network;
    const auto seated = [&](const float exposed, const float deep) { return deep < INFINITY ? metal::powr(metal::saturate(1.0F - exposed / deep), network.closing) : 1.0F; };
    const auto lit = [](const float width, const float deep) {
        const float floor = metal::min(deep, drawn * width);
        return deep < INFINITY ? metal::sqrt(safe_div(width * width + 4.0F * floor * floor, width * width + 4.0F * deep * deep, 1.0F)) : 0.0F;
    };
    const auto cut = [&] {
        const float width = 2.0F * found.opening.value;
        const float top = set.filling.emptied(found.deep, network.closing);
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
        return Fractured::Slot{found.presence * level, 1.0F - found.presence.value * cover.value * (1.0F - lit(width, top)), seated(exposed, found.deep)};
    };
    const auto unresolved = [&](const Fractured::Slot seen) {
        const float extent = network.youngest();
        const float width = network.aperture * scale.value * metal::powr(extent, network.scaling);
        const float deep = network.bottom(extent);
        const float top = set.filling.emptied(deep, network.closing);
        return Fractured::Slot{
            mix(seen.depth, metal::min(top, drawn * width), found.unseen), seen.light * (1.0F - found.unseen.value * (1.0F - lit(width, top))), seen.seat, seated(metal::max(top, found.worn), deep)
        };
    };
    const Fractured::Slot seen = found.presence.value * found.opening.value > 0.0F ? cut() : Fractured::Slot{};
    return found.unseen.value > 0.0F ? unresolved(seen) : seen;
}

[[gnu::always_inline]] static inline auto filled(const material_fractures& set, const Fractured& found, const Dual<2> scale = 1.0F) -> Filled {
    return by_reference<true>([&]() __attribute__((always_inline)) -> Filled {
        constexpr uint laminae = 5U;
        constexpr uint splinters = 20U;
        constexpr float thinning = 1.0F / 24.0F;
        constexpr float grouping = 4.0F;
        const material_fracture_filling& filling = set.filling;
        const material_constituent mineral = filling.body.stated() ? filling.body : filling.core.stated() ? filling.core : filling.margin;
        const material_constituent residual = filling.margin.stated() ? filling.margin : mineral;
        const material_constituent interior = filling.core.stated() ? filling.core : mineral;
        const Dual<2> blur = found.stock.pixel();
        const Dual<2> split = filling.feathered_share() * found.opening;
        const Dual<2> bare = found.presence.value > 0.0F ? shape_coverage((found.edge + found.opening) * found.side) * filling.asymmetry : 0.0F;
        const Dual<2> batter = filling.batter * (1.0F - filling.asymmetry + bare);
        const Dual<2> residue = 0.5F * (1.0F - bare) * (1.0F - found.gap) * min(found.presence * filling.margin_width * uneven(found.gathering, filling.margin_spread), filling.widest_margin());
        const float reach_of_wall = metal::sqrt(metal::length_squared(found.edge.slope) + 12.0F * (found.edge.variance + found.opening.variance));
        const bool near = found.presence.value > 0.0F && found.edge.value < residue.value + split.value + metal::max(blur.value, reach_of_wall);
        const float reach = filling.clarity > 0.0F && found.edge.value > 0.0F ? filling.clarity * metal::dot(found.normal, found.stock.normal()) : 0.0F;
        const auto visible = [&]() __attribute__((always_inline)) {
            const Dual<2> fraction = found.opening.value >= blur.value ? 1.0F : found.opening / blur;
            return 0.5F * found.presence * fraction * exp(found.edge * (1.0F / reach));
        };
        const Dual<2> shown = reach < -FLT_MIN ? visible() : 0.0F;
        const auto fading = [&] {
            const Dual<2> left = saturate(1.0F - max(found.edge, 0.0F) / filling.fade);
            return left * left * bare * (found.presence * (1.0F - found.gap));
        };
        const float way = found.side.value * (found.edge.value + found.opening.value) > filling.meeting * found.opening.value ? 1.0F : -1.0F;
        const Dual<2> grown = way * found.side.value < 0.0F ? -(found.edge + 2.0F * found.opening) : found.edge;
        const Dual<2> beyond = max(bare.value > 0.0F && filling.fade > 0.0F && found.edge.value < filling.fade ? fading() : 0.0F, shown);
        const auto laminated = [&]() __attribute__((always_inline)) {
            constexpr float contrast = 0.56F;
            const float drawn_out = thinning / filling.band;
            const auto along = found.stock.coordinates() * drawn_out;
            const auto side = [&](const int axis) { return float3(0.0F, found.stock.tile()[axis] * drawn_out); };
            const auto at = Surface_location::of(Dual_vector<3, 2>{{{grown * (1.0F / filling.band), along[0], along[1]}}}, 1.0F, {{side(0), side(1)}});
            return Dual_vector<3, 2>::made(
                [&](const int lane) { return rough<5U>(at, patch_wavelength * grouping, brownian, branch(branch(set.network.seed ^ found.name, laminae), uint(lane))) * contrast; });
        };
        const bool banded = filling.band > 0.0F && (filling.banding > 0.0F || filling.feathering > 0.0F || filling.core_share > 0.0F);
        const auto layered = banded && (near || beyond.value > least_share) ? laminated() : Dual_vector<3, 2>{};
        const Dual<2> frayed = split * min(max(layered[0], -1.0F), 1.0F);
        const Fractured torn = with<&Fractured::edge>(found, found.edge + frayed);
        const Fractured::Slot slot = filling.open > 0.0F || found.worn * set.network.closing > 0.0F ? slotted(set, found, blur, scale) : Fractured::Slot{};
        const Dual<2> seat = slot.seat * found.opening;
        const auto cored = [&]() __attribute__((always_inline)) {
            const Dual<2> depth = found.opening.value > FLT_MIN ? saturate((grown + frayed) / (found.opening * metal::min(way * filling.meeting - 1.0F, -FLT_EPSILON))) : 0.0F;
            const Dual<2> granular = safe_div(filling.bead, max(filling.bead, found.opening));
            return saturate(filling.core_share + depth - 1.0F + layered[1] + granular * (filling.beading - 2.0F * found.gap));
        };
        const Dual<2> core = filling.core_share > 0.0F ? cored() : 0.0F;
        const auto seam = [&] { return max(torn.within(seat + residue) - torn.within(max(seat - residue, 0.0F)), 0.0F); };
        const Dual<2> drawn_share = max(near ? torn.within((1.0F - 0.5F * batter) * seat, batter * seat) : 0.0F, beyond);
        const Dual<2> share = Fractured::contact_share(mix(drawn_share, slot.fine, found.unseen));
        const Dual<2> margin = near && residue.value > 0.0F && residual.stated() ? Fractured::contact_share(seam()) : 0.0F;
        const Dual<2> lift = found.lift(set.motion, scale);
        const Dual<2> band = saturate(filling.banding * layered[2]);
        const material_constituent body = share.value > 0.0F ? mixed(mixed(mineral, residual, band.value), interior, core.value) : mineral;
        const float edged = filling.margin.stated() ? filling.margin_rise : filling.rise;
        const Dual<2> crest = mix(mix(filling.rise, edged, band), filling.core.stated() ? filling.core_rise : filling.rise, core);
        const Dual<2> face = found.presence.value > 0.0F ? found.presence * shape_coverage(-found.edge) : Dual<2>();
        const Chipped chip = set.chips.lost(-found.edge, face, found.stock, branch(set.network.seed, splinters));
        const Dual<2> rise = share * crest + margin * edged + lift + (1.0F - share) * (found.settled * scale);
        return {
            body,
            residual,
            filling.opacity * float(mineral.stated()),
            share,
            margin,
            rise,
            crest,
            edged,
            metal::mix(float3(1.0F), float3(filling.alteration), metal::saturate(filling.alteration_strength * found.altered * uneven(found.gathering, filling.alteration_spread).value)),
            slot.light,
            chip.share.value,
            slot.depth + chip.loss,
            1.0F - (1.0F - chip.share.value) * (1.0F - metal::mix(found.presence.value * found.within(found.opening).value, 1.0F, found.unseen.value))
        };
    });
}

[[gnu::always_inline]] static inline auto mineralized(const Surface_state& host, const Filled& vein, const uint2 kinds = uint2(1U, 2U)) -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        const auto walls = metal::any(vein.kept != 1.0F) ? recolored(host.surface, host.surface.base.rgb * vein.kept) : host.surface;
        const auto altered = host.with<&Surface_state::surface>(walls);
        const auto grown = [&](const material_constituent& mineral)
                               __attribute__((always_inline)) { return mineral.filling(dielectric_surface(float3(1.0F), mineral.roughness), host.surface.thickness); };
        const auto laid = [&]() __attribute__((always_inline)) {
            const auto body = with<&shading_surface_properties::roughness>(phase_mixed(walls, grown(vein.body), vein.opacity), vein.body.roughness);
            return altered.replaced(body, vein.share, kinds.x).replaced(grown(vein.residue), vein.margin, kinds.y);
        };
        return (vein.body.stated() ? laid() : altered)
            .with<&Surface_state::local_visibility, &Surface_state::wear>(host.local_visibility * vein.light, metal::max(host.wear, vein.worn))
            .raised(vein.rise - vein.taken);
    });
}

[[gnu::always_inline]] static inline auto parted_by(const material_fractures& set, const Surface_pieces pieces, const Fractured& found, const float reach = INFINITY) -> Surface_pieces {
    const float depth = metal::min(reach, set.standing());
    const auto apart = [&]() __attribute__((always_inline)) {
        const Surface_pieces cracked = pieces.cracked(with<&Surface_wall::depth>(found.nearest, metal::min(depth, found.nearest.depth)));
        return found.shape.key != 0U ? cracked.parted(with<&Surface_piece::depth>(found.shape, metal::isfinite(depth) ? depth : 0.0F)) : cracked;
    };
    return depth > 0.0F ? apart() : pieces;
}

[[gnu::always_inline]] inline auto material_fractures::parted(const Surface_state& held, const Fractured& found) const -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        const auto reciprocal = reciprocal_steps(held.stock);
        const auto followed = [&](const float3 step) {
            const float2 steps = step * reciprocal;
            return held.site.dx * steps.x + held.site.dy * steps.y;
        };
        const Surface_location moved = with<&Surface_location::point, &Surface_location::dx, &Surface_location::dy>(
            held.site, held.site.point + followed(found.stock.point - held.stock.point), followed(found.stock.dx), followed(found.stock.dy));
        return held.with<&Surface_state::site, &Surface_state::stock, &Surface_state::pieces>(moved, found.stock, parted_by(*this, held.pieces, found));
    });
}

[[gnu::always_inline]] inline auto material_fractures::sealed(const Surface_state& body, const Surface_state& before, const Filled& vein) const -> Surface_state {
    return mineralized(body, vein).with<&Surface_state::site, &Surface_state::stock>(before.site, before.stock);
}

[[gnu::always_inline]] inline auto material_fractures::lost(const Surface_state held) const -> Surface_loss {
    const Fractured crack = fractures<true>(*this, Fracture_ground::on(held, held.unit, held.surroundings.worn.value));
    return filled(*this, crack).loss(crack.stock);
}

[[gnu::always_inline]] inline auto material_fractures::finished(const Surface_state& held, const Surface_state& found, const Fractured& crack, const Dual<2> scale, const Local_loss& taken) const
    -> Surface_state {
    const Filled whole = with<&Filled::taken>(filled(*this, crack, scale), Dual<2>());
    return sealed(held, found, taken.whole_texel() ? whole : whole.seen(taken)).with<&Surface_state::pieces>(parted_by(*this, held.pieces, crack));
}

template <>
inline constexpr constant bool separate_formation<material_fractures> = false;

[[gnu::always_inline]] inline auto material_fractures::operator()(const Surface_state held, const Surface_state found, const Local_loss taken) const -> Surface_state {
    return finished(held, found, fractures<true>(*this, Fracture_ground::on(found, found.unit, held.surroundings.worn.value)), 1.0F, taken);
}

struct Dried_layer {
    material_fracture_motion motion MEANING("Curl of its pieces at this thickness"){};
    Fractured crack;
    Filled seam MEANING("What lies in that crack and what broke off its lips, its curl left out");
    Surface_pieces plates MEANING("Pieces its cracks left");
    Dual<2> shrunk MEANING("Share of its loss it has reached");
    Dual<2> worn MEANING("Meters later events take below its top");
    bool cracked;

    MEANING("A coat of that mean thickness once it dried over its ground, and how much thicker it lies here") [[gnu::always_inline]] static auto of(
        const material_shrinkage& cracks, const Surface_state& ground, const Surface_location place, const float thickness, const Dual<2> taken, const Dual<2> thicker = 1.0F) -> Dried_layer {
        return by_reference([&]() __attribute__((always_inline)) -> Dried_layer {
            const Dual<2> reached = cracks.active(thickness) ? cracks.reached(ground) : Dual<2>();
            const Dual<2> opening = reached * thicker;
            const float reach = cracks.depth > 0.0F ? metal::min(cracks.depth, thickness) : thickness;
            const auto parted = [&]() __attribute__((always_inline)) -> Dried_layer {
                const material_fractures drawn = cracks.cracks(thickness);
                const auto scaled = with<&material_fractures::network>(drawn, with<&material_fracture_network::depth>(drawn.network, reach));
                const auto flat = with<&material_fractures::motion>(scaled, with<&material_fracture_motion::curl>(scaled.motion, 0.0F));
                const auto met = with<&Fracture_ground::worn, &Fracture_ground::sparser>(Fracture_ground(ground, place), taken.value, log(thicker) * (cracks.growth / M_LN2_F));
                const Fractured found = cracks.split(scaled, met, opening);
                const bool open = metal::isfinite(found.edge.value) || found.unseen.value > 0.0F;
                return {
                    scaled.motion,
                    found,
                    open ? filled(flat, found, reached) : Filled{.kept = 1.0F, .light = 1.0F},
                    open ? parted_by(scaled, ground.pieces, found, reach) : ground.pieces,
                    reached,
                    taken,
                    open
                };
            };
            return opening.value > 0.0F
                       ? parted()
                       : Dried_layer{.crack = {.edge = INFINITY, .stock = place}, .seam = {.kept = 1.0F, .light = 1.0F}, .plates = ground.pieces, .shrunk = 0.0F, .worn = taken, .cracked = false};
        });
    }

    MEANING("What is left of it where it stands that high and holds that well, a loss of another layer joined to its own") [[gnu::always_inline]] auto left(const material_detachment& loss,
        const material_blisters& blisters,
        const Surface_state& ground,
        const Dual<2> height,
        const Layer_hold& hold,
        const Layer_loss& torn,
        const Dual<2> rim,
        const uint seed) const -> Layer_remains {
        return by_reference<true>([&]() __attribute__((always_inline)) -> Layer_remains {
            const auto failed = [&]() __attribute__((always_inline)) { return loss.lost(ground.with<&Surface_state::stock, &Surface_state::pieces>(crack.stock, plates), hold); };
            const Layer_loss own = (loss.active() ? failed() : Layer_loss{}).joined(blisters(ground, crack.stock, seed));
            const Layer_loss gone = own.joined(torn);
            const Dual<2> crazed = loss.crazed(gone);
            return {own, gone, crazed, loss.profile(gone, height, rim) - worn - seam.taken * crazed};
        });
    }

    MEANING("Meters it stands off its ground beside a broken edge and a crack") auto lifted(const thread Layer_remains& remains, const Dual<2> limit = INFINITY) const -> Dual<2> {
        return remains.gone.lift + min(max(crack.curled(motion, remains.gone.beside(motion.curl_reach)), crack.lift(motion, remains.crazed * shrunk)), limit);
    }

    MEANING("What of the seam shows where that share of the layer stands, its depth already taken off the height") [[gnu::always_inline]] auto shown(const Dual<2> present) const -> Filled {
        return with<&Filled::share, &Filled::margin, &Filled::rise, &Filled::kept, &Filled::light, &Filled::worn, &Filled::taken>(seam,
            seam.share * present,
            seam.margin * present,
            seam.rise * present,
            metal::mix(float3(1.0F), seam.kept, present.value),
            metal::mix(1.0F, seam.light, present.value),
            seam.worn * present.value,
            Dual<2>());
    }
};

// --- [SHRINKAGE]

[[gnu::always_inline]] inline auto material_shrinkage::cracks(const float layer, const uint piece) const -> material_fractures {
    return by_reference([&]() __attribute__((always_inline)) -> material_fractures {
        constexpr float bending = 0.75F;
        constexpr float stated = 0.01F;
        const float mature = safe_div(cycles, cycles + ripening);
        const float plate = metal::mix(metal::max(spacing * metal::powr(layer / stated, growth), closest * layer), closest * layer, mature);
        const float drawn = pattern.network.finest > 0.0F ? pattern.network.finest : metal::min(pattern.network.spacing, pattern.network.length);
        const material_fracture_network scaled = pattern.network.spaced(plate / drawn);
        const float lifted = metal::min(loosened * layer, 0.5F * plate);
        const auto network = with<&material_fracture_network::depth, &material_fracture_network::aperture, &material_fracture_network::maturity, &material_fracture_network::seed>(
            scaled, layer, loss * metal::min(scaled.spacing, scaled.length), metal::mix(scaled.maturity, 1.0F, mature), piece != 0U ? branch(scaled.seed, piece) : scaled.seed);
        const auto motion = with<&material_fracture_motion::curl, &material_fracture_motion::curl_reach>(pattern.motion, bending * loss * curl * lifted * lifted / layer, lifted);
        return with<&material_fractures::network, &material_fractures::motion>(pattern, network, motion);
    });
}

[[gnu::always_inline]] inline auto material_shrinkage::split(const thread material_fractures& set, const thread Fracture_ground& ground, const Dual<2>& reached, const float beyond) const
    -> Fractured {
    return by_reference([&]() __attribute__((always_inline)) -> Fractured {
        enum Stream : uint { seam = 16U, curling = 17U };

        constexpr float fraying = 0.5F;
        const Fractured found = fractures(set, ground, reached, beyond);
        const float plate = metal::min(set.network.spacing, set.network.length);
        const auto drawn_back = [&]() __attribute__((always_inline)) {
            const uint own = branch(set.network.seed, seam);
            const auto weakness = [&] { return rough<2U>(ground.stock, float3(plate), brownian, own); };
            const Dual<2> open = seams < 1.0F ? Fractured::contact_share(saturate(0.5F + (weakness() + normal_quantile(seams)) * (1.0F / fraying))) : Dual<2>(1.0F);
            const Dual<2> opening = open * reached * (0.5F * set.network.aperture);
            const Dual<2> edge = abs(ground.edge) - opening;
            const float altered = open.value * metal::exp(-safe_div(metal::max(edge.value, 0.0F), set.filling.alteration_reach, INFINITY));
            const Fractured wall = with<&Fractured::edge, &Fractured::opening, &Fractured::presence, &Fractured::altered, &Fractured::name, &Fractured::side, &Fractured::deep>(
                found, edge, opening, open, altered, own, 1.0F, set.network.depth);
            return wall.joined(found, set.network.rounding * plate);
        };
        const Fractured whole = seams > 0.0F && metal::abs(ground.edge.value) < plate ? drawn_back() : found;
        return curl_spread * curl_patch > 0.0F ? with<&Fractured::bend>(whole, uneven(ground.stock, curl_patch, curl_spread, branch(set.network.seed, curling))) : whole;
    });
}

[[gnu::always_inline]] static inline auto bordered(const thread material_fractures& set, const thread Fractured& found, const Surface_state& plates, const Dual<2> dried) -> Surface_state {
    const Surface_state cut = set.standing() > 0.0F && found.presence.value > 0.5F ? plates.with<&Surface_state::edge>(max(plates.edge, -found.edge)) : plates;
    const auto turned = [&]() __attribute__((always_inline)) {
        const material_fracture_motion motion = set.motion;
        const Dual<2> radius = found.bend * (0.5F * motion.curl_reach * motion.curl_reach / motion.curl);
        const Sheet_roll strip = Sheet_roll::arc(found.edge, max(radius, 0.5F * set.network.depth), motion.curl_reach * sqrt(dried));
        const auto reverse = set.filling.body.stated() ? set.filling.body.surface(plates.surface) : plates.surface;
        return strip.over(cut.raised(-found.lift(motion, dried)), reverse, set.network.depth, shape_coverage(-found.edge) * found.presence);
    };
    return set.motion.curl > 0.0F && found.presence.value > 0.0F && metal::isfinite(found.edge.value) ? turned() : cut;
}

[[gnu::always_inline]] inline auto material_shrinkage::broken(const Surface_state& held, const Dual<2>& pressed) const -> Surface_state {
    const Surface_piece plate = held.pieces.finest();
    const float layer = plate.key != 0U && metal::isfinite(plate.depth) ? plate.depth : depth;
    const Dual<2> brittle = reached(held, pressed);
    const auto plated = [&]() __attribute__((always_inline)) -> Surface_state {
        const material_fractures set = cracks(layer);
        const Fractured crack = split(set, held, brittle);
        const auto face = mineralized(held, filled(set, crack, brittle)).with<&Surface_state::pieces>(parted_by(set, held.pieces, crack));
        return bordered(set, crack, face, brittle);
    };
    return brittle.value > 0.0F && active(layer) ? by_reference<true>(plated) : held;
}

[[gnu::always_inline]] inline auto material_shrinkage::lost(const Surface_state held) const -> Surface_loss {
    const Dual<2> share = reached(held);
    const auto opened = [&]() __attribute__((always_inline)) {
        const material_fractures set = cracks(depth);
        const Fractured crack = split(set, Fracture_ground::on(held, {.own = held.unit.own}, held.surroundings.worn.value), share);
        return filled(set, crack, share).loss(crack.stock);
    };
    return share.value > 0.0F && active(depth) ? opened() : Surface_loss{Dual<2>(), 1.0F, held.site};
}

template <>
inline constexpr constant bool separate_formation<material_shrinkage> = false;

[[gnu::always_inline]] inline auto material_shrinkage::operator()(const Surface_state held, const Surface_state found, const Local_loss taken) const -> Surface_state {
    const Dual<2> share = reached(found);
    const auto plated = [&]() __attribute__((always_inline)) {
        const material_fractures set = cracks(depth);
        const Fractured crack = split(set, Fracture_ground::on(found, {.own = found.unit.own}, held.surroundings.worn.value), share);
        return bordered(set, crack, set.finished(held, found, crack, share, taken), share);
    };
    return share.value > 0.0F && active(depth) ? plated() : held;
}

#endif
