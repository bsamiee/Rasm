#pragma once

#include "fractures.h"
#include "layering.h"
#include "../../shading/primitives.h"
#include "../stage.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_solid_figures = 3, material_solid_inclusions = 2, material_solid_clefts = 2 };

typedef enum material_solid_constituent : uint32_t { material_solid_constituent_matrix, material_solid_constituent_inclusion, material_solid_constituent_crack, material_solid_constituents } material_solid_constituent;

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_medium {
    packed_float3 absorption PARAMETER(parameter_unit_per_meter, 0.0F, 1000000.0F, "Light the body absorbs per channel, linear Rec.709") USUAL(0.0F, 200.0F);
    packed_float3 scattering PARAMETER(parameter_unit_per_meter, 0.0F, 1000000.0F, "Light the body turns aside per channel") USUAL(0.0F, 5000.0F);
    float asymmetry PARAMETER(parameter_unit_one, -0.99F, 0.99F, "Mean cosine of that turn, 0 for a scattering given as reduced");
    float ior PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Index of refraction") USUAL(1.3F, 1.8F);
    float dispersion PARAMETER(parameter_unit_one, 0.0F, 0.2F, "Reciprocal of the Abbe number") USUAL(0.0F, 0.04F);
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
    STAGE
} material_solid;

#ifdef __METAL_VERSION__

#include "../../shading/diffuse.h"
#include "../../shading/optics.h"
#include "../../shading/pigment.h"
#include "../weathering/handling.h"
#include "strands.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float leveled_melt = 2.0F;
constexpr constant float transport_share = 0.75F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Figure_relief {
    Dual<2> height;
    float3 spread;

    friend auto operator+(const Figure_relief a, const Figure_relief b) -> Figure_relief { return {a.height + b.height, a.spread + b.spread}; }
};

struct Immersed {
    float open = 1.0F;
    float3 light = float3(0.0F);
    float chord = 0.0F;
    float3 absorption = float3(0.0F);
    float3 scattering = float3(0.0F);

    auto behind(const float3 color, const float share) const -> Immersed { return {open * (1.0F - share), light + open * share * color, chord, absorption, scattering}; }

