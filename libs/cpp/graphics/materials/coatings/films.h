#pragma once

#include "../../shading/pigment.h"
#include "../stage.h"
#include "../structure/fractures.h"
#include "../structure/strands.h"
#include "../weathering/fronts.h"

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
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of a film of full thickness");
    float ior PARAMETER(parameter_unit_one, 1.0F, 2.5F, "Index of refraction of the binder");
    float hunger PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Gloss lost where a thirsty ground drinks the binder of a thin film");
    float chalking PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the binder weather took from the face, which leaves loose pigment");
} material_film;

typedef struct material_strokes {
    packed_float2 pass PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Length and width of one pass of the tool, 0 for a film laid all at once");
    packed_float2 grain PARAMETER(parameter_unit_meter, 0.0001F, 10.0F, "Length of a mark along the pass and its width across it");
    float relief PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height of the marks as the tool leaves them");
    float peaking PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Marks stand up as peaks above 0 and sink as pits below it");
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction of the passes");
    float swing PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Spread of that direction");
    float feather PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance over which a pass thins out at its edges");
    float bead PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height of the ridge pushed out along the edge of a pass");
    float load PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of thickness between passes over the mean");
} material_strokes;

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
    float breakage PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Film wears away along its fronts at 0 and leaves in whole plates at 1");
    float scatter PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance ahead of a front at which weak plates leave and strong ones stay behind it");
    float refuge PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Film outlasts in hollows of its ground above 0 and on crests below it");
    float chipping PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the film that left with the broken places of its ground, 0 for a film laid over them");
    float rolling PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Radius a melted rim draws back into, 0 for a rim that broke dry");
} material_loss;

typedef struct material_coating {
    material_film film;
    material_strokes strokes;
    material_runs runs;
    material_fractures cracks;
    material_blisters blisters;
    material_loss loss;
    uint32_t seed MEANING("Draw of the film");
    STAGE

#ifdef __METAL_VERSION__
    auto over(const Surface_state bare, const Dual<2> leveled) const -> Surface_state;

    template <typename Ground>
    auto over(const Surface_state held, const Ground ground) const -> Surface_state;
#endif
} material_coating;

#ifdef __METAL_VERSION__

#include "../../shading/gradient_noise.h"

struct Laid_film {
    Dual<2> top;
    Dual<2> thickness;
};

struct Rim {
    Dual<2> inside;
    Dual<2> lift;
    float cracked;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MEASURES]

static inline auto softened(const Dual<2> a, const Dual<2> b, const float radius) -> Dual<2> {
    const Dual<2> gap = a - b;
    return (a + b + sqrt(gap * gap + Dual<2>(radius * radius))) * 0.5F;
}

static inline auto widened(const Surface_state held, const float scale) -> Surface_state {
    const auto wider = [&](const Surface_location at) { return Surface_location{at.point, at.dx * scale, at.dy * scale}; };
    return held.with<&Surface_state::site, &Surface_state::stock>(wider(held.site), wider(held.stock));
}

static inline auto leveled_share(const float leveling, const float wavelength) -> float {
    const float ratio = leveling / wavelength;
    return metal::exp(-(ratio * ratio) * (ratio * ratio));
}

static inline auto unit_field(const Surface_location at, const float reach, const float hurst, const uint seed) -> Dual<2> {
    constexpr float corner_deviation = 0.38F;
    const Wander field = wander(at.point, reach, hurst, 1.0F, metal::max(metal::length(at.dx), metal::length(at.dy)), seed);
    const float scale = metal::sqrt(1.0F - metal::exp2(-2.0F * metal::max(hurst, FLT_EPSILON))) / corner_deviation;
    const float3 climb(field.rate[0].x, field.rate[1].x, field.rate[2].x);
    return Dual<2>(field.shift.x, at.differential(climb)) * Dual<2>(scale);
}

// --- [STROKES]

