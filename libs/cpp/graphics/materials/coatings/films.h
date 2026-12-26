#pragma once

#include "../../shading/pigment.h"
#include "../../shading/primitives.h"
#include "../stage.h"
#include "../structure/fractures.h"
#include "../weathering/fronts.h"
#include "strokes.h"

#ifdef __METAL_VERSION__
#include "../../shading/strewing.h"
#include "../weathering/handling.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_film_colorants = 3 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_film {
    metal_colorant colorants MEANING("Substances dispersed in the film, a clear binder taking the rest")[material_film_colorants];
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Mean thickness once dry") USUAL(0.00002F, 0.002F);
    float leveling PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Wavelength of the relief that flow and surface tension smooth before the film sets") USUAL(0.0F, 0.02F);
    float cling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Thickness left on the sharpest crest over the mean");
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of thickness from place to place over the mean");
    float reach PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between thick and thin places");
    float batch PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of thickness from unit to unit over the mean");
    float drainage PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance from the edge of a unit over which the film drains thin");
    float gathering PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Extra thickness of the band that gathers inside that edge over the mean, heavier on the side a unit leaned to") USUAL(0.0F, 0.8F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of a film of full thickness");
    float haze PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of an opaque film's reflection in a second, wider lobe") USUAL(0.0F, 0.95F);
    float haze_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Width of that lobe between the roughness and 1");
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
    float trail PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Width and height of the trail behind a drop over the drop") USUAL(0.2F, 0.5F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Halvings from the largest run to the smallest");
    float fall PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the film runs in");
#ifdef __METAL_VERSION__
    auto operator()(const struct Surface_location at, const uint seed) const -> Dual<2>;
#endif
} material_runs;

typedef struct material_blisters {
    float spacing PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance between places where the film can lift");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of those places that lifted");
    float radius PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Radius of the largest blister");
    float rise PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height of the largest blister");
    float spread PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Halvings from the largest blister to the smallest");
    float mouth PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the radius a broken blister opened to");
    float burst PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the blisters that broke open");
#ifdef __METAL_VERSION__
    auto operator()(const struct Surface_location at, const uint seed) const -> struct Film_rim;
#endif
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
    float rolling PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Radius that rims and the shoulders of cracks draw back into where the film was still soft, 0 for ones that broke dry");
} material_loss;

typedef struct ROLE(finish, 0.2F) material_coating {
    material_film film;
    material_strokes strokes;
    material_runs runs;
    material_fractures cracks;
    uint32_t seed MEANING("Draw of the film");
    material_blisters blisters;
    material_loss loss;
    STAGE
#ifdef __METAL_VERSION__
    auto applied(const struct Surface_state held, const struct Surface_state attacked, const struct Coating_exposure weather) const -> struct Coating_sample;
    auto applied(const struct Surface_state bare, const Dual<2> leveled, const struct Surface_state attacked, const struct Coating_exposure weather) const -> struct Coating_sample;
    auto over(const struct Surface_state bare, const Dual<2> leveled, const struct Surface_state attacked) const -> struct Surface_state;
    template <typename Ground>
    auto over(const struct Surface_state held, const Ground ground) const -> struct Surface_state;
#endif
} material_coating;

#ifdef __METAL_VERSION__

struct Film_rim {
    Dual<2> intact_distance = INFINITY;
    Dual<2> lift;
};

struct Leveled_substrate {
    Surface_state substrate;
    Dual<2> smoothed_height;
};

struct Coating_damage {
    Film_rim rim;
    Fractured crack;
    float crazing_weight;
};

struct Coating_exposure {
    material_fronts fronts;
    float dose;
    float edge_delay;

    auto depth(const Surface_state held) const -> Dual<2> { return dose > 0.0F ? fronts(held, dose, edge_delay).depth : Dual<2>(-INFINITY); }
};

struct Coating_sample {
    Surface_state surface;
    float coverage;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LEVELING]

static inline auto softened(const Dual<2> a, const Dual<2> b, const float radius) -> Dual<2> {
    const Dual<2> gap = a - b;
    return (a + b + sqrt(squared(gap) + radius * radius)) * 0.5F;
}

static inline auto widened(const Surface_state held, const float scale) -> Surface_state {
    const auto wider = [&](const Surface_location at) { return Surface_location{at.point, at.dx * scale, at.dy * scale}; };
    return held.with<&Surface_state::site, &Surface_state::stock>(wider(held.site), wider(held.stock));
}

