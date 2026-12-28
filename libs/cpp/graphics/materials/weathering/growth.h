#pragma once

#include "fronts.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_tone {
    packed_float3 color COLOR("Color of a hiding layer, linear Rec.709");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of its face") USUAL(0.3F, 0.95F);
#ifdef __METAL_VERSION__
    auto turned(const material_tone other, const float share) const -> material_tone { return {metal::mix(float3(color), float3(other.color), share), metal::mix(roughness, other.roughness, share)}; }
#endif
} material_tone;

typedef struct material_matter {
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
} material_matter;

typedef struct material_crust {
    material_sites sites MEANING("Mounds the layer grows in, their growth following that of the layer");
    float relief PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Height of a mound over its radius") USUAL(0.0F, 0.6F);
    float gathering PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Most a mound rises, over the thickness of the layer it draws from") USUAL(0.5F, 4.0F);
    float crystal PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Size of the crumbs on its skin, 0 for none") USUAL(0.0001F, 0.001F);
    float crumble PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Deviation of the height of the crumbs over their size");
    float variation PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Deviation of the logarithm of the age between places and between mounds");
    float patch PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Size of the largest place that ages, dries or closes alike, smaller ones differing as much down to 1/128 of it, 0 for none")
        USUAL(0.02F, 0.5F);
    float renewal PARAMETER(parameter_unit_year, 0.0F, 500.0F, "Time in which rain renews the skin between mounds, 0 where it stays");
} material_crust;

typedef struct ROLE(wear, 0.5F) material_growth {
    material_matter matter MEANING("What grows or settles");
    material_fronts fronts MEANING("Its cause and how it spreads, the dose being years");
    material_crust crust MEANING("Texture of its skin");
    float age PARAMETER(parameter_unit_year, 0.0F, 1000.0F, "Time since the surface was clean, 0 for none");
    float building PARAMETER(parameter_unit_year, 0.0F, 500.0F, "Time in which a place builds up behind the front");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Thickness it settles at") USUAL(0.00001F, 0.01F);
    float rim PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Extra thickness left along the front, over the thickness");
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of that rim");
    float lifetime PARAMETER(parameter_unit_year, 0.0F, 1000.0F, "Time after which the oldest part falls away and leaves a ring, 0 for never");
    float bleed PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance it soaks past the front");
    float stain PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Thickness of what it leaves at the front, thinning out over that distance");
    float soaking PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the pores behind the front that fill with liquid");
    float fading PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the pigment behind the front that light destroys");
    uint32_t reserved;
#ifdef __METAL_VERSION__
    auto over(const Surface_state held, const Dual<2> height) const -> Surface_state;
#endif
    STAGE
} material_growth;

static_assert(sizeof(material_matter) == 104U && sizeof(material_crust) == 52U && sizeof(material_growth) == 296U);

#ifdef __METAL_VERSION__

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/color/pigment.h"

struct Deposit_variation {
    float ageing;
    float drying;
    float closing;
};

struct Deposit {
    Dual<2> depth;
    float age;
    Deposit_variation mottle;
    float mound;

    auto hiding(const material_matter matter) const -> float { return shading::removed_share(depth.value * matter.scattering); }

    auto worn(const Dual<2> loss) const -> Deposit {
        const Dual<2> left = max(depth - loss, 0.0F);
        return {left, age, mottle, mound * safe_div(left.value, depth.value)};
    }

    auto laid(const Surface_state held, const material_matter matter, const Dual<2> area) const -> Surface_state {
        const Dual<2> hidden = area * saturated_share(depth * matter.scattering);
        return held.raised(depth * area)
            .with<&Surface_state::deposit, &Surface_state::pores, &Surface_state::glint_density>(
                held.deposit + (1.0F - held.deposit) * hidden.value, mix(held.pores, matter.porosity, hidden), held.glint_density * (1.0F - hidden.value));
    }
};

struct Front_extent {
    Dual<2> extent;
    Dual<2> inward;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DEPOSITION]

static inline auto saturating_growth(const Dual<2> grown, const Dual<2> limit) -> Dual<2> {
    const float reach = safe_div(grown.value, limit.value, 1.0F / FLT_EPSILON);
    const float left = metal::exp(-reach);
    const float taken = shading::removed_share(reach, left);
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
    const float share = metal::clamp(shading::removed_share(safe_div(metal::max(years, 0.0F), time)), FLT_EPSILON, 1.0F - FLT_EPSILON);
    return time > 0.0F ? normal_survival(-normal_quantile(share) * metal::sqrt(1.0F + separation * separation) - separation * place) : 0.0F;
}

static inline auto grow_crust(const material_crust crust, const material_fronts fronts, const Surface_state held, const Dual<2> age, const Deposit under) -> Deposit {
    const Front site = fronts.within(crust.sites, 3U)(held, age);
    const Front_extent mound = sample_front_extent(site, 0.5F * site.size);
    const Dual<2> inside = domed(mound.inward);
    const Dual<2> dome = saturating_growth(mound.extent * crust.relief, under.depth * crust.gathering) * inside;
    const Dual<2> crumb = crust.crystal > 0.0F ? unit_fields(held.site, crust.crystal, growth_hurst, branch(fronts.seed, 4U))[0] * noise_visibility(held.site.footprint() / crust.crystal) : Dual<2>();
    const Unit_fields places = crust.patch > 0.0F ? unit_fields<8U>(held.site, crust.patch, 0.0F, branch(fronts.seed, 6U)) : Unit_fields{};
    const Dual<2> richness = places[0] * (crust.variation * M_SQRT1_2_F);
    const float skin = crust.renewal > 0.0F ? saturating_growth(under.age, crust.renewal).value : under.age;
    const float drawn = crust.variation * M_SQRT1_2_F * normal_quantile(metal::mix(0.5F, site.draws.z, inside.value));
    const Dual<2> thinned = saturating_growth(under.depth, crust.crystal * crust.crumble) * (exp(richness) - 1.0F);
    const Dual<2> depth = max(under.depth + dome + thinned + saturating_growth(under.depth, crust.crystal) * crumb * crust.crumble, 0.0F);
    return {depth, metal::mix(skin, metal::max(site.since, 0.0F), inside.value), {richness.value + drawn, places[1].value, places[2].value - crumb.value}, dome.value};
}

