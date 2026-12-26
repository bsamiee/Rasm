#pragma once

#include "../../shading/parameter.h"
#include "../../shading/primitives.h"
#include "../structure/fractures.h"

#ifdef __METAL_VERSION__
#include "../../shading/gradient_noise.h"
#include "../../shading/numerics/iteration.h"
#include "matrix.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_packing_grades = 4, material_particle_kinds = 5 };

#ifdef __METAL_VERSION__
constexpr constant uint particle_faces = 12U;
constexpr constant float particle_minor = 0.525731112F;
constexpr constant float particle_major = 0.850650808F;
constexpr constant metal::float3x3 particle_rising(float3(particle_minor, 0.0F, particle_major), float3(particle_major, particle_minor, 0.0F), float3(0.0F, particle_major, particle_minor));
constexpr constant metal::float3x3 particle_falling(float3(-particle_minor, 0.0F, particle_major), float3(particle_major, -particle_minor, 0.0F), float3(0.0F, particle_major, -particle_minor));
constexpr constant uint particle_span = 16U;
constexpr constant uint particle_halvings = 7U;
constexpr constant uint particle_refinements = 6U;
constexpr constant float particle_seating = 0.15F;
constexpr constant float particle_crowding = 0.9F;
constexpr constant float particle_blocking = 0.98F;
constexpr constant float particle_parting = 5.0F;
constexpr constant float particle_coating = 6.0F;
constexpr constant float particle_displaced = 1.2F;
constexpr constant float particle_squeezed = 2.3F;
constexpr constant float particle_least = 0.01F;
constexpr constant float particle_slenderest = 0.2F;
constexpr constant float particle_thinnest = 0.05F;
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_sieve {
    float opening PARAMETER(parameter_unit_meter, 0.000001F, 10.0F, "Width of its holes");
    float passing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the particles' volume that falls through, all of it at the coarsest");
} material_sieve;

typedef struct material_grading {
    material_sieve sieves MEANING("From coarse to fine, each grade lying between one opening and the next, a gap wider than six to one keeping its coarse end")[material_packing_grades];
    float finest PARAMETER(parameter_unit_meter, 0.000001F, 10.0F, "Opening no particle passes, closing the last grade");
#ifdef __METAL_VERSION__
    auto openings() const -> float4 { return {sieves[0].opening, sieves[1].opening, sieves[2].opening, sieves[3].opening}; }

    auto lower() const -> float4 {
        constexpr float widest = 6.0F;
        return metal::max(float4(openings().yzw, finest), openings() / widest);
    }

    auto shares() const -> float4 {
        const float4 passing(sieves[0].passing, sieves[1].passing, sieves[2].passing, sieves[3].passing);
        const bool4 held = openings() > float4(openings().yzw, finest);
        return float4(held) * metal::max(passing - float4(passing.yzw, 0.0F), 0.0F);
    }

    auto diameters() const -> float4 {
        const float4 fine = lower();
        const float4 coarse = openings();
        const float4 ratio = metal::max(safe_div(coarse, fine, float4(1.0F)), 1.0F);
        return fine * safe_div(metal::log(ratio), 1.0F - 1.0F / ratio, float4(1.0F));
    }

    auto diameter() const -> float {
        const float4 held = shares();
        return safe_div(metal::dot(held, float4(1.0F)), metal::dot(safe_div(held, diameters()), float4(1.0F)));
    }
#endif
} material_grading;

typedef struct material_particle_shape {
    float flatness PARAMETER(parameter_unit_one, 0.05F, 1.0F, "Mean thickness over breadth") USUAL(0.5F, 0.9F);
    float flatness_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Largest departure of a particle from it");
    float elongation PARAMETER(parameter_unit_one, 0.2F, 1.0F, "Mean breadth over length") USUAL(0.6F, 0.9F);
    float elongation_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Largest departure of a particle from it");
    float roundness PARAMETER(parameter_unit_one, 0.05F, 1.0F, "Mean radius of a corner over that of the inscribed circle") USUAL(0.1F, 0.9F);
    float roundness_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Largest departure of a particle from it");
    float facets PARAMETER(parameter_unit_one, 0.0F, 0.6F, "Mean depth of a broken face over the radius") USUAL(0.1F, 0.4F);
    float facets_spread PARAMETER(parameter_unit_one, 0.0F, 0.6F, "Largest departure of a face from it");
    float breakage PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a particle's faces that are broken") USUAL(0.0F, 0.9F);
} material_particle_shape;

typedef struct material_exposure {
    float cut PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Depth ground off the cast face, particles lying whole behind the face at 0");
    float recess PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Depth of binder washed from between the particles");
    float fillet PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height and reach of the binder climbing a held particle, half its size at most");
    float gap PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Width of the crack around a particle that has come loose");
    float hold PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mean buried share of its height below which a particle falls out");
    float hold_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Largest departure of a particle from it");
    float loosening PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Further buried share over which a particle is kept but loose");
} material_exposure;

typedef struct material_packing {
    material_grading grading;
    material_particle_shape shape;
    float volume PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Share of the body its particles fill, which is their share of any cut face") USUAL(0.1F, 0.75F);
    float film PARAMETER(
        parameter_unit_meter, 0.0F, 0.1F, "Least binder between two of the coarsest particles and over them at a cast face, their own size at most and finer ones holding less by theirs");
    float alignment PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Turn of the thin axes toward the depth of the stock, flakes lying flat at 1");
    float patch PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between places rich in particles");
    float segregation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Swing of the particle count between rich and poor places, 0 mixing them evenly");
    uint32_t seed MEANING("Draw of the stock");
#ifdef __METAL_VERSION__
    template <bool Pores = false, typename Recess, typename Obstacle>
    auto operator()(const Surface_location at, const material_exposure exposure, const Recess recess, const Obstacle obstacle, const Dual<2> level = Dual<2>()) const -> struct Aggregate_sample;

    auto pores(const Surface_location at) const -> struct Aggregate_sample;

    auto coat() const -> float;
#endif
} material_packing;

