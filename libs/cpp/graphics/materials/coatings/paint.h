#pragma once

#include "graphics/materials/slots.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/application.h"
#include "graphics/materials/structure/detachment.h"
#include "graphics/materials/structure/fractures.h"
#include "graphics/materials/structure/shrinkage.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/composition.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/weathering/fronts.h"
#include "graphics/shading/fields/cellular.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/flakes.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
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

    auto spanned() const -> float { return metal::max(leveling, filling); }

    auto leveled() const -> float { return 1.0F - metal::powr(shrinkage, float(count())); }
#endif
} material_film;

typedef struct SUBJECT(color) material_pigmentation {
    metal_colorant_rows colorants MEANING("Substances dispersed in the film, a clear binder taking the rest");
    metal_dissolved_colorant_rows dyes MEANING("Substances dissolved in that binder, each by its weight, as a dye in shellac or a metal oxide in glass");
    float hunger PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Gloss lost where open pores drink the binder of a thin film");
    float chalking PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the binder weather took from a face under open sky, which leaves loose pigment");
#ifdef __METAL_VERSION__
    auto dispersed(const float ior) const -> Pigment;
    auto dissolved(const float reduction = 0.0F) const -> Pigment;
    auto mixture(const float ior, const Dual<2> thickness) const -> struct Film_mixture;
#endif
} material_pigmentation;

typedef struct SUBJECT(light) material_flakes {
    packed_float3 color REFLECTANCE("Reflectance of a flake facing the light, linear Rec.709");
    packed_float3 edge REFLECTANCE("Reflectance of a flake seen at 82 degrees, linear Rec.709");
    float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light a flake stops, the rest reaching the paint below");
    float size PARAMETER(parameter_unit_meter, 0.000001F, 0.01F, "Width of a flake") USUAL(0.00001F, 0.0003F);
    float cover PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the area flakes hide");
    float tilt PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of a flake's slope from the film") USUAL(0.03F, 0.3F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the face of one flake");
    float shell PARAMETER(parameter_unit_micrometer, 0.0F, 3.0F, "Thickness of the clear shell around a pearl, 0 for bare metal") USUAL(0.05F, 0.7F);
    float shell_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of that thickness between flakes over the mean");
    float shell_ior PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Index of refraction of the shell");
    uint32_t seed SEED("Draw of the flakes");
#ifdef __METAL_VERSION__
    auto over(const Surface_state held, const Surface_location at, const Dual<2> carrier) const -> Surface_state;
#endif
} material_flakes;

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
    auto operator()(const Surface_location at, const Pattern_period period, const Wet wet, const uint seed) const -> Dual<2>;
#endif
} material_runs;

typedef struct SUBJECT(relief) material_wrinkles {
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance between the ridges of a skin that dried over a film still wet, 0 for none") USUAL(0.0003F, 0.006F);
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Mean height of those ridges over the creases between them") USUAL(0.00002F, 0.0005F);
    float onset PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Thickness of dry film past which it wrinkles, 0 where all of it did") USUAL(0.0F, 0.0005F);
#ifdef __METAL_VERSION__
    auto operator()(const Surface_location at, const Dual<2> thickness, const uint seed) const -> Dual<2>;
#endif
} material_wrinkles;

// --- [COATING]

typedef struct SUBJECT(form) material_coating {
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
    auto dried(const Surface_state bare, const struct Film_laying laying) const -> struct Dried_film;

    template <typename Body>
    auto filmed(const Surface_state ground, const Application_sample hand, const struct Film_section section, const Dual<2> lifted, const Body body) const -> Surface_state;

    template <typename Body, typename Top>
    auto applied(const Surface_state bare, const struct Film_laying laying, const Body body, const Top top, const Layer_loss torn = {}) const -> struct Coating_sample;
#endif
} material_coating;

ROWS(material_coating);

