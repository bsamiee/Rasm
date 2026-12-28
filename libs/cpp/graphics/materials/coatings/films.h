#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/fractures.h"
#include "graphics/materials/weathering/fronts.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/primitives.h"
#include "strokes.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/weathering/handling.h"
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/signed_distance.h"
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
    float mottling PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the logarithm of each pigment's concentration relative to the binder") USUAL(0.0F, 0.5F);
    float roughness_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the logarithm of roughness as the surface dries") USUAL(0.0F, 0.3F);
    float mottle_size PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between patches of the drying film, 0 for even drying") USUAL(0.001F, 0.2F);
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
    auto operator()(const struct Surface_location at, const metal::float3x3 bend, const uint seed) const -> struct Film_rim;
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
    auto applied(const struct Surface_state bare, const Dual<2> leveled, const struct Surface_state attacked, const Dual<2> wear, const struct Coating_exposure weather) const -> struct Coating_sample;
    auto over(const struct Surface_state bare, const Dual<2> leveled, const Dual<2> wear) const -> struct Surface_state;
    template <typename Ground>
    auto over(const struct Surface_state held, const Ground ground) const -> struct Surface_state;
#endif
} material_coating;

#ifdef __METAL_VERSION__

struct Film_rim {
    Dual<2> intact_distance = INFINITY;
    Dual<2> lift;
    Dual<2> intact = 1.0F;
};

struct Leveled_substrate {
    Surface_state substrate;
    Dual<2> smoothed_height;
};

struct Coating_damage {
    Film_rim rim;
    Dual<2> opened;
    Dual<2> crazing_weight;
};

struct Coating_exposure {
    material_fronts fronts;
    float dose;
    float edge_delay;
    bool shared = false;

    auto operator()(const Surface_state held, const Dual<2> rate, const float resistance) const -> Front {
        const Dual<2> elapsed = dose * rate - safe_div(resistance, fronts.sites.speed);
        return dose > 0.0F && elapsed.value > 0.0F ? fronts(held, elapsed, edge_delay) : Front{};
    }
};

struct Coating_sample {
    Surface_state surface;
    Dual<2> coverage;
    Dual<2> opened = 0.0F;
    Surface_location stock;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LEVELING]

static inline auto widened(const Surface_state held, const float scale) -> Surface_state {
    const auto wider = [&](const Surface_location at) { return Surface_location{at.point, at.dx * scale, at.dy * scale}; };
    const auto expanded = [scale](const Dual<2> field) { return field.pulled_back(metal::float2x2(scale)); };
    const auto around = with<&Surface_surroundings::loose, &Surface_surroundings::water, &Surface_surroundings::worn>(
        held.surroundings, expanded(held.surroundings.loose), expanded(held.surroundings.water), expanded(held.surroundings.worn));
    return held.with<&Surface_state::surroundings,
        &Surface_state::site,
        &Surface_state::stock,
        &Surface_state::height,
        &Surface_state::coat,
        &Surface_state::edge,
        &Surface_state::bed,
        &Surface_state::gap,
        &Surface_state::pores>(
        around, wider(held.site), wider(held.stock), expanded(held.height), expanded(held.coat), expanded(held.edge), expanded(held.bed), expanded(held.gap), expanded(held.pores));
}

template <typename Ground>
static inline auto leveled(const Surface_state held, const float leveling, const Surface_state bare, const Ground ground) -> Leveled_substrate {
    const float scale = metal::max(safe_div(0.5F * leveling, held.site.footprint()), 1.0F);
    const auto smoothed = [&] { return ground(widened(held, scale)).coat.pulled_back(metal::float2x2(1.0F / scale)); };
    return {bare, scale > 1.0F ? smoothed() : bare.coat};
}