template <typename Ground>
static inline auto leveled(const Surface_state held, const float leveling, const Surface_state bare, const Ground ground) -> Leveled_substrate {
    const float scale = metal::max(0.5F * leveling / held.site.footprint(), 1.0F);
    const auto smoothed = [&] {
        const auto normalize = metal::float2x2(1.0F / scale);
        const Dual<2> wide = ground(widened(held, scale)).coat.pulled_back(normalize);
        const Dual<2> reshaped = wide + held.coat - held.coat.pulled_back(normalize);
        return with<&Dual<2>::variance, &Dual<2>::slope_covariance>(reshaped, wide.variance, wide.slope_covariance);
    };
    return {bare, scale > 1.0F ? smoothed() : bare.coat};
}

static inline auto sample_film_thickness(const material_film film, const Surface_state bare, const Dual<2> swell, const uint seed) -> Dual<2> {
    const float4 draws = unit_draws(int4(as_type<int>(bare.element), 0, 0, 0), seed);
    const auto edged = [&] {
        constexpr float faded = -32.0F;
        const float place = metal::clamp(bare.edge.value / film.drainage, faded, 0.0F);
        const float thinned = (1.0F - film.cling) * metal::exp(place);
        const float leaned = film.gathering * (1.0F + metal::dot(safe_normalize(bare.edge.slope), bearing(math_tau * draws.x)));
        const float gathered = leaned * metal::exp(1.0F + place);
        return bare.edge.mapped(1.0F - thinned - gathered * place, place > faded && place < 0.0F ? -(thinned + gathered * (1.0F + place)) / film.drainage : 0.0F);
    };
    const float poured = metal::max(1.0F + film.batch * normal_quantile(draws.y), film.cling);
    return exp(swell * film.unevenness) * (film.drainage > 0.0F ? edged() : Dual<2>(1.0F)) * poured;
}

// --- [RUNS]

inline auto material_runs::operator()(const Surface_location at, const uint seed) const -> Dual<2> {
    const float margin = metal::min(0.5F * safe_div(width, spacing), 0.5F);
    const float2 down = bearing(fall);
    const float2 aside(-down.y, down.x);
    const float2 cell(length + 2.0F * width, spacing);
    const Dual<2> lower = plane_axis(at, down);
    const Dual<2> side = plane_axis(at, aside);
    const float2 place = float2(lower.value, side.value) / cell;
    return fold(Steps<6U>(), Dual<2>(), [&](const uint index, const Dual<2> held) {
        const int column = int(metal::floor(place.y)) + int(index / 2U) - 1;
        const float shift = drawn(int4(column, 0, 0, 0), seed).x;
        const int row = int(metal::floor(place.x + shift)) - int(index % 2U);
        const float4 draw = drawn(int4(column, row, 0, 1), seed);
        const auto ran = [&] {
            const float size = metal::exp2(-spread * draw.y);
            const float extent = length * draw.z * size;
            const Dual<2> travel = lower - ((float(row) - shift) * cell.x + width);
            const Dual<2> beyond = max(travel - extent, 0.0F);
            const Dual<2> drop = exp(min(travel - extent, 0.0F) * (0.5F / (width * size)));
            const Dual<2> radius = mix(trail, 1.0F, drop) * (0.5F * width * size);
            const Dual<2> from = side - (float(column) + metal::mix(margin, 1.0F - margin, draw.w)) * cell.y;
            const Dual<2> inside = max(1.0F - (squared(from) + squared(beyond)) / squared(radius), 0.0F);
            const Dual<2> fed = saturate(travel * (1.0F / metal::max(0.5F * extent, width)));
            return max(held, squared(inside) * fed * mix(trail, 1.0F, drop) * (rise * size));
        };
        return draw.x < share ? ran() : held;
    });
}

// --- [LAYER]

static inline auto mixture(const material_film film) -> Pigment {
    return fold(Steps<uint(material_film_colorants)>(), Pigment{}, [&](const uint index, const Pigment held) {
        return film.colorants[index].share > 0.0F ? held + Pigment::from(film.colorants[index], film.ior) : held;
    });
}

