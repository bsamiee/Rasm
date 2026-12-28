#pragma once

#include "graphics/materials/aggregates/marks.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/composition.h"
#include "graphics/materials/structure/blades.h"
#include "graphics/materials/structure/ridges.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/cellular.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#include "graphics/shading/surfaces/sheets.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_leaf_lobes = 9, material_leaf_meshes = 4, material_leaf_colonies = 2, material_shoot_nodes = 32 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) material_leaf_constituent : uint32_t {
    material_leaf_constituent_blade,
    material_leaf_constituent_vein,
    material_leaf_constituent_growth
} material_leaf_constituent;

typedef enum __attribute__((enum_extensibility(closed))) material_vein_course : uint32_t {
    material_vein_course_side MEANING("Side veins leave a main vein, as in oak and maple"),
    material_vein_course_parallel MEANING("Veins run beside each other from the foot to the tip, as in hosta and grass"),
    material_vein_course_forked MEANING("Veins fan out from the foot and fork in two, as in ginkgo")
} material_vein_course;

typedef enum __attribute__((enum_extensibility(closed))) material_variegation_origin : uint32_t {
    material_variegation_origin_margin MEANING("From the margin inward, as in ivy and hosta"),
    material_variegation_origin_midrib MEANING("From the main vein outward, as in dumb cane")
} material_variegation_origin;

// --- [GROWTH]

typedef struct SUBJECT(form) material_leaf_form {
    float length PARAMETER(parameter_unit_meter, 0.001F, 5.0F, "Length of the blade, or of its middle lobe") USUAL(0.02F, 0.3F);
    float width PARAMETER(parameter_unit_meter, 0.001F, 5.0F, "Greatest width of the blade, or of its middle lobe") USUAL(0.01F, 0.2F);
    float widest PARAMETER(parameter_unit_one, 0.05F, 0.95F, "Place of that width over the length") USUAL(0.2F, 0.8F);
    float slimness PARAMETER(parameter_unit_one, 0.1F, 4.0F, "Round ends below 1, drawn-out ones above") USUAL(0.5F, 1.5F);
    float bow PARAMETER(parameter_unit_meter, -1.0F, 1.0F, "Sideways bend of the midrib at half its length");
    float cup PARAMETER(parameter_unit_meter, -0.5F, 0.5F, "Height of the margins above the main veins, below 0 for margins that hang") USUAL(-0.01F, 0.03F);
    float ripple PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Height of the waves along the margin") USUAL(0.0F, 0.01F);
    float wavelength PARAMETER(parameter_unit_meter, 0.001F, 1.0F, "Distance from wave to wave") USUAL(0.01F, 0.1F);
    float quilting PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Rise of the blade between side veins above its veins, seen from above") USUAL(0.0F, 0.002F);
    float stalk PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Length of the stalk, 0 for none");
    float stalk_bend PARAMETER(parameter_unit_radian, -1.5708F, 1.5708F, "Turn of the stalk from the blade to the twig, 0 for a straight one") USUAL(-0.7F, 0.7F);
    float stalk_foot PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Further thickness of the stalk where it left the twig, over that of its middle") USUAL(0.0F, 1.5F);
    uint32_t lobes PARAMETER(parameter_unit_one, 0, material_leaf_lobes, "Lobes that spread from the foot, each around a main vein of its own, 0 and 1 for an undivided blade");
    float spread PARAMETER(parameter_unit_radian, 0.0F, 1.5F, "Angle between one lobe and the next") USUAL(0.5F, 1.0F);
    float dwindling PARAMETER(parameter_unit_one, 0.1F, 1.0F, "Size a lobe keeps of the one inside it") USUAL(0.5F, 0.95F);
    float webbing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Length up to which the blade fills the bay between two lobes, over that of the shorter one, 0 for leaflets parted to the stalk")
        USUAL(0.2F, 0.8F);
    float notch PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Depth of the bays between two side veins over the width there, as in oak") USUAL(0.0F, 0.7F);
    float narrowing PARAMETER(parameter_unit_one, 0.25F, 8.0F, "Wide bays with pointed lobes below 1, narrow bays with round lobes above") USUAL(0.5F, 3.0F);
    float tooth PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height of the tooth where a side vein meets the margin, 0 for a smooth one") USUAL(0.0F, 0.005F);
    uint32_t teeth PARAMETER(parameter_unit_one, 0, 16, "Teeth from one side vein to the next, 0 taken as 1");
    float lesser PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Height of the teeth between side veins over that of the one at a vein");
    float hook PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Teeth even on both sides at 0, bent toward the tip like those of a saw near 1") USUAL(0.0F, 0.9F);
#ifdef __METAL_VERSION__
    auto laid(const Dual<2> along, const Dual<2> across) const -> struct Leaf_place;

    auto stalk_end() const -> float2;

    auto cut(const Dual<2> margin, const Dual<2> reach, const struct Leaf_net& veins, const float pixel, const float spacing) const -> Dual<2>;
#endif
} material_leaf_form;

