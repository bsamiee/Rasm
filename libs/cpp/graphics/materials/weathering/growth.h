#pragma once

#include "fronts.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_community_layers = 4, material_lobe_splits = 12 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(age) material_tone {
    packed_float3 color COLOR("Color of a hiding layer, linear Rec.709");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of its face") USUAL(0.3F, 0.95F);
#ifdef __METAL_VERSION__
    auto turned(const material_tone other, const float share) const -> material_tone;
#endif
} material_tone;

typedef struct SUBJECT(age) material_deposit {
    material_tone fresh MEANING("The layer as it forms");
    material_tone aged MEANING("What it turns to");
    material_tone dried MEANING("Aged matter where it dries out");
    material_tone sealed MEANING("Matter no air reaches");
    float turning PARAMETER(parameter_unit_year, 0.0F, 500.0F, "Time in which it ages, 0 where it stays");
    float drying PARAMETER(parameter_unit_year, 0.0F, 5000.0F, "Time in which it dries out, place by place, 0 for never");
    float sealing PARAMETER(parameter_unit_year, 0.0F, 5000.0F, "Time in which it closes against the air, place by place, 0 for never");
    float burial PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height of a mound or depth of a pit whose core is closed off, 0 for none") USUAL(0.00005F, 0.001F);
    float separation PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Sharpness of the borders between these colors, an even blend at 0") USUAL(0.5F, 3.0F);
    float scattering PARAMETER(parameter_unit_per_meter, 0.0F, 1000000.0F, "Light turned back per meter of layer, which sets the thickness that hides what lies beneath") USUAL(2000.0F, 500000.0F);
    float porosity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the layer that is open");
    float ior PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Refractive index of the solid");
    float fuzz PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the layer that stands up as fibers or loose dust");
    uint32_t reserved;
#ifdef __METAL_VERSION__
    auto hemmed(const material_tone margin, const float share) const -> material_deposit;
    auto tone(const struct Deposit layer) const -> material_tone;
#endif
} material_deposit;

typedef struct SUBJECT(age) material_crust {
    nucleation_sites sites MEANING("Mounds the layer grows in, their growth following that of the layer");
    float relief PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Height of a mound over its radius") USUAL(0.0F, 0.6F);
    float gathering PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Most a mound rises, over the thickness of the layer it draws from") USUAL(0.5F, 4.0F);
    float crystal PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Size of the crumbs on its skin, 0 for none") USUAL(0.0001F, 0.001F);
    float crumble PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Deviation of the height of the crumbs over their size");
    float variation PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Deviation of the logarithm of the age between places and between mounds");
    float patch PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Size of the largest place that ages, dries or closes alike, smaller ones differing as much down to 1/128 of it, 0 for none")
        USUAL(0.02F, 0.5F);
    float renewal PARAMETER(parameter_unit_year, 0.0F, 500.0F, "Time in which rain renews the skin between mounds, 0 where it stays");
} material_crust;

typedef struct SUBJECT(age) material_lobes {
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of a lobe of the margin, each splitting in two as the colony widens, 0 for a plain margin") USUAL(0.0005F, 0.01F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance behind the front over which lobes stay apart before they grow together") USUAL(0.001F, 0.03F);
    float gap PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Ground left bare between two lobes at the front, over their width") USUAL(0.05F, 0.4F);
    float variety PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far lobes differ in width and length, all alike at 0") USUAL(0.2F, 0.7F);
#ifdef __METAL_VERSION__
    auto operator()(const Front front, const uint seed) const -> struct Lobed_margin;
#endif
} material_lobes;

typedef struct SUBJECT(age) material_needs {
    float wet PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a good year it is wet. More makes it no faster, less slows it in proportion, 0 for what needs none") USUAL(0.3F, 0.7F);
    float store PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Depth of rain it soaks up in a day and dries out from") USUAL(0.0001F, 0.005F);
    float light PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Light it grows best in, over 90 Mlx h a year. Less feeds it less, more dries it sooner after a damp night, 0 for what needs none")
        USUAL(0.2F, 1.2F);
    float fallout PARAMETER(parameter_unit_milligram_per_square_meter_day, 0.0F, 100000.0F, "What settles in a good year of the matter it is made of, its rate in proportion, 0 for what needs none");
    float upkeep PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Share of the growth of a good year it spends on staying alive. Nothing grows where a year gives no more") USUAL(0.05F, 0.6F);
    uint32_t reserved;
} material_needs;

