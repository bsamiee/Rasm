#pragma once

#include "finishing.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_paper_inclusions = 3 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_pulp {
    material_strands fibers MEANING("Fibers seen one by one at the face, with their dimensions and alignment");
    packed_float3 color COLOR("Color of a thick stack of the paper, linear Rec.709");
    float weight PARAMETER(parameter_unit_kilogram_per_square_meter, 0.001F, 2.0F, "Mass of a square meter of the sheet") USUAL(0.005F, 0.4F);
    float density PARAMETER(parameter_unit_kilogram_per_cubic_meter, 50.0F, 1500.0F, "Mass over volume of the dry sheet, 1500 without any air") USUAL(250.0F, 1200.0F);
    float scattering PARAMETER(
        parameter_unit_square_meter_per_kilogram, 0.0F, 500.0F, "Light a kilogram over a square meter turns back, high for filler and loose fibers, low for fibers beaten together") USUAL(3.0F, 80.0F);
    float beating PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the fibers' free surface that further beating bonds, which closes and clears the sheet");
    float formation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the weight from place to place over the mean") USUAL(0.02F, 0.15F);
    float floc PARAMETER(parameter_unit_meter, 0.0005F, 0.5F, "Longest distance between flocs, long for well dispersed pulp") USUAL(0.003F, 0.03F);
    float mottle PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the logarithm of absorption between flocs, high for recycled pulp") USUAL(0.0F, 0.2F);
    float contrast PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Further absorption of the fibers seen one by one, as a logarithm") USUAL(0.0F, 0.4F);
} material_pulp;

typedef struct material_mold {
    float laid PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance between the laid wires, 0 for no laid wires") USUAL(0.0008F, 0.002F);
    float chain PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between the chain wires that hold them, 0 for none") USUAL(0.02F, 0.035F);
    float mesh PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Pitch of a woven forming mesh, 0 for no mesh") USUAL(0.0001F, 0.001F);
    float mark PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Depth the wires press into the sheet") USUAL(0.0F, 0.00003F);
    float wire PARAMETER(parameter_unit_meter, 0.00001F, 0.01F, "Width of the groove a wire leaves") USUAL(0.0004F, 0.001F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Farthest a wire stands from its even place over the distance to the next") USUAL(0.0F, 0.2F);
    float rib PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Further weight the ribs under the chain wires draw to themselves, seen as a shadow beside each line") USUAL(0.0F, 0.2F);
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the laid wires run in");
    float watermark PARAMETER(
        parameter_unit_meter, -0.001F, 0.001F, "Height the mold stands out here, thinning the pulp over it, below 0 for a hollow that gathers it. A picture or stroke draws the figure")
        USUAL(-0.00005F, 0.00005F);
    packed_float2 size PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Width and height within the deckle, 0 for a web without edges") USUAL(0.1F, 1.0F);
    packed_float2 center PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Middle of that sheet");
    float deckle PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance over which pulp that crept under the deckle thins out, 0 for a cut edge") USUAL(0.002F, 0.015F);
#ifdef __METAL_VERSION__
    auto grooves(const Strand_guide axes, const uint field) const -> Dual<2>;

    auto shadows(const Strand_guide axes, const uint field) const -> Dual<2>;

    auto bounded() const -> bool { return size.x > 0.0F && size.y > 0.0F; }

    auto rim(const Surface_location at, const uint field) const -> Dual<2>;
#endif
} material_mold;

typedef struct material_paper_inclusion {
    material_strands strands MEANING("Bark fibers, silk threads, shives, petals or flecks, by their length, width and number");
    packed_float3 color COLOR("Color of a thick layer of them, linear Rec.709");
    float scattering PARAMETER(parameter_unit_square_meter_per_kilogram, 0.0F, 500.0F, "Light a kilogram of them over a square meter turns back") USUAL(2.0F, 40.0F);
    float cover PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the pulp lying over them") USUAL(0.0F, 0.5F);
    float lift PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of their thickness standing out of the face");
} material_paper_inclusion;

typedef struct ROLE(substance, 0.1F) material_paper {
    material_pulp pulp;
    material_mold mold;
    material_paper_inclusion inclusions MEANING("Matter strewn in the vat or laid on the wet sheet")[material_paper_inclusions];
    material_paper_coating coating;
    material_calendering calendering;
    float tooth PARAMETER(parameter_unit_meter, 0.0F, 0.002F, "Standard deviation of the height the felt or drying loft leaves") USUAL(0.0F, 0.0001F);
    float felt PARAMETER(parameter_unit_meter, 0.00005F, 0.05F, "Longest distance between the hollows of that grain") USUAL(0.0002F, 0.003F);
    float sizing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the pores gelatin, starch or rosin closes, which keeps ink and damp at the face");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the fibers and their size") USUAL(0.4F, 0.9F);
    float diffuse_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Flattening of the diffuse falloff by loose fibers") USUAL(0.2F, 0.8F);
    float brightener PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the ultraviolet the sheet takes in that a brightener gives back as blue light") USUAL(0.0F, 0.6F);
    float remaining PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the sheet still there, below 1 where it was cut or eaten away");
    uint32_t seed MEANING("Draw of the vat");
    STAGE
} material_paper;