typedef struct SUBJECT(pattern) material_venation {
    material_vein_course course MEANING("Way the veins leave the foot");
    float midrib PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Diameter of a main vein at the foot") USUAL(0.0005F, 0.004F);
    float spacing PARAMETER(
        parameter_unit_meter, 0.0005F, 1.0F, "Distance between side veins along a main vein, between parallel veins where the blade is widest, or least distance between forked ones")
        USUAL(0.001F, 0.02F);
    float side PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Diameter of a side vein where it leaves") USUAL(0.0002F, 0.001F);
    float angle PARAMETER(parameter_unit_radian, 0.1F, 1.5F, "Angle a side vein leaves its main vein at") USUAL(0.6F, 1.2F);
    float curl PARAMETER(parameter_unit_per_meter, 0.0F, 200.0F, "Turn of a side vein toward the tip for each meter it runs out");
    float alternation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Side veins in pairs at 0, taking turns at 1");
    float looping PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Distance from the margin over the width there at which side veins turn and join the next in arches, 0 for veins that reach the margin")
        USUAL(0.0F, 0.35F);
    float rung PARAMETER(parameter_unit_meter, 0.0001F, 0.1F, "Distance between the veins that join two side veins") USUAL(0.001F, 0.005F);
    float cross PARAMETER(parameter_unit_meter, 0.0F, 0.005F, "Diameter of a joining vein");
    float mesh PARAMETER(parameter_unit_meter, 0.0001F, 0.1F, "Width of the coarsest field of the net between them") USUAL(0.0005F, 0.003F);
    float net PARAMETER(parameter_unit_meter, 0.0F, 0.002F, "Diameter of a vein around such a field");
    uint32_t meshes PARAMETER(parameter_unit_one, 0, material_leaf_meshes, "Nets within each other, 0 for none");
    float ratio PARAMETER(parameter_unit_one, 0.1F, 0.9F, "Width and diameter each finer net keeps");
    float disorder PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Departure of a vein from its place over the distance to the next");
    uint32_t seed SEED("Draw of the veins");
#ifdef __METAL_VERSION__
    auto coursed(const struct Leaf_place& blade) const -> struct Vein_run;

    auto sampled(const Surface_location at, const struct Leaf_place& blade) const -> struct Leaf_net;
#endif
} material_venation;

// --- [TISSUE]

typedef struct SUBJECT(light) material_leaf_tissue {
    float chlorophyll PARAMETER(parameter_unit_kilogram_per_square_meter, 0.0F, 0.002F, "Chlorophyll in a square meter of blade") USUAL(0.0F, 0.0008F);
    float carotenoid PARAMETER(parameter_unit_kilogram_per_square_meter, 0.0F, 0.001F, "Yellow carotenoids in a square meter of blade") USUAL(0.0F, 0.0002F);
    float anthocyanin PARAMETER(parameter_unit_kilogram_per_square_meter, 0.0F, 0.002F, "Red anthocyanins in a square meter of blade") USUAL(0.0F, 0.0003F);
    float browning PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Tannins of dead tissue, 1 for the brown of a fallen leaf") USUAL(0.0F, 2.0F);
    float air PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Share of light the air between its cells turns back where no pigment takes any") USUAL(0.35F, 0.75F);
#ifdef __METAL_VERSION__
    auto pigment(const float mass) const -> Pigment;
#endif
} material_leaf_tissue;

typedef struct SUBJECT(color) material_variegation {
    material_leaf_tissue tissue MEANING("Tissue without green");
    material_variegation_origin origin MEANING("Border it spreads from");
    float reach PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Distance from that border it spreads, 0 for none") USUAL(0.0F, 0.05F);
    float flaming PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far that distance differs from one side vein to the next");
    float tongues PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that distance it falls short beside a side vein, 0 for an even front and 1 for tongues between veins");
#ifdef __METAL_VERSION__
    auto passed(const float beside, const float inward, const struct Leaf_net& veins, const uint field) const -> float;
#endif
} material_variegation;

typedef struct SUBJECT(light) material_leaf_face {
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the bare skin");
    float relief PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Rise of a vein out of this face over its diameter, negative for a furrow");
    packed_float3 covering COLOR("Color of the wax or the down on it, linear Rec.709");
    float covered PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Share of light that wax or down turns back before it reaches the skin") USUAL(0.0F, 0.5F);
    float upright PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Crystals of wax at 0, standing hairs at 1");
} material_leaf_face;

// --- [CHANGE]

typedef struct SUBJECT(age) material_senescence {
    float fading PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the blade that has lost its green");
    float dying PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of it that has dried and died");
    float softness PARAMETER(parameter_unit_one, 0.01F, 1.0F, "Share of that change a place passes through at once, sharp fronts near 0") USUAL(0.05F, 0.6F);
    float guard PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance from the larger veins over which green lasts") USUAL(0.0F, 0.004F);
    float inward PARAMETER(parameter_unit_one, 0.0F, 4.0F, "How far the margin turns ahead of the middle, in deviations between places") USUAL(0.0F, 2.0F);
    float mottling PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Difference between places, in the same deviations") USUAL(0.2F, 1.5F);
    float mottle PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Size of such a place") USUAL(0.005F, 0.05F);
#ifdef __METAL_VERSION__
    auto rank(const Surface_location at, const float guarded, const float outward, const uint field) const -> float;

    auto passed(const float share, const float order) const -> float { return smootherstep(metal::saturate((share * (1.0F + softness) - order) / softness)); }
#endif
} material_senescence;

typedef struct SUBJECT(age) material_leaf_colony {
    material_leaf_tissue tissue MEANING("Tissue it leaves behind");
    packed_float3 color COLOR("Color of what grows on the face, linear Rec.709");
    float growth PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Share of light its threads turn back, 0 for a spot within the tissue");
    float killing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the tissue it has changed");
    float share PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Area the colonies would take side by side over that of the blade") USUAL(0.0F, 1.0F);
    float size PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Diameter of the largest") USUAL(0.001F, 0.03F);
    float least PARAMETER(parameter_unit_one, 0.05F, 1.0F, "Diameter of the smallest over that") USUAL(0.1F, 0.7F);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Deviation of an outline over its radius");
    float fade PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance over which it thins out at its rim");
    float halo PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance beyond it over which the green goes") USUAL(0.0F, 0.004F);
    float barred PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far the veins stay clear of it, 0 for a growth that crosses them");
    float relief PARAMETER(parameter_unit_meter, -0.01F, 0.01F, "Rise of the colony above the face") USUAL(-0.0002F, 0.0005F);
    uint32_t seed SEED("Draw of the colonies");
#ifdef __METAL_VERSION__
    auto grown(const Surface_location at, const Dual<2>& veins) const -> struct Leaf_mark;
#endif
} material_leaf_colony;

