#pragma once

#include "attitude.h"
#include "chipping.h"
#include "constituents.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/fields/star_crack.h"
#include "graphics/shading/primitives.h"
#include "roughness.h"

// --- [VALUES]
// --------------------------------------------------------------------------

enum {
  material_fracture_divisions = 24,
  material_fracture_sheets = 6,
  material_fracture_branches = 4
};

#ifdef __METAL_VERSION__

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

constexpr constant uint sheet_layers = 6U;
constexpr constant float uniform_half_width = 1.7320508F;
constexpr constant float uniform_box = 12.0F;
#endif

// --- [TYPES]
// ---------------------------------------------------------------------------

typedef struct SUBJECT(pattern) material_fracture_filling {
  material_constituent body MEANING("Mineral that filled the opening");
  material_constituent core MEANING(
      "Mineral that filled what was left, the first one where it states none");
  material_constituent margin MEANING(
      "Residue along the walls, of the mineral itself where it states none");
  packed_float3
      alteration TINT("Color of an altered wall over its own, below 1 where it "
                      "darkened and above 1 where it bleached");
  float alteration_strength
      PARAMETER(parameter_unit_one, 0.0F, 100.0F,
                "Share of the wall it reaches at the filling, over 1 where it "
                "stays whole some way in, so small pieces change right through")
          USUAL(0.0F, 1.0F);
  float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F,
                          "Share of the host color a filling hides, 0 leaving "
                          "a healed line the polish alone shows");
  float core_share
      PARAMETER(parameter_unit_one, 0.0F, 1.0F,
                "Share of the opening filled last by the core, 0 for no core");
  float band PARAMETER(parameter_unit_meter, 0.0F, 0.1F,
                       "Thickness of one band parallel to the walls, 0 for an "
                       "even filling without feathering") USUAL(0.0005F, 0.01F);
  float banding PARAMETER(
      parameter_unit_one, 0.0F, 4.0F,
      "Contrast of the residue bands within the body of a banded filling");
  float margin_width PARAMETER(parameter_unit_meter, 0.0F, 0.02F,
                               "Mean thickness of the residue");
  float margin_spread PARAMETER(
      parameter_unit_one, 0.0F, 4.0F,
      "Standard deviation of the logarithm of that thickness along a wall");
  float alteration_reach PARAMETER(parameter_unit_meter, 0.0F, 1.0F,
                                   "Distance alteration enters the walls");
  float alteration_spread PARAMETER(
      parameter_unit_one, 0.0F, 4.0F,
      "Standard deviation of the logarithm of its strength along a wall");
  float alteration_scaling PARAMETER(
      parameter_unit_one, 0.0F, 4.0F,
      "Exponent of its reach and strength against the opening of a generation "
      "over that of the oldest, 0 for walls altered alike") USUAL(0.0F, 1.5F);
  float open PARAMETER(parameter_unit_one, 0.0F, 1.0F,
                       "Share of the section left empty above the filling, 0 "
                       "filled to the face and 1 an open crack");
  float clarity PARAMETER(parameter_unit_meter, 0.0F, 0.02F,
                          "Depth below the surface at which a filling still "
                          "shows through its host");
  float batter PARAMETER(parameter_unit_one, 0.0F, 1.0F,
                         "Share of the opening its sloping walls take");
  float feathering PARAMETER(parameter_unit_one, 0.0F, 2.0F,
                             "Share of the opening over which the bands split "
                             "around slivers of the host");
  float asymmetry
      PARAMETER(parameter_unit_one, 0.0F, 1.0F,
                "Difference between the walls, at 1 one of them crisp with all "
                "the residue and the other bare and fading, the crisp one "
                "facing the way the set is turned") USUAL(0.5F, 1.0F);
  float fade PARAMETER(parameter_unit_meter, 0.0F, 0.2F,
                       "Distance an asymmetric filling fades into the host "
                       "beyond its bare wall, 0 for none")
      USUAL(0.003F, 0.025F);
  float bead PARAMETER(parameter_unit_meter, 0.0F, 0.2F,
                       "Usual length of a bead along the fracture, or of a "
                       "grain across a wide one, 0 for no beads")
      USUAL(0.003F, 0.03F);
  float beading PARAMETER(parameter_unit_one, 0.0F, 1.0F,
                          "Share of opening, residue and core lost between "
                          "beads, hairlines breaking up at 1")
      USUAL(0.3F, 1.0F);
  float rise PARAMETER(parameter_unit_meter, -0.1F, 0.1F,
                       "Height the filling stands above its walls, below 0 "
                       "where it sank or wore away") USUAL(-0.005F, 0.002F);
  float core_rise PARAMETER(parameter_unit_meter, -0.1F, 0.1F,
                            "Height the core stands above them")
      USUAL(-0.005F, 0.002F);
  float margin_rise PARAMETER(parameter_unit_meter, -0.1F, 0.1F,
                              "Height the residue stands above them")
      USUAL(-0.002F, 0.001F);
#ifdef __METAL_VERSION__
  auto healed() const -> bool {
    return body.stated() && rise >= 0.0F && open <= 0.0F;
  }

  auto bead_width() const -> float { return bead / 8.0F; }

  auto feathered_share() const -> float {
    return band > 0.0F ? feathering : 0.0F;
  }
#endif
} material_fracture_filling;

typedef struct SUBJECT(pattern) material_fracture_network {
  material_roughness walls MEANING("Departure of a wall from its plane");
  float
      spacing PARAMETER(parameter_unit_meter, 0.0F, 100.0F,
                        "Distance between the oldest fractures across the set")
          USUAL(0.01F, 2.0F);
  float length PARAMETER(
      parameter_unit_meter, 0.0F, 100.0F,
      "Length of the oldest fractures, or of a fragment along the set")
      USUAL(0.01F, 4.0F);
  float depth PARAMETER(parameter_unit_meter, 0.0F, 100.0F,
                        "Their depth into the body, 0 for a surface alone")
      USUAL(0.01F, 4.0F);
  float closing PARAMETER(
      parameter_unit_one, 0.0F, 4.0F,
      "Exponent of the opening toward that depth, 0.5 for cracks held open by "
      "tension and 1 for a wedge, 0 for parallel walls anywhere in the body")
      USUAL(0.4F, 1.0F);
  material_attitude attitude MEANING("Direction of the set");
  float turn
      PARAMETER(parameter_unit_radian, 0.0F, 1.5F,
                "Spread of orientation about the set, sheets close together "
                "turning no farther than the distance between them allows");
  float spread PARAMETER(parameter_unit_one, 0.0F, 1.0F,
                         "Variation of spacing");
  float bend PARAMETER(parameter_unit_one, 0.0F, 1.0F,
                       "Bow of a fracture over its length");
  float share PARAMETER(parameter_unit_one, 0.0F, 1.0F,
                        "Share of the fractures that opened");
  float aperture PARAMETER(parameter_unit_meter, 0.0F, 0.5F,
                           "Mean opening of the oldest fractures");
  float aperture_spread
      PARAMETER(parameter_unit_one, 0.0F, 3.0F,
                "Standard deviation of the logarithm of openings before the "
                "available space limits them");
  float scaling PARAMETER(parameter_unit_one, 0.0F, 2.0F,
                          "Exponent of opening against length, 0.5 for cracks "
                          "held at their ends and 1 for free ones");
  float bias PARAMETER(parameter_unit_one, 0.0F, 1.0F,
                       "Loss of opening in fractures lying across the set");
  float zone PARAMETER(
      parameter_unit_meter, 0.0F, 10.0F,
      "Distance between zones of intense fracture, 0 for an even body")
      USUAL(0.1F, 2.0F);
  float zoning
      PARAMETER(parameter_unit_one, 0.0F, 4.0F,
                "Contrast between those zones and the body between them");
  float finest PARAMETER(parameter_unit_meter, 0.0F, 100.0F,
                         "Distance between the youngest fractures, each ending "
                         "on an older one, 0 for a set that parts nothing")
      USUAL(0.002F, 1.0F);
  float division PARAMETER(parameter_unit_one, 0.0F, 1.0F,
                           "Share of the pieces that part again after each cut "
                           "until the finest are reached");
  float maturity PARAMETER(
      parameter_unit_one, 0.0F, 1.0F,
      "Square junctions between the oldest pieces at 0, three walls at even "
      "angles at 1, as drying and cooling many times over leaves");
  float rounding PARAMETER(parameter_unit_one, 0.0F, 0.5F,
                           "Radius of worn fragment corners over fragment "
                           "size, which leaves pockets at junctions");
  uint32_t sheets PARAMETER(
      parameter_unit_one, 0, material_fracture_sheets,
      "Generations of fractures that end inside the body and cross each other");
  float ratio PARAMETER(
      parameter_unit_one, 0.0F, 0.9F,
      "Size of each generation of sheets over the one before, their lengths "
      "filling the span between, 0 for sheets of one length") USUAL(0.4F, 0.7F);
  float taper PARAMETER(
      parameter_unit_one, 0.0F, 4.0F,
      "Exponent of closing toward an end or a fracture that stayed shut, 0.5 "
      "for an elastic crack, 0 for a blunt end") USUAL(0.3F, 1.0F);
  float flare PARAMETER(parameter_unit_one, -1.0F, 1.0F,
                        "Opening a sheet gains toward one end and loses toward "
                        "the other, over that of its middle, 0 for ends alike");
  float ligament
      PARAMETER(parameter_unit_one, 0.0F, 1.0F,
                "Share of its length a sheet has yet to run. A later stage "
                "with the same seed and less of it runs the same line on");
  float step PARAMETER(parameter_unit_meter, 0.0F, 1.0F,
                       "Sideways offset between segments of a sheet, which "
                       "thin out toward each other the farther apart they lie")
      USUAL(0.0F, 0.3F);
  float segment PARAMETER(parameter_unit_meter, 0.0F, 10.0F,
                          "Length of a segment, 0 for an unbroken sheet")
      USUAL(0.02F, 0.5F);
  uint32_t branches PARAMETER(parameter_unit_one, 0, material_fracture_branches,
                              "Branches of each sheet");
  float branch_angle PARAMETER(parameter_unit_radian, 0.0F, 1.2F,
                               "Angle a branch leaves its sheet at");
  float branch_length
      PARAMETER(parameter_unit_one, 0.0F, 1.0F,
                "Length of a branch over the length of its sheet");
  float arrest
      PARAMETER(parameter_unit_one, 0.0F, 1.0F,
                "Step aside at a wall that parted the body before, over half "
                "the spacing, 0 crossing it in line and 1 ending there");
  float curving PARAMETER(parameter_unit_one, 0.0F, 1.0F,
                          "Distance from an older fracture over which a "
                          "younger one curves to end on it squarely, over the "
                          "finest distance, 0 for one that runs in straight")
      USUAL(0.2F, 0.5F);
  float fringe PARAMETER(
      parameter_unit_meter, 0.0F, 100.0F,
      "Distance from the edges of its piece over which fractures that run "
      "along them die out by 2.72, 0 for fractures all over the body")
      USUAL(0.01F, 0.3F);
  float shortest PARAMETER(parameter_unit_one, 0.0F, 4.0F,
                           "Length at which a fracture opens, over the finest "
                           "distance, 0 for any length") USUAL(0.4F, 1.0F);
  float coarsening
      PARAMETER(parameter_unit_one, 0.0F, 6.0F,
                "Doublings of that length between the finest regions and the "
                "coarsest, where the youngest stayed shut") USUAL(0.0F, 2.0F);
  material_patches
      bands MEANING("Share of the body fractures gather in, 0 or 1 for "
                    "fractures all over, and the shape of those places, whose "
                    "direction is turned from that of the set");
  uint32_t seed SEED("Draw of the block");
#ifdef __METAL_VERSION__
  auto size() const -> float3 {
    return float3(spacing, length, closing > 0.0F ? 0.0F : depth);
  }

  auto bottom(const float extent) const -> float {
    return closing * depth > 0.0F ? depth * metal::min(extent, 1.0F) : INFINITY;
  }

  auto sized() const -> bool { return metal::min(spacing, length) > 0.0F; }

  auto active() const -> bool {
    return (sheets > 0U || finest > 0.0F) && sized();
  }

  auto divides() const -> bool { return finest > 0.0F && sized(); }

  auto banded() const -> bool {
    return bands.share > 0.0F && bands.share < 1.0F && bands.size > 0.0F;
  }

  auto halvings(const float share) const -> float {
    return divides()
               ? metal::log2(share * spacing * length / (finest * finest) *
                             (size().z > 0.0F ? depth / finest : 1.0F))
               : 0.0F;
  }

  auto breadth(const float share) const -> float {
    return metal::sqrt(
        spacing * length *
        metal::powr(share, size().z > 0.0F ? 2.0F / 3.0F : 1.0F));
  }

  auto bending() const -> float {
    return curving * (divides() ? finest : spacing);
  }

  auto spaced(const float scale) const -> material_fracture_network;
#endif
} material_fracture_network;

