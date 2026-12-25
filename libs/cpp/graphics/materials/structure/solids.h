#pragma once

#include "../../shading/optics.h"
#include "../weathering/handling.h"
#include "fractures.h"
#include "layering.h"
#include "strands.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_solid_figures = 3, material_solid_inclusions = 2, material_solid_clefts = 2 };

#ifdef __METAL_VERSION__
constexpr constant float leveled_melt = 2.0F;
constexpr constant float transport_share = 0.75F;
#endif

typedef enum material_solid_constituent : uint32_t { material_solid_constituent_matrix, material_solid_constituent_inclusion, material_solid_constituent_crack, material_solid_constituents } material_solid_constituent;

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_medium {
    packed_float3 absorption PARAMETER(parameter_unit_per_meter, 0.0F, 1000000.0F, "Light the body absorbs per channel, linear Rec.709") USUAL(0.0F, 200.0F);
    packed_float3 scattering PARAMETER(parameter_unit_per_meter, 0.0F, 1000000.0F, "Light the body turns aside per channel") USUAL(0.0F, 5000.0F);
    float asymmetry PARAMETER(parameter_unit_one, -0.99F, 0.99F, "Mean cosine of that turn, 0 for a scattering given as reduced");
    float ior PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Index of refraction") USUAL(1.3F, 1.8F);
    float dispersion PARAMETER(parameter_unit_one, 0.0F, 0.2F, "Reciprocal of the Abbe number") USUAL(0.0F, 0.04F);
} material_medium;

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

typedef struct material_face {
    material_figure figures MEANING("Cuts of a roller, a hammer, an acid or a blast, added to each other")[material_solid_figures];
    packed_float2 swell PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Height and width of the waves left where the face set");
    float draw PARAMETER(parameter_unit_one, 0.0F, 200.0F, "Further length of a wave down the face over its width, 0 for round ones");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness between the cuts");
    uint32_t seed MEANING("Draw of the face");
    STAGE
#ifdef __METAL_VERSION__
    auto operator()(const Surface_location at, const uint field) const -> struct Figure_relief;
#endif
} material_face;

typedef struct material_zoning {
    material_layering layers MEANING("Layers the body grew or was poured in, the first grade of their beds scaling the second substance");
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

typedef struct material_inclusions {
    simd_float4 color MEANING("Color of a solid, linear Rec.709, and the share of it that is matter, 0 for gas");
    float content PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Share of the volume they take") USUAL(0.0F, 0.02F);
    float diameter PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Median breadth") USUAL(0.0001F, 0.01F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Octaves from the median breadth to the finest and coarsest") USUAL(0.0F, 2.0F);
    float elongation PARAMETER(parameter_unit_one, 0.0F, 50.0F, "Further length over breadth, 0 for round ones");
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction they are drawn out in");
    float disorder PARAMETER(parameter_unit_radian, 0.0F, 3.1416F, "Largest turn from that direction");
    packed_float2 depth PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Depth of the first and the last over the thickness");
    float clustering PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Spread of the logarithm of the content between rich and poor places");
    float cluster PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Size of a rich place");
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Wander of an outline over its radius");
    uint32_t seed MEANING("Draw of the melt");
    STAGE
} material_inclusions;

typedef struct material_clefts {
    material_fractures cracks;
    float depth PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Depth the cracks reach below the face, 0 for none");
    float air PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a crack that stayed open and turns light back");
    float hackle PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Width of the steps a crack leaves as it runs");
    float contrast PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Difference between open and healed places");
    float groove PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Depth of the cut where a crack meets the face");
    STAGE
} material_clefts;

typedef struct material_solid {
    material_medium matrix;
    material_zoning zoning;
    material_inclusions inclusions MEANING("What hangs in it: bubbles, stones, matter it swallowed")[material_solid_inclusions];
    material_clefts clefts MEANING("Cracks seen through it")[material_solid_clefts];
    material_face faces MEANING("Near face and far face")[2];
    packed_float2 cords PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Path that streaks of unequal melt add through the body, and their width");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Thickness between the faces") USUAL(0.002F, 0.1F);
    STAGE
} material_solid;

#ifdef __METAL_VERSION__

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
};

// --- [OPERATIONS] ----------------------------------------------------------------------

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

