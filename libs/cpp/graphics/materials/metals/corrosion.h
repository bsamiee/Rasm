#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/weathering/fronts.h"
#include "graphics/materials/weathering/growth.h"
#include "graphics/materials/weathering/leaks.h"
#include "graphics/shading/primitives.h"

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
    material_deposit matter;
    float density PARAMETER(parameter_unit_one, 0.0F, 8000.0F, "Density of the solid, kg/m³");
    float metal PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mass of metal in a mass of product");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the lost metal that stays in this layer, the rest washing away");
    float limit PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Thickness at which dissolving balances growth, 0 for no such layer");
    float onset PARAMETER(parameter_unit_year, 0.0F, 100.0F, "Time before the first of it forms");
} material_corrosion_product;

typedef struct material_pitting {
    nucleation_sites sites MEANING("Places where the film breaks and attack goes inward");
    float depth PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Depth of a pit over its radius, 0 for none") USUAL(0.05F, 0.6F);
    float rim PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Height of the raised rim over the depth of the pit");
    float width PARAMETER(parameter_unit_one, 0.001F, 1.0F, "Width of the rim over the radius of the pit");
    float largest PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Radius at which a pit stops");
    float cleared PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the outer layer missing from the floor of a pit");
    float chloride PARAMETER(parameter_unit_one, 0.0F, 1500.0F, "Sea salt settling in a day at which pits form at half their full rate, mg/m², 0 for any air") USUAL(30.0F, 600.0F);
} material_pitting;

typedef struct material_scaling {
    nucleation_sites sites MEANING("Places where the layer lifts and lets go");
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
#ifdef __METAL_VERSION__
    auto over(const Surface_state held, const struct Front opened) const -> Surface_state;
#endif
} material_corrosion;

static_assert(sizeof(material_corrodibility) == 64U && sizeof(material_corrosion_product) == 124U && sizeof(material_streaking) == 360U);
static_assert(sizeof(material_corrosion_system) == 1152U && sizeof(material_corrosion) == 1176U);

#ifdef __METAL_VERSION__

struct Corrosion_layers {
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
        const float settled = answer.exponent > 0.0F ? metal::powr(metal::max(settling, 0.0F), answer.exponent) : 1.0F;
        return answer.loss * settled * metal::exp(answer.humidity * climate.humidity + over * metal::select(answer.warming, answer.cooling, over < 0.0F));
    };
    return micrometer * (lost(metal.sulfur, climate.sulfur) + lost(metal.chloride, climate.chloride));
}

static inline auto loss_after(const float first_year, const material_corrodibility metal, const Dual<2> years) -> Dual<2> {
    constexpr float day = 1.0F / 365.25F;
    const float held = metal::clamp(years.value, day, metal::max(day, metal.steady));
    const float lost = first_year * metal::powr(held, metal.exponent);
    const bool initial = years.value < day;
    const float rate = lost / held * metal::select(metal.exponent, 1.0F, initial);
    return years.mapped(initial ? rate * years.value : lost + rate * (years.value - held), rate);
}

static inline auto corrosion_product_depth(const material_corrosion_product product, const Dual<2> loss, const float metal_density) -> Dual<2> {
    return loss * safe_div(product.share * metal_density, product.density * product.metal * (1.0F - product.matter.porosity));
}

// --- [MORPHOLOGY]