typedef struct SUBJECT(motion) material_fracture_motion {
  float slip PARAMETER(parameter_unit_one, 0.0F, 20.0F,
                       "Distance the sides slid over the opening");
  float
      offset PARAMETER(parameter_unit_meter, -10.0F, 10.0F,
                       "Distance the two sides of a sheet moved along each "
                       "other, falling to 0 at its ends, below 0 the other way")
          USUAL(0.0F, 0.02F);
  float rotation PARAMETER(parameter_unit_radian, 0.0F, 3.14F,
                           "Largest turn of the material carried by a divided "
                           "fragment about its center");
  float rise PARAMETER(parameter_unit_meter, 0.0F, 0.5F,
                       "Standard deviation of the height a loose piece came to "
                       "rest at, more for smaller pieces") USUAL(0.0F, 0.01F);
  float
      tilt PARAMETER(parameter_unit_radian, 0.0F, 0.8F,
                     "Standard deviation of its lean, more for smaller pieces")
          USUAL(0.0F, 0.1F);
  float curl PARAMETER(parameter_unit_meter, -0.05F, 0.05F,
                       "Lift of fragment edges, below 0 a lip that wore down");
  float curl_reach PARAMETER(
      parameter_unit_meter, 0.0F, 0.5F,
      "Distance from the edge over which a fragment lifts, 0 for none")
      USUAL(0.001F, 0.05F);
} material_fracture_motion;

typedef struct ROLE(finish, 1.0F) SUBJECT(pattern) material_fractures {
  material_fracture_network network;
  material_fracture_motion motion;
  material_fracture_filling filling;
  material_chipping chips MEANING("What broke off its lips");
  field_star_crack
      star MEANING("Cracks that ran out from a blow beside those of the set, "
                   "whose aperture, depth, walls and filling they share. Its "
                   "place lies on the wall");
  material_guide lift PARAMETER(
      parameter_unit_meter, -1.0F, 1.0F,
      "Height the ground pushed up under a loose piece, as over a root or an "
      "ice lens, read at its middle and leaning it with the slope there");
#ifdef __METAL_VERSION__
  auto loose() const -> bool {
    return network.divides() &&
           (motion.rise + motion.tilt > 0.0F || lift.stated());
  }

  auto wall() const -> float {
    return filling.open <= 0.0F     ? metal::max(-filling.rise, 0.0F)
           : network.closing > 0.0F ? network.depth
                                    : 0.0F;
  }

  auto parted(const Surface_state held, const struct Fractured &found) const
      -> Surface_state;

  auto sealed(const Surface_state body, const Surface_state before,
              const struct Filled vein) const -> Surface_state;

  auto finished(const Surface_state held, const Surface_state found,
                const struct Fractured &crack, const Dual<2> scale) const
      -> Surface_state;
#endif
  BREAK
} material_fractures;

#ifdef __METAL_VERSION__

struct Fracture_ground {
  Surface_location stock MEANING(
      "Place in what cracked, the raw block of a body or the finished wall");
  Surface_pieces pieces{};
  float worn MEANING("Meters later events take off at this place") = 0.0F;
  Dual<2> edge
      MEANING("Meters to the edge of the piece in view, negative inside it") =
          -INFINITY;
  Dual<2> gap MEANING(
      "Meters across the joint, and from inside a unit to the one beside it") =
      0.0F;
  Surface_unit unit MEANING(
      "Unit laid here and the one beside it, which a crack can go round"){};
  Dual<2>
      sparser MEANING("Doublings of the length at which a crack opens here, as "
                      "a film cracks farther apart where it lies thick") = 0.0F;

  Fracture_ground(const Surface_location at) : stock(at) {}

  Fracture_ground(const Surface_state &held)
      : Fracture_ground(held, held.stock) {}

  Fracture_ground(const Surface_state &held, const Surface_location at,
                  const Surface_unit laid = {})
      : stock(at), pieces(held.pieces), worn(held.surroundings.worn.value),
        edge(held.edge), gap(held.gap), unit(laid) {}

  static auto on(const Surface_state &held, const Surface_unit laid,
                 const float worn) -> Fracture_ground {
    const bool apart = held.unit.own.element != 0U && held.gap_depth != 0.0F;
    return with<&Fracture_ground::pieces, &Fracture_ground::worn>(
        Fracture_ground{held, held.site, laid},
        apart ? held.pieces.parted(held.unit.piece(held.edge)) : held.pieces,
        worn);
  }
};

struct Fracture_level {
  float distance MEANING("Meters from the middle of a fracture") = INFINITY;
  float3 pole MEANING("Direction away from it in the stock") = 0.0F;
  bool jointed MEANING("It runs in a joint here") = false;

  auto operator()(const Surface_location at) const -> Dual<2> {
    return with<&Dual<2>::value>(at.along(pole), distance);
  }

  auto standing(const Surface_location at) const -> Surface_wall {
    constexpr float flattest = 0x1p-6F;
    const float upright = metal::dot(pole, at.normal());
    const float across = metal::max(
        metal::sqrt(metal::max(1.0F - upright * upright, 0.0F)), flattest);
    return {(*this)(at).mapped(distance / across, 1.0F / across),
            metal::precise::atan2(-upright, across)};
  }

  auto stopping(const float open) const -> Fracture_level {
    const float shut = safe_div(1.0F, 1.0F - open);
    return open < 1.0F ? Fracture_level{distance * shut, pole * shut}
                       : Fracture_level{};
  }

  auto nearer(const Fracture_level other) const -> Fracture_level {
    return other.distance < distance ? other : *this;
  }
};

struct Fracture_unit {
  float3 place MEANING("Middle of a laid unit, in the axes of the set");
  float3 half_length;
  float3 half_height;
  float adhesion MEANING("Strength of the mortar around it over its own");

  auto split(const float offside, const float3 across) const -> bool {
    const float2 reach = metal::abs(float2(metal::dot(half_length, across),
                                           metal::dot(half_height, across)));
    const float run = 2.0F * metal::length(half_length) *
                      metal::length(half_height) /
                      metal::max3(reach.x, reach.y, FLT_MIN);
    return adhesion * (run + 2.0F * (reach.x + reach.y - metal::abs(offside))) >
           run;
  }
};

struct Fracture_route {
  float own MEANING("Side of the fracture the unit in view went to") = 1.0F;
  float side MEANING("Side this place is on") = 1.0F;
  bool seen MEANING("It runs in the joint or through the unit") = true;
  bool jointed MEANING("It runs in the joint here") = false;
  bool2 broken MEANING("Unit in view and the one beside it that it or an older "
                       "one cut, whose parts go on apart") = false;
  bool2 gone MEANING("Units an older one or this one left on its other side") =
      false;

  static auto straight(const float offside) -> Fracture_route {
    const float side = metal::copysign(1.0F, offside);
    return {side, side};
  }
};

struct Fracture_approach {
  Fracture_route route;
  Fracture_level wall;
  Fracture_level line MEANING("Course of the fracture itself, which its walls "
                              "leave where it goes round a unit");
  Fracture_level shut MEANING(
      "Nearest fracture that stayed shut, which this one closes toward");
  float3 ending MEANING("Change of its closing with the place") = 0.0F;
  float3 flaring MEANING("The same for its width") = 0.0F;
  float breadth MEANING("Meters of matter beside it that take up its opening") =
      0.0F;
  float limit MEANING(
      "Widest half opening the matter beside its middle leaves room for") =
      0.0F;
  float span MEANING("Meters it runs") = 0.0F;
  float extent MEANING("Size over that of the oldest") = 1.0F;
  float pinch
      MEANING("Meters over which it closes toward one that stayed shut") = 0.0F;
  float closing MEANING(
      "Share of the opening of its middle left at this place along it") = 1.0F;
  float width MEANING(
      "Opening here over that of its middle, from one end to the other") = 1.0F;
  float slide MEANING("Meters beside it over which the slide of its sides dies "
                      "out, 0 where they cannot slide") = 0.0F;
  Dual<2> open MEANING("Share of it that opened");
  uint name = 0U;
};

struct Fracture_course {
  float center MEANING("Where a fracture lies across the set");
  float climb MEANING("Change of that along it");
  float closing;
  float2 ending MEANING("Change of its closing along it and down");
  float width;
};

struct Piece {
  float3 center MEANING("Its middle, over the size of the oldest");
  metal::float3x3 spread MEANING("Variance of its breadth in the same measure");
  uint key MEANING("Draw of the cracks that part it again");
  float share MEANING("Its size over that of the oldest");
  bool whole MEANING("Nothing parts it again");
  uint identity MEANING(
      "Piece that came loose, which can hold several no open wall goes round");
  float3 middle;
  float size MEANING("Its size over that of the oldest");
  Fracture_level wall MEANING("Nearest open wall around it");

  auto joined() const -> bool { return identity != key; }

  [[gnu::always_inline]] static auto
  undivided(const float3 center, const metal::float3x3 spread, const uint key,
            const float share, const material_fracture_network &set) -> Piece {
    return {center, spread, key,   share, set.halvings(share) < 0.5F,
            key,    center, share, {}};
  }
};

struct Fracture_frame {
  float3 at;
  float3 aside;
  metal::float3x3 rate;
  metal::array<metal::float2x3, 3> bend;
  float unseen_slope;
  metal::float3x3 axes;
  Surface_location stock;
  Dual<2> texture;
  Dual<2> gathering;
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
  bool sheared
      MEANING("The sides of a sheet slid, which moves matter far beside it");
  Piece left MEANING("Piece an older set left here, its size 0 where this one "
                     "lays out its own");
  metal::array<Fracture_unit, 2>
      units MEANING("Unit in view and the one beside it");
  float detour MEANING("Meters a fracture can lie from the joint it runs in, 0 "
                       "where it goes round nothing");
  Dual<2> joint
      MEANING("Meters from the middle of the joint into the unit in view");
  Dual<2> stray MEANING("Meters a fracture keeps off that middle");
  float3 inward MEANING("Direction from the joint into the unit in view");
  metal::float2x2 sides
      MEANING("Of the tile, across the set and along it, 0 for an open one") =
          metal::float2x2(0.0F);
  metal::float3x3 stated MEANING(
      "Takes a place in a set the tile closed to one in the set as stated") =
      metal::float3x3(1.0F);
  Lattice_tiling tiling MEANING("Cells of the set the tile comes round on") = {
      metal::float2x2(1.0F), int2(0), 0};
  int columns MEANING(
      "Cells across the set after which one comes round in every row") = 0;
  Dual<2> least = 0.0F;
  Dual<2> gathered = 1.0F;