#ifdef __METAL_VERSION__

#include "graphics/materials/structure/relief.h"
#include "graphics/shading/fields/gradient_noise.h"
#include "graphics/shading/fields/guides.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/diffuse.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#include "optics.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MOLD]

template <typename Mark>
static inline auto nearest_wire(const Dual<2> coordinate, const float pitch, const float unevenness, const uint field, const Mark mark) -> Dual<2> {
    const auto marked = [&] {
        const float order = metal::rint(coordinate.value / pitch);
        const float strayed = unevenness * (unit_draws(int2(int(order), 0), field).x - 0.5F);
        return mark(coordinate - (order + strayed) * pitch, noise_visibility(metal::length(coordinate.slope) / pitch));
    };
    return pitch > 0.0F ? marked() : Dual<2>();
}

inline auto material_mold::grooves(const Strand_guide axes, const uint field) const -> Dual<2> {
    constexpr float2 section(16.0F / 15.0F, 256.0F / 105.0F);
    const auto pressed = [&](const Dual<2> coordinate, const float pitch, const uint stream) {
        const float radius = 0.5F * metal::min(wire, pitch);
        return nearest_wire(coordinate, pitch, unevenness, stream, [&](const Dual<2> away, const float seen) {
            return Crease_profile{radius}(away)*seen + section.x * radius / pitch * (1.0F - seen) + hidden(coordinate, section.y / (radius * pitch), seen);
        });
    };
    const float2 pitch = mesh > 0.0F ? float2(mesh) : float2(laid, chain);
    const auto imprinted = [&] {
        const Dual<2> first = pressed(axes.across, pitch.x, branch(field, 0U));
        const Dual<2> second = pressed(axes.along, pitch.y, branch(field, 1U));
        return (first + second - first * second) * mark;
    };
    return mark > 0.0F ? imprinted() : Dual<2>();
}

inline auto material_mold::shadows(const Strand_guide axes, const uint field) const -> Dual<2> {
    constexpr float breadth = 0.1F;
    const float mean = breadth * metal::sqrt(M_PI_F);
    const auto gathered = [&](const Dual<2> away, const float seen) { return (mound(away, breadth * chain, metal::length(away.slope)) - mean) * (rib * seen); };
    return rib > 0.0F && mesh <= 0.0F ? nearest_wire(axes.along, chain, unevenness, branch(field, 1U), gathered) : Dual<2>();
}

inline auto material_mold::rim(const Surface_location at, const uint field) const -> Dual<2> {
    constexpr float raggedness = 0.3F;
    constexpr float persistence = 0.6F;
    constexpr float tongue = 6.0F;
    const auto beyond = [&](const int axis) { return abs(plane_axis(at, axis == 0 ? float2(1.0F, 0.0F) : float2(0.0F, 1.0F)) - float2(center)[axis]) - 0.5F * float2(size)[axis]; };
    const Dual<2> cut = max(beyond(0), beyond(1));
    return deckle > 0.0F ? cut + ruggedness(at, float3(tongue * deckle), persistence, field) * (raggedness * deckle) : cut;
}

// --- [FORMATION]

static inline auto clouded(const Surface_location at, const float reach, const float hurst, const uint field) -> metal::array<Dual<2>, 2> {
    const Wander drift = wander(at.point, reach, hurst, 1.0F, at.footprint(), field);
    const auto cloud = [&](const int lane) { return with<&Dual<2>::variance>(along(drift.relief(lane), at) * (1.0F / drift.deviation), metal::saturate(1.0F - drift.seen)); };
    return {{cloud(0), cloud(1)}};
}

