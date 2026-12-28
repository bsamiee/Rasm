#pragma once

#include "graphics/shading/camera.h"
#include "graphics/shading/light/transport.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/light/media.h"
#include "graphics/shading/numerics/special_functions.h"
#include "sky.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { cloud_most_steps = 128, cloud_most_shadow_steps = 64, cloud_most_near_steps = 6 };

// --- [TYPES] ---------------------------------------------------------------------------

#ifdef __METAL_VERSION__
struct Cloud_sample {
    float water;
    float clearance;
};
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

typedef struct SUBJECT(form) metal_cloud_parameters {
    float condensation PARAMETER(parameter_unit_meter, 0.0F, 12000.0F, "Mean height where rising air turns to cloud, about 125 m per kelvin between temperature and dew point") USUAL(300.0F, 2500.0F);
    float condensation_spread PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Largest change of that height with the moisture of an updraft") USUAL(30.0F, 200.0F);
    float growth PARAMETER(parameter_unit_meter, 10.0F, 12000.0F, "Rise of the tallest updraft above its base") USUAL(200.0F, 8000.0F);
    float growth_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the rise the weakest updraft lacks. Weak ones also mix more") USUAL(0.2F, 0.7F);
    float spacing PARAMETER(parameter_unit_meter, 10.0F, 50000.0F, "Mean distance between updrafts") USUAL(300.0F, 4000.0F);
    float radius PARAMETER(parameter_unit_meter, 5.0F, 25000.0F, "Radius of the widest updraft at its base, up to 0.8 of the spacing") USUAL(150.0F, 2000.0F);
    float widening PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Radius an updraft gains by entrainment for each meter it rises") USUAL(0.02F, 0.2F);
    float coverage PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of places holding an updraft");
    packed_float2 center PARAMETER(parameter_unit_meter, -INFINITY, INFINITY, "Middle of the group on the ground plane, x and z");
    float extent PARAMETER(parameter_unit_meter, 10.0F, INFINITY, "Distance over which updrafts weaken to 1/e. Infinite for an endless deck");
    float shear PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Drift along x for each meter of rise, wind change over updraft speed") USUAL(-0.5F, 2.0F);
    float wander PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Lean of single updrafts for each meter of rise") USUAL(0.0F, 0.2F);
    float succession PARAMETER(parameter_unit_one, 1.0F, 10.0F, "Distance between the thermals of one updraft in radii") USUAL(2.0F, 4.0F);
    float drift PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Sideways offset between successive thermals in radii") USUAL(0.1F, 0.4F);
    float pulse PARAMETER(parameter_unit_one, 0.0F, 0.4F, "Swelling at each thermal in radii") USUAL(0.05F, 0.2F);
    float turbulence PARAMETER(parameter_unit_meter, 10.0F, 10000.0F, "Size of the largest billows") USUAL(150.0F, 2500.0F);
    float protrusion PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Height of a billow over its size") USUAL(0.2F, 0.7F);
    float roughness PARAMETER(parameter_unit_one, 0.5F, 2.0F, "Power of size that billow height follows. The surface dimension is 3 less this") USUAL(0.65F, 1.2F);
    float intermittency PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread in how lively the billows on each billow are") USUAL(0.2F, 0.6F);
    float refinement PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shift from large to small billows and to crisp edges between base and top") USUAL(0.0F, 0.6F);
    float mixing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the surface where dry air has mixed in. 0 costs nothing") USUAL(0.2F, 0.8F);
    float mixing_depth PARAMETER(parameter_unit_meter, 0.0F, 2000.0F, "Depth dry air reaches there") USUAL(50.0F, 300.0F);
    float interface PARAMETER(parameter_unit_meter, 1.0F, 500.0F, "Depth over which water rises from the edge of a billow to 63 % of what the parcel holds") USUAL(10.0F, 50.0F);
    float curl PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Turn of the eddies that wind shreds up") USUAL(0.1F, 0.4F);
    float stretch PARAMETER(parameter_unit_one, 1.0F, 40.0F, "Length of a shred along x over its height") USUAL(1.0F, 12.0F);
    float condensate PARAMETER(parameter_unit_kilogram_per_meter_to_the_fourth, 0.0F, 3.0e-6F, "Water gained for each meter above the base, up to 2.0e-6 in undiluted air") USUAL(0.5e-6F, 2.0e-6F);
    float water PARAMETER(parameter_unit_kilogram_per_cubic_meter, 0.0F, 5.0e-3F, "Most water the cloud holds") USUAL(0.02e-3F, 2.0e-3F);
    float deficit PARAMETER(parameter_unit_kilogram_per_cubic_meter, 0.0F, 5.0e-3F, "Water the surrounding air takes up before it is saturated") USUAL(0.02e-3F, 1.0e-3F);
    uint32_t seed SEED("Draw of the population");

#ifdef __METAL_VERSION__
    template <uint Octaves = 8U>
    auto operator()(const float3 point, const float width) const -> Cloud_sample;
#endif
} metal_cloud_parameters;

