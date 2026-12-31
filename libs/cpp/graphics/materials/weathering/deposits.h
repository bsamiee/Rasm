#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/materials/aggregates/marks.h"
#include "graphics/materials/fibers/strands.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"

#include "fronts.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#include "graphics/shading/surfaces/sheets.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(age) material_tone {
    packed_float3 color COLOR("Color of a hiding layer, linear Rec.709");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of its face") USUAL(0.3F, 0.95F);
#ifdef __METAL_VERSION__
    auto turned(const material_tone other, const float share) const -> material_tone { return {pigment_mix(float3(color), float3(other.color), share), metal::mix(roughness, other.roughness, share)}; }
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
    float scattering PARAMETER(parameter_unit_per_meter,
        0.0F,
        1000000.0F,
        "Light turned back per meter of layer, which sets the thickness that hides what lies beneath: the shadow a kilogram casts times the weight of a cubic meter") USUAL(2000.0F, 500000.0F);
    float porosity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the layer that is open");
    float ior PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Refractive index of the solid");
    float fuzz PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the layer that stands up as fibers or loose dust");
    float loose PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of it that lies loose for the next wipe, wind or storm to take, the rest holding to the face. Dust is all loose");
#ifdef __METAL_VERSION__
    auto tone(const struct Deposit layer) const -> material_tone;

    auto hemmed(const material_tone margin, const float share) const -> material_deposit {
        return with<&material_deposit::fresh, &material_deposit::aged, &material_deposit::dried, &material_deposit::sealed>(
            *this, fresh.turned(margin, share), aged.turned(margin, share), dried.turned(margin, share), sealed.turned(margin, share));
    }

    MEANING("The same matter where a pixel shows but a share of the spread between places, its borders softer by the rest") auto parted(const float seen) const -> material_deposit {
        return with<&material_deposit::separation>(*this, separation * metal::sqrt(seen / (1.0F + separation * separation * (1.0F - seen))));
    }

    [[gnu::always_inline]] auto face(const material_tone shown) const -> shading_surface_properties {
        return with<&shading_surface_properties::diffuse_roughness, &shading_surface_properties::ior, &shading_surface_properties::fuzz>(
            dielectric_surface(float3(shown.color), shown.roughness), 1.0F, metal::mix(ior, 1.0F, porosity), float4(float3(shown.color), fuzz));
    }
#endif
} material_deposit;

typedef struct ROLE(wear, 0.3F) SUBJECT(age) material_dust {
    material_deposit matter MEANING("Its grains, the air between them and the shadow they cast");
    material_marks specks MEANING("Grains of dust. Their share is the fraction gathered in specks, the rest too fine to tell apart");
    float fall PARAMETER(parameter_unit_milligram_per_square_meter_day, 0.0F, 100000.0F, "Dust that settles in a day on a level face: 3 in a clean room, 350 by a works") USUAL(1.0F, 400.0F);
    float years PARAMETER(parameter_unit_year, 0.0F, 1000.0F, "Time since the face was last cleaned") USUAL(0.01F, 10.0F);
    float rains PARAMETER(parameter_unit_one, 0.0F, 366.0F, "Days of rain in a year") USUAL(0.0F, 180.0F);
    float washed PARAMETER(parameter_unit_one,
        0.0F,
        1.0F,
        "Share of the layer such a day takes from the face as it stands, each millimeter leaving half: 0.98 for 5.5 mm, 0 under shelter. A field shows where rain blew in");
    float blown PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Times a year the wind takes as much as lies there, 0 indoors and near 70 on an open roof") USUAL(0.0F, 70.0F);
    packed_float3 up PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Direction that was up while it settled, out of the face for a piece that lay flat, 0 for the way the object stands");
    float settling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Dust clings everywhere alike at 0 and lies on what faces up into open sky at 1");
    material_loss_sizes sizes MEANING("Scales and crowding of the dust left on the ground");
    material_preference preference MEANING("Where more of it stays, as in hollows, on grease or on a damp face. The mean of rich and poor places keeps to the fall");
    material_strands lint MEANING("Fibers that fall with it, their density that of a year. Rain and wind take them one by one");
    uint32_t seed SEED("Draw of the dust");
    STAGE
} material_dust;

