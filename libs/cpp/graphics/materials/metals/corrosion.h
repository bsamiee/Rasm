#pragma once

#include "../weathering/growth.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_climate {
    float temperature PARAMETER(parameter_unit_kelvin, 253.0F, 313.0F, "Mean of the year");
    float humidity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Relative humidity, mean of the year") USUAL(0.34F, 0.93F);
    float sulfur PARAMETER(parameter_unit_one, 0.0F, 300.0F, "Sulfur dioxide settling in a day, mg/m²") USUAL(0.7F, 150.4F);
    float chloride PARAMETER(parameter_unit_one, 0.0F, 1500.0F, "Sea salt chloride settling in a day, mg/m²") USUAL(0.4F, 760.5F);
} material_climate;

typedef struct material_corrodibility {
    simd_float2 sulfur MEANING("Loss in the first year from sulfur dioxide, micrometers at 1 mg/(m² d), and its exponent (ISO 9223)");
    simd_float2 chloride MEANING("Loss in the first year from chloride, micrometers at 1 mg/(m² d), and its exponent");
    simd_float2 humidity MEANING("Growth of both losses with humidity, in units of 1 for the full range");
    simd_float2 warming MEANING("Growth of the sulfur loss per kelvin below and above 283.15 K");
    float marine_warming MEANING("Growth of the chloride loss per kelvin over 273.15 K");
    float exponent PARAMETER(parameter_unit_one, 0.1F, 1.0F, "Exponent of the loss over years, low where the product protects the metal (ISO 9224)") USUAL(0.3F, 0.9F);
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
    uint32_t reserved[3];
} material_corrosion_product;

typedef struct material_pitting {
    material_sites sites MEANING("Places where the film breaks and attack goes inward");
    float depth PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Depth of a pit over its radius, 0 for none") USUAL(0.05F, 0.6F);
    float rim PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Height of the raised rim over the depth of the pit");
    float width PARAMETER(parameter_unit_one, 0.001F, 1.0F, "Width of the rim over the radius of the pit");
    float largest PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Radius at which a pit stops");
    float cleared PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the outer layer missing from the floor of a pit");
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
    material_fronts tracks MEANING("Drips and the tracks they leave");
    float washed PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the outer layer a track carries off");
    float left PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Thickness of outer product left in a track") USUAL(0.0F, 0.00002F);
    float softness PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Distance over which a track fades in from its edge");
    uint32_t reserved;
} material_streaking;

typedef struct material_corrosion_system {
    material_corrodibility metal MEANING("How the metal answers the air");
    material_corrosion_product inner MEANING("Dense layer that clings to the metal");
    material_corrosion_product outer MEANING("Loose layer the weather builds over it");
    material_fronts attack MEANING("Where the metal starts to corrode and how that spreads, its age ruling every form below");
    material_crust crust MEANING("Texture of the outer layer");
    material_pitting pitting MEANING("Attack that goes inward");
    material_scaling scaling MEANING("Lifting and falling of sheets");
    float bleed PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance dissolved product soaks past the front") USUAL(0.0F, 0.005F);
    material_streaking streaking MEANING("Tracks of running water");
    float stain PARAMETER(parameter_unit_meter, 0.0F, 0.0001F, "Thickness of what it leaves there") USUAL(0.0F, 0.000005F);
    uint32_t reserved;
} material_corrosion_system;

typedef struct material_corrosion {
    material_corrosion_system system MEANING("Metal, its products and the forms its corrosion takes");
    material_climate climate MEANING("Air the metal stands in");
    float age PARAMETER(parameter_unit_year, 0.0F, 500.0F, "Time in the open, 0 for bright metal");
    uint32_t reserved[3];
    STAGE
} material_corrosion;

static_assert(sizeof(material_corrodibility) == 48U && sizeof(material_corrosion_product) == 96U && sizeof(material_streaking) == 112U);
static_assert(sizeof(material_corrosion_system) == 576U && sizeof(material_corrosion) == 608U);

#ifdef __METAL_VERSION__