static inline auto marks(const material_strokes tool, const Dual<2> along, const Dual<2> across, const float leveling, const uint seed) -> Dual<2> {
    constexpr uint octaves = 3U;
    constexpr float gain = 0.55F;
    constexpr float3 forward(0.36F, 0.48F, 0.8F);
    constexpr float3 sideways(0.8F, -0.6F, 0.0F);
    const Dual<2> raised = fold(0U, octaves, 1U, Dual<2>(0.0F), [&](const uint octave, const Dual<2> held) {
        const float2 rate = metal::exp2(float(octave)) / float2(tool.grain);
        const float width = metal::max(metal::length(along.slope) * rate.x, metal::length(across.slope) * rate.y);
        const float kept = metal::powr(gain, float(octave)) * leveled_share(leveling * metal::max(rate.x, rate.y), 1.0F);
        const float seen = kept * noise_visibility(width);
        const auto drawn = [&] {
            const float4 noise = gradient_noise_slope(along.value * rate.x * forward + across.value * rate.y * sideways, branch(seed, octave));
            const float2 climb = float2(metal::dot(noise.xyz, forward), metal::dot(noise.xyz, sideways)) * rate;
            return held + Dual<2>(noise.w, climb.x * along.slope + climb.y * across.slope) * Dual<2>(seen);
        };
        return seen > 0.0F ? drawn() : held;
    });
    const float peaked = metal::exp(tool.peaking * raised.value);
    return tool.peaking == 0.0F ? raised * Dual<2>(tool.relief) : raised.mapped(tool.relief * (peaked - 1.0F) / tool.peaking, tool.relief * peaked, tool.relief * tool.peaking * peaked);
}

static inline auto stroked(const material_strokes tool, const material_film film, const Surface_location at, const uint seed) -> Dual<2> {
    const float2 heading = bearing(tool.direction);
    const float2 aside(-heading.y, heading.x);
    const float2 pass(tool.pass);
    const auto passes = [&] {
        struct Laid {
            Dual<2> height;
            Dual<2> weight;
        };
        constexpr float overlap = 0.62F;
        constexpr float precedence = 5.0F;
        const float2 place(metal::dot(at.point.xy, heading) / pass.x, metal::dot(at.point.xy, aside) / pass.y);
        const Laid laid = fold(0U, 6U, 1U, Laid{0.0F, 1.0F}, [&](const uint index, const Laid held) {
            const int lane = int(metal::floor(place.y)) + int(index / 2U) - 1;
            const float shift = unit_draws(int4(lane, 0, 0, 1), seed).x;
            const int step = int(metal::floor(place.x + shift - 0.5F)) + int(index % 2U);
            const int4 key(lane, step, 0, 2);
            const float4 draw = unit_draws(key, seed);
            const float2 center = (float2(float(step) + 0.5F - shift, float(lane) + 0.5F) + 0.25F * float2(0.0F, draw.x - 0.5F)) * pass;
            const float2 forward = bearing(tool.direction + tool.swing * (2.0F * draw.y - 1.0F));
            const float2 middle = center.x * heading + center.y * aside;
            const Dual<2> along = plane_axis(at, forward) - Dual<2>(metal::dot(middle, forward));
            const Dual<2> across = plane_axis(at, float2(-forward.y, forward.x)) - Dual<2>(metal::dot(middle, float2(-forward.y, forward.x)));
            const Dual<2> beside = overlap * pass.y - abs(across);
            const Dual<2> before = (overlap * pass.x - abs(along)) * (pass.y / pass.x);
            const float soft = metal::max(tool.feather, tool.grain.y);
            const auto pressed = [&] {
                const Dual<2> relief = marks(tool, along, across, film.leveling, branch(hashed(key, seed).y, 1U));
                const Dual<2> fray = relief * safe_div(soft, tool.relief);
                const Dual<2> weight = coverage(-(min(beside, before) + fray), soft) * metal::exp(precedence * draw.z);
                const Dual<2> ridge = exp(abs(beside) * (-1.0F / tool.grain.y)) * (tool.bead * leveled_share(film.leveling, 4.0F * tool.grain.y));
                return Laid{held.height + weight * (relief + ridge + film.thickness * tool.load * (2.0F * draw.w - 1.0F)), held.weight + weight};
            };
            return metal::min(beside.value, before.value) > -2.0F * soft ? pressed() : held;
        });
        return laid.height / laid.weight;
    };
    const auto whole = [&] { return marks(tool, plane_axis(at, heading), plane_axis(at, aside), film.leveling, seed); };
    return tool.relief <= 0.0F ? Dual<2>(0.0F) : metal::all(pass > 0.0F) ? passes() : whole();
}

// --- [RUNS]

