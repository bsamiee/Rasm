#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/effects/effect.h"
#include "graphics/effects/exposure.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/scatter.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/textures.h"
#else
#include <stddef.h>

#include "graphics/scheduling/plan.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum {
    effect_population_most_painted = 2048,
    effect_population_budget = 4096,
    effect_cluster_knots = 16,
    effect_population_radius = 2,
    effect_population_span = 2 * effect_population_radius + 1,
    effect_population_neighbors = effect_population_span * effect_population_span
};

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(pattern) effect_cluster {
    float core PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Radius of the dense center as a share of the cluster's");
    float falloff PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Exponent of density beyond the core. 0 is even, 1 a globular halo, 2 a Plummer sphere") USUAL(0.0F, 4.0F);
    float flattening PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Largest shortening of one axis");
    float segregation PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Halvings of the core from one level to the next, so bright members sink");
    float knots PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of members held in smaller clusters inside");
    float knot_radius PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Radius of those as a share of the cluster's");
    float edge PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Outer share of the radius over which members thin to none");
    uint32_t knot_count PARAMETER(parameter_unit_one, 0, effect_cluster_knots, "Smaller clusters inside each cluster");
} effect_cluster;

typedef struct effect_population_scatter {
    shading_scatter_settings elements;
    shading_scatter_settings clusters MEANING("Places of the clusters. Size is their radius and gain their count of members");
    effect_cluster cluster;
} effect_population_scatter;

typedef struct effect_population_element {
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
} effect_population_element;

typedef struct SUBJECT(motion) effect_population_emission {
    effect_population_scatter population;
    packed_float3x2 within MEANING("Places of the elements to shares of the whole picture, for fields and directions laid by a share of it");
    packed_float2 origin MEANING("Corner of the first tile");
    float tile PARAMETER(parameter_unit_drawing, 0x1p-126F, __FLT_MAX__, "Side of the square whose elements one thread emits. About 8 cells of the finest level keep a thread short");
    float clearance PARAMETER(
        parameter_unit_drawing, 0.0F, __FLT_MAX__, "Least distance between any two elements. The larger one stays, and the pass that parts them takes the share of the other to 0");
    float contact PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of both radii kept apart, 1 for elements that never overlap");
    uint32_t tiles MEANING("Tiles across, and as many down. Threads span them, and in depth each stratum with a last one for clusters");
    uint32_t capacity MEANING("Most elements the buffer holds. Those beyond it are counted and left out");
    uint32_t reserved;
} effect_population_emission;

typedef struct effect_population_marks {
    float angle MEANING("Radians clockwise from the local direction, or the page");
    float margin MEANING("Distance to leave around other lines, in pixels of their distance map");
    float reach MEANING("Distance inside the outline over which a mark grows heavier, in pixels of the outline map");
    float weight MEANING("Further share of the radius at the outline");
} effect_population_marks;

#ifndef __METAL_VERSION__

typedef struct effect_population {
    effect_population_emission emission;
    const void* _Nullable fields MEANING("Chain of the fields its elements and clusters follow, as field_graph_lower writes it for the population alone. They are read at the place of each element, "
                                         "in the lengths of the population");
    effect_population_marks marks;
} effect_population;

static_assert(sizeof(effect_population) == 608U + sizeof(effect_population_marks) && alignof(effect_population) == 8U);

#endif

typedef enum __attribute__((enum_extensibility(open))) effect_population_role : uint32_t {
    effect_population_role_starts MEANING("Place of the first element of each thread, and their number after the last one. Hold it to emit again without a new count"),
    effect_population_role_count MEANING("Elements found, whether or not they fit, as one uint32_t. It is known before any is emitted, for a buffer of exact room"),
    effect_population_role_elements MEANING("effect_population_element for each one found, farther layers first. One that stood too close to a larger one has a share of 0"),
    effect_population_role_marks MEANING("A vector_placement per element for artwork of unit radius. A zero tint omits the mark"),
    effect_population_role_density MEANING("Share of marks to keep at each place, in red"),
    effect_population_role_directions MEANING("Direction of a mark in drawing coordinates, right and down in red and green"),
    effect_population_role_outline MEANING("Signed pixels from the outline, negative in the area to fill"),
    effect_population_role_lines MEANING("Signed pixels to a line or shape the whole mark keeps clear of"),
    effect_population_role_followed MEANING("First picture the fields read. The others take the roles after it, by their number in the chain")
} effect_population_role;

