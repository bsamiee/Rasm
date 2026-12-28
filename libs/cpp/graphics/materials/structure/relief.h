#pragma once

#include "graphics/materials/stage.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/iteration.h"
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

template <typename Value>
struct Unevenness {
    Value standard = 0.0F;
    float seen = 1.0F;

    auto operator()(const float deviation) const -> Value {
        using metal::exp;
        return exp(deviation * (standard - 0.5F * deviation * seen));
    }
};

struct Relief_bands {
    Dual<2> height;
    Dual<2> support;
};

struct Wander {
    float4 shift;
    float4 blur_rate;
    float seen_rate = 0.0F;
    metal::float3x4 rate;
    metal::float3x4 diagonal;
    metal::float3x4 mixed;
    float deviation = 1.0F;
    float seen = 1.0F;
    float unseen_slope = 0.0F;

    auto standard() const -> float4 { return shift / deviation; }

    auto uneven(const int lane) const -> Unevenness<float> { return {shift[lane] / deviation, seen}; }

    auto uneven(const int lane, const Surface_location at) const -> Unevenness<Dual<2>> { return {along(relief(lane), at) / deviation, seen}; }

    auto relief(const int lane) const -> Dual<3> {
        const auto row = [lane](const metal::float3x4 data) { return float3(data[0][lane], data[1][lane], data[2][lane]); };
        const float3 d = row(diagonal);
        const float3 m = row(mixed);
        const metal::float3x3 bend(float3(d.x, m.x, m.z), float3(m.x, d.y, m.y), float3(m.z, m.y, d.z));
        return {shift[lane], row(rate), bend, 0.0F, 3.0F * unseen_slope};
    }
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

static inline auto lognormal(const float deviation, const float standard) -> float { return Unevenness<float>{standard}(deviation); }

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

static inline auto summed_octaves(const float ratio, const float octaves) -> float {
    const float whole = metal::floor(octaves);
    const float last = metal::pow(ratio, whole);
    return safe_div(1.0F - last, 1.0F - ratio, whole) + (octaves - whole) * (octaves - whole) * last;
}

static inline auto relief_bands(const Place<3, 2, true> at, const float3 pitch, const float persistence, const uint seed, const float span = 0.0F) -> Relief_bands {
    struct Drawn {
        Dual<2> level;
        Dual<2> support;
        float power;
        float steepness;
    };

    constexpr Lattice_kernel support = lattice_quadratures[2];
    constexpr float steepness = (0.5F + support.falloff / 3.0F) / support.width;
    const float3 frequency = 1.0F / metal::max(pitch, finest_relief);
    const auto scaled = at.scaled(frequency);
    const auto across = scaled.displacement(0);
    const auto down = scaled.displacement(1);
    const auto x = length_squared(across);
    const auto y = length_squared(down);
    const auto projected = 0.5F * (x + y + length(x - y, 2.0F * dot(across, down)));
    const float spread = metal::max3(scaled.at[0].variance, scaled.at[1].variance, scaled.at[2].variance);
    const Dual<2> width = sqrt(max(projected, 12.0F * spread));
    const float rate = metal::max3(frequency.x, frequency.y, frequency.z);
    const float finest = rate * finest_relief;
    const float drawable = metal::clamp(1.0F - metal::log2(finest), 1.0F, float(metal_octaves_limit_count));
    const float lasting = persistence * persistence;
    const float growth = 4.0F * lasting;
    const float power = 1.0F / summed_octaves(lasting, drawable);
    const auto sampled = [&] {
        const float count = metal::min(-metal::log2(metal::max(width.value, FLT_MIN)), drawable);
        const auto noise = gradient_noise(seed);
        return octave_fold(Drawn{}, {.detail = count - 1.0F, .roughness = persistence, .lacunarity = 2.0F}, [&](const Drawn sum, const Octave octave) {
            const auto visible = smootherstep(saturate(2.0F * (1.0F - width * octave.frequency)));
            const auto weight = visible * (octave.amplitude * metal::min(drawable - float(octave.index), 1.0F));
            const float energy = weight.value * weight.value;
            const auto level = noise(scaled.scaled(octave.frequency).branched(octave.index)) * weight;
            const float carried = span > 0.0F ? noise_visibility(span * rate * octave.frequency) : 0.0F;
            return Drawn{sum.level + level, sum.support + level * carried, sum.power + energy, sum.steepness + energy * octave.frequency * octave.frequency};
        });
    };
    const Drawn drawn = width.value < 1.0F ? sampled() : Drawn{};
    const float lost = metal::saturate(1.0F - power * drawn.power);
    const float finer = steepness * power * metal::fdim(summed_octaves(growth, drawable), drawn.steepness);
    const auto unresolved = hidden(scaled.at[0], finer) + hidden(scaled.at[1], finer) + hidden(scaled.at[2], finer);
    const float scale = metal::sqrt(power) / noise_deviation;
    return {drawn.level * scale + Dual<2>(0.0F, 0.0F, metal::float2x2(0.0F), lost, unresolved.slope_covariance), drawn.support.without_unresolved_variance() * scale};
}

static inline auto relief_bands(const Surface_location at, const float3 pitch, const float persistence, const uint seed, const float span, const metal::float3x3 bend) -> Relief_bands {
    const auto point = Dual_vector<3, 2>::made([&](const int axis) {
        const metal::float2x2 curvature(bend[0][axis], bend[1][axis], bend[1][axis], bend[2][axis]);
        return Dual<2>(at.point[axis], float2(at.dx[axis], at.dy[axis]), curvature);
    });
    return relief_bands(Place<3, 2, true>{.at = point, .pixel = metal::float2x2(1.0F)}, pitch, persistence, seed, span);
}

static inline auto ruggedness(const Surface_location at, const float3 pitch, const float persistence, const uint seed, const metal::float3x3 bend = metal::float3x3(0.0F)) -> Dual<2> {
    return relief_bands(at, pitch, persistence, seed, 0.0F, bend).height;
}

template <uint Most = wander_octaves>
static inline auto wander(const float3 at, const float reach, const float hurst, const float ductility, const float blur, const uint seed, const float3 origin = 0.0F) -> Wander {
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
    const float linear = 1.0F - ductility;
    const Wander none{
        .shift = 0.0F,
        .blur_rate = 0.0F,
        .rate = metal::float3x4(0.0F),
        .diagonal = metal::float3x4(0.0F),
        .mixed = metal::float3x4(0.0F),
        .deviation = metal::sqrt(corner_variance * averaged * averaged * averaged * whole_energy),
        .seen = 0.0F,
        .unseen_slope = safe_div(corner_variance * averaged * averaged * steepness * (summed_octaves(ratios.y, stated) - summed_octaves(ratios.y, drawn_octaves)), reach * reach)
    };
    return fold(Steps<Most>(metal::ceil(drawn_octaves)), none, [&](const uint octave, const Wander held) {
        const float frequency = metal::exp2(float(octave)) / reach;
        const uint3 words = pcg(uint3(seed, octave, 0U));
        const float3 base = metal::rint(origin * frequency);
        const float3 offset = metal::fma(origin, float3(frequency), -base) + unit_draws(words);
        const float3 point = metal::fma(at, float3(frequency), offset);
        const float3 whole = metal::floor(point);
        const int3 cell = int3(base) + int3(whole);
        const float3 local = point - whole;
        const float3 slope = local * (1.0F - local);
        const float3 rise = metal::mix(local, smootherstep(local), ductility);
        const float3 rate = metal::mix(float3(1.0F), quintic * slope * slope, ductility) * frequency;
        const float3 bend = (2.0F * quintic * ductility * frequency * frequency) * slope * (1.0F - 2.0F * local);
        const float amplitude = metal::exp2(-hurst * float(octave));
        const float share = metal::saturate(drawn_octaves - float(octave));
        const float gain = share * amplitude;
        const float change = share < 1.0F && drawn_octaves < drawable ? -amplitude * M_LOG2E_F / blur : 0.0F;
        const float span_rate = M_SQRT1_2_F * frequency;
        const float span = span_rate * blur;
        const float3 offset_to_edge = local - metal::rint(local);
        const float3 part = metal::max(span - metal::abs(offset_to_edge), 0.0F) * safe_div(1.0F, span);
        const float3 coverage = linear * part * part;
        const float3 fillet = coverage * part * (span / 6.0F);
        const float3 turn = -0.5F * frequency * metal::copysign(coverage, offset_to_edge);
        const float3 curvature = linear * frequency * frequency * part * safe_div(1.0F, span);
        const float3 widening = (span_rate / 6.0F) * coverage * (3.0F - 2.0F * part);
        const int3 extra = metal::select(int3(-1), int3(2), offset_to_edge < 0.0F);
        const auto difference = [](const auto low, const auto high, const auto beyond, const int side) { return beyond + (side < 0 ? high - 2.0F * low : low - 2.0F * high); };
        const auto corner = [&](const int x, const int y, const int z) { return signed_draws(keyed(int4(cell + int3(x, y, z), 0), words.x)); };
        const auto edge = [&](const int y, const int z) {
            const float4 low = corner(0, y, z);
            const float4 high = corner(1, y, z);
            const float4 climb = high - low;
            const float4 crease = coverage.x > 0.0F ? difference(low, high, corner(extra.x, y, z), extra.x) : float4(0.0F);
            return metal::float4x4(low + rise.x * climb + fillet.x * crease, rate.x * climb + turn.x * crease, bend.x * climb + curvature.x * crease, widening.x * crease);
        };
        struct Plane {
            metal::float4x4 along;
            metal::float3x4 across;
        };
        const auto side = [&](const int z) -> Plane {
            const auto low = edge(0, z);
            const auto high = edge(1, z);
            const auto climb = high - low;
            const auto crease = coverage.y > 0.0F ? difference(low, high, edge(extra.y, z), extra.y) : metal::float4x4(0.0F);
            const auto value = low + rise.y * climb + fillet.y * crease;
            const auto grade = rate.y * climb + turn.y * crease;
            return {metal::float4x4(value[0], value[1], value[2], value[3] + widening.y * crease[0]), metal::float3x4(grade[0], grade[1], bend.y * climb[0] + curvature.y * crease[0])};
        };
        const Plane low = side(0);
        const Plane high = side(1);
        const Plane climb{high.along - low.along, high.across - low.across};
        const auto crossed_edge = [&] {
            const Plane beyond = side(extra.z);
            return Plane{difference(low.along, high.along, beyond.along, extra.z), difference(low.across, high.across, beyond.across, extra.z)};
        };
        const Plane crease = coverage.z > 0.0F ? crossed_edge() : Plane{metal::float4x4(0.0F), metal::float3x4(0.0F)};
        const auto along = low.along + rise.z * climb.along + fillet.z * crease.along;
        const auto across = low.across + rise.z * climb.across + fillet.z * crease.across;
        const auto grade = rate.z * climb.along + turn.z * crease.along;

        const float square = span * span;
        const float cube = square * span;
        const float2 sharp = linear * span * float2(31.0F / 210.0F, 31.0F / 70.0F);
        const float2 soft = ductility * cube * (float2(1.0F / 7.0F, 5.0F / 7.0F) + span * (float2(-3.0F / 28.0F, -9.0F / 14.0F) + span * float2(1.0F / 42.0F, 1.0F / 6.0F)));
        const float2 energy = linear * float2(square, span * span_rate) * (sharp + soft - float2(1.0F, 2.0F) / 3.0F);
        const float softened = linear * span * (1.4F * linear + 6.0F * ductility * square * (1.0F - span + (2.0F / 7.0F) * square));
        const float kept = averaged + energy.x;
        const float normalized = gain * kept * kept / (averaged * averaged * averaged * whole_energy);
        const float folded = frequency * frequency * gain * gain * corner_variance * (kept * kept * softened - energy.x * (averaged + kept) * steepness);
        return Wander{
            .shift = held.shift + gain * along[0],
            .blur_rate = held.blur_rate + change * along[0] + gain * (along[3] + widening.z * crease.along[0]),
            .seen_rate = held.seen_rate + normalized * (2.0F * change * kept + 3.0F * gain * energy.y),
            .rate = held.rate + gain * metal::float3x4(along[1], across[0], grade[0]),
            .diagonal = held.diagonal + gain * metal::float3x4(along[2], across[2], bend.z * climb.along[0] + curvature.z * crease.along[0]),
            .mixed = held.mixed + gain * metal::float3x4(across[1], rate.z * climb.across[0] + turn.z * crease.across[0], grade[1]),
            .deviation = held.deviation,
            .seen = held.seen + normalized * gain * kept,
            .unseen_slope = held.unseen_slope + folded
        };
    });
}

template <uint Most = wander_octaves>
static inline auto broken_face(const material_fracture_walls walls, const Surface_location at, const uint seed, const float3 origin = 0.0F) -> Dual<3> {
    return wander<Most>(at.point, walls.reach, walls.hurst, walls.ductility, at.footprint(), seed, origin).relief(0) * walls.amplitude;
}

static inline auto uneven(const float3 at, const float size, const float hurst, const float deviation, const float blur, const uint seed) -> float {
    return deviation > 0.0F && size > 0.0F ? wander(at, size, hurst, 1.0F, blur, seed).uneven(0)(deviation) : 1.0F;
}

// --- [PROFILES]

template <typename Section>
static inline auto swept(const Section section, const Dual<2> across) -> Dual<2> {
    const auto width = length(length(gradient(across.without_unresolved_variance())), Dual<2>(metal::sqrt(metal::max(across.slope_variance(), 0.0F))));
    const auto low = section(across - 0.5F * width);
    const auto middle = section(across);
    const auto high = section(across + 0.5F * width);
    const auto mean = (low + 4.0F * middle + high) * (1.0F / 6.0F);
    const float change = safe_div(low.value - 2.0F * middle.value + high.value, width.value);
    return mean + hidden(across, 4.0F / 3.0F * change * change);
}

template <int Axes = 1>
static inline auto mound(const Dual<2> from, const Dual<2> breadth, const Dual<2> pixel) -> Dual<2> {
    constexpr float faded = 64.0F;
    const auto spread = [&] {
        const auto width = length(breadth, pixel);
        const auto ratio = breadth / width;
        const auto kept = powr(ratio, float(Axes));
        const auto level = exp(-min(squared(from / width), faded));
        const float lost = level.value * metal::powr(M_SQRT1_2_F, float(2 - Axes)) * kept.value * (1.0F - kept.value * ratio.value * ratio.value) / (breadth.value * breadth.value);
        return level * kept + hidden(from, lost);
    };
    return breadth.value > 0.0F ? spread() : Dual<2>();
}

static inline auto rounded(const float share, const float fullness) -> float { return 1.0F - metal::powr(metal::max(1.0F - metal::powr(share, fullness), 0.0F), 1.0F / fullness); }

static inline auto rounded(const Dual<2> share, const float fullness) -> Dual<2> { return 1.0F - powr(max(1.0F - powr(share, fullness), 0.0F), 1.0F / fullness); }

#endif