typedef struct SUBJECT(form) metal_cloud_layer {
    metal_cloud_parameters cloud;
    metal_march_parameters march;
    packed_float2 travel MEANING("Meters from the eye to the origin of the cloud along x and z, which wind and a moving camera change");
    float diameter PARAMETER(parameter_unit_meter, 1.5e-6F, 50.0e-6F, "Width of a drop. Large ones narrow the silver rim") USUAL(8.0e-6F, 30.0e-6F);
    float reach PARAMETER(parameter_unit_meter, 1.0F, 1.0e6F, "Farthest distance drawn") USUAL(20000.0F, 150000.0F);
    uint32_t shadow_steps PARAMETER(parameter_unit_one, 1, cloud_most_shadow_steps, "Steps through the whole cloud toward the light, for the stored depths") USUAL(12, 32);
    uint32_t near_steps PARAMETER(parameter_unit_one, 1, cloud_most_near_steps, "Steps toward the sun before the stored depths take over") USUAL(3, 6);
    float shadow_growth PARAMETER(parameter_unit_one, 0.125F, 8.0F, "Exponent of distance over the steps toward a light") USUAL(1.0F, 3.0F);
    uint32_t frame MEANING("Index that moves every sample, so frames average");
    metal_seed_parameters seed;
} metal_cloud_layer;

typedef struct metal_cloud_frame {
    shading_camera_view view;
    packed_float2 travel;
    float altitude;
} metal_cloud_frame;

static_assert(sizeof(metal_cloud_parameters) == 120U && alignof(metal_cloud_parameters) == 4U);
static_assert(__builtin_offsetof(metal_cloud_layer, march) == 120U && __builtin_offsetof(metal_cloud_layer, travel) == 136U && __builtin_offsetof(metal_cloud_layer, seed) == 168U);
static_assert(sizeof(metal_cloud_frame) == sizeof(shading_camera_view) + 12U && alignof(metal_cloud_frame) == 4U);

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__

struct Updraft {
    float distance;
    float base;
    float weakness;
};

struct Lobe {
    float height;
    float vigor;
};

struct Lobe_family {
    float least_radius;
    float most_radius;
    float datum;
};

struct Updraft_family {
    float least_place;
    float place_range;
    float least_group_share;
    float least_radius;
    float crown;
    float widest;
    float shortest;
    float joint;
};

struct Mixing_law {
    float patch_size;
    float draw_reach;
    float calm;
    float detached;
    float torn;
    float dilution;
    float air_size;
    float air_height;
    float air_gain;
    float torn_depth;
    float clear_depth;
    float dense_depth;
    float ragged;
};

struct Refinement_law {
    float flattening;
    float gain;
    float crispness;
    float pixel_edge;
};