typedef struct MEANING("Rounds in which the elements of a repeating tile push each other apart") SUBJECT(motion) effect_population_relaxation {
    uint32_t seed SUPPLIED("Seed of the scatter that uses the tile");
    uint32_t rounds PARAMETER(parameter_unit_one, 0, 1024, "Times every site is pushed. 0 leaves them as they are drawn") USUAL(0, 256);
    float reach PARAMETER(parameter_unit_one, 0.0F, effect_population_radius, "Distance over which sites push each other apart") USUAL(0.1F, 2.0F);
    float step PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Farthest a site moves in one round");
} effect_population_relaxation;

typedef struct SUBJECT(light) effect_population_lens {
    effect_bokeh bokeh MEANING("What the light of an element spreads over. An opening with a circumradius of 0 leaves elements in focus");
    float defocus PARAMETER(parameter_unit_drawing, 0.0F, __FLT_MAX__, "Radius an element gains for each unit its scale departs from the focal one");
    float focus PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Scale of elements in focus, 1 for the nearest layer");
    float spread PARAMETER(parameter_unit_one, 1.0F, __FLT_MAX__, "Distance of the farthest element of a layer over the nearest one");
} effect_population_lens;

typedef struct SUBJECT(motion) effect_population_wind {
    float strength PARAMETER(parameter_unit_drawing, 0.0F, __FLT_MAX__, "Farthest an eddy carries an element from its place");
    float eddy PARAMETER(parameter_unit_drawing, 0.0F, __FLT_MAX__, "Size of the eddies that carry neighbors together");
    float evolution MEANING("Turns the eddies have taken");
} effect_population_wind;

typedef struct SUBJECT(form) effect_population_style {
    field_noise edge MEANING("Noise that tears the edge, in the lengths of the shape. It stands still, and its origin moves it");
    float band PARAMETER(parameter_unit_drawing, 0.0F, __FLT_MAX__, "Width over which the edge fades, a pixel at least");
    float outline_offset PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Way from the edge to the side of the outline that faces the element, above 0 outward");
    float outline_width PARAMETER(parameter_unit_drawing, 0.0F, __FLT_MAX__, "Width of the outline, 0 for none");
    float roughness PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Farthest the noise carries the edge from its line");
    uint32_t inverted PARAMETER(parameter_unit_one, 0, 1, "1 to cut the elements out of the fill");
} effect_population_style;

typedef struct SUBJECT(form) effect_population_sprite {
    field_program program MEANING("Outline of an element, empty for a disc");
    effect_population_style style MEANING("Feather, outline and rough edge of an element, and whether the elements cut holes into the fill");
    effect_population_lens lens;
    effect_population_wind wind;
    float radius PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Radius of that outline in its own units, positive where a program is given");
    float softness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a disc's radius over which its rim fades");
    float thinness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Thickness over width, the least an element narrows to when edge-on");
    float additivity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "0 covers what is behind, 1 adds light to it");
    float crowding PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Elements of a level a pixel holds before it takes their mean, 0 for never");
    uint32_t colors MEANING("Entries of the color ramp. The entry after them is the outline's");
    uint32_t whole MEANING("Leave out elements the frame would cut");
} effect_population_sprite;

typedef struct SUBJECT(form) effect_population_layer {
    effect_population_scatter population MEANING("Elements over the picture and the clusters more of them gather in, in short sides of it from its middle");
    effect_population_sprite sprite MEANING("How each is drawn");
    float turn PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Turn of the elements, their clusters and the way they move about the middle of the picture. The opening of a lens stays upright")
        USUAL(-3.1415927F, 3.1415927F);
    uint32_t reserved;
    packed_float4 stream_window MEANING("Origin and extent of the element stream in shares of the frame, right and down. Zero extent covers the frame");
    packed_float4 cluster_window MEANING("Origin and extent of the cluster stream in shares of the frame, right and down. Zero extent covers the frame");
} effect_population_layer;

#ifndef __METAL_VERSION__