typedef struct ROLE(wear, 0.1F) SUBJECT(age) material_wiping {
    material_guide path PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Distance from the middle of the way a finger, a cloth or a brush went, nothing wiped where it follows no field");
    float width PARAMETER(parameter_unit_meter, 0.0001F, 10.0F, "Width it wiped, 0.013 for a fingertip and 0.1 for a cloth") USUAL(0.01F, 0.2F);
    float margin PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width over which its touch fades at the side") USUAL(0.0F, 0.005F);
    float left PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the loose layer it left behind") USUAL(0.0F, 0.3F);
    float streak PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of the streaks what it left lies in, along the way it went, 0.0005 for the ridges of a finger") USUAL(0.0002F, 0.005F);
    float streaking PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Deviation of the logarithm of what it left between those streaks") USUAL(0.0F, 1.0F);
    float heaped PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of what it took that it pushed into a ridge along each side, the rest carried away") USUAL(0.0F, 0.6F);
    uint32_t seed SEED("Draw of the streaks");
#ifdef __METAL_VERSION__
    MEANING("Share of what lies loose there that it takes") auto swept(const Dual<2>& beside) const -> Dual<2>;
#endif
    WEAR
} material_wiping;

static_assert(sizeof(material_deposit) == 104U && sizeof(material_wiping) == 104U && alignof(material_wiping) == 8U);

