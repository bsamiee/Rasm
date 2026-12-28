#pragma once

#include "graphics/imaging/camera/aperture.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/scatter.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "sprites.h"
#ifdef __METAL_VERSION__
#include "graphics/effects/effect.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/surfaces/location.h"
#else
#include "graphics/scheduling/plan.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

enum { population_batch = 32, population_most_painted = 2048, metal_population_budget = 4096, metal_cluster_knots = 16 };

typedef struct SUBJECT(pattern) metal_cluster_parameters {
    float core PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Radius of the dense center as a share of the cluster's");
    float falloff PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Exponent of density beyond the core. 0 is even, 1 a globular halo, 2 a Plummer sphere") USUAL(0.0F, 4.0F);
    float flattening PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Largest shortening of one axis");
    float segregation PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Halvings of the core from one level to the next, so bright members sink");
    float knots PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of members held in smaller clusters inside");
    float knot_radius PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Radius of those as a share of the cluster's");
    float edge PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Outer share of the radius over which members thin to none");
    uint32_t knot_count PARAMETER(parameter_unit_one, 0, metal_cluster_knots, "Smaller clusters inside each cluster");
} metal_cluster_parameters;

typedef struct metal_population_parameters {
    metal_scatter_parameters elements;
    metal_scatter_parameters clusters MEANING("Places of the clusters. Size is their radius and gain their count of members");
    metal_cluster_parameters cluster;
} metal_population_parameters;

typedef struct population_element {
    uint32_t draw MEANING("Four uniform draws of 16 bits. The first two follow rank as far as the population ties tint and phase to it")[2];
    uint32_t attitude MEANING("Rotation out of the plane facing the viewer. Three smallest parts of a quaternion over the root of a half in 10 bits each, index of the largest in the top 2");
    packed_float2 site;
    float size MEANING("Radius");
    float gain MEANING("Light or weight");
    float magnitude MEANING("Halvings of the share of elements that rank above this one, over two");
    float share MEANING("Presence from 0 to 1 while it is born, dies or thins out");
    float age MEANING("Share of its life passed");
    float depth MEANING("Level of cells that holds it");
    float scale MEANING("Size of its layer over the nearest one");
    uint32_t key MEANING("Identity that stays while it lives");
} population_element;

typedef struct SUBJECT(motion) population_emission {
    metal_population_parameters population;
    metal_packed_float3x2 within MEANING("Places of the elements to shares of the whole picture, for fields and directions laid by a share of it");
    packed_float2 origin MEANING("Corner of the first tile");
    float tile PARAMETER(parameter_unit_drawing, 0x1p-126F, __FLT_MAX__, "Side of the square whose elements one thread emits. About 8 cells of the finest level keep a thread short");
    float clearance PARAMETER(
        parameter_unit_drawing, 0.0F, __FLT_MAX__, "Least distance between any two elements. The larger one stays, and the pass that parts them takes the share of the other to 0");
    float contact PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of both radii kept apart, 1 for elements that never overlap");
    uint32_t tiles MEANING("Tiles across, and as many down. Threads span them, and in depth each stratum with a last one for clusters");
} population_emission;

#ifndef __METAL_VERSION__
typedef struct effect_population {
    population_emission emission;
    uint32_t capacity MEANING("Most elements the buffer holds. Those beyond it are counted and left out");
    uint32_t reserved;
    const void* _Nullable fields MEANING("Chain of the fields its elements and clusters follow, as field_graph_lower writes it for the population alone. They are read at the place of each element, "
                                         "in the lengths of the population");
} effect_population;

static_assert(sizeof(effect_population) == 608U && alignof(effect_population) == 8U);
#endif

typedef enum __attribute__((enum_extensibility(open))) effect_population_role : uint32_t {
    effect_population_role_starts MEANING("Place of the first element of each thread, and their number after the last one. Hold it to emit again without a new count"),
    effect_population_role_draw MEANING("population_draw of the elements. Its count is known before any is emitted, for a buffer of exact room"),
    effect_population_role_elements MEANING("population_element for each one found, farther layers first. One that stood too close to a larger one has a share of 0"),
    effect_population_role_followed MEANING("First picture the fields read. The others take the roles after it, by their number in the chain")
} effect_population_role;

typedef struct population_draw {
    uint32_t count MEANING("Elements found, whether or not they fit");
    uint32_t capacity MEANING("Elements the buffer holds");
    uint32_t groups MEANING("Groups of population_batch that cover those held, as an indirect dispatch reads them")[3];
} population_draw;

typedef struct SUBJECT(motion) population_relaxation {
    uint32_t seed;
    uint32_t round MEANING("Rounds run so far. The first one draws the sites");
    float reach PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Distance over which sites push each other apart");
    float step PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Farthest a site moves in one round");
} population_relaxation;

typedef struct SUBJECT(light) population_lens {
    metal_iris_parameters iris MEANING("Opening the light of an element spreads over. A circumradius of 0 leaves elements in focus");
    float defocus PARAMETER(parameter_unit_drawing, 0.0F, __FLT_MAX__, "Radius an element gains for each unit its scale departs from the focal one");
    float focus PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Scale of elements in focus, 1 for the nearest layer");
    float spread PARAMETER(parameter_unit_one, 1.0F, __FLT_MAX__, "Distance of the farthest element of a layer over the nearest one");
    float fringe PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Difference in radius between red and blue");
    float clipping PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the opening the barrel hides at the edge of the frame");
    float rim PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Light a bright rim adds");
    float rim_width PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the radius that rim takes") USUAL(0.1F, 0.4F);
} population_lens;

typedef struct SUBJECT(motion) population_wind {
    float strength PARAMETER(parameter_unit_drawing, 0.0F, __FLT_MAX__, "Farthest an eddy carries an element from its place");
    float eddy PARAMETER(parameter_unit_drawing, 0.0F, __FLT_MAX__, "Size of the eddies that carry neighbors together");
    float evolution MEANING("Turns the eddies have taken");
} population_wind;