struct Stride_law {
    float clear;
    float inside;
    float edge;
    float depth;
    float buried;
    float seen;
};

constexpr constant uint cloud_facing_octaves = 5U;
constexpr constant uint cloud_neighbors = 9U;
constexpr constant float cloud_clear_step = 0.25F;
constexpr constant Stride_law cloud_strides{.clear = 0.28F, .inside = 0.35F, .edge = 0.3F, .depth = 0.8F, .buried = 0.25F, .seen = 0.5F};
constexpr constant metal_medium_droplets cloud_drops{.diameter = 20.0e-6F, .content = 1.0F, .liquid_density = 1000.0F, .liquid_ior = 1.333F, .liquid_absorption = {0.264F, 0.0565F, 0.0101F}};
constexpr constant Lobe_family cloud_lobes{.least_radius = 0.45F, .most_radius = 0.85F, .datum = 0.25F};
constexpr constant Updraft_family cloud_updrafts{
    .least_place = 0.25F, .place_range = 0.5F, .least_group_share = 0.05F, .least_radius = 0.55F, .crown = 0.6F, .widest = 0.8F, .shortest = 0.3F, .joint = 0.3F
};
constexpr constant Mixing_law cloud_mixing{
    .patch_size = 1.7F,
    .draw_reach = 3.0F,
    .calm = 0.5F,
    .detached = 0.30F,
    .torn = 0.55F,
    .dilution = 0.72F,
    .air_size = 0.45F,
    .air_height = 1.24F,
    .air_gain = 0.62F,
    .torn_depth = 2.5F,
    .clear_depth = 1.6F,
    .dense_depth = 3.0F,
    .ragged = 0.6F
};
constexpr constant Refinement_law cloud_refinement{.flattening = 0.5F, .gain = 0.4F, .crispness = 0.5F, .pixel_edge = 0.7F};
constexpr constant metal::float3x3 cloud_octave_turn(float3(0.80F, 0.36F, -0.48F), float3(0.0F, 0.80F, 0.60F), float3(0.60F, -0.48F, 0.64F));

enum class Cloud_stream : uint { patches = 11U, moisture = 13U, billows = 20U, eddies = 41U, shreds = 50U };

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [POPULATION]

template <typename T>
static inline auto signed_draw(const T draw) -> T {
    return 2.0F * draw - 1.0F;
}

static inline auto cloud_field(const metal_cloud_parameters cloud, const Cloud_stream stream) -> uint { return cloud.seed + uint(stream); }

static inline auto cloud_gain(const metal_cloud_parameters cloud) -> float { return metal::exp2(-cloud.roughness); }

static inline auto cloud_reach(const metal_cloud_parameters cloud) -> float {
    return cloud.turbulence * cloud.protrusion * (cloud_lobes.most_radius - cloud_lobes.datum) / (1.0F - cloud_gain(cloud)) + cloud.mixing_depth;
}