  template <typename Away>
  [[gnu::always_inline]] auto routed(const float offside, const float3 across,
                                     const Away away,
                                     const Fracture_route before = {}) const
      -> Fracture_route {
    const auto parted = [&]() -> Fracture_route {
      const float steep = safe_div(1.0F, metal::length(across));
      const float3 heading = across * steep;
      const float2 beside(away(units[0]), away(units[1]));
      const bool2 split =
          before.broken || bool2(units[0].split(beside.x * steep, heading),
                                 units[1].split(beside.y * steep, heading));
      const float2 went = metal::copysign(
          float2(1.0F), metal::select(beside, float2(offside), split));
      const float2 sides = metal::select(went, went.yx, before.gone);
      const bool through = before.gone.x ? split.y : split.x;
      const float level = joint.value * sides.x - stray.value;
      const bool jointed =
          sides.x != sides.y &&
          (!through || metal::abs(level) < metal::abs(offside) * steep);
      const float side = jointed ? metal::copysign(1.0F, level) : sides.x;
      return {sides.x, side,  through || jointed,
              jointed, split, before.gone || (!split && went != side)};
    };
    return detour > 0.0F ? parted() : Fracture_route::straight(offside);
  }

  [[gnu::always_inline]] auto
  approached(const Fracture_route route, const float offside,
             const float3 gradient, const Fracture_approach near) const
      -> Fracture_approach {
    const float3 climb = route.side * gradient * rate;
    const float scale = safe_div(1.0F, metal::length(climb));
    const Fracture_level line{metal::max(route.side * offside, 0.0F) * scale,
                              climb * scale};
    const Fracture_level wall =
        route.jointed ? Fracture_level{in_joint(route).value,
                                       inward * (route.own * route.side), true}
        : route.seen  ? line
                      : Fracture_level{};
    return with<&Fracture_approach::route, &Fracture_approach::wall,
                &Fracture_approach::line, &Fracture_approach::ending,
                &Fracture_approach::flaring>(
        near, route, wall, line, near.ending * rate, near.flaring * rate);
  }

  auto beyond(const Fracture_level wall) const -> Fracture_frame {
    const metal::array<Fracture_unit, 2> turned{
        {units[wall.jointed ? 1U : 0U], units[wall.jointed ? 0U : 1U]}};
    return with<&Fracture_frame::at, &Fracture_frame::units,
                &Fracture_frame::joint>(
        *this, at - rate * (wall.pole * (2.0F * wall.distance + blur)), turned,
        Dual<2>(INFINITY));
  }

  auto in_joint(const Fracture_route route) const -> Dual<2> {
    return (joint * route.own - stray) * route.side;
  }

  auto projected(const float value, const float3 climb) const -> Dual<2> {
    const metal::float2x3 steps(stock.dx, stock.dy);
    return {value, climb * steps,
            metal::transpose(steps) * (bend[0] * climb.x + bend[1] * climb.y +
                                       bend[2] * climb.z) +
                stock.bent(climb)};
  }

  auto homed(const int column) const -> int {
    return wrapped_index(column, columns);
  }

  auto homed(const int2 cell) const -> int2 {
    const int turns =
        tiling.period.y > 0
            ? int(metal::floor(float(cell.y) / float(tiling.period.y)))
            : 0;
    return int2(wrapped_index(cell.x - turns * tiling.slant, tiling.period.x),
                wrapped_index(cell.y, tiling.period.y));
  }

  auto closed(const float3 size) const -> Fracture_frame {
    const auto spaced = [](const metal::float2x2 plane) {
      return metal::float3x3(float3(plane[0], 0.0F), float3(plane[1], 0.0F),
                             float3(0.0F, 0.0F, 1.0F));
    };
    const auto fitted = [&] {
      const float2 cells = safe_div(float2(1.0F), size.xy);
      const Lattice_tiling whole =
          lattice_tiling(metal::float2x2(sides[0] * cells, sides[1] * cells));
      const metal::float2x2 drawn(whole.laid[0] * size.xy * cells.x,
                                  whole.laid[1] * size.xy * cells.y);
      const auto laid = spaced(drawn);
      const auto moved = [&](const Fracture_unit unit) {
        return with<&Fracture_unit::place>(unit, laid * unit.place);
      };
      const metal::array<Fracture_unit, 2> beside{
          {moved(units[0]), moved(units[1])}};
      return with<&Fracture_frame::at, &Fracture_frame::rate,
                  &Fracture_frame::units, &Fracture_frame::stated,
                  &Fracture_frame::tiling, &Fracture_frame::columns>(
          *this, laid * at, laid * rate, beside, spaced(inverted(drawn)), whole,
          int(shared_step(
              uint2(metal::abs(int2(whole.slant, whole.period.x))))));
    };
    return left.share <= 0.0F && (metal::any(sides[0] != 0.0F) ||
                                  metal::any(sides[1] != 0.0F))
               ? fitted()
               : *this;
  }
};

struct Fractured {
  Dual<2> edge;
  Dual<2> opening;
  Dual<2> presence;
  float altered;
  float3 normal;
  uint name;
  Surface_location stock;
  uint piece;
  Surface_piece shape MEANING("That piece as a later crack meets it"){};
  Dual<2> gathering;
  Dual<2> gap;
  Dual<2> side;
  float deep MEANING("Meters the crack in view reaches below the face") =
      INFINITY;
  float worn MEANING("Meters later events take off at this place") = 0.0F;
  Surface_wall
      nearest MEANING("Middle of the nearest crack that stands open"){};
  Dual<2> unseen;
  Dual<2> settled
      MEANING("Meters a loose piece came to rest above the face, running to "
              "the one beside it across the wall between them");

  auto influence(const Dual<2> reach) const -> Dual<2> {
    const auto falloff = [&] {
      const Dual<2> remaining = exp(-max(edge, 0.0F) / reach);
      return remaining * smoothstep(least_share, 2.0F * least_share, remaining);
    };
    return reach.value > 0.0F && metal::isfinite(edge.value) ? falloff()
                                                             : Dual<2>();
  }

  auto lift(const material_fracture_motion motion, const Dual<2> share) const
      -> Dual<2> {
    return motion.curl * influence(motion.curl_reach) * presence * share;
  }

  static auto contact_share(const Dual<2> &part) -> Dual<2> {
    const float spread = metal::fdim(part.value, part.value * part.value);
    return part.variance > spread
               ? with<&Dual<2>::variance, &Dual<2>::slope_covariance>(
                     part, spread,
                     part.slope_covariance * (spread / part.variance))
               : part;
  }

  auto within(const Dual<2> &half_width, const Dual<2> &blend = 0.0F) const
      -> Dual<2> {
    return contact_share(
        outline_coverage(edge + opening, 2.0F * half_width, blend));
  }

  auto joined(const Fractured &next, const float radius) const -> Fractured {
    const Dual<2> blend = radius * min(presence, next.presence);
    const bool nearer = next.edge.value < edge.value;
    const Fractured face =
        with<&Fractured::altered, &Fractured::nearest, &Fractured::stock>(
            nearer ? next : *this, metal::max(altered, next.altered),
            nearest.nearer(next.nearest), next.stock);
    const auto rounded = [&] {
      const Dual<2> share =
          contact_share(0.5F + 0.5F * (edge - next.edge) / blend);
      return with<&Fractured::edge, &Fractured::opening, &Fractured::presence,
                  &Fractured::side>(
          face, smooth_minimum(edge, next.edge, blend.value),
          mix(opening, next.opening, share),
          mix(presence, next.presence, share), mix(side, next.side, share));
    };
    return blend.value > 0.0F &&
                   metal::abs(edge.value - next.edge.value) < blend.value
               ? rounded()
               : face;
  }
};

struct Fracture_slot {
  Dual<2>
      depth MEANING("Meters from the face down to what is seen in the crack");
  float light MEANING(
      "Share of the light at the drawn depth that reaches the true one") = 1.0F;
  float seat MEANING(
      "Width of the crack where its filling is seen, over that of its mouth") =
      1.0F;
  float fine MEANING("The same for cracks finer than a pixel") = 1.0F;
};

struct Filled {
  material_constituent body;
  material_constituent residue;
  float opacity;
  Dual<2> share;
  Dual<2> margin;
  Dual<2> rise MEANING("Meters it, the lips and a loose piece stand over the "
                       "face, what was lost left out");
  Dual<2> crest MEANING("Height of the mineral itself, by its bands and core");
  float edged MEANING("Height of the residue itself");
  float3 kept;
  float light;
  float worn MEANING("Share of the area that shows a broken lip");
  Dual<2> taken MEANING("Meters the crack and its chips took off the face");
};

template <typename State> struct Divided {
  Piece piece;
  State state;
  Fracture_level shut;
  float3 place MEANING("Place over the size of the oldest, bent so that what "
                       "is straight here curves into the walls passed so far");
  metal::float3x3
      rate MEANING("Its change with the place in the axes of the set");
  Fracture_route route MEANING("Side of the last wall this place lies on, and "
                               "where its units went so far");
  bool parted MEANING("That wall came open") = false;
};

// --- [OPERATIONS]
// ----------------------------------------------------------------------

// --- [COORDINATES]

static inline auto swerved(const float near) -> float2 {
  const float left = 1.0F - near;
  return near < 1.0F ? float2(near * left * left, left * (1.0F - 3.0F * near))
                     : float2(0.0F);
}

inline auto material_fracture_network::spaced(const float scale) const
    -> material_fracture_network {
  const auto rougher =
      with<&material_roughness::amplitude, &material_roughness::wavelength,
           &material_roughness::finest>(walls, scale * walls.amplitude,
                                        scale * walls.wavelength,
                                        scale * walls.finest);
  const auto wider = with<&material_patches::size, &material_patches::finest,
                          &material_patches::border>(
      bands, scale * bands.size, scale * bands.finest, scale * bands.border);
  return with<
      &material_fracture_network::walls, &material_fracture_network::bands,
      &material_fracture_network::spacing, &material_fracture_network::length,
      &material_fracture_network::depth, &material_fracture_network::finest,
      &material_fracture_network::step, &material_fracture_network::segment,
      &material_fracture_network::fringe>(
      *this, rougher, wider, scale * spacing, scale * length, scale * depth,
      scale * finest, scale * step, scale * segment, scale * fringe);
}

static inline auto widest_margin(const material_fracture_filling &filling)
    -> float {
  return filling.margin_width * metal::exp(filling.margin_spread);
}