typedef struct SUBJECT(age) material_growing_years {
    float age PARAMETER(parameter_unit_year, 0.0F, 1000.0F, "Time since the surface was clean, 0 for none");
    float damp PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of it in which the air alone kept the face wet and free of frost") USUAL(0.02F, 0.6F);
    float rain PARAMETER(parameter_unit_meter, 0.0F, 12.0F, "Depth of rain a year brings to the face, before what the object keeps off") USUAL(0.0F, 1.0F);
    float rains PARAMETER(parameter_unit_one, 0.0F, 366.0F, "Days a year that bring it") USUAL(10.0F, 200.0F);
    float drying PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Depth of water a year takes from the wet face") USUAL(0.1F, 1.6F);
    float light PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Light on the open face, over 90 Mlx h a year") USUAL(0.0F, 2.0F);
    float fallout PARAMETER(parameter_unit_milligram_per_square_meter_day, 0.0F, 100000.0F, "What settles in a day of the matter a cover is made of, as sulfur dioxide or soot");
    uint32_t reserved;
#ifdef __METAL_VERSION__
    auto vigor(const material_needs needs, const Dual<2> soaked = 0.0F, const Dual<2> open = 1.0F, const float rained = 1.0F) const -> Dual<2>;
#endif
} material_growing_years;

typedef struct SUBJECT(age) material_cover {
    material_deposit matter MEANING("What grows or settles");
    material_fronts fronts MEANING("Its cause and how it spreads, the dose being good years");
    material_crust crust MEANING("Texture of its skin");
    material_lobes lobes MEANING("Fingers its margin spreads in, around the site each colony started from");
    material_tone margin MEANING("Tone of the hem along its front and where it meets a neighbor");
    material_needs needs MEANING("What makes a year good for it");
    float late PARAMETER(parameter_unit_year, 0.0F, 1000.0F, "Time the surface stands before it can come, as moss waits for soil") USUAL(0.0F, 50.0F);
    float building PARAMETER(parameter_unit_year, 0.0F, 500.0F, "Good years in which a place builds up behind the front");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Thickness it settles at") USUAL(0.00001F, 0.01F);
    float rim PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Extra thickness left along the front, over the thickness");
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of that rim");
    float hem PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of the hem in the tone of the margin, 0 for none") USUAL(0.0002F, 0.003F);
    float season PARAMETER(parameter_unit_year, 0.0F, 100.0F, "Time between the rings its growth leaves, 0 for none") USUAL(0.002F, 2.0F);
    float banding PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its thickness missing between two of those rings") USUAL(0.1F, 0.7F);
    float lifetime PARAMETER(parameter_unit_year, 0.0F, 1000.0F, "Time after which the oldest part falls away and leaves a ring, 0 for never");
    float remains PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Depth of loose dead matter where it fell away, which later growth can feed on") USUAL(0.00002F, 0.002F);
    float etching PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Depth it eats into the ground in a year of its life, seen once it falls away") USUAL(0.0F, 0.00001F);
    float bleed PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance it soaks past the front");
    float stain PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Thickness of what it leaves at the front, thinning out over that distance");
    float soaking PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the pores behind the front that fill with liquid");
    float fading PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the pigment behind the front that light destroys");
    float overgrowth PARAMETER(parameter_unit_year, -1000.0F, 1000.0F, "Years it can arrive after another cover of its community and still grow over it, 0 for whichever came first")
        USUAL(0.0F, 20.0F);
    float regrowth PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the ground it covers again once its oldest part has fallen, as new leaves take the place of old. 0 where the middle stays bare")
        USUAL(0.0F, 0.95F);
#ifdef __METAL_VERSION__
    auto arrived(const Surface_state held, const material_growing_years years) const -> struct Cover_arrival;
    auto living(const Surface_state held, const Dual<2> since) const -> Dual<2>;
    auto laid(const Surface_state held, const struct Cover_arrival arrival, const uint name, const struct Cover_territory territory) const -> Surface_state;
#endif
} material_cover;

