#pragma once

#include "data/parameters/parameter.h"
#include "flake_pigments.h"
#include "graphics/materials/breakage/detachment.h"
#include "graphics/materials/breakage/fractures.h"
#include "graphics/materials/slots.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/tooling/application.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/composition.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/weathering/fronts.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#include "graphics/shading/surfaces/sheets.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_film_coats = 16 };

// --- [TYPES] ---------------------------------------------------------------------------

// --- [FILM]

typedef struct SUBJECT(light) material_film {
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

    MEANING("Meters of relief it wants evened out under it") auto spanned() const -> float { return thickness > 0.0F ? metal::max(leveling, filling) : 0.0F; }

    auto leveled() const -> float { return 1.0F - metal::powr(shrinkage, float(count())); }
#endif
} material_film;

typedef struct SUBJECT(color) material_pigmentation {
    shading_pigment_share_rows colorants MEANING("Substances dispersed in the film, a clear binder taking the rest");
    shading_dissolved_colorant_rows dyes MEANING("Substances dissolved in that binder, each by its weight, as a dye in shellac or a metal oxide in glass");
    float hunger PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Gloss lost where open pores drink the binder of a thin film");
    material_loss_sizes weather MEANING("Extents of patches of binder lost to weather");
    float chalking PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the binder weather took from a face under open sky, which leaves loose pigment");
#ifdef __METAL_VERSION__
    auto dissolved(const float reduction = 0.0F) const -> Pigment;
    auto mixture(const float ior, const Dual<2> thickness) const -> struct Film_mixture;
#endif
} material_pigmentation;

typedef struct SUBJECT(relief) material_runs {
    float spacing PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance between places where the film can run");
    float hold PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Thickest wet coat that hangs without running, 0 for one that never runs") USUAL(0.00005F, 0.001F);
    float length PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Length of the longest run, which hangs on past the border of the film");
    float width PARAMETER(parameter_unit_meter, 0.0001F, 0.1F, "Width of the drop at its end");
    float rise PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Height of that drop above the film");
    float trail PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Width and height of the trail behind a drop over the drop") USUAL(0.2F, 1.0F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Halvings from the largest run to the smallest");
    float fall PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the film runs in");
#ifdef __METAL_VERSION__
    template <typename Wet>
    auto operator()(const Surface_location& at, const Pattern_period period, const Wet wet, const uint seed) const -> Dual<2>;
#endif
} material_runs;

typedef struct SUBJECT(relief) material_wrinkles {
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance between the ridges of a skin that dried over a film still wet, 0 for none") USUAL(0.0003F, 0.006F);
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Mean height of those ridges over the creases between them") USUAL(0.00002F, 0.0005F);
    float onset PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Thickness of dry film past which it wrinkles, 0 where all of it did") USUAL(0.0F, 0.0005F);
#ifdef __METAL_VERSION__
    auto operator()(const Surface_location& at, const Dual<2> thickness, const uint seed) const -> Dual<2>;
#endif
} material_wrinkles;

// --- [COATING]

typedef struct SUBJECT(form) material_coating {
    material_film film;
    material_pigmentation pigments;
    material_flakes flakes MEANING("Metal or mica floating at the top of the coat");
    float crossing PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Turn of the tool from one coat to the next") USUAL(0.0F, 1.5708F);
    material_application strokes MEANING("Tool that laid it, its marks no deeper than the wet film");
    material_guide load MEANING("Share of the stated thickness laid here, all of it where it follows nothing and states nothing");
    material_runs runs;
    material_wrinkles wrinkles;
    material_blisters blisters;
    material_shrinkage cracks MEANING("Cracks it opened as it dried, cooled or aged, farther apart the thicker all coats lie. Its depth is how far they reach in, 0 for all the way through. Its curl "
                                      "also rolls a broken edge back to show the underside, once the breadth that came loose before it broke turns past upright");
    material_detachment loss;
    uint32_t seed SEED("Draw of the film");
#ifdef __METAL_VERSION__
    auto flowing(const float doublings) const -> material_coating;
    auto worked(const Surface_location at, const Pattern_period period, const Application_ground ground) const -> Application_sample;

    template <typename Body>
    auto filmed(const Surface_state& ground, const Application_sample hand, const Layer_section section, const Dual<2> lifted, const Body body, const float fused = 0.0F) const -> Surface_state;

    template <typename Body, typename Top>
    auto applied(const Surface_state& bare, const struct Film_laying laying, const Body body, const Top top, const Layer_loss torn = {}) const -> struct Coating_sample;
#endif
} material_coating;