typedef struct ROLE(wear, 0.1F) SUBJECT(age) material_fingerprints {
    packed_float2 extent PARAMETER(parameter_unit_meter, 0.001F, 0.1F, "Width and length of a print") USUAL(0.014F, 0.022F);
    float ridge PARAMETER(parameter_unit_meter, 0.0001F, 0.005F, "Distance between ridges") USUAL(0.0004F, 0.0006F);
    float spacing PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance between places touched");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of those places that carry a print");
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the fingers point in");
    float disorder PARAMETER(parameter_unit_radian, 0.0F, 3.1416F, "Largest turn from that direction");
    float slide PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the ridges smeared by a sliding finger");
    float core PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Distance of a loop's core from the middle of a print, over half its size") USUAL(0.05F, 0.2F);
    float stem PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Longest straight ridge inside a loop. Short of the ridges below, it closes into a whorl") USUAL(0.002F, 0.015F);
    float slant PARAMETER(parameter_unit_radian, 0.0F, 1.5F, "Lean of a loop's legs toward the side it opens to");
    float arch PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Bow of the ridges under the loop, over the width of a print");
    float arched PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Place along the print where the loop meets those ridges, over half its length");
    float margin PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the radius over which contact fades at the outline");
    float strain PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Deviation of a ridge from its line where skin stretches") USUAL(0.0F, 0.0005F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Deviation of the pressure across a print and between prints");
    material_deposit matter MEANING("What the finger left, whose roughness a finer face takes");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.0001F, "Thickness of it under a ridge") USUAL(0.0000001F, 0.000005F);
    uint32_t seed SEED("Draw of the hands");
    STAGE
} material_fingerprints;

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Deposit {
    Dual<2> depth;
    float age = 0.0F;
    float3 mottle MEANING("How far this place is ahead in ageing, in drying out and in closing, the first in logarithms of time and the others in deviations") = 0.0F;
    float mound = 0.0F;

    auto hiding(const material_deposit& matter) const -> float { return -expm1(-depth.value * matter.scattering); }

    auto worn(const Dual<2> loss) const -> Deposit {
        const auto abraded = [&] {
            const Layer_section kept = Layer_section::remaining(depth - loss);
            const Dual<2> left = min(depth, kept.area * kept.thickness);
            return Deposit{left, age, mottle, mound * safe_div(left.value, depth.value)};
        };
        return loss.value > 0.0F ? abraded() : *this;
    }

    MEANING("The layer over the area in view, raising the face by its mean extent over the texel") auto laid(
        const Surface_state& held, const material_deposit& matter, const Dual<2> area, const Dual<2> mean, const uint kind) const -> Surface_state;

    [[gnu::always_inline]] auto laid(const Surface_state& held, const material_deposit& matter, const Dual<2> area, const uint kind) const -> Surface_state {
        return laid(held, matter, area, area, kind);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LAYERS]

static inline auto saturating_growth(const Dual<2> grown, const Dual<2> limit) -> Dual<2> {
    const float reach = safe_div(grown.value, limit.value, 1.0F / FLT_EPSILON);
    const float left = metal::exp(-reach);
    const float taken = -expm1(-reach, left);
    const Dual<2> level = grown.mapped(limit.value * taken, left) + limit.mapped(0.0F, taken - left * reach);
    const float2 change = grown.slope - reach * limit.slope;
    return with<&Dual<2>::curvature>(level, level.curvature - Dual<2>::outer(change, change * safe_div(left, limit.value)));
}

static inline auto phase_progress(const float years, const float time, const float place, const float separation) -> float {
    const float share = metal::clamp(-expm1(-safe_div(metal::max(years, 0.0F), time)), FLT_EPSILON, 1.0F - FLT_EPSILON);
    return time > 0.0F ? normal_survival(-normal_quantile(share) * metal::sqrt(1.0F + separation * separation) - separation * place) : 0.0F;
}

inline auto material_deposit::tone(const Deposit layer) const -> material_tone {
    const float years = layer.age * metal::exp(layer.mottle.x);
    const float turned = -expm1(-safe_div(metal::max(years, 0.0F), turning));
    const float dry = turned * phase_progress(years, drying, layer.mottle.y, separation);
    const float closed = 1.0F - (1.0F - phase_progress(years, sealing, layer.mottle.z, separation)) * metal::exp(-safe_div(layer.mound, burial));
    return fresh.turned(aged, turned).turned(dried, dry).turned(sealed, closed);
}

[[gnu::always_inline]] static inline auto shade_deposit(
    const shading_surface_properties& host, const material_deposit& matter, const Deposit& layer, const material_tone tone, const Band_spectrum reflected = 1.0F) -> shading_surface_properties {
    return by_reference([&]() __attribute__((always_inline)) -> shading_surface_properties {
        constexpr float micrometers = 1.0e+6F;
        const float depth = layer.depth.value;
        const float solid = (1.0F - host.conductor.a) * (1.0F - host.transmission.a);
        const auto covered = [&]() __attribute__((always_inline)) {
            const Pigment film = Pigment::from(float3(tone.color), matter.scattering) * depth;
            const Band_spectrum straight = (film * (host.transmission.a > 0.0F ? 1.0F : 2.0F)).direct();
            const float3 through = metal::max(straight.color(reflected), 0.0F);
            const float shown = metal::max3(through.x, through.y, through.z);
            const float4 passed(safe_div(through, float3(shown)), 1.0F);
            const float3 ground = host.base.rgb * (host.base.a * solid);
            const Band_spectrum mirror = Band_spectrum::reflecting(host.conductor.rgb * (host.conductor.a * host.conductor_weight));
            const Pigment crossed{film.absorption * 2.0F, film.scattering};
            const Band_spectrum seen = film.over(Band_spectrum::reflecting(ground, host.metamerism)) + crossed.over(mirror) - crossed.over(0.0F) - mirror * straight;
            const float3 color = metal::min(safe_div(seen.color(), float3(1.0F - (1.0F - solid) * shown)), 1.0F);
            const auto hiding = with<&shading_surface_properties::metamerism, &shading_surface_properties::opacity, &shading_surface_properties::thickness, &shading_surface_properties::thin_wall>(
                matter.face({color, tone.roughness}), seen.metamerism(), host.opacity, host.thickness, host.thin_wall);
            const auto cover = graphics::shading::lying_on(host, hiding, graphics::shading::grain_light(float3(tone.color), graphics::shading::grains_behind(layer.hiding(matter))));
            const auto filmed = host.film_weight > 0.0F || matter.ior <= 1.0F
                                    ? host
                                    : with<&shading_surface_properties::film_weight, &shading_surface_properties::film_thickness, &shading_surface_properties::film_ior>(
                                          host, 1.0F - matter.porosity, micrometers * depth, matter.ior);
            const auto veiled = with<&shading_surface_properties::base, &shading_surface_properties::metamerism, &shading_surface_properties::conductor>(
                graphics::shading::stained_through(filmed, passed.rgb), hiding.base, hiding.metamerism, host.conductor * passed);
            return phase_mixed(veiled, cover, metal::saturate(1.0F - shown));
        };
        return depth > 0.0F ? covered() : host;
    });
}

[[gnu::always_inline]] static inline auto shade_deposit(const shading_surface_properties& host, const material_deposit& matter, const Deposit& layer, const Band_spectrum reflected = 1.0F)
    -> shading_surface_properties {
    return layer.depth.value > 0.0F ? shade_deposit(host, matter, layer, matter.tone(layer), reflected) : host;
}

[[gnu::always_inline]] inline auto Deposit::laid(const Surface_state& held, const material_deposit& matter, const Dual<2> area, const Dual<2> mean, const uint kind) const -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        const material_tone shown = matter.tone(*this);
        const shading_surface_properties cover = shade_deposit(held.surface, matter, *this, shown);
        const Dual<2> lying = depth * mean;
        const Dual<2> hides = -expm1(depth * -matter.scattering);
        const Dual<2> open = mix(held.pores, matter.porosity, hides);
        const auto cleared = [&] { return held.soaked_under(held.bands(), Pigment::from(float3(shown.color), matter.scattering) * depth.value, matter.ior, matter.porosity, cover.ior, open.value); };
        const auto veiled = [&] {
            const float left = 1.0F - hides.value;
            return with<&graphics::shading::Soaked_face::tint, &graphics::shading::Soaked_face::view, &graphics::shading::Soaked_face::bend>(
                held.soaked, metal::mix(held.soaked.tint, float3(1.0F), hides.value), held.soaked.view * left, half3(float3(held.soaked.bend) * left));
        };
        const auto wet = depth.value * matter.porosity > 0.0F ? cleared() : veiled();
        const Surface_state holding = held.replaced(cover, area, kind, open, 1.0F, wet).raised(lying * (1.0F - matter.loose));
        const Surface_state stood = matter.loose > 0.0F ? holding.strewn(lying * matter.loose, matter.face(shown)) : holding;
        const float hidden = area.value * hides.value;
        return stood.with<&Surface_state::deposit, &Surface_state::color_ior, &Surface_state::flakes>(
            held.deposit + (1.0F - held.deposit) * hidden, held.color_ior_beside(1.0F, matter.porosity, hidden), held.flakes.thinned(1.0F - hidden));
    });
}