typedef enum __attribute__((enum_extensibility(open))) effect_population_layer_role : uint32_t {
    effect_population_layer_role_picture MEANING("The scene with the elements before it, premultiplied"),
    effect_population_layer_role_scene MEANING("What they are drawn over, premultiplied, which the caller gives. Without it they lie on nothing"),
    effect_population_layer_role_sites MEANING("Places of the elements, as effect_population_sites_plan pushes them apart, for shading_scatter_settings.sites"),
    effect_population_layer_role_stream MEANING("Directions they align to, for shading_scatter_settings.stream"),
    effect_population_layer_role_cluster_sites MEANING("The same for the clusters"),
    effect_population_layer_role_cluster_stream,
    effect_population_layer_role_followed MEANING("First picture the fields read. The others take the roles after it, by their number in the chain")
} effect_population_layer_role;

typedef struct effect_population_layer_scene {
    effect_population_layer layer MEANING("Its tables are bound by their roles, or hold textures the caller keeps resident");
    const void* _Nullable outline MEANING("Steps of the outline one after another, each behind its header, as many as its program counts. Null for a disc");
    effect_canvas canvas MEANING("Colors of the ramp, then that of the outline");
} effect_population_layer_scene;

typedef enum __attribute__((enum_extensibility(closed))) effect_population_sites_role : uint32_t {
    effect_population_sites_role_sites MEANING("Offset of the element of each cell from its middle, its rank and 1. The picture repeats, and a texel is a cell")
} effect_population_sites_role;

#endif

static_assert(sizeof(effect_cluster) == 32U && alignof(effect_cluster) == 4U);
static_assert(sizeof(effect_population_scatter) == 544U && alignof(effect_population_scatter) == 8U);
static_assert(sizeof(effect_population_element) == 52U && alignof(effect_population_element) == 4U);
static_assert(sizeof(effect_population_emission) == 600U && alignof(effect_population_emission) == 8U);
static_assert(sizeof(effect_population_relaxation) == 16U && alignof(effect_population_relaxation) == 4U);
static_assert(sizeof(effect_population_lens) == 64U && alignof(effect_population_lens) == 4U);
static_assert(sizeof(effect_population_style) == sizeof(field_noise) + 20U && alignof(effect_population_style) == 4U);
static_assert(sizeof(effect_population_sprite) == sizeof(effect_population_style) + 112U && alignof(effect_population_sprite) == 4U);
static_assert(sizeof(effect_population_layer) == sizeof(effect_population_sprite) + 584U && alignof(effect_population_layer) == 8U);

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline float effect_cluster_grown(const float core, const float falloff, const float radius) {
    const float extent = __builtin_logf(1.0F + radius * radius / (core * core));
    const float turn = (falloff - 1.0F) * extent;
    return __builtin_fabsf(turn) < __builtin_sqrtf(__FLT_EPSILON__) ? extent : (1.0F - __builtin_expf(-turn)) / (falloff - 1.0F);
}

[[gnu::always_inline]] static inline bool effect_population_sprite_plain(const effect_population_sprite sprite) {
    return sprite.program.count == 0U && sprite.style.outline_width <= 0.0F && __builtin_fabsf(sprite.style.roughness) <= 0.0F && sprite.style.inverted == 0U;
}

MEANING("Farthest an element shows from its place, by its size and the scale of its layer") [[gnu::always_inline]] static inline float effect_population_sprite_reach(
    const effect_population_sprite sprite, const float size, const float scale, const float pixel) {
    const float nearer = __builtin_fabsf(scale - sprite.lens.focus);
    const float farther = __builtin_fabsf(scale / __builtin_fmaxf(sprite.lens.spread, 1.0F) - sprite.lens.focus);
    const float radius = size + sprite.lens.defocus * __builtin_fmaxf(nearer, farther);
    const float opened = (radius * sprite.lens.bokeh.iris.circumradius * (1.0F + sprite.lens.bokeh.iris.play) + 0.5F * __builtin_fmaxf(pixel, radius * sprite.softness))
                         / __builtin_fminf(1.0F, sprite.lens.bokeh.iris.squeeze);
    const float outer = sprite.style.inverted != 0U ? -sprite.style.outline_offset : sprite.style.outline_offset + sprite.style.outline_width;
    const float rim = __builtin_fmaxf(outer, 0.0F) + __builtin_fabsf(sprite.style.roughness) + 0.5F * sprite.style.band;
    return pixel + sprite.wind.strength + (sprite.lens.bokeh.iris.circumradius > 0.0F ? opened : size + (effect_population_sprite_plain(sprite) ? 0.0F : rim));
}