static inline auto run(const material_runs runs, const Surface_location at, const uint seed) -> Dual<2> {
    const float2 down = bearing(runs.fall);
    const float2 aside(-down.y, down.x);
    const float2 cell(runs.length + 2.0F * runs.width, runs.spacing);
    const float2 place(metal::dot(at.point.xy, down) / cell.x, metal::dot(at.point.xy, aside) / cell.y);
    const Dual<2> lower = plane_axis(at, down);
    const Dual<2> side = plane_axis(at, aside);
    return fold(0U, 6U, 1U, Dual<2>(0.0F), [&](const uint index, const Dual<2> held) {
        const int column = int(metal::floor(place.y)) + int(index / 2U) - 1;
        const float shift = unit_draws(int4(column, 0, 0, 3), seed).x;
        const int row = int(metal::floor(place.x + shift)) - int(index % 2U);
        const float4 draw = unit_draws(int4(column, row, 0, 4), seed);
        const auto drawn = [&] {
            const float size = metal::mix(0.4F, 1.0F, draw.y);
            const float extent = runs.length * draw.z * size;
            const Dual<2> travel = lower - Dual<2>((float(row) - shift) * cell.x + runs.width);
            const Dual<2> beyond = max(travel - extent, 0.0F);
            const Dual<2> behind = max(extent - travel, 0.0F);
            const Dual<2> drop = exp(-behind * Dual<2>(1.0F / (2.0F * runs.width * size)));
            const Dual<2> radius = (0.35F + drop * 0.65F) * Dual<2>(0.5F * runs.width * size);
            const Dual<2> from = side - Dual<2>((float(column) + 0.2F + 0.6F * draw.w) * cell.y);
            const Dual<2> inside = max(1.0F - (from * from + beyond * beyond) / (radius * radius), 0.0F);
            const Dual<2> fed = saturate(travel * Dual<2>(1.0F / metal::max(0.5F * extent, runs.width)));
            return max(held, inside * inside * fed * (0.3F + drop * 0.7F) * Dual<2>(runs.rise * size));
        };
        return draw.x < runs.share ? drawn() : held;
    });
}

// --- [LAYER]

static inline auto mixture(const material_film film) -> Pigment {
    return fold(0U, uint(material_film_colorants), 1U, Pigment{}, [&](const uint index, const Pigment held) { return held + Pigment::from(film.colorants[index], film.ior); });
}

static inline auto filmed(const material_film film, const Pigment layer, const metal_surface_properties bare, const float thickness, const float clear) -> metal_surface_properties {
    const float worn = 1.0F - film.chalking;
    const float starved = film.hunger * metal::exp(-2.0F * thickness / film.thickness);
    const float roughness = 1.0F - (1.0F - film.roughness) * (1.0F - starved) * worn;
    const float3 ground = metal::saturate(metal::mix(bare.base.rgb * bare.base.a, bare.conductor.rgb, bare.conductor.a));
    auto veil = dielectric_surface();
    veil.base = float4(layer.over(Band_spectrum::reflecting(ground)).emerging(metal::mix(1.0F, film.ior, worn)).color(), 1.0F);
    veil.diffuse_roughness = film.chalking;
    veil.specular.a = worn;
    veil.roughness = roughness;
    veil.ior = film.ior;
    const auto seen_through = [&] {
        const float3 passed = layer.absorption.mapped([](const float4 depth) { return metal::exp(-2.0F * depth); }).color();
        auto lacquered = bare;
        lacquered.coat = float4(passed * metal::mix(1.0F, bare.coat.rgb, bare.coat.a), 1.0F);
        lacquered.coat_roughness = roughness;
        lacquered.coat_ior = film.ior;
        lacquered.coat_darkening = worn;
        lacquered.coat_thickness = thickness;
        return phase_mixed(veil, lacquered, clear);
    };
    return clear > 0.0F ? seen_through() : veil;
}

// --- [LOSS]