typedef struct material_particle_kind {
    material_constituent body MEANING("Substance of the particle");
    material_constituent figure MEANING("Substance of the clouds and veins inside it");
    packed_float3 clear COLOR("Color light keeps over the depth");
    float clarity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of light that passes through");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance over which passing light takes that color") USUAL(0.002F, 0.05F);
    float variety PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the logarithm of tone between particles") USUAL(0.05F, 0.5F);
    float clouding PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mean share the figure takes as clouds");
    float veining PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Width of a vein over the distance between veins");
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between clouds and between veins, 0 for a particle of one tone") USUAL(0.002F, 0.05F);
    float stretch PARAMETER(parameter_unit_one, 1.0F, 40.0F, "Length of the figure along the particle over its width") USUAL(1.0F, 6.0F);
    float nacre PARAMETER(parameter_unit_micrometer, 0.0F, 2.0F, "Mean thickness of the plates that color its reflection, 0 for none") USUAL(0.3F, 0.6F);
    float abrasion PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the binder's wear depth removed from this mineral under the same traffic") USUAL(0.05F, 0.75F);
} material_particle_kind;

typedef struct material_aggregate_part {
    material_particle_kind kind;
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the particles in the coarsest grade, against those of the other parts");
    float fining PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Change of the logarithm of that share with each finer grade") USUAL(-1.0F, 1.0F);
    uint32_t reserved[2];
} material_aggregate_part;

typedef struct material_aggregate {
    material_packing packing;
    material_aggregate_part parts MEANING("Rocks, minerals or glasses the particles are made of")[material_particle_kinds];
#ifdef __METAL_VERSION__
    template <typename Recess, typename Obstacle, typename Finish>
    auto operator()(const struct Particle_bed bed, const material_exposure exposure, const Recess recess, const Obstacle obstacle, const Finish finish, const Dual<2> level = Dual<2>()) const
        -> Surface_state;

    auto surface(const struct Aggregate_sample found, const material_particle_kind stone) const -> metal_surface_properties;

    auto mean(const float4 share, const float4 weights) const -> material_particle_kind;

    auto weight(const uint index) const -> float4;

    auto weight() const -> float4;

    auto mineral(const struct Aggregate_sample found, const float4 weights) const -> uint;
#endif
} material_aggregate;

#ifdef __METAL_VERSION__

struct Particle_site {
    uint4 depths;
    float3 center;
    float breadth;
    uint grade;

    auto mass() const -> float { return breadth * breadth * breadth; }
};

struct Particle_level {
    float3 slope;
    float value;

    auto distance() const -> float { return (value - 1.0F) * metal::rsqrt(metal::length_squared(slope) + FLT_MIN); }
};

struct Particle_profile {
    metal::float3x3 slope;
    float radial;
    float sum;
    float peak;
};

struct Particle {
    metal::float3x3 shape;
    float3 center;
    metal::float4x3 facets;
    float exponent;
    float extent;
    float steepest;

    auto profile(const metal::float3x3 along) const -> Particle_profile;

    auto section(const float3 normal) const;

    template <bool Bent = false>
    auto gauge(const float3 at) const;

    auto field(const float3 at) const -> Dual<3>;
};

struct Particle_shape {
    metal::float3x3 frame;
    float3 radii;
    float exponent;
    float swell;
    float extent;
    float height;
    float3 turn;
    uint3 chances;

    auto formed(const Particle_site site, const material_particle_shape shape) const -> Particle;
};

struct Aggregate_sample {
    Dual<2> edge;
    Dual<2> share;
    Dual<2> relief;
    Surface_location stock;
    float4 unresolved;
    float loosened;
    uint grade;
    uint element;
    Dual<2> crown;

    auto lost() const -> bool { return loosened == 1.0F; }

    auto fine() const -> float { return metal::saturate(metal::dot(unresolved, float4(1.0F))); }

    auto occupied_share() const -> float { return metal::mix(fine(), 1.0F, share.value); }
};

struct Particle_bed {
    Surface_state state;
    Dual<2> grains;

    auto surface() const -> Surface_state { return state.raised(grains); }
};

struct Particle_finish {
    metal_surface_properties surface;
    Dual<2> relief;
    float wear = 0.0F;
};

struct Unobstructed {
    auto operator()(const float3) const -> Dual<3> { return Dual<3>(FLT_MAX); }
};

struct Symmetric_variation {
    float mean;
    float departure;

    auto operator()(const float draw) const -> float { return mean + departure * (2.0F * draw - 1.0F); }

    auto within(const float least, const float draw) const -> float { return metal::clamp((*this)(draw), least, 1.0F); }
};

struct Particle_section {
    float seat;
    float distance;
};

struct Surface_column {
    float3 normal;
    float depth;

    auto below(const float level) const -> float3 { return -normal * level; }

    auto offset(const float3 center, const float lift = 0.0F) const -> float3 {
        const float along = metal::clamp(-metal::dot(center, normal), -lift, depth);
        return center - below(along);
    }

    auto closest(const Particle& body, const float margin) const -> Particle_section;

    auto crossing(const Particle& body, const float from) const -> float;
};

struct Particle_grade {
    float2 inverse_cubes;
    float opening;
    float pitch;
    float occupancy;
    float girth;
    float longest;
    float film;
    uint index;
    uint field;

    auto half_length(const float size) const -> float { return 0.5F * size * longest; }

    auto resolved(const float depth, const float margin) const -> float {
        const float across = 3.0F * (half_length(opening) + margin) + depth + film;
        return noise_visibility(across / (float(particle_span - 1U) * pitch));
    }

    auto inverse_volume(const float draw, const float limit) const -> float { return draw < limit ? metal::mix(inverse_cubes.x, inverse_cubes.y, draw / limit) : INFINITY; }
};

struct Particle_window {
    Particle_grade grade;
    Surface_column column;
    Lattice<3> origin;
    float3 lookup;
    float behind;
    float margin;

    auto words(const int3 cell, const uint field) const -> uint4 { return pcg(uint4(as_type<uint3>(origin.neighbor(cell)), field)); }

    auto relative(const float3 place) const -> float3 { return (place - origin.local) * grade.pitch; }

    auto inverse_volume(const material_packing& stock, const float3 center, const float draw) const -> float {
        const auto richness = [&] { return stock.segregation * stock.patch > 0.0F ? 1.0F + stock.segregation * gradient_noise((lookup + center) / stock.patch, stock.seed) : 1.0F; };
        return metal::dot(center, column.normal) < behind ? grade.inverse_volume(draw, grade.occupancy * richness()) : INFINITY;
    }

    template <typename State, typename Step>
    auto placed(const material_packing& stock, const int3 cell, const float3 point, const float size, const State& held, const Step step) const -> State;

    template <typename State, typename Step>
    auto through(const material_packing& stock, const State initial, const Step step) const -> State;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SURFACE_FIELDS]

static inline auto level_recess(const float depth) {
    return [depth](const float3) { return Dual<3>(depth); };
}

static inline auto surface_gradient(const Surface_location at, const Dual<2> field) -> float3 { return surface_axes(at) * float3(metric_slope(at, field).xy, 0.0F); }

