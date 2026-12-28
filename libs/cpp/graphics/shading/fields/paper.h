#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "filtered.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#include "noise.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum paper_tooth_limit : uint32_t { paper_tooth_limit_crossings = 8U } paper_tooth_limit;

typedef struct SUBJECT(relief) paper_tooth {
    float height PARAMETER(parameter_unit_meter, 0.0F, 0.002F, "Standard deviation of the height the felt and the fibers leave, 0 for a face without them") USUAL(0.0F, 0.0001F);
    packed_float2 size PARAMETER(parameter_unit_meter, 1.0e-6F, 0.05F, "Longest distance between the hollows along the sheet and across it, unlike where fibers lie one way") LANES("along", "across")
        USUAL(0.00005F, 0.003F);
    uint32_t crossings PARAMETER(parameter_unit_one, 0, paper_tooth_limit_crossings, "Ways the fibers cross at even angles, 0 and 1 for the one along the sheet");
    float detail PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Halvings of that distance down to the finest fibers") USUAL(0.0F, 6.0F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Height each halving keeps of the one before. 0.71 is the measured slope of paper") USUAL(0.4F, 0.8F);
    float laid PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Distance between the laid lines, which run along the sheet, 0 for a wove one") USUAL(0.0F, 0.0015F);
    float chain PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance between the chain lines, which run across it, 0 for none") USUAL(0.0F, 0.03F);
    float mark PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Depth of the valley a wire of the mold leaves") USUAL(0.0F, 0.00005F);
    packed_float2 picture PARAMETER(
        parameter_unit_meter, 0.0F, 10.0F, "Width and height of one repeat of a prepared picture of the tooth, which stands in for felt and fibers at their height. 0 for none");
    uint32_t seed SEED("Draw of the sheet");
#ifdef __METAL_VERSION__
    auto pictured() const -> bool { return metal::all(float2(picture) > 0.0F); }

    [[gnu::always_inline]] auto operator()(const float2 at, const metal::float2x2 step, const metal::texture2d<float> heights, const uint field = 0U) const -> struct Paper_relief;
#endif
} paper_tooth;

static_assert(sizeof(paper_tooth) == 48U && alignof(paper_tooth) == 4U && __builtin_offsetof(paper_tooth, laid) == 24U && __builtin_offsetof(paper_tooth, seed) == 44U);

#ifdef __METAL_VERSION__

struct Paper_relief {
    Dual<2> seen MEANING("Height within the pixel in meters, with its slope and what of both the pixel hides");
    Dual<2> whole MEANING("Variance of the height and of the slope over the whole sheet");

    friend auto operator+(const Paper_relief a, const Paper_relief b) -> Paper_relief { return {a.seen + b.seen, a.whole + b.whole}; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] static inline auto grained_relief(
    const uint seed, const metal::float2x2 axes, const metal_octaves_parameters spectrum, const float2 at, const metal::float2x2 step, const float deviation) -> Paper_relief {
    constexpr float everything = 0x1p20F;
    const auto noise = fbm(seed, spectrum).turned(axes);
    return {noise(placed(at, step)) * deviation, noise(placed(float2(0.0F), metal::float2x2(everything))) * deviation};
}

template <typename Section>
[[gnu::always_inline]] static inline auto ruled_relief(const Section valley, const float2 rate, const float2 at, const metal::float2x2 step, const float depth) -> Paper_relief {
    const Response<float> cycle = valley.whole();
    const Dual<2> seen = placed(at, step).averaged(valley, Dual<2>(metal::dot(rate, at), rate));
    return {(cycle.level - seen) * depth, Dual<2>(0.0F, float2(0.0F), metal::float2x2(0.0F), cycle.variance, Dual<2>::outer(rate, rate * cycle.slope_variance)) * depth};
}

[[gnu::always_inline]] static inline auto pictured_relief(const metal::texture2d<float> heights, const float2 size, const float2 at, const metal::float2x2 step, const float deviation)
    -> Paper_relief {
    constexpr metal::sampler tiled(metal::coord::normalized, metal::address::repeat, metal::filter::linear, metal::mip_filter::linear, metal::max_anisotropy(8));
    const metal::gradient2d footprint(step[0] / size, step[1] / size);
    const auto read = [&](const float2 place) { return heights.sample(tiled, place / size, footprint); };
    const float4 seen = read(at);
    const float4 whole = heights.sample(tiled, float2(0.5F), metal::level(float(heights.get_num_mip_levels() - 1U)));
    const float2 texels = float2(texture_extent(heights)) / size;
    const float reach = metal::max(0.5F * metal::max(metal::length(step[0]), metal::length(step[1])), 1.0F / metal::min(texels.x, texels.y));
    const float2 slope = 0.5F / reach * central_difference([&](const float2 place) { return read(place).x; }, at, reach);
    const float variance = metal::max(whole.y - whole.x * whole.x, FLT_MIN);
    const float gain = deviation * metal::rsqrt(variance);
    const auto hidden = Dual<2>::diagonal(metal::max(seen.zw * texels * texels - slope * slope, 0.0F));
    return {
        Dual<2>(seen.x - whole.x, slope, metal::float2x2(0.0F), metal::max(seen.y - seen.x * seen.x, 0.0F), hidden) * gain,
        Dual<2>(0.0F, float2(0.0F), metal::float2x2(0.0F), variance, Dual<2>::diagonal(whole.zw * texels * texels)) * gain
    };
}

[[gnu::always_inline]] inline auto paper_tooth::operator()(const float2 at, const metal::float2x2 step, const metal::texture2d<float> heights, const uint field) const -> Paper_relief {
    const uint own = branch(seed, field);
    const auto crossed = [&] {
        constexpr float lacunarity = 2.03F;
        constexpr float octave_turn = 0.6F;
        const uint ways = metal::clamp(crossings, 1U, uint(paper_tooth_limit_crossings));
        const float2 rate = 1.0F / float2(size);
        return fold(Steps<paper_tooth_limit_crossings>(ways), Paper_relief{}, [&](const uint way, const Paper_relief held) {
            const metal::float2x2 turn = rotation(M_PI_F * float(way) / float(ways));
            const metal::float2x2 axes(turn[0] * rate, turn[1] * rate);
            return held + grained_relief(branch(own, way), axes, {detail, roughness, lacunarity, 0.0F, 0.0F, octave_turn}, at, step, height * metal::rsqrt(float(ways)));
        });
    };
    const auto felted = [&] { return pictured() && !metal::is_null_texture(heights) ? pictured_relief(heights, float2(picture), at, step, height) : crossed(); };
    const auto ribbed = [&] { return ruled_relief(Repeated<Profile<Sine_shape>>{}, float2(0.0F, 1.0F / laid), at, step, mark); };
    const auto chained = [&] {
        const float slope = metal::clamp(laid / chain, 0x1p-5F, 0.5F);
        return ruled_relief(wave_form(slope, 0.0F, slope), float2(1.0F / chain, 0.0F), at, step, mark);
    };
    const bool molded = mark > 0.0F;
    return (height > 0.0F ? felted() : Paper_relief{}) + (molded && laid > 0.0F ? ribbed() : Paper_relief{}) + (molded && chain > 0.0F ? chained() : Paper_relief{});
}

#endif
