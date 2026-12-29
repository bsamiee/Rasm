#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/materials/aggregates/marks.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/textiles/hairs.h"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/aggregates/heap.h"
#include "graphics/materials/fibers/blades.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/materials/weathering/liquids.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/cellular.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/section.h"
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

enum { material_leaf_lobes = 9, material_leaf_meshes = 4, material_shoot_nodes = 32 };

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

typedef enum __attribute__((enum_extensibility(closed))) material_leaf_origin : uint32_t {
    material_leaf_origin_blade MEANING("Everywhere, each place in its own turn, as a leaf goes in autumn"),
    material_leaf_origin_margin MEANING("From the margin inward, as the pallor of ivy and hosta and the scorch of a dry summer"),
    material_leaf_origin_midrib MEANING("From the main veins outward, as in dumb cane"),
    material_leaf_origin_spot MEANING("From spots of its own: bites, mildew, rust, galls, the blotch of a miner")
} material_leaf_origin;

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
    float webbing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Length up to which the blade fills the bay between two lobes, over that of the shorter one, 0 for parted leaflets") USUAL(0.2F, 0.8F);
    float notch PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Depth of the bays between two side veins over the width there, as in oak") USUAL(0.0F, 0.7F);
    float narrowing PARAMETER(parameter_unit_one, 0.25F, 8.0F, "Wide bays with pointed lobes below 1, narrow bays with round lobes above") USUAL(0.5F, 3.0F);
    float tooth PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height of the tooth where a side vein meets the margin, 0 for a smooth one") USUAL(0.0F, 0.005F);
    uint32_t teeth PARAMETER(parameter_unit_one, 0, 16, "Teeth from one side vein to the next, 0 taken as 1");
    float lesser PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Height of the teeth between side veins over that of the one at a vein");
    float hook PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Teeth even on both sides at 0, bent toward the tip like those of a saw near 1") USUAL(0.0F, 0.9F);
    float pleats PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Further rise of the blade between its side veins as it leaves the bud, folded as in beech") USUAL(0.0F, 0.006F);
    float unlobed PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the depth of its bays and teeth it still lacks as it leaves the bud") USUAL(0.0F, 0.9F);
#ifdef __METAL_VERSION__
    auto unfolded(const float youth) const -> material_leaf_form {
        const float lobed = 1.0F - unlobed * youth;
        return with<&material_leaf_form::notch, &material_leaf_form::webbing, &material_leaf_form::tooth, &material_leaf_form::quilting>(
            *this, notch * lobed, metal::mix(1.0F, webbing, lobed), tooth * lobed, quilting + pleats * youth);
    }

    auto last_lobe() const -> float { return float(metal::clamp(lobes, 1U, uint(material_leaf_lobes)) - 1U); }

    MEANING("Way from the foot of the blade to the tip of a lobe, over the length of the middle one") auto lobe(const float index) const -> float2 {
        const float aside = index - 0.5F * last_lobe();
        return bearing(aside * spread) * metal::powr(metal::max(dwindling, FLT_MIN), metal::floor(metal::abs(aside)));
    }

    auto stalk_end() const -> float2;

    auto laid(const Dual<2> along, const Dual<2> across, const float midrib) const -> struct Leaf_place;

    auto cut(const struct Leaf_place& blade, const struct Leaf_net& veins, const float pixel, const float spacing) const -> Dual<2>;
#endif
} material_leaf_form;

typedef struct SUBJECT(pattern) material_venation {
    material_vein_course course MEANING("Way the veins leave the foot");
    float midrib PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Diameter of a main vein at the foot") USUAL(0.0005F, 0.004F);
    float spacing PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Distance between side veins, between parallel ones where the blade is widest, or least between forked ones") USUAL(0.00025F, 0.02F);
    float side PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Diameter of a side vein where it leaves") USUAL(0.0002F, 0.001F);
    float angle PARAMETER(parameter_unit_radian, 0.1F, 1.5F, "Angle a side vein leaves its main vein at") USUAL(0.6F, 1.2F);
    float curl PARAMETER(parameter_unit_per_meter, 0.0F, 200.0F, "Turn of a side vein toward the tip for each meter it runs out");
    float alternation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Side veins in pairs at 0, taking turns at 1");
    float looping PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Distance from the margin over the width there at which side veins arch into the next, 0 where they reach it") USUAL(0.0F, 0.35F);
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
    auto pigment(const float mass) const -> Pigment {
        constexpr metal::float4x4 shorter(
            float4(12534.0F, 9677.0F, 4350.0F, 1267.0F), float4(30109.0F, 34305.0F, 19086.0F, 12793.0F), float4(7345.0F, 8544.0F, 9694.0F, 12056.0F), float4(0.8447F, 0.8355F, 0.7404F, 0.6991F));
        constexpr metal::float4x4 longer(
            float4(1480.0F, 3959.0F, 4123.0F, 9189.0F), float4(1669.0F, 0.0F, 0.0F, 0.0F), float4(13512.0F, 8519.0F, 2763.0F, 694.0F), float4(0.7273F, 0.7289F, 0.5825F, 0.3887F));
        constexpr float4 dry_shorter(3.485F, 0.7776F, 0.4067F, 0.3741F);
        constexpr float4 dry_longer(0.3829F, 0.39F, 0.3943F, 0.3894F);
        const float4 contents(chlorophyll, carotenoid, anthocyanin, browning);
        return {Band_spectrum(shorter * contents + mass * dry_shorter, longer * contents + mass * dry_longer), air / (1.0F - air)};
    }

    auto turned(const material_leaf_tissue other, const float share) const -> material_leaf_tissue {
        const float4 contents = metal::mix(float4(chlorophyll, carotenoid, anthocyanin, browning), float4(other.chlorophyll, other.carotenoid, other.anthocyanin, other.browning), share);
        const float scattering = metal::mix(air / (1.0F - air), other.air / (1.0F - other.air), share);
        return {contents.x, contents.y, contents.z, contents.w, scattering / (1.0F + scattering)};
    }
#endif
} material_leaf_tissue;