static inline auto leveled(const Surface_state held, const thread material_film& film) -> Leveled_substrate {
    const auto smoothed = [&] {
        const float radius = 0.5F * M_1_PI_F * film.leveling;
        const Surface_shape shape = held.shape(radius);
        const float2 broad = held.site.differential(surface_axes(held.site) * float3(shape.slope, 0.0F));
        const float weight = metal::min(radius / held.surroundings.finest, 1.0F);
        const Dual<2> fill(-0.5F * radius * radius * (shape.convexity.x + shape.convexity.y), (broad - held.coat.slope) * (weight * weight));
        const float fraction = metal::precise::tanh(fill.value / film.thickness);
        const float rate = 1.0F - fraction * fraction;
        return held.coat + fill.mapped(film.thickness * fraction, rate, -2.0F * fraction * rate / film.thickness);
    };
    return {held, film.thickness * film.leveling > 0.0F && held.surroundings.finest > 0.0F ? smoothed() : held.coat};
}

static inline auto lognormal_deviation(const float spread) -> float { return metal::sqrt(metal::log(1.0F + spread * spread)); }

static inline auto film_variation(const Unit_fields& places, const Dual<2> pixel, const int lane, const float deviation) -> Dual<2> {
    const float rate = places.field.blur_rate[lane] * places.scale - 0.5F * deviation * places.field.seen_rate;
    const Dual<2> centered = places[lane] + pixel.mapped(-0.5F * deviation * places.field.seen, rate);
    return exp(deviation * centered);
}

static inline auto sample_film_thickness(const thread material_film& film, const Surface_state bare, const Unit_fields& places, const Dual<2> pixel, const uint seed) -> Dual<2> {
    const float4 draws = unit_draws(int4(as_type<int>(bare.element), 0, 0, 0), seed);
    const auto edged = [&] {
        constexpr float faded = -32.0F;
        const Dual<2> place = min(max(bare.edge, faded * film.drainage), 0.0F) * (1.0F / film.drainage);
        const auto normal = slope_field(bare.site, bare.edge);
        const Dual<2> lean = safe_div(dot(normal, bearing(math_tau * draws.x)), length(normal));
        const Dual<2> thinned = (1.0F - film.cling) * exp(place);
        const Dual<2> gathered = film.gathering * (1.0F + lean) * exp(1.0F + place);
        return 1.0F - thinned - gathered * place;
    };
    const float poured = film.batch > 0.0F ? Unevenness<float>{normal_quantile(draws.y)}(lognormal_deviation(film.batch)) : 1.0F;
    const Dual<2> amount = film.unevenness * film.reach > 0.0F ? film_variation(places, pixel, 0, lognormal_deviation(film.unevenness)) : Dual<2>(1.0F);
    return amount * (film.drainage > 0.0F ? edged() : Dual<2>(1.0F)) * poured;
}

// --- [RUNS]

inline auto material_runs::operator()(const Surface_location at, const uint seed) const -> Dual<2> {
    constexpr uint most_columns = 1U + uint(0.1F / 0.001F);
    const float margin = 0.5F * metal::min(width, spacing);
    const float2 down = bearing(fall);
    const float2 aside(-down.y, down.x);
    const float2 cell(length + 2.0F * width, spacing);
    const Dual<2> lower = plane_axis(at, down);
    const Dual<2> side = plane_axis(at, aside);
    const float2 point(lower.value, side.value);
    const auto place = lattice_at(point / cell);
    const float2 local = metal::fma(-place.origin, cell, point);
    const float overlap = 0.5F * width - margin;
    const float first = metal::floor((local.y - overlap) / spacing);
    const float last = metal::floor((local.y + overlap) / spacing);
    return fold(Steps<most_columns>(last - first + 1.0F), Dual<2>(), [&](const uint index, const Dual<2> held) {
        const int offset = int(first) + int(index);
        const int column = place.neighbor(int2(0, offset)).y;
        const float shift = drawn(int4(column, 0, 0, 0), seed).x;
        const float along = metal::fma(shift, cell.x, local.x);
        const float origin = metal::floor(along / cell.x);
        const int row = place.neighbor(int2(int(origin), 0)).x;
        const float4 draw = drawn(int4(column, row, 0, 1), seed);
        const auto ran = [&] {
            const float size = metal::exp2(-spread * draw.y);
            const float extent = length * draw.z * size;
            const Dual<2> travel = lower.mapped(metal::fma(-origin, cell.x, along) - width, 1.0F);
            const Dual<2> beyond = max(travel - extent, 0.0F);
            const Dual<2> drop = exp(min(travel - extent, 0.0F) * (0.5F / (width * size)));
            const Dual<2> taper = mix(trail, 1.0F, drop) * size;
            const Dual<2> radius = taper * (0.5F * width);
            const Dual<2> from = side.mapped(metal::fma(-float(offset), spacing, local.y) - metal::mix(margin, spacing - margin, draw.w), 1.0F);
            const Dual<2> distance = squared(from) + squared(beyond);
            const auto inside = [&] {
                const Dual<2> fed = saturate(travel * (1.0F / metal::max(0.5F * extent, width)));
                return max(held, squared(1.0F - distance / squared(radius)) * fed * taper * rise);
            };
            return travel.value > 0.0F && distance.value < radius.value * radius.value ? inside() : held;
        };
        return draw.x < share ? ran() : held;
    });
}

