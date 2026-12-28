#include "graphics/shading/fields/noise.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/cellular.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/filtered.h"

// --- [VALUES] --------------------------------------------------------------------------

constant uint probe_case [[function_constant(0)]];
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum shading_pattern_case : uint32_t {
    shading_pattern_case_gradient,
    shading_pattern_case_gradient_volume,
    shading_pattern_case_fbm,
    shading_pattern_case_octaves,
    shading_pattern_case_eroded,
    shading_pattern_case_ridged,
    shading_pattern_case_turbulence,
    shading_pattern_case_white,
    shading_pattern_case_wavelets,
    shading_pattern_case_phasor,
    shading_pattern_case_threshold,
    shading_pattern_case_distance,
    shading_pattern_case_smooth_distance,
    shading_pattern_case_border,
    shading_pattern_case_triangular_border
} shading_pattern_case;

typedef struct shading_pattern_sample {
    float value;
    float variance;
    packed_float2 slope;
    packed_float2 difference;
    packed_float2 seen_slope;
    float slope_variance;
    float tiled;
    float shifted;
} shading_pattern_sample;

enum { shading_pattern_taps = 16 };

typedef enum shading_dual_case : uint32_t {
    shading_dual_case_product,
    shading_dual_case_quotient,
    shading_dual_case_mix,
    shading_dual_case_ordered,
    shading_dual_case_distance,
    shading_dual_case_square,
    shading_dual_case_root,
    shading_dual_case_exponential,
    shading_dual_case_logarithm,
    shading_dual_case_power,
    shading_dual_case_cosine,
    shading_dual_case_step,
    shading_dual_case_turn,
    shading_dual_case_composed,
    shading_dual_case_along
} shading_dual_case;

typedef struct shading_dual {
    float value;
    packed_float2 slope;
    packed_float3 curvature;
    float variance;
    float slope_variance;
} shading_dual;

typedef struct shading_cell_sample {
    uint32_t identity;
    uint32_t shifted;
    packed_float2 site;
} shading_cell_sample;

static_assert(sizeof(shading_pattern_sample) == 44U && alignof(shading_pattern_sample) == 4U);
static_assert(sizeof(shading_dual) == 32U && alignof(shading_dual) == 4U);
static_assert(sizeof(shading_cell_sample) == 16U && alignof(shading_cell_sample) == 4U);

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto cascade(const metal_fractal_code code, const float offset, const float gain, const float damping) -> Cascade {
    return {{.detail = 3.0F, .roughness = 0.5F, .lacunarity = 2.0F, .damping = damping, .turn = 0.6F}, {code, offset, gain}};
}

template <typename Then>
static inline auto with_pattern(const shading_pattern_case pattern, const Then then) -> decltype(then(gradient_noise(0U))) {
    constexpr uint seed = 0x9E3779B9U;
    const auto noise = gradient_noise(seed);
    const auto swell = perlin_noise(seed);
    const Wavelets<> wavelets{3.0F, 0.2F, 8U, {0.4F}};
    switch (pattern) {
    case shading_pattern_case_gradient:
        return then(noise);
    case shading_pattern_case_gradient_volume:
        return then(field_of([noise](const auto at) __attribute__((always_inline)) {
            const auto depth = at.at[1] * 0.25F + 0.3F;
            return noise(Place<3, 2, decltype(at)::filtered, decltype(at)::repeats>{{{{at.at[0], at.at[1], depth}}}, at.pixel, int3(at.period, 0), at.stream, at.phase});
        }));
    case shading_pattern_case_fbm:
        return then(fbm(seed, cascade(metal_fractal_code_fbm, 0.0F, 0.0F, 0.0F).spectrum));
    case shading_pattern_case_octaves:
        return then(swell.octaves(cascade(metal_fractal_code_fbm, 0.0F, 0.0F, 0.0F)));
    case shading_pattern_case_eroded:
        return then(swell.octaves(cascade(metal_fractal_code_fbm, 0.0F, 0.0F, 2.0F)));
    case shading_pattern_case_ridged:
        return then(swell.octaves(cascade(metal_fractal_code_ridged_multifractal, 1.0F, 2.0F, 0.0F)));
    case shading_pattern_case_turbulence:
        return then(swell.octaves(cascade(metal_fractal_code_turbulence, 0.0F, 0.0F, 0.0F)));
    case shading_pattern_case_white:
        return then(white_noise(seed));
    case shading_pattern_case_wavelets:
        return then(gabor_noise(wavelets, seed));
    case shading_pattern_case_phasor:
        return then(phasor_noise(wavelets, seed).shaped(Profile<Sine_shape>{}));
    case shading_pattern_case_threshold:
        return then(swell.shaped(smooth_step(0.05F, 0.25F)));
    case shading_pattern_case_distance:
        return then(Cells<>{{}, 1.0F, 0.0F}.distance());
    case shading_pattern_case_smooth_distance:
        return then(Cells<>{{}, 1.0F, 0.0F}.softened(0.18F));
    case shading_pattern_case_border:
        return then(Cells<>{{}, 1.0F, 0.2F}.border());
    case shading_pattern_case_triangular_border:
        return then(Cells<Polygon_norm>{{3.0F, 0.3F}, 1.0F, 0.0F}.border());
    }
}

