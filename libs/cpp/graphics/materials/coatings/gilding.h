#pragma once

#include "../layouts/units.h"
#include "../metals/alloys.h"
#include "films.h"
#include "../../shading/primitives.h"
#include "../../shading/spectra.h"
#include "../../shading/substances.h"
#include "../stage.h"
#include "../structure/fractures.h"
#include "../structure/strands.h"
#include "../weathering/fronts.h"
#include "strokes.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.3F) material_metal_leaf {
    metal_conductor metal MEANING("Measured index and extinction of the metal by wavelength");
    material_tarnish tarnish MEANING("Film the metal grows in air");
    material_units leaves MEANING("Part of each leaf the next ones leave bare, its breaks tearing the leaf along its laps");
    material_strands wrinkles MEANING("Creases left where the leaf settled");
    material_strokes burnishing MEANING("Strokes of the stone or cloth that pressed the leaf");
    material_fractures tears MEANING("Cracks that opened as the leaf stretched over its ground, more of them where losses run fast");
    material_fronts losses MEANING("How misses and rubbed places start and spread");
    float dose PARAMETER(parameter_unit_one, 0.0F, 1000000.0F, "Handling and age the leaf went through, in the unit of the losses, 0 for a whole one");
    packed_float2 lap PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Narrowest and widest strip a leaf lays over the ones before it") USUAL(0.002F, 0.012F);
    float thickness PARAMETER(parameter_unit_micrometer, 0.0F, 10.0F, "Mean thickness of a leaf, 0 for none") USUAL(0.05F, 0.6F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the logarithm of that thickness between leaves") USUAL(0.0F, 0.5F);
    float pinholes PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the ground that shows through pores of one leaf of that thickness, 2 leaves leaving its square") USUAL(0.0F, 0.1F);
    float burnished PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the way from the roughness of the ground to that of the stone the leaf was pressed");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness the stone leaves") USUAL(0.03F, 0.2F);
    STAGE
} material_metal_leaf;

typedef struct ROLE(finish, 0.3F) material_gilding {
    material_coating bole MEANING("Clay or oil size that holds the leaf and shows where it is lost");
    material_metal_leaf leaf;
    STAGE
} material_gilding;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_metal_leaf::operator()(const Surface_state held) const -> Surface_state {
    constexpr float micrometer = 1.0e-6F;
    constexpr float round_trip = 4.0F * math_tau;
    const auto laid = [&] {
        const Laid_unit leaf = leaves.laid(held.with<&Surface_state::height, &Surface_state::coat>(Dual<2>(), Dual<2>()));
        const Surface_location stock = leaf.state.stock;
        const float4 draws = drawn(int4(as_type<int>(leaf.state.element), 0, 0, 0), leaves.seed);
        const auto overlapped = [&](const int axis) {
            const Dual<2> inside(leaf.local[axis] + leaf.half_extent[axis], float2(stock.dx[axis], stock.dy[axis]));
            return 1.0F + coverage(inside - metal::mix(lap[0], lap[1], draws[axis])) - coverage(inside);
        };
        const Dual<2> layers = overlapped(0) * overlapped(1) * lognormal(spread, normal_quantile(draws.z));

        const Surface_state stretched = held.with<&Surface_state::edge>(leaf.state.edge);
        const auto cracked = [&] {
            const material_fractures set = with<&material_fractures::share>(tears, tears.share * growth_rate(losses.preference, stretched, branch(losses.seed, 1U)).value);
            const Fractured crack = fractures(set, stock);
            return crack.presence > 0.0F ? crack.within(crack.opening) : Dual<2>();
        };
        const auto worn = [&] { return losses(stretched, dose).covered; };
        const Dual<2> kept = (1.0F - (tears.sheets + tears.divisions > 0U ? cracked() : Dual<2>())) * (1.0F - (dose > 0.0F ? worn() : Dual<2>())) * (1.0F - leaf.state.wear);

        const Strand_sample creases = wrinkles.density > 0.0F ? wrinkles(straight_guide(stock, 0.0F)) : empty_strands();
        const Stroked hand = burnishing.laid(held.site, 0.0F);
        const float pressed = metal::saturate(burnished * hand.load.value) * hand.cover.value;
        const float ground = metal::mix(held.surface.roughness, held.surface.coat_roughness, held.surface.coat.a);
        const auto smooth = roughened(dielectric_surface(float3(1.0F), metal::mix(ground, roughness, pressed)), creases.spread + hand.spread, held.site);
        const Surface_state bright = held.with<&Surface_state::surface, &Surface_state::stock>(smooth, stock) >> material_alloy{.metal = metal} >> tarnish;

        const auto absorbed = [&](const Wavelengths at) { return metal::exp(-round_trip * thickness * layers.value * metal.extinction(at) / at.length); };
        const float3 passed = metal::mix(metal::saturate(observed(visible_light, illuminant_d65, absorbed).reflectance()), float3(1.0F), metal::powr(pinholes, layers.value));
        const float clear = metal::max3(passed.r, passed.g, passed.b);
        const float4 tint(safe_div(passed, float3(clear)), 1.0F);
        const auto shown = with<&metal_surface_properties::base, &metal_surface_properties::conductor, &metal_surface_properties::specular>(
            held.surface, held.surface.base * tint, held.surface.conductor * tint, held.surface.specular * tint);

        const Dual<2> rise = (leaf.state.height + creases.height + hand.rise + layers * (micrometer * thickness)) * kept;
        const Dual<2> bed = held.height * (1.0F - kept.value) + held.coat * kept.value;
        return held.with<&Surface_state::height, &Surface_state::coat, &Surface_state::oxide>(bed + rise, held.coat + rise, metal::mix(held.oxide, bright.oxide, kept.value))
            .replaced(phase_mixed(shown, bright.surface, 1.0F - clear), kept, held.constituent + 1U);
    };
    return thickness > 0.0F ? laid() : held;
}