typedef struct ROLE(finish, 0.3F) SUBJECT(color) material_paint {
    material_coating_rows coats MEANING("Coats from the ground outward, as primer, color and varnish or one limewash over another, each with its own recipe, tool, age and loss");
    material_detachment loss MEANING("Failure of the whole paint from what it lies on, each coat drawing back from the one beneath");
    float undercoat PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that time each coat under the top one has been open, 0 where the top one alone lets go") USUAL(0.7F, 1.0F);
    uint32_t reserved;
#ifdef __METAL_VERSION__
    auto years(const uint above) const -> float { return above > 0U ? loss.age * metal::powr(undercoat, float(above)) : loss.age; }

    auto torn(const Layer_loss top, const uint above) const -> Layer_loss { return above == 0U || undercoat > 0.0F ? top.before(loss.age - years(above)) : Layer_loss{}; }

    auto over(const Surface_state bare, const struct Film_laying laying, const Layer_loss top, const Dual<2> through = 0.0F) const -> Surface_state;
#endif
    STAGE
} material_paint;

static_assert(sizeof(material_film) == 64U && sizeof(material_pigmentation) == 40U && sizeof(material_runs) == 32U && sizeof(material_wrinkles) == 12U);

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
        return gap.value >= 1.0F                                  ? floor
               : metal::min(area.value, floor.area.value) >= 1.0F ? Film_section{1.0F, mix(thickness, floor.thickness, gap)}
                                                                  : Film_section{kept, lower.value > 0.0F ? mix(thickness, floor.thickness, lower / kept) : thickness};
    }
};

struct Dried_film {
    Application_sample hand MEANING("Passes of the tool that laid it");
    material_fractures split MEANING("Its cracks, brought to its thickness");
    Fractured crack;
    Filled seam MEANING("What lies in that crack and what broke off its lips");
    Surface_pieces plates MEANING("Pieces its cracks left");
    bool cracked;
    Dual<2> bound MEANING("Share of the face it was laid on");
    Dual<2> hollow MEANING("Meters it came to rest above the ground");
    Dual<2> sunk MEANING("Meters of it in the pores of the ground");
    Dual<2> sagged MEANING("Meters a run adds, on past the border of the film too");
    Dual<2> whole MEANING("Meters it stands above the ground before anything left");
};

struct Coating_sample {
    Surface_state sealed MEANING("Ground with the coat on it, whole but for its cracks and the misses of the tool");
    Surface_state bared MEANING("Ground where the coat let go, with what stayed in its pores and hollows");
    Dual<2> opened MEANING("Share of the area where it let go");