static inline auto blister(const material_blisters blisters, const Surface_location at, const uint seed) -> Rim {
    const float2 place = at.point.xy / blisters.spacing;
    const float2 whole = metal::floor(place);
    const Dual<2> x = plane_axis(at, float2(1.0F, 0.0F));
    const Dual<2> y = plane_axis(at, float2(0.0F, 1.0F));
    const float ragged = unit_field(at, blisters.radius, 0.5F, branch(seed, 1U)).value;
    return fold(0U, 9U, 1U, Rim{INFINITY, 0.0F, 0.0F}, [&](const uint index, const Rim held) {
        const int4 key(int2(whole) + int2(int(index % 3U), int(index / 3U)) - 1, 0, 0);
        const float4 draw = unit_draws(key, seed);
        const float4 kind = unit_draws(key + int4(0, 0, 1, 0), seed);
        const auto drawn = [&] {
            const float size = metal::powr(kind.x, 1.5F);
            const float radius = blisters.radius * metal::max(size, 0.1F);
            const float2 center = (float2(key.xy) + draw.xy) * blisters.spacing;
            const Dual<2> distance = length(x - center.x, y - center.y);
            const Dual<2> inside = max(1.0F - distance * distance * Dual<2>(1.0F / (radius * radius)), 0.0F);
            const Dual<2> open = distance - Dual<2>(radius * (0.55F + 0.3F * kind.y + 0.1F * ragged));
            return Rim{kind.z < blisters.burst ? min(held.inside, open) : held.inside, max(held.lift, inside * inside * Dual<2>(blisters.rise * size)), 0.0F};
        };
        return draw.z < blisters.share ? drawn() : held;
    });
}

static inline auto plates(const thread material_coating& coat, const Surface_state bare, const Laid_film laid) -> Rim {
    const material_loss loss = coat.loss;

    struct Plate {
        Dual<2> edge;
        float3 center;
        uint identity;
    };

    const bool divided = coat.cracks.divisions > 0U;
    const auto cracked = [&] {
        const thread material_fractures& set = coat.cracks;
        const Fracture_frame frame = framed(set, bare.site);
        const float3 size(set.spacing);
        const Fractured whole{INFINITY, 0.0F, 0.0F, 0.0F, float3(0.0F), 0U, bare.site, 0U};
        const auto found = network(set, frame, whole, [&](const Fracture at, const Fractured held) { return opened(set, frame, at, set.rounding * at.length, held); });
        return Plate{found.state.edge, frame.axes * (found.piece.center * size), found.piece.identity};
    };
    const Plate plate = divided ? cracked() : Plate{INFINITY, bare.site.point, 0U};
    const auto remaining = [&] {
        const float broken = divided ? loss.breakage : 0.0F;
        const auto worn = [&] {
            const Dual<2> hollow = laid.thickness * (1.0F / coat.film.thickness) - 1.0F;
            return hollow * (loss.refuge * loss.fronts.speed) - loss.fronts(bare, loss.dose).depth;
        };
        const auto shed = [&] {
            const auto center = bare.with<&Surface_state::site>(Surface_location{plate.center, bare.site.dx, bare.site.dy});
            return loss.scatter * normal_quantile(unit_draws(int4(as_type<int>(plate.identity), 0, 0, 5), coat.seed).x) - loss.fronts(center, loss.dose).depth.value;
        };
        return (broken < 1.0F ? worn() * (1.0F - broken) : Dual<2>()) + (broken > 0.0F ? shed() * broken : 0.0F);
    };
    const Dual<2> margin = loss.dose > 0.0F ? remaining() : Dual<2>(INFINITY);
    const Dual<2> front = !divided || loss.breakage < 1.0F ? margin : Dual<2>(margin.value > 0.0F ? INFINITY : -INFINITY);
    const Dual<2> inside = min(plate.edge, front);
    const float loose = metal::exp(-metal::max(margin.value, 0.0F) / metal::max(loss.scatter, FLT_MIN));
    const auto curled = [&] { return exp(max(inside, 0.0F) * (-1.0F / coat.cracks.curl_reach)) * (coat.cracks.curl * loose); };
    return {inside, divided && coat.cracks.curl > 0.0F ? curled() : Dual<2>(), margin.value > 0.0F && divided ? coverage(plate.edge).value : 0.0F};
}

static inline auto drawn_back(const Dual<2> inside, const float radius) -> Dual<2> {
    const Dual<2> depth = 1.0F - saturate(inside * Dual<2>(1.0F / radius));
    return sqrt(max(1.0F - depth * depth, 0.0F));
}

// --- [COATING]