inline auto material_paper::operator()(const Surface_state held) const -> Surface_state {
    constexpr float flocculation = 0.15F;
    constexpr float woolen = 0.5F;
    constexpr float3 stilbene(0.05F, 0.0F, 1.0F);
    const Surface_location at = held.stock;
    const Strand_guide run = straight_guide(at, mold.direction);
    const float open = (1.0F - pulp.density / cellulose_density) * metal::sqrt(1.0F - pulp.beating);
    const float caliper = pulp.weight / (cellulose_density * (1.0F - open));

    const auto furnish = with<&material_strands::seed>(pulp.fibers, branch(pulp.fibers.seed, seed));
    const Strand_sample web = furnish(run);
    const Dual<2> fibers = web.area() - shading::removed_share(furnish.density);
    const auto clouds = clouded(at, pulp.floc, flocculation, branch(seed, 0U));
    const auto grain = tooth > 0.0F ? clouded(at, felt, woolen, branch(seed, 1U))[0] * tooth : Dual<2>();
    const Dual<2> thinned = mold.grooves(run, branch(seed, 2U)) + mold.watermark;
    const Dual<2> gathered = clouds[0] * pulp.formation + mold.shadows(run, branch(seed, 2U));

    const Dual<2> rim = mold.bounded() ? mold.rim(at, branch(seed, 3U)) : held.edge;
    const Dual<2> spread_out = mold.bounded() && mold.deckle > 0.0F ? smoothstep(0.0F, 1.0F, rim * (-1.0F / mold.deckle)) : Dual<2>(1.0F);
    const Dual<2> mass = max(1.0F + gathered + (fibers * metal::abs(furnish.depth) - thinned) * (1.0F / caliper), 0.0F) * spread_out;

    const float tone = metal::exp(pulp.mottle * clouds[1].value + pulp.contrast * fibers.value);
    const Sheet_body whole = sheet_body(float3(pulp.color), pulp.scattering) * pulp.weight;
    const Sheet_body body{whole.absorption * tone, whole.scattering * (1.0F - pulp.beating)};
    const float deviation = metal::sqrt(metal::max(mass.variance, 0.0F));
    const metal::array<Sheet_body, 2> pulps{{body * metal::max(mass.value - deviation, 0.0F), body * (mass.value + deviation)}};

    struct Strewn_sheet {
        metal::array<shading::Sheet, 2> light;
        Dual<2> rise = 0.0F;
        float3 spread = 0.0F;
        uint element;
    };

    const Strewn_sheet plain{.light = {{pulps[0].light(), pulps[1].light()}}, .element = web.coverage() > 0.5F ? web.element : held.element};
    const Strewn_sheet strewn = fold(Steps<material_paper_inclusions>(), plain, [&](const uint index, const Strewn_sheet before) {
        const material_paper_inclusion own = inclusions[index];
        const auto strands = with<&material_strands::seed>(own.strands, branch(own.strands.seed, branch(seed, 4U + index)));
        const auto laid = [&]() -> Strewn_sheet {
            const Strand_sample found = strands(run);
            const float covered = found.coverage();
            const shading::Sheet matter = (sheet_body(float3(own.color), own.scattering) * (cellulose_density * metal::abs(strands.depth))).light();
            const auto veiled = [&](const uint side) {
                const shading::Sheet stacked = laid_over(laid_over((pulps[side] * own.cover).light(), matter), (pulps[side] * (1.0F - own.cover)).light());
                return before.light[side] * (1.0F - covered) + stacked * covered;
            };
            return {
                .light = {{veiled(0U), veiled(1U)}},
                .rise = before.rise + found.height * own.lift,
                .spread = before.spread + found.spread * (own.lift * own.lift),
                .element = covered > 0.5F ? found.element : before.element
            };
        };
        return strands.active() ? laid() : before;
    });

    const auto matted = roughened(dielectric_surface(float3(1.0F), roughness), web.spread + strewn.spread, at);
    const auto sheet = with<&metal_surface_properties::diffuse_roughness,
        &metal_surface_properties::subsurface_radius,
        &metal_surface_properties::thin_wall,
        &metal_surface_properties::thickness,
        &metal_surface_properties::fluorescence,
        &metal_surface_properties::opacity>(lit_through(matted, strewn.light[0] * 0.5F + strewn.light[1] * 0.5F),
        diffuse_roughness,
        float4(float3(caliper), 1.0F),
        1.0F,
        caliper * mass.value,
        float4(stilbene, brightener),
        remaining * (mold.bounded() ? coverage(rim).value : 1.0F));
    return held.replaced(sheet, 1.0F, held.constituent)
               .with<&Surface_state::pores, &Surface_state::edge, &Surface_state::element>(open * (1.0F - sizing), mold.bounded() ? max(held.edge, rim) : held.edge, strewn.element)
               .raised(gathered * (0.5F * caliper) + grain - thinned + web.height + strewn.rise)
           >> coating >> calendering;
}

#endif
