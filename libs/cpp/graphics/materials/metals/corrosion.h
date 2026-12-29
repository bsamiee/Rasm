#pragma once

#include "graphics/materials/breakage/detachment.h"
#include "graphics/materials/coatings/paint.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/weathering/deposits.h"
#include "graphics/materials/weathering/fronts.h"
#include "graphics/materials/weathering/growth.h"
#include "graphics/materials/weathering/liquids.h"
#include "graphics/shading/climate.h"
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
    float exponent PARAMETER(parameter_unit_one, 0.1F, 1.0F, "Exponent of the loss over years, low where the product protects the metal (ISO 9224)") USUAL(0.1F, 0.9F);
    float steady PARAMETER(parameter_unit_year, 0.1F, 100.0F, "Time after which the loss grows at a constant rate, 20 in ISO 9224");
    float density PARAMETER(parameter_unit_kilogram_per_cubic_meter, 1000.0F, 23000.0F, "Density of the metal");
    float dissolving PARAMETER(parameter_unit_kilogram_per_cubic_meter, 0.0F, 0.1F, "Metal the rain that runs off carries dissolved, 0.0022 for copper") USUAL(0.0005F, 0.02F);
    float restart PARAMETER(parameter_unit_year, 0.0F, 100.0F, "Time after which attack under its own rust starts the loss over, as steel by the sea shows, 0 for one that only slows")
        USUAL(0.4F, 5.0F);
    float restarted PARAMETER(parameter_unit_one, 0.0F, 50.0F, "Rate of that second loss over the first") USUAL(1.0F, 10.0F);
} material_corrodibility;

typedef struct SUBJECT(color) material_corrosion_product {
    material_deposit matter;
    float density PARAMETER(parameter_unit_kilogram_per_cubic_meter, 0.0F, 8000.0F, "Density of the solid, 0 for no such product");
    float metal PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mass of metal in a mass of product");
    float hardness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mohs over 10 of the solid, whose pores weaken the layer. 0 where nobody measured it, which leaves it out of the mean of its crust")
        USUAL(0.1F, 0.6F);
    float share SHARE("Weight it takes of the lost metal, divided by the weights of all products that form there");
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
    MEANING("Hardness of the layer. A foam loses strength by the 1.5th power of what is solid, and strength goes as the cube of Mohs") auto effective_hardness() const -> float;
#endif
} material_corrosion_product;

typedef struct SUBJECT(age) material_pitting {
    material_nucleation_sites sites MEANING("Places where the film breaks and attack goes inward");
    float depth PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Depth of a pit over its radius, 0 for none") USUAL(0.05F, 0.6F);
    float rim PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Height of the raised rim over the depth of the pit") USUAL(0.0F, 0.4F);
    float width PARAMETER(parameter_unit_one, 0.001F, 1.0F, "Width of the rim over the radius of the pit");
    float largest PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Radius at which a pit stops") USUAL(0.0001F, 0.003F);
    float cleared PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share washed out of a pit, the rest standing over it as a blister of product at 0");
    float chloride PARAMETER(parameter_unit_milligram_per_square_meter_day, 0.0F, 1500.0F, "Sea salt settling at which pits form at half their full rate, 0 in any air") USUAL(30.0F, 600.0F);
    float sulfur PARAMETER(parameter_unit_milligram_per_square_meter_day, 0.0F, 300.0F, "Sulfur dioxide settling at which a pit reaches half that radius where salt is scarce, 0 in any air")
        USUAL(10.0F, 100.0F);
} material_pitting;

typedef struct SUBJECT(age) material_streaking {
    material_fronts tracks MEANING("Points the water starts from");
    material_run run MEANING("Shape it cuts below each");
    float threshold PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Flow that starts to cut, over that at the start of a full track") USUAL(0.1F, 0.5F);
    float softness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Further flow until a track is fully cut, narrow for a sharp edge") USUAL(0.02F, 0.4F);
    float washed PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the crust a track carries off");
    float dried PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of what a track carried off that dries along its edges") USUAL(0.0F, 0.6F);
    uint32_t reserved;
#ifdef __METAL_VERSION__
    auto active() const -> bool { return metal::min3(tracks.sites.sizes.most, run.length, run.width) > 0.0F; }

    auto cut(const Surface_state& held, const Dual<2> years, const Deposit crust) const -> Deposit;
#endif
} material_streaking;

