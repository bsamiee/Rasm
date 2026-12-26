#pragma once

#include "../stage.h"

#ifdef __METAL_VERSION__
#include "../../shading/noise.h"
#include "../../shading/numerics/iteration.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

#ifdef __METAL_VERSION__
constexpr constant float farthest_deviation = 3.0F;
constexpr constant float finest_relief = 1.0e-4F;
constexpr constant float brownian = 0.5F;
constexpr constant uint wander_octaves = 12U;
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_fracture_walls {
    float amplitude PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance a wall strays from its plane over the reach");
    float reach PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Longest wavelength of the wall");
    float hurst PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Self-affine exponent, 0.8 for broken stone and 0.45 for sandstone");
    float ductility PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Facets with sharp kinks at 0 and flowing bends at 1");
} material_fracture_walls;

typedef struct material_population {
    float reach PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between changes in the local population, 0 for independent pieces");
    float coherence PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Correlation of a piece's draw with the population at its position");
#ifdef __METAL_VERSION__
    auto rank(const float own, const float2 center, const float2 period, const uint seed) const -> float;
#endif
} material_population;

#ifdef __METAL_VERSION__

struct Unevenness {
    float standard = 0.0F;
    float seen = 1.0F;

    auto operator()(const float deviation) const -> float { return metal::exp(deviation * (standard - 0.5F * deviation * seen)); }
};

struct Wander {
    float4 shift;
    metal::matrix<float, 3, 4> rate;
    float deviation = 1.0F;
    float seen = 1.0F;
    float unseen_slope = 0.0F;

    auto standard() const -> float4 { return shift / deviation; }

    auto uneven(const int lane) const -> Unevenness { return {shift[lane] / deviation, seen}; }

    auto relief(const int lane) const -> Dual<3> { return {shift[lane], float3(rate[0][lane], rate[1][lane], rate[2][lane]), metal::float3x3(0.0F), 0.0F, 3.0F * unseen_slope}; }
};

template <uint Most>
struct Ranking {
    static constexpr constant uint lanes = 4U;
    metal::array<float4, Most / lanes> orders;
    metal::array<uint4, Most / lanes> visits = {};

    Ranking() {
        each([&](const uint group) { orders[group] = INFINITY; }, metal::make_integer_sequence<uint, Most / lanes>{});
    }

    auto order(const uint rank) const -> float { return orders[rank / lanes][rank % lanes]; }

    auto visit(const uint rank) const -> uint { return visits[rank / lanes][rank % lanes]; }