[[gnu::always_inline]] static inline auto updrafts(const float3 point, const thread metal_cloud_parameters& cloud) -> Updraft {
    constexpr Updraft_family family = cloud_updrafts;
    const float2 place = point.xz - float2(cloud.shear * (point.y - cloud.condensation), 0.0F);
    const int2 home = int2(metal::floor(place / cloud.spacing));
    const auto risen_from = [&](const uint index, const Shape_join<float2> held) {
        const int2 cell = home + int2(int(index % 3U), int(index / 3U)) - 1;
        const float4 draw = unit_draws(int3(cell, 0), cloud.seed);
        const float2 site = (float2(cell) + family.least_place + family.place_range * draw.xy) * cloud.spacing;
        const float share = metal::exp(-metal::length_squared((site - float2(cloud.center)) / cloud.extent));
        const auto risen = [&] {
            const float4 rise = unit_draws(int3(cell, 1), cloud.seed);
            const float top = cloud.growth * share * (1.0F - cloud.growth_spread * rise.x);
            const float low = cloud.radius * metal::mix(family.least_radius, 1.0F, draw.w) * metal::sqrt(share);
            const float high = metal::min(family.crown * low + cloud.widening * top, family.widest * cloud.spacing);
            const float level = cloud.condensation + signed_draw(rise.w) * cloud.condensation_spread;
            const float up = point.y - level;
            const float3 turn = math_tau * (up / (cloud.succession * low) + float3(rise.yz, draw.w));
            const float2 phase = math_tau * rise.yz;
            const float2 lean = cloud.wander * signed_draw(rise.yz) * metal::max(up, 0.0F);
            const float2 sway = cloud.drift * low * float2(metal::sin(turn.x) - metal::sin(phase.x), metal::cos(turn.y) - metal::cos(phase.y));
            const auto body = capsule(float2(0.0F), float2(0.0F, metal::max(top - high, family.shortest * low)), low, high)(metal::length(place - site - lean + sway), up);
            return held.joined({body.distance - cloud.pulse * low * metal::cos(turn.z), float2(0.0F)}, float2(level, rise.x));
        };
        return draw.z < cloud.coverage && share > family.least_group_share ? risen() : held;
    };
    const Shape_join<float2> group = fold(Steps<cloud_neighbors>(), Shape_join<float2>{family.joint * cloud.radius, float2(0.0F), FLT_MAX}, risen_from);
    const float2 traits = group.mixed();
    return group.weight > 0.0F ? Updraft{group.contour().distance, traits.x, traits.y} : Updraft{FLT_MAX, cloud.condensation, 0.0F};
}

// --- [BILLOWS]

static inline auto lobes(const float3 point, const uint field) -> Lobe {
    const Lattice<3> lattice = lattice_at(point);
    constexpr uint4 x(0U, 1U, 0U, 1U);
    constexpr uint4 y(0U, 0U, 1U, 1U);
    const uint3 cell = as_type<uint3>(lattice.cell);
    const uint4 columns = mixed_word(mixed_word(cell_root(field) + cell.x + x) + cell.y + y);
    const auto plane = [&](const uint z) {
        const uint4 words = mixed_word(columns + cell.z + z);
        const auto draw = [&](const int lane) { return unit_draws(cell_word(words, lane)); };
        const float4 radius = metal::mix(float4(cloud_lobes.least_radius), float4(cloud_lobes.most_radius), draw(3));
        const float4 up = draw(1);
        const auto squared = [&](const float4 offset, const float4 direction) {
            const float4 away = offset - (1.0F - radius) * signed_draw(direction);
            return away * away;
        };
        const float4 reach = squared(lattice.local.x - float4(x), draw(0)) + squared(lattice.local.y - float4(y), up) + squared(float4(lattice.local.z - float(z)), draw(2));
        const float4 height = radius * metal::saturate(1.0F - reach / (radius * radius));
        const float4 square = height * height;
        const float4 share = square * square * square;
        const float2 peaks = metal::max(height.xy, height.zw);
        return float3(metal::max(peaks.x, peaks.y), metal::dot(share, up), metal::dot(share, float4(1.0F)));
    };
    const float3 low = plane(0U);
    const float3 high = plane(1U);
    const float2 energy = low.yz + high.yz + float2(0.5F, 1.0F) * FLT_EPSILON;
    return {metal::max(low.x, high.x), energy.x / energy.y};
}

