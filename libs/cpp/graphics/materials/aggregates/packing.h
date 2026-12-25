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
constexpr constant uint particle_contenders = 16U;
constexpr constant uint particle_visits = 160U;
constexpr constant uint particle_clearances = 224U;
constexpr constant uint particle_halvings = 7U;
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

struct Particle {
    metal::float3x3 shape;
    float3 center;
    uint3 faces;
    float exponent;
    float radius;
    float reach;
    float height;
    float film;
    uint key;
    uint grade;

    template <bool Bent = false>
    auto gauge(const float3 at) const -> Dual<3>;

    template <bool Bent = false>
    auto field(const float3 at) const -> Dual<3> {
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

struct Unobstructed {
    auto operator()(const float3) const -> Dual<3> { return Dual<3>(FLT_MAX); }
};

constexpr constant Unobstructed unobstructed{};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto level_recess(const float depth) {
    return [depth](const float3) { return Dual<3>(depth); };
}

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

template <bool Bent>
inline auto Particle::gauge(const float3 at) const -> Dual<3> {
#pragma METAL fp math_mode(fast)
    constexpr float golden = 1.618033989F;
    constexpr float unit = 0.525731112F;
    constexpr metal::float3x3 rising(float3(1.0F, 0.0F, golden) * unit, float3(golden, 1.0F, 0.0F) * unit, float3(0.0F, golden, 1.0F) * unit);
    constexpr metal::float3x3 falling(float3(-1.0F, 0.0F, golden) * unit, float3(golden, -1.0F, 0.0F) * unit, float3(0.0F, golden, -1.0F) * unit);
    const float3 local = shape * (at - center);
    const metal::float2x3 along(rising * local, falling * local);
    const metal::float4x3 cuts = metal::transpose(metal::float3x4(metal::unpack_unorm4x8_to_float(faces.x), metal::unpack_unorm4x8_to_float(faces.y), metal::unpack_unorm4x8_to_float(faces.z)));
    const auto risen = [&](const float3 height_along, const float3 below, const float3 above) {
        return metal::abs(height_along) / metal::max(1.0F - metal::select(below, above, height_along > 0.0F), particle_least);
    };
    const metal::float2x3 rise(risen(along[0], cuts[0], cuts[1]), risen(along[1], cuts[2], cuts[3]));
    const float round = metal::length(local) + FLT_EPSILON;
    const float peak = metal::max3(round, metal::max3(rise[0].x, rise[0].y, rise[0].z), metal::max3(rise[1].x, rise[1].y, rise[1].z));
    const metal::float2x3 weights(metal::fast::powr(rise[0] / peak, exponent), metal::fast::powr(rise[1] / peak, exponent));
    const float body = metal::fast::powr(round / peak, exponent);
    const float total = body + metal::dot(weights[0] + weights[1], float3(1.0F));
    const float level = peak * metal::fast::powr(total, 1.0F / exponent);
    const metal::float2x3 rates(safe_div(weights[0], along[0]), safe_div(weights[1], along[1]));
    const float3 radial = local / round;
    const float3 slope = (rates[0] * rising + rates[1] * falling + radial * (body / round)) / total;
    const auto bend = [&] {
        const auto squared = [](const metal::float3x3 axes, const float3 weight) { return metal::transpose(axes) * metal::float3x3(axes[0] * weight, axes[1] * weight, axes[2] * weight); };
        const metal::float3x3 flats = squared(rising, safe_div(rates[0], along[0])) + squared(falling, safe_div(rates[1], along[1]));
        const float swell = body / (round * round);
        const metal::float3x3 bulge = metal::float3x3(1.0F) * swell + Dual<3>::outer(radial, radial * (swell * (exponent - 2.0F)));
        return (flats * (exponent - 1.0F) + bulge) * (1.0F / total) + Dual<3>::outer(slope, slope * (1.0F - exponent));
    };
    return {level, level * (slope * shape), Bent ? metal::transpose(shape) * bend() * shape * level : metal::float3x3(0.0F)};
}

struct Surface_column {
    float3 top;
    float3 normal;
    float depth;

    auto below(const float level) const -> float3 { return top - normal * level; }

    auto offset(const float3 center) const -> float { return metal::length(center - below(metal::clamp(metal::dot(top - center, normal), 0.0F, depth))); }

    auto closest(const Particle body) const -> float {
        const float2 span = fold(Steps<particle_halvings>(depth > 0.0F ? particle_halvings : 0U), float2(0.0F, depth), [&](const uint, const float2 held) {
            const float middle = 0.5F * (held.x + held.y);
            return metal::dot(body.gauge(below(middle)).slope, normal) > 0.0F ? float2(middle, held.y) : float2(held.x, middle);
        });
        return 0.5F * (span.x + span.y);
    }

    auto crossing(const Particle body, const float from) const -> float {
        return fold(Steps<particle_refinements>(), from, [&](const uint, const float at) {
            const Dual<3> level = body.gauge(below(at));
            return at + safe_div(level.value - 1.0F, metal::dot(level.slope, normal));
        });
    }

    auto clears(const Particle body, const float needed) const -> bool { return body.field(below(closest(body))).value >= needed; }
};

// --- [GRADES]

struct Particle_grade {
    float2 sizes;
    float pitch;
    float occupancy;
    float girth;
    float longest;
    float film;
    uint index;
    uint field;

    auto half_length(const float size) const -> float { return 0.5F * size * longest; }

    auto reach(const float size) const -> float { return half_length(size) + particle_travel * pitch; }

    auto drawn_size(const float draw, const float limit) const -> float {
        const float2 inverse = 1.0F / (sizes * sizes * sizes);
        return draw < limit ? metal::powr(metal::mix(inverse.x, inverse.y, draw / limit), -1.0F / 3.0F) : 0.0F;
    }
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
    return {sizes, pitch, occupancy, metal::powr(slenderness, 1.0F / 3.0F), longest, stock.coat() * sizes.y, index, branch(stock.seed, index)};
}

// --- [PLACEMENT]

struct Particle_site {
    float3 cell;
    float3 place;
    float size;
    float limit;
};

struct Particle_window {
    material_packing stock;
    Particle_grade grade;
    Surface_column column;
    Surface_column sought;
    Lattice<3> origin;
    float3 face;
    float3 first;
    uint3 count;
    float margin;
    float2 richness;

    auto words(const float3 cell, const uint field) const -> uint4 { return pcg(uint4(as_type<uint3>(origin.neighbor(int3(cell))), field)); }

    auto site(const float3 cell) const -> float4 { return float4(cell, 0.0F) + unit_draws(words(cell, grade.field)); }

    auto world(const float3 place) const -> float3 { return (origin.origin + place) * grade.pitch; }

    auto occupied(const float3 place) const -> float { return grade.occupancy * (stock.segregation > 0.0F ? 1.0F + stock.segregation * gradient_noise(world(place) / stock.patch, stock.seed) : 1.0F); }

    auto near(const float3 center, const float size) const -> bool { return metal::dot(center - face, column.normal) < 0.0F && sought.offset(center) < grade.reach(size) + margin; }

    auto separated(const float3 cell, const float3 place, const float size, const float limit) const -> float3 {
        const float3 shift = fold(Steps<6U>(), float3(0.0F), [&](const uint index, const float3 sum) {
            const float3 step = float3(uint3(0U, 1U, 2U) == index / 2U) * (2.0F * float(index % 2U) - 1.0F);
            const float4 beside = site(cell + step);
            const float other = grade.drawn_size(beside.w, limit);
            const float3 apart = (place - beside.xyz) * grade.pitch;
            const float gap = metal::length(apart);
            const float overlap = metal::max(0.5F * grade.girth * (size + other) + grade.film - gap, 0.0F);
            const float2 mass(size * size * size, other * other * other);
            return sum + apart * safe_div(overlap * mass.y, (mass.x + mass.y) * gap);
        });
        return world(place) + shift * metal::min(1.0F, particle_travel * grade.pitch * metal::rsqrt(metal::length_squared(shift) + FLT_MIN));
    }

    auto placed(const float3 cell, const float3 relaxed, const float size) const -> Particle {
        const uint4 depths = words(cell, ~grade.field);
        const uint4 chances = pcg(depths + 1U);
        const float4 form = unit_draws(pcg(depths));
        const material_particle_shape shape = stock.shape;
        const float breadth = 0.5F * size;
        const float3 radii = breadth
                             * float3(1.0F / Spread{.mean = shape.elongation, .departure = shape.elongation_spread}.within(particle_slenderest, form.x),
                                 1.0F,
                                 Spread{.mean = shape.flatness, .departure = shape.flatness_spread}.within(particle_thinnest, form.y));
        const metal::float3x3 frame = particle_frame(depths.w, stock.alignment);
        const auto broken = [&](const uint depth, const uint chance) {
            const float4 cut = shape.facets + shape.facets_spread * (2.0F * metal::unpack_unorm4x8_to_float(depth) - 1.0F);
            return metal::pack_float_to_unorm4x8(metal::select(float4(0.0F), cut, metal::unpack_unorm4x8_to_float(chance) < shape.breakage));
        };
        const float round = Spread{.mean = shape.roundness, .departure = shape.roundness_spread}.within(particle_thinnest, unit_draws(chances).w);
        const float exponent = 1.0F + metal::mix(M_SQRT2_F, 1.0F, round) / round;
        const float3 swollen = 1.0F / (radii * metal::powr(1.0F + 0.5F * float(particle_faces) / (exponent + 1.0F), 1.0F / exponent));
        const float height = metal::length(radii * (column.normal * frame));
        return {
            .shape = metal::transpose(metal::float3x3(frame[0] * swollen.x, frame[1] * swollen.y, frame[2] * swollen.z) * turned_frame(form.zwx, 0.0F)),
            .center = relaxed - column.normal * metal::max(0.0F, metal::dot(relaxed - face, column.normal) + height + grade.film),
            .faces = uint3(broken(depths.x, chances.x), broken(depths.y, chances.y), broken(depths.z, chances.z)),
            .exponent = exponent,
            .radius = breadth * grade.girth,
            .reach = radii.x,
            .height = height,
            .film = grade.film,
            .key = depths.w,
            .grade = grade.index
        };
    }

    auto cell(const uint visit) const -> float3 { return first + float3(uint3(visit % count.x, visit / count.x % count.y, visit / (count.x * count.y))); }

    auto hopeful(const uint visit) const -> bool {
        const float4 found = site(cell(visit));
        return found.w < richness.y && near(world(found.xyz), found.w < richness.x ? grade.drawn_size(found.w, richness.x) : grade.sizes.y);
    }

    auto sited(const uint visit) const -> Particle_site {
        const float3 cell = this->cell(visit);
        const float4 found = site(cell);
        const float3 center = world(found.xyz);
        const float limit = near(center, grade.sizes.y) ? occupied(found.xyz) : 0.0F;
        const float size = grade.drawn_size(found.w, limit);
        return {cell, found.xyz, near(center, size) ? size : 0.0F, limit};
    }

    auto batches() const -> uint { return metal::min((count.x * count.y * count.z + particle_batch - 1U) / particle_batch, particle_span * particle_span * particle_span / particle_batch); }

    auto held(const uint batch) const -> uint {
        const uint start = batch * particle_batch;
        return fold(Steps<particle_batch>(metal::subsat(count.x * count.y * count.z, start)), 0U, [&](const uint index, const uint mask) { return mask | uint(hopeful(start + index)) << index; });
    }

    auto body(const Particle_site found) const -> Particle { return placed(found.cell, separated(found.cell, found.place, found.size, found.limit), found.size); }
};

template <uint Most, typename State, typename Open, typename Reached, typename Step>
static inline auto searched(const Steps<Most> budget, const uint windows, const State initial, const Open open, const Reached reached, const Step step) -> State {
    struct Search {
        Particle_window window;
        Particle body;
        uint opened;
        uint batch;
        uint waiting;
        uint visit;
        uint touched;
        State state;

        auto pending() const -> bool { return (waiting | touched) != 0U || batch < window.batches(); }
    };

    return fold(
        budget,
        Search{open(0U), {}, 1U, 0U, 0U, 0U, 0U, initial},
        [&](const uint, const Search so) {
            const auto met = [&]() __attribute__((always_inline)) {
                return with<&Search::touched, &Search::state>(so, so.touched & (so.touched - 1U), step(so.state, so.body, so.visit, metal::ctz(so.touched)));
            };
            const auto placed = [&]() __attribute__((always_inline)) {
                const uint visit = (so.batch - 1U) * particle_batch + metal::ctz(so.waiting);
                const Particle_site found = so.window.sited(visit);
                const Particle body = so.window.body(found);
                return with<&Search::body, &Search::waiting, &Search::visit, &Search::touched>(so, body, so.waiting & (so.waiting - 1U), visit, found.size > 0.0F ? reached(so.state, body) : 0U);
            };
            const auto gathered = [&]() __attribute__((always_inline)) { return with<&Search::batch, &Search::waiting>(so, so.batch + 1U, so.window.held(so.batch)); };
            const auto entered = [&]() __attribute__((always_inline)) { return with<&Search::window, &Search::opened, &Search::batch>(so, open(so.opened), so.opened + 1U, 0U); };
            return so.touched != 0U ? met() : so.waiting != 0U ? placed() : so.batch < so.window.batches() ? gathered() : entered();
        },
        [&](const Search so) { return so.pending() || so.opened < windows; })
        .state;
}

static inline auto particle_window(const material_packing stock, const float load, const uint index, const Surface_column column, const float3 face, const float margin) -> Particle_window {
    const Particle_grade grade = particle_grade(stock, load, index);
    const float span = float(particle_span - 1U) * grade.pitch;
    const float reach = metal::min(grade.reach(grade.sizes.y) + margin, 0.5F * span);
    const float behind = metal::dot(face - column.top, column.normal);
    const float lift =
        behind < 2.0F * grade.half_length(grade.sizes.y) + grade.film + margin ? metal::clamp(behind, 0.0F, metal::min(grade.reach(grade.sizes.y) + grade.film, span - 2.0F * reach)) : 0.0F;
    const Surface_column sought{column.below(-lift), column.normal, metal::min(column.depth + lift, span - 2.0F * reach)};
    const Lattice<3> origin = lattice_at(column.top / grade.pitch);
    const float3 bottom = sought.below(sought.depth);
    const float3 first = metal::floor((metal::min(sought.top, bottom) - reach) / grade.pitch) - origin.origin;
    const float3 last = metal::floor((metal::max(sought.top, bottom) + reach) / grade.pitch) - origin.origin;
    const float3 middle = sought.below(0.5F * sought.depth);
    const float rich = stock.segregation > 0.0F ? gradient_noise(middle / stock.patch, stock.seed) : 0.0F;
    const float swing = particle_swing * safe_div(reach + 0.5F * sought.depth, stock.patch);
    const float2 richness = grade.occupancy * (1.0F + stock.segregation * (rich + float2(-swing, swing)));
    return {stock, grade, column, sought, origin, face, first, 1U + metal::min(uint3(metal::max(last - first, 0.0F)), particle_span - 1U), margin, richness};
}

// --- [EXPOSURE]

template <typename Recess, typename Obstacle>
inline auto material_packing::operator()(const Surface_location at, const material_exposure exposure, const Recess recess, const Obstacle obstacle, const Dual<2> level) const -> Packed {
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

    const auto seating = [&](const Particle body) { return particle_seating * body.radius + body.film; };
    const auto loosened = [&](const Particle body, const float beneath) {
        const float buried = metal::saturate(0.5F - beneath / (2.0F * body.height));
        const float needed = Spread{.mean = exposure.hold, .departure = exposure.hold_spread}(unit_draws(pcg(uint3(body.key, 1U, 0U))).x);
        return buried < needed ? 1.0F : (1.0F - FLT_EPSILON) * (1.0F - metal::saturate(safe_div(buried - needed, exposure.loosening, 1.0F)));
    };
    const auto hit = [&](const Particle body, const float nearest, const float loose, const Hit coarser) __attribute__((always_inline)) -> Hit {
        const float seat = loose == 1.0F ? column.depth : nearest;
        const float outline = body.field(column.below(seat)).value;
        const bool standing = loose < 1.0F && outline < 0.0F && column.depth > 0.0F;
        const float top = !standing ? seat : body.gauge(cut.point).value > 1.0F ? metal::clamp(column.crossing(body, 0.0F), 0.0F, column.depth) : 0.0F;
        const float distance = coarser.distance < INFINITY && outline < margins[body.grade] ? metal::max(outline, body.film - coarser.body.field(column.below(top)).value) : outline;
        const float order = column.depth == 0.0F ? distance : standing && distance < 0.0F ? top - column.depth : metal::max(distance, -FLT_MIN);
        return {body, distance, order, seat, top, loose};
    };
    const auto graded = [&](const uint index, const Seen held) __attribute__((always_inline)) {
        struct Falling {
            Surface_column path;
            float margin = -INFINITY;
        };

        struct Settled {
            Ranking<particle_contacts> contacts;
            float2 depths = float2(INFINITY, 0.0F);
            float margin = 0.0F;
        };

        const Particle_window window = particle_window(*this, loads[index], index, column, face, margins[index]);
        const auto standing = [&](const Hit found) { return found.distance < margins[index] && found.order < held.first.order ? found.order : INFINITY; };
        const Ranking<particle_contenders> contenders = searched(
            Steps<particle_visits>(),
            1U,
            Ranking<particle_contenders>{},
            [&](const uint) { return window; },
            [&](const Ranking<particle_contenders>, const Particle body) { return uint(column.offset(body.center) < body.reach + window.margin); },
            [&](const Ranking<particle_contenders> so, const Particle body, const uint visit, const uint) __attribute__((always_inline)) {
                const float firm = standing(hit(body, column.closest(body), 0.0F, held.first));
                return so.met(loosening && column.depth > 0.0F ? metal::min(firm, standing(hit(body, column.depth, 1.0F, held.first))) : firm, visit);
            });
        metal::array<Hit, particle_contenders> hits;
        metal::array<Falling, particle_contenders> falling;
        const Settled settled = fold(Steps<particle_contenders>(), Settled{}, [&](const uint rank, const Settled so) {
            const auto weighed = [&]() __attribute__((always_inline)) {
                const Particle body = window.body(window.sited(contenders.visit(rank)));
                const float nearest = column.closest(body);
                const float below = metal::dot(cut.point - body.center, normal);
                const float beneath = recess(body.center).value - below;
                const bool near = loosening && body.field(column.below(nearest)).value < margins[index];
                hits[rank] = hit(body, nearest, near ? loosened(body, beneath) : 0.0F, held.first);
                falling[rank] = {{body.center, normal, metal::max(0.0F, beneath)}, seating(body)};
                const float order = standing(hits[rank]);
                const Settled next{
                    so.contacts.met(order, rank),
                    {metal::min(so.depths.x, below), metal::max(so.depths.y, below + falling[rank].path.depth)},
                    metal::max(so.margin, metal::length(body.center - column.below(below)) + falling[rank].margin)
                };
                return order < INFINITY ? next : so;
            };
            return contenders.order(rank) < INFINITY ? weighed() : so;
        });
        const Ranking<particle_contacts> contacts = settled.contacts;
        const auto obstructed = [&]() __attribute__((always_inline)) {
            const Surface_column tube{column.below(settled.depths.x), normal, settled.depths.y - settled.depths.x};
            return searched(
                Steps<particle_clearances>(),
                index,
                0U,
                [&](const uint wider) {
                    const Particle_window near = particle_window(*this, loads[wider], wider, tube, face, settled.margin);
                    return with<&Particle_window::count>(near, shares[wider] > 0.0F ? near.count : uint3(0U));
                },
                [&](const uint blocked, const Particle body) {
                    return fold(Steps<particle_contacts>(), 0U, [&](const uint rank, const uint mask) {
                        const Falling fall = falling[contacts.visit(rank)];
                        const bool open = contacts.order(rank) < INFINITY && (blocked >> rank & 1U) == 0U;
                        return mask | uint(open && fall.path.offset(body.center) < body.reach + fall.margin) << rank;
                    });
                },
                [&](const uint blocked, const Particle body, const uint, const uint rank) __attribute__((always_inline)) {
                    const Falling fall = falling[contacts.visit(rank)];
                    return blocked | uint(!fall.path.clears(body, fall.margin)) << rank;
                });
        };
        const uint blocked = index > 0U && contacts.order(0U) < INFINITY ? obstructed() : 0U;
        const Seen made = fold(
            Steps<particle_contacts>(),
            Seen{Hit{}, Hit{}, held.first},
            [&](const uint rank, const Seen so) {
                const Hit found = hits[contacts.visit(rank)];
                const bool leads = so.first.distance == INFINITY;
                return contacts.order(rank) < INFINITY && (blocked >> rank & 1U) == 0U ? Seen{leads ? found : so.first, leads ? Hit{} : found, so.coarser} : so;
            },
            [](const Seen so) { return so.beside.distance == INFINITY; });
        return made.first.distance < INFINITY ? made : held;
    };
    const bool exposed = removed > 0.0F || column.depth > 0.0F;
    const auto open = [&](const Seen held) { return held.first.distance > -2.0F * pixel || held.first.order > -column.depth; };
    const Seen seen = fold(Steps<material_packing_grades>(), Seen{}, [&](const uint index, const Seen held) { return exposed && resolved[index] > 0.0F ? graded(index, held) : held; }, open);

    const auto met = [&]() -> Packed {
        const Particle body = seen.first.body;
        const bool lost = seen.first.loosened == 1.0F;
        const float crack = lost ? 0.0F : seen.first.loosened * exposure.gap;
        const float3 touch = column.below(seen.first.top);
        const Dual<3> outline = body.field<true>(column.below(seen.first.seat));
        const Dual<3> own = seen.first.top == seen.first.seat ? outline : body.field<true>(touch);
        const auto parted = [&](const Hit other, const float part) {
            const Particle next = other.body;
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
    return seen.first.distance < INFINITY ? met() : Packed{.edge = FLT_MAX, .relief = hidden - depth, .stock = cut, .unresolved = unresolved};
}

inline auto material_packing::pores(const Surface_location at) const -> Packed {
    return (*this)(at, material_exposure{.cut = grading.sieves[0].opening, .hold = 1.0F}, level_recess(0.0F), unobstructed);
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