ROWS(material_cover);

typedef struct ROLE(wear, 0.5F) SUBJECT(age) material_growth {
    material_cover cover MEANING("What covers the surface and what it needs");
    material_growing_years years MEANING("How long it had and how good its years were, as the place of the surface says");
    STAGE
} material_growth;

typedef struct ROLE(wear, 0.5F) material_community {
    material_cover_rows covers MEANING("Covers that share the ground. A place belongs to the one that reached it first, and two that meet stop at a seam");
    material_growing_years years MEANING("How long they had and how good their years were");
    STAGE
} material_community;

static_assert(sizeof(material_deposit) == 104U && sizeof(material_crust) == 52U && sizeof(material_needs) == 24U && sizeof(material_growing_years) == 32U);
static_assert(sizeof(material_cover) == 600U && sizeof(material_growth) == 632U && sizeof(material_community) == 48U && alignof(material_community) == 8U);

#ifdef __METAL_VERSION__

#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"

struct Deposit {
    Dual<2> depth;
    float age;
    float3 mottle MEANING("How far this place is ahead in ageing, in drying out and in closing, the first in logarithms of time and the others in deviations");
    float mound;

    auto hiding(const material_deposit matter) const -> float { return -expm1(-depth.value * matter.scattering); }

    auto worn(const Dual<2> loss) const -> Deposit {
        const Dual<2> left = max(depth - loss, 0.0F);
        return {left, age, mottle, mound * safe_div(left.value, depth.value)};
    }

    auto laid(const Surface_state held, const material_deposit matter, const Dual<2> area) const -> Surface_state {
        const Dual<2> hidden = area * -expm1(depth * -matter.scattering);
        return held.raised(depth * area)
            .with<&Surface_state::deposit, &Surface_state::pores, &Surface_state::flakes>(
                held.deposit + (1.0F - held.deposit) * hidden.value, mix(held.pores, matter.porosity, hidden), held.flakes.thinned(1.0F - hidden.value));
    }
};

struct Front_extent {
    Dual<2> extent;
    Dual<2> inward;
};

struct Lobed_margin {
    Dual<2> covered;
    Dual<2> section;
    Dual<2> inside;
};

struct Cover_arrival {
    Front front;
    Dual<2> vigor MEANING("Growth of its years here over that of good ones");
    bool seen MEANING("It covers the place or its stain reaches it");
};

struct Cover_territory {
    Dual<2> share = 1.0F;
    Dual<2> seam MEANING("Meters to the nearest neighbor") = INFINITY;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TONES]

inline auto material_tone::turned(const material_tone other, const float share) const -> material_tone {
    return {pigment_mix(float3(color), float3(other.color), share), metal::mix(roughness, other.roughness, share)};
}

// --- [DEPOSITION]

static inline auto saturating_growth(const Dual<2> grown, const Dual<2> limit) -> Dual<2> {
    const float reach = safe_div(grown.value, limit.value, 1.0F / FLT_EPSILON);
    const float left = metal::exp(-reach);
    const float taken = -expm1(-reach, left);
    const Dual<2> level = grown.mapped(limit.value * taken, left) + limit.mapped(0.0F, taken - left * reach);
    const float2 change = grown.slope - reach * limit.slope;
    return with<&Dual<2>::curvature>(level, level.curvature - Dual<2>::outer(change, change * safe_div(left, limit.value)));
}

static inline auto domed(const Dual<2> inward) -> Dual<2> {
    const Dual<2> across = saturate(inward);
    return across * (2.0F - across);
}

static inline auto sample_front_extent(const Front site, const float largest) -> Front_extent {
    const Dual<2> extent = saturating_growth(max(site.depth, 0.0F) + site.radius, largest);
    return {extent, saturate(min(extent - site.radius, site.seam) / max(extent, FLT_EPSILON)) * site.covered};
}

static inline auto phase_progress(const float years, const float time, const float place, const float separation) -> float {
    const float share = metal::clamp(-expm1(-safe_div(metal::max(years, 0.0F), time)), FLT_EPSILON, 1.0F - FLT_EPSILON);
    return time > 0.0F ? normal_survival(-normal_quantile(share) * metal::sqrt(1.0F + separation * separation) - separation * place) : 0.0F;
}