static inline auto precipitated(const material_corrosion_system& system, const Surface_state held, const Dual<2> years, const Deposit layer) {
    struct Precipitate {
        Deposit deposit;
        float seen;
    };

    const material_crust crust = system.crust;
    const Front site = system.attack.within(crust.sites, 3U)(held, years);
    const auto [radius, inward] = sample_front_extent(site, 0.5F * site.size);
    const float gathering = crust.gathering;
    const float order = 1.0F + 2.0F * gathering;
    const float resolved = radius.value > 0.0F ? frequency_clamp(held.site.footprint() * metal::sqrt(order) / (2.0F * radius.value)) : 0.0F;
    const Dual<2> crown = domed(inward);
    const float inside = metal::mix(0.5F * site.covered.value, crown.value, resolved);
    const float skin = crust.renewal > 0.0F ? saturating_growth(years, crust.renewal).value : layer.age;
    const float age = metal::mix(skin, metal::max(site.since, 0.0F), inside);
    const Unit_fields places = crust.patch > 0.0F ? unit_fields<8U>(held.site, crust.patch, 0.0F, branch(system.attack.seed, 6U)) : Unit_fields{};
    const float2 bounds = unit_draws(uint2(0U, UINT_MAX));
    const float drawn = normal_quantile(metal::clamp(metal::mix(0.5F, site.draws.z, resolved), bounds.x, bounds.y));
    const Dual<2> richness = along(places.field.relief(0), places.at) * places.scale;
    const Dual<2> ageing = (richness + crown * drawn) * (crust.variation * M_SQRT1_2_F);
    const float2 air(places[1].value, places[2].value);
    const Dual<2> peak = saturating_growth(radius * crust.relief, layer.depth * gathering);
    const Dual<2> profile = (1.0F + gathering) * powr(crown, order) - crown;
    const float slope = safe_div(peak.value, radius.value);
    const float power = 2.0F * (order + 4.0F) / (2.0F * order - 1.0F) * slope * slope;
    const Dual<2> rise = peak * safe_div(resolved, gathering) * profile + held.site.hidden(site.covered.value * power, resolved);
    const Dual<2> depth = layer.depth + rise;
    const float mound = metal::max(rise.value, 0.0F);
    const auto settled = [&](const Dual<2> thickness, const float2 exposure, const float seen) {
        const float2 local = safe_div(exposure, float2(metal::sqrt(seen)));
        return Precipitate{{thickness, age, {ageing.value, local.x, local.y}, mound}, seen};
    };
    const auto crystallized = [&] {
        const Unit_fields grains = unit_fields(held.site, crust.crystal, growth_hurst, branch(system.attack.seed, 4U));
        const Dual<2> tips = along(grains.field.relief(0), grains.at) * grains.scale;
        const Dual<2> mobile = saturating_growth(depth, crust.crystal * crust.crumble);
        const float surplus = metal::precise::tanh(0.5F * ageing.value);
        const float rate = 0.5F * (1.0F - surplus * surplus);
        const Dual<2> gathered = depth + mobile * ageing.mapped(surplus, rate, -surplus * rate);
        const Dual<2> relief = saturating_growth(gathered, crust.crystal) * crust.crumble * tips;
        const float2 exposed = (air + float2(grains[1].value, -tips.value)) * M_SQRT1_2_F;
        return settled(max(gathered + relief, 0.0F), exposed, 0.5F * (places.field.seen + grains.field.seen));
    };
    return crust.crystal > 0.0F && crust.crumble > 0.0F ? crystallized() : settled(depth, air, places.field.seen);
}

static inline auto pitted(const material_corrosion_system& system, const Surface_state held, const Dual<2> age, const float salt, const Corrosion_layers under) -> Corrosion_layers {
    const material_pitting pitting = system.pitting;
    const Front pit = system.attack.within(pitting.sites, 5U)(held, age * salt);
    const auto [extent, inward] = sample_front_extent(pit, pitting.largest);
    const Dual<2> exposure = max(age - system.outer.onset, 0.0F);
    const Dual<2> rim = metal::min(pitting.width, exposure.value) > 0.0F ? saturate(1.0F - abs(inward - 0.5F * pitting.width) * (2.0F / pitting.width)) * pit.covered : Dual<2>();
    const Dual<2> deep = extent * pitting.depth;
    const Dual<2> loss = deep * domed(inward);
    const Dual<2> formed = corrosion_product_depth(system.inner, loss, system.metal.density);
    const Dual<2> lining = under.inner.depth + saturating_growth(formed, max(system.inner.limit - under.inner.depth, 0.0F));
    const Deposit inner = with<&Deposit::depth, &Deposit::mound>(under.inner, under.inner.age > 0.0F ? lining : under.inner.depth, loss.value);
    const Dual<2> lip = deep * rim * rim * (3.0F - 2.0F * rim) * pitting.rim;
    const Deposit outer{
        under.outer.depth * (1.0F - inward * pitting.cleared) + lip,
        metal::mix(metal::mix(under.outer.age, exposure.value, inward.value), saturating_growth(exposure, system.outer.matter.turning).value, rim.value),
        under.outer.mottle,
        under.outer.mound * (1.0F - inward.value) + lip.value
    };
    return {under.loss + loss, under.lifted, inner, outer};
}