static inline auto shade_film(const material_film film, const Pigment layer, const Surface_state bare, const float thickness, const float clear, const float chalked, const float3 spread)
    -> metal_surface_properties {
    const float bound = 1.0F - chalked;
    const float starved = film.hunger * metal::exp(-2.0F * safe_div(thickness, film.thickness));
    const float3 ground = metal::saturate(metal::mix(bare.surface.base.rgb * bare.surface.base.a, bare.surface.conductor.rgb, bare.surface.conductor.a));
    const float3 body = layer.over(Band_spectrum::reflecting(ground)).emerging(metal::mix(1.0F, film.ior, bound)).color();
    const auto face = roughened(dielectric_surface(body, 1.0F - (1.0F - film.roughness) * (1.0F - starved) * bound), spread, bare.site);
    const auto veil = with<&metal_surface_properties::diffuse_roughness,
        &metal_surface_properties::specular,
        &metal_surface_properties::ior,
        &metal_surface_properties::haze,
        &metal_surface_properties::haze_spread,
        &metal_surface_properties::opacity,
        &metal_surface_properties::thickness,
        &metal_surface_properties::thin_wall>(
        face, chalked, float4(float3(1.0F), bound), film.ior, film.haze * bound, film.haze_spread, bare.surface.opacity, bare.surface.thickness, bare.surface.thin_wall);
    const auto seen_through = [&] {
        const float3 passed = layer.absorption.mapped([](const float4 depth) { return metal::exp(-2.0F * depth); }).color();
        const auto lacquered =
            with<&metal_surface_properties::coat_anisotropy, &metal_surface_properties::coat_darkening>(overlaid(bare.surface, passed, film.ior, face.roughness, thickness), face.anisotropy, bound);
        return phase_mixed(veil, lacquered, clear);
    };
    return clear > 0.0F ? seen_through() : veil;
}

// --- [LOSS]

inline auto material_blisters::operator()(const Surface_location at, const uint seed) const -> Film_rim {
    const float ragged = unit_fields(at, radius, brownian, branch(seed, 1U))[0].value / farthest_deviation;
    const auto lifted = [&](const Film_rim held, const Strewn<2> place) {
        const Dual<2> distance = length(place.local);
        const Dual<2> dome = max(1.0F - squared(distance), 0.0F);
        const Dual<2> open = (distance - mouth * (0.5F + 0.5F * place.draw.y) * (1.0F + ragged)) * place.radius;
        return Film_rim{place.draw.z < burst ? min(held.intact_distance, open) : held.intact_distance, max(held.lift, squared(dome) * (rise * place.radius / radius))};
    };
    return strewn<2>(Strewing{.size = 2.0F * radius, .least = metal::exp2(-spread), .spacing = spacing * metal::rsqrt(share)},
        at,
        seed,
        Film_rim{},
        lifted,
        [](const Film_rim before, const Film_rim found, const Strewn_level level) { return Film_rim{min(before.intact_distance, found.intact_distance), before.lift + found.lift * level.seen}; });
}