static inline auto filled(metal_surface_properties surface, const material_medium medium, const float thickness) -> metal_surface_properties {
    const float3 extinction = float3(medium.absorption) + float3(medium.scattering);
    const float3 albedo = safe_div(float3(medium.scattering), extinction);
    const float depth = safe_div(1.0F, metal::dot(extinction, float3(1.0F / 3.0F)));
    const float3 similarity = metal::sqrt((1.0F - albedo) / (1.0F - medium.asymmetry * albedo));
    surface.transmission = float4(metal::exp(-extinction * depth), absorbed(medium, thickness).a);
    surface.scattering = float4(albedo, medium.asymmetry);
    surface.transmission_depth = depth;
    surface.subsurface = float4((1.0F - similarity) * (1.0F - 0.139F * similarity) / (1.0F + 1.17F * similarity), 1.0F);
    surface.subsurface_radius = float4(safe_div(float3(1.0F), extinction), medium.asymmetry);
    surface.ior = medium.ior;
    surface.dispersion = medium.dispersion;
    surface.thickness = thickness;
    return surface;
}

static inline auto metallic_beneath(const metal_surface_properties host, const float3 reflectance, const float roughness, const float depth) -> metal_surface_properties {
    auto surface = beneath(host, float3(1.0F));
    surface.conductor = float4(reflectance, 1.0F);
    surface.edge = packed_float3(float3(1.0F));
    surface.roughness = roughness;
    return depth > 0.0F ? overlaid(surface, absorbed(medium_in(host), 2.0F * depth * host.thickness).rgb, host.ior, host.roughness, 0.0F) : surface;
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

static inline auto swelled(const Surface_location at, const float draw, const float2 swell, const float hurst, const uint seed) -> Dual<2> {
    constexpr uint octaves = 6U;
    const Surface_location drawn_out = at * (1.0F / float3(1.0F, 1.0F + draw, 1.0F));
    const auto waved = [&] {
        const Wander field = wander<octaves>(drawn_out.point, swell.y, hurst, 1.0F, drawn_out.footprint(), seed);
        return Dual<2>(field.shift.x, drawn_out.differential(float3(field.rate[0].x, field.rate[1].x, field.rate[2].x))) * swell.x;
    };
    return swell.x > 0.0F && swell.y > 0.0F ? waved() : Dual<2>(0.0F);
}

inline auto material_figure::operator()(const Surface_location at, const uint field) const -> Figure_relief {
    struct Crests {
        float weight;
        float2 slope;
    };

    constexpr float sharpest = 0x1p-6F;
    constexpr float fading = 4.0F;
    const float2 heading = bearing(direction);
    const float2 rate = safe_div(float2(1.0F), float2(pitch));
    const Dual<2> across = plane_axis(at, heading) * rate.x;
    const Dual<2> along = plane_axis(at, float2(-heading.y, heading.x)) * rate.y;
    const auto impressed = [&] {
        const float ended = float(rate.y > 0.0F);
        const float crest = 2.0F + flattening;
        const float2 place(across.value, along.value);
        const float softness = metal::max(0.25F * rounding, sharpest);
        const float limit = 1.5F - 0.5F * scatter;
        const float unmet = metal::max(metal::exp(-(1.0F + 0.5F * spread) / softness), FLT_MIN);
        const float seen = noise_visibility(metal::max(metal::length(across.slope), metal::length(along.slope)));
        const Crests met = fold(Steps<9U>(ended > 0.0F ? 9U : 3U), Crests{unmet, float2(0.0F)}, [&](const uint index, const Crests held) {
            const float row = metal::floor(place.y) + ended * (float(index / 3U) - 1.0F);
            const float shift = stagger * (row - 2.0F * metal::floor(0.5F * row));
            const float2 site(metal::floor(place.x - shift) + float(index % 3U) - 1.0F, row);
            const float4 draw = drawn(int4(int2(site), 0, 0), field);
            const float2 offset = (place - site - 0.5F - float2(shift, 0.0F) - scatter * (draw.xy - 0.5F)) * float2(1.0F, ended);
            const float reach = metal::max(metal::length(offset), FLT_EPSILON);
            const float fall = metal::powr(reach, crest);
            const float2 inside = metal::saturate(fading * (1.0F - metal::abs(offset) / limit));
            const float2 kept = inside * inside * (3.0F - 2.0F * inside);
            const float2 closing = 6.0F * inside * (1.0F - inside) * (fading / limit) * kept.yx;
            const float weight = metal::exp((spread * (draw.z - 0.5F) - fall) / softness);
            const float whole = kept.x * kept.y;
            return Crests{held.weight + weight * whole, held.slope - weight * (whole * crest * fall / (reach * reach) * offset + softness * metal::copysign(closing, offset))};
        });
        const float scale = depth * metal::exp2(crest);
        const float2 climb = seen * scale * met.slope / met.weight;
        const float2 lost = (1.0F - seen * seen) * depth * depth * 4.0F * crest * crest / (2.0F * crest - 1.0F) * float2(1.0F, ended);
        const auto pushed = [](const Dual<2> axis) { return float3(axis.slope * axis.slope, axis.slope.x * axis.slope.y); };
        return Figure_relief{Dual<2>(seen * (depth + scale * softness * metal::log(met.weight)), climb.x * across.slope + climb.y * along.slope), lost.x * pushed(across) + lost.y * pushed(along)};
    };
    return depth != 0.0F && rate.x > 0.0F ? impressed() : Figure_relief{Dual<2>(0.0F), float3(0.0F)};
}

inline auto material_face::operator()(const Surface_location at, const uint field) const -> Figure_relief {
    return fold(Steps<material_solid_figures>(), Figure_relief{swelled(at, draw, float2(swell), leveled_melt, field), float3(0.0F)}, [&](const uint index, const Figure_relief held) {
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
        const float bed = layers.beds.thickness > 0.0F ? layer(layers.beds, flat, branch(layers.seed, layers.beds.seed)).grade.x : 1.0F;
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
    constexpr uint crowding = 4U;
    constexpr float narrowest = 0.7F;
    constexpr float widest = 1.3F;
    constexpr float ripening = 0.125F;
    constexpr float volume = 0.25F * (widest * widest + narrowest * narrowest) * (widest + narrowest) * (1.0F - 0.75F * ripening);
    constexpr float backward = 0.28F;
    constexpr float section = 1.5F;
    const Surface_location at = held.stock;
    const material_medium host = medium_in(held.surface);
    const float body = held.surface.thickness;
    const float pixel = at.footprint();
    const float gas = 1.0F - color.a;
    const float critical = 1.0F / held.surface.ior;
    const float drawn_out = 1.0F + elongation;
    const auto suspended = [&] {
        const float filling = content / float(grades) * metal::max(depth.y - depth.x, 0.0F) * uneven(at.point, cluster, 0.6F, clustering, pixel, branch(seed, 2U));
        const float2 strayed = raggedness > 0.0F ? raggedness * wander(at.point, diameter, 0.7F, 1.0F, pixel, branch(seed, 3U)).shift.xy : float2(0.0F);
        const Immersed found = fold(Steps<grades>(), Immersed{}, [&](const uint grade, const Immersed before) {
            const float size = diameter * metal::exp2(spread * (1.0F - float(grade)));
            const float cell = widest * (1.0F + raggedness) * drawn_out * size;
            const float crowd = filling * body * cell * cell / (volume * M_PI_F / 6.0F * drawn_out * size * size * size);
            const Steps<crowding> layers(metal::ceil(crowd));
            const float shown = metal::min(crowd, float(crowding));
            const float seen = noise_visibility(pixel / size);
            const float stopped = (1.0F - seen * safe_div(shown, crowd)) * section * filling / size;
            const Immersed hazed{before.open, before.light, before.chord, before.absorption + stopped * color.a * (1.0F - color.rgb), before.scattering + stopped * metal::mix(float3(backward), color.rgb, color.a)};
            const auto counted = [&](const Scattered_place place, const Immersed over) {
                const float ripe = metal::saturate((1.0F - place.draw.w * float(layers.count) / shown) / ripening);
                const auto grown = [&] {
                    const Scattered_place lying = place.turned(direction + disorder * (2.0F * place.form.x - 1.0F));
                    const float radius = 0.5F * size * metal::mix(narrowest, widest, place.form.y) * ripe;
                    const Dual<2> rim = length(lying.across * (1.0F / (radius * drawn_out)) + strayed.x, lying.along * (1.0F / radius) + strayed.y);
                    const float clear = seen * gas * coverage(rim - critical).value;
                    const float gone = 2.0F * radius * metal::sqrt(metal::max(1.0F - rim.value * rim.value, 0.0F));
                    const float4 passed = absorbed(host, 2.0F * body * metal::mix(depth.x, depth.y, place.draw.z));
                    const Immersed next = over.behind(metal::mix(float3(1.0F), color.rgb, color.a) * passed.rgb, (seen * coverage(rim - 1.0F).value - clear) * passed.a);
                    return Immersed{next.open, next.light, next.chord - clear * gone, next.absorption, next.scattering};
                };
                return ripe > 0.0F ? grown() : over;
            };
            return seen > 0.0F ? strewn(at, cell, layers, branch(seed, 4U + grade), hazed, counted) : hazed;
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

    constexpr float drawn_out = 7.0F;
    constexpr float ragged = 0.35F;
    const auto cracked = [&] {
        material_fractures set = cracks;
        set.filling.alteration_reach = depth;
        const material_medium host = medium_in(held.surface);
        const Fracture_frame frame = framed(set, held.stock);
        const float3 pole = inward(held.stock);
        const Fractured sound{Dual<2>(INFINITY), 0.0F, 0.0F, 0.0F, float3(0.0F), 0U, held.stock, 0U};
        const auto veiled = [&](const Fracture at, const Veiled over) {
            const Fractured found = opened(set, frame, at, 0.0F, sound);
            const float facing = -metal::dot(found.normal, pole);
            const float run = (found.edge.value + found.opening) / metal::max(facing, FLT_EPSILON);
            const auto sheet = [&] {
                const float3 strike = safe_normalize(metal::cross(found.normal, pole));
                const float3 dip = metal::cross(found.normal, strike);
                const float3 place = held.stock.point + run * pole;
                const float3 stepped(metal::dot(place, strike), metal::dot(place, dip) / drawn_out, float(found.name & 0xFFFU) * hackle);
                const float4 broken = wander(stepped, 8.0F * hackle, 0.45F, 1.0F, frame.blur, branch(set.seed, 60U)).shift;
                const float ended = 1.0F - metal::smoothstep(ragged, 1.0F, run / depth + ragged * broken.x);
                const float face = dielectric_fresnel(facing, 1.0F / held.surface.ior);
                return ended * 2.0F * face / (1.0F + face) * metal::saturate(air * (1.0F + contrast * (broken.w + broken.y)));
            };
            const auto seen = [&] {
                const Dual<2> line = coverage(found.edge) * found.presence;
                const float4 passed = absorbed(host, 2.0F * run);
                const float share = facing > 0.0F && run < depth / (1.0F - ragged) ? found.presence * sheet() * passed.a : 0.0F;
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
    const float whole = thickness + (faced.height - held.height).value + faces[1](held.site, part(1U)).height.value + swelled(held.stock, faces[1].draw, float2(cords), leveled_melt, part(2U)).value;
    const Surface_state grown = faced.with<&Surface_state::surface>(filled(faced.surface, matrix, metal::max(whole, 0.0F))) >> zoning;
    const Surface_state bubbled = fold(Steps<material_solid_inclusions>(), grown, [&](const uint index, const Surface_state before) { return before >> inclusions[index]; });
    return fold(Steps<material_solid_clefts>(), bubbled, [&](const uint index, const Surface_state before) { return before >> clefts[index]; });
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

PRESET material_face material_face_floated = {.swell = {8.0e-7F, 0.06F}, .draw = 5.0F};
PRESET material_face material_face_rolled = {.swell = {2.0e-5F, 0.03F}, .draw = 1.0F};
PRESET material_face material_face_reeded = {.figures = {{.pitch = {0.0127F, 0.0F}, .depth = 0.0016F, .rounding = 0.1F, .spread = 0.01F}}, .swell = {2.0e-5F, 0.03F}};
PRESET material_face material_face_fluted = {.figures = {{.pitch = {0.025F, 0.0F}, .depth = -0.0022F, .rounding = 0.15F, .spread = 0.01F}}, .swell = {2.0e-5F, 0.03F}};
PRESET material_face material_face_hammered = {.figures = {{.pitch = {0.0085F, 0.0085F}, .depth = -4.5e-4F, .rounding = 0.35F, .scatter = 0.85F, .spread = 0.35F}}, .swell = {4.0e-5F, 0.03F}};
PRESET material_face material_face_rain = {.figures = {{.pitch = {0.0042F, 0.024F}, .depth = 4.2e-4F, .stagger = 0.5F, .rounding = 0.45F, .scatter = 0.95F, .spread = 0.5F}, {.pitch = {0.0021F, 0.0036F}, .depth = 6.0e-5F, .rounding = 0.6F, .scatter = 1.0F, .spread = 0.8F}}, .swell = {5.0e-5F, 0.03F}};
PRESET material_face material_face_wavy = {.swell = {2.2e-4F, 0.024F}, .draw = 0.6F};
PRESET material_face material_face_acid_etched = {.figures = {{.pitch = {4.0e-5F, 4.0e-5F}, .depth = -2.2e-6F, .rounding = 0.2F, .scatter = 1.0F, .spread = 0.4F}, {.pitch = {6.0e-4F, 6.0e-4F}, .depth = -4.0e-6F, .rounding = 0.5F, .scatter = 1.0F, .spread = 0.6F}}, .roughness = 0.1F};
PRESET material_face material_face_sandblasted = {.figures = {{.pitch = {1.3e-4F, 1.3e-4F}, .depth = -1.4e-5F, .flattening = -0.5F, .scatter = 1.0F, .spread = 0.6F}, {.pitch = {9.0e-4F, 9.0e-4F}, .depth = -4.0e-5F, .flattening = -0.6F, .scatter = 1.0F, .spread = 0.9F}}, .roughness = 0.2F};
PRESET material_face material_face_cast = {.figures = {{.pitch = {0.03F, 0.045F}, .depth = -9.0e-4F, .rounding = 0.6F, .scatter = 1.0F, .spread = 0.8F}, {.pitch = {0.004F, 0.0055F}, .depth = -6.0e-5F, .rounding = 0.6F, .scatter = 1.0F, .spread = 0.9F}}, .swell = {8.0e-4F, 0.07F}};
PRESET material_face material_face_scalloped = {.figures = {{.pitch = {0.16F, 0.13F}, .depth = -0.022F, .rounding = 0.12F, .scatter = 0.8F, .spread = 0.35F}, {.pitch = {0.011F, 0.011F}, .depth = -2.5e-4F, .rounding = 0.4F, .scatter = 1.0F, .spread = 0.8F}}, .swell = {0.02F, 0.7F}, .roughness = 0.09F};

PRESET material_inclusions material_inclusions_seeds = {.content = 0.015F, .diameter = 0.0016F, .spread = 1.3F, .elongation = 0.15F, .disorder = 3.1416F, .depth = {0.15F, 0.85F}, .clustering = 0.6F, .cluster = 0.05F};
PRESET material_inclusions material_inclusions_drawn_seeds = {.content = 2.6e-4F, .diameter = 4.0e-4F, .spread = 0.8F, .elongation = 1.2F, .direction = 1.5708F, .disorder = 0.1F, .depth = {0.1F, 0.9F}, .clustering = 1.0F, .cluster = 0.06F};
PRESET material_inclusions material_inclusions_stones = {.color = {0.75F, 0.72F, 0.66F, 1.0F}, .content = 3.0e-5F, .diameter = 0.001F, .spread = 0.8F, .elongation = 0.2F, .disorder = 3.1416F, .depth = {0.1F, 0.9F}, .raggedness = 0.5F, .seed = 1U};

PRESET material_clefts material_clefts_quenched = {
    .cracks = {.walls = {.amplitude = 0.002F, .reach = 0.03F, .hurst = 0.8F, .ductility = 0.4F}, .spacing = {0.05F, 0.05F, 0.03F}, .turn = 0.7F, .spread = 0.8F, .bend = 0.5F, .share = 1.0F, .aperture = 4.0e-4F, .aperture_spread = 0.5F, .scaling = 0.7F, .divisions = 8U, .division = 0.85F},
    .depth = 0.0045F, .air = 0.35F, .hackle = 6.0e-4F, .contrast = 1.2F, .groove = 4.0e-4F
};

PRESET material_zoning material_zoning_agate = {
    .layers = {.beds = {.contrast = {1.8F, 0.0F, 0.0F, 0.0F}, .coherence = {0.4F, 0.0F, 0.0F, 0.0F}, .thickness = 0.0012F, .variation = 0.9F, .correlation = 0.3F, .extent = 60.0F, .pinching = 0.6F, .gradation = 0.2F, .doublings = 5U}, .inclination = 1.5708F, .curvature = 9.0F},
    .second = {.absorption = {60.0F, 190.0F, 420.0F}, .scattering = {500.0F, 540.0F, 600.0F}, .ior = 1.54F}, .share = 0.6F, .clouding = 0.8F, .cloud = 0.004F, .stretch = 5.0F, .hurst = 0.6F
};

PRESET material_solid material_solid_agate = {.matrix = {.absorption = {9.0F, 14.0F, 24.0F}, .scattering = {180.0F, 200.0F, 230.0F}, .ior = 1.54F}, .zoning = material_zoning_agate, .thickness = 0.01F};