[[gnu::always_inline]] static inline auto
framed(const material_fractures &cracks, const Fracture_ground ground,
       const float depth = 0.0F, const float footprint = 0.0F,
       const Dual<2> scale = 1.0F) -> Fracture_frame {
  const Surface_location stock = ground.stock;
  const auto &set = cracks.network;

  enum Stream : uint {
    walls = 1U,
    zones = 2U,
    textures = 3U,
    bands = 4U,
    arrests = 5U,
    beads = 6U
  };

  constexpr float swing = 0.53F;
  constexpr float mean_gap = 0.31F;
  constexpr float widest_standard = 3.0F;
  constexpr float keeping = 0.06F;
  const material_fracture_filling &filling = cracks.filling;
  const float pixel = stock.footprint();
  const float blur = metal::max(pixel, footprint);
  const float broad = safe_div(blur, pixel, 1.0F);
  const Surface_location sample = stock.widened(broad);
  const metal::float2x2 step(1.0F / broad);
  const auto reciprocal = reciprocal_steps(stock);
  const float3 indoors = safe_normalize(reciprocal * -ground.edge.slope);
  const bool fringed = set.fringe > 0.0F &&
                       metal::isfinite(ground.edge.value) &&
                       metal::any(indoors != 0.0F);
  const auto bordering = [&] {
    const float3 outward = stock.normal();
    return metal::float3x3(indoors, metal::cross(indoors, outward), -outward);
  };
  const auto axes = fringed ? bordering() : set.attitude();
  const auto across = metal::transpose(axes);
  const auto strayed = Dual_vector<3, 3>::made([&](const int axis) {
    return set.walls.volume(sample,
                            branch(branch(set.seed, walls), uint(axis)));
  });
  const Dual<2> uneven_wall =
      set.walls.wavelength > 0.0F
          ? rough<4U>(sample, set.walls.wavelength, set.walls.hurst,
                      branch(branch(set.seed, walls), 3U))
                .pulled_back(step)
          : Dual<2>();
  const auto drawn_over = [&](const uint stream) {
    return rough<2U>(sample, float3(set.zone), brownian,
                     branch(set.seed, stream))
        .pulled_back(step);
  };
  const auto bent = [&](const int axis) {
    return float3(int3(0, 1, 2) == axis) + float3(strayed[0].slope[axis],
                                                  strayed[1].slope[axis],
                                                  strayed[2].slope[axis]);
  };
  const auto strung = [&] {
    const Dual<2> swell = saturate(
        undulation(sample, float3(filling.bead), branch(set.seed, beads))
            .pulled_back(step) +
        1.0F);
    const float seen = metal::saturate(
        metal::log2(filling.bead / metal::max(blur, FLT_MIN)) - 1.0F);
    return ((1.0F - swell * swell * (3.0F - 2.0F * swell)) * seen +
            mean_gap * (1.0F - seen)) *
           filling.beading;
  };
  const Surface_piece met =
      set.arrest > 0.0F ? ground.pieces.met(cracks.wall()) : Surface_piece{};
  const bool stopped = met.key != 0U && set.arrest >= 1.0F;
  const float3 stepping =
      met.key != 0U && !stopped
          ? set.arrest * set.size() *
                (unit_draws(met.key, set.seed, arrests).xyz - 0.5F)
          : float3(0.0F);
  const float3 aside =
      fringed ? stepping -
                    float3(ground.edge.value + metal::dot(indoors, stock.point),
                           0.0F, 0.0F)
              : stepping;
  const float3 density = safe_div(float3(1.0F), set.size());
  const uint drawn = stopped   ? branch(set.seed, met.key)
                     : fringed ? branch(set.seed, ground.unit.own.element)
                               : set.seed;
  const float faded =
      metal::max3(filling.alteration_reach, filling.clarity,
                  cracks.motion.curl_reach *
                      float(cracks.motion.curl * scale.value != 0.0F));
  const auto bend = [&](const int axis) {
    return strayed[axis].curvature * metal::float2x3(stock.dx, stock.dy);
  };

  const float turning = set.bending();
  const float2 swerve =
      stopped && turning > 0.0F
          ? swerved(metal::max(met.wall.distance.value, 0.0F) / turning)
          : float2(0.0F);
  const float3 inside =
      safe_normalize(across * (reciprocal * float2(met.wall.distance.slope)));
  const auto remaining = [&] {
    const metal::float2x2 steps((density * (across * stock.dx)).xy,
                                (density * (across * stock.dy)).xy);
    const metal::float2x2 breadths(float2(met.spread[0], met.spread[2]),
                                   float2(met.spread[2], met.spread[1]));
    const float share =
        uniform_box * metal::abs(metal::determinant(steps)) *
        metal::sqrt(metal::max(metal::determinant(breadths), 0.0F));
    const float upright = float(density.z > 0.0F);
    const float3 middle =
        density * (across * (stock.point + stock.dx * met.middle[0] +
                             stock.dy * met.middle[1]));
    const auto spread = steps * breadths * metal::transpose(steps);
    const metal::float3x3 breadth(float3(spread[0], 0.0F),
                                  float3(spread[1], 0.0F),
                                  float3(0.0F, 0.0F, upright / uniform_box));
    return Piece::undivided(
        float3(middle.xy, upright * (metal::floor(middle.z) + 0.5F)), breadth,
        drawn, share, set);
  };
  const Piece resumed = stopped && !fringed && set.divides() && met.shaped()
                            ? remaining()
                            : Piece{};

  const Surface_unit &laid = ground.unit;
  const float2 adhesion(laid.adhesion);
  const bool beside = laid.neighbor.element != 0U;
  const bool rounds =
      (set.sheets > 0U || set.divides()) && laid.own.element != 0U &&
      metal::min(adhesion.x, beside ? adhesion.y : adhesion.x) < 1.0F;
  const auto unit_at = [&](const float3 center, const float3 half_extent,
                           const float3 along, const float strength) {
    const float2 period(laid.period);
    const float2 away = float2(center.x, -center.y) - stock.point.xy;
    const float3 middle(stock.point.xy + away -
                            period * metal::rint(safe_div(away, period)),
                        stock.point.z);
    const float3 lengthwise(along.x, -along.y, 0.0F);
    const float reach = metal::max(half_extent.x, half_extent.y);
    const auto stray = [&] {
      const Surface_location whole =
          with<&Surface_location::point>(stock, middle)
              .widened(safe_div(metal::max(blur, reach), pixel, 1.0F));
      return lanes_of<3, float>([&](const int axis) {
        return set.walls
            .volume(whole, branch(branch(set.seed, walls), uint(axis)))
            .value;
      });
    };
    return Fracture_unit{
        across * (set.walls.active() ? middle + stray() : middle) + aside,
        across * (lengthwise * half_extent.x),
        across * (float3(-lengthwise.y, lengthwise.x, 0.0F) * half_extent.y),
        strength};
  };
  const Fracture_unit own =
      rounds ? unit_at(float3(laid.center), float3(laid.half_extent),
                       float3(laid.along), adhesion.x)
             : Fracture_unit{};
  const Fracture_unit other =
      rounds && beside ? unit_at(float3(laid.neighbor_center),
                                 float3(laid.neighbor_half_extent),
                                 float3(laid.neighbor_along), adhesion.y)
                       : own;
  const Dual<2> joint =
      rounds ? 0.5F * (ground.gap - max(ground.edge, 0.0F) - ground.edge)
             : Dual<2>();

  const float3 straight = across * (stock.point + strayed.value()) + aside;
  const Dual<2> bordered =
      fringed
          ? (ground.edge.value < 0.0F ? exp(ground.edge * (1.0F / set.fringe))
                                      : Dual<2>())
          : Dual<2>(1.0F);
  const Fracture_frame frame{
      .at = straight - inside * (turning * swerve.x),
      .aside = aside,
      .rate =
          (metal::float3x3(1.0F) - Dual<3>::outer(inside, inside * swerve.y)) *
          across * metal::float3x3(bent(0), bent(1), bent(2)),
      .bend = {{bend(0), bend(1), bend(2)}},
      .unseen_slope = broad > 1.0F ? 0.0F : strayed[0].slope_variance() / 3.0F,
      .axes = axes,
      .stock = stock,
      .texture = set.zone > 0.0F ? drawn_over(textures) : Dual<2>(),
      .gathering = uneven_wall,
      .density = density,
      .likely = bordered * set.share *
                (set.zoning * set.zone > 0.0F
                     ? uneven(drawn_over(zones), set.zoning * swing)
                     : Dual<2>(1.0F)),
      .aperture = set.aperture * scale,
      .feathering = filling.feathered_share(),
      .widest = metal::exp(widest_standard * set.aperture_spread) *
                (1.0F + filling.feathered_share()),
      .blur = pixel,
      .influence = metal::max3(-metal::log(least_share) * faded, depth,
                               cracks.chips.reach()) +
                   widest_margin(filling) +
                   (filling.asymmetry > 0.0F ? filling.fade : 0.0F) + blur,
      .gap = filling.beading * filling.bead > 0.0F ? strung() : 0.0F,
      .seed = drawn,
      .worn = ground.worn,
      .sheared = cracks.motion.offset != 0.0F,
      .left = resumed.share > 0.0F &&
                      resumed.share <= (set.maturity > 0.0F ? 1.0F : 2.0F)
                  ? resumed
                  : Piece{},
      .units = {{own, other}},
      .detour = rounds ? metal::max(metal::length(own.place - straight),
                                    metal::length(other.place - straight))
                       : 0.0F,
      .joint = joint,
      .stray =
          rounds ? uneven_wall * (ground.gap + min(ground.edge, 0.0F)) * keeping
                 : Dual<2>(),
      .inward =
          rounds ? safe_normalize(reciprocal * joint.slope) : float3(0.0F),
      .sides = fringed ? metal::float2x2(0.0F) : (across * stock).tile()};
  const auto banded = [&] {
    const auto places = with<&material_patches::seed>(
        set.bands, branch(branch(set.seed, bands), set.bands.seed));
    return places(metal::transpose(metal::float3x3(axes[1], axes[0], axes[2])) *
                  sample)
        .pulled_back(step);
  };
  const auto selected = [&] {
    return max(set.shortest * set.finest *
                   exp(M_LN2_F * (set.coarsening *
                                      saturate(0.5F + 0.5F * frame.gathering) +
                                  ground.sparser)),
               FLT_EPSILON);
  };
  return with<&Fracture_frame::least, &Fracture_frame::gathered>(
      frame, set.shortest * set.finest > 0.0F ? selected() : Dual<2>(),
      set.banded() ? banded() : Dual<2>(1.0F));
}

// --- [OPENING]

static inline auto openness(const Fracture_frame &frame, const uint name,
                            const float span) -> Dual<2> {
  constexpr float2 opening_up(0.8F, 1.2F);
  const float fading =
      metal::clamp(metal::min(frame.likely.value, 1.0F - frame.likely.value),
                   FLT_EPSILON, 0.25F);
  const Dual<2> formed =
      (frame.least.value > 0.0F
           ? smoothstep(opening_up.x, opening_up.y, span / frame.least)
           : Dual<2>(1.0F)) *
      frame.gathered;
  const auto stood = [&] {
    return Fractured::contact_share(saturate(
        0.5F + 0.5F * ((frame.likely - unit_draws(uint2(name)).x) / fading +
                       frame.texture)));
  };
  return formed.value > 0.0F ? stood() * formed : Dual<2>();
}