ROWS(material_coating);

typedef struct ROLE(finish, 0.3F) SUBJECT(color) material_paint {
    material_coating_rows coats MEANING("Coats from the ground outward, as primer, color and varnish or one limewash over another, each with its own recipe, tool, age and loss");
    material_detachment loss MEANING("Failure of the whole paint from what it lies on, each coat drawing back from the one beneath");
    float undercoat PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that time each coat under the top one has been open, 0 where the top one alone lets go") USUAL(0.7F, 1.0F);
    float spared PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of every coat left out here, on a flat wall and a bent body alike, 0 where all of it lies and 1 where none was laid");
#ifdef __METAL_VERSION__
    auto years(const uint above) const -> float { return above > 0U ? loss.age * metal::powr(undercoat, float(above)) : loss.age; }

    [[gnu::always_inline]] auto torn(const Layer_loss top, const uint above) const -> Layer_loss { return above == 0U || undercoat > 0.0F ? top.before(loss.age - years(above)) : Layer_loss{}; }

    auto over(const Surface_state& bare, const struct Film_laying laying, const Layer_loss top, const Dual<2> through = 0.0F) const -> Surface_state;
#endif
    STAGE
} material_paint;

static_assert(sizeof(material_film) == 64U && sizeof(material_pigmentation) == 64U && sizeof(material_runs) == 32U && sizeof(material_wrinkles) == 12U);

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
    float fused MEANING("Share of its ground it melted into, as a glaze into clay, so that nothing of the face between them is left") = 0.0F;
};

struct Film_roll {
    Dual<2> share MEANING("Share of the film here that a strip of it, rolled back from its broken edge, hides");
    Dual<2> rise MEANING("Meters the back of that strip stands over the film");
    float years MEANING("Years since the strip came off its ground");
    bool whole MEANING("The strip left with the whole paint");
};

struct Coating_sample {
    Surface_state sealed MEANING("Ground with the coat on it, whole but for its cracks and the misses of the tool");
    Surface_state bared MEANING("Ground where the coat let go, with what stayed in its pores and hollows");
    Dual<2> opened MEANING("Share of the area where it let go");
    Film_roll roll;