static inline auto sample_film_damage(const thread material_coating& coat, const Surface_state bare, const Surface_state attacked, const Dual<2> thickness, const Coating_exposure weather)
    -> Coating_damage {
    const material_loss loss = coat.loss;
    const thread material_fractures& set = coat.cracks;
    const Fracture_frame frame = framed(set, bare.site);
    const Fractured whole{.edge = INFINITY, .stock = bare.site, .gathering = frame.gathering};
    const bool divided = set.divisions > 0U;
    const auto cracked = [&] { return network(set, frame, whole, [&](const Fracture at, const Fractured held) { return opened(set, frame, at, set.rounding * at.length, held); }); };
    const Divided<Fractured> plate = divided ? cracked() : Divided<Fractured>{Piece{}, whole};
    const float4 pose = drawn(int4(as_type<int>(plate.piece.identity), 0, 0, 0), branch(coat.seed, 5U));
    const float broken = divided ? loss.breakage : 0.0F;
    const bool exposed = loss.dose > 0.0F || weather.dose > 0.0F;
    const Coating_exposure local{loss.fronts, loss.dose, 0.0F};
    const auto damaged = [&](const Surface_state at) { return max(local.depth(at), weather.depth(at)); };
    const auto worn = [&] {
        const float speed = metal::max(local.dose > 0.0F ? local.fronts.sites.speed : 0.0F, weather.dose > 0.0F ? weather.fronts.sites.speed : 0.0F);
        return (thickness * safe_div(1.0F, coat.film.thickness) - 1.0F) * (loss.refuge * speed) - damaged(attacked);
    };
    const auto shed = [&] {
        const Surface_location middle{frame.axes * (plate.piece.center * set.size()), bare.site.dx, bare.site.dy};
        return loss.scatter * normal_quantile(pose.x) - damaged(attacked.with<&Surface_state::site>(middle)).value;
    };
    const auto remaining = [&] { return (broken < 1.0F ? worn() * (1.0F - broken) : Dual<2>()) + (broken > 0.0F ? shed() * broken : 0.0F); };
    const Dual<2> margin = exposed ? remaining() : Dual<2>(INFINITY);
    const float ahead = metal::max(margin.value, 0.0F);
    const Dual<2> front = broken >= 1.0F ? Dual<2>(margin.value > 0.0F ? INFINITY : -INFINITY) : margin;
    const Dual<2> rim = min(plate.state.edge, front);
    const auto curled = [&] {
        const float facing = 0.5F + 0.5F * metal::dot(plate.state.normal.xy, bearing(math_tau * pose.y));
        const float loose = metal::exp(-safe_div(ahead, loss.scatter, exposed ? INFINITY : 0.0F));
        return exp(max(rim, 0.0F) * -safe_div(1.0F, set.curl_reach)) * (set.curl * (divided ? loose * facing : 1.0F));
    };
    return {
        {front, set.curl * set.curl_reach > 0.0F && metal::isfinite(rim.value) ? curled() : Dual<2>()},
        with<&Fractured::piece>(plate.state, plate.piece.identity),
        loss.crazing > 0.0F && exposed ? metal::exp(-ahead / loss.crazing) : 1.0F
    };
}

static inline auto retracted_film_profile(const Dual<2> inside, const float radius) -> Dual<2> {
    const Dual<2> depth = 1.0F - saturate(inside * (1.0F / radius));
    return sqrt(max(1.0F - squared(depth), 0.0F));
}

static inline auto uncovered(const Dual<2> inside) -> Dual<2> { return inside.value == INFINITY ? Dual<2>(1.0F) : inside.value == -INFINITY ? Dual<2>() : coverage(-inside); }

// --- [COATING]

