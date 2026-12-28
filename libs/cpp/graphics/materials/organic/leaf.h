#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/blades.h"
#include "graphics/materials/structure/ridges.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/cellular.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/diffuse.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_leaf_lobes = 9, material_leaf_meshes = 4, material_leaf_colonies = 2 };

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

typedef struct material_leaf_outline {
    packed_float2 foot PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Place where the blade meets its stalk");
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction from there to the tip");
    float length PARAMETER(parameter_unit_meter, 0.001F, 5.0F, "Length of the blade, or of its middle lobe") USUAL(0.02F, 0.3F);
    float width PARAMETER(parameter_unit_meter, 0.001F, 5.0F, "Greatest width of the blade, or of its middle lobe") USUAL(0.01F, 0.2F);
    float widest PARAMETER(parameter_unit_one, 0.05F, 0.95F, "Place of that width over the length") USUAL(0.2F, 0.8F);
    float slimness PARAMETER(parameter_unit_one, 0.1F, 4.0F, "Round ends below 1, drawn-out ones above") USUAL(0.5F, 1.5F);
    float bow PARAMETER(parameter_unit_meter, -1.0F, 1.0F, "Sideways bend of the midrib at half its length");
    float stalk PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Length of the stalk, 0 for none");
    float stalk_bend PARAMETER(parameter_unit_radian, -1.5708F, 1.5708F, "Turn of the stalk from the blade to the twig, 0 for a straight one") USUAL(-0.7F, 0.7F);
    float stalk_foot PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Further thickness of the stalk where it left the twig, over that of its middle") USUAL(0.0F, 1.5F);
    uint32_t lobes PARAMETER(parameter_unit_one, 1, material_leaf_lobes, "Lobes that spread from the foot, each around a main vein of its own, 1 for an undivided blade");
    float spread PARAMETER(parameter_unit_radian, 0.0F, 1.5F, "Angle between one lobe and the next") USUAL(0.5F, 1.0F);
    float dwindling PARAMETER(parameter_unit_one, 0.1F, 1.0F, "Size a lobe keeps of the one inside it") USUAL(0.5F, 0.95F);
    float webbing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Length up to which the blade fills the bay between two lobes, over that of the shorter one") USUAL(0.2F, 0.8F);
    float notch PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Depth of the bays between two side veins over the width there, as in oak") USUAL(0.0F, 0.7F);
    float narrowing PARAMETER(parameter_unit_one, 0.25F, 8.0F, "Wide bays with pointed lobes below 1, narrow bays with round lobes above") USUAL(0.5F, 3.0F);
    float tooth PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height of the tooth where a side vein meets the margin, 0 for a smooth one") USUAL(0.0F, 0.005F);
    uint32_t teeth PARAMETER(parameter_unit_one, 1, 16, "Teeth from one side vein to the next");
    float lesser PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Height of the teeth between side veins over that of the one at a vein");
    float hook PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Teeth even on both sides at 0, bent toward the tip like those of a saw near 1") USUAL(0.0F, 0.9F);
#ifdef __METAL_VERSION__
    auto laid(const Surface_location at) const -> struct Leaf_place;

    auto stalk_swing() const -> float { return safe_div(metal::sin(0.5F * stalk_bend) * metal::sin(0.5F * stalk_bend), 0.5F * metal::abs(stalk_bend)) * stalk; }

    auto serrated(const Dual<2> share, const float seen) const -> Dual<2>;

    auto indented(const Dual<2> share, const float seen) const -> Dual<2>;
#endif
} material_leaf_outline;

typedef struct material_venation {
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
    uint32_t seed MEANING("Draw of the veins");
#ifdef __METAL_VERSION__
    auto coursed(const struct Leaf_place blade) const -> struct Vein_run;

    auto sampled(const Surface_location at, const struct Leaf_place blade) const -> struct Leaf_net;
#endif
} material_venation;

typedef struct material_leaf_form {
    float cup PARAMETER(parameter_unit_meter, -0.5F, 0.5F, "Height of the margins above the main veins, below 0 for margins that hang") USUAL(-0.01F, 0.03F);
    float ripple PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Height of the waves along the margin") USUAL(0.0F, 0.01F);
    float wavelength PARAMETER(parameter_unit_meter, 0.001F, 1.0F, "Distance from wave to wave") USUAL(0.01F, 0.1F);
    float quilting PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Rise of the blade between side veins above its veins, seen from above") USUAL(0.0F, 0.002F);
} material_leaf_form;

