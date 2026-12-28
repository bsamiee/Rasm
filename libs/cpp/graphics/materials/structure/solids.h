#pragma once

#include "fractures.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"
#include "layering.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/weathering/handling.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/surfaces/diffuse.h"
#include "graphics/shading/light/optics.h"
#include "graphics/shading/color/pigment.h"
#include "strands.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_solid_figures = 3, material_solid_inclusions = 2, material_solid_clefts = 2 };

#ifdef __METAL_VERSION__
constexpr constant float leveled_melt = 2.0F;
constexpr constant float transport_share = 0.75F;
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum material_solid_constituent : uint32_t {
    material_solid_constituent_matrix,
    material_solid_constituent_inclusion,
    material_solid_constituent_crack,
    material_solid_constituent_count
} material_solid_constituent;

typedef struct material_medium {
    packed_float3 absorption PARAMETER(parameter_unit_per_meter, 0.0F, 1000000.0F, "Light the body absorbs per channel, linear Rec.709") USUAL(0.0F, 200.0F);
    packed_float3 scattering PARAMETER(parameter_unit_per_meter, 0.0F, 1000000.0F, "Light the body turns aside per channel") USUAL(0.0F, 5000.0F);
    float asymmetry PARAMETER(parameter_unit_one, -0.99F, 0.99F, "Mean cosine of that turn, 0 for a scattering given as reduced");
    float ior PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Index of refraction") USUAL(1.3F, 1.8F);
    float dispersion PARAMETER(parameter_unit_one, 0.0F, 0.2F, "Reciprocal of the Abbe number") USUAL(0.0F, 0.04F);
#ifdef __METAL_VERSION__
    auto extinction() const -> float3 { return float3(absorption) + float3(scattering); }

    auto depth() const -> float { return safe_div(1.0F, metal::dot(extinction(), float3(1.0F / 3.0F))); }
#endif
} material_medium;

typedef struct material_swell {
    float height PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Height of a wave, or the path it adds inside a body") USUAL(0.0F, 0.002F);
    float width PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance from wave to wave") USUAL(0.0F, 0.3F);
} material_swell;

typedef struct material_figure {
    packed_float2 pitch PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Width and length of one cut, 0 wide for none and 0 long for one that runs on without end") USUAL(0.0F, 0.03F);
    float depth PARAMETER(parameter_unit_meter, -0.1F, 0.1F, "Rise of a crest above its seams, negative for hollows that meet in ridges") USUAL(-0.002F, 0.002F);
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction across the cuts");
    float stagger PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shift of every other row over the width of a cut");
    float flattening PARAMETER(parameter_unit_one, -1.0F, 4.0F, "Straight flanks of a prism at -1, a lens at 0, flat tops above");
    float rounding PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Share of a cut that heat or wear rounds off at its seams") USUAL(0.0F, 0.5F);
    float scatter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Cuts in ranks at 0, strewn at 1");
    float spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of size, large cuts overrunning small ones");
#ifdef __METAL_VERSION__
    auto operator()(const Surface_location at, const uint field) const -> struct Figure_relief;
#endif
} material_figure;

typedef struct ROLE(finish, 0.2F) material_face {
    material_figure figures MEANING("Cuts of a roller, a hammer, an acid or a blast, added to each other")[material_solid_figures];
    material_swell swell MEANING("Waves left where the face set");
    float draw PARAMETER(parameter_unit_one, 0.0F, 200.0F, "Further length of a wave down the face over its width, 0 for round ones");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness between the cuts");
    uint32_t seed MEANING("Draw of the face");
    STAGE
#ifdef __METAL_VERSION__
    auto operator()(const Surface_location at, const uint field) const -> struct Figure_relief;
#endif
} material_face;

