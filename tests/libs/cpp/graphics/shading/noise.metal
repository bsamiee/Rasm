#include "graphics/shading/noise.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/cells.h"
#include "graphics/shading/procedural.h"

// --- [VALUES] --------------------------------------------------------------------------

constant uint pattern_case [[function_constant(0)]];
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum shading_pattern_case : uint32_t {
    shading_pattern_case_gradient,
    shading_pattern_case_gradient_volume,
    shading_pattern_case_octaves,
    shading_pattern_case_eroded,
    shading_pattern_case_ridged,
    shading_pattern_case_wavelets,
    shading_pattern_case_phasor,
    shading_pattern_case_threshold,
    shading_pattern_case_distance,
    shading_pattern_case_border,
    shading_pattern_case_triangular_border
} shading_pattern_case;

typedef struct shading_pattern_sample {
    float value;
    float variance;
    packed_float2 slope;
    packed_float2 difference;
    float mean;
    float spread;
    float tiled;
    float shifted;
} shading_pattern_sample;

typedef struct shading_cell_sample {
    uint32_t identity;
    uint32_t shifted;
    packed_float2 site;
} shading_cell_sample;

static_assert(sizeof(shading_pattern_sample) == 40U && alignof(shading_pattern_sample) == 4U);
static_assert(sizeof(shading_cell_sample) == 16U && alignof(shading_cell_sample) == 4U);

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto cascade(const metal_fractal_code code, const float offset, const float gain, const float damping) -> Cascade { return {{3.0F, 0.5F, 2.0F}, {code, offset, gain}, damping, 0.0F, 0.6F}; }

template <typename Then>
static inline auto with_pattern(const shading_pattern_case pattern, const Then then) -> shading_pattern_sample {
    constexpr uint seed = 0x9E3779B9U;
    const auto noise = gradient_noise(seed);
    const Wavelets<> wavelets{3.0F, 0.2F, 8U, {0.4F}};
    switch (pattern) {
    case shading_pattern_case_gradient:
        return then(noise);
    case shading_pattern_case_gradient_volume:
        return then(field_of([noise](const auto at) {
            const auto depth = at.at[1] * 0.25F + 0.3F;
            return noise(Place<3, 2, decltype(at)::filtered, decltype(at)::repeats>{{{{at.at[0], at.at[1], depth}}}, at.pixel, int3(at.period, 0), at.stream, at.phase});
        }));
    case shading_pattern_case_octaves:
        return then(noise.octaves(cascade(metal_fractal_code_fbm, 0.0F, 0.0F, 0.0F)));
    case shading_pattern_case_eroded:
        return then(noise.octaves(cascade(metal_fractal_code_fbm, 0.0F, 0.0F, 2.0F)));
    case shading_pattern_case_ridged:
        return then(noise.octaves(cascade(metal_fractal_code_ridged_multifractal, 1.0F, 2.0F, 0.0F)));
    case shading_pattern_case_wavelets:
        return then(gabor_noise(wavelets, seed));
    case shading_pattern_case_phasor:
        return then(phasor_noise(wavelets, seed).shaped(Profile<Sine_shape>{}));
    case shading_pattern_case_threshold:
        return then(noise.shaped(smooth_step(0.05F, 0.25F)));
    case shading_pattern_case_distance:
        return then(Cells<>{{}, 1.0F, 0.0F}.distance());
    case shading_pattern_case_border:
        return then(Cells<>{{}, 1.0F, 0.2F}.border());
    case shading_pattern_case_triangular_border:
        return then(Cells<Polygon_norm>{{3.0F, 0.3F}, 1.0F, 0.0F}.border());
    }
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void pattern_probe(device shading_pattern_sample* output [[buffer(0)]],
    const device packed_float2* points [[buffer(1)]],
    constant packed_float4& pixel [[buffer(2)]],
    constant float& step [[buffer(3)]],
    constant int& period [[buffer(4)]],
    uint index [[thread_position_in_grid]]) {
    constexpr uint side = 16U;
    const float2 point = float2(points[index]);
    const metal::float2x2 frame(float4(pixel).xy, float4(pixel).zw);
    output[index] = with_pattern(shading_pattern_case(pattern_case), [&](const auto pattern) {
        const auto level = pattern(point);
        const auto seen = pattern(point, frame);
        const auto across = [&](const float2 axis) { return (pattern(point + step * axis).value - pattern(point - step * axis).value) / (2.0F * step); };
        const float2 sums = fold(Steps<side * side>(), float2(0.0F), [&](const uint tap, const float2 held) {
            const float2 corner = (float2(tap % side, tap / side) + 0.5F) / float(side) - 0.5F;
            const float drawn = pattern(point + frame * corner).value;
            return held + float2(drawn, drawn * drawn) / float(side * side);
        });
        const auto tiles = pattern.tiled(int2(period, 0));
        return shading_pattern_sample{seen.value,
            seen.variance,
            packed_float2(level.slope),
            packed_float2(across(float2(1.0F, 0.0F)), across(float2(0.0F, 1.0F))),
            sums.x,
            sums.y - sums.x * sums.x,
            tiles(point).value,
            tiles(point + float2(-2 * period, 0)).value};
    });
}

[[kernel]] void cell_probe(device shading_cell_sample* output [[buffer(0)]], const device packed_float2* points [[buffer(1)]], constant int& period [[buffer(2)]], uint index [[thread_position_in_grid]]) {
    const Cells<> cells{{}, 1.0F, 0.0F};
    const float2 point = float2(points[index]);
    const auto found = [&](const float2 at) { return cells(placed(at).tiled(int2(period))); };
    const auto here = found(point);
    output[index] = {here.identity(), found(point + float2(3 * period, -2 * period)).identity(), packed_float2(point + here.first.from)};
}
#endif