static inline auto recolored(const metal_surface_properties surface, const float3 color) -> metal_surface_properties {
    const float3 kept = metal::saturate(color);
    return with<&metal_surface_properties::base, &metal_surface_properties::subsurface>(surface, float4(kept, surface.base.a), float4(kept, surface.subsurface.a));
}

static inline auto retoned(const metal_surface_properties surface, const float tone, const float smoothing = 0.0F) -> metal_surface_properties {
    return with<&metal_surface_properties::roughness>(recolored(surface, surface.base.rgb * tone), metal::saturate(surface.roughness * (1.0F - smoothing)));
}

// --- [SHAPE]

static inline auto sample_orientation(const float3 draw, const float alignment) -> metal::float3x3 {
    const float cosine = metal::mix(2.0F * draw.x - 1.0F, 1.0F, alignment);
    const float3 pole(metal::sqrt(1.0F - cosine * cosine) * bearing(math_tau * draw.y), cosine);
    const float3 aside = metal::normalize(metal::cross(metal::abs(pole.z) < M_SQRT1_2_F ? float3(0.0F, 0.0F, 1.0F) : float3(1.0F, 0.0F, 0.0F), pole));
    const float2 turn = bearing(math_tau * draw.z);
    const float3 across = metal::cross(pole, aside);
    return metal::float3x3(aside * turn.x + across * turn.y, across * turn.x - aside * turn.y, pole);
}

static inline auto particle_frame(const uint key, const float alignment) -> metal::float3x3 { return sample_orientation(unit_draws(pcg(uint3(key, 3U, 0U))), alignment); }

static inline auto particle_exponent(const float roundness) -> float { return 1.0F + metal::mix(M_SQRT2_F, 1.0F, roundness) / roundness; }

static inline auto particle_radius_scale(const float exponent) -> float { return metal::powr(1.0F + 0.5F * float(particle_faces) / (exponent + 1.0F), 1.0F / exponent); }

static inline auto particle_extent(const float exponent) -> float { return metal::powr(1.0F + 0.5F * float(particle_faces) * metal::powr(1.0F / 3.0F, 0.5F * exponent), -1.0F / exponent); }

static inline auto particle_shape(const material_packing& stock, const Particle_site site, const float3 normal) -> Particle_shape {
    const material_particle_shape shape = stock.shape;
    const uint4 chances = pcg(site.depths + 1U);
    const float4 form = unit_draws(pcg(site.depths));
    const float length = Symmetric_variation{shape.elongation, shape.elongation_spread}.within(particle_slenderest, form.x);
    const float thickness = Symmetric_variation{shape.flatness, shape.flatness_spread}.within(particle_thinnest, form.y);
    const float round = Symmetric_variation{shape.roundness, shape.roundness_spread}.within(particle_thinnest, unit_draws(chances).w);
    const float3 radii = site.breadth * float3(1.0F / length, 1.0F, thickness);
    const metal::float3x3 frame = particle_frame(site.depths.w, stock.alignment);
    const float exponent = particle_exponent(round);
    const float swell = particle_radius_scale(exponent);
    const float extent = swell * particle_extent(exponent);
    return {frame, radii, exponent, swell, extent, extent * metal::length(radii * (normal * frame)), form.zwx, chances.xyz};
}

inline auto Particle_shape::formed(const Particle_site site, const material_particle_shape shape) const -> Particle {
    const auto span = [&](const uint depths, const uint draws) {
        const float4 cut = shape.facets + shape.facets_spread * (2.0F * metal::unpack_unorm4x8_to_float(depths) - 1.0F);
        const float4 chosen = metal::select(float4(0.0F), cut, metal::unpack_unorm4x8_to_float(draws) < shape.breakage);
        return 1.0F / metal::clamp(1.0F - chosen, particle_least, 1.0F);
    };
    const auto cuts = [&] { return metal::float3x4(span(site.depths.x, chances.x), span(site.depths.y, chances.y), span(site.depths.z, chances.z)); };
    const metal::float3x4 facets = shape.breakage > 0.0F ? cuts() : metal::float3x4(float4(1.0F), float4(1.0F), float4(1.0F));
    const float3 scale = 1.0F / (radii * swell);
    const metal::float3x3 axes(frame[0] * scale.x, frame[1] * scale.y, frame[2] * scale.z);
    const float4 high = metal::max3(facets[0], facets[1], facets[2]);
    const float steepest = scale.z * metal::powr(3.0F, 1.0F / exponent) * metal::max(metal::max(high.x, high.y), metal::max(high.z, high.w));
    return {metal::transpose(axes * sample_orientation(turn, 0.0F)), site.center, metal::transpose(facets), exponent, extent / swell, steepest};
}

static inline auto particle_components(const float3 local) -> metal::float3x3 { return metal::float3x3(local, particle_rising * local, particle_falling * local); }

inline auto Particle::profile(const metal::float3x3 along) const -> Particle_profile {
#pragma METAL fp math_mode(fast)
    const float3 up = metal::select(-facets[0], facets[1], along[1] > 0.0F);
    const float3 down = metal::select(-facets[2], facets[3], along[2] > 0.0F);
    const float round = metal::length(along[0]) + FLT_EPSILON;
    const float4 rise(up * along[1], round);
    const float3 fall = down * along[2];
    const float peak = metal::max3(round, metal::max3(rise.x, rise.y, rise.z), metal::max3(fall.x, fall.y, fall.z));
    const float inverse = 1.0F / peak;
    const float4 high = metal::fast::powr(rise * inverse, exponent - 1.0F);
    const float3 low = metal::fast::powr(fall * inverse, exponent - 1.0F);
    const float sum = (metal::dot(high, rise) + metal::dot(low, fall)) * inverse;
    const float radial = high.w / round;
    return {metal::float3x3(along[0] * radial, up * high.xyz, down * low), radial, sum, peak};
}

inline auto Particle::section(const float3 normal) const {
    const metal::float3x3 start = particle_components(shape * -center);
    const metal::float3x3 axis = particle_components(shape * normal);
    return [this, start, axis](const float depth) {
        const Particle_profile point = profile(start - axis * depth);
        const float rate = metal::dot(point.slope[0], axis[0]) + metal::dot(point.slope[1], axis[1]) + metal::dot(point.slope[2], axis[2]);
        return float2(point.sum * (point.peak - metal::fast::powr(point.sum, -1.0F / exponent)), rate);
    };
}

