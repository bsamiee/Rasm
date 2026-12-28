#pragma once

#include "flakes.h"
#include "graphics/materials/slots.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/application.h"
#include "graphics/materials/structure/detachment.h"
#include "graphics/materials/structure/fractures.h"
#include "graphics/materials/structure/shrinkage.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/rows.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/composition.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/weathering/fronts.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_film_coats = 16 };

// --- [TYPES] ---------------------------------------------------------------------------

// --- [FILM]

typedef struct material_film {
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Mean thickness one coat dries to, 0 for no film") USUAL(0.00002F, 0.002F);
    uint32_t coats PARAMETER(parameter_unit_one, 0, material_film_coats, "Coats laid one after another, each once the last had dried, 1 at 0") USUAL(1, 6);
    float shrinkage PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Share of a wet coat lost as it dries, which draws its level face back onto the relief") USUAL(0.0F, 0.85F);
    float leveling PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Wavelength of the relief that flow and surface tension smooth before the film sets") USUAL(0.0F, 0.02F);
    float filling PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Width of the hollows a tool works wet matter into, nearer to level than flow alone would bring them") USUAL(0.0F, 0.05F);
    float cling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Thickness left on the sharpest arris over the mean");
    float penetration PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Depth of dry matter that sinks into open pores, staining the ground below its face") USUAL(0.0F, 0.0002F);
    float batch PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of thickness from unit to unit over the mean");
    float drainage PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance from an edge or an arris over which the film drains thin");
    float gathering PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Extra thickness of the band that gathers inside an edge over the mean, heavier on the side a unit leaned to") USUAL(0.0F, 0.8F);
    float porosity PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Open pores of the dry film, which water fills and clears, 0 for one that seals its ground") USUAL(0.0F, 0.6F);
    float hardness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Hardness of the dry film on the scale of Mohs over 10, 0 to keep that of its ground") USUAL(0.05F, 0.6F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of a film of full thickness");
    float haze PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of an opaque film's reflection in a second, wider lobe") USUAL(0.0F, 0.95F);
    float haze_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Width of that lobe between the roughness and 1");
    float ior PARAMETER(parameter_unit_one, 1.0F, 2.5F, "Index of refraction of the binder");
#ifdef __METAL_VERSION__
    auto count() const -> uint { return metal::max(coats, 1U); }

    auto wet() const -> float { return thickness / (1.0F - shrinkage); }

    auto total() const -> float { return thickness * float(count()); }

    auto spanned() const -> float { return metal::max(leveling, filling); }

    auto leveled() const -> float { return 1.0F - metal::powr(shrinkage, float(count())); }
#endif
} material_film;

#ifdef __METAL_VERSION__

struct Film_mixture {
    Pigment pigment MEANING("Absorption and scattering of the whole depth of film");
    Dual<2> scattering MEANING("Its scattering in green light, with its slope");
    Pigment upper MEANING("Matter at the top of the film, seen over the rest"){};
};

struct Film_laying {
    Surface_location place MEANING("Where it was laid and set, the wall for a paint and the raw piece for a glaze");
    Dual<2> level MEANING("Face the wet film comes to rest at, before its own thickness");
    float crest MEANING("How sharply the ground stands out over the distance the film drains, from 0 to 1") = 0.0F;
    Dual<2> load MEANING("Share of the stated thickness laid here") = 1.0F;
    Dual<2> margin MEANING("Meters inside a line the wet film draws back from") = INFINITY;
    Dual<2> worn MEANING("Meters later events take below the top of the film") = 0.0F;
};

struct Coating_sample {
    Surface_state sealed MEANING("Ground with the coat on it, whole but for its cracks and the misses of the tool");
    Surface_state bared MEANING("Ground where the coat let go, with what stayed in its pores and hollows");
    Dual<2> opened MEANING("Share of the area where it let go");

    auto shown() const -> Surface_state { return opened.value > 0.0F ? covered(sealed, bared, opened) : sealed; }
};

#endif

// --- [COATING]