[[gnu::always_inline]] static inline auto grow_crust(const material_crust crust, const material_fronts fronts, const Surface_state held, const Dual<2> age, const Deposit under) -> Deposit {
    const Front site = fronts.within(crust.sites, 3U)(held, age);
    const Front_extent mound = sample_front_extent(site, 0.5F * site.size);
    const Dual<2> inside = domed(mound.inward);
    const Dual<2> dome = saturating_growth(mound.extent * crust.relief, under.depth * crust.gathering) * inside;
    const Dual<2> crumb = crust.crystal > 0.0F ? rough(held.site, patch_wavelength * crust.crystal, growth_hurst, branch(fronts.seed, 4U)) : Dual<2>();
    const float patch = patch_wavelength * crust.patch;
    const auto place = [&](const uint lane) { return patch > 0.0F ? rough(held.site, patch, 0.0F, branch(fronts.seed, 26U + lane), 0x1p-7F * patch) : Dual<2>(); };
    const Dual<2> richness = place(0U) * (crust.variation * M_SQRT1_2_F);
    const float skin = crust.renewal > 0.0F ? saturating_growth(under.age, crust.renewal).value : under.age;
    const float drawn = crust.variation * M_SQRT1_2_F * normal_quantile(metal::mix(0.5F, site.draws.z, inside.value));
    const Dual<2> thinned = saturating_growth(under.depth, crust.crystal * crust.crumble) * (exp(richness) - 1.0F);
    const Dual<2> depth = max(under.depth + dome + thinned + saturating_growth(under.depth, crust.crystal) * crumb * crust.crumble, 0.0F);
    return {depth, metal::mix(skin, metal::max(site.since, 0.0F), inside.value), {richness.value + drawn, place(1U).value, place(2U).value - crumb.value}, dome.value};
}

// --- [LOBES]

[[gnu::always_inline]] inline auto material_lobes::operator()(const Front front, const uint seed) const -> Lobed_margin {
    struct Arc {
        float low;
        float high;
        uint name;
    };

    constexpr float uneven = 0.6F;
    const Lobed_margin plain{front.covered, 1.0F, min(front.depth, front.seam)};
    const Dual<2> away = length(front.offset);
    const auto parted = [&]() -> Lobed_margin {
        const float half_width = 0.5F * width;
        const Dual<2> round = away * math_tau;
        const float doublings = metal::log2(round.value / width);
        const Steps<material_lobe_splits> splits(metal::max(doublings, 0.0F));
        const float opened = metal::saturate(doublings + 1.0F);
        const float opening = metal::saturate(doublings - float(splits.count));
        const Dual<2> heading = turn(front.offset[0], front.offset[1]).without_unresolved_variance() + unit_draws(front.parent, seed).x;
        const Dual<2> place = heading - metal::floor(heading.value);
        const auto cut = [&](const Arc held) { return metal::mix(held.low, held.high, 0.5F + uneven * variety * (unit_draws(held.name, seed, 1U).x - 0.5F)); };
        const auto halved = [&](const uint step, const Arc held) {
            const float middle = cut(held);
            const bool after = place.value >= middle;
            return Arc{after ? middle : held.low, after ? held.high : middle, pcg(uint3(held.name, step, uint(after))).x};
        };
        const auto shortened = [&](const Arc held) { return unit_draws(held.name, seed, 2U).x; };
        const Arc lobe = fold(splits, Arc{0.0F, 1.0F, front.parent}, halved);
        const Dual<2> beside = min(place - lobe.low, lobe.high - place) * round;
        const Dual<2> nearest = min(beside, abs(place - cut(lobe)) * round + (1.0F - opening) * width) + (1.0F - opened) * width;
        const Dual<2> depth = front.depth - 0.5F * variety * reach * metal::mix(shortened(lobe), shortened(halved(splits.count, lobe)), opening);
        const Dual<2> apart = saturate(1.0F - max(front.depth, 0.0F) * (1.0F / reach));
        const Dual<2> inward = nearest + (1.0F - apart) * half_width - apart * (gap * half_width);
        const Dual<2> edge = half_width - length(max(half_width - inward, 0.0F), max(half_width - depth, 0.0F));
        const float seen = frequency_clamp(metal::length(away.slope) / width);
        const Dual<2> mean = 1.0F - apart * gap;
        return {front.covered * mix(mean, shape_coverage(-edge), seen), mix(Dual<2>(1.0F), domed(edge * (1.0F / half_width)), seen), mix(plain.inside, min(edge, front.seam), seen)};
    };
    return metal::min(width, reach) > 0.0F && away.value > 0.0F && front.covered.value > 0.0F ? parted() : plain;
}