typedef struct ROLE(substance, 0.25F) SUBJECT(form) material_leaf {
    material_leaf_form form;
    material_venation veins;
    material_leaf_face upper;
    material_leaf_face lower;
    material_leaf_tissue living MEANING("Tissue of the growing blade");
    material_leaf_tissue turned MEANING("Tissue once its green has gone");
    material_leaf_tissue dead MEANING("Tissue that has dried");
    material_leaf_tissue wood MEANING("Tissue of the veins and the stalk");
    material_variegation variegation MEANING("Sectors that never made green");
    material_senescence senescence MEANING("Order in which the blade turns");
    material_leaf_colony colonies MEANING("Mildew, rust, spots and galls")[material_leaf_colonies];
    material_marks bites MEANING("Holes eaten through the blade, which the larger veins outlast");
    float nibbling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Holes anywhere at 0, bites that start from the margin at 1");
    float skeleton PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the tissue between the finest veins that has rotted away");
    packed_float2 middle PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Place of the middle of the blade, right and down");
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction from the stalk to the tip");
    float mass PARAMETER(parameter_unit_kilogram_per_square_meter, 0.0F, 0.5F, "Dry matter in a square meter of blade") USUAL(0.03F, 0.15F);
    float thickness PARAMETER(parameter_unit_meter, 0.00005F, 0.01F, "Thickness of the blade between its veins") USUAL(0.0001F, 0.0005F);
    float palisade PARAMETER(parameter_unit_one, 0.5F, 1.0F, "Share of the pigment in the upper half, 0.5 for a blade alike on both faces") USUAL(0.5F, 0.95F);
    float spongy PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the air between cells in the lower half, more giving a paler lower face") USUAL(0.5F, 1.0F);
    float ior PARAMETER(parameter_unit_one, 1.0F, 2.0F, "Refractive index of the skin") USUAL(1.4F, 1.5F);
    uint32_t beneath PARAMETER(parameter_unit_one, 0, 1, "The upper face at 0, the lower at 1");
    uint32_t reserved;
    STAGE
} material_leaf;

typedef struct ROLE(substance, 0.4F) SUBJECT(pattern) material_shoot {
    material_leaf leaf MEANING("Leaf at its full size");
    packed_float2 tip PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Place of the tip of the stem, right and down");
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the stem runs back in from there");
    float bend PARAMETER(parameter_unit_per_meter, -50.0F, 50.0F, "Turn of the stem for each meter it runs back") USUAL(-3.0F, 3.0F);
    float length PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Length of the stem") USUAL(0.1F, 1.0F);
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of the stem at its tip") USUAL(0.0005F, 0.004F);
    float thickening PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Width it gains over the distance from the tip") USUAL(0.0F, 0.02F);
    float internode PARAMETER(parameter_unit_meter, 0.0005F, 1.0F, "Distance from one node that bears leaves to the next") USUAL(0.005F, 0.06F);
    float angle PARAMETER(parameter_unit_radian, 0.0F, 3.1416F, "Angle between a leaf and the stem toward the tip") USUAL(0.5F, 1.3F);
    uint32_t paired PARAMETER(parameter_unit_one, 0, 1, "Leaves that take turns on both sides at 0, two that face each other at every node at 1");
    float disorder PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Largest share a leaf departs by from its size, its place and its angle") USUAL(0.0F, 0.3F);
    uint32_t seed SEED("Draw of the leaves");
    field_response growth PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Size of a leaf over the full one, by nodes from the tip. Full where it holds no point") FOLLOWS(parameter_unit_one, 0.0F, 32.0F);
    field_response greening PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its chlorophyll it holds, by those nodes. All of it where it holds no point") FOLLOWS(parameter_unit_one, 0.0F, 32.0F);
    field_response lobing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the depth of its bays and teeth it reached, by those nodes. Full where it holds no point")
        FOLLOWS(parameter_unit_one, 0.0F, 32.0F);
    field_response grazing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the bites stated it took, by those nodes. All of them where it holds no point") FOLLOWS(parameter_unit_one, 0.0F, 32.0F);
    STAGE
} material_shoot;

#ifdef __METAL_VERSION__

struct Leaf_place {
    Dual<2> along;
    Dual<2> beside;
    Dual<2> run;
    Dual<2> margin;
    Dual<2> reach;
    Dual<2> outward;
    Dual<2> aside;
    Dual<2> behind;
    Dual<2> girth;
    float breadth;
    float size;
    uint sector;

    auto stalk(const float diameter) const -> Dual<2> { return max(abs(aside) - girth * (0.5F * diameter), behind); }
};

struct Vein_interval {
    Dual<2> below;
    Dual<2> above;
    uint name;

    template <typename Stands>
    static auto among(const Dual<2>& place, const uint stream, const Stands stands) -> Vein_interval {
        const float whole = metal::floor(place.value);
        const float index = whole + float(Dual<2>(stands(whole + 1.0F)).value <= place.value) - float(Dual<2>(stands(whole)).value > place.value);
        return {place - stands(index), place - stands(index + 1.0F), branch(stream, as_type<uint>(int(index)))};
    }

