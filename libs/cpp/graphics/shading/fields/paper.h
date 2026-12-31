#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/textures.h"

#include "filtered.h"
#include "noise.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(color) shading_paper_grade {
    float weight PARAMETER(parameter_unit_kilogram_per_square_meter, 0.001F, 2.0F, "Mass of a square meter of the sheet") USUAL(0.005F, 0.4F);
    float density PARAMETER(parameter_unit_kilogram_per_cubic_meter, 50.0F, 1600.0F, "Mass over volume of the dry sheet, 1500 without any air, which with the weight gives the caliper")
        USUAL(250.0F, 1200.0F);
    float scattering PARAMETER(parameter_unit_square_meter_per_kilogram,
        0.0F,
        500.0F,
        "Light a kilogram over a square meter turns back, as ISO 9416 measures it, high for filler and loose fibers, low for fibers beaten together") USUAL(3.0F, 80.0F);
    float grain PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Direction the machine laid the fibers in, which tooth, tears and waves follow") USUAL(-3.1415927F, 3.1415927F);
    float formation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the weight from place to place over the mean, seen against light") USUAL(0.02F, 0.15F);
    float floc PARAMETER(parameter_unit_meter, 0.0005F, 0.5F, "Longest distance between flocs, long for well dispersed pulp") USUAL(0.003F, 0.03F);
    float pressed PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the marks of mold and watermark pressed out of its face since, the pulp under them staying uneven, so they show against light")
        USUAL(0.0F, 0.8F);
#ifdef __METAL_VERSION__
    auto caliper() const -> float { return weight / density; }

    MEANING("Clouds of the pulp at a place, with a deviation of 1") auto clouds(const Surface_location& at, const uint field) const -> Dual<2> {
        constexpr float flocculation = 0.15F;
        return self_affine(at, float3(M_SQRT2_F * floc), flocculation, field).height;
    }
#endif
} shading_paper_grade;

typedef enum __attribute__((enum_extensibility(closed))) shading_paper_tooth_limit : uint32_t { shading_paper_tooth_limit_crossings = 8U } shading_paper_tooth_limit;

typedef struct SUBJECT(relief) shading_paper_tooth {
    float height PARAMETER(parameter_unit_meter, 0.0F, 0.002F, "Standard deviation of the height the felt and the fibers leave, 0 for a face without them") USUAL(0.0F, 0.0001F);
    packed_float2 size PARAMETER(parameter_unit_meter, 1.0e-6F, 0.05F, "Longest distance between the hollows along the sheet and across it, unlike where fibers lie one way") LANES("along", "across")
        USUAL(0.00005F, 0.003F);
    uint32_t crossings PARAMETER(parameter_unit_one, 0, shading_paper_tooth_limit_crossings, "Ways the fibers cross at even angles, 0 and 1 for the one along the sheet");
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
} shading_paper_tooth;