[[gnu::always_inline]] static inline auto stained(const Surface_state& held, const material_deposit& matter, const Dual<2> depth) -> Surface_state {
    return depth.value * matter.scattering > FLT_EPSILON ? Deposit{depth}.laid(held, matter, 1.0F, held.constituent) : held;
}

// --- [DUST]

[[gnu::always_inline]] inline auto material_dust::operator()(const Surface_state held) const -> Surface_state {
    struct Fiber_left {
        float share;

        MEANING("Whether that fiber lies there, over the share of them that do") [[gnu::always_inline]] auto operator()(const Dual<2>, const Dual<2>, const Dual<2>, const uint key) const
            -> Strand_texture {
            return {.tone = float(unit_draws(key).x < share) - share};
        }
    };

    constexpr float kilograms_a_year = 365.2425e-6F;
    constexpr float mineral = 2650.0F;
    constexpr float buried = 8.0F;
    const auto& around = held.surroundings;
    const float3 above = metal::any(float3(up) != 0.0F) ? safe_normalize(float3(up)) : held.upright()[1];
    const float facing = metal::saturate(metal::dot(slope_normal(held.shape(preference.reach).slope), above));
    const float settled = metal::mix(1.0F, facing * held.sky_visibility().value, settling);
    const float kept = preference(held).value * sizes.loading(held, seed);
    const float elapsed = metal::min(years, held.age);
    const float spared = exprel(-(rains * (1.0F - metal::pow(1.0F - washed, rain_left(held))) + blown) * elapsed);
    const float load = fall * kilograms_a_year * elapsed * spared * settled * kept;
    const Deposit laid{safe_div(load, mineral * (1.0F - matter.porosity)), elapsed};
    const Deposit layer = laid.worn(around.worn);
    const float left = metal::saturate(safe_div(layer.depth.value, laid.depth.value));
    const float shadow = layer.depth.value * matter.scattering;
    const float gathered = specks.size > 0.0F ? metal::saturate(specks.share) : 0.0F;
    const float fine = shadow * (1.0F - gathered);
    const auto grains_fallen = with<&material_marks::share, &material_marks::seed>(specks, metal::min(gathered * shadow, buried), branch(seed, specks.seed));
    const Impression flecks = grains_fallen.landed(held.site);
    const float covered = flecks.pressed.value;
    const float doubled = elapsed > 0.0F ? metal::exp2(metal::ceil(metal::log2(elapsed))) : 0.0F;
    const float fallen = safe_div(elapsed, doubled) * spared;
    const Strand_sample hairs = with<&material_strands::density>(lint, lint.density * doubled).sampled<4U * material_strand_visits>(straight_guide(held.site, 0.0F, held.period), Fiber_left{fallen});
    const float lying_there = left * metal::saturate(fallen + safe_div(hairs.texture.tone, hairs.coverage()));
    const float coarse = covered + (1.0F - covered) * hairs.coverage() * lying_there;
    const float hidden = coarse - (1.0F - coarse) * expm1(-fine);
    const material_tone shown = matter.tone(layer);
    const shading_surface_properties grains = matter.face(shown);
    const auto lying = [&](const float depth) __attribute__((always_inline)) {
        return graphics::shading::lying_on(held.surface, grains, graphics::shading::grain_light(float3(shown.color), graphics::shading::grains_behind(-expm1(-depth))));
    };
    const auto backlit = [&]() __attribute__((always_inline)) {
        return phase_mixed(lying(fine), lying(safe_div(metal::abs(flecks.rise.value), covered) * matter.scattering), safe_div(covered, hidden));
    };
    const Surface_state dusted = held.replaced(held.surface.transmission.a > 0.0F ? backlit() : grains, hidden, held.constituent, matter.porosity).strewn(layer.depth, grains);
    return dusted.with<&Surface_state::coat, &Surface_state::deposit>(dusted.coat + hairs.height * lying_there, held.deposit + (1.0F - held.deposit) * hidden);
}