inline auto material_gilding::operator()(const Surface_state held) const -> Surface_state { return held >> bole >> leaf; }

#endif

// --- [PRESETS] -------------------------------------------------------------------------

#if __STDC_HOSTED__ || defined(__METAL_VERSION__)

// --- [GROUNDS]

#define BOLE(earth, gloss) .film = {.colorants = {{(earth), 0.3F}}, .thickness = 0.0001F, .leveling = 0.003F, .cling = 0.5F, .unevenness = 0.08F, .reach = 0.1F, .roughness = (gloss), .ior = 1.5F}

PRESET material_coating material_coating_red_bole = {BOLE(pigment_iron_oxide_red, 0.32F), .seed = 71U};
PRESET material_coating material_coating_black_bole = {BOLE(pigment_ivory_black, 0.3F), .seed = 72U};
PRESET material_coating material_coating_oil_size = {BOLE(pigment_yellow_ochre, 0.42F), .strokes = material_strokes_brush, .seed = 73U};

#undef BOLE

// --- [MARKS]

PRESET material_strands material_strands_leaf_wrinkles = {.length = 0.008F, .length_spread = 1.2F, .width = 8.0e-5F, .width_spread = 1.0F, .depth = 1.4e-6F, .depth_spread = 1.0F, .curvature_spread = 80.0F, .orientation_spread = 3.1416F, .density = 0.1F, .density_spread = 2.0F, .taper = 0.9F, .seed = 1U};
PRESET material_strokes material_strokes_agate = {.pass = {0.05F, 0.004F}, .overlap = 0.3F, .direction = 0.6F, .swing = 0.3F, .bow = 2.0F, .feather = 0.002F, .load = 0.1F,
    .marks = {.length = 0.03F, .length_spread = 1.0F, .width = 2.0e-4F, .width_spread = 1.0F, .depth = -4.0e-7F, .depth_spread = 1.0F, .orientation_spread = 0.03F, .density = 0.3F, .density_spread = 1.0F, .taper = 0.7F, .displaced = 0.6F, .seed = 2U}, .seed = 3U};
PRESET material_fractures material_fractures_leaf = {.walls = {.amplitude = 6.0e-4F, .reach = 0.008F, .hurst = 0.75F, .ductility = 0.2F}, .across = 0.03F, .along = 0.04F, .turn = 0.6F, .spread = 0.9F, .bend = 0.4F, .share = 0.2F, .aperture = 6.0e-5F, .aperture_spread = 0.7F, .scaling = 0.7F, .zone = 0.08F, .zoning = 0.6F,
    .sheets = 2U, .ratio = 0.5F, .taper = 0.6F, .segment = 1.0F, .branches = 1U, .branch_angle = 0.5F, .branch_length = 0.3F, .seed = 4U};
