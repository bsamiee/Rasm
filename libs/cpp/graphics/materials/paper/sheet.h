#pragma once

#include "data/parameters/vectors.h"
#include "graphics/materials/fibers/interlacing.h"
#include "graphics/materials/fibers/strands.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/fields/paper.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(color) material_pulp {
    material_strands fibers MEANING("Fibers seen one by one at the face, with their dimensions and alignment");
    packed_float3 color COLOR("Color of a thick stack of the paper, linear Rec.709");
    shading_paper_grade grade;
    float beating PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the fibers' free surface that further beating bonds, which closes and clears the sheet");
    float mottle PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the logarithm of absorption between flocs, high for recycled pulp") USUAL(0.0F, 0.2F);
    float contrast PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Further absorption of the fibers seen one by one, as a logarithm") USUAL(0.0F, 0.4F);
    float lift PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of their thickness those fibers stand out of the face, low where the sheet dried against a smooth cylinder") USUAL(0.1F, 0.8F);
} material_pulp;

typedef struct SUBJECT(pattern) material_mold {
    material_interlacing wires MEANING("Wires the water drained through, as laid wires under the chain wires that hold them, or a woven mesh");
    material_interlacing ribs MEANING("Extra fiber in a bundle or over a wooden rib of the mold. Matching the seed and place of a chain wire keeps its shadow beside it");
    float kept PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the relief of the wires the wet sheet keeps") USUAL(0.0F, 0.1F);
    float watermark PARAMETER(
        parameter_unit_meter, -0.001F, 0.001F, "Height the mold stands out here, thinning the pulp over it, below 0 for a hollow that gathers it. A picture or stroke draws the figure")
        USUAL(-0.00005F, 0.00005F);
    packed_float2 size PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Width and height within the deckle, 0 for a web without edges") USUAL(0.1F, 1.0F);
    packed_float2 center PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Middle of that sheet");
    float deckle PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance over which pulp that crept under the deckle thins out, 0 for a cut edge") USUAL(0.002F, 0.015F);
#ifdef __METAL_VERSION__
    static auto relief(const material_interlacing& laid, const Surface_location& at, const Pattern_period period) -> Dual<2>;

    auto bounded() const -> bool { return size.x > 0.0F && size.y > 0.0F; }

    auto rim(const Surface_location& at, const uint field) const -> Dual<2>;
#endif
} material_mold;

typedef struct SUBJECT(pattern) material_paper_inclusion {
    material_strands strands MEANING("Bark fibers, silk threads, shives, petals or flecks, by their length, width and number");
    packed_float3 color COLOR("Color of a thick layer of them, linear Rec.709");
    float scattering PARAMETER(parameter_unit_square_meter_per_kilogram, 0.0F, 500.0F, "Light a kilogram of them over a square meter turns back") USUAL(2.0F, 40.0F);
    float cover PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the pulp lying over them") USUAL(0.0F, 0.5F);
    float lift PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of their thickness standing out of the face");
} material_paper_inclusion;

ROWS(material_paper_inclusion);

typedef struct ROLE(substance, 0.1F) SUBJECT(form) material_paper {
    material_pulp pulp;
    material_mold mold;
    material_paper_inclusion_rows inclusions MEANING("Matter strewn in the vat or laid on the wet sheet, each kind over the one before");
    material_roughness tooth MEANING("Grain the felt, the plates or the drying loft leaves on the face");
    float sizing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the pores gelatin, starch or rosin closes, which keeps ink and damp at the face");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the fibers and their size") USUAL(0.4F, 0.9F);
    float diffuse_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Flattening of the diffuse falloff by loose fibers") USUAL(0.2F, 0.8F);
    float brightener PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the ultraviolet the sheet takes in that a brightener gives back as blue light") USUAL(0.0F, 0.6F);
    float missing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the sheet cut or eaten away. A picture or shape draws the hole");
    uint32_t seed SEED("Draw of the vat");