inline auto material_coating::over(const Surface_state bare, const Dual<2> leveled) const -> Surface_state {
    const float pixel = metal::max(metal::length(bare.site.dx), metal::length(bare.site.dy));
    const auto swelling = [&] { return unit_field(bare.site, film.reach, 0.8F, branch(seed, 1U)) * film.unevenness; };
    const auto drained = [&] {
        const float thinned = (1.0F - film.cling) * metal::exp(metal::min(bare.edge.value, 0.0F) / film.drainage);
        return bare.edge.mapped(1.0F - thinned, -thinned / film.drainage);
    };
    const float poured = 1.0F + (film.batch > 0.0F ? film.batch * normal_draws(int4(as_type<int>(bare.element), 0, 0, 0), branch(seed, 6U)).x : 0.0F);
    const Dual<2> load = (film.unevenness > 0.0F ? exp(swelling()) : 1.0F) * (film.drainage > 0.0F ? drained() : 1.0F) * metal::max(poured, film.cling);
    const Dual<2> ran = runs.share > 0.0F ? run(runs, bare.site, branch(seed, 2U)) : 0.0F;
    const Dual<2> wet = leveled + load * film.thickness + stroked(strokes, film, bare.site, branch(seed, 3U)) + ran;
    const float least = film.cling * film.cling * film.thickness;
    const Dual<2> top = softened(wet, bare.coat + least, least);
    const Laid_film laid{top, top - bare.coat};
    const material_coating coat = *this;
    const Rim torn = plates(coat, bare, laid);
    const Rim lifted = blisters.share > 0.0F ? blister(blisters, bare.site, branch(seed, 4U)) : Rim{INFINITY, 0.0F, 0.0F};
    const Dual<2> inside = min(torn.inside, lifted.inside);
    const Dual<2> kept = inside.value < INFINITY ? inside.value > -INFINITY ? coverage(-inside) : Dual<2>(0.0F) : 1.0F;
    const float whole = 1.0F - loss.chipping * bare.wear;
    const Dual<2> remaining = kept * whole;
    const Dual<2> rounded = loss.rolling > 0.0F && inside.value < INFINITY ? drawn_back(inside, loss.rolling) : 1.0F;
    const Dual<2> thickness = laid.thickness * rounded;
    const Pigment layer = mixture(film) * thickness.value;
    const float clear = metal::exp(-2.0F * layer.scattering.longer.x);
    const float hidden = metal::exp2(-8.0F);
    const float seen = metal::max(clear - hidden, 0.0F) / (1.0F - hidden);
    const Dual<2> rise = torn.lift + lifted.lift;
    Dual<2> surface = bare.coat + (thickness + rise) * remaining;
    surface.slope_variance = bare.coat.slope_variance * metal::mix(1.0F, leveled_share(film.leveling, 2.0F * pixel), remaining.value);
    const float covered = remaining.value * (1.0F - seen);
    const Dual<2> substance = surface * covered + (bare.height + rise * remaining) * (1.0F - covered);
    const float stain = cracks.divisions > 0U ? cracks.filling.opacity * torn.cracked * whole : 0.0F;
    const auto stained = [&] { return bare.replaced(surfaced(cracks.filling.body), stain, bare.constituent); };
    const Surface_state ground = stain > 0.0F ? stained() : bare;
    const auto coated = [&] { return ground.replaced(filmed(film, layer, bare.surface, thickness.value, seen), remaining, bare.constituent + 1U); };
    return (remaining.value > 0.0F ? coated() : ground).with<&Surface_state::height, &Surface_state::coat>(substance, surface);
}

template <typename Ground>
inline auto material_coating::over(const Surface_state held, const Ground ground) const -> Surface_state {
    const float pixel = metal::max(metal::length(held.site.dx), metal::length(held.site.dy));
    const float scale = metal::max(0.5F * film.leveling / pixel, 1.0F);
    const Surface_state bare = ground(held);
    const auto smoothed = [&] {
        const Dual<2> broad = ground(widened(held, scale)).coat - held.coat;
        return held.coat + Dual<2>(broad.value, broad.slope / scale, broad.curvature * (1.0F / (scale * scale)));
    };
    return film.thickness > 0.0F ? over(bare, scale > 1.0F ? smoothed() : bare.coat) : bare;
}

inline auto material_coating::operator()(const Surface_state held) const -> Surface_state {
    const float pixel = metal::max(metal::length(held.site.dx), metal::length(held.site.dy));
    const float radius = 0.5F * M_1_PI_F * film.leveling / pixel;
    const float fill = 0.5F * radius * radius * (held.coat.curvature[0][0] + held.coat.curvature[1][1]);
    return film.thickness > 0.0F ? over(held, held.coat + film.thickness * metal::tanh(fill / film.thickness)) : held;
}

#endif
