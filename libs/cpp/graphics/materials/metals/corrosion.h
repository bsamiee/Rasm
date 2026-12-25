#pragma once

#include "../weathering/growth.h"
#include "../weathering/leaks.h"
#include "../../shading/primitives.h"
#include "../stage.h"
#include "../weathering/fronts.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_climate {
    float temperature PARAMETER(parameter_unit_kelvin, 253.0F, 313.0F, "Mean of the year");
    float humidity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Relative humidity, mean of the year") USUAL(0.34F, 0.93F);
    float sulfur PARAMETER(parameter_unit_one, 0.0F, 300.0F, "Sulfur dioxide settling in a day, mg/m²") USUAL(0.7F, 150.4F);
    float chloride PARAMETER(parameter_unit_one, 0.0F, 1500.0F, "Sea salt chloride settling in a day, mg/m²") USUAL(0.4F, 760.5F);
} material_climate;

typedef struct material_pollutant_response {
    float loss PARAMETER(parameter_unit_micrometer, 0.0F, 100.0F, "Metal lost in the first year at 1 mg/(m² d) in dry air at the reference temperature (ISO 9223)");
    float exponent PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Power of the amount that settles");
    float humidity PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Growth of the logarithm of the loss from dry air to saturated");
    float reference PARAMETER(parameter_unit_kelvin, 250.0F, 320.0F, "Temperature the two rates below count from");
    float cooling PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Growth of the logarithm of the loss per kelvin below it");
    float warming PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Growth of the logarithm of the loss per kelvin above it");
} material_pollutant_response;

typedef struct material_corrodibility {
    material_pollutant_response sulfur MEANING("Answer to sulfur dioxide");
    material_pollutant_response chloride MEANING("Answer to sea salt");
    float exponent PARAMETER(parameter_unit_one, 0.1F, 1.0F, "Exponent of the loss over years, low where the product protects the metal (ISO 9224)") USUAL(0.3F, 0.9F);
    float steady PARAMETER(parameter_unit_year, 0.1F, 100.0F, "Time after which the loss grows at a constant rate, 20 in ISO 9224");
    float density PARAMETER(parameter_unit_one, 1000.0F, 23000.0F, "Density of the metal, kg/m³");
    uint32_t reserved;
} material_corrodibility;

typedef struct material_corrosion_product {
    material_matter matter;
    float density PARAMETER(parameter_unit_one, 0.0F, 8000.0F, "Density of the solid, kg/m³");
    float metal PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mass of metal in a mass of product");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the lost metal that stays in this layer, the rest washing away");
    float limit PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Thickness at which dissolving balances growth, 0 for no such layer");
    float onset PARAMETER(parameter_unit_year, 0.0F, 100.0F, "Time before the first of it forms");
} material_corrosion_product;

typedef struct material_pitting {
    material_sites sites MEANING("Places where the film breaks and attack goes inward");
    float depth PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Depth of a pit over its radius, 0 for none") USUAL(0.05F, 0.6F);
    float rim PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Height of the raised rim over the depth of the pit");
    float width PARAMETER(parameter_unit_one, 0.001F, 1.0F, "Width of the rim over the radius of the pit");
    float largest PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Radius at which a pit stops");
    float cleared PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the outer layer missing from the floor of a pit");
    float chloride PARAMETER(parameter_unit_one, 0.0F, 1500.0F, "Sea salt settling in a day at which pits form at half their full rate, mg/m², 0 for any air") USUAL(30.0F, 600.0F);
} material_pitting;

typedef struct material_scaling {
    material_sites sites MEANING("Places where the layer lifts and lets go");
    float onset PARAMETER(parameter_unit_year, 0.0F, 200.0F, "Age at which the layer starts to lift");
    float lift PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Height of a blister at its crown");
    float lamella PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Thickness of one sheet of the layered product, 0 for one that never sheds") USUAL(0.00005F, 0.001F);
    float step PARAMETER(parameter_unit_meter, 0.00001F, 0.1F, "Distance between the broken edges of two sheets");
    float crack PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Width of the cracks between lifting plates") USUAL(0.0F, 0.001F);
    float regrowth PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the first rate at which bared ground corrodes again under its inner layer");
} material_scaling;

