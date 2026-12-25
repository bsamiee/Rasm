#pragma once

#include "../../shading/pigment.h"
#include "../weathering/handling.h"
#include "strokes.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_film_colorants = 3 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_film {
    metal_colorant colorants MEANING("Substances dispersed in the film, a clear binder taking the rest")[material_film_colorants];
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Mean thickness once dry") USUAL(0.00002F, 0.002F);
    float leveling PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Wavelength of the relief that flow and surface tension smooth before the film sets") USUAL(0.0F, 0.02F);
    float cling PARAMETER(parameter_unit_one, 0.01F, 1.0F, "Thickness left on the sharpest crest over the mean");
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of thickness from place to place over the mean");
    float reach PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance between thick and thin places");
    float batch PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of thickness from unit to unit over the mean");
    float drainage PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance from the edge of a unit over which the film drains thin");
    float gathering PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Extra thickness of the band that gathers inside that edge over the mean, heavier on the side a unit leaned to") USUAL(0.0F, 0.8F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of a film of full thickness");
    float ior PARAMETER(parameter_unit_one, 1.0F, 2.5F, "Index of refraction of the binder");
    float hunger PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Gloss lost where a thirsty ground drinks the binder of a thin film");
    float chalking PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the binder weather took from the face, which leaves loose pigment in pale patches");
} material_film;

typedef struct material_runs {
    float spacing PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance between places where the film can run");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of those places that ran");
    float length PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Length of the longest run");
    float width PARAMETER(parameter_unit_meter, 0.0001F, 0.1F, "Width of the drop at its end");
    float rise PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Height of that drop above the film");
    float fall PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the film runs in");
} material_runs;

typedef struct material_blisters {
    float spacing PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance between places where the film can lift");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of those places that lifted");
    float radius PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Radius of the largest blister");
    float rise PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height of the largest blister");
    float burst PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the blisters that broke open");
} material_blisters;

typedef struct material_loss {
    material_fronts fronts MEANING("How bare patches start and spread");
    float dose PARAMETER(parameter_unit_one, 0.0F, 1000000.0F, "Time the film was exposed, in the unit of the fronts, 0 for a sound film");
    float breakage PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Film wears away along its fronts at 0 and leaves in whole plates between cracks at 1");
    float scatter PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance ahead of a front at which weak plates leave and strong ones stay behind it");
    float crazing PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance around a bare patch over which the film cracked, 0 for cracks all over") USUAL(0.0F, 0.3F);
    float cut PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Depth the cracks reach into the film, 0 for all the way through");
    float refuge PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Film outlasts in hollows of its ground above 0 and on crests below it");
    float chipping PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the film that left with the broken places of its ground, 0 for a film laid over them");
    float rolling PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Radius a melted rim draws back into, 0 for a rim that broke dry");
} material_loss;

typedef struct ROLE(finish, 0.2F) material_coating {
    material_film film;
    material_strokes strokes;
    material_runs runs;
    material_fractures cracks;
    material_blisters blisters;
    material_loss loss;
    uint32_t seed MEANING("Draw of the film");
    STAGE
#ifdef __METAL_VERSION__
    auto over(const struct Surface_state bare, const Dual<2> leveled) const -> struct Surface_state;
    template <typename Ground>
    auto over(const struct Surface_state held, const Ground ground) const -> struct Surface_state;
#endif
} material_coating;

#ifdef __METAL_VERSION__

struct Rim {
    Dual<2> inside = INFINITY;
    Dual<2> lift;
};

struct Torn_film {
    Rim rim;
    Fractured crack;
    float crazed;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LEVELING]

static inline auto softened(const Dual<2> a, const Dual<2> b, const float radius) -> Dual<2> {
    const Dual<2> gap = a - b;
    return (a + b + sqrt(gap * gap + radius * radius)) * 0.5F;
}

static inline auto widened(const Surface_state held, const float scale) -> Surface_state {
    const auto wider = [&](const Surface_location at) { return Surface_location{at.point, at.dx * scale, at.dy * scale}; };
    return held.with<&Surface_state::site, &Surface_state::stock>(wider(held.site), wider(held.stock));
}

static inline auto loaded(const material_film film, const Surface_state bare, const Dual<2> swell, const uint seed) -> Dual<2> {
    const float4 draws = unit_draws(int4(as_type<int>(bare.element), 0, 0, 0), seed);
    const auto edged = [&] {
        const float place = metal::min(bare.edge.value, 0.0F) / film.drainage;
        const float thinned = (1.0F - film.cling) * metal::exp(place);
        const float leaned = film.gathering * (1.0F + metal::dot(safe_normalize(bare.edge.slope), bearing(math_tau * draws.x)));
        const float gathered = leaned * metal::exp(1.0F + place);
        return bare.edge.mapped(1.0F - thinned - gathered * place, bare.edge.value < 0.0F ? -(thinned + gathered * (1.0F + place)) / film.drainage : 0.0F);
    };
    const float poured = metal::max(1.0F + film.batch * normal_quantile(draws.y), film.cling);
    return exp(swell * film.unevenness) * (film.drainage > 0.0F ? edged() : Dual<2>(1.0F)) * poured;
}

