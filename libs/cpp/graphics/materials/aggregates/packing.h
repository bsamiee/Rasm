#pragma once

#include "../../shading/parameter.h"
#include "../../shading/primitives.h"
#include "../structure/fractures.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_packing_grades = 4, material_particle_kinds = 5 };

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
    template <typename Recess, typename Obstacle>
    [[gnu::noinline]] auto evaluate(thread struct Packed& out,
        const thread Surface_location& at,
        const thread material_exposure& exposure,
        const thread Recess& recess,
        const thread Obstacle& obstacle,
        const thread Dual<2>& level) const thread -> void;

    template <typename Recess, typename Obstacle>
    auto operator()(const Surface_location at, const material_exposure exposure, const Recess recess, const Obstacle obstacle, const Dual<2> level = Dual<2>()) const -> struct Packed;

    auto pores(const Surface_location at) const -> struct Packed;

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
    uint32_t reserved;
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
    auto operator()(
        const Surface_state binder, const Surface_location at, const material_exposure exposure, const Recess recess, const Obstacle obstacle, const Finish finish, const Dual<2> level = Dual<2>())
        const -> Surface_state;

    auto surface(const struct Packed found) const -> metal_surface_properties;

    auto mean(const float4 share) const -> material_particle_kind;

    auto weight(const uint index) const -> float4;

    auto weight() const -> float4;

    auto kind(const struct Packed found) const -> material_particle_kind;
#endif
} material_aggregate;

#ifdef __METAL_VERSION__

#include "../../shading/gradient_noise.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint particle_faces = 12U;
constexpr constant uint particle_span = 8U;
constexpr constant uint particle_batch = 16U;
constexpr constant uint particle_contacts = 4U;
constexpr constant uint particle_visits = 160U;
constexpr constant uint particle_clearances = 224U;
constexpr constant uint particle_halvings = 5U;
constexpr constant uint particle_refinements = 6U;
constexpr constant float particle_swing = 4.0F;
constexpr constant float particle_seating = 0.15F;
constexpr constant float particle_crowding = 0.9F;
constexpr constant float particle_travel = 0.25F;
constexpr constant float particle_blocking = 0.98F;
constexpr constant float particle_parting = 5.0F;
constexpr constant float particle_coating = 6.0F;
constexpr constant float particle_displaced = 1.2F;
constexpr constant float particle_squeezed = 2.3F;
constexpr constant float particle_least = 0.01F;
constexpr constant float particle_slenderest = 0.2F;
constexpr constant float particle_thinnest = 0.05F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Gauge {
    float value;
    float3 slope;

    auto field() const -> float { return (value - 1.0F) * metal::rsqrt(metal::length_squared(slope) + FLT_MIN); }
};

struct Particle;

[[gnu::noinline]] static auto particle_gauge_value(const thread Particle& body, const float3 at) -> Gauge;

[[gnu::noinline]] static auto particle_gauge_bent(const thread Particle& body, const float3 at) -> Dual<3>;

struct Particle {
    metal::float3x3 shape;
    float3 center;
    uint3 faces;
    float exponent;
    float radius;
    float height;
    float film;
    float max_grad;
    uint key;
    uint grade;

    auto gauge_value(const float3 at) const thread -> Gauge { return particle_gauge_value(*this, at); }

    template <bool Bent = false>
    auto gauge(const float3 at) const thread -> Dual<3>;

    template <bool Bent = false>
    auto field(const float3 at) const thread -> Dual<3> {
        const Dual<3> level = gauge<Bent>(at);
        return (level - 1.0F) * metal::rsqrt(metal::length_squared(level.slope) + FLT_MIN);
    }
};

struct Packed {
    Dual<2> edge;
    Dual<2> share;
    Dual<2> relief;
    Surface_location stock;
    float4 unresolved;
    float loosened;
    uint grade;
    uint element;

    auto lost() const -> bool { return loosened == 1.0F; }

    auto fine() const -> float { return metal::dot(unresolved, float4(1.0F)); }

    auto taken() const -> float { return metal::saturate(share.value + fine()); }
};

struct Level_obstacle {
    float value;
    float3 slope;

    auto operator()(const float3) const -> Dual<3> { return Dual<3>(value, slope); }
};

struct Level_recess {
    float depth;

    auto operator()(const float3) const -> Dual<3> { return Dual<3>(depth); }
};

constexpr constant Level_obstacle unobstructed{FLT_MAX, float3(0.0F)};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto level_recess(const float depth) -> Level_recess { return {depth}; }

static inline auto face_normal(const Surface_location at) -> float3 { return safe_normalize(metal::cross(at.dx, at.dy)); }

static inline auto recolored(const metal_surface_properties surface, const float3 color) -> metal_surface_properties {
    const float3 kept = metal::saturate(color);
    return with<&metal_surface_properties::base, &metal_surface_properties::subsurface>(surface, float4(kept, surface.base.a), float4(kept, surface.subsurface.a));
}

static inline auto retoned(const metal_surface_properties surface, const float tone, const float smoothing = 0.0F) -> metal_surface_properties {
    return with<&metal_surface_properties::roughness>(recolored(surface, surface.base.rgb * tone), metal::saturate(surface.roughness * (1.0F - smoothing)));
}

// --- [SHAPE]

struct Spread {
    float mean;
    float departure;

    auto operator()(const float draw) const -> float { return mean + departure * (2.0F * draw - 1.0F); }

    auto within(const float least, const float draw) const -> float { return metal::max((*this)(draw), least); }
};

static inline auto turned_frame(const float3 draw, const float alignment) -> metal::float3x3 {
    const float cosine = metal::mix(2.0F * draw.x - 1.0F, 1.0F, alignment);
    const float3 pole(metal::sqrt(1.0F - cosine * cosine) * bearing(math_tau * draw.y), cosine);
    const float3 aside = metal::normalize(metal::cross(metal::abs(pole.z) < M_SQRT1_2_F ? float3(0.0F, 0.0F, 1.0F) : float3(1.0F, 0.0F, 0.0F), pole));
    const float2 turn = bearing(math_tau * draw.z);
    const float3 across = metal::cross(pole, aside);
    return metal::float3x3(aside * turn.x + across * turn.y, across * turn.x - aside * turn.y, pole);
}

static inline auto particle_frame(const uint key, const float alignment) -> metal::float3x3 { return turned_frame(unit_draws(pcg(uint3(key, 3U, 0U))), alignment); }

[[gnu::noinline]] static auto particle_gauge_value(const thread Particle& particle, const float3 at) -> Gauge {
#pragma METAL fp math_mode(fast)
    constexpr float golden = 1.618033989F;
    constexpr float unit = 0.525731112F;
    constexpr metal::float3x3 rising(float3(1.0F, 0.0F, golden) * unit, float3(golden, 1.0F, 0.0F) * unit, float3(0.0F, golden, 1.0F) * unit);
    constexpr metal::float3x3 falling(float3(-1.0F, 0.0F, golden) * unit, float3(golden, -1.0F, 0.0F) * unit, float3(0.0F, golden, -1.0F) * unit);
    const float3 local = particle.shape * (at - particle.center);
    const metal::float2x3 along(rising * local, falling * local);
    const auto cut_rise = [&] {
        const metal::float4x3 cuts = metal::transpose(
            metal::float3x4(metal::unpack_unorm4x8_to_float(particle.faces.x), metal::unpack_unorm4x8_to_float(particle.faces.y), metal::unpack_unorm4x8_to_float(particle.faces.z)));
        const auto risen = [&](const float3 height_along, const float3 below, const float3 above) {
            return metal::abs(height_along) / metal::max(1.0F - metal::select(below, above, height_along > 0.0F), particle_least);
        };
        return metal::float2x3(risen(along[0], cuts[0], cuts[1]), risen(along[1], cuts[2], cuts[3]));
    };
    const metal::float2x3 rise = (particle.faces.x | particle.faces.y | particle.faces.z) != 0U ? cut_rise() : metal::float2x3(metal::abs(along[0]), metal::abs(along[1]));
    const float round = metal::length(local) + FLT_EPSILON;
    const float peak = metal::max3(round, metal::max3(rise[0].x, rise[0].y, rise[0].z), metal::max3(rise[1].x, rise[1].y, rise[1].z));
    const float inverse = 1.0F / peak;
    const metal::float2x3 weights(metal::fast::powr(rise[0] * inverse, particle.exponent), metal::fast::powr(rise[1] * inverse, particle.exponent));
    const float body = metal::fast::powr(round * inverse, particle.exponent);
    const float total = body + metal::dot(weights[0] + weights[1], float3(1.0F));
    const float level = peak * metal::fast::powr(total, 1.0F / particle.exponent);
    const metal::float2x3 rates(safe_div(weights[0], along[0]), safe_div(weights[1], along[1]));
    const float3 slope = (rates[0] * rising + rates[1] * falling + local * (body / (round * round))) / total;
    return {level, level * (slope * particle.shape)};
}