[[gnu::always_inline]] static inline auto
opened(const material_fractures &cracks, const Fracture_frame &frame,
       const Fracture_approach near, const float radius, const Fractured &held)
    -> Fractured {
  constexpr float rubbed = 0.15F;
  const auto &set = cracks.network;
  const Dual<2> open = near.open;
  const float remote =
      near.shut.distance < near.pinch ? near.shut.distance / near.pinch : 1.0F;
  const float left = remote * (2.0F - remote);
  const bool standing = open.value * left > 0.5F;
  const Fractured sound{
      .edge = INFINITY,
      .stock = held.stock,
      .gathering = frame.gathering,
      .gap = frame.gap,
      .worn = frame.worn,
      .nearest =
          standing
              ? with<&Surface_wall::depth, &Surface_wall::share>(
                    near.wall.standing(frame.stock), set.bottom(near.extent),
                    metal::saturate(open.value * left * near.closing))
              : Surface_wall{}};
  const float3 facing = near.line.pole * frame.axes;
  const float3 sliding = frame.axes * float3(facing.y, -facing.x, 0.0F) *
                         safe_div(1.0F, metal::length(facing.xy));
  const float generation = metal::powr(near.extent, set.scaling);
  const float closed =
      metal::powr(metal::max(near.closing * left, FLT_MIN), set.taper);
  const float kind =
      0.5F * generation * metal::mix(1.0F, facing.x * facing.x, set.bias);
  const float mean =
      kind * frame.aperture.value * open.value * near.width * closed;
  const float shear = near.slide > 0.0F
                          ? 0.5F * cracks.motion.offset * open.value * closed
                          : 0.0F;
  const float mouth =
      near.route.jointed
          ? metal::max(
                metal::dot(near.line.pole + sliding * (cracks.motion.slip +
                                                       safe_div(shear, mean)),
                           near.wall.pole),
                rubbed)
          : 1.0F;
  const auto split = [&](const Dual<2> &factor) {
    const Dual<2> kept =
        remote < 1.0F ? Fractured::contact_share(
                            (near.shut(frame.stock) / near.pinch)
                                .mapped(left, 2.0F * (1.0F - remote), -2.0F))
                      : Dual<2>(1.0F);
    const Dual<2> end = frame.projected(near.closing, near.ending);
    const Dual<2> apart =
        (near.route.jointed
             ? frame.in_joint(near.route)
             : frame.projected(near.wall.distance, near.wall.pole)) +
        frame.stock.hidden(2.0F * frame.unseen_slope);
    const Dual<2> whole = frame.aperture *
                          frame.projected(near.width, near.flaring) *
                          powr(max(kept * end, FLT_MIN), set.taper) * open;
    const Dual<2> widest = min(kind * mouth * whole * factor, near.limit * end);
    const Dual<2> opening =
        widest - frame.gap * min(widest, 0.5F * cracks.filling.bead_width());
    const Dual<2> presence = open * kept * end;
    const Dual<2> edge = apart - opening;
    const float aged = metal::powr(metal::min(generation, 1.0F),
                                   cracks.filling.alteration_scaling);
    const float altered =
        presence.value * aged *
        metal::exp(-safe_div(metal::max(edge.value, 0.0F),
                             cracks.filling.alteration_reach * aged, INFINITY));
    return with<&Fractured::edge, &Fractured::opening, &Fractured::presence,
                &Fractured::altered, &Fractured::normal, &Fractured::name,
                &Fractured::side, &Fractured::deep>(
        sound, edge, opening, presence, altered, near.wall.pole, near.name,
        near.route.side, set.bottom(near.extent));
  };
  const auto moved = [&](const Fractured &face, const float wide) {
    const Dual<2> away = near.line(frame.stock);
    const float inverse = safe_div(1.0F, near.breadth);
    const float rest = metal::max(1.0F - away.value * inverse, 0.0F);
    const bool inside = !near.route.jointed && wide * rest * rest > away.value;
    const Dual<2> spread =
        inside ? Dual<2>(away.value / wide)
               : away.mapped(rest * rest, -2.0F * inverse * rest,
                             rest > 0.0F ? 2.0F * inverse * inverse : 0.0F);
    const float dying = safe_div(1.0F, near.slide);
    const float fall = metal::max(1.0F - away.value * dying, 0.0F);
    const Dual<2> slid =
        away.mapped(shear * fall * fall, -2.0F * shear * dying * fall,
                    fall > 0.0F ? 2.0F * shear * dying * dying : 0.0F);
    return with<&Fractured::stock>(
        face, held.stock
                  .moved(wide * (near.line.pole + sliding * cracks.motion.slip),
                         -spread)
                  .moved(sliding, -slid));
  };
  const auto parted = [&] {
    const bool reached =
        near.wall.distance < mean * metal::max(mouth, 1.0F) * frame.widest +
                                 frame.influence + radius;
    const bool moves = (mean > 0.0F && near.line.distance < near.breadth) ||
                       (shear != 0.0F && near.line.distance < near.slide);
    const auto varied = [&] {
      const Dual<2> draw =
          normal_quantile(unit_draws(uint2(near.name << 16U)).x);
      return uneven(set.zone > 0.0F ? M_SQRT1_2_F * (frame.texture + draw)
                                    : draw,
                    set.aperture_spread);
    };
    const Dual<2> factor = set.aperture_spread > 0.0F && (reached || moves)
                               ? varied()
                               : Dual<2>(1.0F);
    const Fractured face = reached ? split(factor) : sound;
    return moves ? moved(face, metal::min(mean * factor.value,
                                          near.limit * near.closing))
                 : face;
  };
  return open.value > 0.0F ? parted() : sound;
}

// --- [SHEETS]

template <typename State, typename Step>
[[gnu::always_inline]] static inline auto
sheets(const material_fracture_network &set, const Fracture_frame &open_frame,
       const uint generation, const State state, const Step step) -> State {
  enum Draw : int { shift, pose_of_patch, offset_of_segment = 3, first_fork };

  constexpr uint first_sheet = 8U;
  constexpr float crossing = 0.125F;
  const float ratio = metal::select(1.0F, set.ratio, set.ratio > 0.0F);
  const float scale = metal::powr(ratio, float(generation));
  const float3 size = scale * set.size();
  const Fracture_frame frame = open_frame.closed(size);
  const float limit = 0.125F * size.x;
  const float3 held = float3(size > 0.0F);
  const float3 at = frame.at * frame.density / scale;
  const uint seed = branch(frame.seed, first_sheet + generation);
  const float forking = metal::tan(set.branch_angle);
  const float shifting = scale * set.step;
  const float branched = float(set.branches > 0U) * forking * set.branch_length;
  const float mean = frame.aperture.value * metal::powr(scale, set.scaling);
  const float opened_up =
      mean * (metal::exp(set.aperture_spread) * (1.0F + frame.feathering) *
              (1.0F + metal::abs(set.flare))) +
      frame.influence;
  const float reached =
      metal::max(metal::max3(opened_up, 2.0F * limit,
                             frame.sheared ? 0.5F * size.y : 0.0F),
                 frame.detour);
  const float run_out = 1.0F - set.ligament;
  const float settled =
      0.5F * (set.spread * size.x + (0.5F * set.bend + branched) * size.y +
              shifting) +
      metal::min(reached, size.x);
  const float arm = 0.5F * (size.y + size.z);
  const float leaning = metal::min(
      metal::tan(set.turn),
      metal::max(0.5F * float(sheet_layers) * size.x - settled, 0.0F) *
          safe_div(1.0F, arm));
  const float bound = safe_div(settled + leaning * arm, size.x);
  const float first =
      metal::ceil(at.x - 0.5F - metal::min(bound, 0.5F * float(sheet_layers)));
  return fold(
      Steps<sheet_layers>(float(set.sized()) *
                          (metal::floor(at.x - 0.5F + bound) - first + 1.0F)),
      state, [&](const uint index, const State &found) {
        const int layer = int(first) + int(index);
        const float2 patch =
            at.yz + unit_draws(int4(frame.homed(layer), 0, 0, shift), seed).xy;
        const float2 cell = metal::floor(patch) * held.yz;
        const int4 key(frame.homed(int2(layer, int(cell.x))), int(cell.y),
                       pose_of_patch);
        const uint4 words = hashed(key, seed);
        const uint name = mixed_word(words.z);
        const float4 draw = unit_draws(words);
        const float reach = 0.5F * metal::powr(ratio, draw.x);
        const float half_length = reach * size.y;
        const float span = 2.0F * half_length * run_out;
        const Dual<2> open = openness(frame, name, span);
        const auto grown = [&] {
          const float4 pose = signed_draws(words << 16U);
          const float2 run = (patch - cell - 0.5F - (0.5F - reach) * pose.xy) *
                             held.yz * size.yz;
          const float shallow = safe_div(1.0F, reach * size.z);
          const float tilt = leaning * pose.z;
          const float dip = leaning * pose.w;
          const float bow = set.bend * (2.0F * draw.w - 1.0F) / half_length;
          const float middle =
              (float(layer) + 0.5F + set.spread * (draw.y - 0.5F)) * size.x;
          const auto stepped = [&] {
            const float segment = scale * set.segment;
            const float section = run.x / segment;
            const float whole = metal::floor(section);
            const auto offset = [&](const float end) {
              return shifting * (unit_draws(int4(key.x, int(whole + end), key.y,
                                                 offset_of_segment),
                                            seed)
                                     .x -
                                 0.5F);
            };
            const float2 ends(offset(0.0F), offset(1.0F));
            const float over =
                metal::saturate((section - whole - 1.0F) / crossing + 1.0F);
            const float steep = (ends.y - ends.x) / (crossing * segment);
            return float3(metal::mix(ends.x, ends.y, over),
                          steep * float(over > 0.0F && over < 1.0F),
                          1.0F - 4.0F * over * (1.0F - over) *
                                     metal::min(metal::abs(steep), 1.0F));
          };
          const float3 jog = shifting * set.segment > 0.0F
                                 ? stepped()
                                 : float3(0.0F, 0.0F, 1.0F);
          const float flaw = set.ligament * (2.0F * draw.z - 1.0F);
          const float inverse = 1.0F / (half_length * run_out);
          const auto sheet = [&](const float2 to) -> Fracture_course {
            const float level = to.x * inverse - flaw / run_out;
            const float deep = to.y * shallow;
            return {to.x * (0.5F * bow * to.x + tilt) + to.y * dip + jog.x +
                        middle,
                    to.x * bow + tilt + jog.y,
                    (1.0F - deep * deep - level * level) * jog.z,
                    float2(level * inverse, deep * shallow) * (-2.0F * jog.z),
                    level * set.flare + 1.0F};
          };
          const auto visited = [&](const auto course, const State &before) {
            const Fracture_course here = course(run);
            const auto passed = [&] {
              const float offside = frame.at.x - here.center;
              const float3 across(1.0F, -here.climb, -dip * held.z);
              const Fracture_route route =
                  frame.routed(offside, across, [&](const Fracture_unit &unit) {
                    return unit.place.x -
                           course(run + (unit.place.yz - frame.at.yz) * held.yz)
                               .center;
                  });
              const Fracture_approach near{
                  .ending = float3(0.0F, here.ending * float2(1.0F, held.z)),
                  .flaring = float3(0.0F, inverse * set.flare, 0.0F),
                  .breadth = 2.0F * limit * here.closing,
                  .limit = limit,
                  .span = span,
                  .extent = 2.0F * reach * scale * run_out,
                  .closing = here.closing,
                  .width = here.width,
                  .slide = metal::min(0.5F * span, size.x),
                  .open = open,
                  .name = name};
              return step(frame.approached(route, offside, across, near), 0.0F,
                          before);
            };
            return here.closing > 0.0F ? passed() : before;
          };
          return fold(
              Steps<material_fracture_branches>(
                  set.branch_length > 0.0F ? set.branches : 0U),
              visited(sheet, found),
              [&](const uint child, const State &before) {
                const float4 fork = signed_draws(hashed(
                    int4(key.xyz, first_fork + int(child) + pose_of_patch),
                    seed));
                const float heading = metal::copysign(1.0F, fork.x);
                const float root = 2.0F * metal::abs(fork.x) - 1.0F;
                const float2 smaller =
                    1.0F - (1.0F - ratio) * metal::abs(fork.yw);
                const float side = metal::copysign(forking, fork.z) * smaller.y;
                const float shortness =
                    1.0F / (2.0F * set.branch_length * half_length * smaller.x);
                const float travelled = (run.x - root * half_length) * heading;
                const float begun = (root - flaw) / run_out;
                const auto forked = [&](const float2 to) -> Fracture_course {
                  const Fracture_course stem = sheet(to);
                  const float travel = (to.x - root * half_length) * heading;
                  const float left = 1.0F - travel * shortness;
                  const float deep = to.y * shallow;
                  const float base = 1.0F - begun * begun - deep * deep;
                  return {stem.center + travel * (left + 1.0F) * (0.5F * side),
                          stem.climb + left * (side * heading),
                          left * base * ratio,
                          float2(heading * shortness * base,
                                 2.0F * deep * shallow * left) *
                              -ratio,
                          stem.width};
                };
                return travelled > 0.0F && travelled * shortness < 1.0F
                           ? visited(forked, before)
                           : before;
              });
        };
        return open.value * run_out > 0.0F ? grown() : found;
      });
}

