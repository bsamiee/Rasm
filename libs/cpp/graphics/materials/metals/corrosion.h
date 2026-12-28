#pragma once

#include "graphics/materials/coatings/paint.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/detachment.h"
#include "graphics/materials/weathering/fronts.h"
#include "graphics/materials/weathering/growth.h"
#include "graphics/materials/weathering/leaks.h"
#include "graphics/shading/climate.h"
#include "graphics/shading/fields/nucleation.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_corrosion_products = 4 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(age) material_pollutant_response {
    float loss PARAMETER(parameter_unit_micrometer,
        0.0F,
        100.0F,
        "Metal lost in the first year in dry air at the reference temperature, where 1 mg/(m² d) settles (ISO 9223) or the air holds 1 part of the gas in 10¹⁰");
    float exponent PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Power of the amount that settles, 0 for a loss that needs none");
    float humidity PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Growth of the logarithm of the loss from dry air to saturated");
    float reference PARAMETER(parameter_unit_kelvin, 250.0F, 320.0F, "Temperature the two rates below count from");
    float cooling PARAMETER(parameter_unit_per_kelvin, -1.0F, 1.0F, "Growth of the logarithm of the loss with warmth below it");
    float warming PARAMETER(parameter_unit_per_kelvin, -1.0F, 1.0F, "Growth of the logarithm of the loss with warmth above it");
} material_pollutant_response;

typedef struct SUBJECT(age) material_corrodibility {
    material_pollutant_response sulfur MEANING("Answer to sulfur dioxide");
    material_pollutant_response chloride MEANING("Answer to sea salt");
    material_pollutant_response sulfide MEANING("Answer to hydrogen sulfide, by its share of the air");
    float exponent PARAMETER(parameter_unit_one, 0.1F, 1.0F, "Exponent of the loss over years, low where the product protects the metal (ISO 9224)") USUAL(0.3F, 0.9F);
    float steady PARAMETER(parameter_unit_year, 0.1F, 100.0F, "Time after which the loss grows at a constant rate, 20 in ISO 9224");
    float density PARAMETER(parameter_unit_kilogram_per_cubic_meter, 1000.0F, 23000.0F, "Density of the metal");
    float dissolving PARAMETER(parameter_unit_kilogram_per_cubic_meter, 0.0F, 0.1F, "Metal the rain that runs off carries dissolved, 0.0022 for copper") USUAL(0.0005F, 0.02F);
} material_corrodibility;

typedef struct SUBJECT(color) material_corrosion_product {
    material_deposit matter;
    float density PARAMETER(parameter_unit_kilogram_per_cubic_meter, 0.0F, 8000.0F, "Density of the solid, 0 for no such product");
    float metal PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mass of metal in a mass of product");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Weight it takes of the lost metal, divided by the weights of all products that form there");
    float limit PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Thickness at which it leaves as fast as it grows") USUAL(0.000001F, 0.01F);
    float forming PARAMETER(parameter_unit_year, 0.0F, 200.0F, "Time in which it comes to that weight, 0 from the first day") USUAL(0.0F, 25.0F);
    float lasting PARAMETER(parameter_unit_year, 0.0F, 500.0F, "Time in which it turns into the products beside it, 0 for one that stays") USUAL(0.0F, 25.0F);
    float sulfur PARAMETER(parameter_unit_milligram_per_square_meter_day, 0.0F, 300.0F, "Sulfur dioxide settling at which it takes half its weight, 0 in any air") USUAL(1.0F, 40.0F);
    float chloride PARAMETER(parameter_unit_milligram_per_square_meter_day, 0.0F, 1500.0F, "Sea salt settling at which it takes half its weight, 0 in any air") USUAL(15.0F, 300.0F);
    float wetness PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Logarithm of the weight it gains from a place that dries to one that stays wet") USUAL(-2.0F, 4.0F);
    float rain PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Logarithm of the weight it gains from a place under cover to one in open rain") USUAL(-2.0F, 2.0F);
#ifdef __METAL_VERSION__
    auto weight(const struct Local_air air, const float years) const -> float;
    auto expansion(const float metal_density) const -> float;
#endif
} material_corrosion_product;