[[gnu::noinline]] static auto particle_gauge_bent(const thread Particle& particle, const float3 at) -> Dual<3> {
#pragma METAL fp math_mode(fast)
    constexpr float golden = 1.618033989F;
    constexpr float unit = 0.525731112F;
    constexpr metal::float3x3 rising(float3(1.0F, 0.0F, golden) * unit, float3(golden, 1.0F, 0.0F) * unit, float3(0.0F, golden, 1.0F) * unit);
    constexpr metal::float3x3 falling(float3(-1.0F, 0.0F, golden) * unit, float3(golden, -1.0F, 0.0F) * unit, float3(0.0F, golden, -1.0F) * unit);
    const float3 local = particle.shape * (at - particle.center);
    const metal::float2x3 along(rising * local, falling * local);
    const metal::float4x3 cuts = metal::transpose(
        metal::float3x4(metal::unpack_unorm4x8_to_float(particle.faces.x), metal::unpack_unorm4x8_to_float(particle.faces.y), metal::unpack_unorm4x8_to_float(particle.faces.z)));
    const auto risen = [&](const float3 height_along, const float3 below, const float3 above) {
        return metal::abs(height_along) / metal::max(1.0F - metal::select(below, above, height_along > 0.0F), particle_least);
    };
    const metal::float2x3 rise(risen(along[0], cuts[0], cuts[1]), risen(along[1], cuts[2], cuts[3]));
    const float round = metal::length(local) + FLT_EPSILON;
    const float peak = metal::max3(round, metal::max3(rise[0].x, rise[0].y, rise[0].z), metal::max3(rise[1].x, rise[1].y, rise[1].z));
    const float inverse = 1.0F / peak;
    const metal::float2x3 weights(metal::fast::powr(rise[0] * inverse, particle.exponent), metal::fast::powr(rise[1] * inverse, particle.exponent));
    const float body = metal::fast::powr(round * inverse, particle.exponent);
    const float total = body + metal::dot(weights[0] + weights[1], float3(1.0F));
    const float level = peak * metal::fast::powr(total, 1.0F / particle.exponent);
    const metal::float2x3 rates(safe_div(weights[0], along[0]), safe_div(weights[1], along[1]));
    const float3 radial = local / round;
    const float3 slope = (rates[0] * rising + rates[1] * falling + radial * (body / round)) / total;
    const auto squared = [](const metal::float3x3 axes, const float3 weight) { return metal::transpose(axes) * metal::float3x3(axes[0] * weight, axes[1] * weight, axes[2] * weight); };
    const metal::float3x3 flats = squared(rising, safe_div(rates[0], along[0])) + squared(falling, safe_div(rates[1], along[1]));
    const float swell = body / (round * round);
    const metal::float3x3 bulge = metal::float3x3(1.0F) * swell + Dual<3>::outer(radial, radial * (swell * (particle.exponent - 2.0F)));
    const metal::float3x3 bend = (flats * (particle.exponent - 1.0F) + bulge) * (1.0F / total) + Dual<3>::outer(slope, slope * (1.0F - particle.exponent));
    return {level, level * (slope * particle.shape), metal::transpose(particle.shape) * bend * particle.shape * level};
}

template <bool Bent>
inline auto Particle::gauge(const float3 at) const thread -> Dual<3> {
    const auto plain = [&]() -> Dual<3> {
        const Gauge value = gauge_value(at);
        return {value.value, value.slope, metal::float3x3(0.0F)};
    };
    return Bent ? particle_gauge_bent(*this, at) : plain();
}

struct Closest {
    float at;
    Gauge gauge;
};

struct Surface_column {
    float3 top;
    float3 normal;
    float depth;

    auto below(const float level) const -> float3 { return top - normal * level; }

    auto offset_squared(const float3 center) const -> float { return metal::length_squared(center - below(metal::clamp(metal::dot(top - center, normal), 0.0F, depth))); }

    auto offset(const float3 center) const -> float { return metal::sqrt(offset_squared(center)); }

    auto ellipsoid_seed(const thread Particle& body, const float limit_depth) const -> float2 {
        const float3 start = body.shape * (top - body.center);
        const float3 step = body.shape * normal;
        const float seed = limit_depth > 0.0F ? metal::clamp(safe_div(metal::dot(start, step), metal::dot(step, step)), 0.0F, limit_depth) : 0.0F;
        return {seed, metal::length(start - seed * step)};
    }

    auto ellipsoid_seed(const thread Particle& body) const -> float2 { return ellipsoid_seed(body, depth); }

    auto definitely_clears(const thread Particle& body, const float needed, const float min_local) const -> bool {
        const float gauge_scale = body.exponent >= 2.0F ? 0.999F * metal::fast::powr(1.0F + 6.0F * metal::fast::powr(3.0F, -0.5F * body.exponent), 1.0F / body.exponent) : 1.0F;
        return gauge_scale * min_local - 1.0F >= needed * body.max_grad;
    }

    auto closest_gauge_with(const thread Particle& body, const float seed, const Gauge initial) const -> Closest {
        const float slope = -metal::dot(initial.slope, normal);
        const bool fixed = depth <= 0.0F || (seed <= 0.0F && slope >= 0.0F) || (seed >= depth && slope <= 0.0F);
        const auto refined = [&]() -> Closest {
            struct Bracket {
                float low;
                float high;
                float low_slope;
                float high_slope;
                float best;
                Gauge held;
                bool done;
            };

            const float tolerance = depth * (1.0F / 128.0F);
            const Bracket first{
                slope < 0.0F ? seed : 0.0F,
                slope > 0.0F ? seed : depth,
                slope < 0.0F ? slope : -INFINITY,
                slope > 0.0F ? slope : INFINITY,
                seed,
                initial,
                metal::abs(slope) <= 1.0e-4F * metal::length(initial.slope)
            };
            const Bracket end = fold(
                Steps<particle_halvings>(),
                first,
                [&](const uint, const Bracket so) -> Bracket {
                    const float span = so.high - so.low;
                    const bool secant = metal::isfinite(so.low_slope) && metal::isfinite(so.high_slope) && so.high_slope > so.low_slope;
                    const float next = secant ? metal::clamp((so.low * so.high_slope - so.high * so.low_slope) / (so.high_slope - so.low_slope), so.low + 0.15F * span, so.high - 0.15F * span)
                                              : 0.5F * (so.low + so.high);
                    const Gauge at = body.gauge_value(below(next));
                    const float rate = -metal::dot(at.slope, normal);
                    const bool rises = rate > 0.0F;
                    const bool better = at.value < so.held.value;
                    const float next_low = rises ? so.low : next;
                    const float next_high = rises ? next : so.high;
                    return {
                        next_low,
                        next_high,
                        rises ? so.low_slope : rate,
                        rises ? rate : so.high_slope,
                        better ? next : so.best,
                        better ? at : so.held,
                        next_high - next_low <= tolerance || metal::abs(rate) <= 1.0e-4F * metal::length(at.slope)
                    };
                },
                [](const Bracket so) { return !so.done; });
            return {end.best, end.held};
        };
        return fixed ? Closest{seed, initial} : refined();
    }

    auto closest_gauge(const thread Particle& body, const float seed) const -> Closest {
        const float start = depth > 0.0F ? seed : 0.0F;
        return closest_gauge_with(body, start, body.gauge_value(below(start)));
    }

    auto crossing(const thread Particle& body, const float from) const -> float {
        struct Root {
            float at;
            bool done;
        };

        return fold(
            Steps<particle_refinements>(),
            Root{from, false},
            [&](const uint, const Root so) -> Root {
                const Gauge level = body.gauge_value(below(so.at));
                const float next = so.at + safe_div(level.value - 1.0F, metal::dot(level.slope, normal));
                return {next, metal::abs(level.value - 1.0F) < 1.0e-5F};
            },
            [](const Root so) { return !so.done; })
            .at;
    }

    auto clears_with(const thread Particle& body, const float needed, const float start, const Gauge initial) const -> bool {
        const float slope = -metal::dot(initial.slope, normal);
        const float lower = initial.value - (slope > 0.0F ? slope * start : -slope * (depth - start));
        const float threshold = needed * body.max_grad;
        const bool fixed = depth <= 0.0F || (start <= 0.0F && slope >= 0.0F) || (start >= depth && slope <= 0.0F);
        const auto refined = [&]() __attribute__((always_inline)) -> bool {
            struct Bracket {
                float low;
                float high;
                float low_val;
                float high_val;
                float low_slope;
                float high_slope;
                bool hit;
                bool done;
            };

            const float tolerance = depth * (1.0F / 128.0F);
            const Bracket first{
                slope < 0.0F ? start : 0.0F,
                slope > 0.0F ? start : depth,
                slope < 0.0F ? initial.value : INFINITY,
                slope > 0.0F ? initial.value : INFINITY,
                slope < 0.0F ? slope : -INFINITY,
                slope > 0.0F ? slope : INFINITY,
                false,
                metal::abs(slope) <= 1.0e-4F * metal::length(initial.slope)
            };
            const Bracket end = fold(
                Steps<particle_halvings>(),
                first,
                [&](const uint, const Bracket so) __attribute__((always_inline)) -> Bracket {
                    const float span = so.high - so.low;
                    const bool secant = metal::isfinite(so.low_slope) && metal::isfinite(so.high_slope) && so.high_slope > so.low_slope;
                    const float next = secant ? metal::clamp((so.low * so.high_slope - so.high * so.low_slope) / (so.high_slope - so.low_slope), so.low + 0.15F * span, so.high - 0.15F * span)
                                              : 0.5F * (so.low + so.high);
                    const Gauge at = body.gauge_value(below(next));
                    const bool hit = needed == 0.0F ? at.value < 1.0F : at.field() < needed;
                    const float rate = -metal::dot(at.slope, normal);
                    const bool rises = rate > 0.0F;
                    const float next_low = rises ? so.low : next;
                    const float next_high = rises ? next : so.high;
                    const float next_low_val = rises ? so.low_val : at.value;
                    const float next_high_val = rises ? at.value : so.high_val;
                    const float next_low_slope = rises ? so.low_slope : rate;
                    const float next_high_slope = rises ? rate : so.high_slope;
                    const bool both = metal::isfinite(next_low_slope) && metal::isfinite(next_high_slope) && next_high_slope > next_low_slope;
                    const float cut_min = both
                                              ? (next_low_val * next_high_slope - next_high_val * next_low_slope + next_low_slope * next_high_slope * (next_high - next_low))
                                                    / (next_high_slope - next_low_slope)
                                              : at.value - (rises ? rate * (next - next_low) : -rate * (next_high - next));
                    const bool cleared = cut_min - 1.0F >= threshold;
                    return {
                        next_low,
                        next_high,
                        next_low_val,
                        next_high_val,
                        next_low_slope,
                        next_high_slope,
                        hit,
                        hit || cleared || next_high - next_low <= tolerance || metal::abs(rate) <= 1.0e-4F * metal::length(at.slope)
                    };
                },
                [](const Bracket so) { return !so.done; });
            return !end.hit;
        };
        const bool initial_hit = needed == 0.0F ? initial.value < 1.0F : initial.field() < needed;
        return initial_hit ? false : lower - 1.0F >= threshold || fixed ? true : refined();
    }