// --- [TISSUE]

typedef struct material_leaf_tissue {
    float chlorophyll PARAMETER(parameter_unit_kilogram_per_square_meter, 0.0F, 0.002F, "Chlorophyll in a square meter of blade") USUAL(0.0F, 0.0008F);
    float carotenoid PARAMETER(parameter_unit_kilogram_per_square_meter, 0.0F, 0.001F, "Yellow carotenoids in a square meter of blade") USUAL(0.0F, 0.0002F);
    float anthocyanin PARAMETER(parameter_unit_kilogram_per_square_meter, 0.0F, 0.002F, "Red anthocyanins in a square meter of blade") USUAL(0.0F, 0.0003F);
    float browning PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Tannins of dead tissue, 1 for the brown of a fallen leaf") USUAL(0.0F, 2.0F);
    float air PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Share of light the air between its cells turns back where no pigment takes any") USUAL(0.35F, 0.75F);
} material_leaf_tissue;

typedef struct material_variegation {
    material_leaf_tissue tissue MEANING("Tissue without green");
    material_variegation_origin origin MEANING("Border it spreads from");
    float reach PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Distance from that border it spreads, 0 for none") USUAL(0.0F, 0.05F);
    float flaming PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far that distance differs from one side vein to the next");
    float tongues PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that distance it falls short beside a side vein, 0 for an even front and 1 for tongues between veins");
#ifdef __METAL_VERSION__
    auto passed(const Dual<2> beside, const Dual<2> edge, const struct Leaf_net veins, const uint field) const -> float;
#endif
} material_variegation;

typedef struct material_leaf_face {
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the bare skin");
    float relief PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Rise of a vein out of this face over its diameter, negative for a furrow");
    packed_float3 covering COLOR("Color of the wax or the down on it, linear Rec.709");
    float covered PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Share of light that wax or down turns back before it reaches the skin") USUAL(0.0F, 0.5F);
    float upright PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Crystals of wax at 0, standing hairs at 1");
} material_leaf_face;

// --- [CHANGE]

typedef struct material_senescence {
    float fading PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the blade that has lost its green");
    float dying PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of it that has dried and died");
    float softness PARAMETER(parameter_unit_one, 0.01F, 1.0F, "Share of that change a place passes through at once, sharp fronts near 0") USUAL(0.05F, 0.6F);
    float guard PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance from the larger veins over which green lasts") USUAL(0.0F, 0.004F);
    float inward PARAMETER(parameter_unit_one, 0.0F, 4.0F, "How far the margin turns ahead of the middle, in deviations between places") USUAL(0.0F, 2.0F);
    float mottling PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Difference between places, in the same deviations") USUAL(0.2F, 1.5F);
    float mottle PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Size of such a place") USUAL(0.005F, 0.05F);
#ifdef __METAL_VERSION__
    auto rank(const Surface_location at, const struct Leaf_net veins, const float outward, const uint field) const -> float;

    auto passed(const float share, const float order) const -> float { return smootherstep(metal::saturate((share * (1.0F + softness) - order) / softness)); }
#endif
} material_senescence;

typedef struct material_leaf_colony {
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
    uint32_t seed MEANING("Draw of the colonies");
} material_leaf_colony;

typedef struct material_leaf_damage {
    float grazing PARAMETER(parameter_unit_one, 0.0F, 0.8F, "Share of the blade eaten between veins");
    float bite PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Diameter of the largest hole bitten through the blade") USUAL(0.001F, 0.015F);
    float nibbling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Holes anywhere at 0, bites that start from the margin at 1");
    float skeleton PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the tissue between the finest veins that has rotted away");
} material_leaf_damage;