// --- [APPEARANCE]

inline auto material_deposit::hemmed(const material_tone margin, const float share) const -> material_deposit {
    return with<&material_deposit::fresh, &material_deposit::aged, &material_deposit::dried, &material_deposit::sealed>(
        *this, fresh.turned(margin, share), aged.turned(margin, share), dried.turned(margin, share), sealed.turned(margin, share));
}

inline auto material_deposit::tone(const Deposit layer) const -> material_tone {
    const float years = layer.age * metal::exp(layer.mottle.x);
    const float turned = -expm1(-safe_div(metal::max(years, 0.0F), turning));
    const float dry = turned * phase_progress(years, drying, layer.mottle.y, separation);
    const float closed = 1.0F - (1.0F - phase_progress(years, sealing, layer.mottle.z, separation)) * metal::exp(-safe_div(layer.mound, burial));
    return fresh.turned(aged, turned).turned(dried, dry).turned(sealed, closed);
}

static inline auto shade_deposit(const metal_surface_properties host, const material_deposit matter, const Deposit layer, const Band_spectrum reflected = 1.0F) -> metal_surface_properties {
    constexpr float air = 1.0F;
    constexpr float micrometers = 1.0e+6F;
    const float depth = layer.depth.value;
    const auto covered = [&] {
        const material_tone tone = matter.tone(layer);
        const Pigment film = Pigment::from(float3(tone.color), matter.scattering) * depth;
        const float3 through = metal::max((film * 2.0F).direct().color(reflected), 0.0F);
        const float shown = metal::max3(through.x, through.y, through.z);
        const float3 ground = host.base.rgb * (host.base.a * (1.0F - host.conductor.a));
        const Band_spectrum seen = film.over(Band_spectrum::reflecting(ground, host.metamerism));
        const float3 color = metal::min(safe_div(seen.color(), float3(1.0F - host.conductor.a * shown)), 1.0F);
        const auto cover = with<&metal_surface_properties::diffuse_roughness,
            &metal_surface_properties::metamerism,
            &metal_surface_properties::ior,
            &metal_surface_properties::opacity,
            &metal_surface_properties::thickness,
            &metal_surface_properties::thin_wall,
            &metal_surface_properties::fuzz>(
            dielectric_surface(color, tone.roughness), 1.0F, seen.metamerism(), metal::mix(matter.ior, air, matter.porosity), host.opacity, host.thickness, host.thin_wall, float4(color, matter.fuzz));
        const auto filmed = host.film_weight > 0.0F ? host
                                                    : with<&metal_surface_properties::film_weight, &metal_surface_properties::film_thickness, &metal_surface_properties::film_ior>(
                                                          host, 1.0F - matter.porosity, micrometers * depth, matter.ior);
        const auto veiled = with<&metal_surface_properties::base, &metal_surface_properties::metamerism, &metal_surface_properties::conductor>(
            filmed, cover.base, cover.metamerism, host.conductor * float4(safe_div(through, float3(shown)), 1.0F));
        return phase_mixed(veiled, cover, metal::saturate(1.0F - shown));
    };
    return depth > 0.0F ? covered() : host;
}

static inline auto stained(const Surface_state held, const material_deposit matter, const Dual<2> depth) -> Surface_state {
    return depth.value * matter.scattering > FLT_EPSILON ? held.with<&Surface_state::surface>(shade_deposit(held.surface, matter, {depth, 0.0F, {}, 0.0F})) : held;
}

// --- [YEARS]