#ifdef __METAL_VERSION__
    auto spacings() const -> metal::array<shading_pattern_steps, 1> { return {{mold.wires.ways.count > 0U ? mold.wires.step() : mold.ribs.step()}}; }
#endif
    STAGE
} material_paper;

typedef struct ROLE(finish, 0.05F) SUBJECT(light) material_paper_coating {
    packed_float3 color COLOR("Color of a thick layer of the coating, linear Rec.709");
    float weight PARAMETER(parameter_unit_kilogram_per_square_meter, 0.0F, 0.2F, "Mean mass laid on a square meter of one side, 0 for an uncoated sheet") USUAL(0.005F, 0.03F);
    float density PARAMETER(parameter_unit_kilogram_per_cubic_meter, 300.0F, 5000.0F, "Mass over volume of the dried coating") USUAL(1100.0F, 1700.0F);
    float scattering PARAMETER(parameter_unit_square_meter_per_kilogram, 0.0F, 1000.0F, "Light a kilogram over a square meter turns back") USUAL(80.0F, 250.0F);
    float leveling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Curtain that follows the sheet at 0, blade that scrapes it level at 1, filling hollows with what it takes off the crests");
    float reach PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of the widest hollow it fills, broader waves of the sheet keeping their height, 0 for a sheet brought to one level")
        USUAL(0.0005F, 0.005F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the coating") USUAL(0.15F, 0.6F);
    float brightener PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the ultraviolet the coating takes in that a brightener gives back as blue light") USUAL(0.0F, 0.6F);
    uint32_t sides PARAMETER(parameter_unit_one, 1, 2, "Sides coated");
    STAGE
} material_paper_coating;

#ifdef __METAL_VERSION__

#include "graphics/materials/coatings/paint.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#include "graphics/shading/surfaces/sheets.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float3 brightener_light(0.05F, 0.0F, 1.0F);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MOLD]

inline auto material_mold::relief(const material_interlacing& laid, const Surface_location& at, const Pattern_period period) -> Dual<2> {
    constexpr float distant = 64.0F;
    const auto settled = [&] {
        const float span = distant * fold(Steps<field_rows_limit>(laid.ways.count), 0.0F, [&](const uint way, const float widest) { return metal::max(widest, laid.ways.first[way].pitch); });
        return laid(at.widened(safe_div(span, at.footprint())), period).height.value;
    };
    return laid.ways.count > 0U ? laid(at, period).height - settled() : Dual<2>();
}

inline auto material_mold::rim(const Surface_location& at, const uint field) const -> Dual<2> {
    constexpr float raggedness = 0.3F;
    constexpr float tongue = 6.0F;
    constexpr float torn = 0.75F;
    const auto beyond = [&](const int axis)
                            __attribute__((always_inline)) { return abs(plane_axis(at, axis == 0 ? float2(1.0F, 0.0F) : float2(0.0F, 1.0F)) - float2(center)[axis]) - 0.5F * float2(size)[axis]; };
    const Dual<2> cut = max(beyond(0), beyond(1));
    return deckle > 0.0F ? cut + rough(at, float3(tongue * deckle), torn, field) * (raggedness * deckle) : cut;
}

// --- [FORMATION]

[[gnu::always_inline]] inline auto material_paper::operator()(const Surface_state held) const -> Surface_state {
    constexpr float cellulose_density = 1500.0F;
    const Surface_location at = held.stock;
    const shading_paper_grade grade = pulp.grade;
    const Strand_guide run = straight_guide(at, grade.grain, held.period);
    const float open = metal::max(1.0F - grade.density / cellulose_density, 0.0F) * metal::sqrt(1.0F - pulp.beating);
    const float caliper = grade.weight / (cellulose_density * (1.0F - open));

    const auto furnish = with<&material_strands::seed>(pulp.fibers, branch(pulp.fibers.seed, seed));
    const Strand_sample web = furnish.sampled<4U * material_strand_visits>(run);
    const float cover = -expm1(-furnish.density);
    const float width = furnish.width;
    const Dual<2> drift = grain_deviation(at, width, frequency_clamp(safe_div(at.footprint(), width)), cover, branch(furnish.seed, 1U));
    const Dual<2> fibers = saturate(web.area() + drift * metal::sqrt(cover * (1.0F - cover))) - cover;
    const Dual<2> lifted = web.height + drift * metal::sqrt(metal::max(web.height.variance, 0.0F));
    const auto clouds = [&](const uint lane) { return grade.clouds(at, branch(branch(seed, 0U), lane)); };
    const Dual<2> thinned = (mold.kept > 0.0F ? material_mold::relief(mold.wires, at, held.period) * mold.kept : Dual<2>()) + mold.watermark;
    const Dual<2> gathered = clouds(0U) * grade.formation + material_mold::relief(mold.ribs, at, held.period) * (1.0F / caliper);

    const Dual<2> rim = mold.bounded() ? mold.rim(at, branch(seed, 2U)) : Dual<2>(-INFINITY);
    const Dual<2> spread_out = mold.bounded() && mold.deckle > 0.0F ? smoothstep(0.0F, 1.0F, rim * (-1.0F / mold.deckle)) : Dual<2>(1.0F);
    const Dual<2> mass = max(1.0F + gathered + (fibers * metal::abs(furnish.depth) - thinned) * (1.0F / caliper), 0.0F) * spread_out;

    const Dual<2> tooth_height = tooth(at, branch(seed, 1U));
    const float unevenness = safe_div(tooth_height.value, tooth.amplitude) + gathered.value - thinned.value;
    const float tone = metal::exp(pulp.contrast * fibers.value) / surface_tone(held, tooth.wavelength, unevenness, pulp.mottle, pulp.mottle > 0.0F ? clouds(1U).value : 0.0F);
    const Pigment whole = Pigment::from(float3(pulp.color), grade.scattering) * grade.weight;
    const Pigment body{whole.absorption * tone, whole.scattering * (1.0F - pulp.beating)};
    const float deviation = metal::sqrt(metal::max(mass.variance, 0.0F));
    const metal::array<Pigment, 2> pulps{{body * metal::max(mass.value - deviation, 0.0F), body * (mass.value + deviation)}};

    struct Strewn_sheet {
        metal::array<graphics::shading::Sheet, 2> light;
        Dual<2> rise = 0.0F;
        uint element;
    };

    const Strewn_sheet plain{.light = {{graphics::shading::layer_light(pulps[0]), graphics::shading::layer_light(pulps[1])}}, .element = web.coverage() > 0.5F ? web.element : held.element};
    const Strewn_sheet strewn = fold(Steps<field_rows_limit>(inclusions.count), plain, [&](const uint index, const Strewn_sheet before) __attribute__((always_inline)) {
        const material_paper_inclusion own = inclusions.first[index];
        const auto strands = with<&material_strands::seed>(own.strands, branch(own.strands.seed, branch(seed, 3U + index)));
        const auto laid = [&]() __attribute__((always_inline)) -> Strewn_sheet {
            const Strand_sample found = strands.sampled<4U * material_strand_visits>(run);
            const float covered = found.coverage();
            const Pigment matter = Pigment::from(float3(own.color), own.scattering) * (cellulose_density * metal::abs(strands.depth));
            const auto veiled = [&](const uint side) {
                const auto stack = graphics::shading::Stacked_light{}.under(pulps[side] * (1.0F - own.cover)).under(matter).under(pulps[side] * own.cover);
                return before.light[side] * (1.0F - covered) + stack.sheet() * covered;
            };
            return {.light = {{veiled(0U), veiled(1U)}}, .rise = before.rise + found.height * own.lift, .element = covered > 0.5F ? found.element : before.element};
        };
        return strands.active() ? laid() : before;
    });

    const auto sheet = with<&shading_surface_properties::diffuse_roughness,
        &shading_surface_properties::subsurface_radius,
        &shading_surface_properties::thickness,
        &shading_surface_properties::fluorescence,
        &shading_surface_properties::opacity>(graphics::shading::lit_through(dielectric_surface(float3(1.0F), roughness), strewn.light[0] * 0.5F + strewn.light[1] * 0.5F),
        diffuse_roughness,
        float4(float3(caliper), 1.0F),
        caliper * mass.value + grade.pressed * thinned.value,
        float4(brightener_light, brightener),
        (1.0F - missing) * shape_coverage(rim).value);
    return held.replaced(sheet, 1.0F, held.constituent)
        .with<&Surface_state::pores, &Surface_state::pore_depth, &Surface_state::edge, &Surface_state::boundary_distance, &Surface_state::element>(
            open * (1.0F - sizing), mass * caliper, max(held.edge, rim), metal::min(held.boundary_distance, metal::max(-rim.value, 0.0F)), strewn.element)
        .raised(gathered * (0.5F * caliper) + tooth_height - thinned * (1.0F - grade.pressed) + lifted * pulp.lift + strewn.rise);
}

// --- [COATING]

[[gnu::always_inline]] inline auto material_paper_coating::operator()(const Surface_state held) const -> Surface_state {
    constexpr float farthest = 32.0F;
    const auto coated = [&]() __attribute__((always_inline)) {
        const float depth = weight / density;
        const auto bridged = [&] {
            const Dual<2> fill = laid_over(held, material_film{.thickness = depth, .filling = reach}).level.without_unresolved_variance() - held.coat.without_unresolved_variance();
            return with<&Dual<2>::variance, &Dual<2>::slope_covariance>(-fill, held.height.variance, held.height.slope_covariance);
        };
        const Dual<2> standing = reach * held.surroundings.finest > 0.0F ? bridged() : held.height;
        const float share = 1.0F / (1.0F + metal::exp(metal::clamp(2.0F * leveling * standing.value / depth, -farthest, farthest)));
        const float taken = 4.0F * leveling * share * (1.0F - share);
        const float laid = 2.0F * depth * share;
        const Layer_section coat = Layer_section::remaining(standing.mapped(laid, -taken, 2.0F * leveling * taken * (1.0F - 2.0F * share) / depth) - held.surroundings.worn);
        const Dual<2> left = coat.area * coat.thickness;
        const Dual<2> face = added(held.height, left, -1.0F);
        const float covered = coat.area.value * metal::saturate(2.0F * coat.thickness.value / depth);
        const auto lit = [&](const float thick) __attribute__((always_inline)) { return graphics::shading::layer_light(Pigment::from(float3(color), scattering) * (density * thick)); };
        const graphics::shading::Sheet layer = lit(left.value);
        const graphics::shading::Sheet front = laid_over(layer, graphics::shading::sheet_light(held.surface));
        const float4 beneath = held.surface.fluorescence;
        const float2 given(brightener * covered, beneath.a * layer.transmitted.b * layer.transmitted.b);
        const float glow = given.x + given.y;
        const auto finished = with<&shading_surface_properties::roughness, &shading_surface_properties::anisotropy, &shading_surface_properties::fluorescence, &shading_surface_properties::thickness>(
            graphics::shading::lit_through(held.surface, sides > 1U ? laid_over(front, lit(laid)) : front),
            metal::mix(held.surface.roughness, roughness, covered),
            held.surface.anisotropy * (1.0F - covered),
            float4(safe_div(brightener_light * given.x + beneath.rgb * given.y, float3(glow), beneath.rgb), metal::min(glow, 1.0F)),
            held.surface.thickness + left.value + laid * float(sides > 1U));
        return held.with<&Surface_state::surface, &Surface_state::height, &Surface_state::coat, &Surface_state::pores>(finished, face, face, held.pores * (1.0F - covered));
    };
    return weight > 0.0F ? coated() : held;
}

#endif