typedef struct SUBJECT(light) material_leaf_face {
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the bare skin");
    float relief PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Rise of a vein out of this face over its diameter, negative for a furrow");
    packed_float3 covering COLOR("Color of the wax or the down on it, linear Rec.709");
    float covered PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Share of light that wax or down turns back before it reaches the skin") USUAL(0.0F, 0.5F);
    float upright PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Crystals of wax at 0, standing hairs at 1");
} material_leaf_face;

// --- [CHANGE]

typedef struct SUBJECT(age) material_leaf_change {
    material_leaf_tissue tissue MEANING("Tissue it turns into");
    material_leaf_origin origin MEANING("Where it starts");
    material_marks spots MEANING("Spots it starts from, risen or sunken. One deeper than the blade is thick opens it, as a bite does, and a vein thicker than that outlasts it");
    float nibbling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spots anywhere at 0, from the margin inward at 1, as a caterpillar feeds");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the blade it took, of its reach from where it starts, or of the spots stated");
    float reach PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Distance it goes from a margin, a vein or the rim of a spot") USUAL(0.0F, 0.05F);
    float softness PARAMETER(parameter_unit_one, 0.01F, 1.0F, "Share of the change a place passes through at once, sharp fronts near 0") USUAL(0.05F, 0.6F);
    float guard PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance from the larger veins over which it comes last, leaving tongues between them") USUAL(0.0F, 0.004F);
    float inward PARAMETER(parameter_unit_one, 0.0F, 4.0F, "How far the margin goes ahead of the middle where it starts everywhere, in deviations between places") USUAL(0.0F, 2.0F);
    float flaming PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Difference from the field between two side veins to the next, in those deviations, each of which doubles a reach") USUAL(0.0F, 1.0F);
    float mottling PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Difference between places, in the same deviations") USUAL(0.0F, 1.5F);
    float mottle PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Size of such a place") USUAL(0.005F, 0.05F);
    float halo PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance ahead of it over which the green goes, leaving a yellow rim. None where it starts everywhere") USUAL(0.0F, 0.004F);
    float spared PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the tissue it leaves as it was wherever it went");
    packed_float3 color COLOR("Color of what grows on the skin there, linear Rec.709");
    float growth PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Share of light its threads turn back, 0 for a change within the tissue");
    field_response course PARAMETER(parameter_unit_one, 0.0F, 1.0F, "That share by years since the leaf fell. The one above while it hangs, or without points")
        FOLLOWS(parameter_unit_year, 0.0F, 100.0F);
    field_response nodes PARAMETER(parameter_unit_one, 0.0F, 1.0F, "That share by nodes from the tip of a shoot, 0 for the youngest leaf. The one above without points")
        FOLLOWS(parameter_unit_one, 0.0F, 32.0F);
#ifdef __METAL_VERSION__
    auto over(const Surface_location at, const struct Leaf_place& blade, const struct Leaf_net& net, const float taken, const float thickness, const uint field, const struct Leaf_turn& before) const
        -> struct Leaf_turn;
#endif
} material_leaf_change;

ROWS(material_leaf_change);