typedef struct SUBJECT(form) population_style {
    field_noise edge MEANING("Noise that tears the edge, in the lengths of the shape. It stands still, and its origin moves it");
    float band PARAMETER(parameter_unit_drawing, 0.0F, __FLT_MAX__, "Width over which the edge fades, a pixel at least");
    float outline_offset PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Way from the edge to the side of the outline that faces the element, above 0 outward");
    float outline_width PARAMETER(parameter_unit_drawing, 0.0F, __FLT_MAX__, "Width of the outline, 0 for none");
    float roughness PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Farthest the noise carries the edge from its line");
    uint32_t inverted PARAMETER(parameter_unit_one, 0, 1, "1 to cut the elements out of the fill");
} population_style;

typedef struct SUBJECT(form) population_sprite {
    metal_packed_float3x2 frame MEANING("Pixels to places of the field");
    metal_packed_float3x2 within MEANING("Places of the field to shares of the whole picture");
    packed_float2 extent MEANING("Pixels of the target along each axis");
    metal_field_program_parameters program MEANING("Outline of an element, empty for a disc");
    population_style style MEANING("Feather, outline and rough edge of an element, and whether the elements cut holes into the fill");
    population_lens lens;
    population_wind wind;
    float radius PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Radius of that outline in its own units");
    float softness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a disc's radius over which its rim fades");
    float thinness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Thickness over width, the least an element narrows to when edge-on");
    float additivity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "0 covers what is behind, 1 adds light to it");
    float crowding PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Elements of a level a pixel holds before it takes their mean, 0 for never");
    uint32_t colors MEANING("Entries of the color ramp. The entry after them is the outline's");
    uint32_t whole MEANING("Leave out elements the frame would cut");
} population_sprite;

typedef struct SUBJECT(form) effect_population_layer {
    metal_population_parameters population MEANING("Elements over the picture and the clusters more of them gather in, in short sides of it from its middle");
    population_sprite sprite MEANING("How each is drawn. The picture gives the frame, the extent and the places over it");
    float turn PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Turn of the elements, their clusters and the way they move about the middle of the picture. The opening of a lens stays upright")
        USUAL(-3.1415927F, 3.1415927F);
    uint32_t reserved;
} effect_population_layer;

typedef struct effect_population_sprites {
    population_sprite drawn MEANING("How an element is drawn. Its program and its style, with outline, rough edge and holes, belong to effect_population_layer");
    uint32_t capacity SUPPLIED("Most elements the buffer holds");
    effect_sprite_shape shape MEANING("Disc, or a picture or an outline whose half axes are the radius of an element");
    uint16_t picture MEANING("Place in the caller's pictures, for a picture or an outline");
} effect_population_sprites;

typedef enum __attribute__((enum_extensibility(closed))) effect_population_sprites_role : uint32_t {
    effect_population_sprites_role_draw MEANING("effect_population_role_draw of the elements"),
    effect_population_sprites_role_elements MEANING("effect_population_role_elements"),
    effect_population_sprites_role_colors MEANING("Ramp from which each element takes a color by its first draw, straight alpha"),
    effect_population_sprites_role_sprites
    MEANING("An effect_sprite for each element, in their order. One without presence, or cut by the frame where only whole ones show, has neither light nor cover"),
    effect_population_sprites_role_count MEANING("How many there are, for effect_sprites_role_count")
} effect_population_sprites_role;

static_assert(sizeof(effect_population_sprites) == sizeof(population_sprite) + 8U && alignof(effect_population_sprites) == 4U);
static_assert(sizeof(metal_cluster_parameters) == 32U && alignof(metal_cluster_parameters) == 4U);
static_assert(sizeof(metal_population_parameters) == 544U && alignof(metal_population_parameters) == 8U);
static_assert(sizeof(population_element) == 52U && alignof(population_element) == 4U);
static_assert(sizeof(population_emission) == 592U && alignof(population_emission) == 8U);
static_assert(sizeof(population_draw) == 20U && alignof(population_draw) == 4U);
static_assert(sizeof(population_relaxation) == 16U && alignof(population_relaxation) == 4U);
static_assert(sizeof(population_lens) == 64U && alignof(population_lens) == 4U);
static_assert(sizeof(population_style) == sizeof(field_noise) + 20U && alignof(population_style) == 4U);
static_assert(sizeof(population_sprite) == sizeof(population_style) + 168U && alignof(population_sprite) == 4U);
static_assert(sizeof(effect_population_layer) == sizeof(population_sprite) + 552U && alignof(effect_population_layer) == 8U);

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline float metal_cluster_grown(const float core, const float falloff, const float radius) {
    const float extent = __builtin_logf(1.0F + radius * radius / (core * core));
    const float turn = (falloff - 1.0F) * extent;
    return __builtin_fabsf(turn) < __builtin_sqrtf(__FLT_EPSILON__) ? extent : (1.0F - __builtin_expf(-turn)) / (falloff - 1.0F);
}

[[gnu::always_inline]] static inline bool population_sprite_plain(const population_sprite sprite) {
    return sprite.program.count == 0U && sprite.style.outline_width <= 0.0F && __builtin_fabsf(sprite.style.roughness) <= 0.0F && sprite.style.inverted == 0U;
}

MEANING("Farthest an element shows from its place, by its size and the scale of its layer") [[gnu::always_inline]] static inline float population_sprite_reach(
    const population_sprite sprite, const float size, const float scale, const float pixel) {
    const float nearer = __builtin_fabsf(scale - sprite.lens.focus);
    const float farther = __builtin_fabsf(scale / __builtin_fmaxf(sprite.lens.spread, 1.0F) - sprite.lens.focus);
    const float radius = size + sprite.lens.defocus * __builtin_fmaxf(nearer, farther);
    const float opened = (radius * sprite.lens.iris.circumradius + 0.5F * __builtin_fmaxf(pixel, radius * sprite.softness)) / __builtin_fminf(1.0F, sprite.lens.iris.squeeze);
    const float outer = sprite.style.inverted != 0U ? -sprite.style.outline_offset : sprite.style.outline_offset + sprite.style.outline_width;
    const float rim = __builtin_fmaxf(outer, 0.0F) + __builtin_fabsf(sprite.style.roughness) + 0.5F * sprite.style.band;
    return pixel + sprite.wind.strength + (sprite.lens.iris.circumradius > 0.0F ? opened : size + (population_sprite_plain(sprite) ? 0.0F : rim));
}

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Population_view {
    float2 at;
    float area = 0.0F;
    float crowding = 0.0F;
    float finest = 0.0F;
    int stratum MEANING("Level and layer walked alone, the clusters one past the last. Below 0 for all") = -1;
};