    auto clears(const thread Particle& body, const float needed) const -> bool {
        const float2 hint = ellipsoid_seed(body);
        const auto checked = [&]() __attribute__((always_inline)) {
            const float start = depth > 0.0F ? hint.x : 0.0F;
            return clears_with(body, needed, start, body.gauge_value(below(start)));
        };
        return definitely_clears(body, needed, hint.y) || checked();
    }
};

// --- [GRADES]

struct Particle_grade {
    float2 sizes;
    float2 inverse_cubes;
    float pitch;
    float occupancy;
    float girth;
    float longest;
    float film;
    uint index;
    uint field;

    auto half_length(const float size) const -> float { return 0.5F * size * longest; }

    auto reach(const float size) const -> float { return half_length(size) + particle_travel * pitch; }

    auto drawn_size(const float draw, const float limit) const -> float { return draw < limit ? metal::fast::powr(metal::mix(inverse_cubes.x, inverse_cubes.y, draw / limit), -1.0F / 3.0F) : 0.0F; }
};

inline auto material_packing::coat() const -> float { return metal::min(safe_div(film, grading.sieves[0].opening), 1.0F); }

static inline auto particle_loads(const material_packing stock) -> float4 {
    struct Filled {
        float4 loads;
        float4 displaced;
    };

    const float4 shares = stock.volume * stock.grading.shares();
    const float4 openings = stock.grading.openings();
    const float coat = stock.coat();
    const float slenderness = stock.shape.flatness / stock.shape.elongation;
    const float shell = particle_blocking * (1.0F + particle_coating * coat) / (slenderness * slenderness);
    return fold(Steps<material_packing_grades>(), Filled{float4(0.0F), float4(0.0F)}, [&](const uint index, const Filled held) {
        const float4 own = float4(uint4(0U, 1U, 2U, 3U) == index);
        const float4 coarser = shares * float4(uint4(0U, 1U, 2U, 3U) < index);
        const float4 across = safe_div(float4(openings[index]), openings);
        const float open = metal::max(1.0F - metal::dot(coarser, 1.0F + 2.0F * coat * across), 1.0F - particle_crowding);
        const float wanted = shares[index] / open;
        const float parted = particle_parting * coat;
        const float thinned = metal::log(1.0F + safe_div(1.0F, 2.0F * parted, FLT_MAX));
        const float fullest = thinned * (1.0F - metal::log(1.0F + thinned) / (2.0F + thinned));
        const float crowded = fold(Steps<3U>(), 0.0F, [&](const uint, const float load) {
            const float filled = metal::min(wanted + parted * load * load, particle_crowding);
            return metal::min(safe_div(-metal::log(1.0F - filled * filled), filled), fullest);
        });
        const float blocked = metal::exp(metal::min((shell * metal::dot(coarser, across) + particle_displaced * metal::dot(held.displaced, float4(1.0F))) / open, particle_squeezed));
        return Filled{held.loads + own * crowded * blocked, held.displaced + own * shares[index] * (blocked - 1.0F)};
    }).loads;
}

static inline auto particle_grade(const material_packing stock, const float load, const uint index) -> Particle_grade {
    const material_particle_shape form = stock.shape;
    const float2 sizes(stock.grading.lower()[index], stock.grading.openings()[index]);
    const float cap = (form.facets * form.facets + form.facets_spread * form.facets_spread / 3.0F) * (3.0F - form.facets) / 4.0F;
    const float slenderness = form.flatness / form.elongation;
    const float2 cubes = sizes * sizes * sizes;
    const float mean = 3.0F * metal::log(sizes.y / sizes.x) / (1.0F / cubes.x - 1.0F / cubes.y);
    const float solid = M_PI_F / 6.0F * mean * slenderness * metal::exp(-float(particle_faces) * form.breakage * cap);
    const float occupancy = 1.0F / (1.0F + stock.segregation);
    const float pitch = metal::powr(solid * occupancy / metal::max(load, FLT_EPSILON), 1.0F / 3.0F);
    const float longest = 1.0F / Spread{.mean = form.elongation, .departure = form.elongation_spread}.within(particle_slenderest, 0.0F);
    return {sizes, 1.0F / cubes, pitch, occupancy, metal::powr(slenderness, 1.0F / 3.0F), longest, stock.coat() * sizes.y, index, branch(stock.seed, index)};
}

// --- [PLACEMENT]

struct Particle_site {
    float3 cell;
    float3 place;
    float size;
    float limit;
};

struct Shaped {
    metal::float3x3 frame;
    float3 radii;
    uint4 depths;
    float4 form;
    float breadth;
    float height;
};

struct Positioned {
    metal::float3x3 frame;
    float3 center;
    float3 radii;
    uint4 depths;
    float4 form;
    float breadth;
    float height;
};

struct Particle_window;

[[gnu::noinline]] static auto particle_separated(const thread Particle_window& window, const float3 cell, const float3 place, const float size, const float limit) -> float3;

[[gnu::noinline]] static void particle_finish(thread Particle& out, const thread Particle_window& window, const thread material_packing& stock, const thread Positioned& at);

static inline auto center_out(const uint k, const uint n, const uint c) -> uint {
    const uint left = c;
    const uint right = n - 1U - c;
    const uint span = metal::min(left, right);
    const uint step = (k + 1U) >> 1U;
    return k <= 2U * span ? ((k & 1U) != 0U ? c - step : c + step) : (left > right ? c - (k - span) : c + (k - span));
}

struct Particle_window {
    Particle_grade grade;
    Surface_column column;
    Surface_column sought;
    Lattice<3> origin;
    float3 face;
    float3 first;
    uint3 count;
    uint3 anchor;
    float margin;
    float2 richness;

    auto words(const float3 cell, const uint field) const -> uint4 { return pcg(uint4(as_type<uint3>(origin.neighbor(int3(cell))), field)); }

    auto site(const float3 cell) const -> float4 { return float4(cell, 0.0F) + unit_draws(words(cell, grade.field)); }

    auto world(const float3 place) const -> float3 { return (origin.origin + place) * grade.pitch; }

    auto occupied(const thread material_packing& stock, const float3 place) const -> float {
        return grade.occupancy * (stock.segregation > 0.0F ? 1.0F + stock.segregation * gradient_noise(world(place) / stock.patch, stock.seed) : 1.0F);
    }

    auto near(const float3 center, const float size) const -> bool {
        const float limit = grade.reach(size) + margin;
        return metal::dot(center - face, column.normal) < 0.0F && sought.offset_squared(center) < limit * limit;
    }

    auto separated(const float3 cell, const float3 place, const float size, const float limit) const thread -> float3 { return particle_separated(*this, cell, place, size, limit); }

    auto shape_of(const thread material_packing& stock, const Particle_site found) const thread -> Shaped {
        const uint4 depths = words(found.cell, ~grade.field);
        const float4 form = unit_draws(pcg(depths));
        const material_particle_shape shape = stock.shape;
        const float breadth = 0.5F * found.size;
        const float3 radii = breadth
                             * float3(1.0F / Spread{.mean = shape.elongation, .departure = shape.elongation_spread}.within(particle_slenderest, form.x),
                                 1.0F,
                                 Spread{.mean = shape.flatness, .departure = shape.flatness_spread}.within(particle_thinnest, form.y));
        const metal::float3x3 frame = particle_frame(depths.w, stock.alignment);
        const float height = metal::length(radii * (column.normal * frame));
        return {frame, radii, depths, form, breadth, height};
    }

    auto position(const Particle_site found, const thread Shaped& at) const thread -> Positioned {
        const float3 relaxed = separated(found.cell, found.place, found.size, found.limit);
        const float3 center = relaxed - column.normal * metal::max(0.0F, metal::dot(relaxed - face, column.normal) + at.height + grade.film);
        return {at.frame, center, at.radii, at.depths, at.form, at.breadth, at.height};
    }

    auto finish(thread Particle& out, const thread material_packing& stock, const thread Positioned& at) const thread -> void { particle_finish(out, *this, stock, at); }

    auto body_of(thread Particle& out, const thread material_packing& stock, const uint visit) const thread -> void {
        const Particle_site found = sited(stock, visit);
        const Positioned positioned = position(found, shape_of(stock, found));
        finish(out, stock, positioned);
    }

    auto mapped_cell(const uint3 pos) const -> float3 {
        return first + float3(center_out(pos.x, count.x, anchor.x), center_out(pos.y, count.y, anchor.y), center_out(pos.z, count.z, anchor.z));
    }

    auto cell(const uint visit) const -> float3 {
        const uint xy = count.x * count.y;
        return mapped_cell(uint3(visit % count.x, visit / count.x % count.y, visit / xy));
    }