typedef struct ROLE(substance, 0.25F) SUBJECT(form) material_leaf {
    material_leaf_form form;
    material_venation veins;
    material_leaf_face upper;
    material_leaf_face lower;
    material_leaf_tissue living MEANING("Tissue of the grown blade");
    material_leaf_tissue young MEANING("Tissue of a blade as it leaves the bud");
    material_leaf_tissue wood MEANING("Tissue of the veins and the stalk");
    float unturned PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the changes that start everywhere it has yet to go through, 1 for a leaf still green on a tree in autumn");
    float downed PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Distance from the larger veins of its lower face within which its hairs stand too, 0 for a margin alone") USUAL(0.0F, 0.001F);
    uint32_t reserved;
    material_hairs hairs MEANING("Hairs that stand out along its margin, in air as the silk of young beech");
    material_leaf_change_rows changes MEANING("What turned it, each over the ones before: pale sectors, autumn, scorch, bites, mildew, rust, spots and galls");
    float skeleton PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the tissue between the finest veins that has rotted away");
    float rotting PARAMETER(parameter_unit_year, 0.0F, 100.0F, "Years in which a fallen leaf rots to a third, a fifth leaching out before its tissue goes. 0 for one that lasts") USUAL(0.0F, 5.0F);
    float youth PARAMETER(parameter_unit_one, 0.0F, 1.0F, "0 for a grown leaf, 1 for one that leaves the bud, still folded and shallow in its lobes");
    float shedding PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its hairs a leaf has lost once grown") USUAL(0.0F, 1.0F);
    float drop PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Width at which a drop of water falls from the tip that hangs lowest, each leaf holding one somewhere on its way there. 0 for a dry leaf")
        USUAL(0.002F, 0.006F);
    packed_float2 middle PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Place of the middle of the blade, right and down");
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction from the stalk to the tip");
    float mass PARAMETER(parameter_unit_kilogram_per_square_meter, 0.0F, 0.5F, "Dry matter in a square meter of blade") USUAL(0.03F, 0.15F);
    float thickness PARAMETER(parameter_unit_meter, 0.00005F, 0.01F, "Thickness of the blade between its veins") USUAL(0.0001F, 0.0005F);
    float palisade PARAMETER(parameter_unit_one, 0.5F, 1.0F, "Share of the pigment in the upper half, 0.5 for a blade alike on both faces") USUAL(0.5F, 0.95F);
    float spongy PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the air between cells in the lower half, more giving a paler lower face") USUAL(0.5F, 1.0F);
    float ior PARAMETER(parameter_unit_one, 1.0F, 2.0F, "Refractive index of the skin") USUAL(1.4F, 1.5F);
    uint32_t beneath PARAMETER(parameter_unit_one, 0, 1, "The upper face at 0, the lower at 1");
    STAGE
#ifdef __METAL_VERSION__
    MEANING("Hides what is beneath all over its outline") auto whole() const -> bool {
        return fold(Steps<field_rows_limit>(changes.count), metal::max(skeleton, rotting) <= 0.0F, [&](const uint index, const bool held) {
            return held && changes.first[index].spots.depth * changes.first[index].spots.size <= thickness;
        });
    }

    MEANING("Blade, stalk and hairs, that large and at a place along and across from the foot of the blade, by the node of a shoot the part names") auto grown(
        const Surface_state& held, const Dual_vector<2, 2>& place, const float size) const -> Surface_state;

    MEANING("Light returned by a leaf and what lies beneath it, and the light that gets through both") [[gnu::always_inline]] static auto backed(
        const shading_surface_properties& blade, const shading_surface_properties& support) -> shading_surface_properties {
        const float hiding = support.opacity;
        const graphics::shading::Sheet behind = graphics::shading::sheet_light(support) * float3(hiding) + graphics::shading::Sheet{float3(0.0F), float3(1.0F - hiding)};
        const auto light = laid_over(graphics::shading::sheet_light(blade), behind);
        return with<&shading_surface_properties::opacity, &shading_surface_properties::thin_wall>(graphics::shading::lit_through(blade, light), 1.0F, float(metal::any(light.transmitted > 0.0F)));
    }

    MEANING("With the drop that hangs from the lowest tip, the foot of the blade and the way to its tip given in the plane it was formed in") [[gnu::always_inline]] auto dripping(
        const Surface_state& laid, const float2 foot, const float2 way, const float size) const -> Surface_state {
        return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
            const float2 gravity = (surface_axes(laid.stock) * float3(laid.surroundings.facing.xy, 0.0F)).xy;
            const float2 lowest = fold(Steps<material_leaf_lobes>(form.last_lobe() + 1.0F), float2(0.0F), [&](const uint lobe, const float2 held) {
                const float2 tip = rotation(way) * form.lobe(float(lobe)) * (form.length * size);
                return metal::dot(tip - held, gravity) > 0.0F ? tip : held;
            });
            const float width = drop * metal::powr(unit_draws(veins.seed, 9U).x, 1.0F / 3.0F) * metal::length(gravity);
            const material_constituent water{.absorption = float3(material_constituent::clearest), .ior = laid.moisture_ior};
            return width > 0.0F && metal::any(lowest != 0.0F) ? hung(laid, water, laid.stock, foot + lowest - laid.stock.point.xy, metal::normalize(gravity), width) : laid;
        });
    }
#endif
} material_leaf;

typedef struct SUBJECT(age) material_leaf_fall {
    float time PARAMETER(parameter_unit_year, 0.0F, 1.0F, "Time since the first leaves of the plant began to turn") USUAL(0.0F, 0.2F);
    float spread PARAMETER(
        parameter_unit_year, 0.0F, 1.0F, "Time from the first leaf that begins to the last, 0 where all begin on one day as on a Norway maple, months where each has a day of its own")
        USUAL(0.0F, 0.18F);
    float turning PARAMETER(parameter_unit_year, 0.0F, 1.0F, "Time from the day a leaf begins to the day it falls, 0 for leaves that stay as they are") USUAL(0.01F, 0.05F);
#ifdef __METAL_VERSION__
    MEANING("How far a leaf has come from green at 0 to its fall at 1") auto turned(const uint name) const -> float {
        return turning > 0.0F ? (time - spread * unit_draws(name, 41U).x) / turning : 0.0F;
    }
#endif
} material_leaf_fall;

typedef struct ROLE(substance, 0.4F) SUBJECT(pattern) material_shoot {
    material_leaf leaf MEANING("Leaf at its full size");
    float beading PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Mean distance between the drops that hang along the lower side of its stem, as large as those of its leaves at most, 0 for a dry one")
        USUAL(0.01F, 0.05F);
    material_leaf_fall fall MEANING("Day on which each leaf turns and falls");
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
    field_response youth PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Youth of a leaf by those nodes, that of the leaf stated where it holds no point") FOLLOWS(parameter_unit_one, 0.0F, 32.0F);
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
    Stem_section<2> stalk;
    float breadth;
    float size;
    uint sector;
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
    Dual<2> girth MEANING("Diameter here over that where the vein leaves");
};

struct Leaf_veins {
    Dual<2> cover = 0.0F;
    Dual<2> rise = 0.0F;
    Dual<2> nearest = INFINITY;

    [[gnu::always_inline]] friend auto operator+(const Leaf_veins& large, const Leaf_veins& small) -> Leaf_veins {
        const Dual<2> open = 1.0F - large.cover;
        return {large.cover + small.cover * open, large.rise + small.rise * open, min(large.nearest, small.nearest)};
    }
};

struct Leaf_net {
    Leaf_veins veins;
    Dual<2> share = 0.0F;
    float resolved = 0.0F;
    float fine = 0.0F;
    uint interval = 0U;
    uint areole = 0U;
};