template <bool Bent>
inline auto Particle::gauge(const float3 at) const {
#pragma METAL fp math_mode(fast)
    const metal::float3x3 along = particle_components(shape * (at - center));
    const Particle_profile point = profile(along);
    const float scale = metal::fast::powr(point.sum, 1.0F / exponent);
    const float level = point.peak * scale;
    const float3 slope = point.slope[0] + point.slope[1] * particle_rising + point.slope[2] * particle_falling;
    const float gain = scale / point.sum;
    const float3 gradient = (slope * shape) * gain;
    if constexpr (Bent) {
        const auto squared = [](const metal::float3x3 axes, const float3 weight) { return metal::transpose(axes) * metal::float3x3(axes[0] * weight, axes[1] * weight, axes[2] * weight); };
        const metal::float3x3 flats = squared(particle_rising, safe_div(point.slope[1], along[1])) + squared(particle_falling, safe_div(point.slope[2], along[2]));
        const float3 radial = along[0] / (metal::length(along[0]) + FLT_EPSILON);
        const metal::float3x3 bulge = metal::float3x3(1.0F) * point.radial + Dual<3>::outer(radial, radial * (point.radial * (exponent - 2.0F)));
        const auto bend = flats * (exponent - 1.0F) + bulge + Dual<3>::outer(slope, slope * ((1.0F - exponent) / (point.peak * point.sum)));
        return Dual<3>{level, gradient, metal::transpose(shape) * bend * shape * gain};
    } else {
        return Particle_level{gradient, level};
    }
}

inline auto Particle::field(const float3 at) const -> Dual<3> {
    const Dual<3> level = gauge<true>(at);
    return (level - 1.0F) * metal::rsqrt(metal::length_squared(level.slope) + FLT_MIN);
}

inline auto Surface_column::closest(const Particle& body, const float margin) const -> Particle_section {
    const float3 start = body.shape * -body.center;
    const float3 axis = body.shape * normal;
    const float seed = depth > 0.0F ? metal::clamp(safe_div(metal::dot(start, axis), metal::length_squared(axis)), 0.0F, depth) : 0.0F;
    const float threshold = 1.0F + margin * body.steepest;
    const float reach = threshold * body.extent;
    const Particle_section clear{seed, INFINITY};
    const auto projected = [&] {
        const Particle_level initial = body.gauge(below(seed));
        const float rate = metal::dot(initial.slope, normal);
        const float lower = -metal::dot(initial.slope, body.center) - metal::max(rate * depth, 0.0F);
        const auto narrowed = [](const float2 span, const float point, const float slope) { return slope > 0.0F ? float2(point, span.y) : slope < 0.0F ? float2(span.x, point) : float2(point); };
        const float2 interval = narrowed(float2(0.0F, depth), seed, rate);
        const auto refined = [&] {
            const auto section = body.section(normal);
            const float2 span = fold(
                Steps<particle_halvings>(),
                interval,
                [&](const uint, const float2 held) {
                    const float middle = 0.5F * (held.x + held.y);
                    return narrowed(held, middle, section(middle).y);
                },
                [](const float2 held) { return held.x < held.y; });
            const float seat = 0.5F * (span.x + span.y);
            return Particle_section{seat, body.gauge(below(seat)).distance()};
        };
        return interval.x == interval.y ? Particle_section{seed, initial.distance()} : lower > threshold ? clear : refined();
    };
    return metal::length_squared(start - seed * axis) > reach * reach ? clear : projected();
}

inline auto Surface_column::crossing(const Particle& body, const float from) const -> float {
    const auto section = body.section(normal);
    const auto refined = [&](const uint, const float2 held) {
        const float2 level = section(held.x);
        const float next = held.x + safe_div(level.x, level.y);
        return float2(held.x == 0.0F && level.x <= 0.0F ? 0.0F : next, held.x);
    };
    return fold(Steps<particle_refinements>(), float2(from, INFINITY), refined, [](const float2 held) { return held.x != held.y; }).x;
}

// --- [GRADES]

inline auto material_packing::coat() const -> float { return metal::min(safe_div(film, grading.sieves[0].opening), 1.0F); }

static inline auto particle_grades(const material_packing& stock, const float4 shares) {
    struct Filled {
        float4 loads;
        float displaced;
    };

    const material_particle_shape form = stock.shape;
    const float4 openings = stock.grading.openings();
    const float4 lower = stock.grading.lower();
    const float coat = stock.coat();
    const float slenderness = metal::max(form.flatness, particle_thinnest) / metal::max(form.elongation, particle_slenderest);
    const float shell = particle_blocking * (1.0F + particle_coating * coat) / (slenderness * slenderness);
    const float parted = particle_parting * coat;
    const float thinned = metal::log(1.0F + safe_div(1.0F, 2.0F * parted, FLT_MAX));
    const float fullest = thinned * (1.0F - metal::log(1.0F + thinned) / (2.0F + thinned));
    const float4 loads = fold(Steps<material_packing_grades>(), Filled{}, [&](const uint index, const Filled held) {
        const float4 own = float4(uint4(0U, 1U, 2U, 3U) == index);
        const float4 coarser = shares * float4(uint4(0U, 1U, 2U, 3U) < index);
        const float4 across = safe_div(float4(openings[index]), openings);
        const float open = metal::max(1.0F - metal::dot(coarser, 1.0F + 2.0F * coat * across), 1.0F - particle_crowding);
        const float wanted = shares[index] / open;
        const float crowded = fold(Steps<3U>(), 0.0F, [&](const uint, const float load) {
            const float filled = metal::min(wanted + parted * load * load, particle_crowding);
            return metal::min(safe_div(-metal::log(1.0F - filled * filled), filled), fullest);
        });
        const float blocked = metal::exp(metal::min((shell * metal::dot(coarser, across) + particle_displaced * held.displaced) / open, particle_squeezed));
        return Filled{held.loads + own * crowded * blocked, held.displaced + shares[index] * (blocked - 1.0F)};
    }).loads;
    const float cap = (form.facets * form.facets + form.facets_spread * form.facets_spread / 3.0F) * (3.0F - form.facets) / 4.0F;
    const float4 fine = safe_div(float4(1.0F), lower * lower * lower);
    const float4 coarse = safe_div(float4(1.0F), openings * openings * openings);
    const float4 ratio = metal::max(safe_div(openings, lower, float4(1.0F)), 1.0F);
    const float4 mean = safe_div(3.0F * metal::log(ratio), fine - coarse, openings * openings * openings);
    const float4 solid = M_PI_F / 6.0F * mean * slenderness * metal::exp(-float(particle_faces) * form.breakage * cap);
    const float occupancy = 1.0F / (1.0F + (stock.patch > 0.0F ? stock.segregation : 0.0F));
    const float4 pitches = metal::powr(solid * occupancy / metal::max(loads, FLT_EPSILON), 1.0F / 3.0F);
    const float girth = metal::powr(slenderness, 1.0F / 3.0F);
    const Symmetric_variation round{form.roundness, form.roundness_spread};
    const float outer = particle_radius_scale(particle_exponent(round.within(particle_thinnest, 1.0F))) * particle_extent(particle_exponent(round.within(particle_thinnest, 0.0F)));
    const float longest = outer / Symmetric_variation{form.elongation, form.elongation_spread}.within(particle_slenderest, 0.0F);
    return [=, seed = stock.seed](const uint index) {
        return Particle_grade{float2(fine[index], coarse[index]), openings[index], pitches[index], occupancy, girth, longest, coat * openings[index], index, branch(seed, index)};
    };
}