struct Corroded {
    Dual<2> loss;
    Dual<2> lifted;
    Layer inner;
    Layer outer;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [KINETICS]

static inline auto first_year_loss(const material_corrodibility metal, const material_climate climate) -> float {
    constexpr float2 reference(283.15F, 273.15F);
    constexpr float micrometer = 1.0E-6F;
    const float2 over = climate.temperature - reference;
    const float2 warmth(metal::min(over.x, 0.0F) * metal.warming.x + metal::max(over.x, 0.0F) * metal.warming.y, over.y * metal.marine_warming);
    const float2 dose = metal::powr(float2(climate.sulfur, climate.chloride), float2(metal.sulfur.y, metal.chloride.y));
    return micrometer * metal::dot(float2(metal.sulfur.x, metal.chloride.x) * dose, metal::exp(metal.humidity * climate.humidity + warmth));
}

static inline auto loss_after(const float first_year, const float exponent, const Dual<2> years) -> Dual<2> {
    constexpr float parabolic = 20.0F;
    constexpr float shortest = 1.0F / 365.0F;
    const float time = metal::max(years.value, shortest);
    const float held = metal::min(time, parabolic);
    const float grown = metal::powr(held, exponent);
    const float rate = exponent * grown / held;
    return years.mapped(first_year * (years.value > 0.0F ? grown + rate * (time - held) : 0.0F), first_year * rate * float(years.value > shortest));
}

static inline auto yielded(const material_corrosion_product product, const Dual<2> loss, const float metal_density) -> Dual<2> {
    return loss * safe_div(product.share * metal_density, product.density * product.metal * (1.0F - product.matter.porosity));
}

static inline auto grown(const material_corrosion_system& system, const float first_year, const Dual<2> age) -> Corroded {
    const float exponent = system.metal.exponent;
    const Dual<2> loss = loss_after(first_year, exponent, age);
    const auto layer = [&](const material_corrosion_product& product) -> Layer {
        const Dual<2> since = loss - loss_after(first_year, exponent, min(age, product.onset));
        return {settled(yielded(product, since, system.metal.density), product.limit), metal::max(age.value - product.onset, 0.0F), 0.0F};
    };
    return {loss, 0.0F, layer(system.inner), layer(system.outer)};
}

// --- [FORMS]

static inline auto pitted(const material_corrosion_system& system, const Surface_state held, const Dual<2> age, const Corroded under) -> Corroded {
    const material_pitting pitting = system.pitting;
    const Front pit = system.attack.within(pitting.sites, 5U)(held, age);
    const Dual<2> extent = settled(max(pit.depth, 0.0F) + pit.radius, pitting.largest);
    const Dual<2> inward = saturate(pit.depth / max(extent, FLT_EPSILON)) * pit.covered;
    const Dual<2> rim = saturate(1.0F - abs(inward - 0.5F * pitting.width) * (2.0F / pitting.width)) * pit.covered;
    const Dual<2> deep = extent * pitting.depth;
    const Layer outer{under.outer.depth * (1.0F - inward * pitting.cleared) + deep * rim * rim * (3.0F - 2.0F * rim) * pitting.rim, under.outer.age * (1.0F - rim.value), under.outer.tone};
    return {under.loss + deep * domed(inward), under.lifted, {under.inner.depth + inward * system.inner.limit, under.inner.age, under.inner.tone}, outer};
}

static inline auto scaled(const material_corrosion_system& system, const Surface_state held, const Dual<2> age, const float first_year, const Corroded under) -> Corroded {
    const material_scaling scaling = system.scaling;
    const Front shed = system.attack.within(scaling.sites, 6U)(held, age - scaling.onset);
    const Dual<2> whole = under.outer.depth;
    const Dual<2> steps = min(max(shed.depth, 0.0F) * (1.0F / scaling.step), whole.value / scaling.lamella) + 1.0F;
    const float fallen = metal::floor(steps.value);
    const Dual<2> kept = max(whole - (coverage(fallen + 1.0F - steps - 0.5F * metal::length(steps.slope)) + fallen) * scaling.lamella * shed.covered, 0.0F);
    const float bared = shed.covered.value * metal::saturate(1.0F - safe_div(kept.value, whole.value));
    const Dual<2> regrown = min(yielded(system.outer, loss_after(first_year * scaling.regrowth, system.metal.exponent, max(shed.age, 0.0F)), system.metal.density), whole) * bared;
    const Dual<2> ahead = domed(1.0F + shed.depth * (1.0F / scaling.sites.spacing)) * (1.0F - shed.covered);
    const Dual<2> crack = coverage(shed.seam - ahead * scaling.crack) * ahead;
    const Layer outer{(kept + regrown) * (1.0F - crack), metal::mix(under.outer.age, metal::max(shed.age.value, 0.0F), bared), under.outer.tone};
    return {under.loss, under.lifted + ahead * scaling.lift, under.inner, outer};
}

static inline auto streaked(const material_streaking streaking, const Surface_state held, const Dual<2> age, const Corroded under) -> Corroded {
    const Front track = streaking.tracks(held, age);
    const Dual<2> run = streaking.softness > 0.0F ? track.covered * saturate(track.depth * (1.0F / streaking.softness)) : track.covered;
    const Layer outer{under.outer.depth * (1.0F - run * streaking.washed) + run * streaking.left, metal::mix(under.outer.age, metal::max(track.age.value, 0.0F), run.value * streaking.washed), under.outer.tone};
    return {under.loss, under.lifted, under.inner, outer};
}

// --- [STAGE]

inline auto material_corrosion::operator()(const Surface_state held) const -> Surface_state {
    const auto weathered = [&] {
        const Front started = system.attack(held, age);
        const Dual<2> since = max(started.age, 0.0F);
        const float first_year = first_year_loss(system.metal, climate);
        const Corroded even = grown(system, first_year, since);
        const Corroded mounded{even.loss, even.lifted, even.inner, crusted(system.crust, system.attack, held, since, even.outer)};
        const Corroded dug = system.pitting.depth > 0.0F ? pitted(system, held, since, mounded) : mounded;
        const Corroded broken = system.scaling.lamella > 0.0F && since.value > system.scaling.onset ? scaled(system, held, since, first_year, dug) : dug;
        const Corroded made = system.streaking.tracks.spacing > 0.0F ? streaked(system.streaking, held, since, broken) : broken;

        const Dual<2> share = 1.0F - (1.0F - started.covered) * (1.0F - started.beyond(system.bleed));
        const float inside = safe_div(started.covered.value, share.value);
        const float rubbed = held.surroundings.worn.value;
        const Layer outer = made.outer.within(inside, system.stain);
        const Layer inner = made.inner.within(inside, 0.0F).worn(metal::max(rubbed - outer.depth.value, 0.0F));
        const metal_surface_properties surface = laid(laid(held.surface, system.inner.matter, inner), system.outer.matter, outer.worn(rubbed));
        const float hidden = share.value * (1.0F - metal::exp(-metal::max(outer.depth.value - rubbed, 0.0F) * system.outer.matter.scattering));
        return held.replaced(surface, share, held.constituent + (hidden > 0.5F ? 2U : 1U))
            .raised((made.inner.depth + made.outer.depth + made.lifted - made.loss) * started.covered)
            .with<&Surface_state::oxide, &Surface_state::deposit, &Surface_state::pores>(metal::max(held.oxide, share.value * (1.0F - safe_div(surface.conductor.a, held.surface.conductor.a))),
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

PRESET material_corrodibility material_corrodibility_steel = {
    .sulfur = {1.77F, 0.52F}, .chloride = {0.102F, 0.62F}, .humidity = {2.0F, 3.3F}, .warming = {0.15F, -0.054F}, .marine_warming = 0.04F, .exponent = 0.523F, .density = 7850.0F};
PRESET material_corrodibility material_corrodibility_weathering_steel = {
    .sulfur = {1.77F, 0.52F}, .chloride = {0.102F, 0.62F}, .humidity = {2.0F, 3.3F}, .warming = {0.15F, -0.054F}, .marine_warming = 0.04F, .exponent = 0.3F, .density = 7850.0F};
PRESET material_corrodibility material_corrodibility_zinc = {
    .sulfur = {0.0129F, 0.44F}, .chloride = {0.0175F, 0.57F}, .humidity = {4.6F, 0.8F}, .warming = {0.038F, -0.071F}, .marine_warming = 0.085F, .exponent = 0.813F, .density = 7140.0F};
PRESET material_corrodibility material_corrodibility_copper = {
    .sulfur = {0.0053F, 0.26F}, .chloride = {0.01025F, 0.27F}, .humidity = {5.9F, 3.6F}, .warming = {0.126F, -0.08F}, .marine_warming = 0.049F, .exponent = 0.667F, .density = 8960.0F};

// --- [PRODUCTS]

PRESET material_corrosion_product material_corrosion_product_magnetite = {
    .matter = {.fresh = {0.06F, 0.032F, 0.02F, 1.0F}, .aged = {0.05F, 0.03F, 0.021F, 1.0F}, .turning = 1.0F, .scattering = 200000.0F, .porosity = 0.1F, .roughness = {0.55F, 0.5F}, .ior = 2.42F},
    .density = 5170.0F, .metal = 0.724F, .share = 0.3F, .limit = 0.0001F};
PRESET material_corrosion_product material_corrosion_product_rust = {
    .matter = {.fresh = {0.36F, 0.125F, 0.03F, 1.0F}, .aged = {0.062F, 0.022F, 0.0115F, 1.0F}, .turning = 3.0F, .burial = 0.0004F, .scattering = 150000.0F, .porosity = 0.35F, .roughness = {0.92F, 0.66F}, .ior = 2.0F},
    .density = 4090.0F, .metal = 0.629F, .share = 0.65F, .limit = 0.01F};
PRESET material_corrosion_product material_corrosion_product_cuprite = {
    .matter = {.fresh = {0.3F, 0.115F, 0.05F, 1.0F}, .aged = {0.055F, 0.03F, 0.02F, 1.0F}, .turning = 4.0F, .scattering = 150000.0F, .porosity = 0.05F, .roughness = {0.42F, 0.38F}, .ior = 2.7F},
    .density = 6000.0F, .metal = 0.888F, .share = 0.5F, .limit = 0.000006F};
PRESET material_corrosion_product material_corrosion_product_tenorite = {
    .matter = {.fresh = {0.06F, 0.032F, 0.02F, 1.0F}, .aged = {0.021F, 0.018F, 0.016F, 1.0F}, .turning = 8.0F, .scattering = 150000.0F, .porosity = 0.05F, .roughness = {0.5F, 0.45F}, .ior = 2.7F},
    .density = 6310.0F, .metal = 0.799F, .share = 0.5F, .limit = 0.00002F};
PRESET material_corrosion_product material_corrosion_product_chalcocite = {
    .matter = {.fresh = {0.09F, 0.05F, 0.05F, 1.0F}, .aged = {0.022F, 0.02F, 0.024F, 1.0F}, .turning = 2.0F, .scattering = 400000.0F, .porosity = 0.05F, .roughness = {0.35F, 0.3F}, .ior = 2.7F},
    .density = 5650.0F, .metal = 0.799F, .share = 1.0F, .limit = 0.000004F};
PRESET material_corrosion_product material_corrosion_product_brochantite = {
    .matter = {.fresh = {0.34F, 0.5F, 0.43F, 1.0F}, .aged = {0.2F, 0.31F, 0.25F, 1.0F}, .turning = 20.0F, .scattering = 70000.0F, .porosity = 0.4F, .roughness = {0.88F, 0.7F}, .ior = 1.73F},
    .density = 3970.0F, .metal = 0.562F, .share = 0.35F, .limit = 0.000022F, .onset = 7.0F};
PRESET material_corrosion_product material_corrosion_product_zincite = {
    .matter = {.fresh = {0.42F, 0.43F, 0.44F, 1.0F}, .aged = {0.3F, 0.31F, 0.32F, 1.0F}, .turning = 1.0F, .scattering = 60000.0F, .porosity = 0.1F, .roughness = {0.5F, 0.6F}, .ior = 2.0F},
    .density = 5600.0F, .metal = 0.803F, .share = 0.3F, .limit = 0.00001F};
PRESET material_corrosion_product material_corrosion_product_hydrozincite = {
    .matter = {.fresh = {0.78F, 0.78F, 0.75F, 1.0F}, .aged = {0.55F, 0.56F, 0.55F, 1.0F}, .turning = 3.0F, .scattering = 100000.0F, .porosity = 0.6F, .roughness = {0.85F, 0.75F}, .ior = 1.65F, .fuzz = 0.2F},
    .density = 4000.0F, .metal = 0.595F, .share = 0.7F, .limit = 0.001F};

// --- [SYSTEMS]

PRESET material_corrosion_system material_corrosion_system_steel = {.metal = material_corrodibility_steel, .inner = material_corrosion_product_magnetite, .outer = material_corrosion_product_rust,
    .attack = {.preference = {.edge = 1.0F, .seam = 1.0F, .pit = 1.0F, .moisture = 2.0F, .runoff = 1.0F, .reach = 0.002F, .clustering = 1.0F, .cluster = 0.12F}, .spacing = 0.03F, .delay = 0.45F, .speed = 0.07F, .speed_spread = 1.5F, .drift = {0.0F, 0.025F}, .raggedness = 0.3F, .grain = 0.02F, .seed = 11U, .generations = 5U},
    .crust = {.sites = {.spacing = 0.012F, .delay = 1.0F, .speed = 0.01F, .generations = 4U}, .relief = 0.35F, .gathering = 1.0F, .crystal = 0.0004F, .crumble = 0.08F, .variation = 0.8F, .renewal = 2.0F},
    .pitting = {.sites = {.spacing = 0.009F, .delay = 90.0F, .speed = 0.0004F, .generations = 2U}, .depth = 0.35F, .rim = 0.5F, .width = 0.45F, .largest = 0.003F, .cleared = 0.97F},
    .scaling = {.sites = {.spacing = 0.06F, .delay = 25.0F, .speed = 0.0015F, .generations = 2U}, .onset = 8.0F, .lift = 0.0015F, .lamella = 0.0005F, .step = 0.004F, .crack = 0.0005F, .regrowth = 0.05F},
    .bleed = 0.002F, .stain = 0.0000015F};

PRESET material_corrosion_system material_corrosion_system_weathering_steel = {.metal = material_corrodibility_weathering_steel, .inner = material_corrosion_product_magnetite, .outer = material_corrosion_product_rust,
    .attack = {.preference = {.runoff = 1.0F, .reach = 0.002F, .clustering = 0.4F, .cluster = 0.5F}, .spacing = 0.01F, .delay = 0.03F, .speed = 0.2F, .speed_spread = 1.0F, .raggedness = 0.3F, .seed = 41U},
    .crust = {.sites = {.spacing = 0.004F, .delay = 1.5F, .speed = 0.0012F, .generations = 4U}, .relief = 0.2F, .gathering = 1.0F, .crystal = 0.0004F, .crumble = 0.1F, .variation = 0.7F, .renewal = 2.0F},
    .streaking = {.tracks = {.preference = {.runoff = 2.0F, .reach = 0.002F, .clustering = 1.0F, .cluster = 0.4F}, .spacing = 0.06F, .delay = 2.0F, .speed = 0.004F, .speed_spread = 1.0F, .drift = {0.0F, 0.4F}, .raggedness = 0.15F, .grain = 0.08F, .wander = 0.002F, .seed = 43U}, .washed = 0.5F, .softness = 0.006F}};

PRESET material_corrosion_system material_corrosion_system_copper = {.metal = material_corrodibility_copper, .inner = material_corrosion_product_cuprite, .outer = material_corrosion_product_brochantite,
    .attack = {.preference = {.runoff = 0.5F, .reach = 0.002F, .clustering = 0.25F, .cluster = 0.12F}, .spacing = 0.05F, .delay = 0.35F, .speed = 0.35F, .speed_spread = 1.5F, .raggedness = 0.12F, .seed = 51U, .generations = 4U},
    .crust = {.sites = {.spacing = 0.0022F, .delay = 25.0F, .speed = 0.00005F, .generations = 3U}, .relief = 0.25F, .gathering = 3.0F, .crystal = 0.0004F, .crumble = 0.05F, .variation = 0.6F},
    .streaking = {.tracks = {.preference = {.runoff = 2.0F, .reach = 0.002F, .clustering = 1.4F, .cluster = 0.25F}, .spacing = 0.06F, .delay = 110.0F, .speed = 0.00024F, .speed_spread = 1.5F, .drift = {0.0F, 0.02F}, .raggedness = 0.45F, .grain = 0.03F, .wander = 0.0004F, .seed = 63U, .generations = 3U}, .washed = 0.85F, .softness = 0.004F}};

PRESET material_corrosion_system material_corrosion_system_bronze = {.metal = material_corrodibility_copper, .inner = material_corrosion_product_tenorite, .outer = material_corrosion_product_brochantite,
    .attack = {.spacing = 0.02F, .delay = 0.2F, .speed = 0.1F, .seed = 71U},
    .crust = {.crystal = 0.0004F, .crumble = 0.05F, .variation = 0.5F},
    .streaking = {.tracks = {.preference = {.runoff = -2.0F, .reach = 0.002F, .clustering = 1.5F, .cluster = 0.2F}, .spacing = 0.045F, .delay = 70.0F, .speed = 0.00005F, .speed_spread = 1.5F, .drift = {0.0F, 0.004F}, .raggedness = 0.4F, .grain = 0.03F, .wander = 0.0012F, .seed = 73U, .generations = 2U}, .washed = 1.0F}};

PRESET material_corrosion_system material_corrosion_system_sulfide = {.metal = material_corrodibility_copper, .inner = material_corrosion_product_chalcocite,
    .attack = {.preference = {.edge = -2.0F, .pit = 2.0F, .reach = 0.003F, .clustering = 0.5F, .cluster = 0.15F}, .spacing = 0.05F, .delay = 0.9F, .speed = 0.3F, .speed_spread = 1.5F, .raggedness = 0.15F, .seed = 81U, .generations = 4U}};

PRESET material_corrosion_system material_corrosion_system_zinc = {.metal = material_corrodibility_zinc, .inner = material_corrosion_product_zincite, .outer = material_corrosion_product_hydrozincite,
    .attack = {.preference = {.seam = 2.0F, .pit = 1.0F, .moisture = 2.0F, .runoff = 1.0F, .reach = 0.004F, .clustering = 1.2F, .cluster = 0.15F}, .spacing = 0.03F, .delay = 3.0F, .speed = 0.03F, .speed_spread = 1.5F, .raggedness = 0.6F, .wander = 0.001F, .seed = 91U, .generations = 4U},
    .crust = {.sites = {.spacing = 0.002F, .delay = 0.5F, .speed = 0.001F, .generations = 2U}, .relief = 0.25F, .gathering = 1.0F, .crystal = 0.0004F, .crumble = 0.15F, .variation = 0.6F}};

// --- [CORROSION]

PRESET material_corrosion material_corrosion_flash_rust = {.system = material_corrosion_system_steel, .climate = material_climate_urban, .age = 0.12F};
PRESET material_corrosion material_corrosion_pitted_rust = {.system = material_corrosion_system_steel, .climate = material_climate_marine, .age = 8.0F};
PRESET material_corrosion material_corrosion_layered_rust = {.system = material_corrosion_system_steel, .climate = material_climate_marine, .age = 25.0F};
PRESET material_corrosion material_corrosion_weathering_steel_3_months = {.system = material_corrosion_system_weathering_steel, .climate = material_climate_urban, .age = 0.25F};
PRESET material_corrosion material_corrosion_weathering_steel = {.system = material_corrosion_system_weathering_steel, .climate = material_climate_urban, .age = 2.0F};
PRESET material_corrosion material_corrosion_weathering_steel_10_years = {.system = material_corrosion_system_weathering_steel, .climate = material_climate_urban, .age = 10.0F};
PRESET material_corrosion material_corrosion_brown_copper = {.system = material_corrosion_system_copper, .climate = material_climate_rural, .age = 3.0F};
PRESET material_corrosion material_corrosion_green_copper = {.system = material_corrosion_system_copper, .climate = material_climate_urban, .age = 60.0F};
PRESET material_corrosion material_corrosion_bronze_streaks = {.system = material_corrosion_system_bronze, .climate = material_climate_industrial, .age = 80.0F};
PRESET material_corrosion material_corrosion_black_sulfide = {.system = material_corrosion_system_sulfide, .climate = material_climate_indoor, .age = 3.0F};
PRESET material_corrosion material_corrosion_white_rust = {.system = material_corrosion_system_zinc, .climate = material_climate_marine, .age = 1.0F};