    static auto among(const Dual<2>& place, const uint stream, const float disorder) -> Vein_interval {
        return among(place, stream, [&](const float index) { return index + disorder * (unit_draws(int2(int(index), 0), stream).x - 0.5F); });
    }

    auto nearest() const -> Dual<2> { return select(below, above, -above.value < below.value); }

    auto share() const -> Dual<2> { return saturate(below / (below - above)); }
};

struct Vein_run {
    Vein_interval between;
    Dual<2> gap;
    Dual<2> followed;
    Dual<2> thinning;
    float rooted = 1.0F;
};

struct Leaf_veins {
    Dual<2> cover = 0.0F;
    Dual<2> rise = 0.0F;
    Dual<2> nearest = INFINITY;

    auto ending(const Dual<2>& beyond) const -> Leaf_veins {
        const Dual<2> left = shape_coverage(beyond);
        return {cover * left, rise * left, nearest};
    }

    friend auto operator+(const Leaf_veins& large, const Leaf_veins& small) -> Leaf_veins {
        const Dual<2> open = 1.0F - large.cover;
        return {large.cover + small.cover * open, large.rise + small.rise * open, min(large.nearest, small.nearest)};
    }
};

struct Leaf_net {
    Leaf_veins veins;
    Dual<2> share = 0.0F;
    Dual<2> cushion = 0.0F;
    float resolved = 0.0F;
    float fine = 0.0F;
    uint interval = 0U;
    uint areole = 0U;
};

struct Leaf_mark {
    Dual<2> rim = -INFINITY;
    Dual<2> cover = 0.0F;
    float halo = 0.0F;
};