// --- [PLACEMENT]

template <typename State, typename Step>
inline auto Particle_window::placed(const material_packing& stock, const int3 cell, const float3 point, const float size, const State& held, const Step step) const -> State {
    const Particle_site drawn{words(cell, ~grade.field), point, 0.5F * size, grade.index};
    const Particle_shape shape = particle_shape(stock, drawn, column.normal);
    const float cover = metal::dot(point, column.normal) - behind + shape.height + grade.film;
    const float3 center = point - column.normal * metal::max(0.0F, cover);
    const float3 delta = column.offset(center);
    const float distance = metal::length_squared(delta);
    const float reach = shape.radii.x * shape.extent + margin;
    const auto touches = [&] {
        const float support = shape.extent * metal::length(shape.radii * (delta * shape.frame));
        return distance <= support + metal::sqrt(distance) * margin;
    };
    const Particle_site site{drawn.depths, center, drawn.breadth, drawn.grade};
    return distance <= reach * reach && touches() ? step(held, site, shape) : held;
}

template <typename State, typename Step>
inline auto Particle_window::through(const material_packing& stock, const State initial, const Step step) const -> State {
    struct Row {
        int3 first;
        uint count;
    };

    constexpr float critical = (7.0F + 4.123105626F) / 16.0F;
    constexpr float visible = 4.0F * (1.0F - critical) * (1.0F - critical) * (4.0F * critical - 1.0F);
    constexpr float tangent = (2.0F + visible) / 3.0F;
    constexpr float span = float(particle_span - 1U) * critical * (2.0F * tangent + visible / (tangent * tangent)) / 3.0F;
    constexpr float radius_limit = span / 3.0F;
    constexpr float length_limit = span - 2.0F * radius_limit;
    constexpr float band = radius_limit + M_SQRT1_2_F;
    constexpr float volume = 2.0F + band * (10.0F + 4.0F * M_PI_F * band * (1.0F + band / 3.0F));
    constexpr float section = 3.0F + band * (4.0F * 1.732050808F + M_PI_F * band);
    constexpr uint axes = uint(4.0F * (radius_limit + 1.0F) + M_SQRT2_F * length_limit);
    constexpr uint visits = (axes / 2U) * ((axes + 1U) / 2U) + uint(volume + section * length_limit) + 1U;
    const float reach = grade.half_length(grade.opening) + margin;
    const float lift = behind < reach + grade.half_length(grade.opening) + grade.film ? metal::clamp(behind, 0.0F, reach + grade.film) : 0.0F;
    const bool sideways = metal::abs(column.normal.x) > metal::abs(column.normal.y);
    const float3 normal = sideways ? column.normal.yxz : column.normal;
    const float3 local = sideways ? origin.local.yxz : origin.local;
    const float3 top = local + normal * (lift / grade.pitch);
    const float3 bottom = local - normal * (column.depth / grade.pitch);
    const float radius = reach / grade.pitch;
    const float3 rim = radius * metal::sqrt(normal.yzx * normal.yzx + normal.zxy * normal.zxy);
    const float3 cap = local + normal * (behind / grade.pitch);
    const float3 low = metal::max(metal::min(top, bottom) - radius, metal::select(float3(-INFINITY), cap - rim, normal < 0.0F));
    const float3 high = metal::min(metal::max(top, bottom) + radius, metal::select(float3(INFINITY), cap + rim, normal > 0.0F));
    const Cell_window<2> rows = Cell_window<2>::between(int2(metal::floor(low.yz)), int2(metal::floor(high.yz)), particle_span);
    const float travel = (column.depth + lift) / grade.pitch;
    const float extent = radius + M_SQRT1_2_F;
    const float squared = extent * extent;
    const float transverse = metal::length_squared(normal.yz);
    const float across_rate = safe_div(normal.x, metal::length(normal));
    const float inverse = safe_div(1.0F, transverse);
    const auto opened = [&](const uint index) {
        const int2 row = rows[index];
        const float2 offset = float2(row) + 0.5F - top.yz;
        const float along = -metal::dot(offset, normal.yz);
        const float nearest = metal::clamp(along * inverse, 0.0F, travel);
        const auto crossed = [&] {
            constexpr float2 side(-1.0F, 1.0F);
            const float across = offset.x * normal.z - offset.y * normal.y;
            const float root = metal::sqrt(metal::max(0.0F, transverse * squared - across * across));
            const float2 depths = metal::clamp((along - side * (across_rate * root)) * inverse, 0.0F, travel);
            const float2 y = offset.x + normal.y * depths;
            const float2 z = offset.y + normal.z * depths;
            const float2 ends = top.x - normal.x * depths + side * metal::sqrt(metal::max(0.0F, squared - y * y - z * z));
            const int first = int(metal::floor(metal::max(low.x, ends.x)));
            const int last = int(metal::floor(metal::min(high.x, ends.y)));
            return Row{int3(first, row), uint(metal::max(last - first + 1, 0))};
        };
        return metal::length_squared(offset + normal.yz * nearest) <= squared ? crossed() : Row{};
    };
    const float diagonal = 0.5F * metal::length(float3(grade.pitch));
    const float outer = reach + diagonal;
    const auto visit = [&](const Row row, const uint index, const State& held) {
        const int3 place = row.first + int3(int(index), 0, 0);
        const int3 cell = sideways ? place.yxz : place;
        const float3 middle = relative(float3(cell) + 0.5F);
        const auto sampled = [&] {
            const float4 draw = unit_draws(words(cell, grade.field));
            const float3 center = relative(float3(cell) + draw.xyz);
            const float distance = metal::length_squared(column.offset(center, lift));
            const auto sized = [&] {
                const float density = inverse_volume(stock, center, draw.w);
                const float size = density < INFINITY ? metal::powr(density, -1.0F / 3.0F) : 0.0F;
                const float limit = grade.half_length(size) + margin;
                return size > 0.0F && distance < limit * limit ? placed(stock, cell, center, size, held, step) : held;
            };
            return distance < reach * reach ? sized() : held;
        };
        return metal::dot(middle, column.normal) < behind + diagonal && metal::length_squared(column.offset(middle, lift)) <= outer * outer ? sampled() : held;
    };
    return fold_groups(Steps<visits>(), rows.count(), initial, opened, visit);
}