inline auto material_growing_years::vigor(const material_needs needs, const Dual<2> soaked, const Dual<2> open, const float rained) const -> Dual<2> {
    const auto fed = [](const Dual<2> lit) { return lit * exp(1.0F - lit); };
    const Dual<2> lit = needs.light > 0.0F ? open * (light / needs.light) : Dual<2>(1.0F);
    const float dried = metal::exp(-safe_div(metal::min(needs.store * rains, rain * rained), drying));
    const Dual<2> wet = 1.0F - (1.0F - damp * fed(max(lit, 1.0F))) * (1.0F - soaked) * dried;
    const Dual<2> grown = min(needs.wet > 0.0F ? wet * (1.0F / needs.wet) : Dual<2>(1.0F), 1.0F) * fed(min(lit, 1.0F)) * safe_div(fallout, needs.fallout, 1.0F);
    return max(grown - needs.upkeep, 0.0F) * (1.0F / (1.0F - needs.upkeep));
}

// --- [GROWTH]

[[gnu::always_inline]] inline auto material_growth::operator()(const Surface_state held) const -> Surface_state {
    const Cover_arrival arrival = cover.arrived(held, years);
    return arrival.seen ? cover.laid(held, arrival, held.constituent + 1U, {}) : held;
}

[[gnu::always_inline]] inline auto material_cover::arrived(const Surface_state held, const material_growing_years years) const -> Cover_arrival {
    constexpr float faded = 8.0F;
    const auto& around = held.surroundings;
    const Dual<2> vigor = years.vigor(needs, soaked_share(held, fronts.preference.reach), around.visibility.field() * held.local_visibility, around.rain);
    const Front front = fronts(held, metal::min(years.age, held.age) - late, 0.0F, vigor);
    return {front, vigor, front.covered.value > 0.0F || (bleed > 0.0F && front.depth.value > -faded * bleed)};
}

[[gnu::always_inline]] inline auto material_cover::living(const Surface_state held, const Dual<2> since) const -> Dual<2> {
    const Dual<2> left = lifetime > 0.0F ? exp(-max(since * (1.0F / lifetime) - 1.0F, 0.0F)) : Dual<2>(1.0F);
    const auto renewed = [&] {
        const float size = crust.patch > 0.0F ? crust.patch : fronts.grain > 0.0F ? fronts.grain : fronts.sites.spacing;
        return mix(patches(rough(held.site, patch_wavelength * size, growth_hurst, branch(fronts.seed, 8U)), regrowth), 1.0F, left);
    };
    return regrowth > 0.0F && left.value < 1.0F ? renewed() : left;
}

[[gnu::always_inline]] inline auto material_cover::laid(const Surface_state held, const Cover_arrival arrival, const uint name, const Cover_territory territory) const -> Surface_state {
    const Front front = with<&Front::seam>(arrival.front, min(arrival.front.seam, territory.seam));
    const Lobed_margin margins = lobes(front, branch(fronts.seed, 7U));
    const Lobed_margin body = with<&Lobed_margin::covered>(margins, margins.covered * territory.share);
    const Dual<2> since = max(front.age, 0.0F);
    const Dual<2> progress = building > 0.0F ? saturating_growth(since * arrival.vigor, building) * (1.0F / building) : Dual<2>(1.0F);
    const Dual<2> edge = width > 0.0F ? saturate(1.0F - max(front.depth, 0.0F) * (1.0F / width)) : Dual<2>();
    const float fallen_by = lifetime > 0.0F ? lifetime * (1.0F + M_LN2_F) : INFINITY;
    const Dual<2> left = living(held, since);
    const auto ringed = [&] {
        const Dual<2> rings = since.without_unresolved_variance() * (1.0F / season);
        return 1.0F - (1.0F - cospi(rings * 2.0F) * frequency_clamp(metal::length(rings.slope))) * (0.5F * banding);
    };
    const Dual<2> zoned = season * banding > 0.0F ? ringed() : Dual<2>(1.0F);
    const float years = regrowth > 0.0F ? metal::min(since.value, fallen_by) : since.value;
    const Deposit even{progress * left * zoned * body.section * (1.0F + edge * edge * rim) * thickness, years, {}, 0.0F};
    const Deposit skin = thickness > 0.0F ? grow_crust(crust, fronts, held, since, even) : even;
    const material_deposit toned = hem > 0.0F ? matter.hemmed(margin, shape_coverage(body.inside - hem).value) : matter;
    const float4 base = held.surface.base;
    const auto host = with<&metal_surface_properties::base>(held.surface, float4(reflectance_scaled(base.rgb, float3(1.0F - fading * progress.value)), base.a));
    const Deposit seen = skin.worn(held.surroundings.worn);
    const Surface_state eaten = etching > 0.0F ? held.raised(min(since, fallen_by) * body.covered * -etching) : held;
    const Surface_state stained_host = stained(eaten, matter, front.beyond(bleed) * territory.share * stain);
    const Surface_state coated = stained_host.replaced(shade_deposit(host, toned, seen), body.covered, name, stained_host.pores);
    const float opened = body.covered.value <= 0.5F ? INFINITY : left.value < 0.5F ? since.value - fallen_by : seen.hiding(matter) > 0.5F ? since.value : INFINITY;
    const Surface_state grown =
        seen.laid(coated, matter, body.covered).with<&Surface_state::moisture, &Surface_state::age>(max(held.moisture.field(), soaking * progress * body.covered), metal::min(held.age, opened));
    const auto shed = [&] {
        const Dual<2> fallen = (1.0F - left) * body.covered * remains;
        const auto crumbs = with<&metal_surface_properties::diffuse_roughness>(dielectric_surface(float3(matter.dried.color), 1.0F), 1.0F);
        return grown.replaced(crumbs, -expm1(fallen * -matter.scattering), grown.constituent, matter.porosity)
            .with<&Surface_state::surroundings, &Surface_state::coat>(grown.surroundings.settled(fallen, float3(matter.dried.color)), grown.coat + fallen);
    };
    return remains > 0.0F ? shed() : grown;
}