typedef struct material_streaking {
    material_fronts tracks MEANING("Points the water starts from");
    material_run run MEANING("Shape it cuts below each");
    float threshold PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Flow that starts to cut, over that at the start of a full track") USUAL(0.1F, 0.5F);
    float softness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Further flow until a track is fully cut, narrow for a sharp edge") USUAL(0.02F, 0.4F);
    float washed PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the outer layer a track carries off");
    float left PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Thickness of outer product left in a track") USUAL(0.0F, 0.00002F);
    float lip PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Thickness of the lip a track dries along its edge") USUAL(0.0F, 0.00005F);
} material_streaking;

typedef struct material_corrosion_system {
    material_corrodibility metal MEANING("How the metal answers the air");
    material_corrosion_product inner MEANING("Dense layer that clings to the metal");
    material_corrosion_product outer MEANING("Loose layer the weather builds over it");
    material_fronts attack MEANING("Where the metal starts to corrode and how that spreads, its age ruling every form below");
    material_crust crust MEANING("Texture of the outer layer");
    material_pitting pitting MEANING("Attack that goes inward");
    material_scaling scaling MEANING("Lifting and falling of sheets");
    float bleed PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance dissolved product soaks past the front") USUAL(0.0F, 0.01F);
    float stain PARAMETER(parameter_unit_meter, 0.0F, 0.0001F, "Thickness of what it leaves at the front, thinning out over that distance") USUAL(0.0F, 0.000005F);
    uint32_t reserved;
    material_streaking streaking MEANING("Tracks of running water");
} material_corrosion_system;

typedef struct ROLE(wear, 0.3F) material_corrosion {
    material_corrosion_system system MEANING("Metal, its products and the forms its corrosion takes");
    material_climate climate MEANING("Air the metal stands in");
    float age PARAMETER(parameter_unit_year, 0.0F, 500.0F, "Time in the open, 0 for bright metal");
    uint32_t reserved;
    STAGE
} material_corrosion;

static_assert(sizeof(material_corrodibility) == 64U && sizeof(material_corrosion_product) == 124U && sizeof(material_streaking) == 136U);
static_assert(sizeof(material_corrosion_system) == 704U && sizeof(material_corrosion) == 728U);

#ifdef __METAL_VERSION__