    [[gnu::always_inline]] auto shown() const -> Surface_state { return opened.value > 0.0F ? covered(sealed, bared, opened) : sealed; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [GROUND]

static inline auto laid_over(const Surface_state bare, const material_film film) -> Film_laying {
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
}

static inline auto widened(const Surface_state held, const float scale) -> Surface_state {
    const auto expanded = [scale](const Dual<2> field) { return field.pulled_back(metal::float2x2(scale)); };
    const auto& air = held.surroundings;
    const auto around = with<&Surface_surroundings::loose, &Surface_surroundings::water, &Surface_surroundings::worn>(air, expanded(air.loose), expanded(air.water), expanded(air.worn));
    const auto unit = with<&Surface_unit::within>(held.unit, held.unit.within.widened(scale));
    const Surface_state formed = held.with<&Surface_state::height, &Surface_state::coat, &Surface_state::edge, &Surface_state::bed, &Surface_state::gap, &Surface_state::pores>(
        expanded(held.height), expanded(held.coat), expanded(held.edge), expanded(held.bed), expanded(held.gap), expanded(held.pores));
    return formed.with<&Surface_state::surroundings, &Surface_state::site, &Surface_state::stock, &Surface_state::unit>(around, held.site.widened(scale), held.stock.widened(scale), unit);
}

template <typename Ground>
static inline auto laid_over(const Surface_state held, const material_film film, const Surface_state bare, const Ground ground) -> Film_laying {
    const float scale = film.thickness > 0.0F ? safe_div(0.5F * film.spanned(), held.site.footprint()) : 0.0F;
    const auto evened = [&] {
        const Dual<2> level = ground(widened(held, scale)).coat.without_unresolved_variance().pulled_back(metal::float2x2(1.0F / scale));
        return bare.with<&Surface_state::surroundings>(with<&Surface_surroundings::level, &Surface_surroundings::spanned>(bare.surroundings, level, film.spanned()));
    };
    return laid_over(scale > 1.0F ? evened() : bare, film);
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
    const uint own = branch(strokes.seed, seed);
    const auto built = fold(Steps<material_film_coats>(film.count()), Application_sample{.load = 0.0F, .cover = 0.0F}, [&](const uint index, const Application_sample below) {
        const auto turned = with<&material_application::direction, &material_application::seed>(tool, strokes.direction + float(index) * crossing, index > 0U ? branch(own, index) : own);
        const Application_sample coat = turned.laid(at, film.leveling, 0.0F, period, ground);
        return with<&Application_sample::rise, &Application_sample::load, &Application_sample::cover>(
            coat, below.rise * buried + coat.rise * coat.cover, below.load + coat.load * coat.cover, below.cover + (1.0F - below.cover) * coat.cover);
    });
    const Dual<2> share = safe_div(1.0F, built.cover);
    return with<&Application_sample::rise, &Application_sample::load>(built, built.rise * share, built.load * share);
}

// --- [RUNS]

template <typename Wet>
inline auto material_runs::operator()(const Surface_location at, const Pattern_period period, const Wet wet, const uint seed) const -> Dual<2> {
    constexpr uint columns = 1U + uint(0.1F / 0.001F);
    constexpr float halfway = 0.25F;
    constexpr float funnel = 2.8F;
    constexpr float narrowing = 2.0F / funnel;
    constexpr float straying = 0.1F;
    constexpr float bends = math_tau / 12.0F;
    const float2 down = bearing(fall);
    const float2 aside(-down.y, down.x);
    const Repeating_lattice lattice = repeating(metal::float2x2(float2(length + 2.0F * width, 0.0F), float2(0.0F, spacing)), period, fall);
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

// --- [FLAKES]

inline auto material_flakes::over(const Surface_state held, const Surface_location at, const Dual<2> carrier) const -> Surface_state {
    struct Flake {
        Dual<2> plane;
        float gauge = 1.0F;
        float cover;
    };

    const auto apply_flakes = [&] {
        const float seen = frequency_clamp(at.footprint() / size);
        const auto sample_flake = [&] {
            const uint stream = branch(seed, 1U);
            const auto point = (at * float3(1.0F / size)).coordinates();
            const auto domain = Place<3, 2, true>{point, metal::float2x2(1.0F), int3(0), 0U, 0U}.branched(seed);
            const auto cells = Cells<>{{}, 1.0F, 0.0F}(domain);
            const auto face = [&](const float3 from, const uint4 words) {
                const float4 lean = normal_quantile(unit_draws(pcg(words)));
                const float gauge = lognormal(lognormal_deviation(shell_spread), lean.w);
                const Dual<2> plane(-size * metal::dot(from, tilt * lean.xyz), at.differential(tilt * lean.xyz));
                const float covered = float(unit_draws(words).x < cover);
                return Flake{plane * covered, gauge, covered};
            };
            const Flake own = face(cells.first.from, hashed(cells.first.cell, stream));
            const auto add = [&](const Flake mean, const Voronoi_section::Site site, const Dual<2> area) {
                const Flake adjacent = face(site.from, cell_words(site.draw));
                return Flake{mean.plane + area * (adjacent.plane - own.plane), mean.gauge + area.value * (adjacent.gauge - own.gauge), mean.cover + area.value * (adjacent.cover - own.cover)};
            };
            const auto finish = [&](const Flake mean, const Dual<2> scale) {
                const Dual<2> area = squared(scale);
                return Flake{area * mean.plane, metal::mix(1.0F, mean.gauge, area.value), metal::mix(cover, metal::saturate(mean.cover), area.value)};
            };
            return seen > 0.0F ? integrate_cells(cells, stream, own, add, finish) : own;
        };
        const Flake sample = seen > 0.0F || shell * shell_spread > 0.0F ? sample_flake() : Flake{};
        const Dual<2> resolved = carrier * (opacity * seen);
        const float unresolved = opacity * carrier.value * (1.0F - seen) * cover;
        const float shown = resolved.value * sample.cover + unresolved;
        const float thickness = shell * sample.gauge;
        const auto flake = with<&metal_surface_properties::conductor,
            &metal_surface_properties::edge,
            &metal_surface_properties::conductor_weight,
            &metal_surface_properties::roughness,
            &metal_surface_properties::film_weight,
            &metal_surface_properties::film_thickness,
            &metal_surface_properties::film_ior>(
            held.surface, float4(color, 1.0F), edge, 1.0F, roughness, float(shell > 0.0F), thickness, metal::select(held.surface.film_ior, shell_ior, shell > 0.0F));
        const Dual<2> facing = sample.plane * resolved + hidden(sample.plane, resolved.value * (1.0F - resolved.value)) + at.hidden(2.0F * unresolved * tilt * tilt);
        const auto flashing = held.flakes.mixed(shading::Flakes::of(safe_div(unresolved, shown * size * size), roughness), shown);
        return held.replaced(flake, shown, held.constituent + 1U).with<&Surface_state::height, &Surface_state::flakes>(held.height + facing, flashing);
    };
    return cover * opacity * size * carrier.value > 0.0F ? apply_flakes() : held;
}

// --- [DRYING]

[[gnu::always_inline]] inline auto material_coating::dried(const Surface_state bare, const Film_laying laying) const -> Dried_film {
    constexpr float uneven_hand = 0.15F;
    constexpr float thinnest = 0x1p-4F;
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

    const Application_sample hand = worked(crack.stock, bare.period, Application_ground::under(bare));
    const Dual<2> built = poured * hand.load * film.thickness;
    const Dual<2> sunk = min(film.penetration * bare.pores, built);
    const auto wet = [&](const Surface_location from, const float standard) {
        const bool inside = strokes.area.field == 0U || strokes.area(from).value > 0.0F;
        const float loaded = load.stated() ? load(from).value : 1.0F;
        return inside ? film.wet() * loaded * (1.0F + metal::length(float2(uneven_hand, M_SQRT1_2_F * strokes.load)) * standard) : 0.0F;
    };
    const bool sagging = runs.hold * runs.rise * runs.length * runs.width * runs.spacing > 0.0F;
    const Dual<2> sagged = sagging ? runs(crack.stock, bare.period, wet, branch(seed, 2U)) : Dual<2>();
    const Dual<2> least = film.cling * total * min(share, 1.0F);
    return {
        .hand = hand,
        .split = split,
        .crack = crack,
        .seam = cracked ? filled(split, crack, 0.0F) : Filled{.kept = 1.0F, .light = 1.0F},
        .plates = cracked ? parted_by(split, bare.pieces, crack, parting) : bare.pieces,
        .cracked = cracked,
        .bound = hand.cover * (metal::isfinite(laying.margin.value) ? shape_coverage(-laying.margin) : Dual<2>(1.0F)),
        .hollow = hollow,
        .sunk = sunk,
        .sagged = sagged,
        .whole = smooth_maximum(fill + built - sunk + hand.rise + sagged, least, metal::min(least.value, total - least.value))
    };
}

// --- [COAT]

template <typename Body>
[[gnu::always_inline]] inline auto material_coating::filmed(const Surface_state ground, const Application_sample hand, const Film_section section, const Dual<2> lifted, const Body body) const
    -> Surface_state {
    constexpr float hidden = 1.0F / 256.0F;
    const Dual<2> area = section.area;
    const Dual<2> depth = section.thickness;
    const float steep = metric_relief(ground.site, ground.coat).slope_variance();
    const float pixels = 2.0F * ground.site.footprint();
    const float hidden_width = ground.coat.variance > 0.0F ? metal::min(math_tau * metal::sqrt(safe_div(ground.coat.variance, steep)), pixels) : pixels;
    const float response = 1.0F - film.leveled() * (1.0F - leveling_response(film.leveling, hidden_width));
    const float chalked = metal::saturate(pigments.chalking * ground.surroundings.visibility.value * ground.local_visibility);

    const Film_mixture layer = body(depth);
    const Dual<2> clear = saturate((exp(-2.0F * (layer.scattering + layer.upper.scattering.longer.x)) - hidden) / (1.0F - hidden));
    const float dull = 1.0F - pigments.hunger * metal::saturate(2.0F * ground.pores.value) * metal::exp(-2.0F * depth.value / film.total());
    const auto finish = with<&material_film::roughness>(film, 1.0F - (1.0F - film.roughness * (1.0F - hand.closed.value)) * dull);
    const Dual<2> opaque = area * (1.0F - clear);
    const Dual<2> open = 1.0F - area;
    const Dual<2> bed = with<&Dual<2>::slope_covariance>(ground.coat, ground.coat.slope_covariance * metal::mix(1.0F, response * response, area.value));
    const Surface_state coated = ground.with<&Surface_state::surface,
        &Surface_state::height,
        &Surface_state::coat,
        &Surface_state::pores,
        &Surface_state::pore_depth,
        &Surface_state::hardness,
        &Surface_state::oxide,
        &Surface_state::deposit,
        &Surface_state::flakes,
        &Surface_state::constituent>(phase_mixed(ground.surface, shade_film(finish, layer, ground, depth.value, clear.value, chalked, hand.tone), area.value),
        mix(ground.height, bed + depth, opaque) + lifted * area,
        bed + (depth + lifted) * area,
        mix(ground.pores, film.porosity * (1.0F - hand.closed), area),
        mix(ground.pore_depth, depth, area),
        film.hardness > 0.0F ? mix(ground.hardness, film.hardness, area) : ground.hardness,
        ground.oxide * open.value,
        ground.deposit * open.value,
        ground.flakes.thinned(1.0F - opaque.value),
        ground.constituent + uint(area.value > 0.5F));
    const auto grainless = [&] {
        return coated.with<&Surface_state::constituent_edge, &Surface_state::constituent_breadth, &Surface_state::constituent_cleavage, &Surface_state::body_hardness>(
            Dual<2>(-FLT_MAX), INFINITY, Dual<2>(), 0.0F);
    };
    return opaque.value > 0.5F ? grainless() : coated;
}

template <typename Body, typename Top>
[[gnu::always_inline]] inline auto material_coating::applied(const Surface_state bare, const Film_laying laying, const Body body, const Top top, const Layer_loss torn) const -> Coating_sample {
    const Dried_film dry = dried(bare, laying);
    const Fractured& crack = dry.crack;
    const float total = film.total();
    const Layer_loss own =
        loss.lost(bare.with<&Surface_state::stock, &Surface_state::pieces>(crack.stock, dry.plates), {.thickness = dry.whole * (1.0F / total)}).joined(blisters(crack.stock, branch(seed, 4U)));
    const Layer_loss gone = own.joined(torn);
    const Dual<2> crazed = loss.crazed(gone);
    const Dual<2> left = loss.profile(gone, dry.whole, min(crack.edge, laying.margin)) - laying.worn - dry.seam.taken * crazed;
    const Film_section uncut = Film_section::remaining(left);
    const Dual<2> slit = metal::isfinite(crack.edge.value) ? saturate(crack.within(crack.opening, metal::sqrt(metal::max(crack.edge.slope_variance(), 0.0F)))) : Dual<2>();
    const Dual<2> gap = (slit + (1.0F - slit) * crack.unseen) * crazed;
    const Film_section cut = uncut.grooved(gap, cracks.depth > 0.0F && gap.value > 0.0F ? Film_section::remaining(left - cracks.depth) : Film_section{});
    const Film_section section = cut.grooved(1.0F - dry.bound, Film_section::remaining(dry.sagged - laying.worn));
    const Dual<2> attached = dry.bound * uncut.area;

    const auto soaked = [&] { return bare.with<&Surface_state::surface>(recolored(bare.surface, body(dry.sunk * dry.bound).pigment.over(bare.bands()))); };
    const Surface_state ground = dry.sunk.value > 0.0F ? soaked() : bare;
    const auto& motion = dry.split.motion;
    const Dual<2> lifted = gone.lift + max(gone.beside(motion.curl_reach) * motion.curl, crack.lift(motion, crazed)) + wrinkles(crack.stock, dry.whole, branch(seed, 5U));
    const auto coated = [&] {
        const float shaded = metal::saturate(safe_div(bare.site.footprint(), 2.0F * crack.opening.value)) * safe_div(uncut.thickness.value, uncut.thickness.value + crack.opening.value);
        const Surface_state painted = filmed(ground, dry.hand, section, lifted, body);
        const float age = section.area.value > 0.5F && loss.age > 0.0F ? metal::min(loss.age, painted.age) : painted.age;
        const auto around = with<&Surface_surroundings::level>(painted.surroundings, painted.surroundings.level.field() + section.area * total);
        const Surface_state set =
            painted.with<&Surface_state::surroundings, &Surface_state::age, &Surface_state::local_visibility>(around, age, painted.local_visibility * (1.0F - attached.value * gap.value * shaded));
        return top(flakes.over(set, crack.stock, section.area), section.area);
    };
    const Surface_state painted = section.area.value > 0.0F ? coated() : ground;
    const auto seamed = [&] {
        const Dual<2> present = crazed * attached;
        const float3 kept = metal::mix(float3(1.0F), dry.seam.kept, present.value);
        const Dual<2> packed = gap * attached * uncut.thickness * (dry.seam.opacity * (1.0F - cracks.pattern.filling.open));
        const auto seen = with<&Filled::share, &Filled::margin, &Filled::rise, &Filled::kept, &Filled::light, &Filled::worn, &Filled::taken>(dry.seam,
            dry.seam.share * present,
            dry.seam.margin * present,
            dry.seam.rise * present + packed,
            kept,
            metal::mix(1.0F, dry.seam.light, present.value),
            dry.seam.worn * present.value,
            Dual<2>());
        const auto stained = with<&metal_surface_properties::coat>(painted.surface, painted.surface.coat * float4(kept, 1.0F));
        return mineralized(painted.with<&Surface_state::surface, &Surface_state::pieces>(stained, dry.plates), seen, painted.constituent + uint2(1U, 2U));
    };

    const Dual<2> filled_pores = bare.pores * (loss.clinging * float(bare.pore_depth.value > 0.0F));
    const Film_section residue = Film_section::remaining(loss.clinging * max(dry.hollow, 0.0F)).grooved(filled_pores, {1.0F, bare.pore_depth});
    const Surface_state bared = loss.clinging * residue.area.value > 0.0F ? filmed(ground, dry.hand, {residue.area * dry.bound, residue.thickness}, 0.0F, body) : ground;
    return {dry.cracked && attached.value > 0.0F ? seamed() : painted, bared.with<&Surface_state::age>(metal::min(bared.age, gone.since)), loss.bared(own, dry.whole)};
}

// --- [PAINT]

[[gnu::always_inline]] inline auto material_paint::over(const Surface_state bare, const Film_laying laying, const Layer_loss top, const Dual<2> through) const -> Surface_state {
    struct Painted {
        Surface_state sealed MEANING("Ground with every coat so far whole on it");
        Surface_state seen MEANING("What shows where a coat so far let go");
        Dual<2> failed MEANING("Share lost with the whole paint");
        Dual<2> opened MEANING("Share lost in all");
    };

    const Steps<field_rows_limit> laid(coats.count);
    const auto covering = [&](const uint index) { return fold(laid, 0.0F, [&](const uint next, const float held) { return next > index ? held + coats.first[next].film.total() : held; }); };
    const Painted all = fold(laid, Painted{bare, bare, through, through}, [&](const uint index, const Painted below) -> Painted {
        const material_coating stated = coats.first[index];
        const auto coat = with<&material_coating::seed>(stated, branch(stated.seed, index));
        const auto coated = [&]() -> Painted {
            const Layer_loss gone = torn(top, coats.count - 1U - index);
            const Film_laying flowed = index > 0U ? laid_over(below.sealed, coat.film) : laying;
            const Coating_sample own = coat.applied(
                below.sealed,
                with<&Film_laying::worn>(flowed, max(laying.worn - covering(index), 0.0F)),
                [&](const Dual<2> thickness) { return coat.pigments.mixture(coat.film.ior, thickness); },
                [](const Surface_state painted, const Dual<2>) { return painted; },
                gone);
            const Dual<2> failed = max(below.failed, gone.share);
            const Dual<2> opened = 1.0F - (1.0F - below.opened) * (1.0F - own.opened) * safe_div(1.0F - failed, 1.0F - below.failed, 1.0F);
            const Dual<2> bared = opened - below.opened;
            const Surface_state seen = bared.value > 0.0F ? covered(below.seen, own.bared, saturate(bared / (opened - through))) : below.seen;
            return {own.sealed, seen, failed, opened};
        };
        return coat.film.thickness > 0.0F ? coated() : below;
    });
    return all.opened.value > through.value ? covered(all.seen, all.sealed, saturate((1.0F - all.opened) / (1.0F - through))) : all.sealed;
}

inline auto material_paint::operator()(const Surface_state held) const -> Surface_state { return coats.count > 0U ? over(held, laid_over(held, coats.first[0].film), loss.lost(held)) : held; }

#endif