inline auto material_coating::applied(const Surface_state bare, const Dual<2> leveled, const Surface_state attacked, const Coating_exposure weather) const -> Coating_sample {
    constexpr float spread_hurst = 0.8F;
    constexpr float hidden = 1.0F / 256.0F;
    const material_coating coat = *this;
    const float pixel = bare.site.footprint();
    const auto uneven_places = [&] { return unit_fields(bare.site, film.reach, spread_hurst, branch(seed, 1U)); };
    const Unit_fields places = film.unevenness * film.reach > 0.0F ? uneven_places() : Unit_fields{};
    const Stroke_sample hand = strokes.laid(bare.site, film.leveling);
    const Dual<2> laid =
        leveled + sample_film_thickness(film, bare, places[0], branch(seed, 6U)) * hand.load * film.thickness + hand.rise + (runs.share > 0.0F ? runs(bare.site, branch(seed, 2U)) : Dual<2>());
    const float least = film.cling * film.cling * film.thickness;
    const Dual<2> full = softened(laid, bare.coat + least, least) - bare.coat;

    const Coating_damage tear = sample_film_damage(coat, bare, attacked, full, weather);
    const Film_rim blister = blisters.share > 0.0F ? blisters(bare.site, branch(seed, 4U)) : Film_rim{};
    const Dual<2> inside = min(tear.rim.intact_distance, blister.intact_distance);
    const Dual<2> shoulder = min(inside, tear.crack.edge);
    const Dual<2> unworn = full * (loss.rolling > 0.0F && metal::isfinite(shoulder.value) ? retracted_film_profile(shoulder, loss.rolling) : Dual<2>(1.0F));
    const Dual<2> left = max(unworn - bare.surroundings.worn, 0.0F);
    const bool through = loss.cut <= 0.0F || loss.cut >= left.value;
    const Dual<2> gap = metal::isfinite(tear.crack.edge.value) ? coverage(tear.crack.edge) * tear.crazing_weight : Dual<2>();
    const Dual<2> thickness = through ? left : left - gap * loss.cut;
    const Dual<2> survived = bare.surroundings.worn.value > 0.0F ? uncovered(unworn - bare.surroundings.worn) : Dual<2>(1.0F);
    const Dual<2> attached = uncovered(inside) * survived * hand.cover * (1.0F - loss.chipping * bare.wear);
    const Dual<2> kept = through ? attached * (1.0F - gap) : attached;

    const Pigment layer = mixture(film) * thickness.value;
    const float clear = metal::saturate((metal::exp(-2.0F * layer.scattering.longer.x) - hidden) / (1.0F - hidden));
    const Dual<2> rise = tear.rim.lift * tear.crazing_weight + blister.lift;
    const float opaque = kept.value * (1.0F - clear);
    const float smoothed = metal::mix(1.0F, leveling_response(film.leveling, 2.0F * pixel), kept.value);
    const Dual<2> ground = with<&Dual<2>::slope_covariance>(bare.coat, bare.coat.slope_covariance * smoothed);
    const Dual<2> top = ground + (thickness + rise) * kept;
    const Dual<2> substance = mix(bare.height, ground + thickness, kept * (1.0F - clear)) + rise * kept;

    const float shadowed = attached.value * gap.value * metal::saturate(safe_div(pixel, 2.0F * tear.crack.opening)) * safe_div(left.value, left.value + tear.crack.opening);
    const float chalked = metal::saturate(film.chalking * metal::exp(film.unevenness * places[1].value));
    const auto coated = [&] { return phase_mixed(bare.surface, shade_film(film, layer, bare, thickness.value, clear, chalked, hand.spread / hand.cover.value), kept.value); };
    const auto stained = [&](const metal_surface_properties surface) {
        const Filled seam = filled(coat.cracks, tear.crack);
        const float4 tint(metal::mix(float3(1.0F), seam.kept, tear.crazing_weight), 1.0F);
        const auto toned = with<&metal_surface_properties::base, &metal_surface_properties::coat>(surface, surface.base * tint, surface.coat * tint);
        const auto inlaid = phase_mixed(toned, surfaced(seam.body), seam.opacity * seam.share.value * tear.crazing_weight);
        return seam.margin.value > 0.0F ? phase_mixed(inlaid, surfaced(seam.residue), seam.margin.value * tear.crazing_weight) : inlaid;
    };
    const auto face = kept.value > 0.0F ? coated() : bare.surface;
    const bool seamed = cracks.divisions > 0U && metal::isfinite(tear.crack.edge.value) && tear.rim.intact_distance.value > 0.0F;
    const float open = 1.0F - kept.value;
    const Surface_state sealed = bare.with<&Surface_state::pores, &Surface_state::oxide, &Surface_state::deposit>(bare.pores * open, bare.oxide * open, bare.deposit * open);
    return {
        sealed.with<&Surface_state::surface, &Surface_state::height, &Surface_state::coat, &Surface_state::glint_density, &Surface_state::constituent, &Surface_state::local_visibility>(
            seamed ? stained(face) : face, substance, top, bare.glint_density * (1.0F - opaque), bare.constituent + uint(kept.value > 0.5F), bare.local_visibility * (1.0F - shadowed)),
        kept.value
    };
}

inline auto material_coating::over(const Surface_state bare, const Dual<2> leveled, const Surface_state attacked) const -> Surface_state { return applied(bare, leveled, attacked, {}).surface; }

template <typename Ground>
inline auto material_coating::over(const Surface_state held, const Ground ground) const -> Surface_state {
    const Leveled_substrate under = leveled(held, film.leveling, ground(held), ground);
    return film.thickness > 0.0F ? over(under.substrate, under.smoothed_height, under.substrate) : under.substrate;
}

inline auto material_coating::applied(const Surface_state held, const Surface_state attacked, const Coating_exposure weather) const -> Coating_sample {
    const float radius = 0.5F * M_1_PI_F * film.leveling;
    const auto bend = metric_relief(held.site, held.coat).curvature;
    const float2 scale = held.surroundings.finest > 0.0F ? -held.shape(radius).convexity : float2(bend[0].x, bend[1].y);
    const float fill = 0.5F * radius * radius * (scale.x + scale.y);
    return film.thickness > 0.0F ? applied(held, held.coat + film.thickness * metal::precise::tanh(fill / film.thickness), attacked, weather) : Coating_sample{held, 0.0F};
}

inline auto material_coating::operator()(const Surface_state held) const -> Surface_state { return applied(held, held, {}).surface; }

#endif