// --- [LAYER]

struct Film_mixture {
    Pigment pigment;
    Dual<2> scattering;
};

static inline auto mixture(const thread material_film& film, const Unit_fields& drying, const Dual<2> pixel, const Dual<2> thickness) -> Film_mixture {
    const float3 shares = lanes_of<material_film_colorants, float>([&](const int index) { return film.colorants[index].share; });
    const auto density = Dual_vector<material_film_colorants, 2>::made(
        [&](const int lane) { return film.mottle_size * film.mottling * shares[lane] > 0.0F ? film_variation(drying, pixel, lane, film.mottling) : Dual<2>(1.0F); });
    const float solids = metal::dot(shares, float3(1.0F));
    const float binder = metal::max(1.0F - solids, 0.0F);
    const Dual<2> amount = thickness * ((binder + solids) / (binder + dot(density, shares)));
    return fold(Steps<uint(material_film_colorants)>(), Film_mixture{}, [&](const uint index, const Film_mixture held) {
        const auto added = [&] {
            const Pigment body = Pigment::from(film.colorants[index], film.ior, solids);
            const Dual<2> depth = amount * density[int(index)];
            return Film_mixture{held.pigment + body * depth.value, held.scattering + depth * body.scattering.longer.x};
        };
        return shares[index] > 0.0F ? added() : held;
    });
}

static inline auto shade_film(const thread material_film& film, const Pigment layer, const Surface_state bare, const float thickness, const float clear, const float chalked, const float3 spread)
    -> metal_surface_properties {
    const float bound = 1.0F - chalked;
    const float starved = film.hunger * metal::exp(-2.0F * safe_div(thickness, film.thickness));
    const float3 ground = metal::saturate(surface_color(bare.surface));
    const float surface = metal::mix(1.0F, film.ior, bound);
    const float3 body = layer.over(Band_spectrum::reflecting(ground)).mapped([&](const float4 within) { return saunderson_external(within, surface); }).color();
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
        const float3 passed = metal::max(layer.absorption.mapped([](const float4 depth) { return metal::exp(-2.0F * depth); }).color(), 0.0F);
        const auto lacquered =
            with<&metal_surface_properties::coat_anisotropy, &metal_surface_properties::coat_darkening>(overlaid(bare.surface, passed, film.ior, face.roughness, thickness), face.anisotropy, bound);
        return phase_mixed(veil, lacquered, clear);
    };
    return clear > 0.0F ? seen_through() : veil;
}

// --- [LOSS]