    [[gnu::always_inline]] auto shown() const -> Surface_state { return opened.value > 0.0F ? covered(sealed, bared, opened) : sealed; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [GROUND]

[[gnu::always_inline]] static inline auto laid_over(const Surface_state& bare, const material_film film) -> Film_laying {
    return by_reference([&]() __attribute__((always_inline)) -> Film_laying {
        const float spanned = bare.surroundings.spanned;
        const float radius = 0.5F * M_1_PI_F * spanned;
        const bool flows = film.thickness * film.spanned() * spanned > 0.0F;
        const Dual<2> hollow = flows ? bare.surroundings.level.field() - bare.coat.without_unresolved_variance() : Dual<2>();
        const auto filled = [&] {
            const float reached = metal::min(film.spanned() / spanned, 1.0F);
            const float deepest = film.wet() * float(film.count());
            const float fraction = metal::precise::tanh(hollow.value * reached * reached / deepest);
            const float rate = 1.0F - fraction * fraction;
            return bare.coat + (hollow * (reached * reached)).mapped(deepest * fraction, rate, -2.0F * fraction * rate / deepest);
        };
        return {
            .place = bare.site,
            .level = flows ? filled() : bare.coat,
            .crest = flows ? metal::saturate(metal::max(-hollow.value, 0.0F) * film.drainage / (radius * radius)) : 0.0F,
            .worn = bare.surroundings.worn
        };
    });
}

[[gnu::always_inline]] static inline auto drained(const material_film film, const Surface_state& bare, const Film_laying laying, const uint seed) -> Dual<2> {
    const float4 draws = unit_draws(int4(as_type<int>(bare.element), 0, 0, 0), seed);
    const float thinned = 1.0F - film.cling;
    const auto edged = [&]() __attribute__((always_inline)) {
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

[[gnu::always_inline]] inline auto material_coating::flowing(const float doublings) const -> material_coating {
    const float fluidity = metal::exp2(doublings);
    const float eased = metal::sqrt(fluidity);
    const auto melted =
        with<&material_film::leveling, &material_film::drainage, &material_film::roughness>(film, film.leveling * fluidity, film.drainage * eased, metal::saturate(film.roughness / eased));
    return with<&material_coating::film, &material_coating::runs>(*this, melted, with<&material_runs::hold>(runs, runs.hold / eased));
}

[[gnu::always_inline]] inline auto material_coating::worked(const Surface_location at, const Pattern_period period, const Application_ground ground) const -> Application_sample {
    return by_reference([&]() __attribute__((always_inline)) -> Application_sample {
        const float wet = film.wet();
        const auto held = [&](const float depth) { return depth * film.thickness / (wet + metal::abs(depth)); };
        const auto marks = with<&material_strands::depth>(strokes.marks, held(strokes.marks.depth));
        const auto tool = with<&material_application::marks, &material_application::relief, &material_application::bead, &material_application::lip>(
            strokes, marks, held(strokes.relief), held(strokes.bead), held(strokes.lip));
        const float buried = 1.0F - (1.0F - film.shrinkage) * (1.0F - leveling_response(film.leveling, 2.0F * strokes.marks.width));
        const uint own = branch(strokes.seed, seed);
        const auto built =
            fold(Steps<material_film_coats>(film.count()), Application_sample{.load = 0.0F, .cover = 0.0F}, [&](const uint index, const Application_sample below) __attribute__((always_inline)) {
                const auto turned = with<&material_application::direction, &material_application::seed>(tool, strokes.direction + float(index) * crossing, index > 0U ? branch(own, index) : own);
                const Application_sample coat = turned.laid(at, film.leveling, 0.0F, period, ground);
                const Dual<2> area = coat.cover.without_unresolved_variance();
                return with<&Application_sample::rise, &Application_sample::load, &Application_sample::cover>(
                    coat, below.rise * buried + coat.rise * area, below.load + coat.load * area, below.cover + (1.0F - below.cover) * coat.cover);
            });
        const Dual<2> share = safe_div(1.0F, built.cover.without_unresolved_variance());
        return with<&Application_sample::rise, &Application_sample::load>(built, built.rise * share, built.load * share);
    });
}

// --- [RUNS]

template <typename Wet>
inline auto material_runs::operator()(const Surface_location& at, const Pattern_period period, const Wet wet, const uint seed) const -> Dual<2> {
    constexpr uint columns = 1U + uint(0.1F / 0.001F);
    constexpr float halfway = 0.25F;
    constexpr float funnel = 2.8F;
    constexpr float narrowing = 2.0F / funnel;
    constexpr float straying = 0.1F;
    constexpr float bends = math_tau / 12.0F;
    const float2 down = bearing(fall);
    const float2 aside(-down.y, down.x);
    const Repeating_lattice lattice = repeating(metal::float2x2(float2(length + 2.0F * width, 0.0F), float2(0.0F, spacing)), period.on(at), fall);
    const float2 place = lattice.inverse * at.point.xy;
    const float reach = (0.5F * funnel + straying) * width / metal::length(lattice.cell[1]);
    const float2 first(metal::floor(place.x) - 1.0F, metal::floor(place.y - reach));
    const uint across = metal::min(uint(metal::floor(place.y + reach) - first.y) + 1U, columns);
    return fold(Steps<2U * columns>(2U * across), Dual<2>(), [&](const uint index, const Dual<2> held) {
        const float2 cell = first + float2(index & 1U, index >> 1U);
        const int2 name = lattice.wrapped(int2(cell));
        const float4 draw = unit_draws(int4(name, 0, 1), seed);
        const float4 own = unit_draws(int4(name, 1, 1), seed);
        const float2 origin = lattice.cell * (cell + draw.xy);
        const Dual<2> travel = plane_axis(at, down) - metal::dot(origin, down);
        const auto ran = [&] {
            const float excess = metal::max(wet(at.shifted(float3(origin - at.point.xy, 0.0F)), normal_quantile(draw.z)) / hold - 1.0F, 0.0F);
            const float size = metal::exp2(-spread * draw.w);
            const float extent = length * own.x * size * excess / (excess + halfway);
            const Dual<2> beyond = max(travel - extent, 0.0F);
            const Dual<2> taper = mix(trail, 1.0F, exp(min(travel - extent, 0.0F) * (0.5F / (width * size)))) * size;
            const Dual<2> radius = taper * (1.0F + exp(travel * (-narrowing / width)) * (funnel - 1.0F)) * (0.5F * width);
            const Dual<2> strayed = sin(travel * (bends / width) + math_tau * own.y) * (straying * width);
            const Dual<2> distance = squared(plane_axis(at, aside) - metal::dot(origin, aside) - strayed) + squared(beyond);
            const Dual<2> fed = saturate(travel * (1.0F / metal::max(0.5F * extent, width)));
            const auto inside = [&] { return max(held, squared(1.0F - distance / squared(radius)) * fed * taper * rise); };
            return extent > 0.0F && distance.value < radius.value * radius.value ? inside() : held;
        };
        return travel.value > 0.0F ? ran() : held;
    });
}

// --- [WRINKLES]

inline auto material_wrinkles::operator()(const Surface_location& at, const Dual<2> thickness, const uint seed) const -> Dual<2> {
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

inline auto material_pigmentation::dissolved(const float reduction) const -> Pigment {
    return fold(Steps<field_rows_limit>(dyes.count), Pigment{}, [&](const uint index, const Pigment held) { return held + Pigment::dissolved(dyes.first[index], reduction); });
}

[[gnu::always_inline]] inline auto material_pigmentation::mixture(const float ior, const Dual<2> thickness) const -> Film_mixture {
    return by_reference([&]() __attribute__((always_inline)) -> Film_mixture {
        const Pigment body = Pigment::dispersed(colorants, ior).body + dissolved();
        return {body * thickness.value, thickness * body.scattering.longer.x};
    });
}

[[gnu::always_inline]] static inline auto shade_film(const material_film film,
    const Film_mixture layer,
    const Surface_state& bare,
    const Band_spectrum ground,
    const float closed,
    const float thickness,
    const float clear,
    const float chalked,
    const float3 tone) -> shading_surface_properties {
    const float bound = 1.0F - chalked;
    const float outer = metal::mix(1.0F, film.ior, bound);
    const Band_spectrum body = saunderson_external(layer.upper.over(layer.pigment.over(ground)), outer);
    const auto face = with<&shading_surface_properties::metamerism>(dielectric_surface(metal::saturate(body.color() * tone), 1.0F - (1.0F - film.roughness) * bound), body.metamerism());
    const auto veil = hazed(with<&shading_surface_properties::diffuse_roughness,
                                &shading_surface_properties::specular,
                                &shading_surface_properties::ior,
                                &shading_surface_properties::opacity,
                                &shading_surface_properties::thickness,
                                &shading_surface_properties::thin_wall>(face, chalked, float4(float3(1.0F), bound), film.ior, bare.surface.opacity, bare.surface.thickness, bare.surface.thin_wall),
        film.haze * bound,
        film.haze_spread);
    const auto lit_behind = [&]() __attribute__((always_inline)) {
        const auto light = graphics::shading::layer_light(layer.pigment + layer.upper);
        return bare.surface.transmission.a > 0.0F
                   ? overlaid(graphics::shading::lying_on(bare.surface, veil, light), float3(1.0F), film.ior, face.roughness, thickness)
                   : graphics::shading::lit_through(veil, graphics::shading::Sheet{veil.base.rgb, laid_over(light, graphics::shading::sheet_light(bare.surface)).transmitted});
    };
    const auto cover = bare.surface.transmission.a + bare.surface.thin_wall > 0.0F ? lit_behind() : veil;
    const auto seen_through = [&]() __attribute__((always_inline)) {
        const auto absorbed = layer.pigment.absorption + layer.upper.absorption;
        const float3 passed = metal::max(absorbed.mapped([](const float4 depth) { return metal::exp(-2.0F * depth); }).color(), 0.0F);
        return with<&shading_surface_properties::coat_darkening>(overlaid(bare.surface, cover, passed, clear, film.ior, face.roughness, thickness), bound * (1.0F - closed));
    };
    return clear > 0.0F ? seen_through() : cover;
}

// --- [ROLL]

static inline auto rolled_back(const Layer_loss& gone, const material_fracture_motion motion, const Dual<2> bend) -> Film_roll {
    constexpr float upright = M_PI_2_F;
    const Dual<2> radius = bend * (0.5F * safe_div(motion.curl_reach * motion.curl_reach, motion.curl));
    const auto turned = [&]() -> Film_roll {
        const Dual<2> turn = min((gone.inside + gone.standing * gone.pace) / radius, 3.0F * upright);
        const auto curled = [&]() -> Film_roll {
            const Dual<2> breadth = (1.0F - sin(turn)) * radius;
            const Dual<2> bare = shape_coverage(gone.inside);
            const Dual<2> along = min(max(gone.inside, 0.0F) / radius, 2.0F);
            const Dual<2> arched = sqrt(along.mapped(along.value * (2.0F - along.value), 2.0F * (1.0F - along.value), -2.0F));
            return {saturate(safe_div(shape_coverage(gone.inside - breadth) - bare, 1.0F - bare)), (1.0F + arched) * radius, gone.standing.value, false};
        };
        return turn.value > upright ? curled() : Film_roll{};
    };
    return radius.value > 0.0F && metal::isfinite(gone.inside.value) ? turned() : Film_roll{};
}

// --- [COAT]

template <typename Body>
[[gnu::always_inline]] inline auto material_coating::filmed(
    const Surface_state& ground, const Application_sample hand, const Layer_section section, const Dual<2> lifted, const Body body, const float fused) const -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        constexpr float hidden = 1.0F / 256.0F;
        const Dual<2> area = section.area;
        const Dual<2> depth = section.thickness;
        const float steep = metric_relief(ground.site, ground.coat).slope_variance();
        const float pixels = 2.0F * ground.site.footprint();
        const float hidden_width = ground.coat.variance > 0.0F ? metal::min(math_tau * metal::sqrt(safe_div(ground.coat.variance, steep)), pixels) : pixels;
        const float response = 1.0F - film.leveled() * (1.0F - leveling_response(film.leveling, hidden_width));
        const auto chalk = [&] {
            const auto sizes = pigments.weather;
            return metal::saturate(
                pigments.chalking * ground.surroundings.visibility.value * ground.local_visibility * sizes.rate(ground).value * uneven(sizes.field(ground.site, seed), sizes.contrast).value);
        };
        const float chalked = pigments.chalking > 0.0F ? chalk() : 0.0F;

        const Film_mixture layer = body(depth);
        const float index = metal::mix(film.ior, 1.0F, chalked);
        const float closed = (1.0F - fused) * ground.closed_face();
        const Band_spectrum met = ground.entered(ground.bands(), index, fused);
        const float ways = ground.surface.transmission.a > 0.0F ? 1.0F : 2.0F;
        const Dual<2> clear = saturate((exp(-ways * (layer.scattering + layer.upper.scattering.longer.x)) - hidden) / (1.0F - hidden));
        const float dull = 1.0F - pigments.hunger * metal::saturate(2.0F * ground.pores.value) * metal::exp(-2.0F * depth.value / film.total());
        const auto finish = with<&material_film::roughness>(film, 1.0F - (1.0F - film.roughness * (1.0F - hand.closed.value)) * dull);
        const Dual<2> opaque = area * (1.0F - clear);
        const Dual<2> open = 1.0F - area;
        const Dual<2> bed = with<&Dual<2>::slope_covariance>(ground.coat, ground.coat.slope_covariance * metal::mix(1.0F, response * response, area.value));
        const Dual<2> hollow = film.porosity * (1.0F - hand.closed);
        const Dual<2> left = mix(ground.pores, hollow, area);
        const auto face = shade_film(finish, layer, ground, met, closed, depth.value, clear.value, chalked, hand.tone);
        const auto cleared = [&] { return ground.soaked_under(met, layer.pigment + layer.upper, film.ior, hollow.value, face.ior, hollow.value); };
        const Surface_state together = ground.with<&Surface_state::surface,
            &Surface_state::height,
            &Surface_state::coat,
            &Surface_state::cells,
            &Surface_state::pores,
            &Surface_state::pore_depth,
            &Surface_state::pore_light,
            &Surface_state::hardness,
            &Surface_state::oxide,
            &Surface_state::deposit,
            &Surface_state::flakes,
            &Surface_state::constituent,
            &Surface_state::color_ior>(phase_mixed(ground.surface, face, area.value),
            mix(ground.height, bed + depth, opaque) + lifted * area,
            bed + (depth + lifted) * area,
            ground.cells.field() * open,
            left,
            mix(ground.pore_depth, depth, area),
            ground.pore_light * (1.0F - opaque),
            film.hardness > 0.0F ? mix(ground.hardness, film.hardness, area) : ground.hardness,
            ground.oxide * open.value,
            ground.deposit * open.value,
            ground.flakes.thinned(1.0F - opaque.value),
            ground.constituent + uint(area.value > 0.5F),
            ground.color_ior_beside(index, hollow.value, opaque.value));
        const Surface_state::Pore_water across{hollow.value, ground.moisture.value, ground.moisture_ior};
        const Surface_state coated =
            together.with<&Surface_state::soaked>(ground.soaked_beside(face, hollow.value > 0.0F ? cleared() : graphics::shading::Soaked_face{}, across, area.value, together));
        const auto grainless = [&]() __attribute__((always_inline)) {
            return coated.with<&Surface_state::constituent_edge, &Surface_state::constituent_breadth, &Surface_state::constituent_cleavage, &Surface_state::body_hardness>(
                Dual<2>(-FLT_MAX), INFINITY, Dual<2>(), 0.0F);
        };
        return opaque.value > 0.5F ? grainless() : coated;
    });
}

template <typename Body, typename Top>
[[gnu::always_inline]] inline auto material_coating::applied(const Surface_state& bare, const Film_laying laying, const Body body, const Top top, const Layer_loss torn) const -> Coating_sample {
    return by_reference([&]() __attribute__((always_inline)) -> Coating_sample {
        constexpr float uneven_hand = 0.15F;
        constexpr float thinnest = 0x1p-4F;
        const float total = film.total();

        // --- [LAYING]

        const Dual<2> hollow = laying.level.without_unresolved_variance() - bare.coat.without_unresolved_variance();
        const Dual<2> share = laying.load * (load.stated() ? max(load(laying.place), 0.0F) : Dual<2>(1.0F));
        const Dual<2> laid = min(share, 1.0F);
        const Dual<2> fill = hollow * laid * film.leveled();
        const Dual<2> poured = drained(film, bare, laying, branch(seed, 6U)) * share;
        const auto level = with<&material_fractures::filling>(cracks.pattern, with<&material_fracture_filling::open>(cracks.pattern.filling, 0.0F));
        const Dried_layer dry = Dried_layer::of(with<&material_shrinkage::pattern>(cracks, level), bare, laying.place, total, laying.worn, max(fill * (1.0F / total) + poured, thinnest));
        const Fractured& crack = dry.crack;

        const Application_sample hand = worked(crack.stock, bare.period, Application_ground::under(bare));
        const Dual<2> built = poured * hand.load * film.thickness;
        const Dual<2> sunk = min(film.penetration * bare.pores, built);
        const auto wet = [&](const Surface_location& from, const float standard) {
            const bool inside = strokes.area.field == 0U || strokes.area(from).value > 0.0F;
            const float loaded = metal::min(laying.load.value, 1.0F) * (load.stated() ? load(from).value : 1.0F);
            return inside ? film.wet() * loaded * (1.0F + metal::length(float2(uneven_hand, M_SQRT1_2_F * strokes.load)) * standard) : 0.0F;
        };
        const bool sagging = runs.hold * runs.rise * runs.length * runs.width * runs.spacing > 0.0F;
        const Dual<2> sagged = sagging ? runs(crack.stock, bare.period, wet, branch(seed, 2U)) : Dual<2>();
        const Dual<2> least = laid * (film.cling * total);
        const Dual<2> whole = smooth_maximum(fill + built - sunk + hand.rise * laid + sagged, least, metal::min(least.value, total - least.value));
        const Dual<2> bound = hand.cover * (metal::isfinite(laying.margin.value) ? shape_coverage(-laying.margin) : Dual<2>(1.0F));

        // --- [LOSS]

        const Layer_remains remains = dry.left(loss, blisters, bare, whole, {.thickness = whole * (1.0F / total)}, torn, min(crack.edge, laying.margin), branch(seed, 4U));
        const Layer_loss& gone = remains.gone;
        const Dual<2> crazed = remains.crazed;
        const Layer_section uncut = Layer_section::remaining(remains.height);
        const Dual<2> slit = metal::isfinite(crack.edge.value) ? saturate(crack.within(crack.opening, metal::sqrt(metal::max(crack.edge.slope_variance(), 0.0F)))) : Dual<2>();
        const Dual<2> gap = (slit + (1.0F - slit) * crack.unseen) * crazed;
        const Layer_section cut = uncut.grooved(gap, cracks.depth > 0.0F && gap.value > 0.0F ? Layer_section::remaining(remains.height - cracks.depth) : Layer_section{});
        const Layer_section section = cut.grooved(1.0F - bound, Layer_section::remaining(sagged - laying.worn));
        const Dual<2> attached = bound * uncut.area;
        const Film_roll rolled = rolled_back(gone, dry.set.motion, crack.bend);

        // --- [FILM]

        const auto soaked = [&]() __attribute__((always_inline)) {
            const Pigment taken = body(sunk * bound).pigment;
            const auto through_the_face = [&] { return saunderson_external(taken.over(bare.entered(bare.bands(), bare.color_ior)), bare.color_ior); };
            return bare.with<&Surface_state::surface>(recolored(bare.surface, bare.color_ior > 1.0F ? through_the_face() : taken.over(bare.bands())));
        };
        const Surface_state ground = sunk.value > 0.0F ? soaked() : bare;
        const auto coated = [&]() __attribute__((always_inline)) {
            const float shaded = metal::saturate(safe_div(bare.site.footprint(), 2.0F * crack.opening.value)) * safe_div(uncut.thickness.value, uncut.thickness.value + crack.opening.value);
            const Surface_state painted = filmed(ground, hand, section, dry.lifted(remains, rolled.share) + wrinkles(crack.stock, whole, branch(seed, 5U)), body, laying.fused);
            const float age = section.area.value > 0.5F && loss.age > 0.0F ? metal::min(loss.age, painted.age) : painted.age;
            const auto around = with<&Surface_surroundings::level>(painted.surroundings, painted.surroundings.level.field() + section.area * total);
            const Surface_state set =
                painted.with<&Surface_state::surroundings, &Surface_state::age, &Surface_state::local_visibility>(around, age, painted.local_visibility * (1.0F - attached.value * gap.value * shaded));
            return top(flakes.over(set, crack.stock, section.area), section.area);
        };
        const Surface_state painted = section.area.value > 0.0F ? coated() : ground;
        const auto seamed = [&]() __attribute__((always_inline)) {
            const Filled seen = dry.shown(crazed * attached);
            const Dual<2> packed = gap * attached * uncut.thickness * (seen.opacity * (1.0F - cracks.pattern.filling.open));
            const auto stained = with<&shading_surface_properties::coat>(painted.surface, painted.surface.coat * float4(seen.kept, 1.0F));
            return mineralized(painted.with<&Surface_state::surface, &Surface_state::pieces>(stained, dry.plates), seen, painted.constituent + uint2(1U, 2U)).raised(packed);
        };

        const Dual<2> filled_pores = bare.pores * (loss.clinging * float(bare.pore_depth.value > 0.0F));
        const Layer_section residue = Layer_section::remaining(loss.clinging * max(hollow, 0.0F)).grooved(filled_pores, {1.0F, bare.pore_depth});
        const Surface_state bared = loss.clinging * residue.area.value > 0.0F ? filmed(ground, hand, {residue.area * bound, residue.thickness}, 0.0F, body, laying.fused) : ground;
        return {
            dry.cracked && attached.value > 0.0F ? seamed() : painted,
            bared.with<&Surface_state::age>(metal::min(bared.age, gone.since)),
            loss.bared(remains.own, whole),
            {rolled.share * bound * safe_div(cut.area, uncut.area), rolled.rise, rolled.years, torn.inside.value <= remains.own.inside.value}
        };
    });
}

// --- [PAINT]

[[gnu::always_inline]] inline auto material_paint::over(const Surface_state& bare, const Film_laying laying, const Layer_loss top, const Dual<2> through) const -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        struct Painted {
            Surface_state sealed MEANING("Ground with every coat so far whole on it");
            Surface_state seen MEANING("What shows where a coat so far let go");
            Dual<2> failed MEANING("Share lost with the whole paint");
            Dual<2> opened MEANING("Share lost in all");
            Film_roll roll MEANING("Broadest strip that rolled back");
            uint back MEANING("Coat it shows the back of");
            uint lowest MEANING("Coat that lies on the ground");
            float depth MEANING("Dry thickness laid so far");
            float base MEANING("Dry thickness below the lifted coats");
        };

        const Steps<field_rows_limit> laid(coats.count);
        const float stack = fold(laid, 0.0F, [&](const uint index, const float depth) { return depth + coats.first[index].film.total(); });
        const Painted all = fold(laid, Painted{bare, bare, through, through, {}, 0U, coats.count, 0.0F, 0.0F}, [&](const uint index, const Painted below) __attribute__((always_inline)) -> Painted {
            const material_coating stated = coats.first[index];
            const auto coat = with<&material_coating::seed>(stated, branch(stated.seed, index));
            const auto coated = [&]() __attribute__((always_inline)) -> Painted {
                const float depth = below.depth + coat.film.total();
                const Layer_loss gone = torn(top, coats.count - 1U - index);
                const Film_laying flowed = index > 0U ? laid_over(below.sealed, coat.film) : laying;
                const Coating_sample own = coat.applied(
                    below.sealed,
                    with<&Film_laying::worn, &Film_laying::load>(flowed, max(laying.worn - (stack - depth), 0.0F), flowed.load * (1.0F - spared)),
                    [&](const Dual<2> thickness) __attribute__((always_inline)) { return coat.pigments.mixture(coat.film.ior, thickness); },
                    [](const Surface_state& painted, const Dual<2>) __attribute__((always_inline)) { return painted; },
                    gone);
                const Dual<2> failed = max(below.failed, gone.share);
                const Dual<2> opened = 1.0F - (1.0F - below.opened) * (1.0F - own.opened) * safe_div(1.0F - failed, 1.0F - below.failed, 1.0F);
                const Dual<2> bared = opened - below.opened;
                const Surface_state seen = bared.value > 0.0F ? covered(below.seen, own.bared, saturate(bared / (opened - through))) : below.seen;
                const uint lowest = metal::min(below.lowest, index);
                const bool whole = own.roll.whole && undercoat >= 1.0F;
                const Painted current{own.sealed, seen, failed, opened, below.roll, below.back, lowest, depth, below.base};
                const auto lifted = [&] { return with<&Painted::roll, &Painted::back, &Painted::base>(current, own.roll, whole ? lowest : index, whole ? 0.0F : below.depth); };
                return own.roll.share.value > below.roll.share.value ? lifted() : current;
            };
            return coat.film.thickness > 0.0F && spared < 1.0F ? coated() : below;
        });
        const Surface_state ground = all.opened.value > through.value ? covered(all.seen, all.sealed, saturate((1.0F - all.opened) / (1.0F - through))) : all.sealed;
        const auto rolled = [&]() __attribute__((always_inline)) {
            const material_coating stated = coats.first[all.back];
            const float open = metal::saturate(safe_div(all.roll.years, metal::max(loss.age, stated.loss.age)));
            const auto coat = with<&material_coating::pigments>(stated, with<&material_pigmentation::chalking>(stated.pigments, stated.pigments.chalking * open));
            const Layer_section strip{1.0F, coat.film.total()};
            const Surface_state shown =
                coat.filmed(all.sealed, {}, strip, all.roll.rise, [&](const Dual<2> thickness) __attribute__((always_inline)) { return coat.pigments.mixture(coat.film.ior, thickness); });
            const float thickness = stack - all.base - laying.worn.value;
            return ground.supporting(shown.surface, all.sealed.surface, all.sealed.coat.value + all.roll.rise.value, thickness, all.roll.share.value);
        };
        return all.roll.share.value > 0.0F ? rolled() : ground;
    });
}

[[gnu::always_inline]] inline auto material_paint::operator()(const Surface_state held) const -> Surface_state {
    return coats.count > 0U ? over(held, laid_over(held, coats.first[0].film), loss.lost(held)) : held;
}

#endif
