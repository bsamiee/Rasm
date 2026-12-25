#pragma once

#include "../../shading/primitives.h"
#include "../stage.h"
#include "../weathering/fronts.h"
#include "../weathering/growth.h"
#include "../weathering/leaks.h"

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
    constexpr float micrometer = 1.0e-6F;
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
    const Deposit outer{
        under.outer.depth * (1.0F - inward * pitting.cleared) + deep * rim * rim * (3.0F - 2.0F * rim) * pitting.rim,
        metal::mix(metal::mix(under.outer.age, age.value, inward.value), settled(age, system.outer.matter.turning).value, rim.value),
        under.outer.mottle,
        under.outer.mound * (1.0F - inward.value) + deep.value * domed(inward).value
    };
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
        const Dual<2> flow =
            (streaking.run(streaking.tracks.drawn(held), held.site.footprint(), age) - streaking.threshold) * (1.0F / metal::clamp(streaking.softness, FLT_EPSILON, streaking.threshold));
        const Dual<2> track = eased(saturate(flow));
        const Dual<2> border = eased(saturate(flow + 1.0F)) * (1.0F - track);
        const float kept = 1.0F - track.value * streaking.washed;
        const Deposit outer{
            under.outer.depth * (1.0F - track * streaking.washed) + track * streaking.left + border * settled(under.outer.depth, streaking.lip),
            under.outer.age * metal::mix(1.0F, kept, border.value),
            under.outer.mottle,
            under.outer.mound * kept
        };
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
        return stained(held, system.outer.matter, started.beyond(system.bleed) * system.stain)
            .replaced(surface, started.covered, held.constituent + (hidden > 0.5F ? 2U : 1U))
            .raised((made.inner.depth + made.outer.depth + made.lifted - made.loss) * started.covered)
            .with<&Surface_state::oxide, &Surface_state::deposit, &Surface_state::pores>(metal::max(held.oxide, share * (1.0F - safe_div(surface.conductor.a, held.surface.conductor.a))),
                metal::max(held.deposit, hidden),
                metal::mix(held.pores, system.outer.matter.porosity, hidden));
    };
    return age > 0.0F ? weathered() : held;
}

#endif