typedef struct material_pigmentation {
    metal_colorant_rows colorants MEANING("Substances dispersed in the film, a clear binder taking the rest");
    metal_dissolved_colorant_rows dyes MEANING("Substances dissolved in that binder, each by its weight, as a dye in shellac or a metal oxide in glass");
    float hunger PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Gloss lost where open pores drink the binder of a thin film");
    float chalking PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the binder weather took from a face under open sky, which leaves loose pigment");
#ifdef __METAL_VERSION__
    auto dispersed(const float ior) const -> Pigment;
    auto dissolved(const float reduction = 0.0F) const -> Pigment;
    auto mixture(const float ior, const Dual<2> thickness) const -> Film_mixture;
#endif
} material_pigmentation;

typedef struct material_runs {
    float spacing PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance between places where the film can run");
    float hold PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Thickest wet coat that hangs without running, 0 for one that never runs") USUAL(0.00005F, 0.001F);
    float length PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Length of the longest run");
    float width PARAMETER(parameter_unit_meter, 0.0001F, 0.1F, "Width of the drop at its end");
    float rise PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Height of that drop above the film");
    float trail PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Width and height of the trail behind a drop over the drop") USUAL(0.2F, 1.0F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Halvings from the largest run to the smallest");
    float fall PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the film runs in");
#ifdef __METAL_VERSION__
    auto operator()(const Surface_location at, const float wet, const float stray, const uint seed) const -> Dual<2>;
#endif
} material_runs;

typedef struct material_wrinkles {
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance between the ridges of a skin that dried over a film still wet, 0 for none") USUAL(0.0003F, 0.006F);
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Mean height of those ridges over the creases between them") USUAL(0.00002F, 0.0005F);
    float onset PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Thickness of dry film past which it wrinkles, 0 where all of it did") USUAL(0.0F, 0.0005F);
#ifdef __METAL_VERSION__
    auto operator()(const Surface_location at, const Dual<2> thickness, const uint seed) const -> Dual<2>;
#endif
} material_wrinkles;

typedef struct material_coating {
    material_film film;
    material_pigmentation pigments;
    material_flakes flakes MEANING("Metal or mica floating at the top of the coat");
    material_application strokes MEANING("Tool that laid it, its marks no deeper than the wet film");
    material_guide load MEANING("Share of the stated thickness laid here, all of it where it follows nothing and states nothing");
    material_runs runs;
    material_wrinkles wrinkles;
    material_shrinkage cracks MEANING("Cracks it opened as it dried, cooled or aged, farther apart the thicker all coats lie. Its depth is how far they reach in, 0 for all the way through");
    material_blisters blisters;
    material_detachment loss;
    float crossing PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Turn of the tool from one coat to the next") USUAL(0.0F, 1.5708F);
    uint32_t seed SEED("Draw of the film");
#ifdef __METAL_VERSION__
    auto flowing(const float doublings) const -> material_coating;
    auto worked(const Surface_location at, const Pattern_period period, const Application_ground ground) const -> Application_sample;

    template <typename Body, typename Top>
    auto applied(const Surface_state bare, const Film_laying laying, const Body body, const Top top, const Layer_loss torn = {}) const -> Coating_sample;

    template <typename Body, typename Top>
    auto over(const Surface_state bare, const Film_laying laying, const Body body, const Top top) const -> Surface_state;

    auto over(const Surface_state bare, const Film_laying laying) const -> Surface_state;

    template <typename Ground>
    auto over(const Surface_state held, const Ground ground) const -> Surface_state;
#endif
} material_coating;

ROWS(material_coating);

static_assert(sizeof(material_film) == 64U && sizeof(material_pigmentation) == 40U && sizeof(material_runs) == 32U && sizeof(material_wrinkles) == 12U);

#ifdef __METAL_VERSION__

struct Film_section {
    Dual<2> area;
    Dual<2> thickness;

