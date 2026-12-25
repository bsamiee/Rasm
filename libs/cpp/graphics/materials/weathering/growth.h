#pragma once

#include "fronts.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_matter {
    simd_float4 fresh COLOR("Color of a hiding layer as it forms, linear Rec.709");
    simd_float4 aged COLOR("Color it turns to");
    float turning PARAMETER(parameter_unit_year, 0.0F, 500.0F, "Time in which it turns, 0 where it stays");
    float burial PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height of a mound whose core turns as its turning time does, as it shuts out air, 0 for none") USUAL(0.00005F, 0.001F);
    float scattering PARAMETER(parameter_unit_per_meter, 0.0F, 1000000.0F, "Light turned back per meter of layer, which sets the thickness that hides what lies beneath") USUAL(2000.0F, 500000.0F);
    float porosity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the layer that is open");
    simd_float2 roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness as it forms and once it has turned");
    float ior PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Refractive index of the solid");
    float fuzz PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the layer that stands up as fibers or loose dust");
} material_matter;

typedef struct material_crust {
    material_sites sites MEANING("Mounds the layer grows in, their growth following that of the layer");
    float relief PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Height of a mound over its radius") USUAL(0.0F, 0.6F);
    float gathering PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Most a mound rises, over the thickness of the layer it draws from") USUAL(0.5F, 4.0F);
    float crystal PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Size of the crumbs on its skin, 0 for none") USUAL(0.0001F, 0.001F);
    float crumble PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Deviation of the height of the crumbs over their size");
    float variation PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Deviation of the logarithm of the age between crumbs and between mounds");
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
    float stain PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Thickness of what it leaves there");
    float soaking PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the pores behind the front that fill with liquid");
    float fading PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the pigment behind the front that light destroys");
    uint32_t reserved[3];
    STAGE
} material_growth;

static_assert(sizeof(material_matter) == 64U && sizeof(material_crust) == 44U && sizeof(material_growth) == 256U);

#ifdef __METAL_VERSION__

#include "../../shading/color.h"
#include "../../shading/pigment.h"

struct Deposit {
    Dual<2> depth;
    float age;
    float tone;
    float mound;

    auto worn(const float loss) const -> Deposit { return {max(depth - loss, 0.0F), age, tone, mound}; }