static inline auto sagged(const material_runs runs, const Surface_location at, const uint seed) -> Dual<2> {
    constexpr float2 tail(0.35F, 0.3F);
    constexpr float smallest = 0.4F;
    constexpr float margin = 0.2F;
    const float2 down = bearing(runs.fall);
    const float2 aside(-down.y, down.x);
    const float2 cell(runs.length + 2.0F * runs.width, runs.spacing);
    const Dual<2> lower = plane_axis(at, down);
    const Dual<2> side = plane_axis(at, aside);
    const float2 place = float2(lower.value, side.value) / cell;
    return fold(Steps<6U>(), Dual<2>(), [&](const uint index, const Dual<2> held) {
        const int column = int(metal::floor(place.y)) + int(index / 2U) - 1;
        const float shift = drawn(int4(column, 0, 0, 0), seed).x;
        const int row = int(metal::floor(place.x + shift)) - int(index % 2U);
        const float4 draw = drawn(int4(column, row, 0, 1), seed);
        const auto ran = [&] {
            const float size = metal::mix(smallest, 1.0F, draw.y);
            const float extent = runs.length * draw.z * size;
            const Dual<2> travel = lower - ((float(row) - shift) * cell.x + runs.width);
            const Dual<2> beyond = max(travel - extent, 0.0F);
            const Dual<2> drop = exp(min(travel - extent, 0.0F) * (0.5F / (runs.width * size)));
            const Dual<2> radius = mix(tail.x, 1.0F, drop) * (0.5F * runs.width * size);
            const Dual<2> from = side - (float(column) + metal::mix(margin, 1.0F - margin, draw.w)) * cell.y;
            const Dual<2> inside = max(1.0F - (from * from + beyond * beyond) / (radius * radius), 0.0F);
            const Dual<2> fed = saturate(travel * (1.0F / metal::max(0.5F * extent, runs.width)));
            return max(held, inside * inside * fed * mix(tail.y, 1.0F, drop) * (runs.rise * size));
        };
        return draw.x < runs.share ? ran() : held;
    });
}

// --- [LAYER]

static inline auto mixture(const material_film film) -> Pigment {
    return fold(Steps<uint(material_film_colorants)>(), Pigment{}, [&](const uint index, const Pigment held) { return held + Pigment::from(film.colorants[index], film.ior); });
}

static inline auto filmed(const material_film film, const Pigment layer, const metal_surface_properties bare, const float thickness, const float clear, const float chalked) -> metal_surface_properties {
    const float bound = 1.0F - chalked;
    const float starved = film.hunger * metal::exp(-2.0F * safe_div(thickness, film.thickness));
    const float roughness = 1.0F - (1.0F - film.roughness) * (1.0F - starved) * bound;
    const float3 ground = metal::saturate(metal::mix(bare.base.rgb * bare.base.a, bare.conductor.rgb, bare.conductor.a));
    auto veil = dielectric_surface();
    veil.base = float4(layer.over(Band_spectrum::reflecting(ground)).emerging(metal::mix(1.0F, film.ior, bound)).color(), 1.0F);
    veil.diffuse_roughness = chalked;
    veil.specular.a = bound;
    veil.roughness = roughness;
    veil.ior = film.ior;
    const auto seen_through = [&] {
        const float3 passed = layer.absorption.mapped([](const float4 depth) { return metal::exp(-2.0F * depth); }).color();
        return phase_mixed(veil, overlaid(bare, passed, film.ior, roughness, thickness), clear);
    };
    return clear > 0.0F ? seen_through() : veil;
}

// --- [LOSS]