    static auto remaining(const Dual<2> depth) -> Film_section {
        const Dual<2> width = length(gradient(depth.without_unresolved_variance()));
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

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [GROUND]

static inline auto widened(const Surface_state held, const float scale) -> Surface_state {
    const auto wider = [&](const Surface_location at) { return at.widened(scale); };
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
        &Surface_state::pores,
        &Surface_state::unit>(around,
        wider(held.site),
        wider(held.stock),
        expanded(held.height),
        expanded(held.coat),
        expanded(held.edge),
        expanded(held.bed),
        expanded(held.gap),
        expanded(held.pores),
        with<&Surface_unit::within>(held.unit, wider(held.unit.within)));
}

static inline auto laid_over(const Surface_state bare, const material_film film) -> Film_laying {
    const float finest = bare.surroundings.finest;
    const float spanned = bare.surroundings.spanned;
    const auto poured = [&](const Dual<2> fill) {
        const float deepest = film.wet() * float(film.count());
        const float fraction = metal::precise::tanh(fill.value / deepest);
        const float rate = 1.0F - fraction * fraction;
        return bare.coat + fill.mapped(deepest * fraction, rate, -2.0F * fraction * rate / deepest);
    };
    const Dual<2> hollow = spanned > 0.0F ? bare.surroundings.level.field() - bare.coat.without_unresolved_variance() : Dual<2>();
    const auto evened = [&] {
        const float share = metal::min(film.spanned() / spanned, 1.0F);
        return poured(hollow * (share * share));
    };
    const auto shaped = [&] {
        const float radius = 0.5F * M_1_PI_F * film.spanned();
        const Surface_shape shape = bare.shape(radius);
        const float2 broad = bare.site.differential(surface_axes(bare.site) * float3(shape.slope, 0.0F));
        const float weight = metal::min(radius / finest, 1.0F);
        return poured({-0.5F * radius * radius * (shape.convexity.x + shape.convexity.y), (broad - bare.coat.slope) * (weight * weight)});
    };
    const auto crested = [&] {
        const float radius = 0.5F * M_1_PI_F * spanned;
        const float convexity = finest > 0.0F ? bare.shape(film.drainage).convexity.x : metal::max(-hollow.value, 0.0F) / (radius * radius);
        return metal::saturate(convexity * film.drainage);
    };
    const bool flows = film.thickness * film.spanned() > 0.0F;
    return {
        .place = bare.site,
        .level = flows && spanned > 0.0F  ? evened()
                 : flows && finest > 0.0F ? shaped()
                                          : bare.coat,
        .crest = film.drainage * metal::max(finest, spanned) > 0.0F ? crested() : 0.0F,
        .worn = bare.surroundings.worn
    };
}

template <typename Ground>
static inline auto laid_over(const Surface_state held, const material_film film, const Surface_state bare, const Ground ground) -> Film_laying {
    const float scale = film.thickness > 0.0F ? metal::max(safe_div(0.5F * film.spanned(), held.site.footprint()), 1.0F) : 1.0F;
    const auto smoothed = [&] { return ground(widened(held, scale)).coat.pulled_back(metal::float2x2(1.0F / scale)); };
    const Dual<2> level = scale > 1.0F ? smoothed() : bare.coat;
    const auto bend = metric_relief(bare.site, level).curvature;
    const float convexity = metal::length(float2(0.5F * (bend[0].x - bend[1].y), bend[0].y)) - 0.5F * (bend[0].x + bend[1].y);
    return {.place = bare.site, .level = level, .crest = metal::saturate(convexity * film.drainage), .worn = bare.surroundings.worn};
}

static inline auto lognormal_deviation(const float spread) -> float { return metal::sqrt(metal::log(1.0F + spread * spread)); }

static inline auto drained(const material_film film, const Surface_state bare, const Film_laying laying, const uint seed) -> Dual<2> {
    const float4 draws = unit_draws(int4(as_type<int>(bare.element), 0, 0, 0), seed);
    const float thinned = 1.0F - film.cling;
    const auto edged = [&] {
        constexpr float faded = -32.0F;
        const bool pointed = bare.gap.value > 0.0F && bare.gap_depth == 0.0F;
        const Dual<2> border = pointed ? Dual<2>(faded * film.drainage) : bare.edge;
        const Dual<2> rim = metal::isfinite(laying.margin.value) ? max(border, -laying.margin) : border;
        const Dual<2> place = max(-abs(rim), faded * film.drainage) * (1.0F / film.drainage);
        const auto normal = slope_field(bare.site, rim);
        const Dual<2> lean = safe_div(dot(normal, bearing(math_tau * draws.x)), length(normal));
        return 1.0F - thinned * max(exp(place), laying.crest) - film.gathering * (1.0F + lean) * exp(1.0F + place) * place;
    };
    const float poured = film.batch > 0.0F ? lognormal(lognormal_deviation(film.batch), normal_quantile(draws.y)) : 1.0F;
    return (film.drainage > 0.0F ? edged() : Dual<2>(1.0F)) * poured;
}

// --- [TOOL]

inline auto material_coating::flowing(const float doublings) const -> material_coating {
    const float fluidity = metal::exp2(doublings);
    const float eased = metal::sqrt(fluidity);
    const auto melted =
        with<&material_film::leveling, &material_film::drainage, &material_film::roughness>(film, film.leveling * fluidity, film.drainage * eased, metal::saturate(film.roughness / eased));
    return with<&material_coating::film, &material_coating::runs>(*this, melted, with<&material_runs::hold>(runs, runs.hold / eased));
}

inline auto material_coating::worked(const Surface_location at, const Pattern_period period, const Application_ground ground) const -> Application_sample {
    const float wet = film.wet();
    const auto held = [&](const float depth) { return depth * film.thickness / (wet + metal::abs(depth)); };
    const auto marks = with<&material_strands::depth>(strokes.marks, held(strokes.marks.depth));
    const auto tool = with<&material_application::marks, &material_application::relief, &material_application::bead, &material_application::lip>(
        strokes, marks, held(strokes.relief), held(strokes.bead), held(strokes.lip));
    const float buried = 1.0F - (1.0F - film.shrinkage) * (1.0F - leveling_response(film.leveling, 2.0F * strokes.marks.width));
    const auto built = fold(Steps<material_film_coats>(film.count()), Application_sample{.load = 0.0F, .cover = 0.0F}, [&](const uint index, const Application_sample below) {
        const auto turned =
            with<&material_application::direction, &material_application::seed>(tool, strokes.direction + float(index) * crossing, index > 0U ? branch(strokes.seed, index) : strokes.seed);
        const Application_sample coat = turned.laid(at, film.leveling, 0.0F, period, ground);
        return with<&Application_sample::rise, &Application_sample::load, &Application_sample::cover>(
            coat, below.rise * buried + coat.rise * coat.cover, below.load + coat.load * coat.cover, below.cover + (1.0F - below.cover) * coat.cover);
    });
    const Dual<2> share = safe_div(1.0F, built.cover);
    return with<&Application_sample::rise, &Application_sample::load>(built, built.rise * share, built.load * share);
}

// --- [RUNS]

inline auto material_runs::operator()(const Surface_location at, const float wet, const float stray, const uint seed) const -> Dual<2> {
    constexpr uint most_columns = 1U + uint(0.1F / 0.001F);
    constexpr float halfway = 0.25F;
    constexpr float funnel = 7.0F;
    constexpr float narrowing = 0.5F;
    constexpr float straying = 0.2F;
    constexpr float bends = math_tau / 12.0F;
    const float margin = 0.5F * metal::min(width, spacing);
    const float2 down = bearing(fall);
    const float2 aside(-down.y, down.x);
    const float2 cell(length + 2.0F * width, spacing);
    const Dual<2> lower = plane_axis(at, down);
    const Dual<2> side = plane_axis(at, aside);
    const float2 point(lower.value, side.value);
    const auto place = lattice_at(point / cell);
    const float2 local = metal::fma(-place.origin, cell, point);
    const float overlap = (0.5F * funnel + straying) * width - margin;
    const float first = metal::floor((local.y - overlap) / spacing);
    const float last = metal::floor((local.y + overlap) / spacing);
    return fold(Steps<most_columns>(last - first + 1.0F), Dual<2>(), [&](const uint index, const Dual<2> held) {
        const int offset = int(first) + int(index);
        const int column = place.neighbor(int2(0, offset)).y;
        const float shift = unit_draws(int4(column, 0, 0, 0), seed).x;
        const float along = metal::fma(shift, cell.x, local.x);
        const float origin = metal::floor(along / cell.x);
        const int row = place.neighbor(int2(int(origin), 0)).x;
        const float4 draw = unit_draws(int4(column, row, 0, 1), seed);
        const float excess = wet * (1.0F + stray * normal_quantile(draw.x)) / hold - 1.0F;
        const auto ran = [&] {
            const float size = metal::exp2(-spread * draw.y);
            const float extent = length * draw.z * size * excess / (excess + halfway);
            const Dual<2> travel = lower.mapped(metal::fma(-origin, cell.x, along) - width, 1.0F);
            const Dual<2> beyond = max(travel - extent, 0.0F);
            const Dual<2> drop = exp(min(travel - extent, 0.0F) * (0.5F / (width * size)));
            const Dual<2> taper = mix(trail, 1.0F, drop) * size;
            const Dual<2> mouth = 1.0F + exp(max(travel, 0.0F) * (-narrowing / width)) * (funnel - 1.0F);
            const Dual<2> radius = taper * mouth * (0.5F * width);
            const float2 bend = bearing(metal::fma(travel.value, bends / width, math_tau * draw.w)) * straying;
            const Dual<2> strayed = travel.mapped(bend.y * width, bend.x * bends, -bend.y * bends * bends / width);
            const Dual<2> from = side.mapped(metal::fma(-float(offset), spacing, local.y) - metal::mix(margin, spacing - margin, draw.w), 1.0F) - strayed;
            const Dual<2> distance = squared(from) + squared(beyond);
            const auto inside = [&] {
                const Dual<2> fed = saturate(travel * (1.0F / metal::max(0.5F * extent, width)));
                return max(held, squared(1.0F - distance / squared(radius)) * fed * taper * rise);
            };
            return travel.value > 0.0F && distance.value < radius.value * radius.value ? inside() : held;
        };
        return excess > 0.0F ? ran() : held;
    });
}

// --- [WRINKLES]

inline auto material_wrinkles::operator()(const Surface_location at, const Dual<2> thickness, const uint seed) const -> Dual<2> {
    constexpr float crease = 0.1F;
    constexpr float mean = 0.8F;
    constexpr float2 setting(0.8F, 1.2F);
    const auto skinned = [&] {
        const Dual<2> swell = undulation(at, 2.0F * spacing, seed);
        const Dual<2> ridge = sqrt(squared(swell.without_unresolved_variance()) + (mean * mean * swell.variance + crease * crease)) - mean;
        const Dual<2> lost(0.0F, 0.0F, metal::float2x2(0.0F), 0.0F, swell.slope_covariance);
        return (ridge + lost) * (onset > 0.0F ? smoothstep(setting.x * onset, setting.y * onset, thickness) : Dual<2>(1.0F)) * depth;
    };
    return spacing * depth > 0.0F ? skinned() : Dual<2>();
}

// --- [LIGHT]

inline auto material_pigmentation::dispersed(const float ior) const -> Pigment {
    const Steps<field_rows_limit> kinds(colorants.count);
    const float solids = fold(kinds, 0.0F, [&](const uint index, const float held) { return held + colorants.first[index].share; });
    return fold(kinds, Pigment{}, [&](const uint index, const Pigment held) { return held + Pigment::from(colorants.first[index], ior, solids); });
}

inline auto material_pigmentation::dissolved(const float reduction) const -> Pigment {
    return fold(Steps<field_rows_limit>(dyes.count), Pigment{}, [&](const uint index, const Pigment held) { return held + Pigment::dissolved(dyes.first[index], reduction); });
}

inline auto material_pigmentation::mixture(const float ior, const Dual<2> thickness) const -> Film_mixture {
    const Pigment body = dispersed(ior) + dissolved();
    return {body * thickness.value, thickness * body.scattering.longer.x};
}

[[gnu::always_inline]] static inline auto shade_film(
    const material_film film, const Film_mixture layer, const Surface_state bare, const float thickness, const float clear, const float chalked, const float3 tone) -> metal_surface_properties {
    const float bound = 1.0F - chalked;
    const float outer = metal::mix(1.0F, film.ior, bound);
    const Band_spectrum body = layer.upper.over(layer.pigment.over(bare.bands())).mapped([&](const float4 within) { return saunderson_external(within, outer); });
    const auto face = with<&metal_surface_properties::metamerism>(dielectric_surface(metal::saturate(body.color() * tone), 1.0F - (1.0F - film.roughness) * bound), body.metamerism());
    const auto veil = hazed(with<&metal_surface_properties::diffuse_roughness,
                                &metal_surface_properties::specular,
                                &metal_surface_properties::ior,
                                &metal_surface_properties::opacity,
                                &metal_surface_properties::thickness,
                                &metal_surface_properties::thin_wall>(face, chalked, float4(float3(1.0F), bound), film.ior, bare.surface.opacity, bare.surface.thickness, bare.surface.thin_wall),
        film.haze * bound,
        film.haze_spread);
    const auto seen_through = [&] {
        const auto absorbed = layer.pigment.absorption + layer.upper.absorption;
        const float3 passed = metal::max(absorbed.mapped([](const float4 depth) { return metal::exp(-2.0F * depth); }).color(), 0.0F);
        const auto lacquered =
            with<&metal_surface_properties::coat_anisotropy, &metal_surface_properties::coat_darkening>(overlaid(bare.surface, passed, film.ior, face.roughness, thickness), face.anisotropy, bound);
        return phase_mixed(veil, lacquered, clear);
    };
    return clear > 0.0F ? seen_through() : veil;
}

// --- [COAT]

template <typename Body, typename Top>
[[gnu::always_inline]] inline auto material_coating::applied(const Surface_state bare, const Film_laying laying, const Body body, const Top top, const Layer_loss torn) const -> Coating_sample {
    constexpr float hidden = 1.0F / 256.0F;
    constexpr float uneven_hand = 0.15F;
    constexpr float thinnest = 0x1p-4F;
    const float pixel = bare.site.footprint();
    const float total = film.total();
    const Dual<2> hollow = laying.level.without_unresolved_variance() - bare.coat.without_unresolved_variance();
    const Dual<2> fill = hollow * film.leveled();
    const Dual<2> share = laying.load * (load.stated() ? max(load(laying.place), 0.0F) : Dual<2>(1.0F));
    const Dual<2> poured = drained(film, bare, laying, branch(seed, 6U)) * share;

    const Dual<2> thicker = max(fill * (1.0F / total) + poured, thinnest);
    const Dual<2> shrunk = cracks.active(total) ? cracks.reached(bare) * thicker : Dual<2>();
    const float parting = cracks.depth > 0.0F ? metal::min(cracks.depth, total) : total;
    const auto scaled = [&] {
        const material_fractures set = cracks.cracks(total);
        return with<&material_fractures::network, &material_fractures::filling>(
            set, with<&material_fracture_network::depth>(set.network, parting), with<&material_fracture_filling::open>(set.filling, 0.0F));
    };
    const material_fractures split = shrunk.value > 0.0F ? scaled() : material_fractures{};
    const auto parted = [&] {
        const auto met = with<&Fracture_ground::worn, &Fracture_ground::sparser>(Fracture_ground(bare, laying.place), laying.worn.value, log(thicker) * (cracks.growth / M_LN2_F));
        return cracks.split(split, met, shrunk);
    };
    const Fractured crack = shrunk.value > 0.0F ? parted() : Fractured{.edge = INFINITY, .stock = laying.place};
    const bool cracked = metal::isfinite(crack.edge.value) || crack.unseen.value > 0.0F;
    const Filled seam = cracked ? filled(split, crack, 0.0F) : Filled{.kept = 1.0F, .light = 1.0F};

    const Application_sample hand = worked(crack.stock, bare.period, Application_ground::under(bare));
    const Dual<2> built = poured * hand.load * film.thickness;
    const Dual<2> sunk = min(film.penetration * bare.pores, built);
    const bool sagging = runs.hold * runs.rise * runs.width * runs.spacing > 0.0F;
    const Dual<2> sagged = sagging ? runs(crack.stock, film.wet(), metal::length(float2(uneven_hand, M_SQRT1_2_F * strokes.load)), branch(seed, 2U)) : Dual<2>();
    const Dual<2> least = film.cling * total * min(share, 1.0F);
    const Dual<2> full = smooth_maximum(fill + built - sunk + hand.rise + sagged, least, metal::min(least.value, total - least.value));

    const auto opened_up = [&] {
        const Surface_pieces near = bare.pieces.cracked({crack.nearest}, parting);
        return split.network.divides() ? near.parted(with<&Surface_piece::depth>(crack.shape, parting)) : near;
    };
    const Surface_pieces plates = cracked ? opened_up() : bare.pieces;
    const Layer_loss own =
        loss.lost(bare.with<&Surface_state::stock, &Surface_state::pieces>(crack.stock, plates), {.thickness = full * (1.0F / total)}).joined(blisters(crack.stock, branch(seed, 4U)));
    const Layer_loss gone = own.joined(torn);
    const Dual<2> crazed = loss.crazed(gone);
    const Dual<2> left = loss.profile(gone, full, min(crack.edge, laying.margin)) - laying.worn - seam.taken * crazed;
    const Film_section uncut = Film_section::remaining(left);
    const Dual<2> slit = metal::isfinite(crack.edge.value) ? saturate(crack.within(crack.opening, metal::sqrt(metal::max(crack.edge.slope_variance(), 0.0F)))) : Dual<2>();
    const Dual<2> gap = (slit + (1.0F - slit) * crack.unseen) * crazed;
    const Film_section section = uncut.grooved(gap, cracks.depth > 0.0F && gap.value > 0.0F ? Film_section::remaining(left - cracks.depth) : Film_section{});
    const Dual<2> bound = hand.cover * (metal::isfinite(laying.margin.value) ? shape_coverage(-laying.margin) : Dual<2>(1.0F));

    const auto soaked = [&] {
        const Film_mixture stain = body(bare, sunk);
        return bare.with<&Surface_state::surface>(recolored(bare.surface, stain.pigment.over(bare.bands())));
    };
    const Surface_state ground = sunk.value > 0.0F ? soaked() : bare;
    const float steep = metric_relief(bare.site, ground.coat).slope_variance();
    const float hidden_width = ground.coat.variance > 0.0F ? metal::min(math_tau * metal::sqrt(safe_div(ground.coat.variance, steep)), 2.0F * pixel) : 2.0F * pixel;
    const float response = 1.0F - film.leveled() * (1.0F - leveling_response(film.leveling, hidden_width));
    const float chalked = metal::saturate(pigments.chalking * bare.surroundings.visibility.value * bare.local_visibility);
    const float starved = pigments.hunger * metal::saturate(2.0F * bare.pores.value);
    const auto filmed = [&](const Dual<2> area, const Dual<2> depth, const Dual<2> lifted) -> Surface_state {
        const Film_mixture layer = body(bare, depth);
        const Dual<2> clear = saturate((exp(-2.0F * (layer.scattering + layer.upper.scattering.longer.x)) - hidden) / (1.0F - hidden));
        const float dull = 1.0F - starved * metal::exp(-2.0F * depth.value / total);
        const auto finish = with<&material_film::roughness>(film, 1.0F - (1.0F - film.roughness * (1.0F - hand.closed.value)) * dull);
        const Dual<2> opaque = area * (1.0F - clear);
        const Dual<2> open = 1.0F - area;
        const Dual<2> bed = with<&Dual<2>::slope_covariance>(ground.coat, ground.coat.slope_covariance * metal::mix(1.0F, response * response, area.value));
        const bool hidden_grain = opaque.value > 0.5F;
        return ground.with<&Surface_state::surface,
            &Surface_state::height,
            &Surface_state::coat,
            &Surface_state::pores,
            &Surface_state::pore_depth,
            &Surface_state::hardness,
            &Surface_state::oxide,
            &Surface_state::deposit,
            &Surface_state::flakes,
            &Surface_state::constituent,
            &Surface_state::constituent_edge,
            &Surface_state::constituent_breadth,
            &Surface_state::constituent_cleavage,
            &Surface_state::body_hardness>(phase_mixed(ground.surface, shade_film(finish, layer, ground, depth.value, clear.value, chalked, hand.tone), area.value),
            mix(ground.height, bed + depth, opaque) + lifted * area,
            bed + (depth + lifted) * area,
            mix(ground.pores, film.porosity * (1.0F - hand.closed), area),
            mix(ground.pore_depth, depth, area),
            film.hardness > 0.0F ? mix(ground.hardness, film.hardness, area) : ground.hardness,
            ground.oxide * open.value,
            ground.deposit * open.value,
            ground.flakes.thinned(1.0F - opaque.value),
            ground.constituent + uint(area.value > 0.5F),
            hidden_grain ? Dual<2>(-FLT_MAX) : ground.constituent_edge,
            hidden_grain ? INFINITY : ground.constituent_breadth,
            hidden_grain ? Dual<2>() : ground.constituent_cleavage,
            hidden_grain ? 0.0F : ground.body_hardness);
    };

    const Dual<2> attached = bound * uncut.area;
    const Dual<2> kept = bound * section.area;
    const Dual<2> lifted = gone.lift + max(gone.beside(split.motion.curl_reach) * split.motion.curl, crack.lift(split.motion, crazed)) + wrinkles(crack.stock, full, branch(seed, 5U));
    const auto coated = [&] {
        const float shadowed = attached.value * gap.value * metal::saturate(safe_div(pixel, 2.0F * crack.opening.value)) * safe_div(uncut.thickness.value, uncut.thickness.value + crack.opening.value);
        const Surface_state painted = filmed(kept, section.thickness, lifted);
        const float age = kept.value > 0.5F && loss.age > 0.0F ? metal::min(loss.age, painted.age) : painted.age;
        return top(flakes.over(painted.with<&Surface_state::age, &Surface_state::local_visibility>(age, painted.local_visibility * (1.0F - shadowed)), crack.stock, kept), kept);
    };
    const Surface_state painted = kept.value > 0.0F ? coated() : ground;
    const auto seamed = [&] {
        const Dual<2> present = crazed * attached;
        const float4 tint(metal::mix(float3(1.0F), seam.kept, present.value), 1.0F);
        const auto face = painted.surface;
        const auto toned = with<&metal_surface_properties::base, &metal_surface_properties::coat>(face, face.base * tint, face.coat * tint);
        const auto inlaid = phase_mixed(toned, seam.body.surface(), seam.opacity * seam.share.value * present.value);
        const auto edged = seam.margin.value > 0.0F ? phase_mixed(inlaid, seam.residue.surface(), seam.margin.value * present.value) : inlaid;
        const float lit = painted.local_visibility * metal::mix(1.0F, seam.light, present.value);
        const Dual<2> filling = gap * attached * uncut.thickness * (seam.opacity * (1.0F - cracks.pattern.filling.open));
        const Surface_pieces pieces = cracks.pattern.filling.healed() ? bare.pieces : plates;
        return painted.with<&Surface_state::surface, &Surface_state::local_visibility, &Surface_state::pieces>(edged, lit, pieces).raised(seam.rise * present + filling);
    };

    const Film_section residue = Film_section::remaining(loss.clinging * max(hollow, 0.0F));
    const Surface_state bared = loss.clinging * residue.area.value > 0.0F ? filmed(residue.area * bound, residue.thickness, 0.0F) : ground;
    return {cracked && attached.value > 0.0F ? seamed() : painted, bared.with<&Surface_state::age>(metal::min(bared.age, gone.since)), loss.bared(own, full)};
}

template <typename Body, typename Top>
inline auto material_coating::over(const Surface_state bare, const Film_laying laying, const Body body, const Top top) const -> Surface_state {
    return film.thickness > 0.0F ? applied(bare, laying, body, top).shown() : bare;
}

inline auto material_coating::over(const Surface_state bare, const Film_laying laying) const -> Surface_state {
    return over(bare, laying, [&](const Surface_state, const Dual<2> thickness) { return pigments.mixture(film.ior, thickness); }, [](const Surface_state painted, const Dual<2>) { return painted; });
}

template <typename Ground>
inline auto material_coating::over(const Surface_state held, const Ground ground) const -> Surface_state {
    const Surface_state bare = ground(held);
    return over(bare, laid_over(held, film, bare, ground));
}

#endif