inline auto material_blisters::operator()(const Surface_location at, const metal::float3x3 bend, const uint seed) const -> Film_rim {
    constexpr float narrowest = 0.5F;
    const Dual<2> pixel = at.footprint(bend);
    const auto ragged = [&] {
        const auto places = unit_fields(at, radius, brownian, branch(seed, 1U));
        const Dual<2> jagged = places[0] + pixel.mapped(0.0F, places.field.blur_rate.x * places.scale);
        return saturate(mouth * (1.0F + jagged / farthest_deviation));
    };
    const Dual<2> mouth_radius = mouth * burst > 0.0F ? ragged() : Dual<2>();
    const float slope = rise / radius;
    const auto lifted = [&](const Film_rim held, const Boolean_element<2> place) {
        const auto local = Dual_vector<2, 2>::made([&](const int axis) {
            const metal::float2x2 curvature(bend[0][axis], bend[1][axis], bend[1][axis], bend[2][axis]);
            return with<&Dual<2>::curvature>(place.local[axis], curvature * (1.0F / place.radius));
        });
        const Dual<2> radial_square = length_squared(local);
        const Dual<2> dome = max(1.0F - radial_square, 0.0F);
        const Dual<2> opening = mouth_radius * metal::mix(narrowest, 1.0F, place.draw.y);
        const bool torn = place.draw.z < burst && opening.value > 0.0F;
        const auto hole = [&] {
            const auto normalized = local * (1.0F / opening);
            return disc_moments(normalized[0], normalized[1]).covered();
        };
        return Film_rim{
            torn ? min(held.intact_distance, (sqrt(radial_square) - opening) * place.radius) : held.intact_distance,
            max(held.lift, squared(dome) * (slope * place.radius)),
            torn ? held.intact * (1.0F - hole()) : held.intact
        };
    };
    const auto merged = [&](const Film_rim before, const Film_rim found, const Boolean_level level) {
        const Dual<2> rim = min(before.intact_distance, found.intact_distance);
        const auto unresolved = [&] {
            constexpr float4 orders(3.0F, 5.0F, 7.0F, 9.0F);
            const float4 moments = burst * (1.0F - metal::powr(float4(narrowest), orders)) / (orders * (1.0F - narrowest));
            const Dual<2> area = squared(mouth_radius);
            const Dual<2> volume = 1.0F - area * (3.0F * moments.x - area * (3.0F * moments.y - area * moments.z));
            const float square = area.value * area.value;
            const float energy = 1.0F - square * (6.0F * moments.y - area.value * (8.0F * moments.z - 3.0F * area.value * moments.w));
            const Dual<2> seen = noise_visibility(pixel / level.size);
            const Dual<2> mean = (level.share * level.radius * slope / 3.0F) * (1.0F - seen) * volume;
            const float power = (4.0F / 3.0F) * level.share * slope * slope * energy;
            const Dual<2> holes = area * (level.share * moments.x);
            const float passed = metal::exp(-holes.value);
            const float removed = shading::removed_share(holes.value, passed);
            const Dual<2> missing = with<&Dual<2>::variance>(holes.mapped(removed, passed, -passed) * (1.0F - seen), removed * passed * level.hidden());
            const Dual<2> intact = 1.0F - missing - (1.0F - found.intact) * seen;
            return Film_rim{rim, before.lift + found.lift * seen + mean + at.hidden(power, level.seen), before.intact * intact};
        };
        return level.seen < 1.0F ? unresolved() : Film_rim{rim, before.lift + found.lift, before.intact * found.intact};
    };
    return boolean_fold<2, boolean_layer_visits>(Boolean_model{.size = 2.0F * radius, .least = metal::exp2(-spread), .spacing = spacing * metal::rsqrt(share)}, at, seed, Film_rim{}, lifted, merged);
}