PRESET material_fronts material_fronts_holidays = {.preference = {.edge = 1.5F, .seam = 1.5F, .reach = 0.004F, .clustering = 0.8F, .cluster = 0.15F}, .sites = {.spacing = 0.03F, .delay = 25.0F, .speed = 0.002F, .speed_spread = 1.5F, .raggedness = 0.06F, .generations = 3U}, .grain = 0.003F, .seed = 5U};
PRESET material_fronts material_fronts_rubbing = {.preference = {.edge = 3.0F, .seam = 1.0F, .pit = -2.0F, .reach = 0.004F, .clustering = 1.0F, .cluster = 0.2F}, .sites = {.spacing = 0.05F, .delay = 4.0F, .speed = 0.004F, .speed_spread = 1.5F, .raggedness = 0.2F, .generations = 3U}, .grain = 0.012F, .seed = 6U};

// --- [LEAVES]

#define LEAF(kind, bared, gauge, pores) .metal = (kind), .thickness = (gauge), .spread = 0.3F, .pinholes = (pores), .lap = {0.003F, 0.01F}, .wrinkles = material_strands_leaf_wrinkles, .tears = material_fractures_leaf, \
    .leaves = {.cell = material_cell_stack, .size = {(bared), (bared)}, .cut = {1.0F, 1.0F, 0.0F}, .seed = 7U, \
        .tolerance = {.size = {0.001F, 0.001F}, .turn = 0.012F, .wander = 1.5e-4F, .reach = 0.02F, .raggedness = 0.5F, .drift = 0.003F, .span = 0.6F}, \
        .edge = {.breaks = {.share = 0.05F, .size = 0.003F, .slope = 1.0e-4F, .jag = 0.3F, .raggedness = 0.55F, .halvings = 2U}, .width = 4.0e-4F, .depth = 3.0e-6F, .fullness = 2.0F}}

PRESET material_metal_leaf material_metal_leaf_burnished_gold = {LEAF(conductor_gold, 0.074F, 0.12F, 0.02F), .losses = material_fronts_holidays, .dose = 1.0F, .burnishing = material_strokes_agate, .burnished = 0.95F, .roughness = 0.05F};
PRESET material_metal_leaf material_metal_leaf_matte_gold = {LEAF(conductor_gold, 0.074F, 0.12F, 0.02F), .losses = material_fronts_holidays, .dose = 1.0F};
PRESET material_metal_leaf material_metal_leaf_rubbed_gold = {LEAF(conductor_gold, 0.074F, 0.12F, 0.06F), .losses = material_fronts_rubbing, .dose = 3.0F, .burnishing = material_strokes_agate, .burnished = 0.6F, .roughness = 0.1F};
PRESET material_metal_leaf material_metal_leaf_silver = {LEAF(conductor_silver, 0.088F, 0.2F, 0.012F), .tarnish = material_tarnish_silver, .losses = material_fronts_holidays, .dose = 1.0F, .burnishing = material_strokes_agate, .burnished = 0.9F, .roughness = 0.06F};
PRESET material_metal_leaf material_metal_leaf_composition = {LEAF(conductor_brass_85_15, 0.133F, 0.5F, 0.004F), .tarnish = material_tarnish_brass, .losses = material_fronts_holidays, .dose = 1.5F};

#undef LEAF

// --- [GILDING]

PRESET material_gilding material_gilding_water = {.bole = material_coating_red_bole, .leaf = material_metal_leaf_burnished_gold};
PRESET material_gilding material_gilding_oil = {.bole = material_coating_oil_size, .leaf = material_metal_leaf_matte_gold};
PRESET material_gilding material_gilding_antique = {.bole = material_coating_red_bole, .leaf = material_metal_leaf_rubbed_gold};
PRESET material_gilding material_gilding_silver = {.bole = material_coating_black_bole, .leaf = material_metal_leaf_silver};
PRESET material_gilding material_gilding_dutch_metal = {.bole = material_coating_red_bole, .leaf = material_metal_leaf_composition};

#endif