    auto hopeful(const float3 at_cell, const Surface_column target, const float max_below, const float active_margin, const float half_diagonal, const float limit_sq) const -> bool {
        const float3 middle = world(at_cell + 0.5F);
        const auto sampled = [&] {
            const float4 found = site(at_cell);
            const float3 center = world(found.xyz);
            const float max_reach = grade.reach(grade.sizes.y) + active_margin;
            const auto sized = [&](const float dist_sq) {
                const float need_r = metal::sqrt(dist_sq) - (particle_travel * grade.pitch + active_margin);
                const float need_size = 2.0F * need_r / grade.longest;
                return need_r <= 0.0F || metal::mix(grade.inverse_cubes.x, grade.inverse_cubes.y, found.w / richness.x) * (need_size * need_size * need_size) < 1.0F;
            };
            const auto near_center = [&] {
                const float dist_sq = target.offset_squared(center);
                return dist_sq < max_reach * max_reach && (found.w >= richness.x || sized(dist_sq));
            };
            return found.w < richness.y
                   && metal::dot(center - face, column.normal) < 0.0F
                   && metal::dot(column.top - center, column.normal) < max_below
                   && near_center();
        };
        return metal::dot(middle - face, column.normal) < half_diagonal
               && metal::dot(column.top - middle, column.normal) < max_below + half_diagonal
               && target.offset_squared(middle) < limit_sq
               && sampled();
    }

    auto sited_at(const thread material_packing& stock, const float3 at_cell, const float4 found) const -> Particle_site {
        const float3 center = world(found.xyz);
        const float limit = near(center, grade.sizes.y) ? occupied(stock, found.xyz) : 0.0F;
        const float size = grade.drawn_size(found.w, limit);
        return {at_cell, found.xyz, near(center, size) ? size : 0.0F, limit};
    }

    auto sited(const thread material_packing& stock, const uint visit) const -> Particle_site {
        const float3 at_cell = cell(visit);
        return sited_at(stock, at_cell, site(at_cell));
    }

    auto batches() const -> uint { return metal::min((count.x * count.y * count.z + particle_batch - 1U) / particle_batch, particle_span * particle_span * particle_span / particle_batch); }

    auto past_z(const uint batch, const float max_below) const -> bool {
        const uint start = batch * particle_batch;
        const uint xy = count.x * count.y;
        const uint z_layer = xy > 0U ? start / xy : 0U;
        const float z_top = (origin.origin.z + first.z + float(metal::subsat(count.z, z_layer))) * grade.pitch;
        return anchor.z + 1U == count.z && column.normal.x == 0.0F && column.normal.y == 0.0F && column.normal.z > 0.0F && column.top.z - z_top >= max_below;
    }

    auto held(const uint batch, const float3 cap = float3(INFINITY, INFINITY, INFINITY)) const -> uint {
        struct Cursor {
            uint3 pos;
            uint mask;
        };

        const uint start = batch * particle_batch;
        const uint total = count.x * count.y * count.z;
        const uint length = metal::subsat(total, start);
        const uint xy = count.x * count.y;
        const uint3 origin_pos = length > 0U ? uint3(start % count.x, start / count.x % count.y, start / xy) : uint3(0U);
        const float active_margin = metal::min(margin, cap.z);
        const float active_depth = metal::min(sought.depth, cap.y + (sought.depth - column.depth));
        const Surface_column target{sought.top, sought.normal, active_depth};
        const float half_diagonal = 0.8660254F * grade.pitch;
        const float limit = grade.reach(grade.sizes.y) + active_margin + half_diagonal;
        const float limit_sq = limit * limit;
        return fold(Steps<particle_batch>(length), Cursor{origin_pos, 0U}, [&](const uint index, const Cursor so) {
            const uint mask = so.mask | uint(hopeful(mapped_cell(so.pos), target, cap.x, active_margin, half_diagonal, limit_sq)) << index;
            const bool wrap_x = so.pos.x + 1U >= count.x;
            const bool wrap_y = wrap_x && so.pos.y + 1U >= count.y;
            const uint3 next(wrap_x ? 0U : so.pos.x + 1U, wrap_y ? 0U : wrap_x ? so.pos.y + 1U : so.pos.y, wrap_y ? so.pos.z + 1U : so.pos.z);
            return Cursor{next, mask};
        }).mask;
    }
};

[[gnu::noinline]] static auto particle_separated(const thread Particle_window& window, const float3 cell, const float3 place, const float size, const float limit) -> float3 {
    const float max_gap = 0.5F * window.grade.girth * (size + window.grade.sizes.y) + window.grade.film;
    const float max_gap_cell = max_gap / window.grade.pitch;
    const float max_gap_cell_sq = max_gap_cell * max_gap_cell;
    const float inv_half_girth = 2.0F / window.grade.girth;
    const float3 rel = place - cell;
    const float size_cube = size * size * size;
    const float3 shift = fold(Steps<6U>(), float3(0.0F), [&](const uint index, const float3 sum) {
        const uint axis = index / 2U;
        const bool plus = (index % 2U) != 0U;
        const float min_axis = plus ? 1.0F - rel[axis] : rel[axis];
        const auto checked = [&] {
            const float3 step = float3(uint3(0U, 1U, 2U) == axis) * (plus ? 1.0F : -1.0F);
            const float4 beside = window.site(cell + step);
            const float3 delta = place - beside.xyz;
            const float gap_cell_sq = metal::length_squared(delta);
            const auto pushed = [&] {
                const float inv_cube = metal::mix(window.grade.inverse_cubes.x, window.grade.inverse_cubes.y, beside.w / limit);
                const float inv_gap_cell = metal::rsqrt(gap_cell_sq + FLT_MIN);
                const float gap = gap_cell_sq * inv_gap_cell * window.grade.pitch;
                const float need_other = (gap - window.grade.film) * inv_half_girth - size;
                const bool overlaps = need_other <= 0.0F || inv_cube * (need_other * need_other * need_other) < 1.0F;
                const auto nudged = [&] {
                    const float other = metal::fast::powr(inv_cube, -1.0F / 3.0F);
                    const float overlap = metal::max(0.5F * window.grade.girth * (size + other) + window.grade.film - gap, 0.0F);
                    const float other_cube = 1.0F / inv_cube;
                    return sum + delta * (overlap * other_cube * inv_gap_cell / (size_cube + other_cube));
                };
                return overlaps ? nudged() : sum;
            };
            return beside.w < limit && gap_cell_sq < max_gap_cell_sq ? pushed() : sum;
        };
        return min_axis < max_gap_cell ? checked() : sum;
    });
    return window.world(place) + shift * metal::min(1.0F, particle_travel * window.grade.pitch * metal::rsqrt(metal::length_squared(shift) + FLT_MIN));
}

[[gnu::noinline]] static void particle_finish(thread Particle& out, const thread Particle_window& window, const thread material_packing& stock, const thread Positioned& at) {
    const uint4 chances = pcg(at.depths + 1U);
    const material_particle_shape shape = stock.shape;
    const auto broken = [&](const uint depth, const uint chance) -> float4 {
        const float4 cut = shape.facets + shape.facets_spread * (2.0F * metal::unpack_unorm4x8_to_float(depth) - 1.0F);
        return metal::select(float4(0.0F), metal::saturate(cut), metal::unpack_unorm4x8_to_float(chance) < shape.breakage);
    };
    const float4 cut_x = broken(at.depths.x, chances.x);
    const float4 cut_y = broken(at.depths.y, chances.y);
    const float4 cut_z = broken(at.depths.z, chances.z);
    const float4 highest = metal::max3(cut_x, cut_y, cut_z);
    const float max_cut = metal::max(metal::max(highest.x, highest.y), metal::max(highest.z, highest.w));
    const float round = Spread{.mean = shape.roundness, .departure = shape.roundness_spread}.within(particle_thinnest, unit_draws(chances).w);
    const float exponent = 1.0F + metal::mix(M_SQRT2_F, 1.0F, round) / round;
    const float3 swollen = 1.0F / (at.radii * metal::fast::powr(1.0F + 0.5F * float(particle_faces) / (exponent + 1.0F), 1.0F / exponent));
    const float max_grad = metal::max3(swollen.x, swollen.y, swollen.z) * metal::fast::powr(exponent >= 2.0F ? 3.0F : 7.0F, 1.0F / exponent) / metal::max(1.0F - max_cut, particle_least);
    out = {
        .shape = metal::transpose(metal::float3x3(at.frame[0] * swollen.x, at.frame[1] * swollen.y, at.frame[2] * swollen.z) * turned_frame(at.form.zwx, 0.0F)),
        .center = at.center,
        .faces = uint3(metal::pack_float_to_unorm4x8(cut_x), metal::pack_float_to_unorm4x8(cut_y), metal::pack_float_to_unorm4x8(cut_z)),
        .exponent = exponent,
        .radius = at.breadth * window.grade.girth,
        .height = at.height,
        .film = window.grade.film,
        .max_grad = max_grad,
        .key = at.depths.w,
        .grade = window.grade.index
    };
}