static inline auto sample_film_damage(const thread material_coating& coat, const Fractured crack, const Surface_state attacked, const Dual<2> thickness, const Coating_exposure weather)
    -> Coating_damage {
    const material_loss loss = coat.loss;
    const thread material_fractures& set = coat.cracks;
    const bool divided = set.network.divides();
    const float4 pose = drawn(int4(as_type<int>(crack.piece), 0, 0, 0), branch(coat.seed, 5U));
    const bool exposed = loss.dose > 0.0F || weather.dose > 0.0F;
    const float broken = divided ? loss.breakage * noise_visibility(attacked.site.footprint() / metal::min(set.network.across, set.network.along)) : 0.0F;
    const auto anchor = [&] {
        const float3 normal = set.network.attitude()[2];
        const auto shift = [&](const float3 offset) { return broken * (set.network.down > 0.0F ? offset : offset - normal * metal::dot(normal, offset)); };
        const auto site = attacked.site;
        return attacked.with<&Surface_state::site>(Surface_location{site.point + shift(crack.center - site.point), site.dx - shift(site.dx), site.dy - shift(site.dy)});
    };
    const auto ground = broken > 0.0F ? anchor() : attacked;
    const Dual<2> excess = (thickness - coat.film.thickness) / max(thickness, coat.film.thickness);
    const Dual<2> rate = exp(excess * (-loss.refuge * (1.0F - broken)));
    const float resistance = broken * loss.scatter * normal_quantile(pose.x);
    const Front local = Coating_exposure{loss.fronts, loss.dose, 0.0F}(ground, rate, resistance);
    const Front outside = weather(ground, rate, resistance);
    const bool same = loss.fronts.seed == weather.fronts.seed;
    const Dual<2> opened = same ? max(local.covered, outside.covered) : outside.covered;
    const Dual<2> intact = same ? Dual<2>(1.0F) : 1.0F - local.covered;
    const Dual<2> front = exposed ? -max(local.depth, outside.depth) : Dual<2>(INFINITY);
    const Dual<2> ahead = max(front, 0.0F);
    const Dual<2> rim = min(crack.edge, front);
    const auto lifted = [&] {
        const auto toward = Dual_vector<2, 2>::made([&](const int axis) { return Dual<2>(crack.center[axis] - attacked.site.point[axis], -float2(attacked.site.dx[axis], attacked.site.dy[axis])); });
        const Dual<2> facing = 0.5F + 0.5F * dot(toward, bearing(math_tau * pose.y)) / sqrt(length_squared(toward) + set.motion.curl_reach * set.motion.curl_reach);
        return exposed && loss.scatter > 0.0F ? facing * exp(ahead * (-1.0F / loss.scatter)) : facing;
    };
    const auto curled = [&] {
        const Dual<2> lift = exp(max(rim, 0.0F) * (-1.0F / set.motion.curl_reach)) * set.motion.curl;
        return divided ? lift * lifted() : lift;
    };
    return {
        {front, set.motion.curl * set.motion.curl_reach > 0.0F && metal::isfinite(rim.value) ? curled() : Dual<2>(), weather.shared ? intact : intact * (1.0F - opened)},
        weather.shared ? opened : Dual<2>(),
        loss.crazing > 0.0F && exposed ? exp(ahead * (-1.0F / loss.crazing)) : Dual<2>(1.0F)
    };
}

static inline auto retracted_film_profile(const Dual<2> inside, const float radius) -> Dual<2> {
    const Dual<2> depth = saturate(inside * (1.0F / radius));
    return sqrt(depth.mapped(depth.value * (2.0F - depth.value), 2.0F * (1.0F - depth.value), -2.0F));
}

struct Film_section {
    Dual<2> area;
    Dual<2> thickness;

    static auto remaining(const Dual<2> depth, const Dual<2> width) -> Film_section {
        const auto partial = [&] {
            const Dual<2> position = depth / width + 0.5F;
            const float t = position.value;
            const float inverse = 1.0F / (3.0F - 2.0F * t);
            const float square = inverse * inverse;
            const Dual<2> mean = position.mapped(t * (1.0F - 0.5F * t) * inverse, (3.0F - t * (3.0F - t)) * square, 3.0F * square * inverse);
            return Film_section{smoothstep(0.0F, 1.0F, position), width * mean};
        };
        return depth.value <= -0.5F * width.value ? Film_section{} : depth.value >= 0.5F * width.value ? Film_section{1.0F, depth} : partial();
    }