typedef struct SUBJECT(age) material_corrosion_system {
    material_corrodibility metal MEANING("How the metal answers the air");
    material_corrosion_product inner MEANING("Dense film that clings to the metal and fills before a crust can stand on it");
    material_corrosion_product outer MEANING("Products of the loose crust, which take over from one another with age, wetting, sulfur and salt")[material_corrosion_products];
    float bleed PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance dissolved metal soaks past the front") USUAL(0.0F, 0.02F);
    float general PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Fraction of exposure time that counts toward corrosion even on sound metal ahead of the local attack");
    material_fronts attack MEANING("Where attack sets in at the full rate and how it spreads");
    material_crust crust MEANING("Texture of the crust");
    material_pitting pitting MEANING("Attack that goes inward");
    material_detachment shedding MEANING("Where the crust lifts and lets go, for how long and in what sheets");
    float regrowth PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Rate at which bared ground corrodes again over the first, above 1 where salt stays on it. Its new crust falls once it is a sheet thick")
        USUAL(0.2F, 6.0F);
    float corrosivity PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Doublings of the loss over what the standard gives for this air, above 0 where spray strikes or salt gathers that no rain washes off")
        USUAL(-1.0F, 3.0F);
    float settling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the metal rain dissolved that settles again where it soaked or ran") USUAL(0.0F, 0.6F);
    float crevice PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Gap between two pieces, or depth of a pool, that stays wet") USUAL(0.0001F, 0.004F);
    material_streaking streaking MEANING("Tracks running water cuts into the crust");
#ifdef __METAL_VERSION__
    auto air(const Surface_state& held, const shading_climate climate) const -> struct Local_air;

    auto settled(const Surface_state& held, const Dual<2> amount, const float years, const float3 mottle) const -> Surface_state {
        const material_deposit& matter = outer[0].matter;
        const auto deposited = [&] {
            const Dual<2> depth = saturating_growth(amount, 1.0F / matter.scattering);
            return Deposit{depth, 0.5F * years, mottle}.laid(held, matter, 1.0F, held.constituent);
        };
        return amount.value * matter.scattering > FLT_EPSILON ? deposited() : held;
    }

    auto balanced(const struct Local_air air, const Dual<2> years) const -> struct Corrosion_balance;

    MEANING("The metal in that climate, from the day a front bared each place") auto over(const Surface_state& held, const shading_climate climate, const Front& opened) const -> Surface_state;
#endif
} material_corrosion_system;

typedef struct ROLE(wear, 0.3F) SUBJECT(age) material_corrosion {
    material_corrosion_system system MEANING("Metal, its products and the forms its corrosion takes");
    shading_climate climate MEANING("Air the metal stands in, its rain before what the object keeps off");
    float age PARAMETER(parameter_unit_year, 0.0F, 500.0F, "Time in the open, 0 for bright metal");
    STAGE
} material_corrosion;

typedef struct ROLE(finish, 0.2F) SUBJECT(color) material_protective_paint {
    material_paint paint MEANING("Coats over the metal. Where their loss starts, paint lifts, breaks after a while, and from then on bares metal that rusts and feeds a run");
    material_corrosion_system system MEANING("How the metal rusts below paint that lifted and where it broke. Rust that was painted over is a stage before this one");
    shading_climate climate MEANING("Air it stands in, its rain before what the object keeps off");
    float supply PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Rate at which metal rusts under paint that lifted and stayed closed, over that of bare metal") USUAL(0.05F, 0.6F);
    material_leaks leaks MEANING("What water carried down, from old sources and from each place that broke");
    STAGE
} material_protective_paint;

static_assert(sizeof(material_corrodibility) == 96U && sizeof(material_corrosion_product) == 148U && sizeof(material_pitting) == 68U);
static_assert(sizeof(material_streaking) == 384U && sizeof(material_corrosion_system) == 2176U && __builtin_offsetof(material_corrosion_system, streaking) == 1792U);
static_assert(sizeof(material_corrosion) == sizeof(material_corrosion_system) + sizeof(shading_climate) + 4U);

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
    float2 hardness MEANING("Share of the crust with known hardness, then its hardness times that share");
    float spilled MEANING("Meters of crust made of metal that neither holds, gone with the rain or fallen away, and settling again");
};