typedef struct ROLE(finish, 0.2F) material_zoning {
    material_layering layers MEANING("Layers the body grew or was poured in");
    material_variation grading MEANING("Change of the second substance from bed to bed");
    material_medium second MEANING("Substance dispersed in the body, or the body once it holds air");
    float share PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Mean load of that substance, 1 filling two thirds of the body");
    float skin PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Depth grown before the first of it came");
    float onset PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance over which it came");
    float closing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the thickness where growth from both faces met, 0 for growth from the near face alone");
    float clouding PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Spread of the logarithm of the load between places");
    float cloud PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Thickness of a cloud across the layers");
    float stretch PARAMETER(parameter_unit_one, -0.95F, 100.0F, "Further length of a cloud along the layers over its thickness, below 0 for columns through them");
    float hurst PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Wisps at 0, soft clouds at 1");
    uint32_t seed MEANING("Draw of the clouds");
#ifdef __METAL_VERSION__
    auto active(const float thickness) const -> bool { return share > 0.0F && thickness > 0.0F && second.ior > 0.0F; }

    auto dispersed(const Surface_state held, const material_medium first, const float thickness) const -> material_medium;
#endif
    STAGE
} material_zoning;

typedef struct ROLE(finish, 0.1F) material_inclusions {
    packed_float3 color COLOR("Color of a solid, linear Rec.709");
    float matter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of it that is matter, 0 for gas");
    float content PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Share of the volume they take") USUAL(0.0F, 0.02F);
    float diameter PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Median breadth") USUAL(0.0001F, 0.01F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Octaves from the median breadth to the finest and coarsest") USUAL(0.0F, 2.0F);
    float elongation PARAMETER(parameter_unit_one, 0.0F, 50.0F, "Further length over breadth, 0 for round ones");
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction they are drawn out in");
    float disorder PARAMETER(parameter_unit_radian, 0.0F, 3.1416F, "Largest turn from that direction");
    float shallowest PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Depth of the first over the thickness");
    float deepest PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Depth of the last over the thickness");
    float clustering PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Spread of the logarithm of the content between rich and poor places");
    float cluster PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Size of a rich place");
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Deviation of an outline over its radius");
    uint32_t seed MEANING("Draw of the melt");
    STAGE
} material_inclusions;

typedef struct ROLE(finish, 0.2F) material_clefts {
    material_fractures cracks;
    float depth PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Depth the cracks reach below the face, 0 for none");
    float air PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a crack that stayed open and turns light back");
    float hackle PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Width of the largest steps a crack leaves as it runs");
    float stretch PARAMETER(parameter_unit_one, 0.0F, 50.0F, "Further length of a step along the run over its width");
    float fraying PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the depth over which a crack ends in tongues");
    float contrast PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Deviation of that share between open and healed places");
    float groove PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Depth of the cut where a crack meets the face");
#ifdef __METAL_VERSION__
    template <typename Older>
    auto over(const Surface_state held, const material_medium host, const Older older) const -> Surface_state;
#endif
    STAGE
} material_clefts;

typedef struct ROLE(substance, 0.2F) material_solid {
    material_medium matrix;
    material_zoning zoning;
    material_inclusions inclusions MEANING("What hangs in it: bubbles, stones, matter it swallowed")[material_solid_inclusions];
    material_clefts clefts MEANING("Cracks seen through it")[material_solid_clefts];
    material_face faces MEANING("Near face and far face")[2];
    material_swell cords MEANING("Streaks of unequal melt and the path they add through the body");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Thickness between the faces") USUAL(0.002F, 0.1F);
#ifdef __METAL_VERSION__
    auto formed(const Surface_state held, const Dual<2> relief = 0.0F) const -> Surface_state;

    template <uint Count = material_solid_clefts, typename Body>
    auto cleaved(const Surface_state held, const Body body) const -> Surface_state;
#endif
    STAGE
} material_solid;

#ifdef __METAL_VERSION__

struct Figure_relief {
    Dual<2> height;
    float3 spread;

    friend auto operator+(const Figure_relief a, const Figure_relief b) -> Figure_relief { return {a.height + b.height, a.spread + b.spread}; }
};

struct Inclusion_optics {
    float4 light = float4(0.0F);
    float chord = 0.0F;
    float3 absorption = float3(0.0F);
    float3 scattering = float3(0.0F);

    auto behind(const float3 color, const float share) const -> Inclusion_optics { return {metal::fma(float4((1.0F - light.a) * share), float4(color, 1.0F), light), chord, absorption, scattering}; }