static inline auto scaled(const material_corrosion_system& system, const Surface_state held, const Dual<2> age, const float first_year, const Corrosion_layers under) -> Corrosion_layers {
    const material_scaling scaling = system.scaling;
    const Front shed = system.attack.within(scaling.sites, 6U)(held, age - scaling.onset);
    const Dual<2> whole = under.outer.depth;
    const Dual<2> steps = min(max(shed.depth, 0.0F) * (1.0F / scaling.step), whole * (1.0F / scaling.lamella)) + 1.0F;
    const float center = steps.value - metal::rint(steps.value);
    const float span = metal::length(steps.slope);
    const float width = metal::min(scaling.lamella / scaling.step, 1.0F);
    const auto broken = [&] {
        const auto integral = [&](const float place) {
            const float sheet = metal::rint(place);
            const float offset = place - sheet;
            const float edge = metal::saturate(0.5F + offset / width);
            const float rise = width * edge * edge * edge * (1.0F - 0.5F * edge) + metal::max(offset - 0.5F * width, 0.0F);
            return float4(rise - 0.5F * offset * (1.0F + offset), sheet + edge * edge * (3.0F - 2.0F * edge), 6.0F * edge * (1.0F - edge) / width, sheet + smootherstep(edge));
        };
        const float4 mean = (integral(center + 0.5F * span) - integral(center - 0.5F * span)) / span;
        const float power = mean.w * (6.0F / (5.0F * width));
        return steps.mapped(steps.value - 0.5F + mean.x, mean.y, mean.z) + hidden(steps, metal::max(power - mean.y * mean.y, 0.0F));
    };
    const Dual<2> fallen = span > FLT_EPSILON ? broken() : coverage(metal::rint(steps.value) - steps, width) + metal::rint(steps.value) - 1.0F;
    const Dual<2> removed = fallen * scaling.lamella * shed.covered;
    const Dual<2> kept = max(whole - removed, 0.0F);
    const float bared = shed.covered.value * metal::saturate(safe_div(removed.value, whole.value));
    const Dual<2> since = max(shed.age, 0.0F);
    const float rate = first_year * scaling.regrowth;
    const Dual<2> regrown = bared > 0.0F && rate > 0.0F ? min(corrosion_product_depth(system.outer, loss_after(rate, system.metal, since), system.metal.density), whole) * bared : Dual<2>();
    const Dual<2> ahead = domed(1.0F + shed.depth * safe_div(1.0F, scaling.sites.spacing)) * (1.0F - shed.covered);
    const Dual<2> crack = band_coverage(shed.seam, ahead * (0.5F * scaling.crack)) * ahead;
    const Deposit outer{(kept + regrown) * (1.0F - crack), metal::mix(under.outer.age, since.value, bared), under.outer.mottle, under.outer.mound * (1.0F - bared)};
    return {under.loss, under.lifted + ahead * scaling.lift, under.inner, outer};
}

static inline auto streaked(const material_streaking streaking, const Surface_state held, const Dual<2> age, const Corrosion_layers under) -> Corrosion_layers {
    const auto cut = [&]() -> Corrosion_layers {
        const Dual<2> flow = streaking.run(streaking.tracks.drawn(held), held, age) - streaking.threshold;
        const Dual<2> track = coverage(0.5F * streaking.softness - flow, streaking.softness);
        const Dual<2> border = coverage(-0.5F * streaking.softness - flow, streaking.softness) * (1.0F - track);
        const float kept = 1.0F - track.value * streaking.washed;
        const Deposit outer{
            under.outer.depth * (1.0F - track * streaking.washed) + track * streaking.left + border * saturating_growth(under.outer.depth, streaking.lip),
            under.outer.age * metal::mix(1.0F, kept, border.value),
            under.outer.mottle,
            under.outer.mound * kept
        };
        return {under.loss, under.lifted, under.inner, outer};
    };
    return metal::min3(streaking.tracks.sites.spacing, streaking.run.length, streaking.run.width) > 0.0F ? cut() : under;
}

// --- [CORROSION]