template <uint Octaves>
[[gnu::always_inline]] static inline auto billowed(
    const float3 point, const float width, const thread metal_cloud_parameters& cloud, const float distance, const float mixed, const float refined, const float layer) -> float {
    const float gain = cloud_gain(cloud) * (1.0F + cloud_refinement.gain * refined);
    const float buried = cloud_lobes.datum / (1.0F - gain);

    struct Octave {
        float3 at;
        float size;
        float height;
        float distance;
    };

    const float height = cloud.turbulence * cloud.protrusion * metal::mix(1.0F, cloud_mixing.calm, mixed) * (1.0F - cloud_refinement.flattening * refined);
    return fold(
        Steps<Octaves>(),
        Octave{point, cloud.turbulence, height, distance},
        [&](const uint index, const Octave held) {
            const float3 at = cloud_octave_turn * held.at;
            const Lobe lobe = lobes(at / held.size, cloud_field(cloud, Cloud_stream::billows) + index);
            const float risen = frequency_clamp(2.0F * width / held.size) * held.height * (lobe.height - cloud_lobes.datum);
            return Octave{at, 0.5F * held.size, held.height * gain * (1.0F + cloud.intermittency * signed_draw(lobe.vigor)), held.distance - risen};
        },
        [&](const Octave held) { return held.size > 2.0F * width && held.distance < held.height + cloud.mixing_depth && held.distance > -buried * held.height - cloud_mixing.dense_depth * layer; })
        .distance;
}

// --- [MIXING]

template <uint Octaves>
[[gnu::always_inline]] static inline auto shredded(const float3 point, const float width, const thread metal_cloud_parameters& cloud) -> float {
    const float size = cloud_mixing.air_size * cloud.turbulence;
    const float3 at = point / (size * float3(cloud.stretch, 1.0F, cloud.stretch));
    const float kept = frequency_clamp(2.0F * width / size);
    const auto eddy = [&](const uint index) { return kept * perlin_noise<float4>(at, branch(0U, cloud_field(cloud, Cloud_stream::eddies) + index)).xyz; };
    const float3 carried = cloud.curl * kept != 0.0F ? at + cloud.curl * metal::cross(eddy(0U), eddy(1U)) : at;

    struct Octave {
        float frequency;
        float height;
        float level;
    };

    const auto stirred = [&](const uint index, const Octave held) {
        const float seen = frequency_clamp(2.0F * width * held.frequency / size);
        const float air = lobes(carried * held.frequency, cloud_field(cloud, Cloud_stream::shreds) + index).height - cloud_lobes.datum;
        return Octave{2.0F * held.frequency, cloud_mixing.air_gain * held.height, held.level + seen * held.height * air};
    };
    return fold(Steps<Octaves - 1U>(), Octave{1.0F, cloud_mixing.air_height, 0.0F}, stirred, [&](const Octave held) { return 2.0F * width * held.frequency < size; }).level;
}

template <uint Octaves>
inline auto metal_cloud_parameters::operator()(const float3 point, const float width) const -> Cloud_sample {
    constexpr Mixing_law law = cloud_mixing;
    const metal_cloud_parameters cloud = *this;
    const auto wave = [&](const Cloud_stream stream, const float size) { return gradient_noise(point / size, branch(0U, cloud_field(cloud, stream))); };
    const Updraft updraft = updrafts(point, cloud);
    const float outside = updraft.distance - cloud_reach(cloud);

    const auto formed = [&] {
        const auto patch = [&] { return metal::smoothstep(-1.0F, 1.0F, wave(Cloud_stream::patches, law.patch_size * turbulence) + law.draw_reach * signed_draw(mixing) + updraft.weakness - 0.5F); };
        const float detached = protrusion > 0.0F ? metal::smoothstep(law.detached, law.torn, updraft.distance / (turbulence * protrusion)) : 0.0F;
        const float mixed = metal::max(mixing > 0.0F ? patch() : 0.0F, detached);
        const float refined = refinement * metal::saturate((point.y - updraft.base) / growth);
        const float layer = metal::max(interface * (1.0F - cloud_refinement.crispness * refined), cloud_refinement.pixel_edge * width) + mixed * mixing_depth;
        const float distance = protrusion > 0.0F ? billowed<Octaves>(point, width, cloud, updraft.distance, mixed, refined, layer) : updraft.distance;

        const auto condensed = [&] {
            const bool torn = mixed * mixing_depth > 0.0F && distance > -law.torn_depth * layer;
            const float surface = distance + (torn ? mixed * mixing_depth * shredded<Octaves>(point, width, cloud) : 0.0F);
            const float dry = law.dilution * mixed * metal::smoothstep(-law.torn_depth * layer, 0.0F, surface);
            const float buried = metal::max(layer - surface, 0.0F);
            const float share = -expm1(-buried / layer) * (1.0F - dry);
            const float height = point.y - updraft.base;
            const float ragged = height < law.draw_reach * condensation_spread ? law.ragged * condensation_spread * wave(Cloud_stream::moisture, radius / law.draw_reach) : 0.0F;
            const float held = metal::clamp(condensate * (height + ragged), 0.0F, water);
            return Cloud_sample{metal::max(metal::mix(-deficit, held, share), 0.0F), surface - layer};
        };
        return distance > law.clear_depth * layer ? Cloud_sample{0.0F, distance - layer} : condensed();
    };
    return outside > 0.0F ? Cloud_sample{0.0F, metal::min(outside, cloud_clear_step * spacing)} : formed();
}