// --- [COMMUNITY]

[[gnu::always_inline]] inline auto material_community::operator()(const Surface_state held) const -> Surface_state {
    struct Claim {
        Dual<2> years = -0x1p40F;
        Dual<2> living;
        float slowness;
        uint cover;
    };

    constexpr uint layers = material_community_layers;
    const auto claims = fold(Steps<field_rows_limit>(covers.count), metal::array<Claim, layers>{}, [&](const uint index, const metal::array<Claim, layers> before) {
        const material_cover cover = covers.first[index];
        const Cover_arrival arrival = cover.arrived(held, years);
        const Dual<2> since = max(arrival.front.age, 0.0F);
        const Claim next{since + cover.overgrowth, arrival.front.covered * cover.living(held, since), metal::length(metric_relief(held.site, since.without_unresolved_variance()).slope), index};
        const uint place = fold(Steps<layers>(), 0U, [&](const uint rank, const uint ahead) { return ahead + uint(before[rank].years.value >= next.years.value); });
        return arrival.seen ? collected<layers>([&](const uint rank) { return rank < place ? before[rank] : rank == place ? next : before[rank - 1U]; }) : before;
    });
    const auto grounds = collected<layers>([&](const uint index) {
        const Claim own = claims[index];
        return fold(Steps<layers>(), Cover_territory{}, [&](const uint other, const Cover_territory left) {
            const Claim rival = claims[other];
            const auto parted = [&]() -> Cover_territory {
                const Dual<2> sooner = own.years - rival.years;
                return {left.share * (1.0F - rival.living * positive_share(-sooner)), min(left.seam, sooner * safe_div(1.0F, own.slowness + rival.slowness, 1.0F / FLT_EPSILON))};
            };
            return other != index && rival.living.value > 0.0F ? parted() : left;
        });
    });
    return fold(Steps<layers>(covers.count), held, [&](const uint index, const Surface_state ground) {
        const Claim own = claims[index];
        const auto grown = [&] {
            const material_cover cover = covers.first[own.cover];
            const Dual<2> above = fold(Steps<layers>(), Dual<2>(), [&](const uint other, const Dual<2> sum) { return other > index ? sum + grounds[other].share * claims[other].living : sum; });
            const Dual<2> share = min(grounds[index].share / max(1.0F - above, FLT_EPSILON), 1.0F);
            return cover.laid(ground, cover.arrived(held, years), held.constituent + 1U + own.cover, {share, grounds[index].seam});
        };
        return own.years.value > -0x1p39F && grounds[index].share.value > 0.0F ? grown() : ground;
    });
}

#endif