inline auto material_corrosion::over(const Surface_state held, const Front opened) const -> Surface_state {
    const auto weathered = [&] {
        const Front started = system.attack(held, opened.age);
        const Dual<2> since = max(started.age, 0.0F);
        const float first_year = first_year_loss(system.metal, climate);
        const Dual<2> loss = loss_after(first_year, system.metal, since);
        const auto layer = [&](const material_corrosion_product& product) -> Deposit {
            const Dual<2> later = loss - loss_after(first_year, system.metal, min(since, product.onset));
            return {saturating_growth(corrosion_product_depth(product, later, system.metal.density), product.limit), metal::max(since.value - product.onset, 0.0F), {}, 0.0F};
        };
        const Dual<2> exposure = max(since - system.outer.onset, 0.0F);
        const auto crust = precipitated(system, held, exposure, layer(system.outer));
        const Corrosion_layers mounded{loss, 0.0F, with<&Deposit::mottle>(layer(system.inner), crust.deposit.mottle), crust.deposit};
        const float salt = safe_div(climate.chloride, climate.chloride + system.pitting.chloride, 1.0F);
        const bool pits = metal::min3(system.pitting.depth, system.pitting.sites.spacing, system.pitting.sites.speed) > 0.0F;
        const bool sheets = metal::min3(system.scaling.lamella, system.scaling.sites.spacing, system.scaling.sites.speed) > 0.0F;
        const Corrosion_layers dug = pits && salt > 0.0F ? pitted(system, held, since, salt, mounded) : mounded;
        const Corrosion_layers broken = sheets && system.scaling.step > 0.0F && exposure.value > system.scaling.onset ? scaled(system, held, exposure, first_year, dug) : dug;
        const Corrosion_layers made = exposure.value > 0.0F ? streaked(system.streaking, held, exposure, broken) : broken;

        const Dual<2> covered = started.covered * opened.covered;
        const float share = covered.value;
        const Dual<2> rubbed = held.surroundings.worn;
        const Deposit outer = made.outer.worn(rubbed);
        const Deposit inner = made.inner.worn(max(rubbed - made.outer.depth, 0.0F));
        const float burial = made.inner.mound + outer.mound;
        const auto shade = [&](const metal_surface_properties host, const material_deposit matter, const Deposit deposit) {
            const float spread = matter.separation;
            const float separation = spread * metal::sqrt(crust.seen / (1.0F + spread * spread * (1.0F - crust.seen)));
            return shade_deposit(host, with<&material_deposit::separation>(matter, separation), with<&Deposit::mound>(deposit, burial));
        };
        const metal_surface_properties ground = shade(held.surface, system.inner.matter, inner);
        const float reach = system.crust.crystal * system.crust.crumble;
        const float open = metal::min(reach, outer.depth.value) > 0.0F ? system.outer.matter.porosity * metal::exp(-outer.depth.value / reach) : 0.0F;
        const float packed = safe_div(1.0F, 1.0F - open);
        const auto solid = with<&Deposit::depth>(outer, outer.depth * packed);
        const metal_surface_properties face = shade(ground, system.outer.matter, solid);
        const metal_surface_properties surface = open > FLT_EPSILON ? phase_mixed(face, ground, open) : face;
        const float hidden = share * (1.0F - open) * solid.hiding(system.outer.matter);
        const float veiled = hidden + (share - hidden) * inner.hiding(system.inner.matter);
        const Dual<2> pores = held.pores * (1.0F - veiled) + (veiled - hidden) * system.inner.matter.porosity + hidden * system.outer.matter.porosity;
        return stained(held, system.outer.matter, started.beyond(system.bleed) * system.stain * opened.covered)
            .replaced(surface, covered, held.constituent + uint(veiled > 0.5F) + uint(hidden > 0.5F))
            .raised((inner.depth + outer.depth + max(made.lifted - rubbed, 0.0F) - made.loss) * covered)
            .with<&Surface_state::oxide, &Surface_state::deposit, &Surface_state::pores, &Surface_state::glint_density>(
                metal::max(held.oxide, share * (1.0F - safe_div(surface.conductor.a, held.surface.conductor.a, 1.0F))),
                held.deposit + (1.0F - held.deposit) * veiled,
                pores,
                held.glint_density * (1.0F - veiled));
    };
    return opened.age.value > 0.0F && opened.covered.value > 0.0F ? weathered() : held;
}

inline auto material_corrosion::operator()(const Surface_state held) const -> Surface_state { return over(held, {.age = age, .covered = 1.0F}); }

#endif
