#pragma once

#include "graphics/imaging/camera/aperture.h"
#include "graphics/imaging/patterns/shapes.h"
#include "graphics/shading/fields/scatter.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/effects/effect.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/numerics/special_functions.h"
#else
#include "graphics/scheduling/plan.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

enum { population_batch = 32, population_most_painted = 2048 };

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
    float tile PARAMETER(parameter_unit_drawing, 0.0F, __FLT_MAX__, "Side of the square whose elements one thread emits. About 8 cells of the finest level keep a thread short");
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

typedef enum __attribute__((enum_extensibility(closed))) effect_population_role : uint32_t {
    effect_population_role_starts MEANING("Place of the first element of each thread, and their number after the last one. Hold it to emit again without a new count"),
    effect_population_role_draw MEANING("population_draw of the elements. Its count is known before any is emitted, for a buffer of exact room"),
    effect_population_role_elements MEANING("population_element for each one found, farther layers first. One that stood too close to a larger one has a share of 0"),
    effect_population_role_followed MEANING("First picture the fields read. The others take the roles after it, by their number in the chain")
} effect_population_role;

typedef struct population_draw {
    uint32_t count MEANING("Elements found, whether or not they fit");
    uint32_t capacity MEANING("Elements the buffer holds");
    uint32_t groups MEANING("Groups of population_batch that cover those held, as an indirect dispatch or mesh draw reads them")[3];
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

typedef struct SUBJECT(form) population_sprite {
    metal_packed_float3x2 frame MEANING("Pixels to places of the field");
    metal_packed_float3x2 within MEANING("Places of the field to shares of the whole picture");
    packed_float2 extent MEANING("Pixels of the target along each axis");
    metal_field_program_parameters program MEANING("Outline of an element, empty for a disc");
    Shape_layer style MEANING("Feather, outline and rough edge of an element, and whether the elements cut holes into the fill");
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
} effect_population_layer;

static_assert(sizeof(population_element) == 52U && alignof(population_element) == 4U);
static_assert(sizeof(population_emission) == 592U && alignof(population_emission) == 8U);
static_assert(sizeof(population_draw) == 20U && alignof(population_draw) == 4U);
static_assert(sizeof(population_relaxation) == 16U && alignof(population_relaxation) == 4U);
static_assert(sizeof(population_lens) == 64U && alignof(population_lens) == 4U);
static_assert(sizeof(population_sprite) == 356U && alignof(population_sprite) == 4U);
static_assert(sizeof(effect_population_layer) == 904U && alignof(effect_population_layer) == 8U);

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Drawn_element {
    float4 position [[position]];
    float2 place;
    uint index [[flat]];
};

struct Element_batch {
    uint first;
    uint count;
    uchar kept[population_batch];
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

static inline auto stored(const Scattered element, const float4 attitude, const Scatter_lattice lattice) -> population_element {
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

static inline auto scattered(const population_element element) -> Scattered {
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
    Scattered element;
    float4 attitude;
    float2 offset;
    float scale;
};

struct Stamped_shape {
    Shape_layer style;
    Shape_sample<float> field;
    float2 local;
    uint key;
    float pixel;
    float kept;

    auto seen() const -> Shape_sample<float> { return style.inverted != 0U ? shape_inverted(field) : field; }

    auto smooth() const -> float2 { return shape_coverages(style, seen(), 0.0F) * kept; }

    auto rough() const -> float2 { return shape_coverages(style, field, local, key, pixel) * kept; }
};

struct Sprite {
    population_sprite drawn;
    const device uchar* outline;
    float pixel;

    auto lensed() const -> bool { return drawn.lens.iris.circumradius > 0.0F; }

    auto plain() const -> bool { return drawn.program.count == 0U && drawn.style.outline_width <= 0.0F && drawn.style.roughness == 0.0F && drawn.style.inverted == 0U; }

    auto rim() const -> float {
        const float outer = drawn.style.inverted != 0U ? -drawn.style.outline_offset : drawn.style.outline_offset + drawn.style.outline_width;
        return metal::max(outer, 0.0F) + metal::abs(drawn.style.roughness) + 0.5F * drawn.style.band;
    }

    auto reach(const float size, const float scale) const -> float {
        const auto opened = [&] {
            const float2 ends = metal::abs(scale / float2(1.0F, metal::max(drawn.lens.spread, 1.0F)) - drawn.lens.focus);
            const float radius = size + drawn.lens.defocus * metal::max(ends.x, ends.y);
            return (radius * drawn.lens.iris.circumradius + 0.5F * metal::max(pixel, radius * drawn.softness)) / metal::min(1.0F, drawn.lens.iris.squeeze);
        };
        return pixel + drawn.wind.strength + (lensed() ? opened() : size + (plain() ? 0.0F : rim()));
    }

    auto swayed(const float2 site) const -> float2 {
        const auto carried = [&] {
            const float3 place(site / drawn.wind.eddy, drawn.wind.evolution);
            const uint field = seeded(drawn.style.seed);
            return drawn.wind.strength * metal::clamp(float2(perlin_noise(place, branch(field, 0U)), perlin_noise(place, branch(field, 1U))), -M_SQRT1_2_F, M_SQRT1_2_F);
        };
        return drawn.wind.strength > 0.0F && drawn.wind.eddy > 0.0F ? carried() : float2(0.0F);
    }

    auto carried(const Stamp placed) const -> Stamp { return with<&Stamp::offset>(placed, placed.offset - swayed(placed.element.site)); }

    [[gnu::always_inline]] auto filled(const metal_scatter_parameters elements) const -> float {
        return lensed() ? 1.0F : metal::max(scatter_facing(elements), drawn.thinness) * (plain() ? soft_disc_share(drawn.softness) : 1.0F);
    }

    auto framed(const Scattered element, const float limit) const -> bool {
        const metal::float3x2 within = transform(drawn.within);
        return drawn.whole == 0U || metal::all(metal::abs(within * float3(element.site, 1.0F) - 0.5F) + limit * (metal::abs(within[0]) + metal::abs(within[1])) <= 0.5F);
    }

    auto outer_size(const Scattered element) const -> float { return metal::max(element.size, pixel); }

    auto disc(const float2 local, const float size) const -> Shape_sample<float> { return {metal::length(local) - size, INFINITY}; }

    [[gnu::always_inline]] auto shaped(const Stamp stamped, const Shape_sample<float> field, const float steepness) const -> Stamped_shape {
        const float size = outer_size(stamped.element);
        const float scale = drawn.program.count == 0U ? 1.0F : size / drawn.radius;
        const float kept = stamped.element.size / size;
        return {
            with<&Shape_layer::band>(drawn.style, metal::max(drawn.style.band, pixel) * steepness),
            field.scaled(scale),
            Facing(stamped.attitude, drawn.thinness).local(stamped.offset),
            branch(seeded(drawn.style.seed), stamped.element.key),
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
            return drawn.program.count == 0U ? disc(local, size) : shape_sample(Shape_program{outline, drawn.program}, local / scale);
        };
        const float unit = drawn.program.count == 0U ? 1.0F : scale;
        return shaped(stamped, sampled(stamped.offset), facing.steepness([&](const float2 place) { return unit * sampled(place).distance; }, stamped.offset, pixel)).rough();
    }

    auto spread(const Scattered element, const float2 offset, const float scale) const -> float4 {
        const float nearer = metal::powr(metal::max(drawn.lens.spread, 1.0F), -element.draw.y);
        const float core = element.size * nearer;
        const float radius = core + drawn.lens.defocus * metal::abs(scale * nearer - drawn.lens.focus);
        const float2 oblique = drawn.lens.clipping * radius * (2.0F * (transform(drawn.within) * float3(element.site, 1.0F)) - 1.0F);
        const auto outlines = iris_outline(drawn.lens.iris);
        const auto weights = iris_weights(drawn.lens.iris, drawn.lens.fringe);
        const auto opening = [&](const float size) {
            const float ramp = metal::max(size * drawn.softness, pixel);
            const float4 front = weights(outlines(offset), size, ramp);
            return drawn.lens.clipping > 0.0F ? metal::min(front, weights(outlines(offset - oblique), size, ramp)) : front;
        };
        const float4 disc = opening(radius);
        const float4 bright = drawn.lens.rim > 0.0F ? disc + drawn.lens.rim * metal::max(disc - opening(radius * (1.0F - drawn.lens.rim_width)), 0.0F) : disc;
        return float4(bright.rgb, disc.a) * safe_div(core * core, radius * radius);
    }

    auto laid(const float4 held, const float4 front) const -> float4 { return drawn.style.inverted == 0U ? source_over(held, front) : metal::max(held, front); }

    auto stamped(const Scattered element, const float2 cover, const float4 fill, const float4 ink) const -> float4 {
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
            fields[at] = shape_empty();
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
        fold_groups(Steps<most_steps>(), count() * taps, Shape_walk<>{sprite.outline}, opened, [&](const Tap tap, const uint step, const Shape_walk<> held) __attribute__((always_inline)) {
            const Shape_walk<> begun = step == 0U ? Shape_walk<>{sprite.outline} : held;
            const Shape_walk<> walk = programmed ? begun.stepped(tap.local.x, tap.local.y) : begun;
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
            return shape_banded(stamped.style, stamped.seen()) ? uint2(at, held.x) : held;
        });
        each(Steps<most_rough>(), [&](const uint index) { rough[index] < most ? void(covers[rough[index]] = shape(rough[index]).rough()) : void(); });
        return fold(Steps<most>(count()), under, [&](const uint rank, const float4 held) {
            const uint at = place(rank);
            const Scattered element = latest[at].element;
            return sprite.laid(held, sprite.stamped(element, covers[at], tint(element.draw.x), ink));
        });
    }
};

[[gnu::always_inline]] static inline auto element_bounds(const population_sprite sprite, const population_element element) -> float4 {
    const float reach = Sprite{sprite, nullptr, pixel_length(sprite.frame)}.reach(element.size, element.scale);
    return float2(element.site).xyxy + float4(-reach, -reach, reach, reach);
}

template <uint Most = metal_population_budget, typename Read, typename Read_cluster, typename Tint>
[[gnu::always_inline]] static inline auto population_light(
    const metal_population_parameters population, const Sprite stamp, const float2 at, const Read read, const Read_cluster read_cluster, const Tint tint, const float4 ink) -> float4 {
    const metal_scatter_parameters elements = population.elements;
    const auto reach = [&](const float size, const float, const Scatter_lattice lattice) __attribute__((always_inline)) { return stamp.reach(size, lattice.scale); };

    struct Average {
        float2 moments;
        float4 color;
    };

    const Scatter_population drawn(elements);
    const auto mean = [&](const Scatter_lattice level) __attribute__((always_inline)) {
        return Average{scatter_moments(drawn, level), scatter_tint(elements, level, [&](const float draw) __attribute__((always_inline)) { return premultiply(tint(draw)); })};
    };
    const auto averaged = [&](const float4 held, const float count, const Scatter_lattice lattice, const Average seen) __attribute__((always_inline)) {
        const Scatter_numbers there = read(elements, at);
        const float2 values = metal::max(float2(there.size, there.gain), 0.0F);
        const float side = values.x * lattice.scale;
        const float cover = -expm1(-M_PI_F * stamp.filled(elements) * count * seen.moments.x * side * side);
        return source_over(held, cover * float4(seen.color.rgb * seen.moments.y * values.y, seen.color.a * (1.0F - stamp.drawn.additivity)));
    };
    const bool holed = stamp.drawn.style.inverted != 0U;
    const Population_view view{at, stamp.pixel * stamp.pixel, holed ? 0.0F : stamp.drawn.crowding};
    const auto walked = [&](const auto paint) __attribute__((always_inline)) {
        const auto near = [&](const float4 held, const Scattered element, const float2 offset, const Scatter_lattice lattice) __attribute__((always_inline)) {
            const float limit = stamp.reach(element.size, lattice.scale);
            const auto stamped = [&]() __attribute__((always_inline)) {
                return paint(held, Stamp{element, scatter_attitude(elements, element, scatter_stream(elements, read, element.site)), offset, lattice.scale});
            };
            return metal::length(offset) < limit && stamp.framed(element, limit) ? stamped() : held;
        };
        return population_fold<Most>(population, view, reach, read, read_cluster, float4(0.0F), near, mean, averaged);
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
    const metal_packed_float3x2 within{{packed_float2(share.x, 0.0F), packed_float2(0.0F, share.y), packed_float2(0.5F, 0.5F)}};
    const Sprite stamp{with<&population_sprite::within>(layer.sprite, within), site.payload, site.pixel / side};
    const auto tint = [&](const float draw) {
        const float place = metal::saturate(draw) * float(metal::max(layer.sprite.colors, 1U) - 1U);
        const uint low = uint(place);
        return metal::mix(site.ink(low), site.ink(metal::min(low + 1U, metal::max(layer.sprite.colors, 1U) - 1U)), place - float(low));
    };
    const auto read = [&](const uint first) __attribute__((always_inline)) { return elements.scatter(first, site.middle(), float2(side)); };
    const float4 light = population_light<population_most_painted>(layer.population,
        stamp,
        site.centered() / side,
        read(__builtin_offsetof(effect_population_layer, population.elements)),
        read(__builtin_offsetof(effect_population_layer, population.clusters)),
        tint,
        site.ink(layer.sprite.colors));
    return site.shown(source_over(site.linear(at.center()), light));
}

// --- [DRAWS]

static inline auto clip_frame(const metal::float3x2 frame, const float2 extent) -> metal::float3x2 {
    const float2 scale = float2(2.0F, -2.0F) / (extent * metal::determinant(metal::float2x2(frame[0], frame[1])));
    const metal::float2x2 turn(scale * float2(frame[1].y, -frame[0].y), scale * float2(-frame[1].x, frame[0].x));
    return metal::float3x2(turn[0], turn[1], float2(-1.0F, 1.0F) - turn * frame[2]);
}

template <typename Drawn>
[[object, required_threads_per_threadgroup(population_batch, 1, 1), max_total_threadgroups_per_mesh_grid(1)]] void element_cull(object_data Element_batch& batch [[payload]],
    metal::mesh_grid_properties grid,
    const device population_element* const elements [[buffer(0)]],
    constant Drawn& drawn [[buffer(1)]],
    constant population_draw& draw [[buffer(2)]],
    const uint group [[threadgroup_position_in_grid]],
    const uint lane [[thread_position_in_threadgroup]]) {
    const uint first = group * uint(population_batch);
    const uint index = first + lane;
    const auto visible = [&] {
        const population_element element = elements[index];
        const metal::float3x2 clip = clip_frame(transform(drawn.frame), float2(drawn.extent));
        const float4 bounds = element_bounds(drawn, element);
        const float2 half_size = 0.5F * (bounds.zw - bounds.xy);
        const float2 center = clip * float3(bounds.xy + half_size, 1.0F);
        return element.share > 0.0F && metal::all(metal::abs(center) < 1.0F + metal::abs(clip[0]) * half_size.x + metal::abs(clip[1]) * half_size.y);
    };
    const uint kept = uint(index < metal::min(draw.count, draw.capacity) && visible());
    const Ranked<uint> places = simd_ranked(kept);
    each(Steps<1>(kept), [&](const uint) { batch.kept[places.before] = uchar(lane); });
    each(Steps<1>(uint(lane == 0U)), [&](const uint) {
        batch.first = first;
        batch.count = places.total;
        grid.set_threadgroups_per_grid(uint3(uint(places.total > 0U), 1U, 1U));
    });
}

template <typename Drawn>
[[mesh, required_threads_per_threadgroup(population_batch, 1, 1)]] void element_quads(metal::mesh<Drawn_element, void, 4 * population_batch, 2 * population_batch, metal::topology::triangle> shape,
    const object_data Element_batch& batch [[payload]],
    const device population_element* const elements [[buffer(0)]],
    constant Drawn& drawn [[buffer(1)]],
    const uint lane [[thread_position_in_threadgroup]]) {
    constexpr metal::array<uchar, 6> winding{{0U, 1U, 2U, 2U, 1U, 3U}};
    each(Steps<1>(uint(lane == 0U)), [&](const uint) { shape.set_primitive_count(2U * batch.count); });
    each(Steps<1>(uint(lane < batch.count)), [&](const uint) {
        const uint index = batch.first + batch.kept[lane];
        const population_element element = elements[index];
        const metal::float3x2 clip = clip_frame(transform(drawn.frame), float2(drawn.extent));
        const float4 bounds = element_bounds(drawn, element);
        const float depth = metal::exp2(-element.magnitude);
        each(Steps<4>(), [&](const uint corner) {
            const float2 place = metal::select(bounds.xy, bounds.zw, bool2(corner & 1U, corner >> 1U));
            shape.set_vertex(4U * lane + corner, Drawn_element{float4(clip * float3(place, 1.0F), depth, 1.0F), place, index});
        });
        each(Steps<6>(), [&](const uint at) { shape.set_index(6U * lane + at, uchar(4U * lane + winding[at])); });
    });
}

#else

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

[[gnu::nothrow]] MEANING("Passes that write out every element of a population over a square region, the same however finely it is tiled") size_t effect_population_plan(
    const effect_population* population, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif

#endif