typedef struct SUBJECT(age) material_pitting {
    nucleation_sites sites MEANING("Places where the film breaks and attack goes inward");
    float depth PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Depth of a pit over its radius, 0 for none") USUAL(0.05F, 0.6F);
    float rim PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Height of the raised rim over the depth of the pit") USUAL(0.0F, 0.4F);
    float width PARAMETER(parameter_unit_one, 0.001F, 1.0F, "Width of the rim over the radius of the pit");
    float largest PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Radius at which a pit stops") USUAL(0.0001F, 0.003F);
    float cleared PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share washed out of a pit, the rest standing over it as a blister of product at 0");
    float chloride PARAMETER(parameter_unit_milligram_per_square_meter_day, 0.0F, 1500.0F, "Sea salt settling at which pits form at half their full rate, 0 in any air") USUAL(30.0F, 600.0F);
} material_pitting;

typedef struct SUBJECT(age) material_streaking {
    material_fronts tracks MEANING("Points the water starts from");
    material_run run MEANING("Shape it cuts below each");
    float threshold PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Flow that starts to cut, over that at the start of a full track") USUAL(0.1F, 0.5F);
    float softness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Further flow until a track is fully cut, narrow for a sharp edge") USUAL(0.02F, 0.4F);
    float washed PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the crust a track carries off");
    float dried PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of what a track carried off that dries along its edges") USUAL(0.0F, 0.6F);
    uint32_t reserved;
} material_streaking;

typedef struct SUBJECT(age) material_corrosion_system {
    material_corrodibility metal MEANING("How the metal answers the air");
    material_corrosion_product inner MEANING("Dense film that clings to the metal and fills before a crust can stand on it");
    material_corrosion_product outer MEANING("Products of the loose crust, which take over from one another with age, wetting, sulfur and salt")[material_corrosion_products];
    material_fronts attack MEANING("Where the metal starts to corrode and how that spreads, its age ruling every form below");
    material_crust crust MEANING("Texture of the crust");
    material_pitting pitting MEANING("Attack that goes inward");
    float bleed PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance dissolved metal soaks past the front") USUAL(0.0F, 0.02F);
    material_detachment shedding MEANING("Where the crust lifts and lets go, for how long and in what sheets");
    float regrowth PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Rate at which bared ground corrodes again over the first, above 1 where salt stays on it. Its new crust falls once it is a sheet thick")
        USUAL(0.2F, 6.0F);
    float corrosivity PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Doublings of the loss over what the standard gives for this air, above 0 where spray strikes or salt gathers that no rain washes off")
        USUAL(-1.0F, 3.0F);
    float settling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the metal rain dissolved that settles again where it soaked or ran") USUAL(0.0F, 0.6F);
    float crevice PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Gap between two pieces, or depth of a pool, that stays wet") USUAL(0.0001F, 0.004F);
    material_streaking streaking MEANING("Tracks running water cuts into the crust");
} material_corrosion_system;

typedef struct ROLE(wear, 0.3F) SUBJECT(age) material_corrosion {
    material_corrosion_system system MEANING("Metal, its products and the forms its corrosion takes");
    shading_climate climate MEANING("Air the metal stands in, its rain before what the object keeps off");
    float age PARAMETER(parameter_unit_year, 0.0F, 500.0F, "Time in the open, 0 for bright metal");
    float rubbing PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Product hands, feet and touching parts took off the places they reach") USUAL(0.0F, 0.0002F);
    float hollow PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Depth below the crests that rubbing misses, 0 where it reaches worn places alone") USUAL(0.0F, 0.001F);
    STAGE
#ifdef __METAL_VERSION__
    auto over(const Surface_state held, const Front opened) const -> Surface_state;
    auto air(const Surface_state held) const -> struct Local_air;
#endif
} material_corrosion;

typedef struct ROLE(finish, 0.2F) SUBJECT(color) material_protective_paint {
    material_paint paint MEANING("Coats over the metal. Where their loss starts, paint lifts, breaks after a while, and from then on bares metal that rusts and feeds a run");
    material_corrosion corrosion MEANING("Rust below paint that lifted and where it broke, no older than its age. Rust that was painted over is a stage before this one");
    material_leaks leaks MEANING("What water carried down, from old sources and from each place that broke");
    float supply PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Rate at which metal rusts under paint that lifted and stayed closed, over that of bare metal") USUAL(0.05F, 0.6F);
    uint32_t reserved;
    STAGE
} material_protective_paint;