    auto met(const float order, const uint visit) const -> Ranking {
        Ranking next;
        each(
            [&](const uint group) {
                const float4 before(group > 0U ? orders[group - 1U].w : -INFINITY, orders[group].xyz);
                const uint4 earlier(group > 0U ? visits[group - 1U].w : 0U, visits[group].xyz);
                const bool4 kept = orders[group] <= order;
                next.orders[group] = metal::select(metal::max(before, order), orders[group], kept);
                next.visits[group] = metal::select(metal::select(uint4(visit), earlier, before > order), visits[group], kept);
            },
            metal::make_integer_sequence<uint, Most / lanes>{});
        return next;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SAMPLING]

static inline auto keyed(const int4 key, const uint field) -> uint4 { return pcg(as_type<uint4>(key) + uint4(0U, 0U, 0U, field)); }

static inline auto drawn(const int4 key, const uint field) -> float4 { return unit_draws(keyed(key, field)); }

static inline auto signed_draws(const uint4 words) -> float4 { return 2.0F * unit_draws(words) - 1.0F; }

static inline auto lognormal(const float deviation, const float standard) -> float { return Unevenness{standard}(deviation); }

static inline auto planar_normal(const Surface_location at, const Dual<2> edge) -> float2 {
    const float2 across(edge.slope.x * at.dy.y - edge.slope.y * at.dx.y, edge.slope.y * at.dx.x - edge.slope.x * at.dy.x);
    const float determinant = at.dx.x * at.dy.y - at.dx.y * at.dy.x;
    return safe_normalize(across * metal::sign(determinant));
}

inline auto material_population::rank(const float own, const float2 center, const float2 period, const uint seed) const -> float {
    const auto grouped = [&] {
        const float2 repeats = metal::select(float2(0.0F), metal::max(metal::rint(period / reach), 1.0F), period > 0.0F);
        const float2 pitch = metal::select(float2(reach), period / metal::max(repeats, 1.0F), period > 0.0F);
        const Lattice<2> lattice = Lattice<2>::at(center / pitch, int2(repeats));
        const float2 fade(smootherstep(lattice.local.x), smootherstep(lattice.local.y));
        const float2 share = metal::select(fade, float2(0.0F), repeats == 1.0F);
        const float4 weights = float4(1.0F - share.y, 1.0F - share.y, share.y, share.y) * float4(1.0F - share.x, share.x, 1.0F - share.x, share.x);
        const float4 samples = lanes_of<4, float>([&](const int bit) { return normal_draws(lattice.neighbor<true>(int2(bit & 1, bit >> 1)), seed).x; });
        const float local = metal::dot(weights, samples) / metal::length(weights);
        const float independent = metal::sqrt(metal::max(1.0F - coherence * coherence, 0.0F)) * normal_quantile(own);
        return normal_survival(-(coherence * local + independent));
    };
    return reach > 0.0F && coherence > 0.0F ? grouped() : own;
}

// --- [SELF_AFFINE_ROUGHNESS]

static inline auto undulation(const Surface_location at, const float3 pitch, const uint seed) -> Dual<2> {
    return along(gradient_noise(seed).scaled(1.0F / metal::max(pitch, finest_relief))(at), at) * (1.0F / noise_deviation);
}

static inline auto ruggedness(const Surface_location at, const float3 pitch, const float persistence, const uint seed) -> Dual<2> {
    constexpr Lattice_kernel support = lattice_quadratures[2];
    constexpr float steepness = (0.5F + support.falloff / 3.0F) / support.width;
    const float3 frequency = 1.0F / metal::max(pitch, finest_relief);
    const Surface_location scaled = at * frequency;
    const float drawable = metal::max(-metal::log2(metal::max3(frequency.x, frequency.y, frequency.z) * finest_relief), 0.0F);
    const float octaves = metal::clamp(-metal::log2(2.0F * scaled.footprint()), 0.0F, drawable);
    const float lasting = persistence * persistence;
    const float growth = 4.0F * lasting;
    const float finer = safe_div(metal::powr(growth, drawable + 1.0F) - metal::powr(growth, octaves + 1.0F), growth - 1.0F, drawable - octaves);
    const float kept = 1.0F - metal::powr(persistence, octaves + 1.0F);
    const float whole = kept * metal::sqrt((1.0F + persistence) / (1.0F - persistence)) / noise_deviation;
    const Dual<2> drawn = along(fbm(seed, {.detail = octaves, .roughness = persistence, .lacunarity = 2.0F}).scaled(frequency)(at), at) * whole;
    return drawn + scaled.hidden(2.0F * steepness * (1.0F - lasting) * finer);
}

static inline auto summed_octaves(const float ratio, const float octaves) -> float {
    const float whole = metal::floor(octaves);
    const float last = metal::pow(ratio, whole);
    return safe_div(1.0F - last, 1.0F - ratio, whole) + (octaves - whole) * (octaves - whole) * last;
}

template <uint Most = wander_octaves>
static inline auto wander(const float3 at, const float reach, const float hurst, const float ductility, const float blur, const uint seed) -> Wander {
    constexpr float quintic = 30.0F;
    constexpr float corner_variance = 1.0F / 3.0F;
    constexpr float straight = 1.0F / 3.0F;
    constexpr float crossed = 5.0F / 14.0F;
    constexpr float smooth = 181.0F / 462.0F;
    constexpr float smooth_steepness = 10.0F / 7.0F;
    const float stated = 1.0F + metal::max(metal::log2(reach / finest_relief), 0.0F);
    const float drawable = metal::min(stated, float(Most));
    const float drawn_octaves = metal::clamp(metal::log2(reach / metal::max(2.0F * blur, FLT_MIN)), 0.0F, drawable);
    const float2 ratios = metal::exp2(float2(-2.0F * hurst, 2.0F - 2.0F * hurst));
    const float averaged = 2.0F * metal::mix(metal::mix(straight, crossed, ductility), metal::mix(crossed, smooth, ductility), ductility);
    const float steepness = 2.0F * metal::mix(1.0F, metal::mix(1.0F, smooth_steepness, ductility), ductility);
    const float whole_energy = summed_octaves(ratios.x, drawable);
    const Wander none{
        .shift = 0.0F,
        .rate = metal::matrix<float, 3, 4>(0.0F),
        .deviation = metal::sqrt(corner_variance * averaged * averaged * averaged * whole_energy),
        .seen = summed_octaves(ratios.x, drawn_octaves) / whole_energy,
        .unseen_slope = safe_div(corner_variance * averaged * averaged * steepness * (summed_octaves(ratios.y, stated) - summed_octaves(ratios.y, drawn_octaves)), reach * reach)
    };
    return fold(Steps<Most>(metal::ceil(drawn_octaves)), none, [&](const uint octave, const Wander held) {
        const float frequency = metal::exp2(float(octave)) / reach;
        const uint3 words = pcg(uint3(seed, octave, 0U));
        const float3 point = at * frequency + unit_draws(words);
        const float3 whole = metal::floor(point);
        const float3 local = point - whole;
        const float3 slope = local * (1.0F - local);
        const float3 rise = metal::mix(local, smootherstep(local), ductility);
        const float3 rate = metal::mix(float3(1.0F), quintic * slope * slope, ductility) * frequency;
        const float gain = metal::saturate(drawn_octaves - float(octave)) * metal::exp2(-hurst * float(octave));
        const auto corner = [&](const int x, const int y, const int z) { return signed_draws(keyed(int4(int3(whole) + int3(x, y, z), 0), words.x)); };
        const auto edge = [&](const int y, const int z) {
            const float4 low = corner(0, y, z);
            const float4 climb = corner(1, y, z) - low;
            return metal::float2x4(low + rise.x * climb, climb);
        };
        const auto side = [&](const int z) {
            const metal::float2x4 low = edge(0, z);
            const metal::float2x4 climb = edge(1, z) - low;
            return metal::float3x4(low[0] + rise.y * climb[0], low[1] + rise.y * climb[1], climb[0]);
        };
        const metal::float3x4 low = side(0);
        const metal::float3x4 climb = side(1) - low;
        const metal::float3x4 met = low + rise.z * climb;
        const float3 steep = gain * rate;
        return with<&Wander::shift, &Wander::rate>(held, held.shift + gain * met[0], held.rate + metal::float3x4(steep.x * met[1], steep.y * met[2], steep.z * climb[0]));
    });
}

template <uint Most = wander_octaves>
static inline auto broken_face(const material_fracture_walls walls, const Surface_location at, const uint seed) -> Dual<3> {
    return wander<Most>(at.point, walls.reach, walls.hurst, walls.ductility, at.footprint(), seed).relief(0) * walls.amplitude;
}

static inline auto uneven(const float3 at, const float size, const float hurst, const float deviation, const float blur, const uint seed) -> float {
    return deviation > 0.0F && size > 0.0F ? wander(at, size, hurst, 1.0F, blur, seed).uneven(0)(deviation) : 1.0F;
}

// --- [PROFILES]

template <typename Section>
static inline auto swept(const Section section, const Dual<2> across) -> Dual<2> {
    const float width = metal::max(metal::length(across.slope), FLT_MIN);
    const float3 level(section(across.value - 0.5F * width), section(across.value), section(across.value + 0.5F * width));
    const float bend = level.x - 2.0F * level.y + level.z;
    const Dual<2> mean = across.mapped((level.x + 4.0F * level.y + level.z) / 6.0F, (level.z - level.x) / width);
    const float2 normal = safe_normalize(across.slope);
    return mean + Dual<2>(0.0F, 0.0F, metal::float2x2(0.0F), 0.0F, Dual<2>::outer(normal, normal * (4.0F / 3.0F * bend * bend)));
}

template <int Axes = 1>
static inline auto mound(const Dual<2> from, const float breadth, const float pixel) -> Dual<2> {
    constexpr float faded = 64.0F;
    const auto spread = [&] {
        const float width = metal::length(float2(breadth, pixel));
        const float ratio = breadth / width;
        const float kept = metal::powr(ratio, float(Axes));
        const float place = from.value / width;
        const float level = metal::exp(-metal::min(place * place, faded));
        const float lost = level * metal::powr(M_SQRT1_2_F, float(2 - Axes)) * kept * (1.0F - kept * ratio * ratio) / (breadth * breadth);
        return from.mapped(level * kept, -2.0F * place / width * level * kept, (4.0F * place * place - 2.0F) / (width * width) * level * kept) + hidden(from, lost);
    };
    return breadth > 0.0F ? spread() : Dual<2>(0.0F);
}

static inline auto rounded(const float share, const float fullness) -> float { return 1.0F - metal::powr(metal::max(1.0F - metal::powr(share, fullness), 0.0F), 1.0F / fullness); }

#endif