// --- [WIPING]

inline auto material_wiping::swept(const Dual<2>& beside) const -> Dual<2> {
    const float streaked = left * uneven(Surface_location::of(Dual_vector<3, 2>{{{beside, Dual<2>(), Dual<2>()}}}), streak, streaking, seed).value;
    return shape_coverage(beside - 0.5F * width, margin) * (1.0F - metal::min(streaked, 1.0F));
}

[[gnu::always_inline]] inline auto material_wiping::lost(const Surface_state held) const -> Surface_loss {
    return path.stated() ? held.surroundings.loose * swept(abs(path(held.site)).without_unresolved_variance()) : Dual<2>();
}

[[gnu::always_inline]] inline auto material_wiping::operator()(const Surface_state held, const Dual<2> taken) const -> Surface_state {
    const auto wiping = [&]() __attribute__((always_inline)) {
        constexpr float repose = 0.7F;
        constexpr float touched = 0x1p-6F;
        const Dual<2> beside = abs(path(held.site)).without_unresolved_variance();
        const Dual<2> share = swept(beside);
        const Dual<2> stayed = share.value > touched ? taken * (1.0F / share - 1.0F) : held.surroundings.loose;
        const Surface_state wiped = held.with<&Surface_state::surroundings>(with<&Surface_surroundings::loose>(held.surroundings, stayed));
        const auto heaped_beside = [&]() __attribute__((always_inline)) {
            const float crest = metal::sqrt(held.surroundings.loose.value * 0.5F * width * (1.0F - left) * heaped * repose);
            const Dual<2> ridge = max(crest - abs(beside - 0.5F * width - crest / repose) * repose - held.surroundings.worn, 0.0F);
            return wiped.strewn(ridge, dielectric_surface(held.surroundings.matter));
        };
        return heaped > 0.0F ? heaped_beside() : wiped;
    };
    return path.stated() ? wiping() : held;
}