typedef struct ROLE(substance, 0.25F) material_leaf {
    material_leaf_outline outline;
    material_venation veins;
    material_leaf_form form;
    material_leaf_face faces MEANING("Upper face and lower face")[2];
    material_leaf_tissue living MEANING("Tissue of the growing blade");
    material_leaf_tissue turned MEANING("Tissue once its green has gone");
    material_leaf_tissue dead MEANING("Tissue that has dried");
    material_leaf_tissue wood MEANING("Tissue of the veins and the stalk");
    float mass PARAMETER(parameter_unit_kilogram_per_square_meter, 0.0F, 0.5F, "Dry matter in a square meter of blade") USUAL(0.03F, 0.15F);
    float thickness PARAMETER(parameter_unit_meter, 0.00005F, 0.01F, "Thickness of the blade between its veins") USUAL(0.0001F, 0.0005F);
    float palisade PARAMETER(parameter_unit_one, 0.5F, 1.0F, "Share of the pigment in the upper half, 0.5 for a blade alike on both faces") USUAL(0.5F, 0.95F);
    float spongy PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the air between cells in the lower half, more giving a paler lower face") USUAL(0.5F, 1.0F);
    float ior PARAMETER(parameter_unit_one, 1.0F, 2.0F, "Refractive index of the skin") USUAL(1.4F, 1.5F);
    material_variegation variegation MEANING("Sectors that never made green");
    material_senescence senescence MEANING("Order in which the blade turns");
    material_leaf_colony colonies MEANING("Mildew, rust, spots and galls")[material_leaf_colonies];
    material_leaf_damage damage MEANING("What has eaten or rotted it");
    uint32_t beneath PARAMETER(parameter_unit_one, 0, 1, "The upper face at 0, the lower at 1");
    STAGE
} material_leaf;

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

    static auto among(const Dual<2> place, const float disorder, const uint stream) -> Vein_interval {
        const auto stands = [&](const int index) { return float(index) + disorder * (unit_draws(int2(index, 0), stream).x - 0.5F); };
        const int whole = int(metal::floor(place.value));
        const int index = whole + int(stands(whole + 1) <= place.value) - int(stands(whole) > place.value);
        return {place - stands(index), place - stands(index + 1), branch(stream, as_type<uint>(index))};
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

    friend auto operator+(const Leaf_veins large, const Leaf_veins small) -> Leaf_veins {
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

struct Leaf_light {
    Band_spectrum above;
    Band_spectrum beneath;
    Band_spectrum passed;

    static auto of(const Band_spectrum absorption, const Band_spectrum scattering) -> Leaf_light {
        const Band_spectrum returned = absorption.mapped(scattering, [](const float4 taken, const float4 turned) { return kubelka_munk_reflectance(taken, turned, float4(0.0F)); });
        return {returned, returned, absorption.mapped(scattering, [](const float4 taken, const float4 turned) { return kubelka_munk_transmittance(taken, turned); })};
    }

    static auto covering(const float3 color, const float share) -> Leaf_light {
        const float turned = share / (1.0F - share);
        return of(Band_spectrum::reflecting(color).mapped([&](const float4 seen) { return kubelka_munk_ratio(seen) * turned; }), turned);
    }

    auto over(const Leaf_light lower) const -> Leaf_light {
        const Band_spectrum trapped = Band_spectrum(1.0F) / (Band_spectrum(1.0F) - beneath * lower.above);
        return {above + passed * passed * lower.above * trapped, lower.beneath + lower.passed * lower.passed * beneath * trapped, passed * lower.passed * trapped};
    }

    auto seen(const uint face) const -> shading::Sheet { return {(face > 0U ? beneath : above).color(), passed.color()}; }
};

struct Leaf_mark {
    Dual<2> rim = -INFINITY;
    Dual<2> cover = 0.0F;
};

struct Leaf_change {
    material_leaf_tissue tissue;
    float3 color = 0.0F;
    float growth = 0.0F;
    float changed = 0.0F;
    float paled = 0.0F;
    Dual<2> rise = 0.0F;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [OUTLINE]

inline auto material_leaf_outline::laid(const Surface_location at) const -> Leaf_place {
    constexpr float finest = 1.0e-6F;

    struct Lobed {
        Blade_shape own;
        Dual<2> margin;
        float size;
    };

    const float2 heading = bearing(direction);
    const float2 aside(-heading.y, heading.x);
    const Dual<2> along = plane_axis(at, heading) - metal::dot(float2(foot), heading);
    const Dual<2> across = plane_axis(at, aside) - metal::dot(float2(foot), aside);
    const Blade_profile profile{widest, slimness};
    const float last = float(metal::clamp(lobes, 1U, uint(material_leaf_lobes)) - 1U);
    const float middle = 0.5F * last;
    const float nearest = metal::clamp(metal::rint(safe_div(metal::precise::atan2(across.value, along.value), spread) + middle), 0.0F, last);
    const auto sized = [&](const float index) { return metal::powr(dwindling, metal::floor(metal::abs(index - middle))); };
    const auto lobe = [&](const float index) -> Lobed {
        const float2 axis = bearing((index - middle) * spread);
        const float size = sized(index);
        const Blade_shape shape = profile(along * axis.x + across * axis.y, across * axis.x - along * axis.y, length * size, last > 0.0F ? bow * size * metal::sign(index - middle) : bow);
        return {shape, shape.margin(0.5F * width * size), size};
    };
    const Lobed blade = fold(Steps<2U>(last > 0.0F ? 2U : 0U), lobe(nearest), [&](const uint side, const Lobed held) {
        const float index = nearest + 2.0F * float(side) - 1.0F;
        return index >= 0.0F && index <= last ? Lobed{held.own, min(held.margin, lobe(index).margin), held.size} : held;
    });
    const float left = nearest - float(blade.own.beside.value <= 0.0F);
    const auto webbed = [&] { return min(blade.margin, ::length(along, across) - webbing * length * metal::min(sized(left), sized(left + 1.0F))); };
    const Dual<2> margin = webbing > 0.0F && left >= 0.0F && left < last ? webbed() : blade.margin;
    const Dual<2> beside = abs(blade.own.beside);
    const Dual<2> reach = max(beside - margin, finest);
    const auto bent = [&] {
        const float turning = stalk_bend / stalk;
        const Dual<2> ahead = 1.0F - across * turning;
        const Dual<2> behind = along * -turning;
        const Dual<2> offset = (2.0F * across - (squared(along) + squared(across)) * turning) / (::length(ahead, behind) + 1.0F);
        return Dual_vector<2, 2>{{{offset, turn(ahead, behind) * (math_tau / turning)}}};
    };
    const Dual_vector<2, 2> stem = metal::abs(stalk_bend) * stalk > finest ? bent() : Dual_vector<2, 2>{{{across, -along}}};
    const Dual<2> girth = 1.0F + smoothstep(0.7F, 1.0F, safe_div(stem[1], stalk)) * stalk_foot;
    return {blade.own.along, beside, blade.own.run, margin, reach, saturate(beside / reach), stem[0], max(stem[1] - stalk, -stem[1]), girth, 0.5F * width * blade.size, blade.size, uint(left + 1.0F)};
}

inline auto material_leaf_outline::serrated(const Dual<2> share, const float seen) const -> Dual<2> {
    const float count = float(metal::max(teeth, 1U));
    const Dual<2> place = share * count;
    const float before = metal::min(metal::floor(place.value), count - 1.0F);
    const Dual<2> along = place - before;
    const float valley = 0.5F * (1.0F - hook);
    const float low = before > 0.0F ? lesser : 1.0F;
    const float high = before + 1.0F < count ? lesser : 1.0F;
    const Dual<2> cut = max(max((1.0F - along / valley) * low, (along - valley) * (high / (1.0F - valley))), 0.0F);
    return cut * seen + (0.5F * (1.0F - seen) * (1.0F + (count - 1.0F) * lesser) / count);
}

inline auto material_leaf_outline::indented(const Dual<2> share, const float seen) const -> Dual<2> {
    const float mean = metal::exp(2.0F * narrowing * M_LN2_F + 2.0F * log_gamma(1.0F + narrowing) - log_gamma(2.0F + 2.0F * narrowing));
    return powr(max(4.0F * share * (1.0F - share), 0x1p-10F), narrowing) * seen + mean * (1.0F - seen);
}

// --- [VENATION]

inline auto material_venation::coursed(const Leaf_place blade) const -> Vein_run {
    const uint stream = branch(seed, blade.sector);
    const auto leaving = [&]() -> Vein_run {
        const float slope = 1.0F / metal::tan(angle);
        const Dual<2> lean = blade.beside * curl + slope;
        const Dual<2> climbed = blade.beside * (blade.beside * (0.5F * curl) + slope);
        const Dual<2> order = (blade.along - climbed) / spacing + 0.5F * alternation * float(blade.sector & 1U);
        const Dual<2> upright = 1.0F / sqrt(squared(lean) + 1.0F);
        const Vein_interval between = Vein_interval::among(order, disorder, stream);
        return {
            between, upright * spacing, (blade.beside + lean * (between.below * spacing + climbed)) * upright, max(1.0F - blade.outward, 0.25F * looping), float(order.value > between.nearest().value)
        };
    };
    const auto parallel = [&]() -> Vein_run {
        const float count = metal::max(blade.breadth / spacing, 1.0F);
        return {Vein_interval::among(blade.outward * count, disorder, stream), blade.reach / count, blade.along, 1.0F - blade.run};
    };
    const auto forked = [&]() -> Vein_run {
        const Dual<2> radius = max(::length(blade.along, blade.beside), 0x1p-20F);
        const Dual<2> level = log(radius / spacing) * M_LOG2E_F;
        const float generation = metal::floor(level.value);
        const Dual<2> grown = level - generation;
        const float cells = metal::exp2(generation + 1.0F);
        const Dual<2> place = turn(blade.along, blade.beside) * (math_tau * cells);
        const auto stands = [&](const float index) {
            const float mirrored = index < 0.0F ? -1.0F - index : index;
            const float parent = metal::floor(0.5F * mirrored);
            const float start = 0.5F * disorder * unit_draws(int2(int(parent), int(generation)), seed).x;
            const Dual<2> center = mix(Dual<2>(2.0F * parent + 1.0F), Dual<2>(mirrored + 0.5F), smoothstep(start, start + 0.5F, grown));
            return index < 0.0F ? -center : center;
        };
        const float own = metal::floor(place.value);
        const Dual<2> near = place - stands(own);
        const Dual<2> other = place - stands(near.value < 0.0F ? own - 1.0F : own + 1.0F);
        return {
            {select(near, other, near.value < 0.0F), select(other, near, near.value < 0.0F), branch(stream, as_type<uint>(int(own)) + uint(int(generation) + 64) * 4096U)}, radius / cells, radius, 1.0F
        };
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

inline auto material_venation::sampled(const Surface_location at, const Leaf_place blade) const -> Leaf_net {
    const float pixel = at.footprint();
    const auto run = [&](const Dual<2> away, const Dual<2> diameter, const Dual<2> gap, const Dual<2> span) {
        const Dual<2> radius = 0.5F * diameter;
        const Dual<2> seen = frequency_clamp(pixel / span);
        const float steepness = safe_div(metal::sqrt(M_PI_2_F), radius.value * gap.value);
        const Dual<2> mean = min(metal::sqrt(M_PI_F) * radius / gap, 1.0F);
        return diameter.value > 0.0F
                   ? Leaf_veins{mix(min(diameter / gap, 1.0F), outline_coverage(away, 2.0F * radius), seen), (mix(mean, mound(away, radius, pixel), seen) + hidden(away, steepness, seen.value)) * diameter, max(abs(away) - radius, 0.0F)}
                   : Leaf_veins{};
    };
    const Leaf_veins rib = run(blade.beside, sqrt(1.0F - blade.run) * (midrib * blade.size), INFINITY, INFINITY);
    const Vein_run sides = coursed(blade);
    const Dual<2> share = sides.between.share();
    const Dual<2> domed = frequency_clamp(pixel / sides.gap);
    const bool looped = looping > 0.0F && course == material_vein_course_side;
    const Dual<2> past = (blade.outward - 1.0F + looping * (1.0F - 2.4F * share * (1.0F - share))) * blade.reach;
    const Dual<2> girth = sqrt(sides.thinning) * (side * sides.rooted);
    const Leaf_veins branches = run(sides.between.nearest() * sides.gap, looped ? girth * shape_coverage(past) : girth, sides.gap, sides.gap);
    const Leaf_veins arches = looped ? run(past, 0.5F * side * metal::sqrt(looping), blade.reach, sides.gap) : Leaf_veins{};
    const auto joined = [&] {
        const Dual<2> strayed = undulation(at, float3(rung), branch(seed, 32U)) * (disorder / farthest_deviation);
        const Vein_interval rungs = Vein_interval::among(sides.followed / rung + strayed, disorder, branch(sides.between.name, 3U));
        return run(rungs.nearest() * rung, cross, rung, rung);
    };
    const Leaf_veins larger = rib + branches + arches + (cross * rung > 0.0F ? joined() : Leaf_veins{});
    const Leaf_net coarse{
        larger,
        share,
        share * (1.0F - share) * (4.0F * domed) + (1.0F - domed) * (2.0F / 3.0F) + hidden(sides.between.below, 16.0F / 3.0F, domed.value),
        domed.value,
        domed.value,
        sides.between.name,
        sides.between.name
    };
    const auto meshed = [&] {
        const Place<2, 2, true> cell{{{{blade.along * (1.0F / mesh), blade.beside * (1.0F / mesh)}}}, metal::float2x2(1.0F), int2(0), branch(seed, 16U + blade.sector), 0U};
        const Crack<2> wall = cracked(Cells<>{{}, 1.0F, 0.0F}, cell, meshes, ratio);
        const float kept = metal::powr(ratio, float(wall.generation));
        const Leaf_veins found = run(wall.border * mesh, net * kept, mesh * kept / (2.0F * float(meshes)), mesh * kept);
        return with<&Leaf_net::veins, &Leaf_net::fine, &Leaf_net::areole>(
            coarse, larger + with<&Leaf_veins::nearest>(found, INFINITY), frequency_clamp(pixel / (mesh * metal::powr(ratio, float(meshes - 1U)))), wall.identity);
    };
    return meshes > 0U && mesh * net * ratio > 0.0F ? meshed() : coarse;
}

// --- [CHANGE]

inline auto material_senescence::rank(const Surface_location at, const Leaf_net veins, const float outward, const uint field) const -> float {
    constexpr float held_back = 2.5F;
    const float late = held_back * metal::exp(-safe_div(veins.veins.nearest.value, guard, INFINITY));
    const float strayed = mottling * mottle > 0.0F ? mottling * wander(at.point, mottle, brownian, 1.0F, at.footprint(), field).standard().x : 0.0F;
    return normal_survival(inward * outward * outward - late - strayed);
}

static inline auto mixed(const material_leaf_tissue first, const material_leaf_tissue second, const float share) -> material_leaf_tissue {
    const auto between = [&](const float a, const float b) { return metal::mix(a, b, share); };
    return {
        between(first.chlorophyll, second.chlorophyll),
        between(first.carotenoid, second.carotenoid),
        between(first.anthocyanin, second.anthocyanin),
        between(first.browning, second.browning),
        between(first.air, second.air)
    };
}

inline auto material_variegation::passed(const Dual<2> beside, const Dual<2> edge, const Leaf_net veins, const uint field) const -> float {
    const float uneven = 1.0F + flaming * veins.resolved * (2.0F * unit_draws(veins.interval, field, 7U).x - 1.0F);
    const float front = reach * uneven * (1.0F - tongues * (1.0F - veins.cushion.value));
    const float away = origin == material_variegation_origin_midrib ? beside.value : -edge.value;
    return reach > 0.0F ? metal::smoothstep(-0.1F, 0.1F, (front - away) / reach) : 0.0F;
}

static inline auto spread_over(const Leaf_change held, const material_leaf_colony colony, const Surface_location at, const Leaf_net net) -> Leaf_change {
    const auto infected = [&] {
        const Dual<2> strayed = colony.raggedness > 0.0F ? undulation(at, float3(0.35F * colony.size), branch(colony.seed, 1U)) * colony.raggedness : Dual<2>();
        const Boolean_model law{.share = colony.share, .size = colony.size, .least = colony.least, .stray = 2.0F * colony.raggedness + safe_div(2.0F * colony.halo, colony.size * colony.least)};
        const Leaf_mark found = boolean_fold<2>(
            law.within(boolean_visits, at),
            at,
            branch(colony.seed, 2U),
            Leaf_mark{},
            [&](const Leaf_mark seen, const Boolean_element<2> mark) { return Leaf_mark{max(seen.rim, (1.0F + strayed - length(mark.local)) * mark.radius)}; },
            [&](const Leaf_mark prior, const Leaf_mark drawn, const Boolean_level sieve) {
                const Dual<2> cover = drawn.rim.value > -INFINITY ? shape_coverage(-drawn.rim, colony.fade) * sieve.seen : Dual<2>();
                return Leaf_mark{max(prior.rim, drawn.rim), prior.cover + (1.0F - prior.cover) * (cover + sieve.covered())};
            });
        const Dual<2> cover = found.cover * (1.0F - colony.barred * net.veins.cover);
        const float growth = colony.growth * cover.value;
        const float joined = held.growth + growth * (1.0F - held.growth);
        const float changed = colony.killing * cover.value;
        return Leaf_change{
            mixed(held.tissue, colony.tissue, safe_div(changed, changed + held.changed * (1.0F - changed))),
            metal::mix(held.color, float3(colony.color), safe_div(growth, joined)),
            joined,
            held.changed + changed * (1.0F - held.changed),
            metal::max(held.paled, metal::saturate(1.0F + safe_div(found.rim.value, colony.halo, float(found.rim.value > 0.0F) - 1.0F))),
            held.rise + cover * colony.relief
        };
    };
    return colony.share * colony.size > 0.0F ? infected() : held;
}

// --- [LIGHT_THROUGH_TISSUE]

static inline auto tissue_light(const material_leaf_tissue tissue, const float mass, const float palisade, const float spongy, const float amount) -> Leaf_light {
    constexpr metal::float4x4 shorter(
        float4(12704.0F, 10537.0F, 6000.0F, 1361.0F), float4(29552.0F, 36098.0F, 21443.0F, 14201.0F), float4(7266.0F, 8346.0F, 9235.0F, 11719.0F), float4(0.8441F, 0.8493F, 0.7601F, 0.6994F));
    constexpr metal::float4x4 longer(
        float4(1307.0F, 3762.0F, 3757.0F, 8963.0F), float4(2692.0F, 0.0F, 0.0F, 0.0F), float4(13780.0F, 9718.0F, 3541.0F, 726.0F), float4(0.722F, 0.7412F, 0.62F, 0.3938F));
    constexpr float4 dry_shorter(3.8839F, 0.9731F, 0.4512F, 0.3764F);
    constexpr float4 dry_longer(0.3818F, 0.3889F, 0.3944F, 0.3895F);
    const float4 contents(tissue.chlorophyll, tissue.carotenoid, tissue.anthocyanin, tissue.browning);
    const Band_spectrum taken = Band_spectrum(shorter * contents + mass * dry_shorter, longer * contents + mass * dry_longer) * amount;
    const float turned = amount * tissue.air / (1.0F - tissue.air);
    return Leaf_light::of(taken * palisade, turned * (1.0F - spongy)).over(Leaf_light::of(taken * (1.0F - palisade), turned * spongy));
}

static inline auto shade_leaf_tissue(const metal_surface_properties surface, const Leaf_light tissue, const uint face) -> metal_surface_properties {
    const shading::Sheet light = tissue.seen(face);
    const float returned = metal::max3(light.reflected.x, light.reflected.y, light.reflected.z);
    const float passed = metal::max3(light.transmitted.x, light.transmitted.y, light.transmitted.z);
    const float held = metal::min(passed + returned, 1.0F);
    return with<&metal_surface_properties::base,
        &metal_surface_properties::subsurface,
        &metal_surface_properties::subsurface_radius,
        &metal_surface_properties::thin_wall,
        &metal_surface_properties::metamerism>(surface,
        float4(safe_div(light.reflected, float3(returned)) * held, 1.0F),
        float4(safe_div(light.transmitted, float3(passed)) * held, safe_div(passed, passed + returned)),
        float4(surface.subsurface_radius.rgb, 1.0F),
        1.0F,
        (face > 0U ? tissue.beneath : tissue.above).metamerism());
}

// --- [BLADE]

inline auto material_leaf::operator()(const Surface_state held) const -> Surface_state {
    const Surface_location at = held.stock;
    const float pixel = at.footprint();
    const Leaf_place blade = outline.laid(at);
    const float beyond = outline.tooth + pixel;
    const Leaf_net net = blade.margin.value < beyond ? veins.sampled(at, blade) : Leaf_net{};
    const float serrating = frequency_clamp(pixel * float(outline.teeth) / veins.spacing);
    const Dual<2> toothed = outline.tooth > 0.0F ? blade.margin - outline.serrated(net.share, serrating) * outline.tooth : blade.margin;
    const Dual<2> blade_edge = outline.notch > 0.0F ? toothed + blade.reach * outline.indented(net.share, net.resolved) * outline.notch : toothed;
    const Dual<2> stalk_edge = outline.stalk * veins.midrib > 0.0F ? blade.stalk(veins.midrib) : Dual<2>(FLT_MAX);
    const Dual<2> edge = min(blade_edge, stalk_edge);

    const auto eaten = [&] {
        const Boolean_model law{.share = damage.grazing, .size = damage.bite, .least = 0.25F, .levels = 2U, .stray = 0.3F};
        const Dual<2> spared = damage.nibbling * max(-blade_edge, 0.0F);
        return boolean_fold<2>(
            law,
            at,
            branch(veins.seed, 5U),
            Leaf_mark{},
            [&](const Leaf_mark seen, const Boolean_element<2> mark) { return Leaf_mark{max(seen.rim, (1.0F - length(mark.local)) * mark.radius - spared)}; },
            [](const Leaf_mark prior, const Leaf_mark drawn, const Boolean_level level) {
                const float share = drawn.rim.value > -INFINITY ? shape_coverage(-drawn.rim).value * level.seen : 0.0F;
                return Leaf_mark{max(prior.rim, drawn.rim), prior.cover + (1.0F - prior.cover) * (share + level.covered().value)};
            });
    };
    const Leaf_mark bitten = damage.grazing * damage.bite > 0.0F && blade_edge.value < pixel ? eaten() : Leaf_mark{};
    const Dual<2> chewed = max(edge, min(bitten.rim, net.veins.nearest - 0.25F * damage.bite));
    const float grazable = shape_coverage(0.25F * damage.bite - net.veins.nearest, pixel).value;
    const float rotten = metal::mix(damage.skeleton, float(unit_draws(net.areole, veins.seed, 6U).x < damage.skeleton), net.fine);
    const float standing = shape_coverage(blade_edge).value * (1.0F - bitten.cover.value * grazable) * (1.0F - rotten * (1.0F - net.veins.cover.value));
    const auto rounded = [&] {
        const Dual<2> radius = blade.girth * (0.5F * veins.midrib);
        return Leaf_veins{outline_coverage(blade.aside, 2.0F * radius) * shape_coverage(blade.behind), mound(blade.aside, radius, pixel) * shape_coverage(blade.behind, veins.midrib) * radius * 2.0F};
    };
    const Leaf_veins stem = outline.stalk * veins.midrib > 0.0F ? rounded() : Leaf_veins{};
    const float occupied = metal::max(standing, stem.cover.value);
    const float stalked = safe_div(stem.cover.value, occupied);
    const float woody = metal::max(net.veins.cover.value, stalked);

    const Leaf_change sound{.tissue = living};
    const Leaf_change infected = fold(Steps<material_leaf_colonies>(), sound, [&](const uint index, const Leaf_change before) { return spread_over(before, colonies[index], at, net); });
    const float outward = blade.outward.value;
    const float order = senescence.rank(at, net, outward, branch(veins.seed, 1U));
    const float paled = variegation.passed(blade.beside, blade_edge, net, veins.seed);
    const float faded = metal::max(senescence.passed(senescence.fading, order), infected.paled);
    const material_leaf_tissue aged = mixed(mixed(mixed(living, variegation.tissue, paled), turned, faded), dead, senescence.passed(senescence.dying, order));
    const material_leaf_tissue tissue = mixed(mixed(aged, infected.tissue, infected.changed), wood, woody);

    const float veined = metal::max(1.0F + (faces[0].relief + faces[1].relief) * net.veins.rise.value / thickness, 0.0F);
    const float amount = metal::mix(veined, metal::max(stem.rise.value / thickness, 1.0F), stalked);
    const auto coated = [&](const uint index) {
        const float grown = index == beneath ? infected.growth : 0.0F;
        const float share = faces[index].covered + grown * (1.0F - faces[index].covered);
        return Leaf_light::covering(metal::mix(float3(faces[index].covering), infected.color, safe_div(grown, share)), share);
    };
    const Leaf_light light = coated(0U).over(tissue_light(tissue, mass, palisade, spongy, amount)).over(coated(1U));
    const auto face = faces[beneath];
    const float covered = face.covered + infected.growth * (1.0F - face.covered);
    const float hairy = metal::max(face.covered * face.upright, infected.growth);
    const auto formed = with<&metal_surface_properties::ior,
        &metal_surface_properties::roughness,
        &metal_surface_properties::opacity,
        &metal_surface_properties::thickness,
        &metal_surface_properties::fuzz,
        &metal_surface_properties::fuzz_roughness>(shade_leaf_tissue(dielectric_surface(), light, beneath),
        ior,
        metal::mix(face.roughness, 1.0F, covered),
        occupied,
        thickness * amount,
        float4(metal::mix(float3(face.covering), infected.color, safe_div(infected.growth, hairy)), hairy),
        0.3F);

    const float side = 1.0F - 2.0F * float(beneath);
    const Dual<2> lifted = squared(blade.outward);
    const Dual<2> waved = form.ripple > 0.0F ? undulation(at, float3(form.wavelength), branch(veins.seed, 8U)) * form.ripple : Dual<2>();
    const Dual<2> cupped = (lifted * (waved + form.cup) + net.cushion * form.quilting) * side + net.veins.rise * face.relief;
    const Dual<2> shaped = stalked > 0.5F ? 0.5F * stem.rise : cupped;
    const auto kind = infected.growth > 0.25F ? material_leaf_constituent_growth : woody > 0.5F ? material_leaf_constituent_vein : material_leaf_constituent_blade;
    return held.with<&Surface_state::surface, &Surface_state::edge, &Surface_state::constituent>(formed, chewed, uint(kind)).raised(shaped + infected.rise);
}

#endif