static inline auto blistered(const material_blisters blisters, const Surface_location at, const uint seed) -> Rim {
    constexpr float smallest = 0.1F;
    constexpr float2 mouth(0.55F, 0.3F);
    const float ragged = unit_fields(at, blisters.radius, 0.5F, branch(seed, 1U))[0].value;
    return strewn(at, blisters.spacing, Steps<1U>(), seed, Rim{}, [&](const Scattered_place place, const Rim held) {
        const auto raised = [&] {
            const float size = metal::max(place.form.x * metal::sqrt(place.form.x), smallest);
            const float radius = metal::min(blisters.radius * size, 0.5F * blisters.spacing);
            const Dual<2> distance = length(place.across, place.along);
            const Dual<2> dome = max(1.0F - distance * distance * (1.0F / (radius * radius)), 0.0F);
            const Dual<2> open = distance - radius * (mouth.x + mouth.y * place.form.y + smallest * ragged);
            return Rim{place.form.z < blisters.burst ? min(held.inside, open) : held.inside, max(held.lift, dome * dome * (blisters.rise * size))};
        };
        return place.draw.z < blisters.share ? raised() : held;
    });
}

static inline auto torn(const thread material_coating& coat, const Surface_state bare, const Dual<2> thickness) -> Torn_film {
    const material_loss loss = coat.loss;
    const thread material_fractures& set = coat.cracks;
    const Fracture_frame frame = framed(set, bare.site);
    const Fractured whole{.edge = INFINITY, .stock = bare.site, .gathering = frame.gathering};
    const bool divided = set.divisions > 0U;
    const auto cracked = [&] { return network(set, frame, whole, [&](const Fracture at, const Fractured held) { return opened(set, frame, at, set.rounding * at.length, held); }); };
    const Divided<Fractured> plate = divided ? cracked() : Divided<Fractured>{Piece{}, whole};
    const float4 pose = drawn(int4(as_type<int>(plate.piece.identity), 0, 0, 0), branch(coat.seed, 5U));
    const float broken = divided ? loss.breakage : 0.0F;
    const auto worn = [&] { return (thickness * safe_div(1.0F, coat.film.thickness) - 1.0F) * (loss.refuge * loss.fronts.speed) - loss.fronts(bare, loss.dose).depth; };
    const auto shed = [&] {
        const Surface_location middle{frame.axes * (plate.piece.center * float3(set.spacing)), bare.site.dx, bare.site.dy};
        return loss.scatter * normal_quantile(pose.x) - loss.fronts(bare.with<&Surface_state::site>(middle), loss.dose).depth.value;
    };
    const auto remaining = [&] { return (broken < 1.0F ? worn() * (1.0F - broken) : Dual<2>()) + (broken > 0.0F ? shed() * broken : 0.0F); };
    const Dual<2> margin = loss.dose > 0.0F ? remaining() : Dual<2>(INFINITY);
    const float ahead = metal::max(margin.value, 0.0F);
    const Dual<2> front = broken >= 1.0F ? Dual<2>(margin.value > 0.0F ? INFINITY : -INFINITY) : margin;
    const auto curled = [&] {
        const float facing = 0.5F + 0.5F * metal::dot(plate.state.normal.xy, bearing(math_tau * pose.y));
        const float loose = metal::exp(-safe_div(ahead, loss.scatter, loss.dose > 0.0F ? INFINITY : 0.0F));
        return exp(max(plate.state.edge, 0.0F) * (-1.0F / set.curl_reach)) * (set.curl * loose * facing);
    };
    return {{front, divided && set.curl > 0.0F && metal::isfinite(plate.state.edge.value) ? curled() : Dual<2>()}, plate.state.with<&Fractured::piece>(plate.piece.identity), loss.crazing > 0.0F && loss.dose > 0.0F ? metal::exp(-ahead / loss.crazing) : 1.0F};
}

static inline auto drawn_back(const Dual<2> inside, const float radius) -> Dual<2> {
    const Dual<2> depth = 1.0F - saturate(inside * (1.0F / radius));
    return sqrt(max(1.0F - depth * depth, 0.0F));
}

static inline auto uncovered(const Dual<2> inside) -> Dual<2> { return inside.value == INFINITY ? Dual<2>(1.0F) : inside.value == -INFINITY ? Dual<2>() : coverage(-inside); }

// --- [COATING]