struct Leaf_turn {
    material_leaf_tissue tissue;
    float4 threads MEANING("Color of what grows on the skin, and the share of light it turns back") = 0.0F;
    Dual<2> rise = 0.0F;
    Impression eaten = {};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [STEMS]

static inline auto arc_point(const float distance, const float turning) -> float2 {
    const float angle = distance * turning;
    return distance * sinc(angle / math_tau) * bearing(0.5F * angle);
}

static inline auto along_arc(const Dual<2>& along, const Dual<2>& across, const float bend) -> Dual_vector<2, 2> {
    const Dual<2> ahead = 1.0F - across * bend;
    const Dual<2> aside = along * bend;
    return {{{bend == 0.0F ? along : turn(ahead, aside) * (math_tau / bend), (2.0F * across - (squared(along) + squared(across)) * bend) / (length(ahead, aside) + 1.0F)}}};
}

[[gnu::always_inline]] static inline auto vein(const Stem_section<2>& stem, const float pixel, const Dual<2>& gap = INFINITY, const Dual<2>& span = INFINITY) -> Leaf_veins {
    return by_reference([&]() __attribute__((always_inline)) -> Leaf_veins {
        const Dual<2> radius = 0.5F * stem.diameter;
        const Dual<2> seen = frequency_clamp(pixel / span);
        const float steepness = safe_div(metal::sqrt(M_PI_2_F), radius.value * gap.value);
        const auto drawn = [&]() __attribute__((always_inline)) -> Leaf_veins {
            const Dual<2> mean = min(metal::sqrt(M_PI_F) * radius / gap, 1.0F);
            const Dual<2> rise = (mix(mean, mound(stem.beside, radius, pixel), seen) + unresolved_slopes(stem.beside, steepness, seen.value)) * stem.diameter;
            const Dual<2> cover = mix(min(stem.diameter / gap, 1.0F), outline_coverage(stem.beside, stem.diameter), seen);
            const Dual<2> kept = shape_coverage(stem.beyond);
            return {cover * kept, rise * kept, max(stem.edge(), 0.0F)};
        };
        return stem.diameter.value > 0.0F ? drawn() : Leaf_veins{};
    });
}

// --- [FORM]

inline auto material_leaf_form::stalk_end() const -> float2 { return arc_point(stalk, safe_div(stalk_bend, stalk)) * float2(-1.0F, 1.0F); }

[[gnu::always_inline]] inline auto material_leaf_form::laid(const Dual<2> along, const Dual<2> across, const float midrib) const -> Leaf_place {
    return by_reference([&]() __attribute__((always_inline)) -> Leaf_place {
        constexpr float finest = 1.0e-6F;
        const float last = last_lobe();
        const float nearest = metal::clamp(metal::rint(safe_div(metal::precise::atan2(across.value, along.value), spread) + 0.5F * last), 0.0F, last);
        const auto grown = [&](const float index) __attribute__((always_inline)) {
            const float2 way = lobe(index);
            const float size = metal::length(way);
            const float side = last > 0.0F ? metal::sign(2.0F * index - last) : 1.0F;
            return Blade_profile{widest, slimness}((along * way.x + across * way.y) * (1.0F / size), (across * way.x - along * way.y) * (1.0F / size), length * size, bow * size * side);
        };
        const auto bounded = [&](const Blade_shape& shape) { return shape.margin(0.5F * width * shape.length / length); };
        const auto beside_it = [&](const float index) { return index >= 0.0F && index <= last ? bounded(grown(index)) : Dual<2>(INFINITY); };
        const Blade_shape own = grown(nearest);
        const Dual<2> lobed = min(bounded(own), min(beside_it(nearest - 1.0F), beside_it(nearest + 1.0F)));
        const float left = nearest - float(own.beside.value <= 0.0F);
        const auto web = [&] { return ::length(along, across) - webbing * length * metal::min(metal::length(lobe(left)), metal::length(lobe(left + 1.0F))); };
        const Dual<2> margin = webbing > 0.0F && left >= 0.0F && left < last ? min(lobed, web()) : lobed;
        const Dual<2> beside = abs(own.beside);
        const Dual<2> reach = max(beside - margin, finest);
        const auto stem = along_arc(-along, across, safe_div(stalk_bend, stalk));
        const Dual<2> girth = 1.0F + smoothstep(0.7F, 1.0F, safe_div(stem[0], stalk)) * stalk_foot;
        const float size = own.length / length;
        return {own.along, beside, own.run, margin, reach, saturate(beside / reach), Stem_section<2>::between(stem[0], stem[1], stalk, girth * midrib), 0.5F * width * size, size, uint(left + 1.0F)};
    });
}

inline auto material_leaf_form::cut(const Leaf_place& blade, const Leaf_net& veins, const float pixel, const float spacing) const -> Dual<2> {
    const auto toothed = [&] {
        const float count = float(metal::max(teeth, 1U));
        const float valley = 0.5F * (1.0F - hook);
        const Dual<2> place = veins.share * count;
        const float before = metal::min(metal::floor(place.value), count - 1.0F);
        const Dual<2> along = place - before;
        const Dual<2> height = (1.0F - along) * (before > 0.0F ? lesser : 1.0F) + along * (before + 1.0F < count ? lesser : 1.0F);
        return (Blade_profile{valley, valley / (1.0F - valley)}.filled(along, frequency_clamp(pixel * count / spacing)) - 1.0F) * height * tooth;
    };
    const Dual<2> bay = notch > 0.0F ? Blade_profile{0.5F, narrowing}.filled(veins.share, veins.resolved) * blade.reach * notch : Dual<2>();
    return blade.margin + bay + (tooth > 0.0F ? toothed() : Dual<2>());
}

// --- [VENATION]

[[gnu::always_inline]] inline auto material_venation::coursed(const Leaf_place& blade) const -> Vein_run {
    return by_reference([&]() __attribute__((always_inline)) -> Vein_run {
        const uint stream = branch(seed, blade.sector);
        const float abreast = metal::max(blade.breadth / spacing, 1.0F);
        const auto leaving = [&]() __attribute__((always_inline)) -> Vein_run {
            const Stem_bend axis{1.0F / metal::tan(angle), curl};
            const Dual<2> lean = axis.lean(blade.beside);
            const Dual<2> climbed = axis.offset(blade.beside);
            const Dual<2> order = (blade.along - climbed) / spacing + 0.5F * alternation * float(blade.sector & 1U);
            const Dual<2> upright = 1.0F / sqrt(squared(lean) + 1.0F);
            const Vein_interval between = Vein_interval::among(order, stream, disorder);
            const Dual<2> followed = (blade.beside + lean * (between.below * spacing + climbed)) * upright;
            return {between, upright * spacing, followed, sqrt(max(1.0F - blade.outward, 0.25F * looping)) * float(order.value > between.nearest().value)};
        };
        const auto forked = [&]() __attribute__((always_inline)) -> Vein_run {
            const Dual<2> radius = max(length(blade.along, blade.beside), 0x1p-20F);
            const Dual<2> level = log(radius / spacing) * M_LOG2E_F;
            const float generation = metal::floor(level.value);
            const Dual<2> grown = level - generation;
            const float cells = metal::exp2(generation + 1.0F);
            const auto stands = [&](const float index) __attribute__((always_inline)) {
                const float mirrored = metal::max(index, -1.0F - index);
                const float parent = metal::floor(0.5F * mirrored);
                const float start = 0.5F * disorder * unit_draws(int2(int(parent), int(generation)), seed).x;
                return mix(Dual<2>(2.0F * parent + 1.0F), Dual<2>(mirrored + 0.5F), smoothstep(start, start + 0.5F, grown)) * (index < 0.0F ? -1.0F : 1.0F);
            };
            const Vein_interval between = Vein_interval::among(turn(blade.along, blade.beside) * (math_tau * cells), branch(stream, as_type<uint>(int(generation))), stands);
            return {between, radius / cells, radius, 1.0F};
        };
        switch (course) {
        case material_vein_course_side:
            return leaving();
        case material_vein_course_parallel:
            return {Vein_interval::among(blade.outward * abreast, stream, disorder), blade.reach / abreast, blade.along, sqrt(1.0F - blade.run)};
        case material_vein_course_forked:
            return forked();
        }
    });
}

[[gnu::always_inline]] inline auto material_venation::sampled(const Surface_location at, const Leaf_place& blade) const -> Leaf_net {
    return by_reference([&]() __attribute__((always_inline)) -> Leaf_net {
        const float pixel = at.footprint();
        const Vein_run sides = coursed(blade);
        const Dual<2> share = sides.between.share();
        const float resolved = frequency_clamp(pixel / sides.gap).value;
        const Dual<2> girth = sides.girth * side;
        const Dual<2> beside = sides.between.nearest() * sides.gap;
        const auto arched = [&]() __attribute__((always_inline)) {
            const Dual<2> past = (blade.outward - 1.0F + looping * (1.0F - 2.4F * share * (1.0F - share))) * blade.reach;
            return vein({beside, girth, past}, pixel, sides.gap, sides.gap) + vein({past, 0.5F * side * metal::sqrt(looping)}, pixel, blade.reach, sides.gap);
        };
        const auto joined = [&]() __attribute__((always_inline)) {
            const Dual<2> strayed = undulation(at, float3(rung), branch(seed, 32U)) * (disorder / farthest_deviation);
            const Vein_interval rungs = Vein_interval::among(sides.followed / rung + strayed, branch(sides.between.name, 3U), disorder);
            return vein({rungs.nearest() * rung, cross}, pixel, rung, rung);
        };
        const Leaf_veins branches = looping > 0.0F && course == material_vein_course_side ? arched() : vein({beside, girth}, pixel, sides.gap, sides.gap);
        const Leaf_veins larger =
            vein({blade.beside, sqrt(1.0F - blade.run) * (midrib * blade.size)}, pixel) + branches + (cross * rung > 0.0F ? with<&Leaf_veins::nearest>(joined(), INFINITY) : Leaf_veins{});
        const auto scatter = [&] {
            const float cover = metal::saturate(safe_div(girth.value, sides.gap.value));
            return grain_deviation(at, sides.gap.value, resolved, cover, branch(seed, 33U)) * metal::sqrt(cover * (1.0F - cover));
        };
        const bool unresolved = resolved < 1.0F && girth.value > 0.0F;
        const Dual<2> broken = unresolved ? scatter() : Dual<2>();
        const Leaf_veins veins = unresolved ? Leaf_veins{saturate(larger.cover + broken), max(larger.rise + broken * girth, 0.0F), larger.nearest} : larger;
        const Leaf_net coarse{veins, share, resolved, resolved, sides.between.name, sides.between.name};
        const auto cell = placed(Dual_vector<2, 2>{{{blade.along, blade.beside}}} * (1.0F / mesh), branch(seed, 16U + blade.sector));
        const auto meshed = [&](const uint generation, const Leaf_net& held) __attribute__((always_inline)) {
            const float kept = metal::powr(ratio, float(generation));
            const auto areole = Cells<>{{}, 1.0F, 0.0F}.nearest()(cell.scaled(1.0F / kept).branched(generation > 0U ? held.areole : 0U));
            const Dual<2> away = areole.face({net / mesh, 0.0F, 2.0F * net / mesh}) * (mesh * kept) + 0.5F * net * kept;
            const Leaf_veins found = held.veins + with<&Leaf_veins::nearest>(vein({away, net * kept}, pixel, 0.5F * mesh * kept, mesh * kept), INFINITY);
            return with<&Leaf_net::veins, &Leaf_net::fine, &Leaf_net::areole>(held, found, frequency_clamp(pixel / (mesh * kept)), areole.identity());
        };
        return fold(Steps<material_leaf_meshes>(mesh * net * ratio > 0.0F ? meshes : 0U), coarse, meshed);
    });
}

// --- [TISSUE]

static inline auto answered(const field_response answer, const float level, const float otherwise) -> float {
    return level >= 0.0F && level < INFINITY && answer.knots.count > 0U ? metal::saturate(answer(level).x) : otherwise;
}

static inline auto veil(const float3 color, const float share) -> Pigment { return Pigment::from(color, share / (1.0F - share)); }

[[gnu::always_inline]] inline auto material_leaf_change::over(
    const Surface_location at, const Leaf_place& blade, const Leaf_net& net, const float taken, const float thickness, const uint field, const Leaf_turn& before) const -> Leaf_turn {
    return by_reference([&]() __attribute__((always_inline)) -> Leaf_turn {
        constexpr float held_back = 2.5F;
        const bool spread = origin == material_leaf_origin_blade;
        const bool spotted = origin == material_leaf_origin_spot;
        const bool deep = spots.depth * spots.size > thickness;
        const auto spotting = [&]() __attribute__((always_inline)) {
            const float2 outward = planar_normal(at, blade.margin);
            const auto rich = [&](const Surface_location mark) {
                const float inland = -blade.margin.value - metal::dot(outward, mark.point.xy - at.point.xy);
                return Dual<2>(metal::mix(1.0F, metal::saturate(1.0F - 2.0F * inland / spots.size), nibbling));
            };
            const auto drawn = with<&material_marks::share, &material_marks::seed>(spots, spots.share * taken, branch(spots.seed, field));
            return drawn.landed(at, 0.0F, rich, 1.0F, deep ? thickness : 0.0F, reach * (1.0F + softness) * metal::exp2(mottling) + halo);
        };
        const auto turned = [&]() __attribute__((always_inline)) -> Leaf_turn {
            const Impression found = spotted ? spotting() : Impression{};
            const float ended = spotted ? 1.0F : taken;
            const float flamed = flaming > 0.0F ? flaming * net.resolved * normal_quantile(unit_draws(net.interval, field, 7U).x) : 0.0F;
            const float stray = flamed + (mottling * mottle > 0.0F ? mottling * rough(at, patch_wavelength * mottle, brownian, field).value : 0.0F);
            const float late = held_back * metal::exp(-safe_div(net.veins.nearest.value, guard, INFINITY));
            const float width = reach * metal::exp2(stray);
            const float distance = float4(blade.outward.value, -blade.margin.value, blade.beside.value, metal::max(found.wall.value, 0.0F))[uint(origin)];
            const float order = spread ? normal_survival(inward * distance * distance + stray - late) : safe_div(distance, width, INFINITY) * (1.0F + late);
            const float front = smootherstep(metal::saturate((ended * (1.0F + softness) - order) / softness));
            const float passed = metal::max(front, deep ? 0.0F : found.pressed.value * metal::saturate(1.0F - late));
            const float ahead = halo > 0.0F && !spread ? metal::saturate(1.0F - (distance - ended * width) / halo) : 0.0F;
            const auto paled = with<&material_leaf_tissue::chlorophyll>(before.tissue, before.tissue.chlorophyll * (1.0F - ahead));
            const float threads = growth * passed;
            return {
                paled.turned(tissue, passed * (1.0F - spared)),
                threads > before.threads.a ? float4(float3(color), threads) : before.threads,
                deep ? before.rise : before.rise + found.rise,
                deep ? before.eaten.joined(found, spots.ridge) : before.eaten
            };
        };
        return taken > 0.0F && (spread || spotted || reach > 0.0F) ? turned() : before;
    });
}

// --- [BLADE]

[[gnu::always_inline]] inline auto material_leaf::grown(const Surface_state& held, const Dual_vector<2, 2>& place, const float size) const -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        const material_leaf_form shape = form.unfolded(youth);
        const Surface_location at = Surface_location::of({{{place[0], place[1], Dual<2>()}}});
        const float pixel = at.footprint();
        const Leaf_place whole = shape.laid(place[0], place[1], veins.midrib);
        const bool within = whole.margin.value < shape.tooth + pixel;
        const Leaf_net net = within ? veins.sampled(at, whole) : Leaf_net{};
        const Leaf_place blade = with<&Leaf_place::margin>(whole, shape.cut(whole, net, pixel, veins.spacing));
        const Leaf_veins stem = vein(blade.stalk, pixel);
        const float gone = metal::isfinite(held.age) ? metal::max(skeleton, 1.0F - 1.25F * metal::exp(-safe_div(held.age, rotting))) : skeleton;
        const float rotten = metal::mix(gone, float(unit_draws(net.areole, veins.seed, 6U).x < gone), net.fine);
        const float standing = shape_coverage(blade.margin).value * (1.0F - rotten * (1.0F - net.veins.cover.value));
        const float occupied = metal::max(standing, stem.cover.value);
        const float stalk = safe_div(stem.cover.value, occupied);
        const float woody = metal::max(net.veins.cover.value, stalk);