// --- [FRAGMENTATION]

template <typename State, typename Step>
[[gnu::always_inline]] static inline auto
network(const material_fracture_network &set, const Fracture_frame &open_frame,
        const State state, const Step step) -> Divided<State> {
  enum Draw : int { row_offset = 1, first_face = 3 };

  constexpr uint cuts = 6U;
  constexpr float disorder = 0.1F;
  constexpr float3 precedence(4.0F, 2.0F, 1.0F);
  const float3 size = set.size();
  const Fracture_frame frame = open_frame.closed(size);
  const float3 active_axes = float3(size > 0.0F);
  const float3 place = frame.at * frame.density;
  const float3 pixel = frame.blur * frame.density;
  const float lean = metal::tan(set.turn);
  const float shorter = metal::min(set.spacing, set.length);
  const float bending = frame.detour > 0.0F ? 0.0F : set.bending();
  const float shortest =
      set.shortest * set.finest * metal::exp2(0.5F * set.coarsening);

  const auto cut = [&](const Divided<State> &before, const float offside,
                       const float3 gradient, const auto away,
                       const Fracture_level shut, const float breadth,
                       const float extent, const uint name) {
    const float span = extent * shorter;
    const Fracture_route route = frame.routed(
        offside, gradient,
        [&](const Fracture_unit &unit) {
          return away(unit.place * frame.density);
        },
        before.route);
    const Fracture_approach near =
        frame.approached(route, offside, gradient,
                         {.shut = shut,
                          .breadth = breadth,
                          .limit = 0.25F * span,
                          .span = span,
                          .extent = extent,
                          .pinch = 0.5F * span,
                          .open = openness(frame, name, span),
                          .name = name});
    const bool parted = !set.banded() && span >= shortest &&
                        unit_draws(uint2(name)).x <= set.share;
    const float2 swerve = parted && bending > 0.0F
                              ? swerved(near.line.distance / bending)
                              : float2(0.0F);
    const float3 pole = safe_normalize(route.side * gradient);
    return Divided<State>{
        parted ? with<&Piece::wall>(before.piece,
                                    before.piece.wall.nearer(near.wall))
               : before.piece,
        step(near, set.rounding * span, before.state),
        before.shut.nearer(near.wall.stopping(near.open.value)),
        before.place - pole * frame.density * (bending * swerve.x),
        before.rate - Dual<3>::outer(pole * frame.density, pole * swerve.y),
        route,
        parted};
  };
  const auto started = [&](const Piece piece) {
    return Divided<State>{
        piece, state, {}, place, Dual<3>::diagonal(frame.density), {}};
  };
  const auto oldest = [&](const float3 center, const uint identity) {
    return Piece::undivided(center,
                            Dual<3>::diagonal(active_axes / uniform_box),
                            identity, 1.0F, set);
  };

  const auto stacked = [&] {
    struct Course {
      Divided<State> walled;
      int3 cell;
      float3 shift;
    };

    const Course home = fold(
        Steps<3U>(), Course{started({}), int3(0), float3(0.0F)},
        [&](const uint axis, const Course before) {
          const auto faced = [&] {
            const int3 lanes = int3(0, 1, 2) - int(axis);
            const int3 lane = int3(lanes == 0);
            const float along = place[axis] + before.shift[axis];
            const float line = metal::rint(along);
            const int3 met = before.cell + lane * int(line);
            const auto away = [&](const float3 at) {
              return at[axis] + before.shift[axis] - line;
            };
            const auto homed = [&](const int3 at) {
              return axis == 0U ? int3(frame.homed(at.x), 0, 0)
                                : int3(frame.homed(at.xy), at.z);
            };
            const uint name =
                hashed(int4(homed(met), first_face + int(axis)), frame.seed).x;
            const Divided<State> walled =
                cut(before.walled, along - line, float3(lane) * frame.density,
                    away, before.walled.shut, 0.5F * size[axis], 1.0F, name);
            const int3 cell = met - lane * int(walled.route.side < 0.0F);
            const float3 next =
                float3(lanes == 1) * active_axes *
                unit_draws(int4(homed(cell), row_offset + int(axis)),
                           frame.seed)
                    .x;
            return Course{walled, cell, before.shift + next};
          };
          return active_axes[axis] > 0.0F ? faced() : before;
        });
    const Piece block = oldest(
        float3(home.cell) + 0.5F * active_axes - home.shift,
        hashed(int4(frame.homed(home.cell.xy), home.cell.z, 0), frame.seed).x);
    return with<&Divided<State>::piece>(
        home.walled, with<&Piece::wall>(block, home.walled.piece.wall));
  };
  const auto relaxed = [&] {
    constexpr uint most = 8U;

    struct Block {
      float3 center;
      uint identity;
    };

    const Steps<most> corners(4U << uint(active_axes.z));
    const auto blocks = collected<most>([&](const uint index) {
      const auto laid = [&] {
        const int column = int(metal::floor(place.x - 0.5F)) + int(index & 1U);
        const float aside =
            unit_draws(int4(frame.homed(column), 0, 0, row_offset), frame.seed)
                .x;
        const int row =
            int(metal::floor(place.y + aside - 0.5F)) + int((index >> 1U) & 1U);
        const float below =
            active_axes.z *
            unit_draws(int4(frame.homed(int2(column, row)), 0, row_offset + 1),
                       frame.seed)
                .x;
        const int3 cell(
            column, row,
            int(metal::floor(place.z + below - 0.5F * active_axes.z)) +
                int(index >> 2U));
        const uint4 words =
            hashed(int4(frame.homed(cell.xy), cell.z, 0), frame.seed);
        return Block{float3(cell) +
                         (0.5F + disorder * set.maturity * set.spread *
                                     signed_draws(words << 16U).xyz) *
                             active_axes -
                         float3(0.0F, aside, below),
                     words.x};
      };
      return index < corners.count ? laid() : Block{};
    });
    const auto level = [&](const Block block, const float3 at) {
      const float3 offset = at - block.center;
      return metal::mix(metal::sqrt(metal::length(offset * offset)),
                        0.5F * metal::length_squared(offset), set.maturity);
    };
    const auto climbing = [&](const Block block) {
      const float3 offset = place - block.center;
      const float3 radial =
          offset * safe_div(1.0F, metal::sqrt(metal::length(offset * offset)));
      return metal::mix(radial * radial * radial, offset, set.maturity);
    };
    const auto nearest = [&](const float3 at) {
      return fold(corners, 0U, [&](const uint index, const uint best) {
        return level(blocks[index], at) < level(blocks[best], at) ? index
                                                                  : best;
      });
    };
    const auto apart = [&](const uint from, const uint to, const float3 at) {
      return level(blocks[to], at) - level(blocks[from], at);
    };
    const auto gradient = [&](const uint from, const uint to) {
      return (climbing(blocks[to]) - climbing(blocks[from])) * frame.density;
    };
    const uint here = nearest(place);
    const auto housed = [&] {
      const uint whole = nearest(frame.units[0].place * frame.density);
      return frame.routed(
                      apart(whole, here, place), gradient(whole, here),
                      [&](const Fracture_unit &unit) {
                        return apart(whole, here, unit.place * frame.density);
                      }).own > 0.0F
                 ? whole
                 : here;
    };
    const uint own = frame.detour > 0.0F ? housed() : here;
    const auto shutting = collected<most>([&](const uint index) {
      const auto wall = [&] {
        const float3 climb = gradient(own, index) * frame.rate;
        const float scale = safe_div(1.0F, metal::length(climb));
        return Fracture_level{apart(own, index, place) * scale, climb * scale}
            .stopping(openness(frame,
                               blocks[index].identity ^ blocks[own].identity,
                               shorter)
                          .value);
      };
      return index != own && index < corners.count ? wall() : Fracture_level{};
    });
    const auto stopped = [&](const uint index) {
      return fold(
          corners, Fracture_level{},
          [&](const uint other, const Fracture_level held) {
            const auto beside = [&] {
              return held.nearer(shutting[other].stopping(
                  openness(frame,
                           blocks[other].identity ^ blocks[index].identity,
                           shorter)
                      .value));
            };
            return other != index &&
                           shutting[other].distance <
                               metal::min(held.distance, 0.5F * shorter)
                       ? beside()
                       : held;
          });
    };
    const Divided<State> walled = fold(
        corners, started(oldest(blocks[own].center, blocks[own].identity)),
        [&](const uint index, const Divided<State> &before) {
          const auto faced = [&] {
            const float3 between = blocks[own].center - blocks[index].center;
            const float way =
                metal::copysign(1.0F, metal::dot(between, precedence));
            const auto away = [&](const float3 at) {
              return way * apart(own, index, at);
            };
            return cut(before, away(place), way * gradient(own, index), away,
                       stopped(index), 0.5F * metal::length(between * size),
                       1.0F, blocks[index].identity ^ blocks[own].identity);
          };
          return index != own ? faced() : before;
        });
    return with<&Divided<State>::route>(
        walled, with<&Fracture_route::gone>(
                    walled.route, bool2(false, metal::any(walled.route.gone))));
  };
  const auto divided = [&](const uint generation,
                           const Divided<State> &parent) {
    const Piece &piece = parent.piece;
    const uint4 words = pcg(uint4(piece.key, generation, frame.seed, cuts));
    const float4 draw = unit_draws(words);
    const float4 pose = signed_draws(words << 16U);
    const float3 preference =
        float3(piece.spread[0].x, piece.spread[1].y, piece.spread[2].z) *
        (0.5F + draw.xyz);
    const float3 longest = float3(
        preference == metal::max3(preference.x, preference.y, preference.z));
    const float3 normal =
        metal::normalize((longest + lean * pose.xyz) * active_axes);
    const float3 reached = piece.spread * normal;
    const float narrowness = metal::rsqrt(metal::dot(normal, reached));
    const float half_width =
        uniform_half_width * metal::dot(normal, reached) * narrowness;
    const float3 along = safe_normalize(
        metal::cross(normal, metal::select(float3(0.0F, 0.0F, 1.0F), pose.zxy,
                                           bool3(active_axes.z > 0.0F))));
    const float variance =
        metal::max(metal::dot(along, piece.spread * along), FLT_MIN);
    const float shortness = metal::rsqrt(variance);
    const float bow = set.bend * pose.w / uniform_half_width;
    const float uneven_cut = set.spread * (draw.w - 0.5F);
    const auto run = [&](const float3 at) {
      return metal::dot(along, at - piece.center) * shortness;
    };
    const auto away = [&](const float3 at) {
      const float distance = run(at);
      return metal::dot(normal, at - piece.center) - half_width * uneven_cut +
             0.5F * bow * variance * shortness * (distance * distance - 1.0F);
    };
    const float offside = away(parent.place);
    const float breadth = half_width *
                          (1.0F - metal::sign(offside) * uneven_cut) *
                          safe_div(1.0F, metal::length(normal * frame.density));
    const Divided<State> next = cut(
        parent, offside,
        (normal + bow * run(parent.place) * along) * parent.rate, away,
        parent.shut, breadth, 2.0F * uniform_half_width * variance * shortness,
        mixed_word(words.z));
    const float side = next.route.side;
    const float narrowed = 0.5F * (1.0F - side * uneven_cut);
    const bool loose = next.parted && !piece.joined();
    const uint key = words.x + uint(side > 0.0F);
    const float share = piece.share * narrowed;
    const float3 center =
        piece.center + reached * (0.5F * uniform_half_width *
                                  (uneven_cut + side) * narrowness);
    const Piece child{
        .center = center,
        .spread =
            piece.spread -
            Dual<3>::outer(reached, reached * ((1.0F - narrowed * narrowed) *
                                               narrowness * narrowness)),
        .key = key,
        .share = share,
        .whole = unit_draws(uint2(mixed_word(words.y))).x > set.division ||
                 set.halvings(share) < 0.5F,
        .identity = loose ? key : piece.identity,
        .middle = loose ? center : piece.middle,
        .size = loose ? share : piece.size,
        .wall = next.piece.wall};
    return with<&Divided<State>::piece>(next, child);
  };
  const auto seen = [&](const Divided<State> &parent) {
    const auto &spread = parent.piece.spread;
    return !parent.piece.whole &&
           metal::all(float3(spread[0].x, spread[1].y, spread[2].z) >=
                      pixel * pixel * active_axes);
  };
  const auto parted = [&] {
    return fold(Steps<material_fracture_divisions>(),
                frame.left.share > 0.0F ? started(frame.left)
                : set.maturity > 0.0F   ? relaxed()
                                        : stacked(),
                divided, seen);
  };
  return set.divides() ? parted() : started({});
}