// --- [SHELL]

struct Cloud_grid {
    float2 heights;
    float scale;
    float span;

    [[gnu::always_inline]] static auto covering(const metal_cloud_layer layer, const float width) -> Cloud_grid {
        const metal_cloud_parameters cloud = layer.cloud;
        const float scale = metal::clamp(cloud.spacing, layer.reach / width, layer.reach);
        const float top = cloud.condensation + cloud.condensation_spread + cloud.growth + cloud_reach(cloud);
        return {float2(cloud.condensation - 2.0F * cloud.condensation_spread, top), scale, metal::log2(1.0F + layer.reach / scale)};
    }

    auto point(const float3 uv) const -> float3 {
        const float2 centered = 2.0F * uv.xz - 1.0F;
        const float2 across = metal::copysign(scale * (metal::exp2(metal::abs(centered) * span) - 1.0F), centered);
        return float3(across.x, metal::mix(heights.x, heights.y, uv.y), across.y);
    }

    auto coordinate(const float3 point) const -> float3 {
        const float2 across = metal::copysign(metal::log2(1.0F + metal::abs(point.xz) / scale) / span, point.xz);
        return float3(0.5F + 0.5F * across.x, (point.y - heights.x) / (heights.y - heights.x), 0.5F + 0.5F * across.y);
    }

    auto spacing(const float3 point, const float2 size) const -> float {
        const float level = (2.0F * M_LN2_F * span) * (scale + metal::max(metal::abs(point.x), metal::abs(point.z))) / size.x;
        return metal::max(level, (heights.y - heights.x) / size.y);
    }
};

struct Cloud_shell {
    metal_cloud_layer layer;
    float ground;
    float2 pixel;
    Cloud_grid grid;
    shading::Medium<> drops;

    [[gnu::always_inline]] static auto around(const metal_cloud_layer layer, const float ground, const float width, const float2 pixel = float2(0.0F)) -> Cloud_shell {
        const metal_medium_droplets drops{layer.diameter, cloud_drops.content, cloud_drops.liquid_density, cloud_drops.liquid_ior, cloud_drops.liquid_absorption};
        return {layer, ground, pixel, Cloud_grid::covering(layer, width), shading::medium_of({.code = metal_medium_code_droplets, .droplets = drops})};
    }

    static auto flat(const float3 point, const float ground) -> float3 {
        const float squared = metal::dot(point, point) + 2.0F * ground * point.y;
        const float2 across = safe_normalize(point.xz) * (ground * metal::precise::atan2(metal::length(point.xz), ground + point.y));
        return float3(across.x, squared / (metal::precise::sqrt(ground * ground + squared) + ground), across.y);
    }