#ifndef __METAL_VERSION__

#pragma clang assume_nonnull begin

[[gnu::nothrow]] MEANING("Passes that write out every element of a population over a square region, the same however finely it is tiled") size_t effect_population_plan(
    const effect_population* population, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Whether a pixel of a layer of this extent can visit every place the layer asks for, both in points and the texel being one pixel. Past that the picture would miss elements. "
                         "Where not, the refusal names the control to change, its value and the nearest one that passes. "
                         "Ask with a crowding of 0 where the density follows a field, as a level crowded at the density the record states is walked where the field lowers it") bool
effect_population_layer_fits(const effect_population_layer* layer, packed_float2 extent, packed_float2 texel, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Radius in pixels of the sites a layer reads on the whole canvas, including linear filtering. Applies to aligned pictures. Transform the window with each field and keep "
                         "periodic site tables whole") float
effect_population_layer_reach(const effect_population_layer* layer, uint32_t width, uint32_t height);

[[gnu::nothrow]] MEANING("Pass that draws the elements of a population over a picture") size_t effect_population_layer_plan(
    const effect_population_layer_scene* scene, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Passes that draw a tile of sites and push them apart") size_t effect_population_sites_plan(
    const effect_population_relaxation* relaxation, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Population_view {
    float2 at;
    float area = 0.0F;
    float crowding = 0.0F;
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

        static auto of(const effect_cluster shape, const Scatter_element parent, const float scale) -> Cluster {
            const metal::float2x2 turn = rotation(M_PI_F * parent.draw.w);
            const metal::float2x2 axes(turn[0] * parent.size, turn[1] * (parent.size * (1.0F - shape.flattening * parent.draw.z)));
            const Cluster whole{parent.site, axes, metal::max(shape.core, metal::sqrt(FLT_EPSILON)), shape.falloff - 1.0F, shape.edge, parent.gain, parent.share, scale, parent.key};
            return with<&Cluster::members>(whole, whole.members / whole.kept());
        }

        auto held(const effect_cluster shape, const uint knots, const uint index) const -> Cluster {
            const uint3 drawn = pcg(uint3(key, index - 1U, 0U));
            const auto knot = [&] {
                return with<&Cluster::center, &Cluster::axes, &Cluster::members, &Cluster::key>(
                    *this, (*this)(Sample_point{unit_draws(drawn.xy)}.disc()), axes * shape.knot_radius, members * shape.knots / float(shape.knot_count), drawn.z);
            };
            return index > 0U ? knot() : with<&Cluster::members>(*this, members * (knots > 0U ? 1.0F - shape.knots : 1.0F));
        }

        auto slimmest() const -> float { return metal::length(axes[1]); }

        auto grown(const float radius) const -> float { return effect_cluster_grown(core, bend + 1.0F, radius); }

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
            const float strata = (1.0F - metal::exp2(-2.0F * float(drawn.levels()))) / (1.0F - metal::exp2(-2.0F));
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
        static constexpr constant uint count = 2U * shading_scatter_levels + 1U;
        metal::array<float2, count> bounds;
        metal::array<Mean, count> means;
        float margin;
    };

    struct Still {
        auto operator()(const Scatter_lattice) const -> float2 { return float2(0.0F); }
    };

    struct Resolved {
        auto operator()(const Scatter_lattice) const -> bool { return false; }

        template <typename T, typename Mean>
        [[gnu::always_inline]] auto operator()(const T held, const float, const Scatter_lattice, const Mean) const -> T {
            return held;
        }
    };

public:
    effect_population_scatter settings;

    template <uint Most = effect_population_budget,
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
        const effect_cluster shape = settings.cluster;
        const Scatter field(settings.elements);
        const Scatter centers(settings.clusters);
        const uint levels = field.levels();
        const uint strata = field.strata();
        const uint knots = Steps<effect_cluster_knots>(shape.knots > 0.0F ? shape.knot_count : 0U).count;
        const float rim = knots > 0U ? 1.0F + shape.knot_radius : 1.0F;
        const float dense = field.present(read(field.settings, view.at).density);
        const uint groups = strata > 0U ? centers.strata() : 0U;
        const float phase = field.phase();
        const uint flying = uint(phase > 0.0F);
        const uint own = levels + flying;
        const auto kept = by_reference([&]() __attribute__((always_inline)) {
            const float farthest = field.recession(field.layers() - 1);
            const bool shared = metal::all(metal::abs(float4(field.settings.ranks).xy) < 1.0F);
            Levels<decltype(mean(Scatter_lattice{}))> found{};
            each(Steps<decltype(found)::count>(own + (groups > 0U && phase > 0.0F ? levels : 0U)), [&](const uint index) {
                const float depth = index < own ? float(index) - float(flying) + phase : float(index - own);
                const Scatter_lattice level{.depth = depth, .pitch = field.settings.spacing * metal::fast::exp2(depth)};
                const float cell = level.pitch * farthest;
                const bool clustered = groups > 0U && (phase == 0.0F || index >= own);
                const bool crowded = view.crowding > 0.0F && (clustered || dense / (cell * cell) * view.area > view.crowding);
                const float2 most = shared && index > 0U ? found.bounds[0] : field.most(level);
                found.margin = clustered ? metal::max(found.margin, reach(most.x, most.y, level) + metal::length(sweep(level))) : found.margin;
                found.bounds[index] = most;
                found.means[index] = crowded ? mean(level) : decltype(mean(level))();
            });
            return found;
        });
        const auto level_at = [&](const Scatter_lattice lattice, const bool gathered) {
            return gathered ? uint(lattice.depth) + (phase > 0.0F ? own : 0U) : uint(metal::rint(lattice.depth - phase + float(flying)));
        };
        const auto spread_at = [&](const Scatter_lattice lattice, const bool gathered) {
            const float2 most = kept.bounds[level_at(lattice, gathered)] * float2(lattice.scale, 1.0F);
            return reach(most.x, most.y, lattice);
        };
        const float margin = field.margin() + kept.margin;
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
                return drawn.visited(held.band, index, view.at, 0.0F, read, state, paint, held.place);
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

template <typename Read>
struct Population_guide {
    Read fields;
    metal::float3x2 within;
    float4 window;

    auto operator()(const shading_scatter_settings& scatter, const float2 place) const -> Scatter_numbers { return fields(scatter, place); }

    auto operator()(const shading_texture_table stream, const float2 place) const -> float2 {
        const float2 frame = metal::saturate(within * float3(place, 1.0F));
        const float2 uv = metal::all(window.zw > 0.0F) ? (frame - window.xy) / window.zw : frame;
        return bilinear(stream, metal::saturate(uv) * float2(texture_extent(stream))).xy;
    }
};

template <typename Read>
Population_guide(Read, metal::float3x2, float4) -> Population_guide<Read>;

struct Stamp {
    Scatter_element element;
    float4 attitude;
    float2 offset;
    float scale;
};

struct Sprite {
    effect_population_sprite drawn;
    const device uchar* outline;
    float pixel;
    metal::float2x2 turn MEANING("From the axes of the field to those of the picture");
    metal::float3x2 within MEANING("Places of the field to shares of the whole picture");

    auto lensed() const -> bool { return drawn.lens.bokeh.iris.circumradius > 0.0F; }

    auto plain() const -> bool { return effect_population_sprite_plain(drawn); }

    auto reach(const float size, const float scale) const -> float { return effect_population_sprite_reach(drawn, size, scale, pixel); }

    auto carried(const Stamp stamp) const -> Stamp {
        const auto swayed = [&] {
            const float3 place(stamp.element.site / drawn.wind.eddy, drawn.wind.evolution);
            const auto eddy = [&](const uint axis) { return perlin_noise(place, branch(drawn.style.edge.seed, axis)); };
            return drawn.wind.strength * metal::clamp(float2(eddy(0U), eddy(1U)), -M_SQRT1_2_F, M_SQRT1_2_F);
        };
        return drawn.wind.strength > 0.0F && drawn.wind.eddy > 0.0F ? with<&Stamp::offset>(stamp, stamp.offset - swayed()) : stamp;
    }

    [[gnu::always_inline]] auto filled(const Scatter elements) const -> float {
        return lensed() ? 1.0F : metal::max(elements.facing(), drawn.thinness) * (plain() ? soft_disc_share(drawn.softness) : 1.0F);
    }

    auto framed(const Scatter_element element, const float limit) const -> bool {
        return drawn.whole == 0U || metal::all(metal::abs(within * float3(element.site, 1.0F) - 0.5F) + limit * metal::sqrt(within[0] * within[0] + within[1] * within[1]) <= 0.5F);
    }

    // --- [COVERAGE]

    auto rounded(const Stamp stamp) const -> float2 {
        const Facing facing(stamp.attitude, drawn.thinness);
        const float2 axis = facing.upright() ? float2(1.0F, 0.0F) : facing.lean;
        const float2 along(metal::dot(stamp.offset, axis) / facing.squeeze, metal::dot(stamp.offset, float2(-axis.y, axis.x)));
        return float2(soft_disc_coverage(stamp.element.size, along, drawn.softness, float2(pixel / facing.squeeze, pixel)), 0.0F);
    }

    MEANING("Shares its fill and its outline cover") [[gnu::noinline]] auto outlined(const thread Stamp& stamp) const -> float2 {
        const auto& style = drawn.style;
        const Facing facing(stamp.attitude, drawn.thinness);
        const float size = metal::max(stamp.element.size, pixel);
        const float scale = drawn.program.count == 0U ? 1.0F : size / drawn.radius;
        const auto sampled = [&](const float2 offset) __attribute__((noinline)) {
            const float2 local = facing.local(offset);
            const Shape_sample<float> shape =
                drawn.program.count == 0U ? Shape_sample<float>{metal::length(local) - size, INFINITY} : Shape_program{outline, drawn.program}(local.x / scale, local.y / scale).scaled(scale);
            return style.inverted != 0U ? shape_inverted(shape) : shape;
        };
        const Shape_sample<float> shape = sampled(stamp.offset);
        const float band = metal::max(style.band, pixel) * facing.steepness([&](const float2 offset) { return sampled(offset).distance; }, stamp.offset, pixel);
        const float outer = style.outline_offset + style.outline_width;
        const float margin = metal::abs(style.roughness) + 0.5F * band;
        const bool torn = style.roughness != 0.0F && shape.distance >= metal::min(style.outline_offset, 0.0F) - margin && shape.distance <= metal::max(outer, 0.0F) + margin;
        const auto strayed = [&]() __attribute__((noinline)) {
            const Field_site place(Surface_location{float3(facing.local(stamp.offset), 0.0F), float3(pixel, 0.0F, 0.0F), float3(0.0F, pixel, 0.0F)});
            return style.roughness * (1.0F - 2.0F * metal::saturate(with<&field_noise::seed>(style.edge, branch(style.edge.seed, stamp.element.key)).share(place).value));
        };
        const float growth = torn ? strayed() : 0.0F;
        const auto coverage = [&](const float offset) { return shape_coverage(shape, offset + growth, band); };
        const float fill = coverage(0.0F);
        const float kept = stamp.element.size / size;
        return kept * kept * float2(fill, style.outline_width > 0.0F ? coverage(outer) - (style.outline_offset == 0.0F ? fill : coverage(style.outline_offset)) : 0.0F);
    }

    // --- [LIGHT]

    auto blurred(const Stamp stamp, const float4 fill) const -> float4 {
        const effect_population_lens lens = drawn.lens;
        const float nearer = metal::powr(metal::max(lens.spread, 1.0F), -stamp.element.draw.y);
        const float core = stamp.element.size * nearer;
        const float radius = core + lens.defocus * metal::abs(stamp.scale * nearer - lens.focus);
        const float4 disc = lens.bokeh(turn * stamp.offset, radius, metal::max(radius * drawn.softness, pixel), 2.0F * (within * float3(stamp.element.site, 1.0F)) - 1.0F);
        const float4 light = disc * safe_div(core * core, radius * radius) * (stamp.element.share * fill.a);
        return float4(light.rgb * fill.rgb * stamp.element.gain, metal::saturate(light.a) * (1.0F - drawn.additivity));
    }

    static auto inked(const float2 cover, const float4 fill, const float4 ink) -> float4 { return source_over(premultiply(fill, cover.x), premultiply(ink, cover.y)); }

    auto painted(const Scatter_element element, const float2 cover, const float4 fill, const float4 ink) const -> float4 {
        const float4 over = inked(metal::saturate(cover), fill, ink) * element.share;
        return drawn.style.inverted == 0U ? float4(over.rgb * element.gain, over.a * (1.0F - drawn.additivity))
                                          : float4(1.0F - cover.x, cover.y, 0.0F, 0.0F) * metal::saturate(element.gain * element.share);
    }

    auto laid(const float4 held, const float4 front) const -> float4 { return drawn.style.inverted == 0U ? source_over(held, front) : metal::max(held, front); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Layer, typename Element>
[[gnu::always_inline]] static inline auto drawn(const thread effect_population_layer& layer, const Layer_site<Layer> at, const Element elements) -> float4 {
    struct Average {
        float2 moments;
        float4 color;
    };

    const Site site = at;
    const float side = site.side();
    const float2 share = side / site.extent();
    const metal::float2x2 turn = rotation(layer.turn);
    const Sprite sprite{layer.sprite, site.payload, site.pixel() / side, turn, metal::float3x2(share * turn[0], share * turn[1], float2(0.5F))};
    const float2 place = site.centered() / side * turn;
    const float4 ink = site.ink(layer.sprite.colors);
    const auto tint = [&](const float draw) {
        const uint last = metal::max(layer.sprite.colors, 1U) - 1U;
        const float along = metal::saturate(draw) * float(last);
        const uint low = uint(along);
        return metal::mix(site.ink(low), site.ink(metal::min(low + 1U, last)), along - float(low));
    };
    const auto followed = [&](const uint first, const float4 window)
                              __attribute__((always_inline)) { return Population_guide{elements.scatter(first, site.middle(), side * turn), sprite.within, window}; };
    const auto read = followed(__builtin_offsetof(effect_population_layer, population.elements), float4(layer.stream_window));
    const auto clusters = followed(__builtin_offsetof(effect_population_layer, population.clusters), float4(layer.cluster_window));
    const Scatter scattered(layer.population.elements);
    const auto reach = [&](const float size, const float, const Scatter_lattice lattice) { return sprite.reach(size, lattice.scale); };
    const auto mean = [&](const Scatter_lattice level) {
        return Average{scattered.moments(level), scattered.tint(level, [&](const float draw) __attribute__((always_inline)) { return premultiply(tint(draw)); })};
    };
    const auto averaged = [&](const float4 held, const float count, const Scatter_lattice lattice, const Average seen) __attribute__((always_inline)) {
        const Scatter_numbers there = read(layer.population.elements, place);
        const float2 values = metal::max(float2(there.size, there.gain), 0.0F);
        const float width = values.x * lattice.scale;
        const float cover = -expm1(-M_PI_F * sprite.filled(scattered) * count * seen.moments.x * width * width);
        return source_over(held, cover * float4(seen.color.rgb * seen.moments.y * values.y, seen.color.a * (1.0F - layer.sprite.additivity)));
    };
    const bool holed = layer.sprite.style.inverted != 0U;
    const Population_view view{place, sprite.pixel * sprite.pixel, holed ? 0.0F : layer.sprite.crowding};
    const auto near = [&](const float4 held, const Scatter_element element, const float2 offset, const Scatter_lattice lattice) __attribute__((always_inline)) {
        const float limit = sprite.reach(element.size, lattice.scale);
        const auto met = [&]() __attribute__((always_inline)) {
            const Stamp stamp = sprite.carried(Stamp{element, scattered.attitude(element, read), offset, lattice.scale});
            const float4 fill = tint(element.draw.x);
            const auto painted = [&] { return sprite.painted(element, sprite.plain() ? sprite.rounded(stamp) : sprite.outlined(stamp), fill, ink); };
            return sprite.laid(held, sprite.lensed() ? sprite.blurred(stamp, fill) : painted());
        };
        return metal::length(offset) < limit && sprite.framed(element, limit) ? met() : held;
    };
    const float4 found = Population{layer.population}.fold<effect_population_most_painted>(view, reach, read, clusters, float4(0.0F), near, mean, averaged);
    return site.shown(source_over(site.linear(at.center()), holed ? Sprite::inked(float2(1.0F - found.x, found.y), tint(0.0F), ink) : found));
}

#endif