    auto within(const Immersed next, const float seen) const -> Immersed {
        return {open * (1.0F - seen * (1.0F - next.open)), light + open * seen * next.light, chord + seen * next.chord, absorption + next.absorption, scattering + next.scattering};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Stage, uint Count>
static inline auto operator>>(const Surface_state held, const Stage (&stages)[Count]) -> Surface_state {
    return fold(Steps<Count>(), held, [&](const uint index, const Surface_state before) { return stages[index](before); });
}

// --- [MEDIA]

static inline auto blended(const material_medium first, const material_medium second, const float share) -> material_medium {
    const float2 turned(metal::dot(float3(first.scattering), float3(1.0F - share)), metal::dot(float3(second.scattering), float3(share)));
    return {metal::mix(float3(first.absorption), float3(second.absorption), share),
        metal::mix(float3(first.scattering), float3(second.scattering), share),
        safe_div(metal::dot(turned, float2(first.asymmetry, second.asymmetry)), turned.x + turned.y),
        metal::mix(first.ior, second.ior, share),
        metal::mix(first.dispersion, second.dispersion, share)};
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

static inline auto filled(const metal_surface_properties surface, const material_medium medium, const float thickness) -> metal_surface_properties {
    const float3 extinction = float3(medium.absorption) + float3(medium.scattering);
    const float3 albedo = safe_div(float3(medium.scattering), extinction);
    const float depth = safe_div(1.0F, metal::dot(extinction, float3(1.0F / 3.0F)));
    const float3 similarity = metal::sqrt((1.0F - albedo) / (1.0F - medium.asymmetry * albedo));
    const float3 diffused = (1.0F - similarity) * (1.0F - shading::hulst_color.x * similarity) / (1.0F + shading::hulst_color.y * similarity);
    return with<&metal_surface_properties::transmission, &metal_surface_properties::scattering, &metal_surface_properties::transmission_depth, &metal_surface_properties::subsurface, &metal_surface_properties::subsurface_radius, &metal_surface_properties::ior, &metal_surface_properties::dispersion, &metal_surface_properties::thickness>(
        surface, float4(metal::exp(-extinction * depth), absorbed(medium, thickness).a), float4(albedo, medium.asymmetry), depth, float4(diffused, 1.0F), float4(safe_div(float3(1.0F), extinction), medium.asymmetry), medium.ior, medium.dispersion, thickness);
}

static inline auto metallic_beneath(const metal_surface_properties host, const float3 reflectance, const float roughness, const float depth) -> metal_surface_properties {
    const auto conducting = with<&metal_surface_properties::conductor, &metal_surface_properties::edge, &metal_surface_properties::roughness>(beneath(host, float3(1.0F)), float4(reflectance, 1.0F), float3(1.0F), roughness);
    return depth > 0.0F ? overlaid(conducting, absorbed(medium_in(host), 2.0F * depth * host.thickness).rgb, host.ior, host.roughness, 0.0F) : conducting;
}

static inline auto inward(const Surface_location at) -> float3 { return safe_normalize(metal::cross(at.dx, at.dy)); }

static inline auto immersed(const Surface_state held, const Immersed found, const uint kind) -> Surface_state {
    const material_medium host = medium_in(held.surface);
    const float share = 1.0F - found.open;
    const material_medium clouded{float3(host.absorption) + found.absorption, (1.0F - host.asymmetry) * float3(host.scattering) + found.scattering, 0.0F, host.ior, host.dispersion};
    const auto body = filled(held.surface, metal::any(found.absorption + found.scattering > 0.0F) ? clouded : host, metal::max(held.surface.thickness + found.chord, 0.0F));
    const Surface_state clear = held.with<&Surface_state::surface>(body);
    return share > 0.0F ? clear.replaced(beneath(body, found.light / share), share, kind) : clear;
}

// --- [FACES]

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

// --- [DEPTH]

inline auto material_zoning::operator()(const Surface_state held) const -> Surface_state {
    constexpr uint slices = 4U;
    constexpr float finest = 0x1p-4F;
    const float thickness = held.surface.thickness;
    const float side = metal::max(-held.edge.value, 0.0F);
    const float reach = held.surface.transmission_depth > 0.0F ? metal::min(thickness, held.surface.transmission_depth) : thickness;
    const float3 pole = inward(held.stock);
    const auto load = [&](const float depth) {
        const Surface_location at{held.stock.point + depth * pole, held.stock.dx, held.stock.dy};
        const float near = metal::min(depth, side);
        const float front = closing > 0.0F && closing < 1.0F ? metal::min(near, (thickness - depth) * closing / (1.0F - closing)) : near;
        const Strata_point flat = restored(layers, at);
        const float bed = layers.beds.thickness > 0.0F ? layers.bed(flat, Gradings::of(grading)).grade.x : 1.0F;
        const float blur = metal::max(at.footprint(), finest * metal::min(reach, cloud));
        return smootherstep(skin, skin + onset, front) * bed * uneven(flat.position() / float3(1.0F + stretch, 1.0F, 1.0F + stretch), cloud, hurst, clouding, blur, branch(seed, 1U));
    };
    const auto mingled = [&] {
        const float mean = fold(Steps<slices>(), 0.0F, [&](const uint index, const float sum) { return sum + load(reach * (float(index) + 0.5F) / float(slices)); }) / float(slices);
        return held.with<&Surface_state::surface>(filled(held.surface, blended(medium_in(held.surface), second, 1.0F - metal::exp(-share * mean)), thickness));
    };
    return share > 0.0F && thickness > 0.0F ? mingled() : held;
}

inline auto material_inclusions::operator()(const Surface_state held) const -> Surface_state {
    constexpr uint grades = 3U;
    constexpr float ripened_area = 2.0F / 3.0F;
    constexpr float ripened_volume = 3.0F / 16.0F * M_PI_F;
    constexpr float refracted = 0.25F;
    constexpr float shadow_of_ball = 1.5F;
    const Surface_location at = held.stock;
    const material_medium host = medium_in(held.surface);
    const float body = held.surface.thickness;
    const float critical = 1.0F / held.surface.ior;
    const float bounded = 1.0F + farthest_deviation * raggedness;
    const float drawn_out = 1.0F + elongation;
    const auto suspended = [&] {
        const float pixel = at.footprint();
        const float falloff = metal::exp2(spread);
        const float largest = diameter * falloff;
        const float filling = content / float(grades) * metal::max(deepest - shallowest, 0.0F) * uneven(at.point, cluster, brownian, clustering, pixel, branch(seed, 2U));
        const float share = shadow_of_ball * filling * body * drawn_out * bounded * bounded / (ripened_volume * largest) * (1.0F + falloff + falloff * falloff);
        const float2 strayed = raggedness > 0.0F ? raggedness * wander(at.point, diameter, brownian, 1.0F, pixel, branch(seed, 3U)).standard().xy : float2(0.0F);
        const float reflected = 1.0F - critical * critical;
        const float3 turned = metal::mix(float3(reflected * (reflected + refracted)), float3(color), matter);
        const auto swallowed = [&](const Immersed over, const Strewn<2> place) {
            const auto lying = rotation(-direction - disorder * (2.0F * place.draw.y - 1.0F)) * place.local;
            const float ripe = bounded * metal::rsqrt(metal::max(1.0F - place.draw.x * place.draw.x, FLT_EPSILON));
            const Dual<2> rim = length(lying[0] * ripe + strayed.x, lying[1] * (ripe * drawn_out) + strayed.y);
            const float clear = (1.0F - matter) * coverage(rim - critical).value;
            const float gone = 2.0F * place.radius / (ripe * drawn_out) * metal::sqrt(metal::max(1.0F - rim.value * rim.value, 0.0F));
            const float4 passed = absorbed(host, 2.0F * body * metal::mix(shallowest, deepest, place.draw.z));
            return with<&Immersed::chord>(over.behind(metal::mix(float3(1.0F), float3(color), matter) * passed.rgb, (coverage(rim - 1.0F).value - clear) * passed.a), over.chord - clear * gone);
        };
        const Immersed found = strewn<2>(Strewing{.share = share, .size = largest * drawn_out * bounded, .ratio = 1.0F / falloff, .falloff = falloff, .levels = grades}, at, branch(seed, 4U), Immersed{}, swallowed, [&](const Immersed over, const Immersed drawn_in, const Strewn_level sieve) {
            const float stopped = (1.0F - sieve.seen) * sieve.share * ripened_area / (drawn_out * bounded * bounded * body);
            return over.within(with<&Immersed::absorption, &Immersed::scattering>(drawn_in, stopped * matter * (1.0F - float3(color)), stopped * turned), sieve.seen);
        });
        return immersed(held, found, material_solid_constituent_inclusion);
    };
    return content > 0.0F && diameter > 0.0F && body > 0.0F ? suspended() : held;
}

inline auto material_clefts::operator()(const Surface_state held) const -> Surface_state {
    struct Veiled {
        Immersed seen;
        Dual<2> cut;
    };

    const auto cracked = [&] {
        const float ragged = fraying / farthest_deviation;
        material_fractures set = cracks;
        set.filling.alteration_reach = depth;
        const material_medium host = medium_in(held.surface);
        const Fracture_frame frame = framed(set, held.stock);
        const float3 pole = inward(held.stock);
        const Fractured sound{.edge = INFINITY, .stock = held.stock, .gathering = frame.gathering};
        const auto veiled = [&](const Fracture at, const Veiled over) {
            const Fractured found = opened(set, frame, at, 0.0F, sound);
            const float facing = -metal::dot(found.normal, pole);
            const float run = (found.edge.value + found.opening) / metal::max(facing, FLT_EPSILON);
            const auto sheet = [&] {
                const float3 strike = safe_normalize(metal::cross(found.normal, pole));
                const float3 dip = metal::cross(found.normal, strike);
                const float3 place = held.stock.point + run * pole;
                const float3 stepped(metal::dot(place, strike), metal::dot(place, dip) / (1.0F + stretch), float(found.name & 0xFFFU) * hackle);
                const float4 broken = wander(stepped, hackle, set.walls.hurst, 1.0F, frame.blur, branch(set.seed, 60U)).standard();
                const float ended = 1.0F - smootherstep(1.0F - fraying, 1.0F, run / depth + ragged * broken.x);
                const float face = dielectric_fresnel(facing, 1.0F / held.surface.ior);
                return ended * 2.0F * face / (1.0F + face) * metal::saturate(air * (1.0F + contrast * broken.y));
            };
            const auto seen = [&] {
                const Dual<2> line = coverage(found.edge) * found.presence;
                const float4 passed = absorbed(host, 2.0F * run);
                const float share = facing > 0.0F && run < depth * (1.0F + fraying) ? found.presence * sheet() * passed.a : 0.0F;
                return Veiled{over.seen.behind(float3(1.0F), air * line.value).behind(passed.rgb, share), max(over.cut, line)};
            };
            return found.presence > 0.0F ? seen() : over;
        };
        const Veiled clear{Immersed{}, Dual<2>(0.0F)};
        const Veiled parted = set.divisions > 0U ? network(set, frame, clear, veiled).state : clear;
        const Veiled all = fold(Steps<material_fracture_sheets>(set.sheets), parted, [&](const uint generation, const Veiled over) { return sheets(set, frame, generation, over, veiled); });
        return grown_over(immersed(held, all.seen, material_solid_constituent_crack), all.cut * -groove);
    };
    return depth > 0.0F ? cracked() : held;
}

// --- [SOLID]

inline auto material_solid::operator()(const Surface_state held) const -> Surface_state {
    const auto part = [&](const uint index) { return branch(faces[0].seed, uint(material_solid_figures) + index); };
    const Surface_state faced = held.with<&Surface_state::surface, &Surface_state::constituent>(dielectric_surface(float3(1.0F)), uint(material_solid_constituent_matrix)) >> faces[0];
    const float whole = thickness + (faced.height - held.height).value + faces[1](held.site, part(1U)).height.value + swelled(held.stock, faces[1].draw, cords, leveled_melt, part(2U)).value;
    return faced.with<&Surface_state::surface>(filled(faced.surface, matrix, metal::max(whole, 0.0F))) >> zoning >> inclusions >> clefts;
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_medium material_medium_clear_glass = {.absorption = {14.0F, 4.5F, 5.3F}, .ior = 1.5234F, .dispersion = 0.0156F};
PRESET material_medium material_medium_low_iron_glass = {.absorption = {3.1F, 1.0F, 1.2F}, .ior = 1.5234F, .dispersion = 0.0156F};
PRESET material_medium material_medium_bronze_glass = {.absorption = {73.4F, 95.5F, 121.1F}, .ior = 1.5234F, .dispersion = 0.0156F};
PRESET material_medium material_medium_green_glass = {.absorption = {66.6F, 25.6F, 27.1F}, .ior = 1.5234F, .dispersion = 0.0156F};
PRESET material_medium material_medium_ice = {.absorption = {0.209F, 0.042F, 0.001F}, .ior = 1.3098F, .dispersion = 0.0188F};
PRESET material_medium material_medium_white_ice = {.absorption = {0.209F, 0.042F, 0.001F}, .scattering = {130.0F, 130.0F, 130.0F}, .ior = 1.3098F, .dispersion = 0.0188F};
PRESET material_medium material_medium_water = {.absorption = {0.312F, 0.042F, 0.023F}, .ior = 1.3334F, .dispersion = 0.0179F};

PRESET material_face material_face_floated = {.swell = {.height = 8.0e-7F, .width = 0.06F}, .draw = 5.0F};
PRESET material_face material_face_rolled = {.swell = {.height = 2.0e-5F, .width = 0.03F}, .draw = 1.0F};
PRESET material_face material_face_reeded = {.figures = {{.pitch = {0.0127F, 0.0F}, .depth = 0.0016F, .rounding = 0.1F, .spread = 0.01F}}, .swell = {.height = 2.0e-5F, .width = 0.03F}};
PRESET material_face material_face_fluted = {.figures = {{.pitch = {0.025F, 0.0F}, .depth = -0.0022F, .rounding = 0.15F, .spread = 0.01F}}, .swell = {.height = 2.0e-5F, .width = 0.03F}};
PRESET material_face material_face_hammered = {.figures = {{.pitch = {0.0085F, 0.0085F}, .depth = -4.5e-4F, .rounding = 0.35F, .scatter = 0.85F, .spread = 0.35F}}, .swell = {.height = 4.0e-5F, .width = 0.03F}};
PRESET material_face material_face_rain = {.figures = {{.pitch = {0.0042F, 0.024F}, .depth = 4.2e-4F, .stagger = 0.5F, .rounding = 0.45F, .scatter = 0.95F, .spread = 0.5F}, {.pitch = {0.0021F, 0.0036F}, .depth = 6.0e-5F, .rounding = 0.6F, .scatter = 1.0F, .spread = 0.8F}}, .swell = {.height = 5.0e-5F, .width = 0.03F}};
PRESET material_face material_face_wavy = {.swell = {.height = 2.2e-4F, .width = 0.024F}, .draw = 0.6F};
PRESET material_face material_face_acid_etched = {.figures = {{.pitch = {4.0e-5F, 4.0e-5F}, .depth = -2.2e-6F, .rounding = 0.2F, .scatter = 1.0F, .spread = 0.4F}, {.pitch = {6.0e-4F, 6.0e-4F}, .depth = -4.0e-6F, .rounding = 0.5F, .scatter = 1.0F, .spread = 0.6F}}, .roughness = 0.1F};
PRESET material_face material_face_sandblasted = {.figures = {{.pitch = {1.3e-4F, 1.3e-4F}, .depth = -1.4e-5F, .flattening = -0.5F, .scatter = 1.0F, .spread = 0.6F}, {.pitch = {9.0e-4F, 9.0e-4F}, .depth = -4.0e-5F, .flattening = -0.6F, .scatter = 1.0F, .spread = 0.9F}}, .roughness = 0.2F};
PRESET material_face material_face_cast = {.figures = {{.pitch = {0.03F, 0.045F}, .depth = -9.0e-4F, .rounding = 0.6F, .scatter = 1.0F, .spread = 0.8F}, {.pitch = {0.004F, 0.0055F}, .depth = -6.0e-5F, .rounding = 0.6F, .scatter = 1.0F, .spread = 0.9F}}, .swell = {.height = 8.0e-4F, .width = 0.07F}};
PRESET material_face material_face_scalloped = {.figures = {{.pitch = {0.16F, 0.13F}, .depth = -0.022F, .rounding = 0.12F, .scatter = 0.8F, .spread = 0.35F}, {.pitch = {0.011F, 0.011F}, .depth = -2.5e-4F, .rounding = 0.4F, .scatter = 1.0F, .spread = 0.8F}}, .swell = {.height = 0.02F, .width = 0.7F}, .roughness = 0.09F};

PRESET material_inclusions material_inclusions_seeds = {.content = 0.015F, .diameter = 0.0016F, .spread = 1.3F, .elongation = 0.15F, .disorder = 3.1416F, .shallowest = 0.15F, .deepest = 0.85F, .clustering = 0.6F, .cluster = 0.05F};
PRESET material_inclusions material_inclusions_drawn_seeds = {.content = 2.6e-4F, .diameter = 4.0e-4F, .spread = 0.8F, .elongation = 1.2F, .direction = 1.5708F, .disorder = 0.1F, .shallowest = 0.1F, .deepest = 0.9F, .clustering = 1.0F, .cluster = 0.06F};
PRESET material_inclusions material_inclusions_stones = {.color = {0.75F, 0.72F, 0.66F}, .matter = 1.0F, .content = 3.0e-5F, .diameter = 0.001F, .spread = 0.8F, .elongation = 0.2F, .disorder = 3.1416F, .shallowest = 0.1F, .deepest = 0.9F, .raggedness = 0.25F, .seed = 1U};

PRESET material_clefts material_clefts_quenched = {
    .cracks = {.walls = {.amplitude = 0.002F, .reach = 0.03F, .hurst = 0.8F, .ductility = 0.4F}, .across = 0.05F, .along = 0.05F, .down = 0.03F, .turn = 0.7F, .spread = 0.8F, .bend = 0.5F, .share = 1.0F, .aperture = 4.0e-4F, .aperture_spread = 0.5F, .scaling = 0.7F, .divisions = 8U, .division = 0.85F},
    .depth = 0.0045F, .air = 0.35F, .hackle = 0.0048F, .stretch = 6.0F, .fraying = 0.65F, .contrast = 1.0F, .groove = 4.0e-4F
};

PRESET material_zoning material_zoning_agate = {
    .layers = {.beds = {.thickness = 0.0012F, .variation = 0.9F, .correlation = 0.3F, .extent = 60.0F, .pinching = 0.6F, .gradation = 0.2F, .doublings = 5U}, .inclination = 1.5708F, .curvature = 9.0F}, .grading = {.contrast = 1.8F, .coherence = 0.4F},
    .second = {.absorption = {60.0F, 190.0F, 420.0F}, .scattering = {500.0F, 540.0F, 600.0F}, .ior = 1.54F}, .share = 0.6F, .clouding = 0.8F, .cloud = 0.004F, .stretch = 5.0F, .hurst = 0.6F
};

PRESET material_solid material_solid_agate = {.matrix = {.absorption = {9.0F, 14.0F, 24.0F}, .scattering = {180.0F, 200.0F, 230.0F}, .ior = 1.54F}, .zoning = material_zoning_agate, .thickness = 0.01F};