// --- [EXPOSURE]

template <bool Pores, typename Recess, typename Obstacle>
inline auto material_packing::operator()(const Surface_location at, const material_exposure exposure, const Recess recess, const Obstacle obstacle, const Dual<2> level) const -> Aggregate_sample {
    struct Hit {
        Particle_site site;
        float distance = INFINITY;
        float order = INFINITY;
        float seat = 0.0F;
        float top = 0.0F;
        float loosened = 0.0F;
    };

    struct Seen {
        Hit first;
        Hit runner_up;
        Hit coarser;
    };

    const float3 normal = at.normal();
    const float pixel = at.footprint();
    const Surface_location cut{at.point + normal * level.value, at.dx + normal * level.slope.x, at.dy + normal * level.slope.y};
    const Dual<2> depth = along(recess(cut.point), cut);
    const float opened = metal::max(depth.value, 0.0F);
    const Surface_column column{normal, !Pores && opened > coat() * grading.sieves[0].opening ? opened : 0.0F};
    const float removed = exposure.cut - level.value;
    const float4 fillets = metal::min(exposure.fillet, 0.5F * grading.openings());
    const float4 margins = metal::max(coat() * grading.openings(), fillets) + pixel;
    const float4 lower = grading.lower();
    const float4 shares = volume * grading.shares();
    const auto grade = particle_grades(*this, shares);
    const float4 span = safe_div(float4(pixel), lower, float4(INFINITY));
    const float4 contrast = lanes_of<material_packing_grades, float>([&](const int lane) { return noise_visibility(span[lane]); });
    const float4 discrete = lanes_of<material_packing_grades, float>([&](const int lane) {
        const uint index = uint(lane);
        return shares[index] > 0.0F && contrast[index] > 0.0F ? grade(index).resolved(column.depth, margins[index]) : 0.0F;
    });
    const float4 resolved = contrast * discrete;
    const float4 size = grading.diameters();
    const float4 exposed_depth = safe_div(float4(opened), size);
    const float4 behind = shares * metal::saturate(safe_div(float4(removed + opened), size));
    constexpr float projected = 1.5F;
    const float4 projected_area = projected * behind * exposed_depth;
    const float paths = metal::dot(projected_area, float4(1.0F));
    const float remaining = metal::saturate(1.0F - metal::dot(behind, float4(1.0F)));
    const float transmission = metal::exp(-paths);
    const float4 shown = behind + projected_area * (remaining * safe_div(1.0F - transmission, paths, 1.0F));
    const float4 fines = shown * (1.0F - resolved);
    const float4 unresolved = safe_div(fines, float4(remaining * transmission + metal::dot(fines, float4(1.0F))));
    const auto domed = [](const float4 rise) {
        const float4 left = metal::max(1.0F - rise, particle_least);
        return metal::max(-2.0F * metal::log(left) / (1.0F - metal::min(left * left, 1.0F - FLT_EPSILON)) - 1.0F, 0.0F);
    };
    const float power = metal::dot(shown * (1.0F - resolved * resolved), domed(exposed_depth) + exposure.hold * domed(float4(exposure.hold)));
    const float4 relief = metal::mix(metal::min(0.5F * size, opened), -size / 3.0F, exposure.hold);
    const Dual<2> hidden = at.hidden(power) + metal::dot(unresolved, relief);
    const bool loosening = exposure.hold + exposure.hold_spread + exposure.loosening > 0.0F;

    const auto formed = [&](const Particle_site site) { return particle_shape(*this, site, normal).formed(site, shape); };
    const auto seating = [&](const Particle_site site) { return particle_seating * site.breadth * grade(site.grade).girth + grade(site.grade).film; };
    const auto loosened = [&](const uint key, const float height, const float beneath) {
        const float buried = metal::saturate(0.5F - safe_div(beneath, 2.0F * height));
        const float needed = Symmetric_variation{exposure.hold, exposure.hold_spread}(unit_draws(pcg(uint3(key, 1U, 0U))).x);
        return buried < needed ? 1.0F : (1.0F - FLT_EPSILON) * (1.0F - metal::saturate(safe_div(buried - needed, exposure.loosening, 1.0F)));
    };
    const float3 bed_slope = surface_gradient(at, depth - level);
    const auto graded = [&](const uint index, const Seen& held) __attribute__((always_inline)) {
        struct Pair {
            Hit first;
            Hit runner_up;
        };

        const Particle_grade source = grade(index);
        const Particle_grade grains = with<&Particle_grade::pitch>(source, source.pitch * metal::powr(discrete[index], -1.0F / 3.0F));
        const bool constrained = held.first.distance < INFINITY;
        const bool supported = !Pores && constrained && held.first.distance < 0.0F && held.first.loosened < 1.0F;
        const Surface_column path{normal, supported ? held.first.top : column.depth};
        const Particle_window window{grains, path, lattice_at(cut.point, 1.0F / grains.pitch), cut.point, removed, margins[index]};
        const auto pressure = [&](const Hit& hit) { return hit.site.mass() * (hit.distance - 0.5F * grains.film); };
        const Particle coarser = constrained ? formed(held.first.site) : Particle{};
        const bool flat = Pores || path.depth == 0.0F;
        const float clearance = constrained && flat ? grains.film - coarser.gauge(float3(0.0F)).distance() : -INFINITY;
        const auto ranked = [&](const Pair& so, const Particle_site site, const Particle_shape& form) {
            const float ceiling = metal::min(held.first.order, so.runner_up.order);
            const float margin = ceiling < -FLT_MIN ? 0.0F : path.depth == 0.0F ? metal::min(margins[index], metal::max(ceiling, grains.film)) : margins[index];
            const Particle body = form.formed(site, shape);
            const auto released = [&] {
                const float washed = opened + metal::dot(site.center, bed_slope);
                const float floor = supported ? metal::min(washed, path.depth - seating(site)) : washed;
                return loosened(site.depths.w, form.height, metal::max(0.0F, floor) + metal::dot(site.center, normal));
            };
            const float loose = !Pores && loosening ? released() : 0.0F;
            const auto lost = [&] { return Particle_section{path.depth, body.gauge(path.below(path.depth)).distance()}; };
            const Particle_section section = flat || loose == 1.0F ? lost() : path.closest(body, margin);
            const auto weighed = [&] {
                const bool standing = !flat && loose < 1.0F && section.distance < 0.0F;
                const float top = standing ? metal::clamp(path.crossing(body, 0.0F), 0.0F, section.seat) : section.seat;
                const float gap = constrained && !flat ? grains.film - coarser.gauge(path.below(top)).distance() : clearance;
                const float distance = metal::max(section.distance, gap);
                const float order = standing && distance < 0.0F ? top - column.depth : metal::max(distance, -FLT_MIN);
                const Hit found{site, distance, order, section.seat, top, loose};
                const auto before = [&](const Hit& other) {
                    const auto closer = [&] {
                        const float difference = pressure(found) - pressure(other);
                        return difference != 0.0F ? difference < 0.0F : site.depths.w < other.site.depths.w;
                    };
                    return order != other.order ? order < other.order : closer();
                };
                const bool visible = distance < margins[index] && order < held.first.order && before(so.runner_up);
                return visible ? before(so.first) ? Pair{found, so.first} : Pair{so.first, found} : so;
            };
            return section.distance <= margin && section.distance < margins[index] ? weighed() : so;
        };
        const Pair made = window.through(*this, Pair{}, ranked);
        return made.first.distance < INFINITY ? Seen{made.first, made.runner_up, held.first} : held;
    };
    const bool exposed = removed > 0.0F || column.depth > 0.0F;
    const auto open = [&](const Seen& held) { return held.first.order > -column.depth; };
    const Seen seen = fold(Steps<material_packing_grades>(), Seen{}, [&](const uint index, const Seen& held) { return exposed && resolved[index] > 0.0F ? graded(index, held) : held; }, open);

    const auto met = [&]() -> Aggregate_sample {
        const Particle_site site = seen.first.site;
        const Particle_shape form = particle_shape(*this, site, normal);
        const Particle body = form.formed(site, shape);
        const Particle_grade grains = grade(site.grade);
        const float radius = site.breadth * grains.girth;
        const float loose = Pores ? loosened(site.depths.w, form.height, metal::dot(site.center, normal)) : seen.first.loosened;
        const bool lost = loose == 1.0F;
        const float crack = lost ? 0.0F : loose * exposure.gap;
        const float3 touch = column.below(seen.first.top);
        const Dual<3> outline = body.field(column.below(seen.first.seat));
        const Dual<3> own = seen.first.top == seen.first.seat ? outline : body.field(touch);
        const auto parted = [&](const Hit& other, const float part) {
            return other.distance < INFINITY ? own * (1.0F - part) - formed(other.site).field(touch) * part + grains.film * part : Dual<3>(-FLT_MAX);
        };
        const float other_mass = seen.runner_up.site.mass();
        const float part = other_mass / (site.mass() + other_mass);
        const Dual<3> bounds = max(max(outline, parted(seen.runner_up, part)), parted(seen.coarser, 1.0F));
        const float rounding = 4.0F * seating(site);
        const Dual<3> wall = max(grains.film - obstacle(cut.point + touch), bounds - rounding);
        const Dual<3> meeting = max(1.0F - abs(bounds - wall) * (1.0F / rounding), 0.0F);
        const Dual<2> edge = along(max(bounds, wall) + squared(meeting) * (0.25F * rounding), cut) + crack;
        const float bottom = metal::max(column.depth, -metal::dot(site.center, normal) + form.height);
        const float floor = lost ? metal::clamp(column.crossing(body, bottom), column.depth, bottom) : seen.first.top;
        const auto surface = [&]() -> Dual<2> {
            const Dual<3> skin = body.gauge<true>(column.below(floor));
            const float upright = metal::dot(skin.slope, normal);
            const float leaning = metal::copysign(metal::max(metal::abs(upright), metal::length(skin.slope) * metal::min(1.0F, pixel / radius)), upright);
            const float inverse = safe_div(-1.0F, leaning);
            const float2 rise = cut.differential(skin.slope) * inverse;
            return {-floor, rise, along(skin, cut.dx + normal * rise.x, cut.dy + normal * rise.y).curvature * inverse};
        };
        const Dual<2> top = floor > 0.0F ? surface() : Dual<2>();
        const float fillet = fillets[site.grade];
        const Dual<2> climb = saturate(1.0F - max(edge, 0.0F) * safe_div(1.0F, fillet));
        const Dual<2> climbed = fillet > 0.0F ? min(squared(climb) * (fillet * (1.0F - loose)) - depth, max(-depth, 0.0F)) : -depth;
        const Dual<2> groove = crack > 0.0F ? max(min(edge, crack - edge), 0.0F) * 2.0F : Dual<2>();
        const Dual<2> share = coverage(edge) * contrast[site.grade];
        const float3 apart = (unit_draws(pcg(uint3(site.depths.w, 2U, 0U))) - 0.5F) * (radius * float(1U << 10U));
        return {
            .edge = edge,
            .share = share,
            .relief = mix(climbed + hidden, top, share) - groove,
            .stock = metal::transpose(form.frame) * Surface_location{normal * top.value - site.center + apart, cut.dx + normal * top.slope.x, cut.dy + normal * top.slope.y},
            .unresolved = unresolved,
            .loosened = loose,
            .grade = site.grade,
            .element = site.depths.w,
            .crown = top
        };
    };
    return seen.first.distance < INFINITY ? met() : Aggregate_sample{.edge = FLT_MAX, .relief = hidden - depth, .stock = cut, .unresolved = unresolved};
}