template <typename State, typename Step>
[[gnu::always_inline]] static inline auto
fractures(const material_fracture_network &set, const Fracture_frame &frame,
          const State initial, const Step step) -> Divided<State> {
  const Divided<State> broken = network(set, frame, initial, step);
  const State whole =
      fold(Steps<material_fracture_sheets>(set.sheets), broken.state,
           [&](const uint generation, const State &current) {
             return sheets(set, frame, generation, current, step);
           });
  return with<&Divided<State>::state>(broken, whole);
}

// --- [BLOWS]

[[gnu::always_inline]] static inline auto
radiated(const material_fractures &cracks, const Fracture_frame &frame,
         const Fractured found) -> Fractured {
  const auto reciprocal = reciprocal_steps(frame.stock);
  const Crack_place star = cracks.star.at(
      frame.seed, with<&Surface_location::point>(
                      frame.stock, frame.axes * (frame.at - frame.aside)));
  const auto run = [&](const Fractured held, const Dual<2> away,
                       const Dual<2> left, const float room, const float extent,
                       const float side, const uint name) {
    const auto met = [&] {
      const Fracture_approach near{.ending =
                                       reciprocal * left.slope * frame.axes,
                                   .breadth = 0.5F * room,
                                   .limit = 0.25F * room,
                                   .span = room,
                                   .extent = extent,
                                   .closing = left.value,
                                   .open = 1.0F,
                                   .name = name};
      return held.joined(
          opened(cracks, frame,
                 frame.approached(
                     Fracture_route::straight(side), side * away.value,
                     side * (reciprocal * away.slope * frame.axes), near),
                 0.0F, held),
          0.0F);
    };
    return left.value > 0.0F && metal::isfinite(away.value) ? met() : held;
  };
  const auto radial = [&](const Fractured held, const Radial_crack crack,
                          const Dual<2> away, const float side) {
    return crack.open(star.radius.value)
               ? run(held, away, crack.left(star.radius), star.breadth.x, 1.0F,
                     side, crack.key)
               : held;
  };
  const auto ring = [&](const Fractured held, const Dual<2> away,
                        const float side) {
    return run(held, away, 1.0F, star.breadth.y,
               metal::min(star.breadth.x / (cracks.star.length > 0.0F
                                                ? cracks.star.length
                                                : cracks.star.reach),
                          1.0F),
               side, star.sector.star);
  };
  const Fractured split =
      ring(ring(radial(radial(found, star.sector.low, star.low, 1.0F),
                       star.sector.high, star.high, -1.0F),
                star.inner, 1.0F),
           star.outer, -1.0F);
  const auto shaped = [&] {
    const Shard own = cracks.star.shard(frame.seed, star.address);
    const float2 outward = float3(own.sides[0], 0.0F) * reciprocal;
    const float2 aside = float3(own.sides[1], 0.0F) * reciprocal;
    const auto spread =
        (Dual<2>::outer(outward, outward) + Dual<2>::outer(aside, aside)) *
        (1.0F / uniform_box);
    return with<&Fractured::shape>(
        split, Surface_piece{.key = star.shard,
                             .depth = cracks.wall(),
                             .middle = metal::packed_float2(
                                 (float3(own.middle, 0.0F) -
                                  float3(frame.stock.point.xy, 0.0F)) *
                                 reciprocal),
                             .spread = metal::packed_float3(
                                 float3(spread[0].x, spread[1].y, spread[0].y)),
                             .wall = split.nearest});
  };
  return star.parts() ? shaped() : split;
}

// --- [PIECES]

[[gnu::always_inline]] static inline auto
displaced(const material_fractures &cracks, const Fracture_frame &frame,
          const Piece &piece, const Fractured &found, const Piece beside = {})
    -> Fractured {
  const auto &set = cracks.network;
  constexpr uint spins = 7U;
  constexpr uint settles = 9U;
  const auto reciprocal = reciprocal_steps(frame.stock);
  const auto stated = frame.axes *
                      (set.divides() ? frame.closed(set.size()).stated
                                     : metal::float3x3(1.0F)) *
                      Dual<3>::diagonal(set.size());
  const auto placed = [&](const float3 middle) {
    return stated * middle - frame.axes * frame.aside;
  };
  const auto spun = [&] {
    const float3 center = placed(piece.middle);
    const float4 pose =
        signed_draws(pcg(uint4(piece.identity, frame.seed, spins, 0U)));
    const auto spin =
        turned(safe_normalize(pose.xyz), cracks.motion.rotation * pose.w);
    const Surface_location carried = with<&Surface_location::point>(
        spin * found.stock, center + spin * (found.stock.point - center));
    return with<&Fractured::stock, &Fractured::normal>(found, carried,
                                                       spin * found.normal);
  };
  const float remaining =
      metal::rint(metal::max(set.halvings(piece.share), 0.0F));
  const float breadth = set.breadth(piece.share);
  const auto rested = [&](const Piece loose) {
    const float4 draw =
        normal_quantile(unit_draws(loose.identity, frame.seed, settles));
    const float3 center = placed(loose.middle);
    const float wide = set.breadth(loose.size);
    const float grown = metal::sqrt(safe_div(set.breadth(1.0F), wide, 1.0F)) *
                        frequency_clamp(safe_div(frame.blur, wide));
    const float3 lean = frame.axes * float3(draw.yz, 0.0F) *
                        (M_SQRT1_2_F * cracks.motion.tilt * grown);
    const float3 away = frame.stock.point - center;
    const Dual<2> drawn(draw.x * cracks.motion.rise * grown +
                            metal::dot(away, lean),
                        frame.stock.differential(lean));
    const auto lifted = [&] {
      const Dual<2> ground = cracks.lift(with<&Surface_location::point>(
          frame.stock.widened(metal::max(safe_div(wide, frame.blur), 1.0F)),
          center));
      const float2 slope =
          ground.slope * safe_div(frame.blur, metal::max(wide, frame.blur));
      return Dual<2>(ground.value + metal::dot(away * reciprocal, slope),
                     slope);
    };
    return cracks.lift.stated() ? drawn + lifted() : drawn;
  };
  const auto settled = [&] {
    const Dual<2> own = rested(piece);
    const auto stepped = [&] {
      return mix(
          own, rested(beside),
          shape_coverage(piece.wall.standing(frame.stock).distance.field(),
                         2.0F * found.opening));
    };
    return beside.identity != 0U && beside.identity != piece.identity
               ? stepped()
               : own;
  };
  const auto shaped = [&] {
    const auto rows = metal::transpose(reciprocal) * stated;
    const auto spread = rows * piece.spread * metal::transpose(rows);
    return Surface_piece{
        .key = piece.identity,
        .depth = cracks.wall(),
        .middle = metal::packed_float2(
            (placed(piece.center) - frame.stock.point) * reciprocal),
        .spread = piece.joined() ? metal::packed_float3(float3(0.0F))
                                 : metal::packed_float3(float3(
                                       spread[0].x, spread[1].y, spread[0].y)),
        .wall = piece.wall.standing(frame.stock)};
  };
  const auto finer = [&] {
    const Dual<2> opening =
        frame.aperture *
        metal::powr(breadth / metal::min(set.spacing, set.length), set.scaling);
    const float growth = set.division * metal::exp2(0.5F - 0.5F * set.scaling);
    const Dual<2> span =
        (opening - frame.gap * min(opening, cracks.filling.bead_width())) *
        summed_octaves(growth, remaining);
    return -expm1(-frame.likely * span / breadth);
  };
  const auto divided = [&] {
    return with<&Fractured::piece, &Fractured::shape, &Fractured::unseen,
                &Fractured::settled>(
        cracks.motion.rotation > 0.0F ? spun() : found, piece.identity,
        shaped(), !piece.whole && remaining > 0.0F ? finer() : 0.0F,
        cracks.loose() ? settled() : Dual<2>());
  };
  return set.divides() ? divided() : found;
}

template <bool Struck = false>
[[gnu::always_inline]] static inline auto
fractures(const material_fractures &set, const Fracture_ground ground,
          const Dual<2> scale = 1.0F, const float depth = 0.0F) -> Fractured {
  struct Walk {
    Divided<Fractured> own;
    Piece beside MEANING("Piece across the nearest wall, where that wall is "
                         "close enough to show the step between the two");
    bool near = true;
  };

  const Fracture_frame frame = framed(set, ground, depth, 0.0F, scale);
  const Fractured whole{.edge = INFINITY,
                        .stock = ground.stock,
                        .gathering = frame.gathering,
                        .gap = frame.gap,
                        .worn = ground.worn};
  const auto walked = [&](const uint pass, const Walk held) {
    const bool first = pass == 0U;
    const Fracture_frame here =
        first ? frame : frame.beyond(held.own.piece.wall);
    const auto lines = with<&material_fracture_network::sheets>(
        set.network, first ? set.network.sheets : 0U);
    const auto met = fractures(
        lines, here, whole,
        [&](const Fracture_approach near, const float radius,
            const Fractured &current) {
          return first ? current.joined(
                             opened(set, here, near, radius, current), radius)
                       : current;
        });
    return first ? Walk{met,
                        {},
                        met.piece.wall.distance <=
                            metal::length(float2(met.state.opening.value,
                                                 0.5F * frame.blur))}
                 : Walk{held.own, met.piece, false};
  };
  const Walk found = fold(Steps<2U>(set.loose() ? 2U : 1U), Walk{}, walked,
                          [](const Walk held) { return held.near; });
  const Fractured split =
      displaced(set, frame, found.own.piece, found.own.state, found.beside);
  return Struck && set.star.radials > 0U && set.star.active()
             ? radiated(set, frame, split)
             : split;
}

// --- [FILLING]