template <uint Most, uint Hits, uint Windows, typename State, typename Open, typename DepthCap, typename Precheck, typename ShapeCheck, typename Reached, typename Step, typename Continue>
static inline auto searched(const thread material_packing& stock,
    const uint windows,
    const State initial,
    const Open open,
    const DepthCap depth_cap,
    const Precheck precheck,
    const ShapeCheck shape_check,
    const Reached reached,
    const Step step,
    const Continue keep_going) -> State {
    struct Outer {
        State state;
        uint remaining;
    };

    const auto run_window = [&](const uint window_index, const Outer outer) __attribute__((always_inline)) -> Outer {
        struct Sweep {
            State state;
            uint remaining;
            bool done;
        };

        decltype(auto) window = open(window_index);
        const uint total_batches = window.batches();
        const Sweep swept = fold(
            Steps<particle_span * particle_span * particle_span / particle_batch>(total_batches),
            Sweep{outer.state, outer.remaining, false},
            [&](const uint batch, const Sweep so) __attribute__((always_inline)) -> Sweep {
                struct Drain {
                    uint bits;
                    State state;
                    uint remaining;
                };

                const float3 cap = depth_cap(so.state, window);
                const auto run_batch = [&]() __attribute__((always_inline)) -> Sweep {
                    const uint mask = window.held(batch, cap);
                    const uint after_batch = metal::subsat(so.remaining, 1U);
                    const Drain drained = fold(
                        Steps<particle_batch>(),
                        Drain{mask, so.state, after_batch},
                        [&](const uint, const Drain cur) __attribute__((always_inline)) -> Drain {
                            const uint visit = batch * particle_batch + metal::ctz(cur.bits);
                            const uint next_bits = cur.bits & (cur.bits - 1U);
                            const uint next_rem = metal::subsat(cur.remaining, 1U);
                            const float3 at_cell = window.cell(visit);
                            const float4 raw = window.site(at_cell);
                            const Particle_site upper{at_cell, raw.xyz, window.grade.sizes.y, 0.0F};
                            const auto resolved_site = [&]() __attribute__((always_inline)) -> State {
                                const Particle_site found = window.sited_at(stock, at_cell, raw);
                                const auto built = [&]() __attribute__((always_inline)) -> State {
                                    const Shaped shaped = window.shape_of(stock, found);
                                    const auto separated_check = [&]() __attribute__((always_inline)) -> State {
                                        const Positioned positioned = window.position(found, shaped);
                                        const uint hit_mask = reached(cur.state, positioned);
                                        const auto applied = [&]() __attribute__((always_inline)) -> State {
                                            Particle body{};
                                            window.finish(body, stock, positioned);
                                            struct Folded {
                                                uint bits;
                                                State state;
                                            };

                                            return fold(
                                                Steps<Hits>(),
                                                Folded{hit_mask, cur.state},
                                                [&](const uint, const Folded at) __attribute__((always_inline)) {
                                                    return Folded{at.bits & (at.bits - 1U), step(at.state, body, visit, metal::ctz(at.bits))};
                                                },
                                                [](const Folded at) {
                                                    return at.bits != 0U;
                                                }).state;
                                        };
                                        return hit_mask != 0U ? applied() : cur.state;
                                    };
                                    return shape_check(cur.state, window, found, shaped) ? separated_check() : cur.state;
                                };
                                return found.size > 0.0F && precheck(cur.state, window, found) ? built() : cur.state;
                            };
                            const State next = precheck(cur.state, window, upper) ? resolved_site() : cur.state;
                            return {next_bits, next, next_rem};
                        },
                        [&](const Drain cur) { return cur.bits != 0U && cur.remaining > 0U && keep_going(cur.state); });
                    return {drained.state, drained.remaining, false};
                };
                return window.past_z(batch, cap.x) ? Sweep{so.state, so.remaining, true} : run_batch();
            },
            [&](const Sweep so) { return !so.done && so.remaining > 0U && keep_going(so.state); });
        return {swept.state, swept.remaining};
    };
    return fold(Steps<Windows>(windows), Outer{initial, Most}, run_window, [&](const Outer so) { return so.remaining > 0U && keep_going(so.state); }).state;
}

static inline auto particle_window(const thread material_packing& stock, const float load, const uint index, const Surface_column column, const float3 face, const float margin) -> Particle_window {
    const Particle_grade grade = particle_grade(stock, load, index);
    const float span = float(particle_span - 1U) * grade.pitch;
    const float reach = metal::min(grade.reach(grade.sizes.y) + margin, 0.5F * span);
    const float behind = metal::dot(face - column.top, column.normal);
    const float lift =
        behind < 2.0F * grade.half_length(grade.sizes.y) + grade.film + margin ? metal::clamp(behind, 0.0F, metal::min(grade.reach(grade.sizes.y) + grade.film, span - 2.0F * reach)) : 0.0F;
    const Surface_column sought{column.below(-lift), column.normal, metal::min(column.depth + lift, span - 2.0F * reach)};
    const Lattice<3> origin = lattice_at(column.top / grade.pitch);
    const float3 bottom = sought.below(sought.depth);
    const float head = metal::dot(face - sought.top, column.normal);
    const float3 perp_n = metal::sqrt(metal::max(1.0F - column.normal * column.normal, 0.0F));
    const float3 face_ref = sought.top + metal::min(head, reach) * column.normal;
    const float3 lo = metal::max(metal::min(sought.top, bottom) - reach, metal::select(float3(-INFINITY), face_ref - reach * perp_n, column.normal < 0.0F));
    const float3 hi = metal::min(metal::max(sought.top, bottom) + reach, metal::select(float3(INFINITY), face_ref + reach * perp_n, column.normal > 0.0F));
    const float3 first = metal::floor(lo / grade.pitch) - origin.origin;
    const float3 last = metal::floor(hi / grade.pitch) - origin.origin;
    const float3 middle = sought.below(0.5F * sought.depth);
    const float rich = stock.segregation > 0.0F ? gradient_noise(middle / stock.patch, stock.seed) : 0.0F;
    const float swing = particle_swing * safe_div(reach + 0.5F * sought.depth, stock.patch);
    const float2 richness = grade.occupancy * (1.0F + stock.segregation * (rich + float2(-swing, swing)));
    const uint3 count = load > 0.0F ? 1U + metal::min(uint3(metal::max(last - first, 0.0F)), particle_span - 1U) : uint3(0U);
    const uint3 anchor = metal::select(uint3(0U), uint3(metal::clamp(-first, float3(0.0F), float3(metal::subsat(count, 1U)))), count > 0U);
    return {grade, column, sought, origin, face, first, count, anchor, margin, richness};
}

// --- [EXPOSURE]