    static auto round(const float3 flat, const float ground) -> float3 {
        const float arc = metal::length(flat.xz);
        const float2 turn = bearing(arc / ground);
        const float half_turn = metal::sin(0.5F * arc / ground);
        const float2 across = safe_normalize(flat.xz) * ((ground + flat.y) * turn.y);
        return float3(across.x, flat.y * turn.x - 2.0F * ground * half_turn * half_turn, across.y);
    }

    auto path(const float3 point, const float3 toward, const float farthest) const -> shading::Ray_path {
        const float3 center = point + float3(0.0F, ground, 0.0F);
        const float radius = metal::precise::length(center);
        const float projection = metal::dot(center, toward);
        const shading::Ray_interval outer = shading::sphere_interval(radius, projection, ground + grid.heights.y);
        const shading::Ray_interval inner = shading::sphere_interval(radius, projection, ground + grid.heights.x);
        const float first = metal::max(0.0F, outer.first);
        const float last = metal::min3(outer.last, farthest, ground_distance(radius, projection, ground));
        const float nearest = metal::max(first, inner.last);
        return inner.first <= inner.last ? shading::Ray_path{{first, metal::min(last, inner.first)}, {nearest, last}} : shading::Ray_path{{first, last}};
    }

    auto across(const float3 point) const -> float3 { return grid.coordinate(flat(point, ground)); }

    auto within(const float3 point) const -> float3 { return flat(point, ground) - float3(layer.travel.x, 0.0F, layer.travel.y); }

    auto sampled(const float3 point, const float width) const -> Cloud_sample { return layer.cloud(within(point), width); }

    auto operator()(const float3 point, const float width) const -> shading::Medium<> { return drops * sampled(point, width).water; }

    auto footprint(const float place) const -> float { return metal::fma(place, pixel.y, pixel.x); }

    auto strode(const float3 point, const float place, const float depth) const {
        struct Strode {
            shading::Medium<> medium;
            float stride;
        };

        constexpr Stride_law law = cloud_strides;
        const float width = footprint(place);
        const Cloud_sample here = sampled(point, width);
        const shading::Medium medium = drops * here.water;
        const float extinction = shading::channel_mean(medium.extinction());
        const float edge = law.edge * layer.cloud.interface;
        const float outside = metal::max(law.clear * here.clearance, edge);
        const float inside = metal::min(metal::fma(law.inside, metal::max(-here.clearance, 0.0F), edge), safe_div(metal::fma(law.buried, depth, law.depth), extinction, INFINITY));
        return Strode{medium, metal::max(extinction > 0.0F ? inside : outside, law.seen * width)};
    }

    auto facing(const float3 point, const float3 toward, const float reach) const -> float {
        constexpr float grazing = 0.2F;
        const auto clearance = [&](const float3 at) { return layer.cloud.operator()<cloud_facing_octaves>(within(at), reach).clearance; };
        const float cosine = metal::clamp((clearance(point + reach * toward) - clearance(point)) / reach, -1.0F, 1.0F);
        return 0.5F * (cosine + metal::sqrt(metal::fma(cosine, cosine, grazing * grazing)));
    }
};

struct Cloud_shade {
    Cloud_shell shell;
    metal::texture3d<float> depths;

    auto at(const float3 point) const -> float4 {
        constexpr metal::sampler bounded(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        return depths.sample(bounded, shell.across(point), metal::level(0.0F));
    }

    auto transport() const -> float { return shading::channel_mean(shading::diffusion_of(shell.drops, droplet_phase().asymmetry()).transport); }

    auto droplet_phase() const -> metal_phase_parameters { return shading::droplet_phase(shell.layer.diameter); }

    auto passed(const float3 point, const float3 sun) const -> float {
        const auto shaded = [&] {
            const shading::Ray_path path = shell.path(point, sun, shell.layer.reach);
            return path.length() > 0.0F ? metal::exp(-transport() * at(point + sun * path.at(0.0F)).x) : 1.0F;
        };
        return metal::is_null_texture(depths) ? 1.0F : shaded();
    }
};

#endif