static inline auto combined(const shading_dual_case operation, const Dual<2> x, const Dual<2> y, const Dual<2> t) -> Dual<2> {
    const auto lossy = [&](const auto field) { return decltype(field)(field.value, field.slope, field.curvature, t.variance, t.slope_variance()); };
    switch (operation) {
    case shading_dual_case_product:
        return x * y;
    case shading_dual_case_quotient:
        return y / x;
    case shading_dual_case_mix:
        return mix(x, y, t);
    case shading_dual_case_ordered:
        return max(y, x) * min(x, y) + abs(-t);
    case shading_dual_case_distance:
        return length(Dual_vector<3, 2>{{{x, y, t}}});
    case shading_dual_case_square:
        return squared(x);
    case shading_dual_case_root:
        return sqrt(x);
    case shading_dual_case_exponential:
        return exp(x);
    case shading_dual_case_logarithm:
        return log(x);
    case shading_dual_case_power:
        return powr(x, 2.5F);
    case shading_dual_case_cosine:
        return cospi(t);
    case shading_dual_case_step:
        return smootherstep(t);
    case shading_dual_case_turn:
        return turn(x, y);
    case shading_dual_case_composed: {
        const auto at = Dual_vector<2, 2>::variables(float2(x.value, y.value));
        return composed<2>(lossy(at[0] * at[1]), Dual_vector<2, 2>{{{x, y}}});
    }
    case shading_dual_case_along: {
        const auto at = Dual_vector<3, 3>::variables(float3(x.value, y.value, t.value));
        return along(lossy(at[0] * at[1] * at[2]), float3(x.slope.x, y.slope.x, t.slope.x), float3(x.slope.y, y.slope.y, t.slope.y));
    }
    }
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [DUAL_NUMBERS]

[[kernel]] void dual_probe(device shading_dual* output [[buffer(0)]], const device shading_dual* inputs [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    const auto read = [&](const uint input) {
        const shading_dual held = inputs[3U * index + input];
        const float3 bend = float3(held.curvature);
        return Dual<2>{held.value, float2(held.slope), metal::float2x2(bend.xy, bend.yz), held.variance, held.slope_variance};
    };
    const Dual<2> found = combined(shading_dual_case(probe_case), read(0U), read(1U), read(2U));
    output[index] = {found.value, packed_float2(found.slope), packed_float3(float3(found.curvature[0], found.curvature[1].y)), found.variance, found.slope_variance()};
}

// --- [FILTERED_NOISE]

[[kernel]] void pattern_probe(device shading_pattern_sample* output [[buffer(0)]],
    const device packed_float2* points [[buffer(1)]],
    constant packed_float4& pixel [[buffer(2)]],
    constant float& step [[buffer(3)]],
    constant int& period [[buffer(4)]],
    uint index [[thread_position_in_grid]]) {
    const float2 point = float2(points[index]);
    const metal::float2x2 frame(float4(pixel).xy, float4(pixel).zw);
    output[index] = with_pattern(shading_pattern_case(probe_case), [&](const auto pattern) {
        const auto point_sample = pattern(point);
        const auto filtered_sample = pattern(point, frame);
        const auto finite_difference = [&](const float2 axis) { return (pattern(point + step * axis).value - pattern(point - step * axis).value) / (2.0F * step); };
        const auto tiled_pattern = pattern.tiled(int2(period, 0));
        return shading_pattern_sample{
            filtered_sample.value,
            filtered_sample.variance,
            packed_float2(point_sample.slope),
            packed_float2(finite_difference(float2(1.0F, 0.0F)), finite_difference(float2(0.0F, 1.0F))),
            packed_float2(filtered_sample.slope),
            filtered_sample.slope_variance(),
            tiled_pattern(point).value,
            tiled_pattern(point + float2(-2 * period, 0)).value
        };
    });
}

[[kernel]] void pattern_taps(
    device float* output [[buffer(0)]], const device packed_float2* points [[buffer(1)]], constant packed_float4& pixel [[buffer(2)]], uint index [[thread_position_in_grid]]) {
    constexpr uint side = shading_pattern_taps;
    const uint tap = index % (side * side);
    const metal::float2x2 frame(float4(pixel).xy, float4(pixel).zw);
    const float2 corner = (float2(tap % side, tap / side) + 0.5F) / float(side) - 0.5F;
    output[index] = with_pattern(shading_pattern_case(probe_case), [&](const auto pattern) { return pattern(float2(points[index / (side * side)]) + frame * corner).value; });
}

// --- [CELL_NOISE]

[[kernel]] void cell_probe(
    device shading_cell_sample* output [[buffer(0)]], const device packed_float2* points [[buffer(1)]], constant int& period [[buffer(2)]], uint index [[thread_position_in_grid]]) {
    const Cells<> cells{{}, 1.0F, 0.0F};
    const float2 point = float2(points[index]);
    const auto found = [&](const float2 at) __attribute__((always_inline)) { return cells(placed(at).tiled(int2(period))); };
    const auto here = found(point);
    output[index] = {here.identity(), found(point + float2(3 * period, -2 * period)).identity(), packed_float2(point + here.first.from)};
}

[[kernel]] void tile_probe(device packed_float3* output [[buffer(0)]],
    const device packed_float2* points [[buffer(1)]],
    constant packed_float4& tile [[buffer(2)]],
    constant packed_float2& reach [[buffer(3)]],
    uint index [[thread_position_in_grid]]) {
    const metal::float2x2 sides(float4(tile).xy, float4(tile).zw);
    const metal_octaves_parameters octaves{.detail = 3.0F, .roughness = 0.6F, .lacunarity = 2.0F};
    const auto laid = [&](const auto pattern, const float2 at) { return pattern.repeating(sides, float2(reach))(at).value; };
    const auto drawn = [&](const float2 at) {
        return float3(laid(fbm(5U, octaves), at),
            laid(gabor_noise(Wavelets<>{3.0F, 0.2F, 8U, {0.4F}}, 5U), at),
            laid(Cells<>{{}, 1.0F, 0.0F}.difference().octaves(Octaves<metal_fractal_code_fbm, 2U>{octaves}), at));
    };
    const float2 point = float2(points[index / 3U]);
    output[index] = packed_float3(drawn(point + (index % 3U == 1U ? sides[0] : index % 3U == 2U ? sides[1] : float2(0.0F))));
}

// --- [BOOLEAN_MODEL]

[[kernel]] void boolean_probe(device float* output [[buffer(0)]],
    const device packed_float2* points [[buffer(1)]],
    constant float& share [[buffer(2)]],
    constant float& pixel [[buffer(3)]],
    constant uint& staggered [[buffer(4)]],
    uint index [[thread_position_in_grid]]) {
    constexpr uint visits = 64U;
    const Boolean_model law{.share = share, .size = 1.0F, .least = 0.5F, .ratio = 1.0F, .levels = staggered != 0U ? 1U : 16U, .staggered = staggered != 0U, .scatter = 0.25F};
    const auto beside = [](const Dual<2> held, const Dual<2> drawn) { return held + (1.0F - held) * drawn; };
    const auto painted = [&](const Dual<2> held, const Boolean_element<2> disc) { return beside(held, shape_coverage(length(disc.local) - 1.0F)); };
    const auto merged = [&](const Dual<2> held, const Dual<2> drawn, const Boolean_level level) { return beside(held, drawn * level.seen + level.covered()); };
    output[index] = boolean_fold<2, visits>(law, float2(points[index]), metal::float2x2(pixel), 0x9E3779B9U, Dual<2>(0.0F), painted, merged).value;
}
#endif
