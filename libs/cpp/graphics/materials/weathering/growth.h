#pragma once

#include "fronts.h"
#include "../../shading/primitives.h"
#include "../stage.h"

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
    float patch PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Size of the largest place that ages, dries or closes alike, smaller ones differing as much down to 1/128 of it, 0 for none") USUAL(0.02F, 0.5F);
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
    STAGE
} material_growth;

static_assert(sizeof(material_matter) == 104U && sizeof(material_crust) == 52U && sizeof(material_growth) == 296U);

#ifdef __METAL_VERSION__

#include "../../shading/color.h"
#include "../../shading/pigment.h"

struct Mottle {
    float ageing;
    float drying;
    float closing;
};

struct Deposit {
    Dual<2> depth;
    float age;
    Mottle mottle;
    float mound;

    auto worn(const float loss) const -> Deposit { return {max(depth - loss, 0.0F), age, mottle, mound}; }
};

struct Swelling {
    Dual<2> extent;
    Dual<2> inward;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto settled(const Dual<2> grown, const Dual<2> limit) -> Dual<2> {
    const float reach = safe_div(grown.value, limit.value, 1.0F / FLT_EPSILON);
    const float left = metal::exp(-reach);
    return grown.mapped(limit.value * (1.0F - left), left) + limit.mapped(0.0F, 1.0F - left * (1.0F + reach));
}

static inline auto domed(const Dual<2> inward) -> Dual<2> {
    const Dual<2> across = saturate(inward);
    return across * (2.0F - across);
}

static inline auto swollen(const Front site, const float largest) -> Swelling {
    const Dual<2> extent = settled(max(site.depth, 0.0F) + site.radius, largest);
    return {extent, saturate((extent - site.radius) / max(extent, FLT_EPSILON)) * site.covered};
}

static inline auto reached(const float years, const float time, const float place, const float separation) -> float {
    const float share = metal::clamp(1.0F - metal::exp(-safe_div(metal::max(years, 0.0F), time)), FLT_EPSILON, 1.0F - FLT_EPSILON);
    return time > 0.0F ? normal_survival(-normal_quantile(share) * metal::sqrt(1.0F + separation * separation) - separation * place) : 0.0F;
}

static inline auto crusted(const material_crust crust, const material_fronts fronts, const Surface_state held, const Dual<2> age, const Deposit under) -> Deposit {
    const Front site = fronts.within(crust.sites, 3U)(held, age);
    const Swelling mound = swollen(site, 0.5F * site.size);
    const Dual<2> dome = settled(mound.extent * crust.relief, under.depth * crust.gathering) * domed(mound.inward);
    const float inside = domed(mound.inward).value;
    const Dual<2> crumb = crust.crystal > 0.0F ? unit_fields(held.site, crust.crystal, growth_hurst, branch(fronts.seed, 4U))[0] * noise_visibility(held.site.footprint() / crust.crystal) : Dual<2>();
    const Unit_fields places = crust.patch > 0.0F ? unit_fields<8U>(held.site, crust.patch, 0.0F, branch(fronts.seed, 6U)) : Unit_fields{};
    const Dual<2> richness = places[0] * (crust.variation * M_SQRT1_2_F);
    const float skin = crust.renewal > 0.0F ? settled(under.age, crust.renewal).value : under.age;
    const float drawn = crust.variation * M_SQRT1_2_F * normal_quantile(metal::mix(0.5F, site.draws.z, inside));
    const Dual<2> thinned = settled(under.depth, crust.crystal * crust.crumble) * (exp(richness) - 1.0F);
    const Dual<2> depth = max(under.depth + dome + thinned + settled(under.depth, crust.crystal) * crumb * crust.crumble, 0.0F);
    return {depth, metal::mix(skin, metal::max(site.since, 0.0F), inside), {richness.value + drawn, places[1].value, places[2].value - crumb.value}, dome.value};
}

static inline auto laid(const metal_surface_properties host, const material_matter matter, const Deposit layer) -> metal_surface_properties {
    constexpr float air = 1.0F;
    constexpr float micrometers = 1.0E+6F;
    const float depth = layer.depth.value;
    const auto covered = [&] {
        const float years = layer.age * metal::exp(layer.mottle.ageing);
        const float turned = 1.0F - metal::exp(-safe_div(metal::max(years, 0.0F), matter.turning));
        const float dried = turned * reached(years, matter.drying, layer.mottle.drying, matter.separation);
        const float closed = 1.0F - (1.0F - reached(years, matter.sealing, layer.mottle.closing, matter.separation)) * metal::exp(-safe_div(layer.mound, matter.burial));
        const material_tone tone = matter.fresh.turned(matter.aged, turned).turned(matter.dried, dried).turned(matter.sealed, closed);
        const Pigment film = Pigment::from(metal_colorant{{tone.color, matter.scattering}, 1.0F}, air) * depth;
        const float3 through = metal::saturate((film * 2.0F).direct().color());
        const float shown = metal::max3(through.x, through.y, through.z);
        const float3 ground = host.base.rgb * (host.base.a * (1.0F - host.conductor.a));
        const float3 color = metal::saturate(safe_div(film.over(Band_spectrum::reflecting(ground)).color(), float3(1.0F - host.conductor.a * shown)));
        const auto cover = with<&metal_surface_properties::diffuse_roughness, &metal_surface_properties::ior, &metal_surface_properties::opacity, &metal_surface_properties::thickness, &metal_surface_properties::thin_wall, &metal_surface_properties::fuzz>(
            dielectric_surface(color, tone.roughness), 1.0F, metal::mix(matter.ior, air, matter.porosity), host.opacity, host.thickness, host.thin_wall, float4(color, matter.fuzz));
        const auto filmed = host.film_weight > 0.0F ? host : with<&metal_surface_properties::film_weight, &metal_surface_properties::film_thickness, &metal_surface_properties::film_ior>(host, 1.0F - matter.porosity, micrometers * depth, matter.ior);
        const auto veiled = with<&metal_surface_properties::base, &metal_surface_properties::conductor>(filmed, cover.base, host.conductor * float4(safe_div(through, float3(shown)), 1.0F));
        return phase_mixed(veiled, cover, metal::saturate(1.0F - shown));
    };
    return depth > 0.0F ? covered() : host;
}

static inline auto stained(const Surface_state held, const material_matter matter, const Dual<2> depth) -> Surface_state {
    return depth.value * matter.scattering > FLT_EPSILON ? held.with<&Surface_state::surface>(laid(held.surface, matter, {depth, 0.0F, {}, 0.0F})) : held;
}

inline auto material_growth::operator()(const Surface_state held) const -> Surface_state {
    const auto grown = [&] {
        const Front front = fronts(held, age);
        const Dual<2> since = max(front.age, 0.0F);
        const Dual<2> progress = building > 0.0F ? settled(since, building) * (1.0F / building) : Dual<2>(1.0F);
        const Dual<2> edge = width > 0.0F ? saturate(1.0F - max(front.depth, 0.0F) * (1.0F / width)) : Dual<2>();
        const Dual<2> left = lifetime > 0.0F ? exp(-max(since * (1.0F / lifetime) - 1.0F, 0.0F)) : Dual<2>(1.0F);
        const Deposit even{progress * left * (1.0F + edge * edge * rim) * thickness, since.value, {}, 0.0F};
        const Deposit skin = thickness > 0.0F ? crusted(crust, fronts, held, since, even) : even;
        const float wet = soaking * progress.value;
        const auto bleached = [&] { return with<&metal_surface_properties::base>(held.surface, float4(deep_reflectance(absorption_ratio(held.surface.base.rgb) * (1.0F - fading * progress.value), float3(1.0F)), held.surface.base.a)); };
        const metal_surface_properties dry = fading > 0.0F ? bleached() : held.surface;
        const metal_surface_properties host = wet * held.pores > 0.0F ? wetted(dry, held.pores, wet, matter.ior) : dry;
        const Deposit seen = skin.worn(held.surroundings.worn.value);
        const float hidden = front.covered.value * (1.0F - metal::exp(-seen.depth.value * matter.scattering));
        return stained(held, matter, front.beyond(bleed) * stain)
            .replaced(laid(host, matter, seen), front.covered, held.constituent + 1U)
            .raised(skin.depth * front.covered)
            .with<&Surface_state::deposit, &Surface_state::moisture>(metal::max(held.deposit, hidden), metal::max(held.moisture, wet * front.covered.value));
    };
    return age > 0.0F ? grown() : held;
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

// --- [MATTER]

PRESET material_matter material_matter_brochantite = {.fresh = {.color = {0.32F, 0.42F, 0.38F}, .roughness = 0.68F}, .aged = {.color = {0.17F, 0.245F, 0.21F}, .roughness = 0.6F}, .dried = {.color = {0.45F, 0.47F, 0.4F}, .roughness = 0.85F}, .sealed = {.color = {0.13F, 0.2F, 0.21F}, .roughness = 0.5F},
    .turning = 20.0F, .drying = 90.0F, .sealing = 110.0F, .separation = 1.8F, .scattering = 70000.0F, .porosity = 0.4F, .ior = 1.73F};
PRESET material_matter material_matter_cuprite = {.fresh = {.color = {0.17F, 0.042F, 0.016F}, .roughness = 0.34F}, .aged = {.color = {0.07F, 0.022F, 0.012F}, .roughness = 0.28F}, .turning = 6.0F, .scattering = 300000.0F, .porosity = 0.05F, .ior = 2.7F};
PRESET material_matter material_matter_tenorite = {.fresh = {.color = {0.06F, 0.032F, 0.02F}, .roughness = 0.5F}, .aged = {.color = {0.021F, 0.018F, 0.016F}, .roughness = 0.45F}, .turning = 8.0F, .scattering = 150000.0F, .porosity = 0.05F, .ior = 2.7F};
PRESET material_matter material_matter_chalcocite = {.fresh = {.color = {0.09F, 0.05F, 0.05F}, .roughness = 0.35F}, .aged = {.color = {0.022F, 0.02F, 0.024F}, .roughness = 0.3F}, .turning = 2.0F, .scattering = 400000.0F, .porosity = 0.05F, .ior = 2.7F};
PRESET material_matter material_matter_acanthite = {.fresh = {.color = {0.075F, 0.055F, 0.05F}, .roughness = 0.35F}, .aged = {.color = {0.02F, 0.019F, 0.022F}, .roughness = 0.3F}, .turning = 2.0F, .scattering = 400000.0F, .porosity = 0.05F, .ior = 2.9F};
PRESET material_matter material_matter_zincite = {.fresh = {.color = {0.42F, 0.43F, 0.44F}, .roughness = 0.5F}, .aged = {.color = {0.3F, 0.31F, 0.32F}, .roughness = 0.6F}, .turning = 1.0F, .scattering = 60000.0F, .porosity = 0.1F, .ior = 2.0F};
PRESET material_matter material_matter_brass_oxide = {.fresh = {.color = {0.24F, 0.13F, 0.05F}, .roughness = 0.42F}, .aged = {.color = {0.1F, 0.06F, 0.03F}, .roughness = 0.4F}, .turning = 6.0F, .scattering = 120000.0F, .porosity = 0.08F, .ior = 2.35F};

// --- [LIVING]

PRESET material_growth material_growth_moss = {
    .matter = {.fresh = {.color = {0.16F, 0.22F, 0.04F}, .roughness = 0.8F}, .aged = {.color = {0.05F, 0.075F, 0.018F}, .roughness = 0.9F}, .turning = 3.0F, .scattering = 3000.0F, .porosity = 0.9F, .ior = 1.4F, .fuzz = 0.6F},
    .fronts = {.preference = {.facing = {0.0F, -1.5F, 0.5F}, .seam = 2.0F, .pit = 1.5F, .shade = 1.5F, .moisture = 2.0F, .reach = 0.01F, .clustering = 1.0F, .cluster = 0.4F}, .sites = {.spacing = 0.08F, .delay = 30.0F, .speed = 0.008F, .speed_spread = 1.0F, .raggedness = 0.35F, .generations = 4U}, .seed = 1U},
    .crust = {.sites = {.spacing = 0.004F, .delay = 0.5F, .speed = 0.002F, .generations = 3U}, .relief = 0.8F, .gathering = 0.6F, .crystal = 0.0008F, .crumble = 0.35F, .variation = 0.8F, .patch = 0.08F},
    .age = 8.0F, .building = 3.0F, .thickness = 0.006F};

PRESET material_growth material_growth_lichen = {
    .matter = {.fresh = {.color = {0.42F, 0.46F, 0.16F}, .roughness = 0.9F}, .aged = {.color = {0.27F, 0.3F, 0.22F}, .roughness = 0.95F}, .turning = 30.0F, .scattering = 20000.0F, .porosity = 0.4F, .ior = 1.45F},
    .fronts = {.preference = {.shade = -1.0F, .clustering = 0.6F, .cluster = 0.5F}, .sites = {.spacing = 0.07F, .delay = 60.0F, .speed = 0.0006F, .speed_spread = 0.8F, .raggedness = 0.1F, .generations = 3U}, .seed = 2U},
    .crust = {.sites = {.spacing = 0.0014F, .delay = 2.0F, .speed = 0.0004F, .generations = 2U}, .relief = 0.5F, .gathering = 0.7F, .crystal = 0.0002F, .crumble = 0.15F, .variation = 0.5F, .patch = 0.02F},
    .age = 40.0F, .building = 4.0F, .thickness = 0.0005F, .rim = 0.6F, .width = 0.002F, .lifetime = 60.0F, .bleed = 0.0006F, .stain = 0.00003F};

PRESET material_growth material_growth_mold = {
    .matter = {.fresh = {.color = {0.3F, 0.31F, 0.26F}, .roughness = 0.95F}, .aged = {.color = {0.03F, 0.034F, 0.025F}, .roughness = 0.95F}, .turning = 0.08F, .scattering = 40000.0F, .porosity = 0.8F, .ior = 1.4F, .fuzz = 0.3F},
    .fronts = {.preference = {.seam = 1.5F, .pit = 1.0F, .shade = 1.0F, .moisture = 3.0F, .reach = 0.02F, .clustering = 1.4F, .cluster = 0.25F}, .sites = {.spacing = 0.02F, .delay = 1.5F, .speed = 0.012F, .speed_spread = 1.0F, .raggedness = 0.1F, .generations = 4U}, .seed = 3U},
    .crust = {.crystal = 0.0002F, .crumble = 0.1F, .variation = 0.5F, .patch = 0.02F},
    .age = 0.5F, .building = 0.2F, .thickness = 0.00006F, .bleed = 0.0008F, .stain = 0.000004F};

PRESET material_growth material_growth_algae = {
    .matter = {.fresh = {.color = {0.07F, 0.12F, 0.035F}, .roughness = 0.6F}, .aged = {.color = {0.02F, 0.026F, 0.014F}, .roughness = 0.75F}, .turning = 5.0F, .scattering = 30000.0F, .porosity = 0.5F, .ior = 1.4F},
    .fronts = {.preference = {.pit = 1.0F, .shade = 1.0F, .moisture = 2.0F, .runoff = 2.0F, .reach = 0.004F, .clustering = 1.2F, .cluster = 0.5F}, .sites = {.spacing = 0.08F, .delay = 4.0F, .speed = 0.01F, .speed_spread = 1.5F, .raggedness = 0.4F, .generations = 4U}, .drift = {0.0F, 0.05F}, .grain = 0.05F, .wander = 0.002F, .seed = 4U},
    .crust = {.crystal = 0.0005F, .crumble = 0.02F, .variation = 0.6F, .patch = 0.05F},
    .age = 4.0F, .building = 4.0F, .thickness = 0.00004F, .bleed = 0.004F, .stain = 0.000004F};

// --- [WATER]

PRESET material_growth material_growth_damp = {
    .matter = {.ior = 1.333F},
    .fronts = {.preference = {.seam = 2.0F, .moisture = 3.0F, .runoff = 2.0F, .reach = 0.03F, .clustering = 1.0F, .cluster = 0.6F}, .sites = {.spacing = 0.3F, .delay = 1.0F, .speed = 0.15F, .speed_spread = 1.0F, .raggedness = 0.25F, .generations = 2U}, .seed = 5U},
    .age = 0.6F, .building = 0.1F, .soaking = 0.9F};

PRESET material_growth material_growth_efflorescence = {
    .matter = {.fresh = {.color = {0.85F, 0.85F, 0.82F}, .roughness = 0.9F}, .aged = {.color = {0.72F, 0.71F, 0.66F}, .roughness = 0.95F}, .turning = 2.0F, .scattering = 60000.0F, .porosity = 0.7F, .ior = 1.49F, .fuzz = 0.2F},
    .fronts = {.preference = {.seam = 1.5F, .pit = 0.5F, .moisture = 2.0F, .runoff = -2.0F, .reach = 0.008F, .clustering = 1.5F, .cluster = 0.35F}, .sites = {.spacing = 0.06F, .delay = 1.5F, .speed = 0.04F, .speed_spread = 1.5F, .raggedness = 0.5F, .generations = 5U}, .seed = 6U},
    .crust = {.sites = {.spacing = 0.0012F, .delay = 0.5F, .speed = 0.001F, .generations = 2U}, .relief = 0.5F, .gathering = 3.0F, .crystal = 0.0003F, .crumble = 0.3F, .variation = 0.4F, .patch = 0.03F},
    .age = 0.7F, .building = 0.8F, .thickness = 0.00006F, .rim = 2.5F, .width = 0.004F, .bleed = 0.003F, .stain = 0.000002F};

// --- [AIR]

PRESET material_growth material_growth_soot = {
    .matter = {.fresh = {.color = {0.035F, 0.033F, 0.03F}, .roughness = 0.9F}, .aged = {.color = {0.022F, 0.021F, 0.02F}, .roughness = 0.85F}, .turning = 20.0F, .scattering = 40000.0F, .porosity = 0.6F, .ior = 1.52F, .fuzz = 0.1F},
    .fronts = {.preference = {.pit = 1.5F, .shade = 2.5F, .runoff = -4.0F, .reach = 0.01F, .clustering = 1.0F, .cluster = 0.6F}, .sites = {.spacing = 0.05F, .delay = 25.0F, .speed = 0.004F, .speed_spread = 1.0F, .raggedness = 0.45F, .generations = 5U}, .seed = 9U},
    .crust = {.sites = {.spacing = 0.003F, .delay = 20.0F, .speed = 0.0001F, .generations = 3U}, .relief = 0.5F, .gathering = 2.0F, .crystal = 0.0004F, .crumble = 0.25F, .variation = 0.3F, .patch = 0.04F},
    .age = 25.0F, .building = 30.0F, .thickness = 0.0004F, .bleed = 0.006F, .stain = 0.000006F};

PRESET material_growth material_growth_bleaching = {
    .matter = {.ior = 1.0F},
    .fronts = {.preference = {.facing = {0.0F, -1.0F, 0.0F}, .shade = -3.0F, .clustering = 0.2F, .cluster = 1.0F}, .sites = {.spacing = 1.0F, .speed = 10.0F}, .seed = 10U},
    .age = 5.0F, .building = 4.0F, .fading = 0.8F};