static_assert(sizeof(shading_paper_grade) == 28U && alignof(shading_paper_grade) == 4U);
static_assert(sizeof(shading_paper_tooth) == 48U && alignof(shading_paper_tooth) == 4U && __builtin_offsetof(shading_paper_tooth, laid) == 24U && __builtin_offsetof(shading_paper_tooth, seed) == 44U);

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Paper_relief {
    Dual<2> seen MEANING("Height within the pixel in meters, with its slope and what of both the pixel hides");
    Dual<2> whole MEANING("Variance of the height and of the slope over the whole sheet");

    [[gnu::always_inline]] friend auto operator+(const Paper_relief& a, const Paper_relief& b) -> Paper_relief { return {a.seen + b.seen, a.whole + b.whole}; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] static inline auto grained_relief(
    const uint seed, const metal::float2x2 axes, const shading_octaves spectrum, const float2 at, const metal::float2x2 step, const float deviation) -> Paper_relief {
    const auto noise = fbm(seed, spectrum).turned(axes);
    const auto whole = [&]() __attribute__((always_inline)) {
        const float requested = spectrum.roughness == 0.0F ? 0.0F : spectrum.detail;
        const float octaves = metal::isfinite(requested) ? metal::clamp(requested + 1.0F, 0.0F, float(shading_octaves_limit_count)) : 0.0F;
        const float gain = spectrum.roughness * spectrum.roughness;
        const float slope = Lattice_kernel::over(2).steepness(2) * safe_div(summed_octaves(gain * spectrum.lacunarity * spectrum.lacunarity, octaves), summed_octaves(gain, octaves));
        return octaves > 0.0F ? Dual<2>(0.0F, float2(0.0F), metal::float2x2(0.0F), 1.0F, metal::transpose(axes) * axes * slope) : Dual<2>();
    };
    return {noise(placed(at, step)) * deviation, (spectrum.damping == 0.0F ? whole() : noise(placed(float2(0.0F), metal::float2x2(0x1p20F)))) * deviation};
}

inline auto shading_paper_tooth::operator()(const float2 at, const metal::float2x2 step, const metal::texture2d<float> heights, const uint field) const -> Paper_relief {
    const uint own = branch(seed, field);
    const auto ruled = [&](const auto valley, const float2 rate) -> Paper_relief {
        const Response<float> cycle = valley.whole();
        const Dual<2> seen = placed(at, step).averaged(valley, Dual<2>(metal::dot(rate, at), rate));
        return {(cycle.level - seen) * mark, Dual<2>(0.0F, float2(0.0F), metal::float2x2(0.0F), cycle.variance, Dual<2>::outer(rate, rate * cycle.slope_variance)) * mark};
    };
    const auto shown = [&]() -> Paper_relief {
        constexpr metal::sampler tiled(metal::coord::normalized, metal::address::repeat, metal::filter::linear, metal::mip_filter::linear, metal::max_anisotropy(8));
        const float2 whole_size(picture);
        const metal::gradient2d footprint(step[0] / whole_size, step[1] / whole_size);
        const auto read = [&](const float2 place) { return heights.sample(tiled, place / whole_size, footprint); };
        const float4 seen = read(at);
        const float4 whole = heights.sample(tiled, float2(0.5F), metal::level(float(heights.get_num_mip_levels() - 1U)));
        const float2 texels = float2(texture_extent(heights)) / whole_size;
        const float2 squared_texels = texels * texels;
        const float reach = metal::max(0.5F * metal::max(metal::length(step[0]), metal::length(step[1])), 1.0F / metal::min(texels.x, texels.y));
        const float2 slope = 0.5F / reach * central_difference([&](const float2 place) { return read(place).x; }, at, reach);
        const float variance = metal::max(whole.y - whole.x * whole.x, FLT_MIN);
        const float gain = height * metal::rsqrt(variance);
        return {
            Dual<2>(seen.x - whole.x, slope, metal::float2x2(0.0F), metal::fdim(seen.y, seen.x * seen.x), Dual<2>::diagonal(metal::fdim(seen.zw * squared_texels, slope * slope))) * gain,
            Dual<2>(0.0F, float2(0.0F), metal::float2x2(0.0F), variance, Dual<2>::diagonal(whole.zw * squared_texels)) * gain
        };
    };
    const auto crossed = [&] {
        constexpr float lacunarity = 2.03F;
        constexpr float octave_turn = 0.6F;
        const uint ways = metal::clamp(crossings, 1U, uint(shading_paper_tooth_limit_crossings));
        const float2 rate = 1.0F / float2(size);
        return fold(Steps<shading_paper_tooth_limit_crossings>(ways), Paper_relief{}, [&](const uint way, const Paper_relief& held) __attribute__((always_inline)) {
            const metal::float2x2 turn = rotation(M_PI_F * float(way) / float(ways));
            const metal::float2x2 axes(turn[0] * rate, turn[1] * rate);
            return held + grained_relief(branch(own, way), axes, {detail, roughness, lacunarity, 0.0F, 0.0F, octave_turn}, at, step, height * metal::rsqrt(float(ways)));
        });
    };
    const auto chained = [&] {
        const float slope = metal::clamp(laid / chain, 0x1p-5F, 0.5F);
        return ruled(wave_form(slope, 0.0F, slope), float2(1.0F / chain, 0.0F));
    };
    const bool molded = mark > 0.0F;
    return (height > 0.0F ? (pictured() && !metal::is_null_texture(heights) ? shown() : crossed()) : Paper_relief{})
           + (molded && laid > 0.0F ? ruled(Repeated<Profile<Sine_shape>>{}, float2(0.0F, 1.0F / laid)) : Paper_relief{}) + (molded && chain > 0.0F ? chained() : Paper_relief{});
}

#endif