        const Leaf_turn turned =
            fold(Steps<field_rows_limit>(within ? changes.count : 0U), Leaf_turn{living.turned(young, youth)}, [&](const uint index, const Leaf_turn& before) __attribute__((always_inline)) {
                const material_leaf_change own = changes.first[index];
                const float come = own.origin == material_leaf_origin_blade ? 1.0F - unturned : 1.0F;
                return own.over(at, blade, net, come * answered(own.nodes, float(held.part) - 1.0F, answered(own.course, held.age, own.share)), thickness, branch(veins.seed, index), before);
            });
        const float veined = metal::max(1.0F + (upper.relief + lower.relief) * net.veins.rise.value / thickness, 0.0F);
        const float amount = metal::mix(veined, metal::max(stem.rise.value / thickness, 1.0F), stalk);
        const Pigment tissue = turned.tissue.turned(wood, woody).pigment(mass) * amount;

        const auto half_of = [&](const uint side) { return Pigment{tissue.absorption * (side > 0U ? 1.0F - palisade : palisade), tissue.scattering * (side > 0U ? spongy : 1.0F - spongy)}; };
        const auto bloom = [](const material_leaf_face side) { return veil(float3(side.covering), side.covered); };
        const material_leaf_face face = beneath > 0U ? lower : upper;
        const material_leaf_face other = beneath > 0U ? upper : lower;
        const auto light = graphics::shading::Stacked_light{}.under(bloom(other)).under(half_of(1U - beneath)).under(half_of(beneath)).under(bloom(face) + veil(turned.threads.rgb, turned.threads.a));
        const float4 down(float3(face.covering), face.covered * face.upright);
        const auto skin = dielectric_surface(float3(1.0F), metal::mix(1.0F, face.roughness, (1.0F - face.covered) * (1.0F - turned.threads.a)));
        const auto formed = with<&shading_surface_properties::ior,
            &shading_surface_properties::opacity,
            &shading_surface_properties::thickness,
            &shading_surface_properties::fuzz,
            &shading_surface_properties::fuzz_roughness>(graphics::shading::lit_through(skin, light), ior, occupied, thickness * amount, turned.threads.a > down.a ? turned.threads : down, 0.3F);