struct Corrosion_layers {
    Dual<2> loss;
    Dual<2> lifted;
    Deposit inner;
    Deposit outer;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [KINETICS]

static inline auto taken_up(const float settling, const float half_saturation) -> float { return half_saturation > 0.0F ? settling / (settling + half_saturation) : 1.0F; }

static inline auto first_year_loss(const material_corrodibility metal, const shading_climate& climate) -> float {
    constexpr float micrometer = 1.0e-6F;
    constexpr float parts = 1.0e+10F;
    const auto lost = [&](const material_pollutant_response answer, const float settling) __attribute__((always_inline)) {
        const float over = climate.temperature - answer.reference;
        const float settled = answer.exponent > 0.0F ? metal::powr(metal::max(settling, 0.0F), answer.exponent) : 1.0F;
        return answer.loss * settled * metal::exp(answer.humidity * climate.humidity + over * metal::select(answer.warming, answer.cooling, over < 0.0F));
    };
    return micrometer * (lost(metal.sulfur, climate.sulfur) + lost(metal.chloride, climate.chloride) + lost(metal.sulfide, climate.sulfide * parts));
}

static inline auto loss_after(const float first_year, const material_corrodibility& metal, const Dual<2> years) -> Dual<2> {
    constexpr float day = 1.0F / 365.25F;
    const auto slowing = [&](const Dual<2> passed, const float first) {
        const float held = metal::clamp(passed.value, day, metal::max(day, metal.steady));
        const float lost = first * metal::powr(held, metal.exponent);
        const bool initial = passed.value < day;
        const float rate = lost / held * metal::select(metal.exponent, 1.0F, initial);
        return passed.mapped(initial ? rate * passed.value : lost + rate * (passed.value - held), rate, !initial && passed.value < metal.steady ? rate * (metal.exponent - 1.0F) / held : 0.0F);
    };
    const Dual<2> loss = slowing(years, first_year);
    return metal.restart > 0.0F && years.value > metal.restart ? loss + slowing(years - metal.restart, first_year * metal.restarted) : loss;
}

inline auto material_corrosion_system::air(const Surface_state& held, const shading_climate climate) const -> Local_air {
    const float gap = metal::min(held.contact, metal::max(-held.edge.value, 0.0F));
    const float closed = crevice > 0.0F ? metal::exp(-gap / crevice) : 0.0F;
    const float pooled = crevice > 0.0F ? -expm1(-held.surroundings.water.value / crevice) : 0.0F;
    const float wet = metal::saturate(metal::max3(held.moisture.value, closed, pooled));
    const shading_climate place = with<&shading_climate::humidity>(climate, metal::mix(climate.humidity, 1.0F, wet));
    const float arriving = held.surroundings.rain * metal::saturate(held.surroundings.visibility.value * held.local_visibility);
    const float rained = climate.rain > 0.0F ? metal::saturate(arriving) : 0.0F;
    return {place, wet, rained, metal::exp2(corrosivity) * first_year_loss(metal, place), climate.rain * arriving * metal.dissolving / metal.density};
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

inline auto material_corrosion_product::effective_hardness() const -> float { return hardness * metal::sqrt(1.0F - matter.porosity); }

inline auto material_corrosion_product::expansion(const float metal_density) const -> float { return safe_div(metal_density, density * metal * (1.0F - matter.porosity)); }

[[gnu::always_inline]] inline auto material_corrosion_system::balanced(const Local_air air, const Dual<2> years) const -> Corrosion_balance {
    return by_reference([&]() __attribute__((always_inline)) -> Corrosion_balance {
        const auto each_product = [&](const auto part) { return lanes_of<material_corrosion_products, float>([&](const int row) { return part(outer[row]); }); };
        const float4 weights = each_product([&](const material_corrosion_product& product) { return product.weight(air, years.value); });
        const float whole = metal::dot(weights, float4(1.0F));
        const float4 shares = safe_div(weights, float4(whole));
        const float crusted = safe_div(whole, whole + inner.weight(air, years.value));
        const float4 thick = shares * each_product([&](const material_corrosion_product& product) { return product.expansion(metal.density); });
        const float expansion = metal::dot(thick, float4(1.0F));
        const float4 hardness = each_product([](const material_corrosion_product& product) { return product.effective_hardness(); });
        const float2 known = safe_div(float2(metal::dot(thick, float4(hardness > 0.0F)), metal::dot(thick, hardness)), float2(expansion));
        const float limit = metal::dot(shares, each_product([](const material_corrosion_product& product) { return product.limit; }));
        const float swelling = inner.expansion(metal.density);
        const float bound = safe_div(1.0F, swelling);
        const Dual<2> loss = loss_after(air.first_year, metal, years);
        const Dual<2> kept = loss - saturating_growth(years * air.washing, loss);
        const Dual<2> film = saturating_growth(kept * ((1.0F - crusted) * swelling), inner.limit);
        const Dual<2> laid = saturating_growth(max(kept - film * bound, 0.0F) * expansion, limit);
        return {loss, film, laid, shares, crusted, expansion, known, settling * metal::max((loss.value - film.value * bound) * expansion - laid.value, 0.0F)};
    });
}

// --- [MORPHOLOGY]

[[gnu::always_inline]] static inline auto pitted(
    const material_corrosion_system& system, const Surface_state& held, const Corrosion_balance& spent, const Dual<2> since, const shading_climate climate, const Corrosion_layers& under)
    -> Corrosion_layers {
    return by_reference([&]() __attribute__((always_inline)) -> Corrosion_layers {
        constexpr float heaped = 0.35F;
        const float vigor = taken_up(climate.chloride, system.pitting.chloride);
        const auto dug = [&]() __attribute__((always_inline)) -> Corrosion_layers {
            const Front pit = system.attack.within(system.pitting.sites, 5U)(held, since * vigor);
            const auto [extent, inward] = material_crust::mound(pit, system.pitting.largest * (1.0F - (1.0F - vigor) * (1.0F - taken_up(climate.sulfur, system.pitting.sulfur))));
            const Dual<2> rim = saturate(1.0F - abs(inward - 0.5F * system.pitting.width) * (2.0F / system.pitting.width)) * pit.covered;
            const Dual<2> deep = extent * system.pitting.depth;
            const Dual<2> crown = domed(inward);
            const Dual<2> loss = deep * crown;
            const Dual<2> lined = saturating_growth(loss * system.inner.expansion(system.metal.density), max(system.inner.limit - under.inner.depth, 0.0F));
            const Dual<2> cleared = 1.0F - inward * system.pitting.cleared;
            const Dual<2> blister = saturating_growth(deep * spent.expansion, extent * heaped) * crown * cleared;
            const Dual<2> lip = deep * rim * rim * (3.0F - 2.0F * rim) * system.pitting.rim * spent.crusted;
            return {
                under.loss + loss,
                under.lifted,
                with<&Deposit::depth, &Deposit::mound>(under.inner, under.inner.depth + lined * float(under.inner.age > 0.0F), loss.value),
                {under.outer.depth * cleared + blister + lip,
                    metal::mix(under.outer.age, since.value, metal::max(inward.value * (1.0F - rim.value), 0.0F)),
                    under.outer.mottle,
                    under.outer.mound * (1.0F - inward.value) + lip.value + blister.value}
            };
        };
        return metal::min3(system.pitting.depth, system.pitting.sites.sizes.most, system.pitting.sites.speed) * vigor > 0.0F ? dug() : under;
    });
}

[[gnu::always_inline]] static inline auto shed(
    const material_corrosion_system& system, const Surface_state& held, const Corrosion_balance& spent, const float years, const float first_year, const Corrosion_layers& under) -> Corrosion_layers {
    return by_reference([&]() __attribute__((always_inline)) -> Corrosion_layers {
        const Dual<2> whole = under.outer.depth;
        const auto fallen_from = [&]() __attribute__((always_inline)) -> Corrosion_layers {
            const Layer_loss gone = with<&material_detachment::age>(system.shedding, metal::min(system.shedding.age, years)).lost(held);
            const float size = system.shedding.crumbling;
            const auto crumbs = [&]() {
                const Dual<2> grain = rough(held.site, 2.0F * size, brownian, branch(system.shedding.seed, 4U));
                return exp(-abs(gone.inside) / size) * saturate(0.5F + grain);
            };
            const Dual<2> retained = size > 0.0F && metal::isfinite(gone.inside.value) ? crumbs() : Dual<2>();
            const Dual<2> fallen = system.shedding.removed(gone, whole) * (1.0F - retained);
            const float bared = metal::saturate(safe_div(fallen.value, whole.value));
            const Dual<2> since = gone.pace > 0.0F ? max(-gone.inside, 0.0F) / gone.pace : Dual<2>(metal::isfinite(gone.since) ? metal::max(gone.since, 0.0F) : 0.0F);
            const Dual<2> again = loss_after(first_year * system.regrowth, system.metal, since) * bared;
            const Dual<2> left = whole - fallen + saturating_growth(again * spent.expansion, system.shedding.sheeted() ? min(whole, system.shedding.sheet) : whole);
            return {
                under.loss + again,
                under.lifted + gone.lift,
                under.inner,
                {left, metal::mix(under.outer.age, since.value, bared), under.outer.mottle, under.outer.mound * safe_div(left.value, whole.value)}
            };
        };
        return metal::min(system.shedding.age, whole.value) > 0.0F ? fallen_from() : under;
    });
}

[[gnu::always_inline]] inline auto material_streaking::cut(const Surface_state& held, const Dual<2> years, const Deposit crust) const -> Deposit {
    const Dual<2> flow = run(tracks.drawn(held), held, years) - threshold;
    const Dual<2> track = shape_coverage(0.5F * softness - flow, softness);
    const Dual<2> border = shape_coverage(-0.5F * softness - flow, softness) * (1.0F - track);
    return {crust.depth * (1.0F - track * washed + border * (washed * dried)), crust.age * metal::mix(1.0F, 1.0F - washed, border.value), crust.mottle, crust.mound * (1.0F - track.value * washed)};
}

// --- [APPEARANCE]

static inline auto crust_matter(const material_corrosion_system& system, const float4 shares, const float4 places, const float seen, const Deposit& layer) -> material_deposit {
    struct Shown {
        material_deposit matter{};
        float whole = 0.0F;
    };

    constexpr float certain = 1.0F - FLT_EPSILON;
    const float4 draws = float4(0.0F, places.w, (places.x - places.y) * M_SQRT1_2_F, (places.z - places.w) * M_SQRT1_2_F);
    return fold(Steps<material_corrosion_products>(), Shown{}, [&](const uint row, const Shown held) {
        const float share = shares[row];
        const auto joined = [&] {
            const material_deposit own = system.outer[row].matter.parted(seen);
            const float whole = held.whole + share;
            const float part = held.whole > 0.0F ? phase_progress(-metal::log(1.0F - metal::min(share / whole, certain)), 1.0F, draws[row], own.separation) : 1.0F;
            const auto mean = [&](const auto member) { return metal::mix(held.matter.*member, own.*member, part); };
            const material_tone tone = own.tone(layer);
            const auto shown = with<&material_deposit::fresh, &material_deposit::scattering, &material_deposit::porosity, &material_deposit::ior, &material_deposit::fuzz>(material_deposit{},
                held.whole > 0.0F ? held.matter.fresh.turned(tone, part) : tone,
                mean(&material_deposit::scattering),
                mean(&material_deposit::porosity),
                mean(&material_deposit::ior),
                mean(&material_deposit::fuzz));
            return Shown{shown, whole};
        };
        return share > 0.0F ? joined() : held;
    }).matter;
}

// --- [CORROSION]

[[gnu::always_inline]] inline auto material_corrosion_system::over(const Surface_state& held, const shading_climate climate, const Front& opened) const -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        const auto weathered = [&]() __attribute__((always_inline)) {
            const Local_air around = air(held, climate);
            const Front started = attack(held.with<&Surface_state::edge>(max(held.edge, -held.contact)), opened.age);
            const Dual<2> local = max(started.age, 0.0F);
            const Dual<2> since = local + general * max(opened.age - local, 0.0F);
            const Corrosion_balance spent = balanced(around, since);
            const Grown_crust grown = crust(attack, held, since, {spent.crust, since.value, {}, 0.0F}, 0.0F);
            const Corrosion_layers dug = pitted(*this, held, spent, since, climate, {spent.loss, 0.0F, {spent.film, since.value, grown.layer.mottle, 0.0F}, grown.layer});
            const Corrosion_layers made = shed(*this, held, spent, since.value, around.first_year, dug);
            const Deposit crusted = around.washing > 0.0F && streaking.active() ? streaking.cut(held, since, made.outer) : made.outer;

            const Dual<2> covered = general > 0.0F ? opened.covered : started.covered * opened.covered;
            const float share = covered.value;
            const Dual<2> worn = held.surroundings.worn;
            const float burial = made.inner.mound + metal::max(crusted.mound, 0.0F);
            const Deposit top = with<&Deposit::mound>(crusted.worn(worn), burial);
            const Deposit film = with<&Deposit::mound>(made.inner.worn(max(worn - crusted.depth, 0.0F)), burial);
            const float4 places(grown.places, crust.place(held.site, attack.seed, 3U).value * safe_div(1.0F, metal::sqrt(grown.seen)));
            const material_deposit shown = crust_matter(*this, spent.shares, places, grown.seen, top);
            const shading_surface_properties ground = shade_deposit(held.surface, inner.matter.parted(grown.seen), film, held.metal_bands());
            const float reach = crust.crystal * crust.crumble;
            const float open = metal::min(reach, top.depth.value) > 0.0F ? shown.porosity * metal::exp(-top.depth.value / reach) : 0.0F;
            const auto solid = with<&Deposit::depth>(top, top.depth * safe_div(1.0F, 1.0F - open));
            const shading_surface_properties face = shade_deposit(ground, shown, solid);
            const shading_surface_properties surface = open > FLT_EPSILON ? phase_mixed(face, ground, open) : face;
            const float crusted_share = (1.0F - open) * solid.hiding(shown);
            const float inner_share = (1.0F - crusted_share) * film.hiding(inner.matter);
            const float hidden = share * crusted_share;
            const float veiled = share * (crusted_share + inner_share);
            const Dual<2> drinking = held.pores * (1.0F - crusted_share - inner_share) + inner_share * inner.matter.porosity + crusted_share * shown.porosity;
            const auto clad = [&](const Surface_state& corroded) __attribute__((always_inline)) {
                const float2 known = crusted.depth.value * spent.hardness + made.inner.depth.value * float2(float(inner.hardness > 0.0F), inner.effective_hardness());
                const Dual<2> hardness = mix(held.hardness, Dual<2>(safe_div(known.y, known.x)), covered);
                const Surface_rind rind{hardness, Differential(held.hardness), Differential(held.taken.field() + crusted.depth + made.inner.depth)};
                return known.x > 0.0F && (share > 0.5F || !held.rind.stated()) ? corroded.with<&Surface_state::rind>(rind) : corroded;
            };
            const Dual<2> halo = general == 0.0F && bleed * settling > 0.0F ? started.beyond(bleed) * balanced(around, opened.age).spilled * opened.covered : Dual<2>();
            return clad(settled(held, halo, opened.age.value, grown.layer.mottle)
                    .replaced(surface, covered, held.constituent + uint(veiled > 0.5F) + uint(hidden > 0.5F), drinking)
                    .raised((film.depth + top.depth + max(made.lifted - worn, 0.0F) - made.loss) * covered)
                    .with<&Surface_state::oxide, &Surface_state::deposit, &Surface_state::flakes, &Surface_state::age>(
                        metal::max(held.oxide, share * (1.0F - safe_div(surface.conductor.a, held.surface.conductor.a, 1.0F))),
                        held.deposit + (1.0F - held.deposit) * veiled,
                        held.flakes.thinned(1.0F - veiled),
                        veiled > 0.5F ? metal::min(held.age, top.age) : held.age));
        };
        return opened.age.value > 0.0F && opened.covered.value > 0.0F ? weathered() : held;
    });
}