inline auto material_coating::over(const Surface_state bare, const Dual<2> leveled) const -> Surface_state {
    constexpr float spread_hurst = 0.8F;
    constexpr float hidden = 1.0F / 256.0F;
    const material_coating coat = *this;
    const float pixel = bare.site.footprint();
    const auto uneven_places = [&] { return unit_fields(bare.site, film.reach, spread_hurst, branch(seed, 1U)); };
    const Unit_fields places = film.unevenness > 0.0F ? uneven_places() : Unit_fields{};
    const Stroked hand = strokes.laid(bare.site, film.leveling);
    const Dual<2> laid = leveled + (loaded(film, bare, places[0], branch(seed, 6U)) * hand.load * film.thickness + hand.rise) * hand.cover + (runs.share > 0.0F ? sagged(runs, bare.site, branch(seed, 2U)) : Dual<2>());
    const float least = film.cling * film.cling * film.thickness;
    const Dual<2> full = softened(laid, bare.coat + least, least) - bare.coat;

    const Torn_film tear = torn(coat, bare, full);
    const Rim blister = blisters.share > 0.0F ? blistered(blisters, bare.site, branch(seed, 4U)) : Rim{};
    const Dual<2> inside = min(tear.rim.inside, blister.inside);
    const Dual<2> left = full * (loss.rolling > 0.0F && metal::isfinite(inside.value) ? drawn_back(inside, loss.rolling) : Dual<2>(1.0F));
    const float severed = loss.cut > 0.0F ? metal::saturate(safe_div(loss.cut, left.value, 1.0F)) : 1.0F;
    const Dual<2> gap = metal::isfinite(tear.crack.edge.value) ? coverage(tear.crack.edge) * tear.crazed : Dual<2>();
    const Dual<2> thickness = left * (1.0F - gap * severed);
    const Dual<2> kept = uncovered(inside) * (severed < 1.0F ? Dual<2>(1.0F) : 1.0F - gap) * (hand.cover.value < 1.0F ? hand.cover : Dual<2>(1.0F)) * (1.0F - loss.chipping * bare.wear);

    const Pigment layer = mixture(film) * (left.value * (1.0F - gap.value * float(severed < 1.0F) * severed));
    const float clear = metal::saturate((metal::exp(-2.0F * layer.scattering.longer.x) - hidden) / (1.0F - hidden));
    const Dual<2> rise = tear.rim.lift * tear.crazed + blister.lift;
    const float opaque = kept.value * (1.0F - clear);
    Dual<2> top = bare.coat + (thickness + rise) * kept;
    top.slope_variance = bare.coat.slope_variance * metal::mix(1.0F, leveled_share(film.leveling, 2.0F * pixel), kept.value) + 0.5F * kept.value * (hand.spread.x + hand.spread.y);
    const Dual<2> substance = top * opaque + (bare.height + rise * kept) * (1.0F - opaque);

    const float shadowed = gap.value * metal::saturate(safe_div(pixel, 2.0F * tear.crack.opening)) * safe_div(left.value, left.value + tear.crack.opening);
    auto floor_surface = bare.surface;
    floor_surface.base.rgb *= 1.0F - shadowed;
    floor_surface.conductor.rgb *= 1.0F - shadowed;
    const float chalked = metal::saturate(film.chalking * metal::exp(film.unevenness * places[1].value));
    const auto coated = [&] { return phase_mixed(floor_surface, filmed(film, layer, bare.surface, thickness.value, clear, chalked), kept.value); };
    const auto stained = [&](metal_surface_properties surface) {
        const Filled seam = filled(coat.cracks, tear.crack);
        const float3 tint = metal::mix(float3(1.0F), seam.kept, tear.crazed);
        surface.base.rgb *= tint;
        surface.coat.rgb *= tint;
        const auto inlaid = phase_mixed(surface, surfaced(seam.body), cracks.filling.opacity * seam.share.value * tear.crazed);
        return seam.margin.value > 0.0F ? phase_mixed(inlaid, surfaced(cracks.filling.margin), seam.margin.value * tear.crazed) : inlaid;
    };
    const auto face = kept.value > 0.0F ? coated() : floor_surface;
    const bool seamed = cracks.divisions > 0U && metal::isfinite(tear.crack.edge.value) && tear.rim.inside.value > 0.0F;
    return bare.with<&Surface_state::surface, &Surface_state::height, &Surface_state::coat, &Surface_state::constituent>(seamed ? stained(face) : face, substance, top, bare.constituent + uint(kept.value > 0.5F));
}

template <typename Ground>
inline auto material_coating::over(const Surface_state held, const Ground ground) const -> Surface_state {
    const float scale = metal::max(0.5F * film.leveling / held.site.footprint(), 1.0F);
    const Surface_state bare = ground(held);
    const auto smoothed = [&] {
        const Dual<2> broad = ground(widened(held, scale)).coat - held.coat;
        return held.coat + Dual<2>(broad.value, broad.slope / scale, broad.curvature * (1.0F / (scale * scale)));
    };
    return film.thickness > 0.0F ? over(bare, scale > 1.0F ? smoothed() : bare.coat) : bare;
}

inline auto material_coating::operator()(const Surface_state held) const -> Surface_state {
    const float radius = 0.5F * M_1_PI_F * film.leveling / held.site.footprint();
    const float fill = 0.5F * radius * radius * (held.coat.curvature[0][0] + held.coat.curvature[1][1]);
    return film.thickness > 0.0F ? over(held, held.coat + film.thickness * metal::tanh(fill / film.thickness)) : held;
}

#endif