        const Dual<2> waved = shape.ripple > 0.0F ? undulation(at, float3(shape.wavelength), branch(veins.seed, 8U)) * shape.ripple : Dual<2>();
        const Dual<2> cushion = Blade_profile{0.5F, 1.0F}.filled(net.share, net.resolved) + unresolved_slopes(net.share, 16.0F / 3.0F, net.resolved);
        const Dual<2> cupped = (squared(blade.outward) * (waved + shape.cup) + cushion * shape.quilting) * (1.0F - 2.0F * float(beneath)) + net.veins.rise * face.relief;
        const auto kind = turned.threads.a > 0.25F ? material_leaf_constituent_growth : woody > 0.5F ? material_leaf_constituent_vein : material_leaf_constituent_blade;
        const Dual<2> rise = (stalk > 0.5F ? 0.5F * stem.rise : cupped) + turned.rise;
        const Surface_state tissued = held.with<&Surface_state::surface, &Surface_state::edge, &Surface_state::constituent, &Surface_state::constituent_edge>(
            formed, min(blade.margin, blade.stalk.edge()), uint(kind), -min(net.veins.nearest, FLT_MAX));
        const auto kept =
            with<&material_strands::density, &material_strands::seed>(hairs.strands, hairs.strands.density * metal::mix(1.0F - shedding, 1.0F, youth), branch(hairs.strands.seed, veins.seed));
        const Surface_state bared = pierced(tissued, turned.eaten).raised(rise * size);
        const auto downy = [&]() __attribute__((always_inline)) -> Surface_state {
            const float density = safe_div(kept.density * kept.length * kept.width, kept.pitch * kept.pitch, kept.density);
            const auto strewn = with<&material_strands::pitch, &material_strands::density>(kept, 0.0F, density);
            const float told = frequency_clamp(pixel / veins.spacing);
            const float2 rate = net.veins.nearest.pulled_back(inverted(metal::float2x2(at.dx.xy, at.dy.xy))).slope;
            const auto rooted = [&](const float2 root) {
                const float near = metal::saturate(1.0F - (net.veins.nearest.value + metal::dot(rate, root / size - at.point.xy)) / downed);
                return metal::mix(metal::min(downed / veins.spacing, 1.0F), near, told);
            };
            const Surface_state silk = bared.with<&Surface_state::stock>(at * float3(size));
            return with<&material_hairs::strands>(hairs, strewn).brushed(silk, silk.surface.opacity, rooted).state.with<&Surface_state::stock>(bared.stock);
        };
        const Surface_state opened = downed > 0.0F && beneath > 0U && within && kept.active() && metal::isfinite(net.veins.nearest.value) ? by_reference(downy) : bared;
        return with<&material_hairs::strands>(hairs, kept).fringed(opened.with<&Surface_state::edge>(opened.edge * size));
    });
}