    auto within(const Inclusion_optics next, const float seen) const -> Inclusion_optics {
        return {metal::fma(float4((1.0F - light.a) * seen), next.light, light), chord + seen * next.chord, absorption + next.absorption, scattering + next.scattering};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Stage, uint Count>
static inline auto operator>>(const Surface_state held, const Stage (&stages)[Count]) -> Surface_state {
    return fold(Steps<Count>(), held, [&](const uint index, const Surface_state before) { return stages[index](before); });
}

// --- [OPTICAL_MEDIA]

static inline auto blended(const material_medium first, const material_medium second, const float share) -> material_medium {
    const float2 turned(metal::dot(float3(first.scattering), float3(1.0F - share)), metal::dot(float3(second.scattering), float3(share)));
    return {
        metal::mix(float3(first.absorption), float3(second.absorption), share),
        metal::mix(float3(first.scattering), float3(second.scattering), share),
        safe_div(metal::dot(turned, float2(first.asymmetry, second.asymmetry)), turned.x + turned.y),
        metal::mix(first.ior, second.ior, share),
        metal::mix(first.dispersion, second.dispersion, share)
    };
}

static inline auto medium_in(const metal_surface_properties surface) -> material_medium {
    const float3 extinction = safe_div(-metal::log(metal::max(surface.transmission.rgb, FLT_MIN)), float3(surface.transmission_depth));
    return {extinction * (1.0F - surface.scattering.rgb), extinction * surface.scattering.rgb, surface.scattering.a, surface.ior, surface.dispersion};
}

static inline auto absorbed(const material_medium medium, const float distance) -> float4 {
    const float turned = (1.0F - medium.asymmetry) * metal::dot(float3(medium.scattering), float3(1.0F / 3.0F));
    return metal::exp(-distance * float4(float3(medium.absorption), turned));
}

static inline auto turning(const float3 color, const float share, const float thickness, const material_medium host) -> material_medium {
    constexpr float densest = 1.0F - 0x1p-10F;
    const float turned = metal::min(share, densest);
    const float3 scattering(turned / ((1.0F - turned) * transport_share * thickness));
    return {float3(host.absorption) + 0.5F * transport_share * scattering * absorption_ratio(color), scattering, 0.0F, host.ior, host.dispersion};
}

static inline auto partitioned(const float3 first, const float3 second) -> metal::float2x3 {
    const float3 minor = safe_div(metal::min(first, second), first + second);
    const bool3 later = second > first;
    return metal::float2x3(metal::select(1.0F - minor, minor, later), metal::select(minor, 1.0F - minor, later));
}

static inline auto filled(const metal_surface_properties surface, const material_medium medium, const float thickness) -> metal_surface_properties {
    const float3 absorption(medium.absorption);
    const float3 scattering(medium.scattering);
    const float3 extinction = medium.extinction();
    const float3 albedo = partitioned(absorption, scattering)[1];
    const float depth = medium.depth();
    const auto transport = partitioned(absorption, (1.0F - medium.asymmetry) * scattering);
    const float3 similarity = metal::sqrt(transport[0]);
    const float3 diffused = transport[1] * (1.0F - shading::van_de_hulst_coefficients.x * similarity) / ((1.0F + similarity) * (1.0F + shading::van_de_hulst_coefficients.y * similarity));
    return with<&metal_surface_properties::transmission,
        &metal_surface_properties::scattering,
        &metal_surface_properties::transmission_depth,
        &metal_surface_properties::subsurface,
        &metal_surface_properties::subsurface_radius,
        &metal_surface_properties::ior,
        &metal_surface_properties::dispersion,
        &metal_surface_properties::thickness>(surface,
        float4(metal::exp(-extinction * depth), absorbed(medium, thickness).a),
        float4(albedo, medium.asymmetry),
        depth,
        float4(diffused, 1.0F),
        float4(safe_div(float3(1.0F), extinction), medium.asymmetry),
        medium.ior,
        medium.dispersion,
        thickness);
}

static inline auto metallic_beneath(const metal_surface_properties host, const float3 reflectance, const float roughness, const float depth) -> metal_surface_properties {
    const auto conducting = with<&metal_surface_properties::conductor, &metal_surface_properties::edge, &metal_surface_properties::roughness>(
        beneath(host, float3(1.0F)), float4(reflectance, 1.0F), float3(1.0F), roughness);
    return depth > 0.0F ? overlaid(conducting, absorbed(medium_in(host), 2.0F * depth * host.thickness).rgb, host.ior, host.roughness, 0.0F) : conducting;
}

static inline auto apply_inclusion_optics(const Surface_state held, const Inclusion_optics found, const uint kind) -> Surface_state {
    const bool suspended = metal::any(found.absorption + found.scattering > 0.0F);
    const auto changed = [&] {
        const material_medium host = medium_in(held.surface);
        const material_medium clouded{float3(host.absorption) + found.absorption, (1.0F - host.asymmetry) * float3(host.scattering) + found.scattering, 0.0F, host.ior, host.dispersion};
        return filled(held.surface, suspended ? clouded : host, metal::max(held.surface.thickness + found.chord, 0.0F));
    };
    const auto body = suspended || found.chord != 0.0F ? changed() : held.surface;
    const Surface_state clear = held.with<&Surface_state::surface>(body);
    return found.light.a > 0.0F ? clear.replaced(beneath(body, partitioned(found.light.a - found.light.rgb, found.light.rgb)[1]), found.light.a, kind) : clear;
}

// --- [SURFACE_TEXTURE]

static inline auto swelled(const Surface_location at, const float draw, const material_swell swell, const float hurst, const uint seed) -> Dual<2> {
    constexpr uint octaves = 6U;
    const Surface_location drawn_out = at * (1.0F / float3(1.0F, 1.0F + draw, 1.0F));
    const auto waved = [&] { return along(broken_face<octaves>({.amplitude = swell.height, .reach = swell.width, .hurst = hurst, .ductility = 1.0F}, drawn_out, seed), drawn_out); };
    return swell.height > 0.0F && swell.width > 0.0F ? waved() : Dual<2>(0.0F);
}

inline auto material_figure::operator()(const Surface_location at, const uint field) const -> Figure_relief {
    constexpr float sharpest = 0x1p-6F;
    constexpr float fading = 4.0F;
    const float window = 1.5F - 0.5F * scatter;
    const float2 heading = bearing(direction);
    const float2 rate = safe_div(float2(1.0F), float2(pitch));
    const Dual<2> across = plane_axis(at, heading) * rate.x;
    const Dual<2> along = plane_axis(at, float2(-heading.y, heading.x)) * rate.y;
    const auto impressed = [&] {
        const float ended = float(rate.y > 0.0F);
        const float crest = 2.0F + flattening;
        const float softness = metal::max(0.25F * rounding, sharpest);
        const float unmet = -1.0F - 0.5F * spread;
        const auto joined = [&](const Dual<2> a, const Dual<2> b) { return max(a, b) + log(exp(abs(a - b) * (-1.0F / softness)) + 1.0F) * softness; };
        const auto near = [&](const Dual<2> offset) {
            const Dual<2> inside = saturate((1.0F - abs(offset) * (1.0F / window)) * fading);
            return inside * inside * (3.0F - inside * 2.0F);
        };
        const Dual<2> met = fold(Steps<9U>(ended > 0.0F ? 9U : 3U), Dual<2>(unmet), [&](const uint index, const Dual<2> held) {
            const float row = metal::floor(along.value) + ended * (float(index / 3U) - 1.0F);
            const float shift = stagger * (row - 2.0F * metal::floor(0.5F * row));
            const float column = metal::floor(across.value - shift) + float(index % 3U) - 1.0F;
            const float4 draw = drawn(int4(int(column), int(row), 0, 0), field) - 0.5F;
            const Dual<2> x = across - (column + 0.5F + shift + scatter * draw.x);
            const Dual<2> y = (along - (row + 0.5F + scatter * draw.y)) * ended;
            return joined(held, (spread * draw.z - powr(x * x + y * y, 0.5F * crest) - unmet) * near(x) * near(y) + unmet);
        });
        const float seen = noise_visibility(metal::max(metal::length(across.slope), metal::length(along.slope)));
        const float lost = (1.0F - seen * seen) * depth * depth * 4.0F * crest * crest / (2.0F * crest - 1.0F);
        const auto pushed = [](const Dual<2> axis) { return float3(axis.slope * axis.slope, axis.slope.x * axis.slope.y); };
        return Figure_relief{(met * metal::exp2(crest) + 1.0F) * (seen * depth), lost * (pushed(across) + pushed(along))};
    };
    return depth != 0.0F && rate.x > 0.0F ? impressed() : Figure_relief{Dual<2>(0.0F), float3(0.0F)};
}

inline auto material_face::operator()(const Surface_location at, const uint field) const -> Figure_relief {
    return fold(Steps<material_solid_figures>(), Figure_relief{swelled(at, draw, swell, leveled_melt, field), float3(0.0F)}, [&](const uint index, const Figure_relief held) {
        return held + figures[index](at, branch(field, index + 1U));
    });
}

inline auto material_face::operator()(const Surface_state held) const -> Surface_state {
    const Figure_relief relief = (*this)(held.site, seed);
    return grown_over(held.with<&Surface_state::surface>(roughened(matte(held.surface, roughness), relief.spread, held.site)), relief.height);
}

// --- [INTERNAL_STRUCTURE]

inline auto material_zoning::dispersed(const Surface_state held, const material_medium first, const float thickness) const -> material_medium {
    constexpr uint slices = 4U;
    constexpr float finest = 0x1p-4F;
    const float side = metal::max(-held.edge.value, 0.0F);
    const float depth_limit = first.depth();
    const float reach = depth_limit > 0.0F ? metal::min(thickness, depth_limit) : thickness;
    const float3 pole = held.stock.normal();
    const bool graded = grading.contrast > 0.0F && (layers.beds.thickness > 0.0F || layers.laminae.thickness > 0.0F);
    const auto load = [&](const float depth) {
        const Surface_location at{held.stock.point + depth * pole, held.stock.dx, held.stock.dy};
        const float near = metal::min(depth, side);
        const float front = closing > 0.0F && closing < 1.0F ? metal::min(near, (thickness - depth) * closing / (1.0F - closing)) : near;
        const Strata_point flat = restored(layers, at);
        const float concentration = graded ? layers.graded_layer(flat, grading).grade[0].value : 1.0F;
        const float blur = metal::max(at.footprint(), finest * metal::min(reach, cloud));
        return smootherstep(skin, skin + onset, front) * concentration * uneven(flat.position() / float3(1.0F + stretch, 1.0F, 1.0F + stretch), cloud, hurst, clouding, blur, branch(seed, 1U));
    };
    const float mean = fold(Steps<slices>(), 0.0F, [&](const uint index, const float sum) { return sum + load(reach * (float(index) + 0.5F) / float(slices)); }) / float(slices);
    return blended(first, second, shading::removed_share(share * mean));
}

inline auto material_zoning::operator()(const Surface_state held) const -> Surface_state {
    const float thickness = held.surface.thickness;
    return active(thickness) ? held.with<&Surface_state::surface>(filled(held.surface, dispersed(held, medium_in(held.surface), thickness), thickness)) : held;
}

inline auto material_inclusions::operator()(const Surface_state held) const -> Surface_state {
    constexpr uint grades = 3U;
    constexpr float ripened_area = 2.0F / 3.0F;
    constexpr float ripened_volume = 3.0F / 16.0F * M_PI_F;
    constexpr float shadow_of_ball = 1.5F;
    const Surface_location at = held.stock;
    const float body = held.surface.thickness;
    const float index = metal::max(held.surface.ior, 1.0F);
    const float critical = 1.0F / index;
    const float bounded = 1.0F + farthest_deviation * raggedness;
    const float drawn_out = 1.0F + elongation;
    const auto suspended = [&] {
        const material_medium host = medium_in(held.surface);
        const float pixel = at.footprint();
        const float falloff = metal::exp2(spread);
        const float largest = diameter * falloff;
        const float filling = content / float(grades) * metal::max(deepest - shallowest, 0.0F) * uneven(at.point, cluster, brownian, clustering, pixel, branch(seed, 2U));
        const float share = shadow_of_ball * filling * body * drawn_out * bounded * bounded / (ripened_volume * largest) * (1.0F + falloff + falloff * falloff);
        const float2 strayed = raggedness > 0.0F ? raggedness * wander(at.point, diameter, brownian, 1.0F, pixel, branch(seed, 3U)).standard().xy : float2(0.0F);
        const float trapped = 1.0F - critical * critical;
        const float face = dielectric_fresnel(1.0F, 1.0F, index);
        const float3 turned = metal::mix(float3(trapped + (1.0F - trapped) * 2.0F * face / (1.0F + face)), float3(color), matter);
        const auto swallowed = [&](const Inclusion_optics over, const Strewn<2> place) {
            const auto lying = rotation(-direction - disorder * (2.0F * place.draw.y - 1.0F)) * place.local;
            const float ripe = bounded * metal::rsqrt(metal::max(1.0F - place.draw.x * place.draw.x, FLT_EPSILON));
            const Dual<2> rim = length(lying[0] * ripe + strayed.x, lying[1] * (ripe * drawn_out) + strayed.y);
            const float covered = coverage(rim - 1.0F).value;
            const float cosine = metal::sqrt(metal::max(1.0F - rim.value * rim.value, 0.0F));
            const float reflected = dielectric_fresnel(cosine, 1.0F, index);
            const float clear = (1.0F - matter) * coverage(rim - critical).value * (1.0F - reflected) / (1.0F + reflected);
            const float chord = 2.0F * place.radius / (ripe * drawn_out) * cosine;
            const float4 passed = absorbed(host, 2.0F * body * metal::mix(shallowest, deepest, place.draw.z));
            const float solid = matter * covered;
            const float shadow = metal::max((1.0F - matter) * covered - clear, 0.0F);
            return with<&Inclusion_optics::chord>(over.behind(float3(color) * passed.rgb, solid * passed.a).behind(float3(0.0F), shadow * passed.a), over.chord - clear * chord);
        };
        const Inclusion_optics found = strewn<2>(Strewing{.share = share, .size = largest * drawn_out * bounded, .ratio = 1.0F / falloff, .falloff = falloff, .levels = grades},
            at,
            branch(seed, 4U),
            Inclusion_optics{},
            swallowed,
            [&](const Inclusion_optics over, const Inclusion_optics drawn_in, const Strewn_level sieve) {
                const float stopped = (1.0F - sieve.seen) * sieve.share * ripened_area / (drawn_out * bounded * bounded * body);
                return over.within(with<&Inclusion_optics::absorption, &Inclusion_optics::scattering>(drawn_in, stopped * matter * (1.0F - float3(color)), stopped * turned), sieve.seen);
            });
        return apply_inclusion_optics(held, found, material_solid_constituent_inclusion);
    };
    return content > 0.0F && diameter > 0.0F && body > 0.0F ? suspended() : held;
}

template <typename Older>
inline auto material_clefts::over(const Surface_state held, const material_medium host, const Older older) const -> Surface_state {
    struct Veiled {
        Fractured face;
        Inclusion_optics seen;
        Dual<2> cut;
    };

    const bool active = depth > 0.0F && cracks.network.active();
    const auto cracked = [&] {
        const float ragged = fraying / farthest_deviation;
        const float reach = depth * (1.0F + fraying);
        const Fracture_frame frame = framed(cracks, held.stock, reach);
        const float3 pole = held.stock.normal();
        const Fractured sound{.edge = INFINITY, .stock = held.stock, .gathering = frame.gathering, .gap = frame.gap};
        const auto veiled = [&](const Fracture at, const float radius, const Veiled before) {
            const Fractured found = opened(cracks, frame, at, radius, before.face);
            const Fractured face = before.face.joined(found, radius);
            const float facing = -metal::dot(found.normal, pole);
            const float run = (found.edge.value + found.opening.value) / metal::max(facing, FLT_EPSILON);
            const auto sheet = [&] {
                const float3 strike = safe_normalize(metal::cross(found.normal, pole));
                const float3 dip = metal::cross(found.normal, strike);
                const float3 place = held.stock.point + run * pole;
                const float3 stepped(metal::dot(place, strike), metal::dot(place, dip) / (1.0F + stretch), float(found.name & 0xFFFU) * hackle);
                const float4 broken = wander(stepped, hackle, cracks.network.walls.hurst, 1.0F, frame.blur, branch(cracks.network.seed, 60U)).standard();
                const float ended = 1.0F - smootherstep(1.0F - fraying, 1.0F, run / depth + ragged * broken.x);
                const float reflected = dielectric_fresnel(facing, 1.0F / host.ior);
                return ended * 2.0F * reflected / (1.0F + reflected) * metal::saturate(air * (1.0F + contrast * broken.y));
            };
            const auto seen = [&] {
                const Dual<2> line = coverage(found.edge) * found.presence;
                const Dual<2> sharp = max(before.cut, line);
                const Dual<2> cut = radius > 0.0F ? max(sharp, coverage(face.edge) * face.presence) : sharp;
                const float4 passed = absorbed(host, 2.0F * run);
                const float share = facing > 0.0F && run < reach ? found.presence.value * sheet() * passed.a : 0.0F;
                return Veiled{face, before.seen.behind(float3(1.0F), air * (line.value + (cut.value - sharp.value))).behind(passed.rgb, share), cut};
            };
            return found.presence.value > 0.0F ? seen() : Veiled{face, before.seen, before.cut};
        };
        const auto all = fractures(cracks.network, frame, Veiled{sound, {}, {}}, veiled);
        return Veiled{displaced(cracks, frame, all.piece, all.state.face), all.state.seen, all.state.cut};
    };
    const Veiled split = active ? cracked() : Veiled{.face = {.stock = held.stock}};
    const Surface_state body = older(held.with<&Surface_state::stock>(split.face.stock));
    const auto exposed = [&] {
        const auto& filling = cracks.filling;
        const bool treated = stated(filling.body) || stated(filling.core) || stated(filling.margin) || filling.alteration_strength * filling.alteration_reach > 0.0F
                             || cracks.motion.curl * cracks.motion.curl_reach > 0.0F;
        const auto sealed = [&] { return mineralized(body, filled(cracks, split.face), uint2(material_solid_constituent_crack)); };
        return grown_over(apply_inclusion_optics(treated ? sealed() : body, split.seen, material_solid_constituent_crack), split.cut * -groove);
    };
    return active ? exposed() : body;
}

inline auto material_clefts::operator()(const Surface_state held) const -> Surface_state {
    return over(held, medium_in(held.surface), [](const Surface_state body) { return body; });
}

// --- [LAYERING]

inline auto material_solid::formed(const Surface_state held, const Dual<2> relief) const -> Surface_state {
    const Figure_relief front = faces[0](held.stock, faces[0].seed);
    const Figure_relief back = faces[1](held.stock, branch(faces[1].seed, uint(material_solid_figures) + 1U));
    const float streak = swelled(held.stock, faces[1].draw, cords, leveled_melt, branch(faces[1].seed, uint(material_solid_figures) + 2U)).value;
    const float whole = metal::max(thickness + relief.value + front.height.value + back.height.value + streak, 0.0F);
    const material_medium medium = zoning.active(whole) ? zoning.dispersed(held, matrix, whole) : matrix;
    const auto through = [&] {
        const float3 passed = metal::exp(-whole * medium.extinction());
        const auto sheet = shading::Sheet::clear(float3(normal_reflectance(medium.ior)), passed);
        const float returned = rec709_luma(sheet.transmitted * passed);
        const float rear = returned / (1.0F + returned);
        const float2 widths(faces[0].roughness, faces[1].roughness);
        const float2 alpha = widths * widths;
        const float roughness = metal::sqrt(metal::sqrt(metal::dot(alpha * alpha, float2(1.0F - rear, rear))));
        return float4(metal::mix(front.spread, back.spread, rear), roughness);
    };
    const bool distinct = faces[0].roughness != faces[1].roughness || metal::any(front.spread != back.spread);
    const float4 finish = whole > 0.0F && distinct ? through() : float4(front.spread, faces[0].roughness);
    const auto face = roughened(dielectric_surface(float3(1.0F), finish.w), finish.xyz, held.site);
    return held.raised(relief + front.height).with<&Surface_state::surface, &Surface_state::constituent>(filled(face, medium, whole), uint(material_solid_constituent_matrix)) >> inclusions;
}

template <uint Count, typename Body>
inline auto material_solid::cleaved(const Surface_state held, const Body body) const -> Surface_state {
    if constexpr (Count == 0U) {
        return body(held);
    } else {
        const auto older = [&](const Surface_state before) { return cleaved<Count - 1U>(before, body); };
        const Surface_state cut = clefts[Count - 1U].over(held, matrix, older);
        return cut.with<&Surface_state::stock>(held.stock);
    }
}

inline auto material_solid::operator()(const Surface_state held) const -> Surface_state {
    return cleaved(held, [&](const Surface_state stock) { return formed(stock); });
}

#endif
