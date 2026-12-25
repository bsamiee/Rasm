#include <metal_stdlib>

#include "graphics/effects/finishing.h"
#include "graphics/imaging/print/spot_colors.h"
#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/filter.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/sampling.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr metal::sampler artwork_nearest(metal::coord::pixel, metal::address::clamp_to_edge);
constexpr metal::sampler artwork_pixel(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
constexpr metal::sampler artwork_uv(metal::coord::normalized, metal::address::repeat, metal::filter::linear);

// --- [TYPES] ---------------------------------------------------------------------------

struct Wash_halves {
    metal::float2x4 left;
    metal::float2x4 right;

    friend auto operator+(const Wash_halves x, const Wash_halves y) -> Wash_halves { return {x.left + y.left, x.right + y.right}; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto texel_center(const uint2 id) -> float2 { return float2(id) + 0.5F; }

static inline auto ink_shade(const float4 input) -> float { return 1.0F - metal::saturate(straight_luma(input)); }

static inline auto ink_tone(const float4 ink, const float4 paper, const float coverage, const float alpha) -> float4 { return metal::mix(paper, ink, metal::saturate(coverage)) * alpha; }

static inline auto tensor_direction(const float3 tensor) -> float3 {
    const float2 principal(tensor.x - tensor.y, 2.0F * tensor.z);
    const float strength = metal::fast::length(principal);
    const float2 orientation = strength > FLT_EPSILON ? principal / strength : float2(1.0F, 0.0F);
    return float3(orientation, metal::saturate(strength / metal::max(tensor.x + tensor.y, FLT_EPSILON)));
}

static inline auto plate_density(const float3 color, const float3 paper) -> float3 { return -metal::fast::log(metal::clamp(color / metal::max(paper, 1e-5F), 1e-5F, 1.0F)); }

static inline auto region_sample(const metal::texture2d<float> image, const metal::texture2d<uint, metal::access::read> labels, const uint owner, const float2 position, const float4 fallback)
    -> float4 {
    const float2 texel = metal::clamp(position, 0.5F, float2(texture_extent(image)) - 0.5F) - 0.5F;
    const int2 base = int2(metal::floor(texel));
    const float2 phase = metal::fract(texel);
    const auto masked = [&](const int2 step) { return float(labels.read(artwork_nearest, base + step).r == owner); };
    const float2 horizontal(1.0F - phase.x, phase.x);
    const float4 support((1.0F - phase.y) * horizontal, phase.y * horizontal);
    const float4 inside(masked(int2(0, 0)), masked(int2(1, 0)), masked(int2(0, 1)), masked(int2(1, 1)));
    const float4 weights = support * inside;
    const float total = metal::dot(weights, float4(1.0F));
    const auto tap = [&](const uint index) { return weights[index] > 0.0F ? weights[index] * image.read(artwork_nearest, base + int2(index & 1U, index >> 1U)) : float4(0.0F); };
    return metal::all((inside == 1.0F) | (support == 0.0F)) ? image.sample(artwork_pixel, position) : total > 0.0F ? (tap(0U) + tap(1U) + tap(2U) + tap(3U)) / total : fallback;
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [INK]

[[kernel]] void ink_tensor(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float> source [[texture(1)]], const uint2 id [[thread_position_in_grid]]) {
    const auto luma = [&](const int2 offset) { return straight_luma(source.read(artwork_nearest, int2(id) + offset)); };
    const float2 gradient(luma(int2(1, 0)) - luma(int2(-1, 0)), luma(int2(0, 1)) - luma(int2(0, -1)));
    output.write(float4(gradient * gradient, gradient.x * gradient.y, 1.0F), id);
}

template <uint Column>
[[kernel]] void ink_tensor_blur(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> tensor [[texture(1)]],
    constant float& sigma [[buffer(0)]],
    const uint2 id [[thread_position_in_grid]]) {
    constexpr float2 direction(1U - Column, Column);
    const float2 at = texel_center(id);
    const auto pair = [&](const float near) {
        const float2 lanes = float2(near, near + 1.0F);
        const float2 weights = gaussian_weight(lanes * lanes, sigma);
        const float weight = weights.x + weights.y;
        const float2 reach = direction * (near + weights.y / metal::max(weight, FLT_MIN));
        return (tensor.sample(artwork_pixel, at + reach) + tensor.sample(artwork_pixel, at - reach)) * weight;
    };
    const float4 result = tensor.read(id) + pair(1.0F) + pair(3.0F);
    output.write(float4(result.xyz / result.w, 1.0F), id);
}

INSTANTIATE_KERNEL("ink_tensor_rows", ink_tensor_blur, 0U);
INSTANTIATE_KERNEL("ink_tensor_columns", ink_tensor_blur, 1U);

[[kernel]] void ink_response(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> tensor [[texture(2)]],
    constant shader_ink_contours& record [[buffer(0)]],
    const uint2 id [[thread_position_in_grid]]) {
    const float3 form = tensor_direction(tensor.read(id).xyz);
    const float2 axis = float2(metal::fast::sqrt(metal::saturate(0.5F + 0.5F * form.x)), metal::copysign(metal::fast::sqrt(metal::saturate(0.5F - 0.5F * form.x)), form.y));
    const float2 p = texel_center(id);
    const auto shade = [&](const int step) {
        const float offset = 0.5F * float(step) * record.width;
        const float2 weights = gaussian_weight(float2(offset * offset, offset * offset / 2.56F), record.width * 0.7F);
        return float4(weights * metal::saturate(straight_luma(source.sample(artwork_pixel, p + offset * axis))), weights);
    };
    const auto sum = [&](const auto... step) { return (... + shade(step)); };
    const float4 mean = sum(-5, -4, -3, -2, -1, 0, 1, 2, 3, 4, 5);
    output.write(float4(mean.y / mean.w - mean.x / mean.z, float2(-axis.y, axis.x), form.z), id);
}

[[kernel]] void ink_contours(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float> response [[texture(2)]],
    constant shader_ink_contours& record [[buffer(0)]],
    const uint2 id [[thread_position_in_grid]]) {
    const float2 p = texel_center(id);
    const float4 local = response.read(id);
    const float reach = record.width * record.coherence * local.w;
    const auto term = [&](const int step) { return float2(response.sample(artwork_pixel, p + float(step) * reach * local.yz).x, 1.0F) * gaussian_weight(float(step * step), 1.25F); };
    const auto sum = [&](const auto... step) { return (... + term(step)); };
    const float2 mean = sum(-3, -2, -1, 0, 1, 2, 3);
    const float shift = mean.x / mean.y - record.threshold;
    const float coverage = metal::smoothstep(0.0F, 1.0F, shift / metal::max(record.softness, FLT_MIN));
    output.write(ink_tone(record.ink, record.paper, coverage, source.read(id).a), id);
}

[[kernel]] void image_hatch(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> tensor [[texture(2)]],
    constant shader_image_hatch& record [[buffer(0)]],
    const constant shader_hatch_layer* const layers [[buffer(1)]],
    const uint2 id [[thread_position_in_grid]]) {
    const float4 input = source.read(id);
    const auto orientation = [&] {
        const float3 form = tensor_direction(tensor.read(id).xyz);
        const float2 heading = metal::mix(bearing(record.angle * 2.0F), -form.xy, record.orientation_strength * metal::smoothstep(0.05F, 0.4F, form.z));
        return metal::length_squared(heading) > FLT_EPSILON ? record.angle - 0.5F * metal::precise::atan2(heading.y, heading.x) : 0.0F;
    };
    const metal::float2x2 turned = rotation(metal::is_null_texture(tensor) ? 0.0F : orientation());
    const float2 at = texel_center(id);
    const float shade = ink_shade(input);
    const auto uncovered = [&](const uint index, const float held) {
        const auto passed = [&](const constant shader_hatch_layer& layer) {
            const float2 canvas = rotation(-(layer.angle + record.angle)) * at;
            const float2 pitch(metal::max(layer.spacing, layer.length * 0.85F), layer.spacing);
            const float2 cell = metal::floor(canvas / pitch);
            const float3 draws = unit_draws(pcg(uint3(as_type<uint2>(int2(cell)), record.seed + index)));
            const float2 origin = (cell + 0.5F + (draws.xy - 0.5F) * layer.jitter) * pitch;
            const float2 local = turned * (canvas - origin);
            const float tone = metal::smoothstep(0.0F, 1.0F, (shade - layer.onset) / layer.softness);
            const float length = layer.length * metal::mix(0.5F, 1.0F, draws.z);
            const float mark = field_stroke(local.y, layer.pressure * metal::mix(0.55F, 1.0F, draws.y), 1.0F);
            const float cap = 1.0F - metal::smoothstep(0.6F * length, length, metal::abs(local.x) * 2.0F);
            return 1.0F - mark * cap * tone;
        };
        return shade > layers[index].onset ? held * passed(layers[index]) : held;
    };
    output.write(ink_tone(record.ink, record.paper, 1.0F - fold(0U, record.layers, 1U, 1.0F, uncovered), input.a), id);
}

[[kernel]] void spot_ink(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    constant shader_spot_ink& record [[buffer(0)]],
    constant shader_ink_plate* const inks [[buffer(1)]],
    const uint2 id [[thread_position_in_grid]]) {
    const float4 original = source.read(id);
    const float3 target = plate_density(unpremultiply(original).rgb, record.paper);
    const auto density = [&](const uint i) { return i < record.count ? plate_density(inks[i].color, record.paper) : float3(0.0F); };
    const metal::float4x3 first(density(0U), density(1U), density(2U), density(3U));
    const metal::float4x3 second(density(4U), density(5U), density(6U), density(7U));
    const auto energy = [](const metal::float4x3 plates) { return metal::length_squared(plates[0]) + metal::length_squared(plates[1]) + metal::length_squared(plates[2]) + metal::length_squared(plates[3]); };
    const float stride = 1.0F / metal::max(0.01F, energy(first) + energy(second) + record.regularization);
    const auto improve = [&](const uint, const Plate_films held) {
        const float3 missing = target - first * held.first - second * held.second;
        const float drag = record.regularization * held.total();
        return Plate_films{metal::saturate(held.first + stride * (missing * first - drag)), metal::saturate(held.second + stride * (missing * second - drag))};
    };
    const Plate_films coverage = fold(0U, record.iterations, 1U, Plate_films{float4(0.0F), float4(0.0F)}, improve);
    const float2 position = texel_center(id);
    const float grain = record.grain > 0.0F ? record.grain * gradient_noise(position * record.grain_frequency, record.seed) : 0.0F;
    const Plate_films loaded{metal::select(float4(0.0F), metal::saturate(coverage.first + grain), uint4(0U, 1U, 2U, 3U) < record.count),
        metal::select(float4(0.0F), metal::saturate(coverage.second + grain), uint4(4U, 5U, 6U, 7U) < record.count)};
    const float allowed = metal::min(1.0F, record.ink_limit / metal::max(loaded.total(), FLT_MIN));
    const auto printed = [&](const uint i, const Band_spectrum under) {
        const constant shader_ink_plate& plate = inks[i];
        const float2 turn = bearing(plate.angle) / plate.spacing;
        const metal_packed_float3x2 screen{{packed_float2(turn), packed_float2(-turn.y, turn.x), packed_float2(0.0F)}};
        const float share = spot_coverage(plate.screen, position - plate.offset, loaded[i] * allowed, screen, 0.0F);
        const Band_spectrum film = Band_spectrum::reflecting(metal::saturate(plate.color / record.paper));
        return product(under, film.mapped([&](const float4 passed) { return metal::mix(float4(1.0F), passed, share); }));
    };
    const float3 light = fold(0U, record.count, 1U, Band_spectrum::reflecting(record.paper), printed).color();
    output.write(float4(light * original.a, original.a), id);
}

// --- [WATERCOLOR]

[[kernel]] void wash_flatten(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> source [[texture(1)]],
    metal::texture2d<uint, metal::access::read> regions [[texture(2)]],
    constant float& spacing [[buffer(0)]],
    const uint2 id [[thread_position_in_grid]]) {
    const float2 p = texel_center(id);
    const float4 center = source.sample(artwork_pixel, p);
    const bool scoped = !metal::is_null_texture(regions);
    const uint label = scoped ? regions.read(id).r : 0U;
    const auto tap = [&](const int column, const int row) {
        const float2 at = p + float2(float(column), float(row)) * spacing;
        const float4 color = scoped ? region_sample(source, regions, label, at, float4(0.0F)) : source.sample(artwork_pixel, at);
        const float weight = color.a;
        const float luma = straight_luma(color);
        return metal::float2x4(color, float4(luma * weight, luma * luma * weight, 0.0F, 0.0F));
    };
    const auto halves = [&](const int row) -> Wash_halves {
        const metal::float2x4 middle = tap(0, row);
        return {tap(-2, row) + tap(-1, row) + middle, middle + tap(1, row) + tap(2, row)};
    };
    const auto calmer = [](const float4 held, const metal::float2x4 sums) {
        const float weight = metal::max(sums[0].w, FLT_MIN);
        const float mean = sums[1].x / weight;
        const float score = metal::max(0.0F, sums[1].y / weight - mean * mean) + 0.002F / weight;
        return held.a <= score ? held : float4(sums[0].rgb / weight, score);
    };
    const Wash_halves level = halves(0);
    const Wash_halves above = halves(-2) + halves(-1) + level;
    const Wash_halves below = level + halves(1) + halves(2);
    const float4 flattened = calmer(calmer(calmer(calmer(float4(0.0F, 0.0F, 0.0F, INFINITY), above.left), above.right), below.left), below.right);
    output.write(float4(flattened.rgb * center.a, center.a), id);
}

[[kernel]] void watercolor(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> pigment [[texture(1)]],
    metal::texture2d<float> paper [[texture(2)]],
    metal::texture2d<uint, metal::access::read> regions [[texture(3)]],
    constant shader_watercolor& record [[buffer(0)]],
    const uint2 id [[thread_position_in_grid]]) {
    const float2 at = texel_center(id);
    const float2 field = at / record.scale;
    const float2 tide = record.bleed > 0.0F || record.bloom > 0.0F ? float2(gradient_noise(field, record.seed), gradient_noise(field, branch(record.seed, 1U))) : float2(0.0F);
    const float2 phase = at + record.bleed * tide;
    const bool scoped = !metal::is_null_texture(regions);
    const uint owner = scoped ? regions.read(id).r : 0U;
    const float4 center = pigment.read(id);
    const auto sample = [&](const float2 point) { return scoped ? region_sample(pigment, regions, owner, point, center) : pigment.sample(artwork_pixel, point); };
    const float4 paint = unpremultiply(sample(phase));
    const auto bordered = [&](const auto... step) { return (... || (regions.read(artwork_nearest, int2(id) + step).r != owner)); };
    const bool border = scoped && bordered(int2(1, 0), int2(0, 1), int2(-1, 0), int2(0, -1));
    const auto edge_response = [&] {
        const float2 gradient = central_difference([&](const float2 point) { return straight_luma(sample(point)); }, phase, 1.0F);
        return metal::smoothstep(record.edge_range.x, record.edge_range.y, metal::fast::length(gradient));
    };
    const float edge = border ? 1.0F : record.edge_darkening > 0.0F || record.bloom > 0.0F ? edge_response() : 0.0F;
    const auto height_at = [&] {
        const float2 extent = float2(texture_extent(pigment));
        const float2 surface = rotation(record.paper_angle) * (at - 0.5F * extent) + 0.5F * extent;
        return paper.sample(artwork_uv, surface * record.paper_repeat / extent).r;
    };
    const float height = record.granulation > 0.0F ? height_at() : 0.5F;
    const float density = metal::max(0.0F, 1.0F + record.edge_darkening * edge + record.granulation * (height - 0.5F) + record.bloom * tide.y * edge);
    const float3 absorbed = metal::fast::powr(metal::clamp(paint.rgb, 1e-5F, 1.0F), float3(density));
    output.write(float4((absorbed + metal::max(0.0F, paint.rgb - 1.0F)) * paint.a, paint.a), id);
}
