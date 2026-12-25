#pragma once

#include "../../shading/fields.h"
#include "../../shading/instantiation.h"
#include "../../shading/parameter.h"
#include "../../shading/primitives.h"
#include "../../shading/scatter.h"

// --- [TYPES] ---------------------------------------------------------------------------

enum { population_batch = 32 };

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

typedef struct population_emission {
    metal_population_parameters population;
    metal_packed_float3x2 within MEANING("Places of the field over the maps that vary density, size and gain");
    packed_float2 origin MEANING("Corner of the first tile");
    float tile PARAMETER("field", 0.0F, __FLT_MAX__, "Side of the square whose elements one thread emits");
    float clearance PARAMETER("field", 0.0F, __FLT_MAX__, "Least distance between any two elements. The larger one stays");
    float contact PARAMETER("1", 0.0F, 1.0F, "Share of both radii kept apart, 1 for elements that never overlap");
    uint32_t tiles PARAMETER("1", 1, 65535, "Tiles along a side of the region. Threads take them in Morton order over the next power of 4, one row of threads for each stratum and a last one for clusters");
} population_emission;

typedef struct population_draw {
    uint32_t count MEANING("Elements found, whether or not they fit");
    uint32_t capacity MEANING("Elements the buffer holds");
    uint32_t groups MEANING("Object threadgroups that draw them, as an indirect mesh draw reads them. A host starts at 0, 1, 1")[3];
} population_draw;

typedef struct population_relaxation {
    uint32_t seed;
    uint32_t round MEANING("Rounds run so far. The first one draws the sites");
    float reach PARAMETER("cells", 0.0F, 2.0F, "Distance over which sites push each other apart");
    float step PARAMETER("cells", 0.0F, 1.0F, "Farthest a site moves in one round");
} population_relaxation;

typedef struct population_sprite {
    metal_packed_float3x2 frame MEANING("Pixels to places of the field");
    metal_packed_float3x2 within MEANING("Places of the field over the maps that vary density, size and gain");
    packed_float2 extent MEANING("Pixels of the target along each axis");
    metal_field_program_parameters program MEANING("Outline of an element, empty for a disc");
    float radius PARAMETER("1", 0.0F, __FLT_MAX__, "Radius of that outline in its own units");
    float softness PARAMETER("1", 0.0F, 1.0F, "Share of a disc's radius over which its rim fades");
    float thinness PARAMETER("1", 0.0F, 1.0F, "Thickness over width, the least an element narrows to when edge-on");
    float additivity PARAMETER("1", 0.0F, 1.0F, "0 covers what is behind, 1 adds light to it");
    float crowding PARAMETER("1", 0.0F, __FLT_MAX__, "Elements of a level a pixel holds before it takes their mean, 0 for never");
    uint32_t colors MEANING("Entries of the color ramp");
} population_sprite;

typedef struct Population_layer {
    metal_population_parameters population;
    population_sprite sprite;
} Population_layer;

static_assert(sizeof(population_element) == 52U && alignof(population_element) == 4U);
static_assert(sizeof(population_emission) == 688U && alignof(population_emission) == 8U);
static_assert(sizeof(population_draw) == 20U && alignof(population_draw) == 4U);
static_assert(sizeof(population_relaxation) == 16U && alignof(population_relaxation) == 4U);
static_assert(sizeof(population_sprite) == 88U && alignof(population_sprite) == 4U);
static_assert(sizeof(Population_layer) == 728U && alignof(Population_layer) == 8U);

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
    return {{metal::pack_float_to_unorm2x16(element.draw.xy), metal::pack_float_to_unorm2x16(element.draw.zw)}, packed_turn(attitude), element.site, element.size, element.gain, element.magnitude, element.share, element.age,
        lattice.depth, lattice.scale, element.key};
}

static inline auto scattered(const population_element element) -> Scattered {
    return {float4(metal::unpack_unorm2x16_to_float(element.draw[0]), metal::unpack_unorm2x16_to_float(element.draw[1])), float2(element.site), element.size, element.gain, element.magnitude, element.share, element.age, element.key};
}

// --- [SPRITES]

struct Sprite {
    population_sprite drawn;
    const device uchar* outline;
    float pixel;

    auto reach(const float size) const -> float { return size + pixel; }

    auto filled(const metal_scatter_parameters elements) const -> float {
        return metal::max(scatter_facing(elements), drawn.thinness) * (drawn.program.count == 0U ? soft_disc_share(drawn.softness) : 1.0F);
    }

    auto covered(const Scattered element, const float4 attitude, const float2 offset) const -> float {
        const Facing facing(attitude, drawn.thinness);
        const auto rounded = [&] {
            const float2 axis = facing.upright() ? float2(1.0F, 0.0F) : facing.lean;
            const float2 along(metal::dot(offset, axis) / facing.squeeze, metal::dot(offset, float2(-axis.y, axis.x)));
            return soft_disc_coverage(element.size, along, drawn.softness, float2(pixel / facing.squeeze, pixel));
        };
        const auto outlined = [&] {
            const float size = metal::max(element.size, pixel);
            const float scale = size / drawn.radius;
            const auto sampled = [&](const float2 place) { return field_sample(outline, drawn.program, facing.local(place) / scale); };
            const Field_sample field = sampled(offset);
            const float band = pixel * facing.steepness([&](const float2 place) { return scale * sampled(place).distance; }, offset, pixel);
            const float kept = element.size / size;
            return field_coverage({field.distance * scale, field.width * scale}, 0.0F, band) * (kept * kept);
        };
        return drawn.program.count == 0U ? rounded() : outlined();
    }

    auto painted(const Scattered element, const float4 color, const float coverage) const -> float4 {
        const float weight = metal::saturate(coverage) * element.share * color.a;
        return float4(color.rgb * (element.gain * weight), weight * (1.0F - drawn.additivity));
    }
};

static inline auto element_bounds(const population_sprite sprite, const population_element element) -> float4 {
    const float reach = Sprite{sprite, nullptr, pixel_length(sprite.frame)}.reach(element.size);
    return float2(element.site).xyxy + float4(-reach, -reach, reach, reach);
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
    const uint rank = metal::simd_prefix_exclusive_sum(kept);
    const uint count = metal::simd_sum(kept);
    each(Steps<1>(kept), [&](const uint) { batch.kept[rank] = uchar(lane); });
    each(Steps<1>(uint(lane == 0U)), [&](const uint) {
        batch.first = first;
        batch.count = count;
        grid.set_threadgroups_per_grid(uint3(uint(count > 0U), 1U, 1U));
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

#endif