    auto grooved(const Dual<2> gap, const Film_section floor) const -> Film_section {
        const Dual<2> lower = gap * floor.area;
        const Dual<2> kept = (1.0F - gap) * area + lower;
        return gap.value >= 1.0F          ? floor
               : floor.area.value >= 1.0F ? Film_section{1.0F, mix(thickness, floor.thickness, gap)}
                                          : Film_section{kept, lower.value > 0.0F ? mix(thickness, floor.thickness, lower / kept) : thickness};
    }
};

// --- [COATING]

inline auto material_coating::applied(const Surface_state bare, const Dual<2> leveled, const Surface_state attacked, const Dual<2> wear, const Coating_exposure weather) const -> Coating_sample {
    constexpr float spread_hurst = 0.8F;
    constexpr float hidden = 1.0F / 256.0F;
    const material_coating coat = *this;
    const float pixel = bare.site.footprint();
    const Fractured crack = cracks.network.active() ? fractures(cracks, bare.site) : Fractured{.edge = INFINITY, .stock = bare.site};
    const Dual<2> blur = crack.stock.footprint(crack.bend);
    const auto uneven_places = [&] { return unit_fields(crack.stock, film.reach, spread_hurst, branch(seed, 1U)); };
    const Unit_fields places = film.unevenness * film.reach > 0.0F ? uneven_places() : Unit_fields{.field = {.seen = 0.0F}};
    const Stroke_sample hand = strokes.laid(crack.stock, film.leveling);
    const Dual<2> fill = leveled.without_unresolved_variance() - bare.coat.without_unresolved_variance();
    const Dual<2> laid = fill + sample_film_thickness(coat.film, bare, places, blur, branch(seed, 6U)) * hand.load * film.thickness + hand.rise
                         + (runs.share * runs.rise * runs.width * runs.spacing > 0.0F ? runs(crack.stock, branch(seed, 2U)) : Dual<2>());
    const float least = film.cling * film.thickness;
    const Dual<2> full = smooth_maximum(laid, Dual<2>(least), metal::min(least, film.thickness - least));

    const Coating_damage tear = sample_film_damage(coat, crack, attacked, full, weather);
    const Film_rim blister = blisters.share * blisters.radius > 0.0F ? blisters(crack.stock, crack.bend, branch(seed, 4U)) : Film_rim{};
    const Dual<2> inside = min(tear.rim.intact_distance, blister.intact_distance);
    const Dual<2> shoulder = min(inside, crack.edge);
    const Dual<2> unworn = full * (loss.rolling > 0.0F && metal::isfinite(shoulder.value) ? retracted_film_profile(shoulder, loss.rolling) : Dual<2>(1.0F));
    const Dual<2> left = unworn - bare.surroundings.worn;
    const Dual<2> span = length(gradient(left.without_unresolved_variance()));
    const Film_section uncut = bare.surroundings.worn.value > 0.0F ? Film_section::remaining(left, span) : Film_section{1.0F, unworn};
    const Dual<2> slit = metal::isfinite(crack.edge.value) ? saturate(crack.within(crack.opening, metal::sqrt(metal::max(crack.edge.slope_variance(), 0.0F)))) : Dual<2>();
    const Dual<2> gap = (slit + (1.0F - slit) * crack.unseen) * tear.crazing_weight;
    const Film_section cut = loss.cut > 0.0F && gap.value > 0.0F ? Film_section::remaining(left - loss.cut, span) : Film_section{};
    const Film_section remaining = uncut.grooved(gap, cut);
    const Dual<2> binding = tear.rim.intact * blister.intact * hand.cover * (1.0F - loss.chipping * wear);
    const Dual<2> attached = binding * uncut.area;
    const Dual<2> kept = binding * remaining.area;

    const bool varied = film.mottle_size > 0.0F && film.mottling + film.roughness_spread > 0.0F;
    const Unit_fields drying = varied ? unit_fields(crack.stock, film.mottle_size, brownian, branch(seed, 3U)) : Unit_fields{.field = {.seen = 0.0F}};
    const Film_mixture layer = mixture(coat.film, drying, blur, remaining.thickness);
    const Dual<2> clear = saturate((exp(-2.0F * layer.scattering) - hidden) / (1.0F - hidden));
    const Dual<2> rise = tear.rim.lift * tear.crazing_weight + blister.lift;
    const Dual<2> opaque = kept * (1.0F - clear);
    const float response = leveling_response(film.leveling, 2.0F * pixel);
    const float smoothed = metal::mix(1.0F, response * response, kept.value);
    const Dual<2> ground = with<&Dual<2>::slope_covariance>(bare.coat, bare.coat.slope_covariance * smoothed);
    const Dual<2> top = ground + (remaining.thickness + rise) * kept;
    const Dual<2> substance = mix(bare.height, ground + remaining.thickness, opaque) + rise * kept;

    const float shadowed = attached.value * gap.value * metal::saturate(safe_div(pixel, 2.0F * crack.opening.value)) * safe_div(uncut.thickness.value, uncut.thickness.value + crack.opening.value);
    const float chalked = metal::saturate(film.chalking * places.field.uneven(1)(film.unevenness));
    const auto coated = [&] {
        const float spread = film.roughness_spread;
        const float width = film.roughness * metal::exp(spread * (drying.field.standard().w - 2.0F * spread * drying.field.seen));
        const auto finish = with<&material_film::roughness>(film, metal::saturate(width));
        return phase_mixed(bare.surface, shade_film(finish, layer.pigment, bare, remaining.thickness.value, clear.value, chalked, hand.spread / hand.cover.value), kept.value);
    };
    const auto face = kept.value > 0.0F ? coated() : bare.surface;
    const Dual<2> open = 1.0F - kept;
    const Surface_state sealed = bare.with<&Surface_state::pores, &Surface_state::oxide, &Surface_state::deposit>(bare.pores * open, bare.oxide * open.value, bare.deposit * open.value);
    const auto painted =
        sealed.with<&Surface_state::surface, &Surface_state::height, &Surface_state::coat, &Surface_state::glint_density, &Surface_state::constituent, &Surface_state::local_visibility>(
            face, substance, top, bare.glint_density * (1.0F - opaque.value), bare.constituent + uint(kept.value > 0.5F), bare.local_visibility * (1.0F - shadowed));
    const auto stained = [&] {
        const Filled seam = filled(coat.cracks, crack, 0.0F);
        const Dual<2> present = tear.crazing_weight * attached;
        const Dual<2> filling = seam.rise * present;
        const float4 tint(metal::mix(float3(1.0F), seam.kept, present.value), 1.0F);
        const auto toned = with<&metal_surface_properties::base, &metal_surface_properties::coat>(face, face.base * tint, face.coat * tint);
        const auto inlaid = phase_mixed(toned, surfaced(seam.body), seam.opacity * seam.share.value * present.value);
        const auto sealed_face = seam.margin.value > 0.0F ? phase_mixed(inlaid, surfaced(seam.residue), seam.margin.value * present.value) : inlaid;
        return painted.with<&Surface_state::surface>(sealed_face).raised(filling);
    };
    const bool seamed = attached.value > 0.0F && (metal::isfinite(crack.edge.value) || crack.unseen.value > 0.0F);
    return {seamed ? stained() : painted, kept, tear.opened, crack.stock};
}

inline auto material_coating::over(const Surface_state bare, const Dual<2> leveled, const Dual<2> wear) const -> Surface_state {
    return film.thickness > 0.0F ? applied(bare, leveled, bare, wear, {}).surface : bare;
}

template <typename Ground>
inline auto material_coating::over(const Surface_state held, const Ground ground) const -> Surface_state {
    const Leveled_substrate under = leveled(held, film.thickness > 0.0F ? film.leveling : 0.0F, ground(held), ground);
    return over(under.substrate, under.smoothed_height, under.substrate.wear);
}

inline auto material_coating::operator()(const Surface_state held) const -> Surface_state {
    const material_film laid = film;
    return over(held, leveled(held, laid).smoothed_height, held.wear);
}

#endif