struct Population {
private:
    struct Cluster {
        float2 center;
        metal::float2x2 axes;
        float core;
        float bend;
        float edge;
        float members;
        float presence;
        float scale;
        uint key;

        static auto of(const metal_cluster_parameters shape, const Scatter_element parent, const float scale) -> Cluster {
            const metal::float2x2 turn = rotation(M_PI_F * parent.draw.w);
            const metal::float2x2 axes(turn[0] * parent.size, turn[1] * (parent.size * (1.0F - shape.flattening * parent.draw.z)));
            const Cluster whole{parent.site, axes, metal::max(shape.core, metal::sqrt(FLT_EPSILON)), shape.falloff - 1.0F, shape.edge, parent.gain, parent.share, scale, parent.key};
            return with<&Cluster::members>(whole, whole.members / whole.kept());
        }

        auto held(const metal_cluster_parameters shape, const uint knots, const uint index) const -> Cluster {
            const uint3 drawn = pcg(uint3(key, index - 1U, 0U));
            const auto knot = [&] {
                return with<&Cluster::center, &Cluster::axes, &Cluster::members, &Cluster::key>(
                    *this, (*this)(Sample_point{unit_draws(drawn.xy)}.disc()), axes * shape.knot_radius, members * shape.knots / float(shape.knot_count), drawn.z);
            };
            return index > 0U ? knot() : with<&Cluster::members>(*this, members * (knots > 0U ? 1.0F - shape.knots : 1.0F));
        }

        auto slimmest() const -> float { return metal::length(axes[1]); }

        auto grown(const float radius) const -> float { return metal_cluster_grown(core, bend + 1.0F, radius); }

        auto enclosed(const float radius) const -> float { return metal::sqrt(metal::saturate(grown(radius) / grown(1.0F))); }

        auto stretch(const float radius) const -> float { return radius > core * metal::sqrt(FLT_EPSILON) ? enclosed(radius) / radius : 1.0F / (core * metal::sqrt(grown(1.0F))); }

        auto radius(const float inside) const -> float { return core * metal::sqrt(metal::max(inverse_box_cox(inside * inside * grown(1.0F), -bend) - 1.0F, 0.0F)); }

        auto thinning(const float radius) const -> float { return radius < 1.0F ? metal::smoothstep(0.0F, metal::max(edge, FLT_MIN), 1.0F - radius) : 0.0F; }

        auto density(const float2 at) const -> float {
            const float radius = metal::length(local(at));
            return thinning(radius) * metal::powr(1.0F + radius * radius / (core * core), -bend - 1.0F) / (M_PI_F * core * core * grown(1.0F) * metal::determinant(axes));
        }

        auto kept() const -> float {
            return edge > 0.0F ? tail_mean(float2(0.0F, 1.0F), [&](const float outer) { return thinning(radius(metal::sqrt(1.0F - outer))); }) : 1.0F;
        }

        auto share(const float2 even) const -> float { return core == 0.0F ? 1.0F : metal::length_squared(even) < 1.0F ? thinning(radius(metal::length(even))) : 0.0F; }

        auto local(const float2 at) const -> float2 {
            const float2 offset = at - center;
            return float2(metal::dot(offset, axes[0]) / metal::length_squared(axes[0]), metal::dot(offset, axes[1]) / metal::length_squared(axes[1]));
        }

        auto operator()(const float2 even) const -> float2 {
            const auto warped = [&] {
                const float inside = metal::length(even);
                return center + axes * (even * safe_div(radius(inside), inside));
            };
            return core == 0.0F ? even : warped();
        }

        [[gnu::always_inline]] auto lattice(const Scatter drawn, const uint level) const -> Scatter_lattice {
            const float strata = (1.0F - metal::exp2(-2.0F * float(drawn.settings.levels))) / (1.0F - metal::exp2(-2.0F));
            const float cell = metal::sqrt(M_PI_F * drawn.settings.density * strata / members) * metal::exp2(float(level));
            const float2 shift = unit_draws(key, level, 1U).xy;
            return Scatter_lattice{-shift * cell, int2(0), cell, float(level), presence, int(level), scale, scale * drawn.margin(), cell * slimmest() / stretch(0.0F)};
        }

        auto window(const Scatter_lattice lattice, const float2 at, const float jitter, const float reach) const -> Scatter::Band {
            const float2 place = local(at);
            const float radius = metal::length(place);
            const float near = (reach + lattice.margin) / slimmest();
            const float width = metal::min(near * stretch(metal::max(radius - near, 0.5F * near)), enclosed(radius) + enclosed(radius + near));
            const float2 even = place * stretch(radius);
            const Scatter_lattice still = with<&Scatter_lattice::margin, &Scatter_lattice::share>(lattice, 0.0F, radius > 1.0F + near ? 0.0F : lattice.share);
            return with<&Scatter::Band::lattice>(Scatter::window(still, even, metal::max(-width, -1.0F - even), metal::min(width, 1.0F - even), jitter), lattice);
        }
    };

    struct Cursor {
        Scatter::Band band;
        Scatter::Band parents;
        Cluster place;
        Cluster whole;
        float unseen;
        uint stratum;
        uint last;
        uint parent;
        uint member;
        uint wanted;
        uint count;

        auto pending() const -> bool { return member < wanted || parent < parents.count || stratum < last; }
    };