template <typename Recess, typename Obstacle>
[[gnu::noinline]] inline auto material_packing::evaluate(thread Packed& out,
    const thread Surface_location& at,
    const thread material_exposure& exposure,
    const thread Recess& recess,
    const thread Obstacle& obstacle,
    const thread Dual<2>& level) const thread -> void {
    struct Hit {
        Particle body;
        float distance = INFINITY;
        float order = INFINITY;
        float seat = 0.0F;
        float top = 0.0F;
        float loosened = 0.0F;
    };

    struct Seen {
        Hit first;
        Hit beside;
        Hit coarser;
    };

    const float3 normal = face_normal(at);
    const float pixel = at.footprint();
    const Surface_location cut{at.point + normal * level.value, at.dx + normal * level.slope.x, at.dy + normal * level.slope.y};
    const Dual<2> depth = along(recess(cut.point), at);
    const float opened = metal::max(depth.value, 0.0F);
    const Surface_column column{cut.point, normal, opened > coat() * grading.sieves[0].opening ? opened : 0.0F};
    const float3 face = at.point + normal * exposure.cut;
    const float removed = exposure.cut - level.value;
    const float4 fillets = metal::min(exposure.fillet, 0.5F * grading.openings());
    const float4 margins = metal::max(coat() * grading.openings(), fillets) + pixel;
    const float4 lower = grading.lower();
    const float4 shares = volume * grading.shares();
    const float4 loads = particle_loads(*this);
    const float4 span = pixel / lower;
    const float4 resolved = float4(shares > 0.0F) * float4(noise_visibility(span.x), noise_visibility(span.y), noise_visibility(span.z), noise_visibility(span.w));
    const float4 size = metal::max(0.5F * (grading.openings() + lower), FLT_MIN);
    const float4 behind = shares * metal::saturate((removed + opened) / size);
    constexpr float projected = 1.5F;
    const float4 shown = 1.0F - (1.0F - behind) * metal::exp(-projected * behind * opened / size);
    const float4 unresolved = shown * (1.0F - resolved);
    const auto domed = [](const float4 rise) {
        const float4 left = metal::max(1.0F - rise, particle_least);
        return metal::max(-2.0F * metal::log(left) / (1.0F - metal::min(left * left, 1.0F - FLT_EPSILON)) - 1.0F, 0.0F);
    };
    const float power = metal::dot(shown * (1.0F - resolved * resolved), domed(opened / size) + exposure.hold * domed(float4(exposure.hold)));
    const Dual<2> hidden(0.0F, float2(0.0F), metal::float2x2(0.0F), 0.0F, 0.5F * power * (metal::length_squared(at.dx) + metal::length_squared(at.dy)));
    const bool loosening = exposure.hold + exposure.hold_spread + exposure.loosening > 0.0F;

    const auto seating = [&](const thread Particle& body) { return particle_seating * body.radius + body.film; };
    const auto loosened = [&](const thread Particle& body, const float beneath) {
        const float buried = metal::saturate(0.5F - beneath / (2.0F * body.height));
        const float needed = Spread{.mean = exposure.hold, .departure = exposure.hold_spread}(unit_draws(pcg(uint3(body.key, 1U, 0U))).x);
        return buried < needed ? 1.0F : (1.0F - FLT_EPSILON) * (1.0F - metal::saturate(safe_div(buried - needed, exposure.loosening, 1.0F)));
    };

    struct Contact {
        uint visit = 0U;
        float distance = INFINITY;
        float order = INFINITY;
        float seat = 0.0F;
        float top = 0.0F;
        float loosened = 0.0F;
    };

    const auto hit = [&](const thread Particle& body, const uint visit, const float nearest, const float nearest_outline, const float loose, const thread Hit& coarser) __attribute__((always_inline)) -> Contact {
        const float seat = loose == 1.0F ? column.depth : nearest;
        const float outline = loose == 1.0F && column.depth != nearest ? body.gauge_value(column.below(column.depth)).field() : nearest_outline;
        const bool standing = loose < 1.0F && outline < 0.0F && column.depth > 0.0F;
        const auto surface_top = [&] {
            const Gauge top_gauge = body.gauge_value(cut.point);
            return top_gauge.value > 1.0F ? metal::clamp(column.crossing(body, safe_div(top_gauge.value - 1.0F, metal::dot(top_gauge.slope, normal))), 0.0F, column.depth) : 0.0F;
        };
        const float top = !standing ? seat : surface_top();
        const float distance = coarser.distance < INFINITY && outline < margins[body.grade] ? metal::max(outline, body.film - coarser.body.gauge_value(column.below(top)).field()) : outline;
        const float order = column.depth == 0.0F ? distance : standing && distance < 0.0F ? top - column.depth : metal::max(distance, -FLT_MIN);
        return {visit, distance, order, seat, top, loose};
    };
    const auto graded = [&](const uint index, const thread Seen& held) __attribute__((always_inline)) {
        struct Falling {
            Surface_column path;
            float margin = -INFINITY;
        };

        struct Best {
            float4 orders = float4(INFINITY);
            float ceiling = INFINITY;

            auto worst(const bool coarsest) const -> uint {
                const uint low = orders.y > orders.x ? 1U : 0U;
                const uint high = orders.w > orders.z ? 3U : 2U;
                return coarsest ? low : orders[high] > orders[low] ? high : low;
            }
        };

        metal::array<Contact, particle_contacts> hits;
        metal::array<Falling, particle_contacts> falling;
        const bool coarsest = index == 0U;
        const bool tighter = held.first.order < -FLT_MIN && column.depth > 0.0F;
        const Surface_column search_column = tighter ? Surface_column{column.top, column.normal, metal::max(column.depth + held.first.order, 0.0F)} : column;
        const float window_margin = held.first.order < -FLT_MIN ? 0.0F : margins[index];
        const Particle_window window = particle_window(*this, loads[index], index, search_column, face, window_margin);
        const float max_round = metal::max(shape.roundness + shape.roundness_spread, particle_thinnest);
        const float min_round = metal::max(shape.roundness - shape.roundness_spread, particle_thinnest);
        const float min_exp = 1.0F + metal::mix(M_SQRT2_F, 1.0F, max_round) / max_round;
        const float max_exp = 1.0F + metal::mix(M_SQRT2_F, 1.0F, min_round) / min_round;
        const float ratio_at_max = metal::powr((1.0F + 0.5F * float(particle_faces) / (max_exp + 1.0F)) / (1.0F + 6.0F * metal::powr(3.0F, -0.5F * max_exp)), 1.0F / max_exp) * 1.002F;
        const float swell_bound = min_exp >= 2.0F ? (max_exp <= 4.95F ? ratio_at_max : 1.08F) : metal::powr(1.0F + 0.5F * float(particle_faces) / (min_exp + 1.0F), 1.0F / min_exp);
        const float min_cos = metal::max(2.0F * alignment - 1.0F, 0.0F);
        const float nz = metal::abs(normal.z);
        const float min_dot = metal::max(nz * min_cos - metal::sqrt(metal::max(1.0F - nz * nz, 0.0F) * metal::max(1.0F - min_cos * min_cos, 0.0F)), 0.0F);
        const float max_flat = shape.flatness + shape.flatness_spread;
        const float max_vert = max_flat >= window.grade.longest
                                   ? max_flat
                                   : metal::sqrt(window.grade.longest * window.grade.longest * (1.0F - min_dot * min_dot) + max_flat * max_flat * min_dot * min_dot);
        const auto standing = [&](const Contact found) { return found.distance < margins[index] && found.order < held.first.order ? found.order : INFINITY; };
        const Best gathered = searched<particle_visits, 1U, 1U>(
            *this,
            1U,
            Best{},
            [&](const uint) -> const thread Particle_window& { return window; },
            [&](const thread Best& so, const thread Particle_window& near) -> float3 {
                const float target_order = metal::min(held.first.order, so.ceiling);
                const bool must_intersect = target_order < -FLT_MIN;
                const float active = must_intersect && column.depth > 0.0F ? metal::max(column.depth + target_order, 0.0F) : column.depth;
                const float needed = must_intersect ? 0.0F : near.margin;
                const float max_below = active + swell_bound * (0.5F * near.grade.sizes.y * max_vert) + particle_travel * near.grade.pitch + needed;
                return {max_below, active, needed};
            },
            [&](const thread Best& so, const thread Particle_window& near, const thread Particle_site& found) {
                const float target_order = metal::min(held.first.order, so.ceiling);
                const bool must_intersect = target_order < -FLT_MIN;
                const float needed = must_intersect ? 0.0F : near.margin;
                const float active_depth = must_intersect && column.depth > 0.0F ? metal::max(column.depth + target_order, 0.0F) : column.depth;
                const float travel = particle_travel * near.grade.pitch;
                const float3 approx = near.world(found.place);
                const float3 delta = approx - column.top;
                const float along = metal::dot(delta, normal);
                const float below_approx = -along;
                const float max_h = 0.5F * found.size * max_vert;
                const bool too_deep = below_approx - travel >= active_depth + swell_bound * max_h + needed;
                const float max_push = metal::max(0.0F, metal::dot(approx - face, normal) + travel + max_h + near.grade.film);
                const bool too_high = along - travel - max_push >= swell_bound * max_h + needed;
                const float past = metal::max(below_approx - active_depth, 0.0F);
                const float limit = near.grade.reach(found.size) + needed;
                return !too_deep && !too_high && metal::length_squared(delta - normal * along) + past * past < limit * limit;
            },
            [&](const thread Best& so, const thread Particle_window& near, const thread Particle_site& found, const thread Shaped& shaped) {
                const float3 approx = near.world(found.place);
                const float travel = particle_travel * near.grade.pitch;
                const float target_order = metal::min(held.first.order, so.ceiling);
                const bool must_intersect = target_order < -FLT_MIN;
                const float needed = must_intersect ? 0.0F : near.margin;
                const float active_depth = must_intersect && column.depth > 0.0F ? metal::max(column.depth + target_order, 0.0F) : column.depth;
                const float3 delta = approx - column.top;
                const float along = metal::dot(delta, normal);
                const float below_approx = -along;
                const bool too_deep = below_approx - travel >= active_depth + swell_bound * shaped.height + needed;
                const float max_push = metal::max(0.0F, metal::dot(approx - face, normal) + travel + shaped.height + near.grade.film);
                const bool too_high = along - travel - max_push >= swell_bound * shaped.height + needed;
                const float3 perp = delta - normal * along;
                const float perp_sq = metal::length_squared(perp);
                const float3 u = perp * metal::rsqrt(perp_sq + FLT_MIN);
                const float horiz_reach = swell_bound * metal::length(shaped.radii * (u * shaped.frame)) + travel + needed;
                const float past = metal::max(below_approx - active_depth, 0.0F);
                const float sphere_limit = shaped.radii.x + travel + needed;
                return !too_deep && !too_high && perp_sq < horiz_reach * horiz_reach && perp_sq + past * past < sphere_limit * sphere_limit;
            },
            [&](const thread Best& so, const thread Positioned& positioned) {
                const float target_order = metal::min(held.first.order, so.ceiling);
                const bool must_intersect = target_order < -FLT_MIN;
                const float needed = must_intersect ? 0.0F : window.margin;
                const float limit = positioned.radii.x + needed;
                const float active_depth = must_intersect && column.depth > 0.0F ? metal::max(column.depth + target_order, 0.0F) : column.depth;
                const float z_rel = metal::dot(column.top - positioned.center, normal);
                const float dz = metal::max(-z_rel, z_rel - active_depth);
                const bool missed_slab = dz >= swell_bound * positioned.height + needed;
                const auto ellipsoid_ok = [&]() __attribute__((always_inline)) {
                    const float3 inv_radii = 1.0F / (swell_bound * positioned.radii);
                    const float3 start = ((column.top - positioned.center) * positioned.frame) * inv_radii;
                    const float3 step = (normal * positioned.frame) * inv_radii;
                    const float t = active_depth > 0.0F ? metal::clamp(safe_div(metal::dot(start, step), metal::dot(step, step)), 0.0F, active_depth) : 0.0F;
                    const float min_scale = swell_bound * metal::min3(positioned.radii.x, positioned.radii.y, positioned.radii.z);
                    return (metal::length(start - t * step) - 1.0F) * min_scale < needed;
                };
                return uint(!missed_slab && column.offset_squared(positioned.center) < limit * limit && ellipsoid_ok());
            },
            [&](Best so, const thread Particle& body, const uint visit, const uint) __attribute__((always_inline)) -> Best {
                const float target_order = metal::min(held.first.order, so.ceiling);
                const bool must_intersect = target_order < -FLT_MIN;
                const float active_depth = must_intersect && column.depth > 0.0F ? metal::max(column.depth + target_order, 0.0F) : column.depth;
                const float2 cap_hint = column.ellipsoid_seed(body, active_depth);
                const float needed_margin = metal::max(must_intersect ? 0.0F : column.depth == 0.0F ? metal::min(margins[index], target_order) : margins[index], 0.0F);
                const auto evaluated = [&]() __attribute__((always_inline)) -> Best {
                    const auto resolve = [&](const Closest near_pt) __attribute__((always_inline)) -> Best {
                        const float outline = near_pt.gauge.field();
                        const auto weighed = [&]() __attribute__((always_inline)) -> Best {
                            const float below = metal::dot(cut.point - body.center, normal);
                            const float beneath = loosening ? recess(body.center).value - below : 0.0F;
                            const float loose = loosening ? loosened(body, beneath) : 0.0F;
                            const Contact candidate = hit(body, visit, near_pt.at, outline, loose, held.first);
                            const float order = standing(candidate);
                            const auto kept = [&]() __attribute__((always_inline)) -> Best {
                                const uint slot = so.worst(coarsest);
                                const float drop = loosening ? beneath : index > 0U ? recess(body.center).value - below : 0.0F;
                                hits[slot] = candidate;
                                falling[slot] = {{body.center, normal, metal::max(0.0F, drop)}, seating(body)};
                                so.orders[slot] = order;
                                so.ceiling = coarsest ? metal::max(so.orders.x, so.orders.y) : metal::max(metal::max(so.orders.x, so.orders.y), metal::max(so.orders.z, so.orders.w));
                                return so;
                            };
                            return order < so.ceiling ? kept() : so;
                        };
                        return outline < margins[index] ? weighed() : so;
                    };
                    const Gauge at_cap = body.gauge_value(column.below(cap_hint.x));
                    const float df = -metal::dot(at_cap.slope, normal);
                    const float bound = at_cap.value - (df > 0.0F ? df * cap_hint.x : -df * (active_depth - cap_hint.x));
                    const bool clears = bound - 1.0F >= needed_margin * body.max_grad;
                    const auto full = [&]() __attribute__((always_inline)) -> Best {
                        const auto run_full = [&]() __attribute__((always_inline)) -> Best {
                            const float2 full_hint = must_intersect && active_depth < column.depth ? column.ellipsoid_seed(body) : cap_hint;
                            return resolve(full_hint.x == cap_hint.x ? column.closest_gauge_with(body, cap_hint.x, at_cap) : column.closest_gauge(body, full_hint.x));
                        };
                        const bool misses_cap = must_intersect && active_depth < column.depth && at_cap.value >= 1.0F
                                                && Surface_column{column.top, column.normal, active_depth}.clears_with(body, 0.0F, cap_hint.x, at_cap);
                        return misses_cap ? so : run_full();
                    };
                    return clears ? so : full();
                };
                return column.definitely_clears(body, needed_margin, cap_hint.y) ? so : evaluated();
            },
            [&](const thread Best& so) { return !(column.depth >= FLT_MIN && so.ceiling <= -column.depth); });

        const Ranking<particle_contacts> contacts = fold(Steps<particle_contacts>(), Ranking<particle_contacts>{}, [&](const uint slot, const Ranking<particle_contacts> rank) {
            return gathered.orders[slot] < INFINITY ? rank.met(gathered.orders[slot], slot) : rank;
        });

        const auto known_blocks = [&](const Falling fall) __attribute__((always_inline)) {
            const auto hits_known = [&](const thread Hit& known) __attribute__((always_inline)) {
                return known.distance < INFINITY && !fall.path.clears(known.body, fall.margin);
            };
            return index > 0U && (hits_known(held.first) || hits_known(held.beside) || hits_known(held.coarser));
        };

        struct Bounds {
            float2 depths = float2(INFINITY, 0.0F);
            float3 lat_min = float3(INFINITY);
            float3 lat_max = float3(-INFINITY);
            uint active = 0U;
        };

        const Bounds bounds = fold(Steps<particle_contacts>(), Bounds{}, [&](const uint rank, const Bounds so) {
            const uint slot = contacts.visit(rank);
            const bool valid = contacts.order(rank) < INFINITY;
            const Falling fall = valid ? falling[slot] : Falling{};
            const bool keep = valid && !known_blocks(fall);
            const float below = keep ? metal::dot(cut.point - fall.path.top, normal) : 0.0F;
            const float3 lat = keep ? fall.path.top - column.below(below) : float3(0.0F);
            return keep ? Bounds{{metal::min(so.depths.x, below), metal::max(so.depths.y, below + fall.path.depth)}, metal::min(so.lat_min, lat), metal::max(so.lat_max, lat), so.active | (1U << rank)}
                        : so;
        });

        const auto obstructed = [&]() __attribute__((always_inline)) {
            const float3 lat_mid = 0.5F * (bounds.lat_min + bounds.lat_max);
            const float tube_margin = fold(Steps<particle_contacts>(), 0.0F, [&](const uint rank, const float held_margin) {
                const bool valid = (bounds.active >> rank & 1U) != 0U;
                const Falling fall = valid ? falling[contacts.visit(rank)] : Falling{};
                const float below = valid ? metal::dot(cut.point - fall.path.top, normal) : 0.0F;
                const float3 lat = valid ? fall.path.top - column.below(below) : float3(0.0F);
                return valid ? metal::max(held_margin, metal::length(lat - lat_mid) + fall.margin) : held_margin;
            });
            const Surface_column tube{column.below(bounds.depths.x) + lat_mid, normal, bounds.depths.y - bounds.depths.x};
            return searched<particle_clearances, particle_contacts, material_packing_grades - 1U>(
                *this,
                index,
                0U,
                [&](const uint wider) { return particle_window(*this, shares[wider] > 0.0F ? loads[wider] : 0.0F, wider, tube, face, tube_margin); },
                [&](const uint, const thread Particle_window& near) -> float3 {
                    return {tube.depth + swell_bound * (0.5F * near.grade.sizes.y * max_vert) + particle_travel * near.grade.pitch + tube_margin, INFINITY, INFINITY};
                },
                [&](const uint blocked, const thread Particle_window& near, const thread Particle_site& found) {
                    const float3 approx = near.world(found.place);
                    const float travel = particle_travel * near.grade.pitch;
                    const float reach = near.grade.reach(found.size);
                    const float max_h = 0.5F * found.size * max_vert;
                    const float max_push = metal::max(0.0F, metal::dot(approx - face, normal) + travel + max_h + near.grade.film);
                    return fold(Steps<particle_contacts>(), false, [&](const uint rank, const bool any) {
                        const bool open = (bounds.active >> rank & 1U) != 0U && (blocked >> rank & 1U) == 0U;
                        const Falling fall = open ? falling[contacts.visit(rank)] : Falling{};
                        const float3 delta = approx - fall.path.top;
                        const float along = metal::dot(delta, normal);
                        const float below_approx = -along;
                        const bool too_deep = below_approx - travel >= fall.path.depth + swell_bound * max_h + fall.margin;
                        const bool too_high = along - travel - max_push >= swell_bound * max_h + fall.margin;
                        const float past = metal::max(below_approx - fall.path.depth, 0.0F);
                        const float limit = reach + fall.margin;
                        return any || (open && !too_deep && !too_high && metal::length_squared(delta - normal * along) + past * past < limit * limit);
                    });
                },
                [&](const uint blocked, const thread Particle_window& near, const thread Particle_site& found, const thread Shaped& shaped) {
                    const float3 approx = near.world(found.place);
                    const float travel = particle_travel * near.grade.pitch;
                    const float reach = shaped.radii.x + travel;
                    const float max_push = metal::max(0.0F, metal::dot(approx - face, normal) + travel + shaped.height + near.grade.film);
                    return fold(Steps<particle_contacts>(), false, [&](const uint rank, const bool any) {
                        const bool open = (bounds.active >> rank & 1U) != 0U && (blocked >> rank & 1U) == 0U;
                        const Falling fall = open ? falling[contacts.visit(rank)] : Falling{};
                        const float3 delta = approx - fall.path.top;
                        const float along = metal::dot(delta, normal);
                        const float below_approx = -along;
                        const bool too_deep = below_approx - travel >= fall.path.depth + swell_bound * shaped.height + fall.margin;
                        const bool too_high = along - travel - max_push >= swell_bound * shaped.height + fall.margin;
                        const float3 perp = delta - normal * along;
                        const float perp_sq = metal::length_squared(perp);
                        const float3 u = perp * metal::rsqrt(perp_sq + FLT_MIN);
                        const float horiz_limit = swell_bound * metal::length(shaped.radii * (u * shaped.frame)) + travel + fall.margin;
                        const float past = metal::max(below_approx - fall.path.depth, 0.0F);
                        const float limit = reach + fall.margin;
                        return any || (open && !too_deep && !too_high && perp_sq < horiz_limit * horiz_limit && perp_sq + past * past < limit * limit);
                    });
                },
                [&](const uint blocked, const thread Positioned& positioned) {
                    const float3 inv_radii = 1.0F / (swell_bound * positioned.radii);
                    const float3 step = (normal * positioned.frame) * inv_radii;
                    const float step_sq = metal::dot(step, step);
                    const float min_scale = swell_bound * metal::min3(positioned.radii.x, positioned.radii.y, positioned.radii.z);
                    return fold(Steps<particle_contacts>(), 0U, [&](const uint rank, const uint mask) {
                        const bool open = (bounds.active >> rank & 1U) != 0U && (blocked >> rank & 1U) == 0U;
                        const Falling fall = open ? falling[contacts.visit(rank)] : Falling{};
                        const float z_rel = metal::dot(fall.path.top - positioned.center, normal);
                        const float dz = metal::max(-z_rel, z_rel - fall.path.depth);
                        const float limit = positioned.radii.x + fall.margin;
                        const auto ellipsoid_may_hit = [&]() __attribute__((always_inline)) {
                            const float3 start = ((fall.path.top - positioned.center) * positioned.frame) * inv_radii;
                            const float t = fall.path.depth > 0.0F ? metal::clamp(safe_div(metal::dot(start, step), step_sq), 0.0F, fall.path.depth) : 0.0F;
                            return (metal::length(start - t * step) - 1.0F) * min_scale < fall.margin;
                        };
                        return mask
                               | uint(open && dz < swell_bound * positioned.height + fall.margin && fall.path.offset_squared(positioned.center) < limit * limit && ellipsoid_may_hit()) << rank;
                    });
                },
                [&](const uint blocked, const thread Particle& body, const uint, const uint rank) __attribute__((always_inline)) {
                    const Falling fall = falling[contacts.visit(rank)];
                    return blocked | uint(!fall.path.clears(body, fall.margin)) << rank;
                },
                [&](const uint blocked) { return (blocked & bounds.active) != bounds.active; });
        };
        const uint blocked = index > 0U && bounds.active != 0U ? obstructed() : 0U;
        const uint open_ranks = bounds.active & ~blocked;
        const auto materialized = [&](const Contact found) -> Hit {
            Hit made{{}, found.distance, found.order, found.seat, found.top, found.loosened};
            window.body_of(made.body, *this, found.visit);
            return made;
        };
        const auto chosen = [&]() -> Seen {
            const uint rest = open_ranks & (open_ranks - 1U);
            return {materialized(hits[contacts.visit(metal::ctz(open_ranks))]), rest != 0U ? materialized(hits[contacts.visit(metal::ctz(rest))]) : Hit{}, held.first};
        };
        return open_ranks != 0U ? chosen() : held;
    };
    const bool exposed = removed > 0.0F || column.depth > 0.0F;
    const auto open = [&](const thread Seen& held) { return column.depth >= FLT_MIN ? held.first.order > -column.depth : held.first.distance > -2.0F * pixel; };
    const Seen seen = fold(Steps<material_packing_grades>(), Seen{}, [&](const uint index, const Seen held) { return exposed && resolved[index] > 0.0F ? graded(index, held) : held; }, open);

    const auto met = [&]() -> Packed {
        const thread Particle& body = seen.first.body;
        const bool lost = seen.first.loosened == 1.0F;
        const float crack = lost ? 0.0F : seen.first.loosened * exposure.gap;
        const float3 touch = column.below(seen.first.top);
        const Dual<3> outline = body.field<true>(column.below(seen.first.seat));
        const Dual<3> own = seen.first.top == seen.first.seat ? outline : body.field<true>(touch);
        const auto parted = [&](const thread Hit& other, const float part) {
            const thread Particle& next = other.body;
            return other.distance < INFINITY ? own * (1.0F - part) - next.field<true>(touch) * part + body.film * part : Dual<3>(-FLT_MAX);
        };
        const Dual<3> bounds = max(max(outline, parted(seen.beside, 0.5F)), parted(seen.coarser, 1.0F));
        const float rounding = 4.0F * seating(body);
        const Dual<3> wall = max(body.film - obstacle(touch), bounds - rounding);
        const Dual<3> meeting = max(1.0F - abs(bounds - wall) * (1.0F / rounding), 0.0F);
        const Dual<2> edge = along(max(bounds, wall) + squared(meeting) * (0.25F * rounding), cut) + crack;
        const float bottom = metal::max(column.depth, metal::dot(cut.point - body.center, normal) + body.height);
        const float floor = lost ? metal::clamp(column.crossing(body, bottom), column.depth, bottom) : seen.first.top;
        const auto surface = [&]() -> Dual<2> {
            const Dual<3> skin = body.gauge<true>(column.below(floor));
            const float upright = metal::dot(skin.slope, normal);
            const float leaning = metal::copysign(metal::max(metal::abs(upright), metal::length(skin.slope) * metal::min(1.0F, pixel / body.radius)), upright);
            const float2 rise = -cut.differential(skin.slope) / leaning;
            return {-floor, rise, along(skin, cut.dx + normal * rise.x, cut.dy + normal * rise.y).curvature * (-1.0F / leaning)};
        };
        const Dual<2> top = floor > 0.0F ? surface() : Dual<2>();
        const float fillet = fillets[body.grade];
        const Dual<2> climb = saturate(1.0F - max(edge, 0.0F) * safe_div(1.0F, fillet));
        const Dual<2> climbed = fillet > 0.0F ? min(squared(climb) * (fillet * (1.0F - seen.first.loosened)) - depth, max(-depth, 0.0F)) : -depth;
        const Dual<2> groove = crack > 0.0F ? max(min(edge, crack - edge), 0.0F) * 2.0F : Dual<2>();
        const Dual<2> share = coverage(edge) * resolved[body.grade];
        const float3 apart = (unit_draws(pcg(uint3(body.key, 2U, 0U))) - 0.5F) * (body.radius * float(1U << 10U));
        return {
            .edge = edge,
            .share = share,
            .relief = mix(climbed, top, share) - groove + hidden,
            .stock = metal::transpose(particle_frame(body.key, alignment))
                     * Surface_location{cut.point + normal * top.value - body.center + apart, cut.dx + normal * top.slope.x, cut.dy + normal * top.slope.y},
            .unresolved = unresolved,
            .loosened = seen.first.loosened,
            .grade = body.grade,
            .element = body.key
        };
    };
    out = seen.first.distance < INFINITY ? met() : Packed{.edge = FLT_MAX, .relief = hidden - depth, .stock = cut, .unresolved = unresolved};
}