struct Leaf_skin {
    shading::Stacked_light light;
    float4 fuzz;
    float bare MEANING("Share of the skin no wax, down or growth covers");
    Dual<2> rise = 0.0F;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [STEMS]

static inline auto arc_point(const float distance, const float turning) -> float2 {
    const float half_turn = 0.5F * distance * turning;
    const float2 chord = bearing(half_turn);
    return distance * safe_div(chord.y, half_turn, 1.0F) * chord;
}

static inline auto along_arc(const Dual<2>& along, const Dual<2>& across, const float turning) -> Dual_vector<2, 2> {
    constexpr float straightest = 1.0e-4F;
    const auto bent = [&] {
        const Dual<2> ahead = 1.0F - across * turning;
        const Dual<2> aside = along * turning;
        return Dual_vector<2, 2>{{{turn(ahead, aside) * (math_tau / turning), (2.0F * across - (squared(along) + squared(across)) * turning) / (length(ahead, aside) + 1.0F)}}};
    };
    return metal::abs(turning) > straightest ? bent() : Dual_vector<2, 2>{{{along, across}}};
}

static inline auto vein(const Dual<2>& away, const Dual<2>& diameter, const float pixel, const Dual<2>& gap = INFINITY, const Dual<2>& span = INFINITY) -> Leaf_veins {
    const Dual<2> radius = 0.5F * diameter;
    const Dual<2> seen = frequency_clamp(pixel / span);
    const float steepness = safe_div(metal::sqrt(M_PI_2_F), radius.value * gap.value);
    const auto drawn = [&]() -> Leaf_veins {
        const Dual<2> mean = min(metal::sqrt(M_PI_F) * radius / gap, 1.0F);
        const Dual<2> rise = (mix(mean, mound(away, radius, pixel), seen) + hidden(away, steepness, seen.value)) * diameter;
        return {mix(min(diameter / gap, 1.0F), outline_coverage(away, diameter), seen), rise, max(abs(away) - radius, 0.0F)};
    };
    return diameter.value > 0.0F ? drawn() : Leaf_veins{};
}

// --- [FORM]

inline auto material_leaf_form::stalk_end() const -> float2 { return arc_point(stalk, safe_div(stalk_bend, stalk)) * float2(-1.0F, 1.0F); }

[[gnu::always_inline]] inline auto material_leaf_form::laid(const Dual<2> along, const Dual<2> across) const -> Leaf_place {
    constexpr float finest = 1.0e-6F;
    const Blade_profile profile{widest, slimness};
    const float last = float(metal::clamp(lobes, 1U, uint(material_leaf_lobes)) - 1U);
    const float middle = 0.5F * last;
    const float nearest = metal::clamp(metal::rint(safe_div(metal::precise::atan2(across.value, along.value), spread) + middle), 0.0F, last);
    const auto sized = [&](const float index) { return last > 0.0F ? metal::powr(dwindling, metal::floor(metal::abs(index - middle))) : 1.0F; };
    const auto lobe = [&](const float index) {
        const float2 axis = bearing((index - middle) * spread);
        const float size = sized(index);
        return profile(along * axis.x + across * axis.y, across * axis.x - along * axis.y, length * size, last > 0.0F ? bow * size * metal::sign(index - middle) : bow);
    };
    const auto beside_it = [&](const float index) { return index >= 0.0F && index <= last ? lobe(index).margin(0.5F * width * sized(index)) : Dual<2>(INFINITY); };
    const Blade_shape own = lobe(nearest);
    const float size = sized(nearest);
    const Dual<2> lobed = min(own.margin(0.5F * width * size), min(beside_it(nearest - 1.0F), beside_it(nearest + 1.0F)));
    const float left = nearest - float(own.beside.value <= 0.0F);
    const bool webbed = webbing > 0.0F && left >= 0.0F && left < last;
    const Dual<2> margin = webbed ? min(lobed, ::length(along, across) - webbing * length * metal::min(sized(left), sized(left + 1.0F))) : lobed;
    const Dual<2> beside = abs(own.beside);
    const Dual<2> reach = max(beside - margin, finest);
    const auto stem = along_arc(-along, across, safe_div(stalk_bend, stalk));
    const Dual<2> girth = 1.0F + smoothstep(0.7F, 1.0F, safe_div(stem[0], stalk)) * stalk_foot;
    return {own.along, beside, own.run, margin, reach, saturate(beside / reach), stem[1], max(stem[0] - stalk, -stem[0]), girth, 0.5F * width * size, size, uint(left + 1.0F)};
}

[[gnu::always_inline]] inline auto material_leaf_form::cut(const Dual<2> margin, const Dual<2> reach, const Leaf_net& veins, const float pixel, const float spacing) const -> Dual<2> {
    const auto toothed = [&] {
        const float count = float(metal::max(teeth, 1U));
        const float seen = frequency_clamp(pixel * count / spacing);
        const Dual<2> place = veins.share * count;
        const float before = metal::min(metal::floor(place.value), count - 1.0F);
        const Dual<2> along = place - before;
        const float valley = 0.5F * (1.0F - hook);
        const float low = before > 0.0F ? lesser : 1.0F;
        const float high = before + 1.0F < count ? lesser : 1.0F;
        const Dual<2> height = max(max((1.0F - along / valley) * low, (along - valley) * (high / (1.0F - valley))), 0.0F);
        return margin - (height * seen + 0.5F * (1.0F - seen) * (1.0F + (count - 1.0F) * lesser) / count) * tooth;
    };
    const auto bayed = [&] {
        const float mean = metal::exp(2.0F * narrowing * M_LN2_F + 2.0F * log_gamma(1.0F + narrowing) - log_gamma(2.0F + 2.0F * narrowing));
        return reach * (powr(max(4.0F * veins.share * (1.0F - veins.share), 0x1p-10F), narrowing) * veins.resolved + mean * (1.0F - veins.resolved)) * notch;
    };
    const Dual<2> pointed = tooth > 0.0F ? toothed() : margin;
    return notch > 0.0F ? pointed + bayed() : pointed;
}

// --- [VENATION]

inline auto material_venation::coursed(const Leaf_place& blade) const -> Vein_run {
    const uint stream = branch(seed, blade.sector);
    const auto leaving = [&]() -> Vein_run {
        const float slope = 1.0F / metal::tan(angle);
        const Dual<2> lean = blade.beside * curl + slope;
        const Dual<2> climbed = blade.beside * (blade.beside * (0.5F * curl) + slope);
        const Dual<2> order = (blade.along - climbed) / spacing + 0.5F * alternation * float(blade.sector & 1U);
        const Dual<2> upright = 1.0F / sqrt(squared(lean) + 1.0F);
        const Vein_interval between = Vein_interval::among(order, stream, disorder);
        const Dual<2> followed = (blade.beside + lean * (between.below * spacing + climbed)) * upright;
        return {between, upright * spacing, followed, max(1.0F - blade.outward, 0.25F * looping), float(order.value > between.nearest().value)};
    };
    const auto parallel = [&]() -> Vein_run {
        const float count = metal::max(blade.breadth / spacing, 1.0F);
        return {Vein_interval::among(blade.outward * count, stream, disorder), blade.reach / count, blade.along, 1.0F - blade.run};
    };
    const auto forked = [&]() -> Vein_run {
        const Dual<2> radius = max(length(blade.along, blade.beside), 0x1p-20F);
        const Dual<2> level = log(radius / spacing) * M_LOG2E_F;
        const float generation = metal::floor(level.value);
        const Dual<2> grown = level - generation;
        const float cells = metal::exp2(generation + 1.0F);
        const auto stands = [&](const float index) {
            const float mirrored = index < 0.0F ? -1.0F - index : index;
            const float parent = metal::floor(0.5F * mirrored);
            const float start = 0.5F * disorder * unit_draws(int2(int(parent), int(generation)), seed).x;
            const Dual<2> center = mix(Dual<2>(2.0F * parent + 1.0F), Dual<2>(mirrored + 0.5F), smoothstep(start, start + 0.5F, grown));
            return index < 0.0F ? -center : center;
        };
        const Vein_interval between = Vein_interval::among(turn(blade.along, blade.beside) * (math_tau * cells), branch(stream, as_type<uint>(int(generation))), stands);
        return {between, radius / cells, radius, 1.0F};
    };
    switch (course) {
    case material_vein_course_side:
        return leaving();
    case material_vein_course_parallel:
        return parallel();
    case material_vein_course_forked:
        return forked();
    }
}

inline auto material_venation::sampled(const Surface_location at, const Leaf_place& blade) const -> Leaf_net {
    const float pixel = at.footprint();
    const Vein_run sides = coursed(blade);
    const Dual<2> share = sides.between.share();
    const Dual<2> domed = frequency_clamp(pixel / sides.gap);
    const Dual<2> girth = sqrt(sides.thinning) * (side * sides.rooted);
    const Dual<2> beside = sides.between.nearest() * sides.gap;
    const auto arched = [&] {
        const Dual<2> past = (blade.outward - 1.0F + looping * (1.0F - 2.4F * share * (1.0F - share))) * blade.reach;
        return vein(beside, girth * shape_coverage(past), pixel, sides.gap, sides.gap) + vein(past, 0.5F * side * metal::sqrt(looping), pixel, blade.reach, sides.gap);
    };
    const auto joined = [&] {
        const Dual<2> strayed = undulation(at, float3(rung), branch(seed, 32U)) * (disorder / farthest_deviation);
        const Vein_interval rungs = Vein_interval::among(sides.followed / rung + strayed, branch(sides.between.name, 3U), disorder);
        return vein(rungs.nearest() * rung, cross, pixel, rung, rung);
    };
    const Leaf_veins branches = looping > 0.0F && course == material_vein_course_side ? arched() : vein(beside, girth, pixel, sides.gap, sides.gap);
    const Leaf_veins larger = vein(blade.beside, sqrt(1.0F - blade.run) * (midrib * blade.size), pixel) + branches + (cross * rung > 0.0F ? joined() : Leaf_veins{});
    const Dual<2> cushion = share * (1.0F - share) * (4.0F * domed) + (1.0F - domed) * (2.0F / 3.0F) + hidden(sides.between.below, 16.0F / 3.0F, domed.value);
    const Leaf_net coarse{larger, share, cushion, domed.value, domed.value, sides.between.name, sides.between.name};
    const auto meshed = [&] {
        const Place<2, 2, true> cell{{{{blade.along * (1.0F / mesh), blade.beside * (1.0F / mesh)}}}, metal::float2x2(1.0F), int2(0), branch(seed, 16U + blade.sector), 0U};
        const Crack<2> wall = cracked(Cells<>{{}, 1.0F, 0.0F}, cell, meshes, ratio);
        const float kept = metal::powr(ratio, float(wall.generation));
        const Leaf_veins found = vein(wall.border * mesh, net * kept, pixel, mesh * kept / (2.0F * float(meshes)), mesh * kept);
        return with<&Leaf_net::veins, &Leaf_net::fine, &Leaf_net::areole>(
            coarse, larger + with<&Leaf_veins::nearest>(found, INFINITY), frequency_clamp(pixel / (mesh * metal::powr(ratio, float(meshes - 1U)))), wall.identity);
    };
    return meshes > 0U && mesh * net * ratio > 0.0F ? meshed() : coarse;
}

// --- [TISSUE]

inline auto material_leaf_tissue::pigment(const float mass) const -> Pigment {
    constexpr metal::float4x4 shorter(
        float4(12704.0F, 10537.0F, 6000.0F, 1361.0F), float4(29552.0F, 36098.0F, 21443.0F, 14201.0F), float4(7266.0F, 8346.0F, 9235.0F, 11719.0F), float4(0.8441F, 0.8493F, 0.7601F, 0.6994F));
    constexpr metal::float4x4 longer(
        float4(1307.0F, 3762.0F, 3757.0F, 8963.0F), float4(2692.0F, 0.0F, 0.0F, 0.0F), float4(13780.0F, 9718.0F, 3541.0F, 726.0F), float4(0.722F, 0.7412F, 0.62F, 0.3938F));
    constexpr float4 dry_shorter(3.8839F, 0.9731F, 0.4512F, 0.3764F);
    constexpr float4 dry_longer(0.3818F, 0.3889F, 0.3944F, 0.3895F);
    const float4 contents(chlorophyll, carotenoid, anthocyanin, browning);
    return {Band_spectrum(shorter * contents + mass * dry_shorter, longer * contents + mass * dry_longer), air / (1.0F - air)};
}

inline auto material_senescence::rank(const Surface_location at, const float guarded, const float outward, const uint field) const -> float {
    constexpr float held_back = 2.5F;
    const float late = held_back * metal::exp(-safe_div(guarded, guard, INFINITY));
    const float strayed = mottling * mottle > 0.0F ? mottling * wander(at.point, mottle, brownian, 1.0F, at.footprint(), field).standard().x : 0.0F;
    return normal_survival(inward * outward * outward - late - strayed);
}

inline auto material_variegation::passed(const float beside, const float inward, const Leaf_net& veins, const uint field) const -> float {
    const float uneven = 1.0F + flaming * veins.resolved * (2.0F * unit_draws(veins.interval, field, 7U).x - 1.0F);
    const float front = reach * uneven * (1.0F - tongues * (1.0F - veins.cushion.value));
    return reach > 0.0F ? metal::smoothstep(-0.1F, 0.1F, (front - (origin == material_variegation_origin_midrib ? beside : inward)) / reach) : 0.0F;
}

inline auto material_leaf_colony::grown(const Surface_location at, const Dual<2>& veins) const -> Leaf_mark {
    const auto spotted = [&]() -> Leaf_mark {
        const Dual<2> strayed = raggedness > 0.0F ? undulation(at, float3(0.35F * size), branch(seed, 1U)) * raggedness : Dual<2>();
        const Boolean_model law{.share = share, .size = size, .least = least, .stray = 2.0F * raggedness + safe_div(2.0F * halo, size * least)};
        const Leaf_mark found = boolean_fold<2>(
            law.within(boolean_visits, at),
            at,
            branch(seed, 2U),
            Leaf_mark{},
            [&](const Leaf_mark seen, const Boolean_element<2> mark) { return Leaf_mark{max(seen.rim, (1.0F + strayed - length(mark.local)) * mark.radius)}; },
            [&](const Leaf_mark prior, const Leaf_mark drawn, const Boolean_level sieve) {
                const Dual<2> area = drawn.rim.value > -INFINITY ? shape_coverage(-drawn.rim, fade) * sieve.seen : Dual<2>();
                return Leaf_mark{max(prior.rim, drawn.rim), prior.cover + (1.0F - prior.cover) * (area + sieve.covered())};
            });
        return {found.rim, found.cover * (1.0F - barred * veins), metal::saturate(1.0F + safe_div(found.rim.value, halo, float(found.rim.value > 0.0F) - 1.0F))};
    };
    return share * size > 0.0F ? spotted() : Leaf_mark{};
}

// --- [BLADE]

[[gnu::always_inline]] inline auto material_leaf::operator()(const Surface_state held) const -> Surface_state {
    const float2 heading = bearing(direction);
    const Dual<2> along = plane_axis(held.stock, heading) - metal::dot(float2(middle), heading) + 0.5F * form.length;
    const Dual<2> across = plane_axis(held.stock, float2(-heading.y, heading.x)) - metal::dot(float2(middle), float2(-heading.y, heading.x));
    const Surface_location at = Surface_location::of({{{along, across, Dual<2>()}}});
    const float pixel = at.footprint();
    const Leaf_place blade = form.laid(along, across);
    const Leaf_net net = blade.margin.value < form.tooth + pixel ? veins.sampled(at, blade) : Leaf_net{};
    const Dual<2> margin = form.cut(blade.margin, blade.reach, net, pixel, veins.spacing);
    const bool stalked = form.stalk * veins.midrib > 0.0F;
    const Leaf_veins stem = stalked ? vein(blade.aside, blade.girth * veins.midrib, pixel).ending(blade.behind) : Leaf_veins{};
    const Dual<2> edge = stalked ? min(margin, blade.stalk(veins.midrib)) : margin;

    const auto eaten = [&] {
        const float2 outward = planar_normal(at, margin);
        const auto nearby = [&](const Surface_location mark) {
            const float inland = -margin.value - metal::dot(outward, mark.point.xy - at.point.xy);
            return Dual<2>(metal::mix(1.0F, metal::saturate(1.0F - 2.0F * inland / bites.size), nibbling));
        };
        return bites.landed(at, 0.0F, nearby, 1.0F).pressed * shape_coverage(0.25F * bites.size - net.veins.nearest, pixel).value;
    };
    const Dual<2> bitten = bites.active() && margin.value < pixel ? eaten() : Dual<2>();
    const float rotten = metal::mix(skeleton, float(unit_draws(net.areole, veins.seed, 6U).x < skeleton), net.fine);
    const float standing = shape_coverage(margin).value * (1.0F - bitten.value) * (1.0F - rotten * (1.0F - net.veins.cover.value));
    const float occupied = metal::max(standing, stem.cover.value);
    const float stalk = safe_div(stem.cover.value, occupied);
    const float woody = metal::max(net.veins.cover.value, stalk);

    const auto found = collected<material_leaf_colonies>([&](const uint index) { return colonies[index].grown(at, net.veins.cover); });
    const Steps<material_leaf_colonies> each_colony{};
    const float order = senescence.rank(at, net.veins.nearest.value, blade.outward.value, branch(veins.seed, 1U));
    const float faded = fold(each_colony, senescence.passed(senescence.fading, order), [&](const uint index, const float before) { return metal::max(before, found[index].halo); });
    const Pigment grown = mix(living.pigment(mass), variegation.tissue.pigment(mass), variegation.passed(blade.beside.value, -margin.value, net, veins.seed));
    const Pigment aged = mix(mix(grown, turned.pigment(mass), faded), dead.pigment(mass), senescence.passed(senescence.dying, order));
    const Pigment infected =
        fold(each_colony, aged, [&](const uint index, const Pigment before) { return mix(before, colonies[index].tissue.pigment(mass), colonies[index].killing * found[index].cover.value); });
    const float veined = metal::max(1.0F + (upper.relief + lower.relief) * net.veins.rise.value / thickness, 0.0F);
    const float amount = metal::mix(veined, metal::max(stem.rise.value / thickness, 1.0F), stalk);
    const Pigment tissue = mix(infected, wood.pigment(mass), woody) * amount;

    const auto half_of = [&](const uint side) { return Pigment{tissue.absorption * (side > 0U ? 1.0F - palisade : palisade), tissue.scattering * (side > 0U ? spongy : 1.0F - spongy)}; };
    const auto veil = [](const float3 color, const float share) { return Pigment::from(color, share / (1.0F - share)); };
    const auto bloom = [&](const material_leaf_face side) { return veil(float3(side.covering), side.covered); };
    const uint far = 1U - beneath;
    const material_leaf_face face = beneath > 0U ? lower : upper;
    const material_leaf_face other = beneath > 0U ? upper : lower;
    const Leaf_skin bare{
        shading::Stacked_light{}.under(bloom(other)).under(half_of(far)).under(half_of(beneath)).under(bloom(face)), float4(float3(face.covering), face.covered * face.upright), 1.0F - face.covered
    };
    const Leaf_skin skin = fold(each_colony, bare, [&](const uint index, const Leaf_skin before) {
        const material_leaf_colony own = colonies[index];
        const float threads = own.growth * found[index].cover.value;
        const float3 color(own.color);
        return Leaf_skin{
            before.light.under(veil(color, threads)), threads > before.fuzz.a ? float4(color, threads) : before.fuzz, before.bare * (1.0F - threads), before.rise + found[index].cover * own.relief
        };
    });
    const auto formed = with<&metal_surface_properties::ior,
        &metal_surface_properties::roughness,
        &metal_surface_properties::opacity,
        &metal_surface_properties::thickness,
        &metal_surface_properties::fuzz,
        &metal_surface_properties::fuzz_roughness>(
        shading::lit_through(dielectric_surface(), skin.light), ior, metal::mix(1.0F, face.roughness, skin.bare), occupied, thickness * amount, skin.fuzz, 0.3F);

    const Dual<2> waved = form.ripple > 0.0F ? undulation(at, float3(form.wavelength), branch(veins.seed, 8U)) * form.ripple : Dual<2>();
    const Dual<2> cupped = (squared(blade.outward) * (waved + form.cup) + net.cushion * form.quilting) * (1.0F - 2.0F * float(beneath)) + net.veins.rise * face.relief;
    const auto kind = skin.bare < 0.75F * bare.bare ? material_leaf_constituent_growth : woody > 0.5F ? material_leaf_constituent_vein : material_leaf_constituent_blade;
    return held.with<&Surface_state::surface, &Surface_state::edge, &Surface_state::constituent>(formed, bitten.value > 0.0F ? max(edge, (bitten - 0.5F) * pixel) : edge, uint(kind))
        .raised((stalk > 0.5F ? 0.5F * stem.rise : cupped) + skin.rise);
}

// --- [SHOOT]

[[gnu::always_inline]] inline auto material_shoot::operator()(const Surface_state held) const -> Surface_state {
    const float2 heading = bearing(direction);
    const float2 aside(-heading.y, heading.x);
    const Dual<2> back = plane_axis(held.stock, heading) - metal::dot(float2(tip), heading);
    const Dual<2> across = plane_axis(held.stock, aside) - metal::dot(float2(tip), aside);
    const float pixel = held.stock.footprint();
    const auto stem = along_arc(back, across, bend);
    const Leaf_veins twig = vein(stem[1], width + thickening * max(stem[0], 0.0F), pixel).ending(max(-stem[0], stem[0] - length));
    const auto rind = shading::lit_through(dielectric_surface(), shading::Stacked_light{}.under(leaf.wood.pigment(leaf.mass) * metal::max(twig.rise.value / leaf.thickness, 1.0F)));
    const auto bark =
        with<&metal_surface_properties::opacity, &metal_surface_properties::roughness, &metal_surface_properties::thickness>(rind, twig.cover.value, leaf.upper.roughness, twig.rise.value);
    const Surface_state bare = held.with<&Surface_state::surface>(bark).raised(0.5F * twig.rise);

    const uint nodes = Steps<material_shoot_nodes>(length / internode).count;
    const float2 end = leaf.form.stalk_end();
    const float span = leaf.form.stalk + leaf.form.length + 0.5F * leaf.form.width;
    const auto answered = [](const field_response answer, const float node) { return answer.knots.count > 0U ? metal::saturate(answer(node).x) : 1.0F; };
    return fold(Steps<2U * material_shoot_nodes>(2U * nodes), bare, [&](const uint index, const Surface_state under) -> Surface_state {
        const uint node = nodes - 1U - index / 2U;
        const uint side = index & 1U;
        const uint name = branch(branch(seed, node), side);
        const float4 stray = disorder * (2.0F * unit_draws(name) - 1.0F);
        const float place = float(node);
        const float size = answered(growth, place) * (1.0F - 0.5F * (disorder + stray.x));
        const float distance = internode * (place + 0.5F + 0.5F * stray.y);
        const float2 foot = arc_point(distance, bend);
        const float2 way = -bearing(distance * bend - (side > 0U ? angle : -angle) * (1.0F + 0.5F * stray.z));
        const Dual<2> beyond = (back - foot.x) * (1.0F / size);
        const Dual<2> beside = (across - foot.y) * (1.0F / size);
        const auto grown = [&] {
            const float lobed = answered(lobing, place);
            const auto form = with<&material_leaf_form::notch, &material_leaf_form::webbing, &material_leaf_form::tooth>(
                leaf.form, leaf.form.notch * lobed, metal::mix(1.0F, leaf.form.webbing, lobed), leaf.form.tooth * lobed);
            const auto own = with<&material_leaf::form, &material_leaf::veins, &material_leaf::living, &material_leaf::bites, &material_leaf::middle, &material_leaf::direction>(leaf,
                form,
                with<&material_venation::seed>(leaf.veins, branch(leaf.veins.seed, name)),
                with<&material_leaf_tissue::chlorophyll>(leaf.living, leaf.living.chlorophyll * answered(greening, place)),
                with<&material_marks::share, &material_marks::seed>(leaf.bites, leaf.bites.share * answered(grazing, place), branch(leaf.bites.seed, name)),
                float2(0.5F * form.length, 0.0F),
                0.0F);
            const auto local = Surface_location::of({{{beyond * way.x + beside * way.y + end.x, beside * way.x - beyond * way.y + end.y, Dual<2>()}}});
            const Surface_state top = own(held.with<&Surface_state::stock, &Surface_state::height, &Surface_state::coat>(local, Dual<2>(), Dual<2>()));
            const float open = 1.0F - under.surface.opacity;
            const shading::Sheet behind = shading::sheet_light(under.surface) * float3(1.0F - open) + shading::Sheet{float3(0.0F), float3(open)};
            const auto through = with<&metal_surface_properties::opacity>(shading::lit_through(top.surface, laid_over(shading::sheet_light(top.surface), behind)), 1.0F);
            const Dual<2> rise = under.coat + top.height * size + leaf.thickness;
            const Dual<2> outline = top.edge * size;
            const Surface_state leafed = top.with<&Surface_state::surface,
                &Surface_state::stock,
                &Surface_state::height,
                &Surface_state::coat,
                &Surface_state::edge,
                &Surface_state::contact,
                &Surface_state::element,
                &Surface_state::part>(through, held.stock, rise, rise, outline, 0.0F, name, node + 1U);
            return covered(under, leafed, with<&Dual<2>::value>(shape_coverage(outline), top.surface.opacity));
        };
        const bool stands = size > 0.0F && (paired > 0U || (node & 1U) == side);
        return stands && metal::length(float2(beyond.value, beside.value)) < span + pixel / size ? grown() : under;
    });
}

#endif