    template <typename Mean>
    struct Levels {
        static constexpr constant uint count = 2U * metal_scatter_levels + 1U;
        metal::array<float2, count> bounds;
        metal::array<Mean, count> means;
    };

    struct Still {
        auto operator()(const Scatter_lattice) const -> float2 { return float2(0.0F); }
    };

    struct Resolved {
        auto operator()(const Scatter_lattice) const -> bool { return false; }

        template <typename T, typename Mean>
        auto operator()(const T held, const float, const Scatter_lattice, const Mean) const -> T {
            return held;
        }
    };

public:
    metal_population_parameters settings;

    template <uint Most = metal_population_budget,
        typename T,
        typename Reach,
        typename Read,
        typename Read_cluster,
        typename Paint,
        typename Mean = Resolved,
        typename Average = Resolved,
        typename Sweep = Still>
    [[gnu::always_inline]] auto fold(const Population_view view,
        const Reach reach,
        const Read read,
        const Read_cluster read_cluster,
        const T initial,
        const Paint paint,
        const Mean mean = {},
        const Average averaged = {},
        const Sweep sweep = {}) const -> T {
        const metal_cluster_parameters shape = settings.cluster;
        const Scatter field(settings.elements);
        const Scatter centers(settings.clusters);
        const uint levels = field.levels();
        const uint strata = field.strata();
        const uint knots = Steps<metal_cluster_knots>(shape.knots > 0.0F ? shape.knot_count : 0U).count;
        const float rim = knots > 0U ? 1.0F + shape.knot_radius : 1.0F;
        const float dense = field.present(read(field.settings, view.at).density);
        const uint groups = strata > 0U ? centers.strata() : 0U;
        const float phase = field.phase();
        const uint flying = uint(phase > 0.0F);
        const uint own = levels + flying;
        const auto kept = [&] {
            const float farthest = field.recession(field.layers() - 1);
            const bool shared = metal::all(metal::abs(float4(field.settings.ranks).xy) < 1.0F);
            Levels<decltype(mean(Scatter_lattice{}))> found{};
            each(Steps<decltype(found)::count>(own + (groups > 0U && phase > 0.0F ? levels : 0U)), [&](const uint index) {
                const Scatter_lattice level{.depth = index < own ? float(index) - float(flying) + phase : float(index - own)};
                const float cell = field.settings.spacing * metal::fast::exp2(level.depth) * farthest;
                const bool clustered = groups > 0U && (phase == 0.0F || index >= own);
                const bool crowded = view.crowding > 0.0F && (clustered || dense / (cell * cell) * view.area > view.crowding);
                found.bounds[index] = shared && index > 0U ? found.bounds[0] : field.most(level);
                found.means[index] = crowded ? mean(level) : decltype(mean(level))();
            });
            return found;
        }();
        const auto level_at = [&](const Scatter_lattice lattice, const bool gathered) {
            return gathered ? uint(lattice.depth) + (phase > 0.0F ? own : 0U) : uint(metal::rint(lattice.depth - phase + float(flying)));
        };
        const auto spread_at = [&](const Scatter_lattice lattice, const bool gathered) {
            const float2 most = kept.bounds[level_at(lattice, gathered)] * float2(lattice.scale, 1.0F);
            return reach(metal::max(most.x, view.finest), most.y, lattice);
        };
        const auto widened = [&](const uint level) {
            const Scatter_lattice open = field.lattice(int(level));
            const Scatter_lattice pitched = with<&Scatter_lattice::pitch>(open, open.pitch > 0.0F ? open.pitch : settings.clusters.spacing);
            return spread_at(pitched, false) + metal::length(sweep(pitched));
        };
        const float margin = groups > 0U ? field.margin() + metal::max(widened(0U), widened(levels - 1U)) : 0.0F;
        const auto opened = [&](const Cursor held, const Scatter_lattice whole, const float count, const Cluster place, const auto window) __attribute__((always_inline)) {
            const float share = view.crowding > 0.0F ? metal::saturate(2.0F - count * view.area / view.crowding) : 1.0F;
            const Scatter::Band band = window(with<&Scatter_lattice::share>(whole, whole.share * share));
            const float unseen = count * (1.0F - share) * whole.share;
            return with<&Cursor::band, &Cursor::place, &Cursor::unseen, &Cursor::count>(held, band, place, unseen, band.count + uint(unseen > 0.0F));
        };
        const auto spread = [&](const Cursor held) __attribute__((always_inline)) {
            const Scatter_lattice lattice = field.lattice(field.start() + int(held.stratum));
            const float reached = spread_at(lattice, false);
            const float2 swept = sweep(lattice);
            const auto window = [&](const Scatter_lattice lit) {
                return Scatter::window(lit, view.at, metal::min(swept, 0.0F) - reached, metal::max(swept, 0.0F) + reached, field.jitter, safe_normalize(swept), reached);
            };
            return opened(with<&Cursor::stratum>(held, held.stratum + 1U), lattice, dense / (lattice.cell * lattice.cell), Cluster{}, window);
        };
        const auto gathered = [&](const Cursor held) __attribute__((always_inline)) {
            const uint level = held.member % levels;
            const uint index = held.member / levels;
            const Cluster part = held.whole.held(shape, knots, index);
            const auto entered = [&]() __attribute__((always_inline)) {
                const Cluster inner = with<&Cluster::core>(part, metal::max(part.core * metal::exp2(-shape.segregation * float(level)), metal::sqrt(FLT_MIN)));
                const Scatter_lattice lattice = inner.lattice(field, level);
                const float count = inner.density(view.at) * M_PI_F * dense / (lattice.cell * lattice.cell);
                const float reached = spread_at(lattice, true) + metal::length(sweep(lattice));
                return opened(with<&Cursor::member>(held, held.member + 1U), lattice, count, inner, [&](const Scatter_lattice lit) { return inner.window(lit, view.at, field.jitter, reached); });
            };
            const bool near = part.members > 0.0F && part.slimmest() > 0.0F && metal::distance(view.at, part.center) < metal::length(part.axes[0]) + margin;
            return near ? entered() : with<&Cursor::member, &Cursor::count>(held, (index + 1U) * levels, 0U);
        };
        const auto centered = [&](const Cursor held) __attribute__((always_inline)) {
            const Scatter_element parent = centers.element(held.parents.lattice, held.parents.cell(held.parent), 0.0F, read_cluster);
            const bool near = parent.share > 0.0F && parent.gain > 0.0F && metal::distance(view.at, parent.site) < rim * parent.size + margin;
            const Cluster whole = near ? Cluster::of(shape, parent, held.parents.lattice.scale) : Cluster{};
            return with<&Cursor::whole, &Cursor::parent, &Cursor::member, &Cursor::wanted, &Cursor::count>(held, whole, held.parent + 1U, 0U, near ? levels * (1U + knots) : 0U, 0U);
        };
        const auto parented = [&](const Cursor held) __attribute__((always_inline)) {
            const Scatter_lattice lattice = centers.lattice(centers.start() + int(held.stratum - strata));
            const Scatter::Band parents = centers.window(lattice, view.at, [&](const float radius, const float, const Scatter_lattice) { return rim * radius + margin; }, 0.0F);
            return with<&Cursor::parents, &Cursor::parent, &Cursor::stratum, &Cursor::count>(held, parents, 0U, held.stratum + 1U, 0U);
        };
        const auto next = [&](const Cursor held) __attribute__((always_inline)) {
            return held.member < held.wanted ? gathered(held) : held.parent < held.parents.count ? centered(held) : held.stratum < strata ? spread(held) : parented(held);
        };
        const auto step = [&](const Cursor held, const uint index, const T state) __attribute__((always_inline)) {
            const auto visited = [&]() __attribute__((always_inline)) {
                const Scatter drawn = held.place.core == 0.0F ? field : with<&Scatter::field>(field, held.place.key);
                return drawn.visited(held.band, index, view.at, view.finest, read, state, paint, held.place);
            };
            return index < held.band.count ? visited() : averaged(state, held.unseen, held.band.lattice, kept.means[level_at(held.band.lattice, held.place.core > 0.0F)]);
        };
        const bool every = view.stratum < 0;
        const uint first = every ? 0U : uint(view.stratum);
        const uint last = every || first == strata ? strata + groups : first < strata ? first + 1U : first;
        return fold_sources(Steps<Most>(), Cursor{{}, {}, {}, {}, 0.0F, first, last, 0U, 0U, 0U, 0U}, initial, next, step);
    }