inline auto material_packing::pores(const Surface_location at) const -> Aggregate_sample {
    return operator()<true>(at, material_exposure{.cut = grading.sieves[0].opening, .hold = 1.0F}, level_recess(0.0F), Unobstructed{});
}

// --- [MINERAL_COMPOSITION]

static inline auto blend_particle_material(const material_constituent first, const material_constituent second, const float share) -> material_constituent {
    const auto mixed = [&](const auto a, const auto b) { return metal::mix(a, b, share); };
    const auto fourth = [](const float value) { return value * value * (value * value); };
    return {
        .color = mixed(float3(first.color), float3(second.color)),
        .free_path = mixed(float3(first.free_path), float3(second.free_path)),
        .scattering = mixed(first.scattering, second.scattering),
        .roughness = metal::sqrt(metal::sqrt(mixed(fourth(first.roughness), fourth(second.roughness)))),
        .ior = mixed(first.ior, second.ior),
        .metalness = mixed(first.metalness, second.metalness),
        .relief = mixed(first.relief, second.relief)
    };
}

static inline auto blend_particle_material(const material_particle_kind first, const material_particle_kind second, const float share) -> material_particle_kind {
    const float clarity = metal::mix(first.clarity, second.clarity, share);
    const float through = safe_div(share * second.clarity, clarity);
    return {
        .body = blend_particle_material(first.body, second.body, share),
        .clear = metal::mix(float3(first.clear), float3(second.clear), through),
        .clarity = clarity,
        .depth = metal::mix(first.depth, second.depth, through),
        .abrasion = metal::mix(first.abrasion, second.abrasion, share)
    };
}