static inline auto slotted(const material_fractures &set,
                           const Fractured &found, const Dual<2> &blur,
                           const Dual<2> &scale) -> Fracture_slot {
  constexpr float drawn = 2.0F;
  const material_fracture_network &network = set.network;
  const auto emptied = [&](const float deep) {
    return set.filling.open > 0.0F
               ? deep * (1.0F - metal::powr(1.0F - set.filling.open,
                                            1.0F / (1.0F + network.closing)))
               : 0.0F;
  };
  const auto seated = [&](const float exposed, const float deep) {
    return deep < INFINITY ? metal::powr(metal::saturate(1.0F - exposed / deep),
                                         network.closing)
                           : 1.0F;
  };
  const auto lit = [](const float width, const float deep) {
    const float floor = metal::min(deep, drawn * width);
    return deep < INFINITY
               ? metal::sqrt(safe_div(width * width + 4.0F * floor * floor,
                                      width * width + 4.0F * deep * deep, 1.0F))
               : 0.0F;
  };
  const auto cut = [&] {
    const float width = 2.0F * found.opening.value;
    const float top = emptied(found.deep);
    const float floor = metal::min(top, drawn * width);
    const float run =
        1.0F - metal::powr(1.0F - metal::min(floor / found.deep, 1.0F),
                           network.closing);
    const Dual<2> cover =
        found.within((1.0F - 0.5F * run) * found.opening, run * found.opening);
    const auto walled = [&] {
      const Dual<2> across =
          max((found.edge + found.opening) / found.opening, FLT_EPSILON);
      return min(found.deep * (1.0F - powr(across, 1.0F / network.closing)),
                 floor);
    };
    const float plain = metal::smoothstep(
        1.0F, 2.0F, safe_div(run * found.opening.value, blur.value));
    const Dual<2> level = mix(
        cover * floor,
        plain > 0.0F && found.edge.value < 0.0F ? walled() : Dual<2>(), plain);
    const float exposed =
        found.worn > 0.0F ? metal::max(level.value + found.worn, top) : top;
    return Fracture_slot{found.presence * level,
                         1.0F - found.presence.value * cover.value *
                                    (1.0F - lit(width, top)),
                         seated(exposed, found.deep)};
  };
  const auto unresolved = [&](const Fracture_slot seen) {
    const float extent =
        network.finest / metal::sqrt(network.spacing * network.length);
    const float width =
        network.aperture * scale.value * metal::powr(extent, network.scaling);
    const float deep = network.bottom(extent);
    const float top = emptied(deep);
    return Fracture_slot{
        mix(seen.depth, metal::min(top, drawn * width), found.unseen),
        seen.light * (1.0F - found.unseen.value * (1.0F - lit(width, top))),
        seen.seat, seated(metal::max(top, found.worn), deep)};
  };
  const Fracture_slot seen = found.presence.value * found.opening.value > 0.0F
                                 ? cut()
                                 : Fracture_slot{};
  return found.unseen.value > 0.0F ? unresolved(seen) : seen;
}

[[gnu::always_inline]] static inline auto filled(const material_fractures &set,
                                                 const Fractured &found,
                                                 const Dual<2> scale = 1.0F)
    -> Filled {
  constexpr uint laminae = 5U;
  constexpr uint splinters = 20U;
  constexpr float thinning = 1.0F / 24.0F;
  constexpr float grouping = 4.0F;
  const material_fracture_filling &filling = set.filling;
  const material_constituent mineral = filling.body.stated()   ? filling.body
                                       : filling.core.stated() ? filling.core
                                                               : filling.margin;
  const material_constituent residual =
      filling.margin.stated() ? filling.margin : mineral;
  const material_constituent interior =
      filling.core.stated() ? filling.core : mineral;
  const Dual<2> blur = found.stock.pixel();
  const Dual<2> split = filling.feathered_share() * found.opening;
  const Dual<2> bare =
      found.presence.value > 0.0F
          ? shape_coverage((found.edge + found.opening) * found.side) *
                filling.asymmetry
          : 0.0F;
  const Dual<2> batter = filling.batter * (1.0F - filling.asymmetry + bare);
  const Dual<2> residue =
      0.5F * (1.0F - bare) * (1.0F - found.gap) *
      min(found.presence * filling.margin_width *
              uneven(found.gathering, filling.margin_spread),
          widest_margin(filling));
  const bool near = found.presence.value > 0.0F &&
                    found.edge.value < residue.value + split.value + blur.value;
  const float reach =
      filling.clarity > 0.0F && found.edge.value > 0.0F
          ? filling.clarity * metal::dot(found.normal, found.stock.normal())
          : 0.0F;
  const auto visible = [&] {
    const Dual<2> fraction =
        found.opening.value >= blur.value ? 1.0F : found.opening / blur;
    return 0.5F * found.presence * fraction * exp(found.edge * (1.0F / reach));
  };
  const Dual<2> shown = reach < -FLT_MIN ? visible() : 0.0F;
  const auto fading = [&] {
    const Dual<2> left = saturate(1.0F - max(found.edge, 0.0F) / filling.fade);
    return left * left * bare * (found.presence * (1.0F - found.gap));
  };
  const Dual<2> beyond = max(bare.value > 0.0F && filling.fade > 0.0F &&
                                     found.edge.value < filling.fade
                                 ? fading()
                                 : 0.0F,
                             shown);
  const auto laminated = [&] {
    constexpr float contrast = 0.56F;
    const float drawn_out = thinning / filling.band;
    const auto along = found.stock.coordinates() * drawn_out;
    const auto side = [&](const int axis) {
      return float3(0.0F, found.stock.tile()[axis] * drawn_out);
    };
    const auto at = Surface_location::of(
        Dual_vector<3, 2>{
            {{found.edge * (1.0F / filling.band), along[0], along[1]}}},
        1.0F, {{side(0), side(1)}});
    return Dual_vector<3, 2>::made([&](const int lane) {
      return rough<5U>(at, grouping, brownian,
                       branch(branch(set.network.seed ^ found.name, laminae),
                              uint(lane))) *
             contrast;
    });
  };
  const bool banded = filling.band > 0.0F &&
                      (filling.banding > 0.0F || filling.feathering > 0.0F ||
                       filling.core_share > 0.0F);
  const auto layered = banded && (near || beyond.value > least_share)
                           ? laminated()
                           : Dual_vector<3, 2>{};
  const Fractured torn = with<&Fractured::edge>(
      found, found.edge + split * min(max(layered[0], -1.0F), 1.0F));
  const Fracture_slot slot =
      filling.open > 0.0F || found.worn * set.network.closing > 0.0F
          ? slotted(set, found, blur, scale)
          : Fracture_slot{};
  const Dual<2> seat = slot.seat * found.opening;
  const Dual<2> depth = found.opening.value > FLT_MIN
                            ? saturate(-torn.edge / found.opening)
                            : 0.0F;
  const Dual<2> granular =
      safe_div(filling.bead, max(filling.bead, found.opening));
  const Dual<2> core =
      filling.core_share > 0.0F
          ? saturate(filling.core_share + depth - 1.0F + layered[1] +
                     granular * (filling.beading - 2.0F * found.gap))
          : 0.0F;
  const auto seam = [&] {
    return max(torn.within(seat + residue) -
                   torn.within(max(seat - residue, 0.0F)),
               0.0F);
  };
  const Dual<2> drawn_share = max(
      near ? torn.within((1.0F - 0.5F * batter) * seat, batter * seat) : 0.0F,
      beyond);
  const Dual<2> share = mix(drawn_share, slot.fine, found.unseen);
  const Dual<2> margin =
      near && residue.value > 0.0F && residual.stated() ? seam() : 0.0F;
  const Dual<2> lift = found.lift(set.motion, scale);
  const Dual<2> band = saturate(filling.banding * layered[2]);
  const material_constituent body =
      share.value > 0.0F
          ? mixed<Mixing::intimate>(
                mixed<Mixing::intimate>(mineral, residual, band.value),
                interior, core.value)
          : mineral;
  const float edged =
      filling.margin.stated() ? filling.margin_rise : filling.rise;
  const Dual<2> crest =
      mix(mix(filling.rise, edged, band),
          filling.core.stated() ? filling.core_rise : filling.rise, core);
  const Dual<2> face = found.presence.value > 0.0F
                           ? found.presence * shape_coverage(-found.edge)
                           : Dual<2>();
  const Chipped chip = set.chips.lost(-found.edge, face, found.stock,
                                      branch(set.network.seed, splinters));
  const Dual<2> rise = share * crest + margin * edged + lift +
                       (1.0F - share) * (found.settled * scale);
  return {
      body,
      residual,
      filling.opacity * float(mineral.stated()),
      share,
      margin,
      rise,
      crest,
      edged,
      metal::mix(float3(1.0F), float3(filling.alteration),
                 metal::saturate(
                     filling.alteration_strength * found.altered *
                     uneven(found.gathering, filling.alteration_spread).value)),
      slot.light,
      chip.share.value,
      slot.depth + chip.loss};
}

[[gnu::always_inline]] static inline auto
mineralized(const Surface_state &host, const Filled &vein, const uint2 kinds)
    -> Surface_state {
  const auto walls =
      metal::any(vein.kept != 1.0F)
          ? recolored(host.surface, host.surface.base.rgb * vein.kept)
          : host.surface;
  const auto altered = host.with<&Surface_state::surface>(walls);
  const auto grown = [&](const material_constituent mineral) {
    return mineral.filling(dielectric_surface(float3(1.0F), mineral.roughness),
                           host.surface.thickness);
  };
  const auto laid = [&] {
    const auto body = with<&metal_surface_properties::roughness>(
        phase_mixed(walls, grown(vein.body), vein.opacity),
        vein.body.roughness);
    return altered.replaced(body, vein.share, kinds.x)
        .replaced(grown(vein.residue), vein.margin, kinds.y);
  };
  return (vein.body.stated() ? laid() : altered)
      .with<&Surface_state::local_visibility, &Surface_state::wear>(
          host.local_visibility * vein.light, metal::max(host.wear, vein.worn))
      .raised(vein.rise - vein.taken);
}

[[gnu::always_inline]] static inline auto
parted_by(const material_fractures &set, const Surface_pieces pieces,
          const Fractured &found, const float reach = INFINITY)
    -> Surface_pieces {
  const float depth = metal::isfinite(reach) ? reach : set.wall();
  const auto opened_up = [&] {
    return pieces.cracked(with<&Surface_wall::depth>(
        found.nearest,
        depth > 0.0F ? metal::min(depth, found.nearest.depth) : INFINITY));
  };
  return set.filling.healed() ? pieces
         : found.shape.key != 0U
             ? opened_up().parted(
                   with<&Surface_piece::depth>(found.shape, depth))
             : opened_up();
}

[[gnu::always_inline]] inline auto
material_fractures::parted(const Surface_state held,
                           const Fractured &found) const -> Surface_state {
  const auto reciprocal = reciprocal_steps(held.stock);
  const auto followed = [&](const float3 step) {
    const float2 steps = step * reciprocal;
    return held.site.dx * steps.x + held.site.dy * steps.y;
  };
  const Surface_location moved =
      with<&Surface_location::point, &Surface_location::dx,
           &Surface_location::dy>(
          held.site,
          held.site.point + followed(found.stock.point - held.stock.point),
          followed(found.stock.dx), followed(found.stock.dy));
  return held.with<&Surface_state::site, &Surface_state::stock,
                   &Surface_state::pieces>(
      moved, found.stock, parted_by(*this, held.pieces, found));
}

[[gnu::always_inline]] inline auto
material_fractures::sealed(const Surface_state body, const Surface_state before,
                           const Filled vein) const -> Surface_state {
  return mineralized(body, vein, uint2(1U, 2U))
      .with<&Surface_state::site, &Surface_state::stock>(before.site,
                                                         before.stock);
}

[[gnu::always_inline]] inline auto
material_fractures::lost(const Surface_state held) const -> Surface_loss {
  const Fractured crack =
      fractures<true>(*this, Fracture_ground::on(held, held.unit,
                                                 held.surroundings.worn.value));
  return {filled(*this, crack).taken, crack.stock};
}

[[gnu::always_inline]] inline auto
material_fractures::finished(const Surface_state held,
                             const Surface_state found, const Fractured &crack,
                             const Dual<2> scale) const -> Surface_state {
  return sealed(held, found,
                with<&Filled::taken>(filled(*this, crack, scale), Dual<2>()))
      .with<&Surface_state::pieces>(parted_by(*this, held.pieces, crack));
}

[[gnu::always_inline]] inline auto
material_fractures::operator()(const Surface_state held,
                               const Surface_state found) const
    -> Surface_state {
  return finished(
      held, found,
      fractures<true>(*this, Fracture_ground::on(found, found.unit,
                                                 held.surroundings.worn.value)),
      1.0F);
}

#endif