// --- [APPEARANCE]

static inline auto shade_deposit(const metal_surface_properties host, const material_matter matter, const Deposit layer, const Band_spectrum reflected = 1.0F) -> metal_surface_properties {
    constexpr float air = 1.0F;
    constexpr float micrometers = 1.0e+6F;
    const float depth = layer.depth.value;
    const auto covered = [&] {
        const float years = layer.age * metal::exp(layer.mottle.ageing);
        const float turned = shading::removed_share(safe_div(metal::max(years, 0.0F), matter.turning));
        const float dried = turned * phase_progress(years, matter.drying, layer.mottle.drying, matter.separation);
        const float closed = 1.0F - (1.0F - phase_progress(years, matter.sealing, layer.mottle.closing, matter.separation)) * metal::exp(-safe_div(layer.mound, matter.burial));
        const material_tone tone = matter.fresh.turned(matter.aged, turned).turned(matter.dried, dried).turned(matter.sealed, closed);
        const Pigment film = Pigment::from(metal_colorant{{tone.color, matter.scattering}, 1.0F}, air) * depth;
        const float3 through = (film * 2.0F).direct().color(reflected);
        const float shown = metal::max3(through.x, through.y, through.z);
        const float3 ground = host.base.rgb * (host.base.a * (1.0F - host.conductor.a));
        const float3 color = metal::saturate(safe_div(film.over(Band_spectrum::reflecting(ground)).color(), float3(1.0F - host.conductor.a * shown)));
        const auto cover = with<&metal_surface_properties::diffuse_roughness,
            &metal_surface_properties::ior,
            &metal_surface_properties::opacity,
            &metal_surface_properties::thickness,
            &metal_surface_properties::thin_wall,
            &metal_surface_properties::fuzz>(
            dielectric_surface(color, tone.roughness), 1.0F, metal::mix(matter.ior, air, matter.porosity), host.opacity, host.thickness, host.thin_wall, float4(color, matter.fuzz));
        const auto filmed = host.film_weight > 0.0F ? host
                                                    : with<&metal_surface_properties::film_weight, &metal_surface_properties::film_thickness, &metal_surface_properties::film_ior>(
                                                          host, 1.0F - matter.porosity, micrometers * depth, matter.ior);
        const auto veiled = with<&metal_surface_properties::base, &metal_surface_properties::conductor>(filmed, cover.base, host.conductor * float4(safe_div(through, float3(shown)), 1.0F));
        return phase_mixed(veiled, cover, metal::saturate(1.0F - shown));
    };
    return depth > 0.0F ? covered() : host;
}

static inline auto stained(const Surface_state held, const material_matter matter, const Dual<2> depth) -> Surface_state {
    return depth.value * matter.scattering > FLT_EPSILON ? held.with<&Surface_state::surface>(shade_deposit(held.surface, matter, {depth, 0.0F, {}, 0.0F})) : held;
}

// --- [GROWTH]

inline auto material_growth::operator()(const Surface_state held) const -> Surface_state { return over(held, held.height); }

inline auto material_growth::over(const Surface_state held, const Dual<2> height) const -> Surface_state {
    const auto grown = [&] {
        const Front front = fronts(held.with<&Surface_state::height>(height), age);
        const Dual<2> since = max(front.age, 0.0F);
        const Dual<2> progress = building > 0.0F ? saturating_growth(since, building) * (1.0F / building) : Dual<2>(1.0F);
        const Dual<2> edge = width > 0.0F ? saturate(1.0F - max(front.depth, 0.0F) * (1.0F / width)) : Dual<2>();
        const Dual<2> left = lifetime > 0.0F ? exp(-max(since * (1.0F / lifetime) - 1.0F, 0.0F)) : Dual<2>(1.0F);
        const Deposit even{progress * left * (1.0F + edge * edge * rim) * thickness, since.value, {}, 0.0F};
        const Deposit skin = thickness > 0.0F ? grow_crust(crust, fronts, held, since, even) : even;
        const float wet = soaking * progress.value;
        const auto bleached = [&] {
            return with<&metal_surface_properties::base>(
                held.surface, float4(deep_reflectance(absorption_ratio(held.surface.base.rgb) * (1.0F - fading * progress.value), float3(1.0F)), held.surface.base.a));
        };
        const metal_surface_properties dry = fading > 0.0F ? bleached() : held.surface;
        const metal_surface_properties host = wet * held.pores.value > 0.0F ? wetted(dry, held.pores.value, wet, matter.ior) : dry;
        const Deposit seen = skin.worn(held.surroundings.worn);
        const Surface_state stained_host = stained(held, matter, front.beyond(bleed) * stain);
        const Surface_state coated = stained_host.replaced(shade_deposit(host, matter, seen), front.covered, held.constituent + 1U);
        return seen.laid(coated, matter, front.covered).with<&Surface_state::moisture>(max(held.moisture.field(), soaking * progress * front.covered));
    };
    return age > 0.0F ? grown() : held;
}

#endif