struct Corroded {
    Dual<2> loss;
    Dual<2> lifted;
    Deposit inner;
    Deposit outer;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [KINETICS]

static inline auto first_year_loss(const material_corrodibility metal, const material_climate climate) -> float {
    constexpr float micrometer = 1.0E-6F;
    const auto lost = [&](const material_pollutant_response answer, const float settling) {
        const float over = climate.temperature - answer.reference;
        return answer.loss * metal::powr(settling, answer.exponent) * metal::exp(answer.humidity * climate.humidity + over * metal::select(answer.warming, answer.cooling, over < 0.0F));
    };
    return micrometer * (lost(metal.sulfur, climate.sulfur) + lost(metal.chloride, climate.chloride));
}

static inline auto loss_after(const float first_year, const material_corrodibility metal, const Dual<2> years) -> Dual<2> {
    constexpr float day = 1.0F / 365.25F;
    const float held = metal::clamp(years.value, day, metal.steady);
    const float lost = first_year * metal::powr(held, metal.exponent);
    const float rate = lost / held * metal::select(metal.exponent, 1.0F, years.value < day);
    return years.mapped(lost + rate * (years.value - held), rate);
}

static inline auto yielded(const material_corrosion_product product, const Dual<2> loss, const float metal_density) -> Dual<2> {
    return loss * safe_div(product.share * metal_density, product.density * product.metal * (1.0F - product.matter.porosity));
}

// --- [FORMS]

static inline auto pitted(const material_corrosion_system& system, const Surface_state held, const Dual<2> age, const float salt, const Corroded under) -> Corroded {
    const material_pitting pitting = system.pitting;
    const Front pit = system.attack.within(pitting.sites, 5U)(held, age * salt);
    const auto [extent, inward] = swollen(pit, pitting.largest);
    const Dual<2> rim = saturate(1.0F - abs(inward - 0.5F * pitting.width) * (2.0F / pitting.width)) * pit.covered;
    const Dual<2> deep = extent * pitting.depth;
    const Deposit outer{under.outer.depth * (1.0F - inward * pitting.cleared) + deep * rim * rim * (3.0F - 2.0F * rim) * pitting.rim, metal::mix(metal::mix(under.outer.age, age.value, inward.value), settled(age, system.outer.matter.turning).value, rim.value), under.outer.mottle, under.outer.mound * (1.0F - inward.value) + deep.value * domed(inward).value};
    return {under.loss + deep * domed(inward), under.lifted, {under.inner.depth + inward * system.inner.limit, under.inner.age, under.inner.mottle, under.inner.mound}, outer};
}

static inline auto scaled(const material_corrosion_system& system, const Surface_state held, const Dual<2> age, const float first_year, const Corroded under) -> Corroded {
    const material_scaling scaling = system.scaling;
    const Front shed = system.attack.within(scaling.sites, 6U)(held, age - scaling.onset);
    const Dual<2> whole = under.outer.depth;
    const Dual<2> steps = min(max(shed.depth, 0.0F) * (1.0F / scaling.step), whole * (1.0F / scaling.lamella)) + 1.0F;
    const float fallen = metal::floor(steps.value);
    const Dual<2> kept = max(whole - (coverage(fallen + 1.0F - steps - 0.5F * metal::length(steps.slope)) + fallen) * scaling.lamella * shed.covered, 0.0F);
    const float bared = shed.covered.value * metal::saturate(1.0F - safe_div(kept.value, whole.value));
    const Dual<2> regrown = min(yielded(system.outer, loss_after(first_year * scaling.regrowth, system.metal, max(shed.age, 0.0F)), system.metal.density), whole) * bared;
    const Dual<2> ahead = domed(1.0F + shed.depth * safe_div(1.0F, scaling.sites.spacing)) * (1.0F - shed.covered);
    const Dual<2> opening = ahead * (0.5F * scaling.crack);
    const Dual<2> crack = (coverage(shed.seam - opening) - coverage(shed.seam + opening)) * ahead;
    const Deposit outer{(kept + regrown) * (1.0F - crack), metal::mix(under.outer.age, metal::max(shed.age.value, 0.0F), bared), under.outer.mottle, under.outer.mound * (1.0F - bared)};
    return {under.loss, under.lifted + ahead * scaling.lift, under.inner, outer};
}

static inline auto streaked(const material_streaking streaking, const Surface_state held, const Dual<2> age, const Corroded under) -> Corroded {
    const auto cut = [&]() -> Corroded {
        const auto eased = [](const Dual<2> share) { return share * share * (3.0F - 2.0F * share); };
        const Dual<2> flow = (streaking.run(streaking.tracks.drawn(held), held.site.footprint(), age) - streaking.threshold) * (1.0F / metal::clamp(streaking.softness, FLT_EPSILON, streaking.threshold));
        const Dual<2> track = eased(saturate(flow));
        const Dual<2> border = eased(saturate(flow + 1.0F)) * (1.0F - track);
        const float kept = 1.0F - track.value * streaking.washed;
        const Deposit outer{under.outer.depth * (1.0F - track * streaking.washed) + track * streaking.left + border * settled(under.outer.depth, streaking.lip), under.outer.age * metal::mix(1.0F, kept, border.value), under.outer.mottle, under.outer.mound * kept};
        return {under.loss, under.lifted, under.inner, outer};
    };
    return streaking.tracks.sites.spacing > 0.0F ? cut() : under;
}

// --- [STAGE]

inline auto material_corrosion::operator()(const Surface_state held) const -> Surface_state {
    const auto weathered = [&] {
        const Front started = system.attack(held, age);
        const Dual<2> since = max(started.age, 0.0F);
        const float first_year = first_year_loss(system.metal, climate);
        const Dual<2> loss = loss_after(first_year, system.metal, since);
        const auto layer = [&](const material_corrosion_product& product) -> Deposit {
            const Dual<2> later = loss - loss_after(first_year, system.metal, min(since, product.onset));
            return {settled(yielded(product, later, system.metal.density), product.limit), metal::max(since.value - product.onset, 0.0F), {}, 0.0F};
        };
        const Deposit crust = crusted(system.crust, system.attack, held, since, layer(system.outer));
        const Deposit film = layer(system.inner);
        const Corroded mounded{loss, 0.0F, {film.depth * metal::exp(crust.mottle.ageing), film.age, crust.mottle, 0.0F}, crust};
        const Corroded dug = system.pitting.depth > 0.0F ? pitted(system, held, since, safe_div(climate.chloride, climate.chloride + system.pitting.chloride, 1.0F), mounded) : mounded;
        const Corroded broken = system.scaling.lamella > 0.0F && since.value > system.scaling.onset ? scaled(system, held, since, first_year, dug) : dug;
        const Corroded made = streaked(system.streaking, held, since, broken);

        const float share = started.covered.value;
        const float rubbed = held.surroundings.worn.value;
        const Deposit outer = made.outer.worn(rubbed);
        const Deposit inner = made.inner.worn(metal::max(rubbed - made.outer.depth.value, 0.0F));
        const metal_surface_properties surface = laid(laid(held.surface, system.inner.matter, inner), system.outer.matter, outer);
        const float hidden = share * (1.0F - metal::exp(-outer.depth.value * system.outer.matter.scattering));
        return stained(held, system.outer.matter, started.beyond(system.bleed) * system.stain).replaced(surface, started.covered, held.constituent + (hidden > 0.5F ? 2U : 1U))
            .raised((made.inner.depth + made.outer.depth + made.lifted - made.loss) * started.covered)
            .with<&Surface_state::oxide, &Surface_state::deposit, &Surface_state::pores>(metal::max(held.oxide, share * (1.0F - safe_div(surface.conductor.a, held.surface.conductor.a))),
                metal::max(held.deposit, hidden),
                metal::mix(held.pores, system.outer.matter.porosity, hidden));
    };
    return age > 0.0F ? weathered() : held;
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

// --- [CLIMATES]

PRESET material_climate material_climate_indoor = {.temperature = 293.0F, .humidity = 0.45F, .sulfur = 1.0F, .chloride = 0.5F};
PRESET material_climate material_climate_rural = {.temperature = 283.0F, .humidity = 0.77F, .sulfur = 2.0F, .chloride = 3.0F};
PRESET material_climate material_climate_urban = {.temperature = 284.0F, .humidity = 0.76F, .sulfur = 15.0F, .chloride = 5.0F};
PRESET material_climate material_climate_industrial = {.temperature = 283.0F, .humidity = 0.78F, .sulfur = 90.0F, .chloride = 10.0F};
PRESET material_climate material_climate_marine = {.temperature = 288.0F, .humidity = 0.8F, .sulfur = 5.0F, .chloride = 300.0F};

// --- [METALS]

PRESET material_corrodibility material_corrodibility_steel = {.sulfur = {.loss = 1.77F, .exponent = 0.52F, .humidity = 2.0F, .reference = 283.15F, .cooling = 0.15F, .warming = -0.054F}, .chloride = {.loss = 0.102F, .exponent = 0.62F, .humidity = 3.3F, .reference = 273.15F, .cooling = 0.04F, .warming = 0.04F}, .exponent = 0.523F, .steady = 20.0F, .density = 7850.0F};
PRESET material_corrodibility material_corrodibility_weathering_steel = {.sulfur = {.loss = 1.77F, .exponent = 0.52F, .humidity = 2.0F, .reference = 283.15F, .cooling = 0.15F, .warming = -0.054F}, .chloride = {.loss = 0.102F, .exponent = 0.62F, .humidity = 3.3F, .reference = 273.15F, .cooling = 0.04F, .warming = 0.04F}, .exponent = 0.3F, .steady = 20.0F, .density = 7850.0F};
PRESET material_corrodibility material_corrodibility_zinc = {.sulfur = {.loss = 0.0129F, .exponent = 0.44F, .humidity = 4.6F, .reference = 283.15F, .cooling = 0.038F, .warming = -0.071F}, .chloride = {.loss = 0.0175F, .exponent = 0.57F, .humidity = 0.8F, .reference = 273.15F, .cooling = 0.085F, .warming = 0.085F}, .exponent = 0.813F, .steady = 20.0F, .density = 7140.0F};
PRESET material_corrodibility material_corrodibility_copper = {.sulfur = {.loss = 0.0053F, .exponent = 0.26F, .humidity = 5.9F, .reference = 283.15F, .cooling = 0.126F, .warming = -0.08F}, .chloride = {.loss = 0.01025F, .exponent = 0.27F, .humidity = 3.6F, .reference = 273.15F, .cooling = 0.049F, .warming = 0.049F}, .exponent = 0.667F, .steady = 20.0F, .density = 8960.0F};

// --- [PRODUCTS]

PRESET material_corrosion_product material_corrosion_product_magnetite = {
    .matter = {.fresh = {.color = {0.06F, 0.045F, 0.038F}, .roughness = 0.6F}, .aged = {.color = {0.07F, 0.062F, 0.058F}, .roughness = 0.7F}, .turning = 1.0F, .scattering = 200000.0F, .porosity = 0.1F, .ior = 2.42F},
    .density = 5170.0F, .metal = 0.724F, .share = 0.3F, .limit = 0.0001F};
PRESET material_corrosion_product material_corrosion_product_rust = {
    .matter = {.fresh = {.color = {0.36F, 0.15F, 0.018F}, .roughness = 0.76F}, .aged = {.color = {0.155F, 0.081F, 0.034F}, .roughness = 0.68F}, .dried = {.color = {0.115F, 0.076F, 0.055F}, .roughness = 0.6F}, .sealed = {.color = {0.062F, 0.048F, 0.04F}, .roughness = 0.56F}, .turning = 3.0F, .drying = 9.0F, .sealing = 90.0F, .burial = 0.0008F, .separation = 2.2F, .scattering = 60000.0F, .porosity = 0.35F, .ior = 2.0F},
    .density = 4090.0F, .metal = 0.629F, .share = 0.65F, .limit = 0.01F};
PRESET material_corrosion_product material_corrosion_product_akaganeite = {
    .matter = {.fresh = {.color = {0.34F, 0.115F, 0.022F}, .roughness = 0.88F}, .aged = {.color = {0.21F, 0.072F, 0.03F}, .roughness = 0.82F}, .dried = {.color = {0.185F, 0.068F, 0.052F}, .roughness = 0.8F}, .sealed = {.color = {0.05F, 0.021F, 0.012F}, .roughness = 0.74F}, .turning = 1.5F, .drying = 9.0F, .sealing = 200.0F, .burial = 0.00005F, .separation = 1.6F, .scattering = 150000.0F, .porosity = 0.45F, .ior = 1.95F},
    .density = 3520.0F, .metal = 0.59F, .share = 0.65F, .limit = 0.01F};
PRESET material_corrosion_product material_corrosion_product_nanogoethite = {
    .matter = {.fresh = {.color = {0.48F, 0.19F, 0.09F}, .roughness = 0.88F}, .aged = {.color = {0.17F, 0.06F, 0.027F}, .roughness = 0.8F}, .dried = {.color = {0.095F, 0.033F, 0.018F}, .roughness = 0.78F}, .sealed = {.color = {0.055F, 0.024F, 0.016F}, .roughness = 0.72F}, .turning = 4.5F, .drying = 8.0F, .sealing = 120.0F, .burial = 0.0004F, .separation = 0.8F, .scattering = 150000.0F, .porosity = 0.35F, .ior = 2.0F},
    .density = 4260.0F, .metal = 0.629F, .share = 0.65F, .limit = 0.0004F};
PRESET material_corrosion_product material_corrosion_product_cuprite = {
    .matter = material_matter_cuprite,
    .density = 6000.0F, .metal = 0.888F, .share = 0.5F, .limit = 0.000006F};
PRESET material_corrosion_product material_corrosion_product_tenorite = {
    .matter = material_matter_tenorite,
    .density = 6310.0F, .metal = 0.799F, .share = 0.5F, .limit = 0.00002F};
PRESET material_corrosion_product material_corrosion_product_chalcocite = {
    .matter = material_matter_chalcocite,
    .density = 5650.0F, .metal = 0.799F, .share = 1.0F, .limit = 0.000004F};
PRESET material_corrosion_product material_corrosion_product_brochantite = {.matter = material_matter_brochantite, .density = 3970.0F, .metal = 0.562F, .share = 0.3F, .limit = 0.00004F, .onset = 7.0F};
PRESET material_corrosion_product material_corrosion_product_atacamite = {
    .matter = {.fresh = {.color = {0.3F, 0.52F, 0.48F}, .roughness = 0.7F}, .aged = {.color = {0.19F, 0.4F, 0.38F}, .roughness = 0.62F}, .dried = {.color = {0.46F, 0.6F, 0.54F}, .roughness = 0.85F}, .sealed = {.color = {0.12F, 0.25F, 0.25F}, .roughness = 0.55F}, .turning = 20.0F, .drying = 110.0F, .sealing = 130.0F, .separation = 1.2F, .scattering = 70000.0F, .porosity = 0.4F, .ior = 1.83F},
    .density = 3760.0F, .metal = 0.595F, .share = 0.35F, .limit = 0.00006F, .onset = 5.0F};
PRESET material_corrosion_product material_corrosion_product_zincite = {
    .matter = material_matter_zincite,
    .density = 5600.0F, .metal = 0.803F, .share = 0.3F, .limit = 0.00001F};
PRESET material_corrosion_product material_corrosion_product_hydrozincite = {
    .matter = {.fresh = {.color = {0.78F, 0.78F, 0.75F}, .roughness = 0.85F}, .aged = {.color = {0.55F, 0.56F, 0.55F}, .roughness = 0.75F}, .turning = 3.0F, .scattering = 100000.0F, .porosity = 0.6F, .ior = 1.65F, .fuzz = 0.2F},
    .density = 4000.0F, .metal = 0.595F, .share = 0.7F, .limit = 0.001F};

// --- [SYSTEMS]

PRESET material_corrosion_system material_corrosion_system_steel = {.metal = material_corrodibility_steel, .inner = material_corrosion_product_magnetite, .outer = material_corrosion_product_rust,
    .attack = {.preference = {.edge = 1.0F, .seam = 1.0F, .pit = 1.0F, .moisture = 2.0F, .runoff = 1.0F, .reach = 0.002F, .clustering = 1.3F, .cluster = 0.12F}, .sites = {.spacing = 0.016F, .delay = 0.25F, .speed = 0.05F, .speed_spread = 1.5F, .raggedness = 0.45F, .generations = 4U}, .drift = {0.0F, 0.06F}, .seed = 11U},
    .crust = {.sites = {.spacing = 0.012F, .delay = 0.06F, .speed = 0.1F, .speed_spread = 1.0F, .raggedness = 0.3F, .generations = 5U}, .relief = 0.03F, .gathering = 1.0F, .crystal = 0.001F, .crumble = 0.05F, .variation = 1.2F, .patch = 0.12F, .renewal = 8.0F},
    .scaling = {.sites = {.spacing = 0.06F, .delay = 200.0F, .speed = 0.0025F, .speed_spread = 1.5F, .raggedness = 0.8F, .generations = 5U}, .onset = 8.0F, .lift = 0.00006F, .lamella = 0.00007F, .step = 0.003F, .crack = 0.0F, .regrowth = 0.3F},
    .bleed = 0.003F, .stain = 0.000008F};

PRESET material_corrosion_system material_corrosion_system_marine_steel = {.metal = material_corrodibility_steel, .inner = material_corrosion_product_magnetite, .outer = material_corrosion_product_akaganeite,
    .attack = {.preference = {.edge = 1.0F, .seam = 1.0F, .pit = 1.0F, .moisture = 2.0F, .runoff = 1.0F, .reach = 0.002F, .clustering = 1.0F, .cluster = 0.08F}, .sites = {.spacing = 0.03F, .delay = 0.1F, .speed = 0.25F, .speed_spread = 1.5F, .raggedness = 0.45F, .generations = 5U}, .drift = {0.0F, 0.09F}, .grain = 0.02F, .seed = 13U},
    .crust = {.sites = {.spacing = 0.012F, .delay = 0.06F, .speed = 0.1F, .speed_spread = 1.0F, .raggedness = 0.3F, .generations = 5U}, .relief = 0.004F, .gathering = 1.0F, .crystal = 0.001F, .crumble = 0.04F, .variation = 0.5F, .patch = 0.12F, .renewal = 8.0F},
    .pitting = {.sites = {.spacing = 0.007F, .delay = 1.2F, .speed = 0.0012F, .speed_spread = 1.0F, .raggedness = 0.4F, .generations = 2U}, .depth = 0.08F, .rim = 0.1F, .width = 0.5F, .largest = 0.0016F, .cleared = 0.4F, .chloride = 300.0F},
    .bleed = 0.006F, .stain = 0.0000015F};

PRESET material_corrosion_system material_corrosion_system_weathering_steel = {.metal = material_corrodibility_weathering_steel, .inner = material_corrosion_product_magnetite, .outer = material_corrosion_product_nanogoethite,
    .attack = {.preference = {.runoff = 1.0F, .reach = 0.002F, .clustering = 0.4F, .cluster = 0.4F}, .sites = {.spacing = 0.01F, .delay = 0.03F, .speed = 0.2F, .speed_spread = 1.0F, .raggedness = 0.3F}, .seed = 41U},
    .crust = {.sites = {.spacing = 0.006F, .delay = 120.0F, .speed = 0.002F, .raggedness = 0.4F, .generations = 2U}, .relief = 0.04F, .gathering = 1.0F, .crystal = 0.0012F, .crumble = 0.06F, .variation = 0.25F, .patch = 0.08F},
    .streaking = {.tracks = {.preference = {.runoff = 2.0F, .reach = 0.002F, .clustering = 1.0F, .cluster = 0.4F}, .sites = {.spacing = 0.2F, .delay = 2.0F, .generations = 2U}, .grain = 0.1F, .wander = 0.006F, .seed = 43U}, .run = {.length = 0.5F, .width = 0.008F, .spreading = 0.02F, .fall = 1.5708F, .filling = 3.0F}, .threshold = 0.2F, .softness = 0.5F, .washed = 0.3F}};

PRESET material_corrosion_system material_corrosion_system_copper = {.metal = material_corrodibility_copper, .inner = material_corrosion_product_cuprite, .outer = material_corrosion_product_brochantite,
    .attack = {.preference = {.seam = 0.5F, .runoff = 0.5F, .reach = 0.01F, .clustering = 0.35F, .cluster = 0.25F}, .sites = {.spacing = 0.01F, .delay = 0.05F, .speed = 0.35F, .speed_spread = 1.0F, .raggedness = 0.2F}, .seed = 51U},
    .crust = {.sites = {.spacing = 0.003F, .delay = 25.0F, .speed = 0.00006F, .raggedness = 0.5F, .generations = 2U}, .relief = 0.3F, .gathering = 3.0F, .crystal = 0.0009F, .crumble = 0.06F, .variation = 0.9F, .patch = 0.25F},
    .streaking = {.tracks = {.preference = {.runoff = 2.0F, .reach = 0.002F, .clustering = 1.0F, .cluster = 0.4F}, .sites = {.spacing = 0.25F, .delay = 60.0F, .generations = 2U}, .grain = 0.08F, .wander = 0.004F, .seed = 63U}, .run = {.length = 0.5F, .width = 0.007F, .spreading = 0.02F, .fall = 1.5708F, .filling = 30.0F}, .threshold = 0.2F, .softness = 0.2F, .washed = 0.6F, .lip = 0.00001F}};

PRESET material_corrosion_system material_corrosion_system_bronze = {.metal = material_corrodibility_copper, .inner = material_corrosion_product_tenorite, .outer = material_corrosion_product_atacamite,
    .attack = {.sites = {.spacing = 0.01F, .delay = 0.05F, .speed = 0.35F}, .seed = 71U},
    .crust = {.crystal = 0.0006F, .crumble = 0.04F, .variation = 0.8F, .patch = 0.2F},
    .streaking = {.tracks = {.preference = {.runoff = 2.0F, .reach = 0.002F, .clustering = 1.2F, .cluster = 0.3F}, .sites = {.spacing = 0.03F, .delay = 90.0F, .generations = 2U}, .grain = 0.05F, .wander = 0.005F, .seed = 73U}, .run = {.length = 0.12F, .width = 0.0028F, .spreading = 0.012F, .fall = 1.5708F, .filling = 25.0F}, .threshold = 0.35F, .softness = 0.06F, .washed = 1.0F, .lip = 0.00003F}};

PRESET material_corrosion_system material_corrosion_system_sulfide = {.metal = material_corrodibility_copper, .inner = material_corrosion_product_chalcocite,
    .attack = {.preference = {.edge = -2.0F, .pit = 2.0F, .reach = 0.003F, .clustering = 0.3F, .cluster = 0.15F}, .sites = {.spacing = 0.015F, .delay = 0.1F, .speed = 0.3F, .speed_spread = 1.0F, .raggedness = 0.15F}, .seed = 81U}};

PRESET material_corrosion_system material_corrosion_system_zinc = {.metal = material_corrodibility_zinc, .inner = material_corrosion_product_zincite, .outer = material_corrosion_product_hydrozincite,
    .attack = {.preference = {.seam = 2.0F, .pit = 1.0F, .moisture = 2.0F, .runoff = 1.0F, .reach = 0.004F, .clustering = 1.2F, .cluster = 0.1F}, .sites = {.spacing = 0.02F, .delay = 4.0F, .speed = 0.008F, .speed_spread = 1.5F, .raggedness = 0.4F, .generations = 5U}, .seed = 91U},
    .crust = {.sites = {.spacing = 0.002F, .delay = 0.5F, .speed = 0.001F, .raggedness = 0.4F, .generations = 2U}, .relief = 0.25F, .gathering = 1.5F, .crystal = 0.0003F, .crumble = 0.2F, .variation = 0.6F, .patch = 0.03F},
    .bleed = 0.002F, .stain = 0.000004F};

// --- [CORROSION]

PRESET material_corrosion material_corrosion_flash_rust = {.system = material_corrosion_system_steel, .climate = material_climate_urban, .age = 0.05F};
PRESET material_corrosion material_corrosion_pitted_rust = {.system = material_corrosion_system_marine_steel, .climate = material_climate_marine, .age = 8.0F};
PRESET material_corrosion material_corrosion_layered_rust = {.system = material_corrosion_system_steel, .climate = material_climate_industrial, .age = 25.0F};
PRESET material_corrosion material_corrosion_weathering_steel_3_months = {.system = material_corrosion_system_weathering_steel, .climate = material_climate_urban, .age = 0.25F};
PRESET material_corrosion material_corrosion_weathering_steel = {.system = material_corrosion_system_weathering_steel, .climate = material_climate_urban, .age = 2.0F};
PRESET material_corrosion material_corrosion_weathering_steel_10_years = {.system = material_corrosion_system_weathering_steel, .climate = material_climate_urban, .age = 10.0F};
PRESET material_corrosion material_corrosion_brown_copper = {.system = material_corrosion_system_copper, .climate = material_climate_rural, .age = 3.0F};
PRESET material_corrosion material_corrosion_green_copper = {.system = material_corrosion_system_copper, .climate = material_climate_urban, .age = 60.0F};
PRESET material_corrosion material_corrosion_bronze_streaks = {.system = material_corrosion_system_bronze, .climate = material_climate_industrial, .age = 80.0F};
PRESET material_corrosion material_corrosion_black_sulfide = {.system = material_corrosion_system_sulfide, .climate = material_climate_indoor, .age = 3.0F};
PRESET material_corrosion material_corrosion_white_rust = {.system = material_corrosion_system_zinc, .climate = material_climate_marine, .age = 1.0F};