static_assert(sizeof(material_corrodibility) == 88U && sizeof(material_corrosion_product) == 144U && sizeof(material_pitting) == 48U);
static_assert(sizeof(material_corrosion_system)
              == sizeof(material_corrodibility) + (1U + material_corrosion_products) * sizeof(material_corrosion_product) + sizeof(material_fronts) + sizeof(material_crust) + sizeof(material_pitting)
                     + sizeof(material_detachment) + sizeof(material_streaking) + 20U);
static_assert(sizeof(material_corrosion) == sizeof(material_corrosion_system) + sizeof(shading_climate) + 12U);

#ifdef __METAL_VERSION__

#include "graphics/materials/composition.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"

struct Local_air {
    shading_climate climate;
    float wet MEANING("1 where water never leaves");
    float rained MEANING("Share of open rain that arrives, 0 under a roof");
    float first_year MEANING("Meters of metal lost in the first year");
    float washing MEANING("Meters of metal rain dissolves in a year");
};

struct Corrosion_balance {
    Dual<2> loss;
    Dual<2> film;
    Dual<2> crust;
    float4 shares MEANING("What each product takes of the crust");
    float crusted MEANING("Share of the lost metal the crust takes once the film is full");
    float expansion MEANING("Thickness of crust over that of the metal in it");
    float spilled MEANING("Meters of crust made of metal that neither holds, gone with the rain or fallen away, and settling again");
};

struct Corrosion_layers {
    Dual<2> loss;
    Dual<2> lifted;
    Deposit inner;
    Deposit outer;
};