    auto within(const float inside, const float stain) const -> Deposit { return {depth * inside + stain * (1.0F - inside), age, tone, mound * inside}; }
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

static inline auto crusted(const material_crust crust, const material_fronts fronts, const Surface_state held, const Dual<2> age, const Deposit under) -> Deposit {
    const Front site = crust.sites.spacing > 0.0F ? fronts.within(crust.sites, 3U)(held, age) : Front{};
    const Swelling mound = swollen(site, 0.5F * site.size);
    const Dual<2> dome = settled(mound.extent * crust.relief, under.depth * crust.gathering) * domed(mound.inward);
    const float inside = domed(mound.inward).value;
    const Dual<2> crumb = crust.crystal > 0.0F ? unit_fields(held.site, crust.crystal, growth_hurst, branch(fronts.seed, 4U))[0] : Dual<2>();
    const float skin = crust.renewal > 0.0F ? settled(under.age, crust.renewal).value : under.age;
    const float draw = normal_quantile(metal::mix(0.5F, site.draws.z, inside));
    const Dual<2> depth = max(under.depth + dome + settled(under.depth, crust.crystal) * crumb * crust.crumble, 0.0F);
    return {depth, metal::mix(skin, metal::max(site.age.value, 0.0F), inside), M_SQRT1_2_F * crust.variation * (crumb.value + draw), dome.value};
}

static inline auto laid(const metal_surface_properties host, const material_matter matter, const Deposit layer) -> metal_surface_properties {
    constexpr float air = 1.0F;
    constexpr float micrometers = 1.0E+6F;
    const float depth = layer.depth.value;
    const auto covered = [&] {
        const float turned = 1.0F - metal::exp(-safe_div(metal::max(layer.age, 0.0F) * metal::exp(layer.tone), matter.turning) - safe_div(layer.mound, matter.burial));
        const Pigment film = Pigment::from(metal_colorant{{metal::mix(matter.fresh.rgb, matter.aged.rgb, turned), matter.scattering}, 1.0F}, air) * depth;
        const float3 through = metal::saturate(film.direct().color());
        const float shown = rec709_luma(through);
        const float3 ground = host.base.rgb * (host.base.a * (1.0F - host.conductor.a));
        const float3 color = metal::saturate(safe_div(film.over(Band_spectrum::reflecting(ground)).color(), float3(1.0F - host.conductor.a * shown)));
        auto cover = dielectric_surface(color, metal::mix(matter.roughness.x, matter.roughness.y, turned));
        cover.ior = metal::mix(matter.ior, air, matter.porosity);
        cover.diffuse_roughness = 1.0F;
        cover.fuzz = float4(color, matter.fuzz);
        cover.opacity = host.opacity;
        cover.thickness = host.thickness;
        cover.thin_wall = host.thin_wall;
        const bool filmed = host.film_weight > 0.0F;
        auto veiled = host;
        veiled.base = cover.base;
        veiled.conductor.rgb *= safe_div(through, float3(shown), float3(1.0F));
        veiled.film_weight = filmed ? host.film_weight : 1.0F - matter.porosity;
        veiled.film_thickness = filmed ? host.film_thickness : micrometers * depth;
        veiled.film_ior = filmed ? host.film_ior : matter.ior;
        return phase_mixed(veiled, cover, metal::saturate(1.0F - shown));
    };
    return depth > 0.0F ? covered() : host;
}

static inline auto faded(const metal_surface_properties host, const float share) -> metal_surface_properties {
    metal_surface_properties next = host;
    next.base.rgb = deep_reflectance(absorption_ratio(host.base.rgb) * (1.0F - share), float3(1.0F));
    return next;
}

inline auto material_growth::operator()(const Surface_state held) const -> Surface_state {
    const auto grown = [&] {
        const Front front = fronts(held, age);
        const Dual<2> since = max(front.age, 0.0F);
        const Dual<2> progress = building > 0.0F ? settled(since, building) * (1.0F / building) : Dual<2>(1.0F);
        const Dual<2> edge = width > 0.0F ? saturate(1.0F - max(front.depth, 0.0F) * (1.0F / width)) : Dual<2>();
        const Dual<2> left = lifetime > 0.0F ? exp(-max(since * (1.0F / lifetime) - 1.0F, 0.0F)) : Dual<2>(1.0F);
        const Deposit even{progress * left * (1.0F + edge * edge * rim) * thickness, since.value, 0.0F, 0.0F};
        const Deposit skin = thickness > 0.0F ? crusted(crust, fronts, held, since, even) : even;
        const Dual<2> share = 1.0F - (1.0F - front.covered) * (1.0F - front.beyond(bleed));
        const float wet = soaking * progress.value;
        const metal_surface_properties dry = fading > 0.0F ? faded(held.surface, fading * progress.value) : held.surface;
        const metal_surface_properties host = wet * held.pores > 0.0F ? wetted(dry, held.pores, wet, matter.ior) : dry;
        const Deposit seen = skin.within(safe_div(front.covered.value, share.value), stain).worn(held.surroundings.worn.value);
        const float hidden = share.value * (1.0F - metal::exp(-seen.depth.value * matter.scattering));
        return held.replaced(laid(host, matter, seen), share, held.constituent + 1U)
            .raised(skin.depth * front.covered)
            .with<&Surface_state::deposit, &Surface_state::moisture>(metal::max(held.deposit, hidden), metal::max(held.moisture, wet * share.value));
    };
    return age > 0.0F ? grown() : held;
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

// --- [MATTER]

PRESET material_matter material_matter_brochantite = {.fresh = {0.32F, 0.42F, 0.38F, 1.0F}, .aged = {0.17F, 0.225F, 0.2F, 1.0F}, .turning = 20.0F, .scattering = 70000.0F, .porosity = 0.4F, .roughness = {0.68F, 0.6F}, .ior = 1.73F};

// --- [LIVING]

PRESET material_growth material_growth_moss = {
    .matter = {.fresh = {0.16F, 0.22F, 0.04F, 1.0F}, .aged = {0.05F, 0.075F, 0.018F, 1.0F}, .turning = 3.0F, .scattering = 3000.0F, .porosity = 0.9F, .roughness = {0.8F, 0.9F}, .ior = 1.4F, .fuzz = 0.6F},
    .fronts = {.preference = {.facing = {0.0F, -1.5F, 0.5F}, .seam = 2.0F, .pit = 1.5F, .shade = 1.5F, .moisture = 2.0F, .reach = 0.01F, .clustering = 1.0F, .cluster = 0.4F}, .spacing = 0.08F, .delay = 30.0F, .speed = 0.008F, .speed_spread = 1.0F, .raggedness = 0.35F, .seed = 1U, .generations = 4U},
    .crust = {.sites = {.spacing = 0.004F, .delay = 0.5F, .speed = 0.002F, .generations = 3U}, .relief = 0.8F, .gathering = 0.6F, .crystal = 0.0008F, .crumble = 0.35F, .variation = 0.8F},
    .age = 8.0F, .building = 3.0F, .thickness = 0.006F};

PRESET material_growth material_growth_lichen = {
    .matter = {.fresh = {0.42F, 0.46F, 0.16F, 1.0F}, .aged = {0.27F, 0.3F, 0.22F, 1.0F}, .turning = 30.0F, .scattering = 20000.0F, .porosity = 0.4F, .roughness = {0.9F, 0.95F}, .ior = 1.45F},
    .fronts = {.preference = {.shade = -1.0F, .clustering = 0.6F, .cluster = 0.5F}, .spacing = 0.07F, .delay = 60.0F, .speed = 0.0006F, .speed_spread = 0.8F, .raggedness = 0.1F, .seed = 2U, .generations = 3U},
    .crust = {.sites = {.spacing = 0.0014F, .delay = 2.0F, .speed = 0.0004F, .generations = 2U}, .relief = 0.5F, .gathering = 0.7F, .crystal = 0.0002F, .crumble = 0.15F, .variation = 0.5F},
    .age = 40.0F, .building = 4.0F, .thickness = 0.0005F, .rim = 0.6F, .width = 0.002F, .lifetime = 60.0F, .bleed = 0.0006F, .stain = 0.00003F};

PRESET material_growth material_growth_mold = {
    .matter = {.fresh = {0.3F, 0.31F, 0.26F, 1.0F}, .aged = {0.03F, 0.034F, 0.025F, 1.0F}, .turning = 0.08F, .scattering = 40000.0F, .porosity = 0.8F, .roughness = {0.95F, 0.95F}, .ior = 1.4F, .fuzz = 0.3F},
    .fronts = {.preference = {.seam = 1.5F, .pit = 1.0F, .shade = 1.0F, .moisture = 3.0F, .reach = 0.02F, .clustering = 1.4F, .cluster = 0.25F}, .spacing = 0.02F, .delay = 1.5F, .speed = 0.012F, .speed_spread = 1.0F, .raggedness = 0.1F, .seed = 3U, .generations = 4U},
    .crust = {.crystal = 0.0002F, .crumble = 0.1F, .variation = 0.5F},
    .age = 0.5F, .building = 0.2F, .thickness = 0.00006F, .bleed = 0.0008F, .stain = 0.000004F};

PRESET material_growth material_growth_algae = {
    .matter = {.fresh = {0.07F, 0.12F, 0.035F, 1.0F}, .aged = {0.02F, 0.026F, 0.014F, 1.0F}, .turning = 5.0F, .scattering = 30000.0F, .porosity = 0.5F, .roughness = {0.6F, 0.75F}, .ior = 1.4F},
    .fronts = {.preference = {.pit = 1.0F, .shade = 1.0F, .moisture = 2.0F, .runoff = 2.0F, .reach = 0.004F, .clustering = 1.2F, .cluster = 0.5F}, .spacing = 0.08F, .delay = 4.0F, .speed = 0.01F, .speed_spread = 1.5F, .drift = {0.0F, 0.05F}, .raggedness = 0.4F, .grain = 0.05F, .wander = 0.002F, .seed = 4U, .generations = 4U},
    .crust = {.crystal = 0.0005F, .crumble = 0.02F, .variation = 0.6F},
    .age = 4.0F, .building = 4.0F, .thickness = 0.00004F, .bleed = 0.004F, .stain = 0.000004F};

// --- [WATER]

PRESET material_growth material_growth_damp = {
    .matter = {.ior = 1.333F},
    .fronts = {.preference = {.seam = 2.0F, .moisture = 3.0F, .runoff = 2.0F, .reach = 0.03F, .clustering = 1.0F, .cluster = 0.6F}, .spacing = 0.3F, .delay = 1.0F, .speed = 0.15F, .speed_spread = 1.0F, .raggedness = 0.25F, .seed = 5U, .generations = 2U},
    .age = 0.6F, .building = 0.1F, .soaking = 0.9F};

PRESET material_growth material_growth_efflorescence = {
    .matter = {.fresh = {0.85F, 0.85F, 0.82F, 1.0F}, .aged = {0.72F, 0.71F, 0.66F, 1.0F}, .turning = 2.0F, .scattering = 60000.0F, .porosity = 0.7F, .roughness = {0.9F, 0.95F}, .ior = 1.49F, .fuzz = 0.2F},
    .fronts = {.preference = {.seam = 1.5F, .pit = 0.5F, .moisture = 2.0F, .runoff = -2.0F, .reach = 0.008F, .clustering = 1.5F, .cluster = 0.35F}, .spacing = 0.06F, .delay = 1.5F, .speed = 0.04F, .speed_spread = 1.5F, .raggedness = 0.5F, .seed = 6U, .generations = 5U},
    .crust = {.sites = {.spacing = 0.0012F, .delay = 0.5F, .speed = 0.001F, .generations = 2U}, .relief = 0.5F, .gathering = 3.0F, .crystal = 0.0003F, .crumble = 0.3F, .variation = 0.4F},
    .age = 0.7F, .building = 0.8F, .thickness = 0.00006F, .rim = 2.5F, .width = 0.004F, .bleed = 0.003F, .stain = 0.000002F};

PRESET material_growth material_growth_lime_runs = {
    .matter = {.fresh = {0.78F, 0.77F, 0.72F, 1.0F}, .aged = {0.5F, 0.48F, 0.42F, 1.0F}, .turning = 12.0F, .scattering = 25000.0F, .porosity = 0.2F, .roughness = {0.6F, 0.7F}, .ior = 1.59F},
    .fronts = {.preference = {.seam = 2.5F, .runoff = 2.0F, .reach = 0.006F, .clustering = 1.0F, .cluster = 0.5F}, .spacing = 0.12F, .delay = 20.0F, .speed = 0.0012F, .speed_spread = 1.5F, .drift = {0.0F, 0.06F}, .raggedness = 0.2F, .grain = 0.04F, .wander = 0.0015F, .seed = 7U, .generations = 3U},
    .crust = {.sites = {.spacing = 0.004F, .delay = 4.0F, .speed = 0.0006F, .generations = 2U}, .relief = 0.3F, .gathering = 1.0F, .crystal = 0.0004F, .crumble = 0.05F, .variation = 0.4F},
    .age = 6.0F, .building = 3.0F, .thickness = 0.0006F, .rim = 1.0F, .width = 0.0015F, .bleed = 0.002F, .stain = 0.00001F};

PRESET material_growth material_growth_copper_runs = {
    .matter = material_matter_brochantite,
    .fronts = {.preference = {.seam = 3.0F, .runoff = 2.0F, .reach = 0.006F, .clustering = 0.8F, .cluster = 0.4F}, .spacing = 0.15F, .delay = 15.0F, .speed = 0.002F, .speed_spread = 1.0F, .drift = {0.0F, 0.08F}, .raggedness = 0.3F, .grain = 0.05F, .wander = 0.001F, .seed = 8U, .generations = 3U},
    .crust = {.crystal = 0.0004F, .crumble = 0.01F, .variation = 0.4F},
    .age = 10.0F, .building = 12.0F, .thickness = 0.000012F, .bleed = 0.005F, .stain = 0.0000015F};

// --- [AIR]

PRESET material_growth material_growth_soot = {
    .matter = {.fresh = {0.035F, 0.033F, 0.03F, 1.0F}, .aged = {0.022F, 0.021F, 0.02F, 1.0F}, .turning = 20.0F, .scattering = 40000.0F, .porosity = 0.6F, .roughness = {0.9F, 0.85F}, .ior = 1.52F, .fuzz = 0.1F},
    .fronts = {.preference = {.pit = 1.5F, .shade = 2.5F, .runoff = -4.0F, .reach = 0.01F, .clustering = 1.0F, .cluster = 0.6F}, .spacing = 0.05F, .delay = 25.0F, .speed = 0.004F, .speed_spread = 1.0F, .raggedness = 0.45F, .seed = 9U, .generations = 5U},
    .crust = {.sites = {.spacing = 0.003F, .delay = 20.0F, .speed = 0.0001F, .generations = 3U}, .relief = 0.5F, .gathering = 2.0F, .crystal = 0.0004F, .crumble = 0.25F, .variation = 0.3F},
    .age = 25.0F, .building = 30.0F, .thickness = 0.0004F, .bleed = 0.006F, .stain = 0.000006F};

PRESET material_growth material_growth_bleaching = {
    .matter = {.ior = 1.0F},
    .fronts = {.preference = {.facing = {0.0F, -1.0F, 0.0F}, .shade = -3.0F, .clustering = 0.2F, .cluster = 1.0F}, .spacing = 1.0F, .speed = 10.0F, .seed = 10U},
    .age = 5.0F, .building = 4.0F, .fading = 0.8F};