template <typename Recess, typename Obstacle>
inline auto material_packing::operator()(const Surface_location at, const material_exposure exposure, const Recess recess, const Obstacle obstacle, const Dual<2> level) const -> Packed {
    const material_packing self = *this;
    const Surface_location at_copy = at;
    const material_exposure exposure_copy = exposure;
    const Recess recess_copy = recess;
    const Obstacle obstacle_copy = obstacle;
    const Dual<2> level_copy = level;
    Packed out{};
    self.evaluate(out, at_copy, exposure_copy, recess_copy, obstacle_copy, level_copy);
    return out;
}

inline auto material_packing::pores(const Surface_location at) const -> Packed {
    return volume > 0.0F ? (*this)(at, material_exposure{.cut = grading.sieves[0].opening, .hold = 1.0F}, level_recess(0.0F), unobstructed) : Packed{.edge = FLT_MAX, .stock = at};
}

// --- [SUBSTANCE]

static inline auto beside(const material_constituent first, const material_constituent second, const float share) -> material_constituent {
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

static inline auto beside(const material_particle_kind first, const material_particle_kind second, const float share) -> material_particle_kind {
    const float clarity = metal::mix(first.clarity, second.clarity, share);
    const float through = safe_div(share * second.clarity, clarity);
    return {
        .body = beside(first.body, second.body, share),
        .clear = metal::mix(float3(first.clear), float3(second.clear), through),
        .clarity = clarity,
        .depth = metal::mix(first.depth, second.depth, through)
    };
}

static inline auto surfaced(const material_particle_kind stone) -> metal_surface_properties {
    return with<&metal_surface_properties::transmission, &metal_surface_properties::transmission_depth>(surfaced(stone.body), float4(float3(stone.clear), stone.clarity), stone.depth);
}

inline auto material_aggregate::weight(const uint index) const -> float4 { return parts[index].share * metal::exp(parts[index].fining * float4(0.0F, 1.0F, 2.0F, 3.0F)); }

inline auto material_aggregate::weight() const -> float4 {
    return fold(Steps<material_particle_kinds>(), float4(0.0F), [&](const uint index, const float4 sum) { return sum + weight(index); });
}

inline auto material_aggregate::kind(const Packed found) const -> material_particle_kind {
    struct Lot {
        float total;
        uint index;
    };

    return parts[fold(Steps<material_particle_kinds>(),
                     Lot{0.0F, 0U},
                     [&](const uint index, const Lot held) {
                         const float part = weight(index)[found.grade];
                         const float total = held.total + part;
                         return Lot{total, unit_draws(pcg(uint3(found.element, index, 4U))).x * total < part ? index : held.index};
                     })
                     .index]
        .kind;
}

inline auto material_aggregate::surface(const Packed found) const -> metal_surface_properties {
    constexpr float hurst = 0.7F;
    constexpr float ductility = 0.6F;
    constexpr float2 plates(0.6F, 1.4F);
    const material_particle_kind stone = kind(found);
    const uint4 words = pcg(uint4(found.element, 5U, 6U, 7U));
    const float4 draw = unit_draws(words);
    const auto figured = [&] {
        const Surface_location at = found.stock * (1.0F / (stone.pitch * float3(stone.stretch, 1.0F, 1.0F)));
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

inline auto material_aggregate::mean(const float4 share) const -> material_particle_kind {
    struct Sum {
        material_particle_kind kind;
        float weight;
    };

    const float4 total = weight();
    return fold(Steps<material_particle_kinds>(), Sum{{}, 0.0F}, [&](const uint index, const Sum held) {
        const material_particle_kind stone = parts[index].kind;
        const float part = metal::dot(share, safe_div(weight(index), total));
        const float sum = held.weight + part;
        const float figured = stone.pitch > 0.0F ? stone.clouding : 0.0F;
        const auto plain = with<&material_particle_kind::body>(stone, beside(stone.body, stone.figure, figured));
        return Sum{beside(held.kind, plain, safe_div(part, sum)), sum};
    }).kind;
}

template <typename Recess, typename Obstacle, typename Finish>
inline auto material_aggregate::operator()(
    const Surface_state binder, const Surface_location at, const material_exposure exposure, const Recess recess, const Obstacle obstacle, const Finish finish, const Dual<2> level) const
    -> Surface_state {
    material_packing poured = packing;
    poured.volume *= float(metal::any(weight() > 0.0F));
    const Packed found = poured(at, exposure, recess, obstacle, level);
    const auto sanded = [&] {
        const material_particle_kind fines = mean(found.unresolved);
        return binder.replaced(finish(surfaced(fines)), found.fine(), 1U).raised(found.fine() * fines.body.relief);
    };
    const Surface_state filled = found.fine() > 0.0F ? sanded() : binder;
    const auto stony = [&] {
        const metal_surface_properties stone = finish(surface(found));
        return filled.replaced(stone, found.share, 2U + found.grade).with<&Surface_state::element, &Surface_state::edge>(found.element, found.edge).raised(found.share * kind(found).body.relief);
    };
    return (found.share.value > 0.0F && !found.lost() ? stony() : filled).raised(found.relief);
}

#endif