struct Precipitate {
    Deposit deposit;
    float4 places;
    float seen;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [KINETICS]

static inline auto taken_up(const float settling, const float half) -> float { return half > 0.0F ? settling / (settling + half) : 1.0F; }

static inline auto first_year_loss(const material_corrodibility metal, const shading_climate climate) -> float {
    constexpr float micrometer = 1.0e-6F;
    constexpr float parts = 1.0e+10F;
    const auto lost = [&](const material_pollutant_response answer, const float settling) {
        const float over = climate.temperature - answer.reference;
        const float settled = answer.exponent > 0.0F ? metal::powr(metal::max(settling, 0.0F), answer.exponent) : 1.0F;
        return answer.loss * settled * metal::exp(answer.humidity * climate.humidity + over * metal::select(answer.warming, answer.cooling, over < 0.0F));
    };
    return micrometer * (lost(metal.sulfur, climate.sulfur) + lost(metal.chloride, climate.chloride) + lost(metal.sulfide, climate.sulfide * parts));
}

[[gnu::always_inline]] static inline auto loss_after(const float first_year, const material_corrodibility metal, const Dual<2> years) -> Dual<2> {
    constexpr float day = 1.0F / 365.25F;
    const float held = metal::clamp(years.value, day, metal::max(day, metal.steady));
    const float lost = first_year * metal::powr(held, metal.exponent);
    const bool initial = years.value < day;
    const float rate = lost / held * metal::select(metal.exponent, 1.0F, initial);
    return years.mapped(initial ? rate * years.value : lost + rate * (years.value - held), rate);
}

inline auto material_corrosion::air(const Surface_state held) const -> Local_air {
    const float gap = metal::min(held.contact, metal::max(-held.edge.value, 0.0F));
    const float closed = system.crevice > 0.0F ? metal::exp(-gap / system.crevice) : 0.0F;
    const float pooled = system.crevice > 0.0F ? -expm1(-held.surroundings.water.value / system.crevice) : 0.0F;
    const float wet = metal::saturate(metal::max3(held.moisture.value, closed, pooled));
    const shading_climate place = with<&shading_climate::humidity>(climate, metal::mix(climate.humidity, 1.0F, wet));
    const float arriving = held.surroundings.rain * metal::saturate(held.surroundings.visibility.value * held.local_visibility);
    const float rained = climate.rain > 0.0F ? metal::saturate(arriving) : 0.0F;
    return {place, wet, rained, metal::exp2(system.corrosivity) * first_year_loss(system.metal, place), climate.rain * arriving * system.metal.dissolving / system.metal.density};
}

// --- [BALANCE]

inline auto material_corrosion_product::weight(const Local_air air, const float years) const -> float {
    const float elapsed = metal::max(years, 0.0F);
    const float formed = forming > 0.0F ? -expm1(-elapsed / forming) : 1.0F;
    const float turned = safe_div(elapsed, lasting);
    const float left = safe_div(-expm1(-turned), turned, 1.0F);
    const float taken = taken_up(air.climate.sulfur, sulfur) * taken_up(air.climate.chloride, chloride) * metal::exp(wetness * air.wet + rain * air.rained);
    return density * metal > 0.0F ? share * formed * left * taken : 0.0F;
}

inline auto material_corrosion_product::expansion(const float metal_density) const -> float { return safe_div(metal_density, density * metal * (1.0F - matter.porosity)); }

[[gnu::always_inline]] static inline auto balanced(const material_corrosion_system& system, const Local_air air, const Dual<2> years) -> Corrosion_balance {
    const auto each_product = [&](const auto part) { return lanes_of<material_corrosion_products, float>([&](const int row) { return part(system.outer[row]); }); };
    const float4 weights = each_product([&](const material_corrosion_product& product) { return product.weight(air, years.value); });
    const float whole = metal::dot(weights, float4(1.0F));
    const float4 shares = safe_div(weights, float4(whole));
    const float crusted = safe_div(whole, whole + system.inner.weight(air, years.value));
    const float expansion = metal::dot(shares, each_product([&](const material_corrosion_product& product) { return product.expansion(system.metal.density); }));
    const float limit = metal::dot(shares, each_product([](const material_corrosion_product& product) { return product.limit; }));
    const float swelling = system.inner.expansion(system.metal.density);
    const float bound = safe_div(1.0F, swelling);
    const Dual<2> loss = loss_after(air.first_year, system.metal, years);
    const Dual<2> kept = loss - saturating_growth(years * air.washing, loss);
    const Dual<2> film = saturating_growth(kept * ((1.0F - crusted) * swelling), system.inner.limit);
    const Dual<2> crust = saturating_growth(max(kept - film * bound, 0.0F) * expansion, limit);
    return {loss, film, crust, shares, crusted, expansion, system.settling * metal::max((loss.value - film.value * bound) * expansion - crust.value, 0.0F)};
}

// --- [MORPHOLOGY]

[[gnu::always_inline]] static inline auto precipitated(const material_corrosion_system& system, const Surface_state held, const Dual<2> years, const Dual<2> laid) -> Precipitate {
    const material_crust crust = system.crust;
    const Front site = system.attack.within(crust.sites, 3U)(held, years);
    const auto [radius, inward] = sample_front_extent(site, 0.5F * site.size);
    const float gathering = crust.gathering;
    const float order = 1.0F + 2.0F * gathering;
    const float resolved = radius.value > 0.0F ? frequency_clamp(held.site.footprint() * metal::sqrt(order) / (2.0F * radius.value)) : 0.0F;
    const Dual<2> crown = domed(inward);
    const float skin = crust.renewal > 0.0F ? saturating_growth(years, crust.renewal).value : years.value;
    const float age = metal::mix(skin, metal::max(site.since, 0.0F), metal::mix(0.5F * site.covered.value, crown.value, resolved));
    const auto drawn_over = [&](const float size, const float hurst, const uint stream) {
        const float wavelength = patch_wavelength * size;
        return collected<4U>([&](const uint lane) { return rough(held.site, wavelength, hurst, branch(branch(system.attack.seed, stream), lane), 0x1p-7F * wavelength); });
    };
    const float crumbs = metal::min(crust.crystal, crust.crumble) > 0.0F ? 0.5F : 0.0F;
    const auto places = crust.patch > 0.0F ? drawn_over(crust.patch, 0.0F, 6U) : metal::array<Dual<2>, 4>{};
    const auto grains = crumbs > 0.0F ? drawn_over(crust.crystal, growth_hurst, 4U) : metal::array<Dual<2>, 4>{};
    const Dual<2> tips = grains[0].without_unresolved_variance();
    const float2 bounds = unit_draws(uint2(0U, UINT_MAX));
    const float drawn = normal_quantile(metal::clamp(metal::mix(0.5F, site.draws.z, resolved), bounds.x, bounds.y));
    const Dual<2> ageing = (places[0].without_unresolved_variance() + crown * drawn) * (crust.variation * M_SQRT1_2_F);

    const Dual<2> peak = saturating_growth(radius * crust.relief, laid * gathering);
    const float slope = safe_div(peak.value, radius.value);
    const float power = 2.0F * (order + 4.0F) / (2.0F * order - 1.0F) * slope * slope;
    const Dual<2> rise = peak * safe_div(resolved, gathering) * ((1.0F + gathering) * powr(crown, order) - crown) + held.site.hidden(site.covered.value * power, resolved);
    const float surplus = metal::precise::tanh(0.5F * ageing.value);
    const float rate = 0.5F * (1.0F - surplus * surplus);
    const Dual<2> gathered = laid + rise + saturating_growth(laid + rise, crust.crystal * crust.crumble) * ageing.mapped(surplus, rate, -surplus * rate);
    const Dual<2> depth = max(gathered + saturating_growth(gathered, crust.crystal) * crust.crumble * tips, 0.0F);

    const float seen = metal::mix(1.0F - places[0].variance, 1.0F - grains[0].variance, crumbs);
    const float unit = safe_div(1.0F, metal::sqrt(seen));
    const float2 exposure = (float2(places[1].value, places[2].value) * metal::sqrt(1.0F - crumbs) + float2(grains[1].value, -tips.value) * metal::sqrt(crumbs)) * unit;
    return {{depth, age, {ageing.value, exposure.x, exposure.y}, metal::max(rise.value, 0.0F)}, float4(places[0].value, places[1].value, places[2].value, places[3].value) * unit, seen};
}

[[gnu::always_inline]] static inline auto pitted(
    const material_corrosion_system& system, const Surface_state held, const Corrosion_balance spent, const Dual<2> age, const float vigor, const Corrosion_layers under) -> Corrosion_layers {
    constexpr float heaped = 0.35F;
    const material_pitting pitting = system.pitting;
    const Front pit = system.attack.within(pitting.sites, 5U)(held, age * vigor);
    const auto [extent, inward] = sample_front_extent(pit, pitting.largest);
    const Dual<2> rim = saturate(1.0F - abs(inward - 0.5F * pitting.width) * (2.0F / pitting.width)) * pit.covered;
    const Dual<2> deep = extent * pitting.depth;
    const Dual<2> loss = deep * domed(inward);
    const Dual<2> lined = saturating_growth(loss * system.inner.expansion(system.metal.density), max(system.inner.limit - under.inner.depth, 0.0F));
    const Dual<2> cleared = 1.0F - inward * pitting.cleared;
    const Dual<2> blister = saturating_growth(deep * spent.expansion, extent * heaped) * domed(inward) * cleared;
    const Dual<2> lip = deep * rim * rim * (3.0F - 2.0F * rim) * pitting.rim * spent.crusted;
    return {
        under.loss + loss,
        under.lifted,
        with<&Deposit::depth, &Deposit::mound>(under.inner, under.inner.depth + lined * float(under.inner.age > 0.0F), loss.value),
        {under.outer.depth * cleared + blister + lip,
            metal::mix(under.outer.age, age.value, metal::max(inward.value * (1.0F - rim.value), 0.0F)),
            under.outer.mottle,
            under.outer.mound * (1.0F - inward.value) + lip.value + blister.value}
    };
}

[[gnu::always_inline]] static inline auto shed(
    const material_corrosion_system& system, const Surface_state held, const Corrosion_balance spent, const float years, const float first_year, const Corrosion_layers under) -> Corrosion_layers {
    const material_detachment shedding = system.shedding;
    const Layer_loss gone = with<&material_detachment::age>(shedding, metal::min(shedding.age, years)).lost(held);
    const Dual<2> whole = under.outer.depth;
    const Dual<2> fallen = shedding.removed(gone, whole);
    const float bared = metal::saturate(safe_div(fallen.value, whole.value));
    const Dual<2> since = gone.pace > 0.0F ? max(-gone.inside, 0.0F) / gone.pace : Dual<2>(metal::isfinite(gone.since) ? metal::max(gone.since, 0.0F) : 0.0F);
    const Dual<2> again = loss_after(first_year * system.regrowth, system.metal, since) * bared;
    const Dual<2> left = whole - fallen + saturating_growth(again * spent.expansion, shedding.sheeted() ? min(whole, shedding.sheet) : whole);
    const Deposit outer{left, metal::mix(under.outer.age, since.value, bared), under.outer.mottle, under.outer.mound * safe_div(left.value, whole.value)};
    return {under.loss + again, under.lifted + gone.lift, under.inner, outer};
}

[[gnu::always_inline]] static inline auto streaked(const material_streaking streaking, const Surface_state held, const Dual<2> age, const Corrosion_layers under) -> Corrosion_layers {
    const Dual<2> flow = streaking.run(streaking.tracks.drawn(held), held, age) - streaking.threshold;
    const Dual<2> track = shape_coverage(0.5F * streaking.softness - flow, streaking.softness);
    const Dual<2> border = shape_coverage(-0.5F * streaking.softness - flow, streaking.softness) * (1.0F - track);
    const Deposit outer{
        under.outer.depth * (1.0F - track * streaking.washed + border * (streaking.washed * streaking.dried)),
        under.outer.age * metal::mix(1.0F, 1.0F - streaking.washed, border.value),
        under.outer.mottle,
        under.outer.mound * (1.0F - track.value * streaking.washed)
    };
    return with<&Corrosion_layers::outer>(under, outer);
}

// --- [APPEARANCE]

static inline auto parted(const material_deposit matter, const float seen) -> material_deposit {
    const float spread = matter.separation;
    return with<&material_deposit::separation>(matter, spread * metal::sqrt(seen / (1.0F + spread * spread * (1.0F - seen))));
}

[[gnu::always_inline]] static inline auto crust_matter(const material_corrosion_system& system, const float4 shares, const Precipitate crust, const Deposit layer) -> material_deposit {
    struct Shown {
        material_deposit matter{};
        float whole = 0.0F;
    };

    constexpr float certain = 1.0F - FLT_EPSILON;
    const float4 places = crust.places;
    const float4 draws = float4(0.0F, places.w, (places.x - places.y) * M_SQRT1_2_F, (places.z - places.w) * M_SQRT1_2_F);
    return fold(Steps<material_corrosion_products>(), Shown{}, [&](const uint row, const Shown held) {
        const float share = shares[row];
        const auto joined = [&] {
            const material_deposit matter = parted(system.outer[row].matter, crust.seen);
            const float whole = held.whole + share;
            const float part = held.whole > 0.0F ? phase_progress(-metal::log(1.0F - metal::min(share / whole, certain)), 1.0F, draws[row], matter.separation) : 1.0F;
            const auto mean = [&](const auto member) { return metal::mix(held.matter.*member, matter.*member, part); };
            const material_tone tone = matter.tone(layer);
            const material_deposit shown{
                .fresh = held.whole > 0.0F ? held.matter.fresh.turned(tone, part) : tone,
                .scattering = mean(&material_deposit::scattering),
                .porosity = mean(&material_deposit::porosity),
                .ior = mean(&material_deposit::ior),
                .fuzz = mean(&material_deposit::fuzz)
            };
            return Shown{shown, whole};
        };
        return share > 0.0F ? joined() : held;
    }).matter;
}

// --- [CORROSION]

[[gnu::always_inline]] inline auto material_corrosion::over(const Surface_state held, const Front opened) const -> Surface_state {
    const auto weathered = [&]() __attribute__((always_inline)) {
        const Local_air air = this->air(held);
        const Front started = system.attack(held.with<&Surface_state::edge>(max(held.edge, -held.contact)), opened.age);
        const Dual<2> since = max(started.age, 0.0F);
        const Corrosion_balance spent = balanced(system, air, since);
        const Precipitate crust = precipitated(system, held, since, spent.crust);
        const Corrosion_layers mounded{spent.loss, 0.0F, {spent.film, since.value, crust.deposit.mottle, 0.0F}, crust.deposit};
        const float vigor = taken_up(climate.chloride, system.pitting.chloride);
        const bool pits = metal::min3(system.pitting.depth, system.pitting.sites.spacing, system.pitting.sites.speed) * vigor > 0.0F;
        const Corrosion_layers dug = pits ? pitted(system, held, spent, since, vigor, mounded) : mounded;
        const Corrosion_layers broken = metal::min(system.shedding.age, dug.outer.depth.value) > 0.0F ? shed(system, held, spent, since.value, air.first_year, dug) : dug;
        const bool runs = metal::min3(system.streaking.tracks.sites.spacing, system.streaking.run.length, system.streaking.run.width) * air.washing > 0.0F;
        const Corrosion_layers made = runs ? streaked(system.streaking, held, since, broken) : broken;

        const Dual<2> covered = started.covered * opened.covered;
        const float share = covered.value;
        const Dual<2> crest = hollow > 0.0F ? saturate(held.height * (1.0F / hollow) + 1.0F) : Dual<2>();
        const Dual<2> rubbed = held.surroundings.worn + max(crest, held.wear) * rubbing;
        const float burial = made.inner.mound + metal::max(made.outer.mound, 0.0F);
        const Deposit outer = with<&Deposit::mound>(made.outer.worn(rubbed), burial);
        const Deposit inner = with<&Deposit::mound>(made.inner.worn(max(rubbed - made.outer.depth, 0.0F)), burial);
        const material_deposit matter = crust_matter(system, spent.shares, crust, outer);
        const metal_surface_properties ground = shade_deposit(held.surface, parted(system.inner.matter, crust.seen), inner, held.metal_bands());
        const float reach = system.crust.crystal * system.crust.crumble;
        const float open = metal::min(reach, outer.depth.value) > 0.0F ? matter.porosity * metal::exp(-outer.depth.value / reach) : 0.0F;
        const auto solid = with<&Deposit::depth>(outer, outer.depth * safe_div(1.0F, 1.0F - open));
        const metal_surface_properties face = shade_deposit(ground, matter, solid);
        const metal_surface_properties surface = open > FLT_EPSILON ? phase_mixed(face, ground, open) : face;
        const float hidden = share * (1.0F - open) * solid.hiding(matter);
        const float veiled = hidden + (share - hidden) * inner.hiding(system.inner.matter);
        const Dual<2> pores = held.pores * (1.0F - veiled) + (veiled - hidden) * system.inner.matter.porosity + hidden * matter.porosity;
        const Dual<2> halo = system.bleed * system.settling > 0.0F ? started.beyond(system.bleed) * balanced(system, air, opened.age).spilled * opened.covered : Dual<2>();
        return stained(held, system.outer[0].matter, halo)
            .replaced(surface, covered, held.constituent + uint(veiled > 0.5F) + uint(hidden > 0.5F))
            .raised((inner.depth + outer.depth + max(made.lifted - rubbed, 0.0F) - made.loss) * covered)
            .with<&Surface_state::oxide, &Surface_state::deposit, &Surface_state::pores, &Surface_state::flakes, &Surface_state::age>(
                metal::max(held.oxide, share * (1.0F - safe_div(surface.conductor.a, held.surface.conductor.a, 1.0F))),
                held.deposit + (1.0F - held.deposit) * veiled,
                pores,
                held.flakes.thinned(1.0F - veiled),
                veiled > 0.5F ? metal::min(held.age, outer.age) : held.age);
    };
    return opened.age.value > 0.0F && opened.covered.value > 0.0F ? weathered() : held;
}

inline auto material_corrosion::operator()(const Surface_state held) const -> Surface_state { return over(held, {.age = metal::min(age, held.age), .covered = 1.0F}); }

// --- [PAINT]

[[gnu::always_inline]] inline auto material_protective_paint::operator()(const Surface_state held) const -> Surface_state {
    const Local_air air = corrosion.air(held);
    const Layer_loss top = paint.loss.lost(held);
    const Layer_loss gone = paint.torn(top, paint.coats.count);
    const auto painted = [&]() __attribute__((always_inline)) {
        const Corrosion_balance closed = balanced(corrosion.system, with<&Local_air::first_year, &Local_air::washing>(air, air.first_year * supply, 0.0F), min(gone.standing, corrosion.age));
        const Dual<2> swollen = max(closed.film + closed.crust - closed.loss, 0.0F) * gone.loosened;
        return paint.over(held, laid_over(held, paint.coats.first[0].film), top, gone.share).raised(swollen);
    };
    const Surface_state sealed = paint.coats.count > 0U && gone.share.value < 1.0F ? painted() : held;
    const auto broken = [&] {
        const float open = metal::isfinite(gone.since) ? gone.since : 0.0F;
        const Dual<2> exposure = min(open + (gone.standing - open) * supply, corrosion.age);
        return covered(sealed, corrosion.over(held, {.age = exposure, .covered = 1.0F}), gone.share);
    };
    const Surface_state coated = gone.share.value > 0.0F ? broken() : sealed;
    const float oldest = metal::clamp(paint.years(paint.coats.count) - paint.loss.holding, 0.0F, corrosion.age);
    const Dual<2> halo = gone.beside(corrosion.system.bleed) * (1.0F - gone.share) * balanced(corrosion.system, air, oldest).spilled;
    return leaks.over(stained(coated, corrosion.system.outer[0].matter, halo), held, paint.loss.fronts, corrosion.climate.rain > 0.0F ? oldest : 0.0F);
}

#endif