[[gnu::always_inline]] inline auto material_leaf::operator()(const Surface_state held) const -> Surface_state {
    const float2 way = bearing(direction);
    const float2 foot = float2(middle) - way * (0.5F * form.length);
    return dripping(grown(held, metal::transpose(rotation(way)) * (in_plane(held.stock) - foot), 1.0F), foot, way, 1.0F);
}

// --- [SHOOT]

[[gnu::always_inline]] inline auto material_shoot::operator()(const Surface_state held) const -> Surface_state {
    const metal::float2x2 axes = rotation(direction);
    const auto place = metal::transpose(axes) * (in_plane(held.stock) - float2(tip));
    const float pixel = held.stock.footprint();
    const auto stem = along_arc(place[0], place[1], bend);
    const Stem_section<2> shoot = Stem_section<2>::between(stem[0], stem[1], length, width + thickening * max(stem[0], 0.0F));
    const Leaf_veins twig = vein(shoot, pixel);
    const auto rind = graphics::shading::lit_through(
        dielectric_surface(float3(1.0F), leaf.upper.roughness), graphics::shading::Stacked_light{}.under(leaf.wood.pigment(leaf.mass) * metal::max(twig.rise.value / leaf.thickness, 1.0F)));
    const auto bark = with<&shading_surface_properties::opacity, &shading_surface_properties::thickness>(rind, twig.cover.value, twig.rise.value);
    const Surface_state bare = held.with<&Surface_state::surface, &Surface_state::edge>(bark, min(shoot.edge(), FLT_MAX)).raised(0.5F * twig.rise);

    const uint nodes = Steps<material_shoot_nodes>(length / internode).count;
    const float2 end = leaf.form.stalk_end();
    const float span = leaf.form.stalk + leaf.form.length + 0.5F * leaf.form.width;
    const Surface_state leaved = fold(Steps<2U * material_shoot_nodes>(2U * nodes), bare, [&](const uint index, const Surface_state& under) __attribute__((always_inline)) -> Surface_state {
        const uint node = nodes - 1U - index / 2U;
        const uint side = index & 1U;
        const uint name = branch(branch(seed, node), side);
        const float4 stray = disorder * (2.0F * unit_draws(name) - 1.0F);
        const float turned = fall.turned(name);
        const float size = turned < 1.0F ? answered(growth, float(node), 1.0F) * (1.0F - 0.5F * (disorder + stray.x)) : 0.0F;
        const float distance = internode * (float(node) + 0.5F + 0.5F * stray.y);
        const float2 foot = arc_point(distance, bend);
        const auto grown = [&]() __attribute__((always_inline)) {
            const auto own = with<&material_leaf::veins, &material_leaf::youth, &material_leaf::unturned>(leaf,
                with<&material_venation::seed>(leaf.veins, branch(leaf.veins.seed, name)),
                answered(youth, float(node), leaf.youth),
                fall.turning > 0.0F ? 1.0F - metal::saturate(turned) : leaf.unturned);
            const float2 way = -bearing(distance * bend - (side > 0U ? angle : -angle) * (1.0F + 0.5F * stray.z));
            const auto blade = metal::transpose(rotation(way)) * ((place - foot) * (1.0F / size)) + end;
            const Surface_state top = own.grown(held.with<&Surface_state::height, &Surface_state::coat, &Surface_state::part>(Dual<2>(), Dual<2>(), node + 1U), blade, size);
            const auto through = material_leaf::backed(top.surface, under.surface);
            const Dual<2> area = with<&Dual<2>::value>(shape_coverage(top.edge), top.surface.opacity);
            const Surface_state laid = Heaped{.name = name}.over(under, top.with<&Surface_state::surface>(through), material_heap{.draping = 1.0F}, {.edge = top.edge}, area, 0.0F, leaf.thickness);
            const Dual<2> nearest = laid.surface.opacity > 0.0F ? laid.edge : min(laid.edge, top.edge);
            return own.dripping(laid.with<&Surface_state::edge>(nearest), float2(tip) + axes * (foot - rotation(way) * end * size), axes * way, size);
        };
        return size > 0.0F && (paired > 0U || (node & 1U) == side) && metal::distance(place.value(), foot) < size * span + 2.0F * (leaf.drop + pixel) ? grown() : under;
    });
    const auto beaded = [&]() __attribute__((always_inline)) -> Surface_state {
        constexpr float straying = 0.8F;
        constexpr float flattest = 0.3F;
        const float2 gravity = (surface_axes(held.stock) * float3(held.surroundings.facing.xy, 0.0F)).xy;
        const float2 down = safe_normalize(gravity);
        const float reach = 0.5F * (width + thickening * length) / flattest + 2.0F * (leaf.drop + pixel);
        const float arc = M_PI_2_F * reach;
        const bool wrapped = metal::abs(bend) * (length + arc) >= M_PI_F;
        const float2 bounds = wrapped ? float2(0.0F, length) : metal::clamp(stem[0].value + float2(-arc, arc), 0.0F, length);
        const float spacing = metal::max(beading, length * FLT_EPSILON);
        const float first = metal::floor(bounds.x / spacing);
        const Steps<1U << (FLT_MANT_DIG - 1)> sites(metal::abs(stem[1].value) <= reach ? metal::ceil(bounds.y / spacing) - first : 0.0F);
        const material_constituent water{.absorption = float3(material_constituent::clearest), .ior = held.moisture_ior};
        return fold(sites, leaved, [&](const uint index, const Surface_state& below) __attribute__((always_inline)) -> Surface_state {
            const uint number = uint(first) + index;
            const float4 draw = unit_draws(branch(seed, 90U), number);
            const float distance = (float(number) + 0.5F + straying * (draw.x - 0.5F)) * spacing;
            const float2 way = axes * bearing(distance * bend);
            const float level = metal::abs(wedge(way, down));
            const float size = leaf.drop * metal::powr(draw.y, 1.0F / 3.0F) * level * metal::length(gravity);
            const float2 from = float2(tip) + axes * arc_point(distance, bend) + down * (0.5F * (width + thickening * distance) / metal::max(level, flattest));
            return distance > 0.0F && distance < length && size > 0.0F ? hung(below, water, held.stock, from - held.stock.point.xy, down, size) : below;
        });
    };
    return beading * leaf.drop > 0.0F ? by_reference(beaded) : leaved;
}

#endif