static inline auto surfaced(const material_particle_kind stone) -> metal_surface_properties {
    return with<&metal_surface_properties::transmission, &metal_surface_properties::transmission_depth>(surfaced(stone.body), float4(float3(stone.clear), stone.clarity), stone.depth);
}

inline auto material_aggregate::weight(const uint index) const -> float4 { return parts[index].share * metal::exp(parts[index].fining * float4(0.0F, 1.0F, 2.0F, 3.0F)); }

inline auto material_aggregate::weight() const -> float4 {
    return fold(Steps<material_particle_kinds>(), float4(0.0F), [&](const uint index, const float4 sum) { return sum + weight(index); });
}

inline auto material_aggregate::mineral(const Aggregate_sample found, const float4 weights) const -> uint {
    const float rank = unit_draws(pcg(uint3(found.element, packing.seed, 4U))).x;
    return weighted_index(Steps<material_particle_kinds>(), rank, weights[found.grade], [&](const uint index) { return weight(index)[found.grade]; });
}

inline auto material_aggregate::surface(const Aggregate_sample found, const material_particle_kind stone) const -> metal_surface_properties {
    constexpr float hurst = 0.7F;
    constexpr float ductility = 0.6F;
    constexpr float2 plates(0.6F, 1.4F);
    const uint4 words = pcg(uint4(found.element, 5U, 6U, 7U));
    const float4 draw = unit_draws(words);
    const auto figured = [&] {
        const Surface_location at = found.stock * (1.0F / (stone.pitch * float3(metal::max(stone.stretch, 1.0F), 1.0F, 1.0F)));
        const Wander field = wander(at.point, 1.0F, hurst, ductility, at.footprint(), words.y);
        const Dual<2> line(field.shift.x, at.differential(float3(field.rate[0].x, field.rate[1].x, field.rate[2].x)));
        const float width = stone.veining * draw.y;
        const float vein = width > 0.0F ? coverage(abs(line) - width * metal::max(0.0F, 0.5F + field.shift.z)).value : 0.0F;
        return metal::max(metal::saturate(2.0F * stone.clouding * draw.z + 2.0F * metal::sqrt(stone.clouding * (1.0F - stone.clouding)) * field.shift.y), vein);
    };
    const auto drawn = with<&material_particle_kind::body>(stone, stone.pitch > 0.0F ? mingled(stone.body, stone.figure, figured()) : stone.body);
    const auto made = retoned(surfaced(drawn), lognormal(stone.variety, normal_quantile(draw.w)));
    return with<&metal_surface_properties::film_weight, &metal_surface_properties::film_thickness>(made, float(stone.nacre > 0.0F), stone.nacre * metal::mix(plates.x, plates.y, draw.y));
}

inline auto material_aggregate::mean(const float4 share, const float4 weights) const -> material_particle_kind {
    struct Sum {
        material_particle_kind kind;
        float weight;
    };

    return fold(Steps<material_particle_kinds>(), Sum{{}, 0.0F}, [&](const uint index, const Sum held) {
        const material_particle_kind stone = parts[index].kind;
        const float part = metal::dot(share, safe_div(weight(index), weights));
        const float sum = held.weight + part;
        const float figured = stone.pitch > 0.0F ? stone.clouding : 0.0F;
        const auto plain = with<&material_particle_kind::body>(stone, blend_particle_material(stone.body, stone.figure, figured));
        return Sum{blend_particle_material(held.kind, plain, safe_div(part, sum)), sum};
    }).kind;
}

// --- [AGGREGATE_SURFACE]

template <typename Recess, typename Obstacle, typename Finish>
inline auto material_aggregate::operator()(const Particle_bed bed, const material_exposure exposure, const Recess recess, const Obstacle obstacle, const Finish finish, const Dual<2> level) const
    -> Surface_state {
    const Surface_state binder = bed.state;
    const Surface_location at = binder.stock;
    const float4 weights = weight();
    const material_packing poured = with<&material_packing::volume>(packing, metal::any(weights > 0.0F) ? packing.volume : 0.0F);
    const Aggregate_sample found = poured(at, exposure, recess, obstacle, level);
    const auto finished =
        [&](const Surface_state host, const material_particle_kind stone, const metal_surface_properties surface, const Aggregate_sample place, const Dual<2> share, const uint constituent) {
            const Particle_finish work = finish(surface, stone, place);
            return host.replaced(work.surface, share, constituent).raised((work.relief + stone.body.relief) * share).with<&Surface_state::wear>(metal::max(host.wear, work.wear * share.value));
        };
    const auto sanded = [&] {
        const material_particle_kind fines = mean(found.unresolved, weights);
        return finished(binder, fines, surfaced(fines), Aggregate_sample{.stock = at}, found.fine() * (1.0F - exposure.hold), 1U);
    };
    const Surface_state filled = found.fine() > 0.0F ? sanded() : binder;
    const auto stony = [&] {
        const uint index = mineral(found, weights);
        const material_particle_kind stone = parts[index].kind;
        const Surface_state chip = finished(filled, stone, surface(found, stone), found, found.share, 2U + index);
        return found.share.value > 0.5F ? chip.with<&Surface_state::element, &Surface_state::edge>(found.element, found.edge) : chip;
    };
    const Surface_state face = found.share.value > 0.0F && !found.lost() ? stony() : filled;
    const Dual<2> paste = (1.0F - found.share) * (1.0F - found.fine());
    const float vacant = metal::mix(found.fine() * exposure.hold, float(found.lost()), found.share.value);
    return face.with<&Surface_state::pores>(binder.pores * paste.value + vacant).raised(found.relief + bed.grains * paste);
}

#endif