// --- [FINGERPRINTS]

[[gnu::always_inline]] inline auto material_fingerprints::operator()(const Surface_state held) const -> Surface_state {
    constexpr float rounded = 4.0F;
    const float2 half_size = 0.5F * float2(extent);
    const float2 foot(0.0F, arched * half_size.y);
    const float2 slanted = bearing(slant);
    const float bow = 2.0F * arch * extent.x / metal::length_squared(float2(half_size.x, arch * extent.x));
    const float pixel = held.site.footprint();
    const bool4 needed(strain > 0.0F, strain > 0.0F, slide > 0.0F || unevenness > 0.0F, unevenness > 0.0F);
    const float4 skin = lanes_of<4, float>([&](const int lane) { return needed[lane] ? rough(held.site, patch_wavelength * extent.x, brownian, branch(branch(seed, 1U), uint(lane))).value : 0.0F; });
    const float shown = frequency_clamp(2.0F * pixel / ridge) * (1.0F - slide * normal_survival(skin.z));
    const auto touched = [&](const float over, const Boolean_element<2> place) __attribute__((always_inline)) {
        const float2 turned = rotation(-direction - disorder * (2.0F * place.draw.x - 1.0F)) * place.local.value();
        const float2 at = place.radius * turned.yx + strain * skin.xy;
        const float2 spot = at / half_size;
        const float hand = metal::copysign(1.0F, place.draw.y - 0.5F);
        const float2 center = core * half_size * float2(hand, 1.0F);
        const float2 end = center - stem * place.draw.z * float2(hand * slanted.y, slanted.x);
        const auto looped = [&](const float2 from) __attribute__((always_inline)) { return metal::sqrt(segment_distance_squared(from.x, from.y, center, end)); };
        const float2 below = at - foot;
        const float bent = bow * metal::length_squared(below) + 2.0F * below.y;
        const float arches = looped(foot) + bent / (1.0F + metal::sqrt(metal::max(1.0F + bow * bent, 0.0F)));
        const float phase = smooth_minimum(arches, looped(at), rounded * ridge) / ridge;
        const float pressure = metal::saturate(1.0F - unevenness * (2.0F * place.draw.w - skin.w)) * smootherstep(0.0F, margin, 1.0F - metal::length(spot));
        return metal::max(over, pressure * metal::saturate(0.5F + shown * (metal::cos(math_tau * phase) + unevenness * skin.z)));
    };
    const auto pressed = boolean_fold<2>(Boolean_model{.size = metal::max(extent.x, extent.y) + 2.0F * farthest_deviation * strain, .spacing = share > 0.0F ? spacing * metal::rsqrt(share) : 0.0F},
        held.site,
        seed,
        0.0F,
        touched,
        [&](const float over, const float drawn, const Boolean_level sieve) { return metal::max(over, drawn * sieve.seen + 0.5F * (1.0F - unevenness) * sieve.covered().value); });
    const Deposit film = Deposit{thickness * pressed}.worn(held.surroundings.worn);
    const float left = metal::saturate(safe_div(film.depth.value, thickness));
    const auto dulled = with<&shading_surface_properties::roughness>(held.surface, metal::max(matter.fresh.roughness, held.surface.roughness));
    return film.laid(held.replaced(dulled, left, held.constituent, held.pores, held.color_ior), matter, 1.0F, held.constituent);
}

#endif