[[gnu::always_inline]] inline auto material_corrosion::operator()(const Surface_state held) const -> Surface_state {
    return system.over(held, climate, {.age = metal::min(age, held.age), .covered = 1.0F});
}

// --- [PAINT]

[[gnu::always_inline]] inline auto material_protective_paint::operator()(const Surface_state held) const -> Surface_state {
    const Local_air air = system.air(held, climate);
    const Layer_loss top = paint.loss.lost(held);
    const uint above = metal::subsat(paint.coats.count, 1U);
    const Layer_loss gone = paint.torn(top, above);
    const auto painted = [&]() __attribute__((always_inline)) {
        const Corrosion_balance closed = system.balanced(with<&Local_air::first_year, &Local_air::washing>(air, air.first_year * supply, 0.0F), gone.standing);
        const Dual<2> swollen = max(closed.film + closed.crust - closed.loss, 0.0F) * gone.loosened;
        return paint.over(held, laid_over(held, paint.coats.first[0].film), top, gone.share).raised(swollen);
    };
    const Surface_state sealed = paint.coats.count > 0U && gone.share.value < 1.0F ? painted() : held;
    const auto broken = [&]() __attribute__((always_inline)) {
        const float open = metal::isfinite(gone.since) ? gone.since : 0.0F;
        return covered(sealed, system.over(held, climate, {.age = open + (gone.standing - open) * supply, .covered = 1.0F}), gone.share);
    };
    const Surface_state coated = gone.share.value > 0.0F ? broken() : sealed;
    const float oldest = metal::max(paint.years(above) - paint.loss.holding, 0.0F);
    const Dual<2> halo = gone.beside(system.bleed) * (1.0F - gone.share) * system.balanced(air, oldest).spilled;
    return leaks.over(system.settled(coated, halo, oldest, float3(0.0F)), held, paint.loss.fronts, climate.rain > 0.0F ? oldest : 0.0F);
}

#endif