    template <typename Read, typename Read_cluster>
    [[gnu::always_inline]] auto crowds(const Scatter_element element, const float clearance, const float contact, const Read read, const Read_cluster read_cluster) const -> bool {
        const auto apart = [&](const float size) { return clearance + contact * (size + element.size); };
        const auto beaten = [&](const bool held, const Scatter_element other, const float2 offset, const Scatter_lattice) {
            const bool stronger = other.size > element.size || (other.size == element.size && other.key > element.key);
            return held || (stronger && metal::length(offset) < apart(other.size));
        };
        return (clearance > 0.0F || contact > 0.0F)
               && fold(Population_view{element.site}, [&](const float size, const float, const Scatter_lattice) { return apart(size); }, read, read_cluster, false, beaten);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto pixel_length(const metal_packed_float3x2 frame) -> float { return metal::sqrt(metal::abs(metal::determinant(metal::float2x2(float2(frame.rows[0]), float2(frame.rows[1]))))); }

static inline auto packed_turn(const float4 turn) -> uint {
    const float4 size = metal::abs(turn);
    const uint widest = size.w >= metal::max3(size.x, size.y, size.z) ? 3U : size.x >= metal::max(size.y, size.z) ? 0U : size.y >= size.z ? 1U : 2U;
    const float3 rest(turn[widest == 0U ? 1U : 0U], turn[widest < 2U ? 2U : 1U], turn[widest == 3U ? 2U : 3U]);
    return (metal::pack_float_to_snorm10a2(float4(rest * metal::copysign(M_SQRT2_F, turn[widest]), 0.0F)) & 0x3FFFFFFFU) | (widest << 30U);
}

static inline auto unpacked_turn(const uint bits) -> float4 {
    const float3 rest = M_SQRT1_2_F * metal::unpack_snorm10a2_to_float(bits & 0x3FFFFFFFU).xyz;
    const float largest = metal::sqrt(metal::saturate(1.0F - metal::length_squared(rest)));
    const uint widest = bits >> 30U;
    return widest == 0U ? float4(largest, rest) : widest == 1U ? float4(rest.x, largest, rest.yz) : widest == 2U ? float4(rest.xy, largest, rest.z) : float4(rest, largest);
}

static inline auto stored(const Scatter_element element, const float4 attitude, const Scatter_lattice lattice) -> population_element {
    return {
        {metal::pack_float_to_unorm2x16(element.draw.xy), metal::pack_float_to_unorm2x16(element.draw.zw)},
        packed_turn(attitude),
        element.site,
        element.size,
        element.gain,
        element.magnitude,
        element.share,
        element.age,
        lattice.depth,
        lattice.scale,
        element.key
    };
}

static inline auto scattered(const population_element element) -> Scatter_element {
    return {
        float4(metal::unpack_unorm2x16_to_float(element.draw[0]), metal::unpack_unorm2x16_to_float(element.draw[1])),
        float2(element.site),
        element.size,
        element.gain,
        element.magnitude,
        element.share,
        element.age,
        element.key
    };
}

// --- [SPRITES]

struct Stamp {
    Scatter_element element;
    float4 attitude;
    float2 offset;
    float scale;
};

struct Stamped_shape {
    population_style style;
    Shape_sample<float> field;
    float2 local;
    uint key;
    float pixel;
    float kept;

    auto seen() const -> Shape_sample<float> { return style.inverted != 0U ? shape_inverted(field) : field; }

    MEANING("Shares its fill and its outline cover, grown by a length") auto covering(const float growth) const -> float2 {
        const auto coverage = [&](const float offset) { return shape_coverage(seen(), offset + growth, style.band); };
        const float fill = coverage(0.0F);
        const float inner = style.outline_offset == 0.0F ? fill : coverage(style.outline_offset);
        return kept * float2(fill, style.outline_width > 0.0F ? coverage(style.outline_offset + style.outline_width) - inner : 0.0F);
    }

    MEANING("Whether noise can carry an edge over the place") auto torn() const -> bool {
        const float margin = metal::abs(style.roughness) + 0.5F * style.band;
        const float distance = seen().distance;
        return style.roughness != 0.0F && distance >= metal::min(style.outline_offset, 0.0F) - margin && distance <= metal::max(style.outline_offset + style.outline_width, 0.0F) + margin;
    }

    auto smooth() const -> float2 { return covering(0.0F); }

    auto rough() const -> float2 {
        const auto carried = [&] {
            const Field_site place(Surface_location{float3(local, 0.0F), float3(pixel, 0.0F, 0.0F), float3(0.0F, pixel, 0.0F)});
            return style.roughness * (1.0F - 2.0F * metal::saturate(with<&field_noise::seed>(style.edge, branch(style.edge.seed, key)).share(place).value));
        };
        return covering(torn() ? carried() : 0.0F);
    }
};

static inline auto shape_paint(const float2 cover, const float4 fill, const float4 ink) -> float4 { return source_over(premultiply(fill, cover.x), premultiply(ink, cover.y)); }

struct Sprite {
    population_sprite drawn;
    const device uchar* outline;
    float pixel;
    metal::float2x2 turn MEANING("From the axes of the field to those of the picture") = metal::float2x2(1.0F);

    auto lensed() const -> bool { return drawn.lens.iris.circumradius > 0.0F; }

    auto plain() const -> bool { return population_sprite_plain(drawn); }

    auto reach(const float size, const float scale) const -> float { return population_sprite_reach(drawn, size, scale, pixel); }

    auto swayed(const float2 site) const -> float2 {
        const auto carried = [&] {
            const float3 place(site / drawn.wind.eddy, drawn.wind.evolution);
            const uint field = drawn.style.edge.seed;
            return drawn.wind.strength * metal::clamp(float2(perlin_noise(place, branch(field, 0U)), perlin_noise(place, branch(field, 1U))), -M_SQRT1_2_F, M_SQRT1_2_F);
        };
        return drawn.wind.strength > 0.0F && drawn.wind.eddy > 0.0F ? carried() : float2(0.0F);
    }

    auto carried(const Stamp placed) const -> Stamp { return with<&Stamp::offset>(placed, placed.offset - swayed(placed.element.site)); }

    [[gnu::always_inline]] auto filled(const Scatter elements) const -> float {
        return lensed() ? 1.0F : metal::max(elements.facing(), drawn.thinness) * (plain() ? soft_disc_share(drawn.softness) : 1.0F);
    }

    auto framed(const Scatter_element element, const float limit) const -> bool {
        const metal::float3x2 within = transform(drawn.within);
        return drawn.whole == 0U || metal::all(metal::abs(within * float3(element.site, 1.0F) - 0.5F) + limit * metal::sqrt(within[0] * within[0] + within[1] * within[1]) <= 0.5F);
    }

    auto outer_size(const Scatter_element element) const -> float { return metal::max(element.size, pixel); }

    auto disc(const float2 local, const float size) const -> Shape_sample<float> { return {metal::length(local) - size, INFINITY}; }

    [[gnu::always_inline]] auto shaped(const Stamp stamped, const Shape_sample<float> field, const float steepness) const -> Stamped_shape {
        const float size = outer_size(stamped.element);
        const float scale = drawn.program.count == 0U ? 1.0F : size / drawn.radius;
        const float kept = stamped.element.size / size;
        return {
            with<&population_style::band>(drawn.style, metal::max(drawn.style.band, pixel) * steepness),
            field.scaled(scale),
            Facing(stamped.attitude, drawn.thinness).local(stamped.offset),
            stamped.element.key,
            pixel,
            kept * kept
        };
    }

    auto rounded(const Stamp stamped) const -> float2 {
        const Facing facing(stamped.attitude, drawn.thinness);
        const float2 axis = facing.upright() ? float2(1.0F, 0.0F) : facing.lean;
        const float2 along(metal::dot(stamped.offset, axis) / facing.squeeze, metal::dot(stamped.offset, float2(-axis.y, axis.x)));
        return float2(soft_disc_coverage(stamped.element.size, along, drawn.softness, float2(pixel / facing.squeeze, pixel)), 0.0F);
    }

    auto outlined(const Stamp stamped) const -> float2 {
        const Facing facing(stamped.attitude, drawn.thinness);
        const float size = outer_size(stamped.element);
        const float scale = size / drawn.radius;
        const auto sampled = [&](const float2 place) {
            const float2 local = facing.local(place);
            return drawn.program.count == 0U ? disc(local, size) : Shape_program{outline, drawn.program}(local.x / scale, local.y / scale);
        };
        const float unit = drawn.program.count == 0U ? 1.0F : scale;
        return shaped(stamped, sampled(stamped.offset), facing.steepness([&](const float2 place) { return unit * sampled(place).distance; }, stamped.offset, pixel)).rough();
    }

    auto spread(const Scatter_element element, const float2 offset, const float scale) const -> float4 {
        const float nearer = metal::powr(metal::max(drawn.lens.spread, 1.0F), -element.draw.y);
        const float core = element.size * nearer;
        const float radius = core + drawn.lens.defocus * metal::abs(scale * nearer - drawn.lens.focus);
        const float2 oblique = drawn.lens.clipping * radius * (2.0F * (transform(drawn.within) * float3(element.site, 1.0F)) - 1.0F);
        const float2 seen = turn * offset;
        const auto outlines = iris_outline(drawn.lens.iris);
        const auto weights = iris_weights(drawn.lens.iris, drawn.lens.fringe);
        const auto opening = [&](const float size) {
            const float ramp = metal::max(size * drawn.softness, pixel);
            const float4 front = weights(outlines(seen), size, ramp);
            return drawn.lens.clipping > 0.0F ? metal::min(front, weights(outlines(seen - oblique), size, ramp)) : front;
        };
        const float4 disc = opening(radius);
        const float4 bright = drawn.lens.rim > 0.0F ? disc + drawn.lens.rim * metal::max(disc - opening(radius * (1.0F - drawn.lens.rim_width)), 0.0F) : disc;
        return float4(bright.rgb, disc.a) * safe_div(core * core, radius * radius);
    }

    auto laid(const float4 held, const float4 front) const -> float4 { return drawn.style.inverted == 0U ? source_over(held, front) : metal::max(held, front); }

    auto stamped(const Scatter_element element, const float2 cover, const float4 fill, const float4 ink) const -> float4 {
        const float4 over = shape_paint(metal::saturate(cover), fill, ink) * element.share;
        const float4 lit(over.rgb * element.gain, over.a * (1.0F - drawn.additivity));
        return drawn.style.inverted == 0U ? lit : float4(1.0F - cover.x, cover.y, 0.0F, 0.0F) * metal::saturate(element.gain * element.share);
    }

    auto blurred(const Stamp stamp, const float4 fill) const -> float4 {
        const float4 light = spread(stamp.element, stamp.offset, stamp.scale) * (stamp.element.share * fill.a);
        return float4(light.rgb * fill.rgb * stamp.element.gain, metal::saturate(light.a) * (1.0F - drawn.additivity));
    }

    auto simple() const -> bool { return lensed() || plain(); }

    auto simply(const Stamp stamp, const float4 fill, const float4 ink) const -> float4 { return lensed() ? blurred(stamp, fill) : stamped(stamp.element, rounded(stamp), fill, ink); }

    [[gnu::always_inline]] auto painted(const float4 held, const Stamp stamp, const float4 fill, const float4 ink) const -> float4 {
        return laid(held, simple() ? simply(stamp, fill, ink) : stamped(stamp.element, outlined(stamp), fill, ink));
    }
};

struct Stamps {
    enum : uint { most = 24U, most_steps = 4096U, most_rough = 2U, taps = 5U };

    metal::array<Stamp, most> latest;
    uint found = 0U;

    auto add(const Stamp stamp) -> void {
        latest[found % most] = stamp;
        ++found;
    }

    auto count() const -> uint { return metal::min(found, uint(most)); }

    auto place(const uint rank) const -> uint { return (metal::subsat(found, uint(most)) + rank) % most; }

    template <typename Tint>
    [[gnu::always_inline]] auto painted(const float4 under, const thread Sprite& sprite, const Tint tint, const float4 ink) const -> float4 {
        struct Walk {
            const device uchar* record;
            Shape_stack<> stack = {};
        };

        struct Tap {
            float2 local;
            float size;
            uint place;
            uint tap;
            uint count;
        };

        const uint steps = metal::max(sprite.drawn.program.count, 1U);
        const bool programmed = sprite.drawn.program.count > 0U;
        metal::array<Shape_sample<float>, most> fields;
        metal::array<float2, most> slopes;
        metal::array<float2, most> covers;
        metal::array<float2, most> offsets;
        each(Steps<most>(count()), [&](const uint rank) {
            const uint at = place(rank);
            offsets[at] = sprite.carried(latest[at]).offset;
            slopes[at] = float2(0.0F);
        });
        const auto opened = [&](const uint group) {
            constexpr metal::array<float2, taps> beside{{float2(0.0F), float2(0.5F, 0.0F), float2(-0.5F, 0.0F), float2(0.0F, 0.5F), float2(0.0F, -0.5F)}};
            const uint at = place(count() - 1U - group / taps);
            const uint tap = group % taps;
            const Facing facing(latest[at].attitude, sprite.drawn.thinness);
            const float size = sprite.outer_size(latest[at].element);
            const float2 local = facing.local(offsets[at] + sprite.pixel * beside[tap]);
            return Tap{programmed ? local * sprite.drawn.radius / size : local, size, at, tap, tap == 0U || !facing.upright() ? steps : 0U};
        };
        fold_groups(Steps<most_steps>(), count() * taps, Walk{sprite.outline}, opened, [&](const Tap tap, const uint step, const Walk held) __attribute__((always_inline)) {
            const Walk begun = step == 0U ? Walk{sprite.outline} : held;
            const auto stepped = [&]() __attribute__((always_inline)) -> Walk {
                return {next_record(begun.record), begun.stack.after(parameters_of<metal_field_instruction_parameters>(begun.record), tap.local.x, tap.local.y)};
            };
            const Walk walk = programmed ? stepped() : begun;
            const auto closed = [&]() __attribute__((always_inline)) {
                const Shape_sample<float> field = programmed ? walk.stack.samples[0] : sprite.disc(tap.local, tap.size);
                const float side = (tap.tap & 1U) != 0U ? field.distance : -field.distance;
                const float2 slope = tap.tap < 3U ? float2(side, 0.0F) : float2(0.0F, side);
                fields[tap.place] = tap.tap == 0U ? field : fields[tap.place];
                slopes[tap.place] += tap.tap == 0U ? float2(0.0F) : (programmed ? tap.size / sprite.drawn.radius : 1.0F) * slope;
                return walk;
            };
            return step + 1U == steps ? closed() : walk;
        });
        const auto shape = [&](const uint at) __attribute__((always_inline)) {
            const Stamp placed = with<&Stamp::offset>(latest[at], offsets[at]);
            const bool upright = Facing(placed.attitude, sprite.drawn.thinness).upright();
            return sprite.shaped(placed, fields[at], upright ? 1.0F : metal::max(metal::length(slopes[at]) / sprite.pixel, 1.0F));
        };
        const uint2 rough = fold(Steps<most>(count()), uint2(~0U), [&](const uint rank, const uint2 held) {
            const uint at = place(rank);
            const Stamped_shape stamped = shape(at);
            covers[at] = stamped.smooth();
            return stamped.torn() ? uint2(at, held.x) : held;
        });
        each(Steps<most_rough>(), [&](const uint index) { rough[index] < most ? void(covers[rough[index]] = shape(rough[index]).rough()) : void(); });
        return fold(Steps<most>(count()), under, [&](const uint rank, const float4 held) {
            const uint at = place(rank);
            const Scatter_element element = latest[at].element;
            return sprite.laid(held, sprite.stamped(element, covers[at], tint(element.draw.x), ink));
        });
    }
};

template <uint Most = metal_population_budget, typename Read, typename Read_cluster, typename Tint>
[[gnu::always_inline]] static inline auto population_light(
    const metal_population_parameters population, const Sprite stamp, const float2 at, const Read read, const Read_cluster read_cluster, const Tint tint, const float4 ink) -> float4 {
    const metal_scatter_parameters elements = population.elements;
    const auto reach = [&](const float size, const float, const Scatter_lattice lattice) __attribute__((always_inline)) { return stamp.reach(size, lattice.scale); };

    struct Average {
        float2 moments;
        float4 color;
    };

    const Scatter drawn(elements);
    const auto mean = [&](const Scatter_lattice level) __attribute__((always_inline)) {
        return Average{drawn.moments(level), drawn.tint(level, [&](const float draw) __attribute__((always_inline)) { return premultiply(tint(draw)); })};
    };
    const auto averaged = [&](const float4 held, const float count, const Scatter_lattice lattice, const Average seen) __attribute__((always_inline)) {
        const Scatter_numbers there = read(elements, at);
        const float2 values = metal::max(float2(there.size, there.gain), 0.0F);
        const float side = values.x * lattice.scale;
        const float cover = -expm1(-M_PI_F * stamp.filled(drawn) * count * seen.moments.x * side * side);
        return source_over(held, cover * float4(seen.color.rgb * seen.moments.y * values.y, seen.color.a * (1.0F - stamp.drawn.additivity)));
    };
    const bool holed = stamp.drawn.style.inverted != 0U;
    const Population_view view{at, stamp.pixel * stamp.pixel, holed ? 0.0F : stamp.drawn.crowding};
    const auto walked = [&](const auto paint) __attribute__((always_inline)) {
        const auto near = [&](const float4 held, const Scatter_element element, const float2 offset, const Scatter_lattice lattice) __attribute__((always_inline)) {
            const float limit = stamp.reach(element.size, lattice.scale);
            const auto stamped = [&]() __attribute__((always_inline)) { return paint(held, Stamp{element, drawn.attitude(element, read), offset, lattice.scale}); };
            return metal::length(offset) < limit && stamp.framed(element, limit) ? stamped() : held;
        };
        return Population{population}.fold<Most>(view, reach, read, read_cluster, float4(0.0F), near, mean, averaged);
    };
    const auto simply = [&]() __attribute__((always_inline)) {
        return walked([&](const float4 held, const Stamp placed) __attribute__((always_inline)) { return stamp.laid(held, stamp.simply(stamp.carried(placed), tint(placed.element.draw.x), ink)); });
    };
    const auto outlined = [&]() __attribute__((always_inline)) {
        Stamps stamps;
        const float4 under = walked([&](const float4 held, const Stamp placed) __attribute__((always_inline)) { return (void(stamps.add(placed)), held); });
        return stamps.painted(under, stamp, tint, ink);
    };
    const float4 found = stamp.simple() ? simply() : outlined();
    return holed ? shape_paint(float2(1.0F - found.x, found.y), tint(0.0F), ink) : found;
}

template <typename Layer, typename Element>
[[gnu::always_inline]] static inline auto drawn(const thread effect_population_layer& layer, const Layer_site<Layer> at, const Effect_elements<Element> elements) -> float4 {
    const Site site = at;
    const float side = site.side();
    const float2 share = side / site.extent();
    const metal::float2x2 turn = rotation(layer.turn);
    const metal_packed_float3x2 within{{packed_float2(share * turn[0]), packed_float2(share * turn[1]), packed_float2(0.5F, 0.5F)}};
    const Sprite stamp{with<&population_sprite::within>(layer.sprite, within), site.payload, site.pixel / side, turn};
    const auto tint = [&](const float draw) {
        const float place = metal::saturate(draw) * float(metal::max(layer.sprite.colors, 1U) - 1U);
        const uint low = uint(place);
        return metal::mix(site.ink(low), site.ink(metal::min(low + 1U, metal::max(layer.sprite.colors, 1U) - 1U)), place - float(low));
    };
    const auto read = [&](const uint first) __attribute__((always_inline)) { return elements.scatter(first, site.middle(), side * turn); };
    const float4 light = population_light<population_most_painted>(layer.population,
        stamp,
        site.centered() / side * turn,
        read(__builtin_offsetof(effect_population_layer, population.elements)),
        read(__builtin_offsetof(effect_population_layer, population.clusters)),
        tint,
        site.ink(layer.sprite.colors));
    return site.shown(source_over(site.linear(at.center()), light));
}

#else

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

[[gnu::nothrow]] MEANING("Passes that write out every element of a population over a square region, the same however finely it is tiled") size_t effect_population_plan(
    const effect_population* population, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Whether a pixel of a picture this wide and high can visit every place the layer asks for. Past that the picture would miss elements. "
                         "Where not, the refusal names the control to change, its value and the nearest one that passes. "
                         "Ask with a crowding of 0 where the density follows a field, as a level crowded at the density the record states is walked where the field lowers it") bool
effect_population_layer_fits(const effect_population_layer* layer, uint32_t width, uint32_t height, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Turns the elements a population wrote out into sprites for effect_sprites_plan, those of farther layers behind those of nearer ones") size_t effect_population_sprites_plan(
    const effect_population_sprites* sprites, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif

#endif
