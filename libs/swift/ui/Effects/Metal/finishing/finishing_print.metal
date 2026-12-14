#include "graphics/shading/filter.h"
#include "graphics/shading/finishing.h"
#include "graphics/shading/noise.h"
#include "viewport/viewport.h"

using namespace finishing;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr sampler artwork_pixel(coord::pixel, address::clamp_to_edge, filter::linear);
constexpr sampler artwork_nearest(coord::pixel, address::clamp_to_edge);
constexpr sampler artwork_uv(coord::normalized, address::repeat, filter::linear);

// --- [MODELS] --------------------------------------------------------------------------

struct Wash_halves {
    float2x4 left;
    float2x4 right;

    friend auto operator+(const Wash_halves x, const Wash_halves y) -> Wash_halves { return {x.left + y.left, x.right + y.right}; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [STRUCTURE_TENSOR]

static inline auto ink_shade(const float4 input) -> float { return 1.0F - saturate(rec709_luma(unpremultiply(input).rgb)); }

static inline auto tensor_direction(const float3 tensor) -> float3 {
    const float2 principal(tensor.x - tensor.y, 2.0F * tensor.z);
    const float strength = length(principal);
    const float2 orientation = strength > FLT_EPSILON ? principal / strength : float2(1.0F, 0.0F);
    return float3(orientation, saturate(strength / max(tensor.x + tensor.y, FLT_EPSILON)));
}

static inline auto ink_tone(const float4 colors, const float4 paper, const float coverage, const float alpha) -> float4 { return mix(paper, colors, saturate(coverage)) * alpha; }

// --- [WATERCOLOR]

template <typename Region>
[[gnu::always_inline]] static inline auto wash_flattened(const texture2d<float, access::sample> source, const float2 p, const float spacing, const Region matches) -> float4 {
    const float4 center = source.sample(artwork_pixel, p);
    const auto tap = [&](const int column, const int row) {
        const float2 at = p + float2(float(column), float(row)) * spacing;
        const float4 color = source.sample(artwork_pixel, at);
        const float weight = matches(at) ? color.a : 0.0F;
        const float luma = rec709_luma(unpremultiply(color).rgb);
        return float2x4(float4(color.rgb * float(weight > 0.0F), weight), float4(luma * weight, luma * luma * weight, 0.0F, 0.0F));
    };
    const auto halves = [&](const int row) -> Wash_halves {
        const float2x4 middle = tap(0, row);
        return {tap(-2, row) + tap(-1, row) + middle, middle + tap(1, row) + tap(2, row)};
    };
    const auto measured = [](const float2x4 sums) {
        const float weight = sums[0].w;
        const float mean = sums[1].x / max(weight, FLT_MIN);
        const float variance = max(0.0F, sums[1].y / max(weight, FLT_MIN) - mean * mean);
        return float2x4(float4(sums[0].rgb / max(weight, FLT_MIN), variance), float4(weight));
    };
    const auto choose = [](const float2x4 x, const float2x4 y) {
        const float left = x[0].a + 0.002F / max(x[1].x, FLT_MIN);
        const float right = y[0].a + 0.002F / max(y[1].x, FLT_MIN);
        return left <= right ? x : y;
    };
    const Wash_halves level = halves(0);
    const Wash_halves above = halves(-2) + halves(-1) + level;
    const Wash_halves below = level + halves(1) + halves(2);
    const float2x4 first = choose(measured(above.left), measured(above.right));
    const float2x4 second = choose(measured(below.left), measured(below.right));
    return float4(choose(first, second)[0].rgb * center.a, center.a);
}

template <typename Region_edge>
[[gnu::always_inline]] static inline auto wash_applied(
    const texture2d<float, access::sample> pigment, const texture2d<float, access::sample> paper, const float2 at, const float4 settings, const float4 controls, const Region_edge region_edge)
    -> float4 {
    const float2 extent(pigment.get_width(), pigment.get_height());
    const float2 field = at / controls.x;
    const uint seed = as_type<uint>(controls.y);
    const float2 tide(gradient_noise(field, seed), gradient_noise(field, branch(seed, 1U)));
    const float2 phase = at + settings.y * tide;
    const float4 paint = unpremultiply(pigment.sample(artwork_pixel, phase));
    const auto lightness = [&](const float2 p) { return rec709_luma(unpremultiply(pigment.sample(artwork_pixel, p)).rgb); };
    const float difference = length(central_difference(lightness, phase, 1.0F));
    const float edge = max(smoothstep(0.015F, 0.15F, difference), region_edge(phase));
    const float height = paper.sample(artwork_uv, at * controls.z / extent).r;
    const float density = max(0.0F, 1.0F + settings.x * edge + settings.z * (height - 0.5F) + settings.w * tide.y * edge);
    const float3 absorbed = powr(clamp(paint.rgb, 1e-5F, 1.0F), float3(density));
    return float4((absorbed + max(0.0F, paint.rgb - 1.0F)) * paint.a, paint.a);
}

// --- [SPOT_PRINTING]

static inline auto plate_density(const float3 color, const float3 paper) -> float3 { return -log(clamp(color / max(paper, 1e-5F), 1e-5F, 1.0F)); }

// --- [COMPOSITION] ---------------------------------------------------------------------

// --- [STRUCTURE_TENSOR]

[[kernel]] void finishing_ink_tensor(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], texture2d<float, access::sample> source [[texture(1)]], const uint2 id [[thread_position_in_grid]]) {
    const auto luminance = [&](const float2 p) { return rec709_luma(unpremultiply(source.sample(artwork_pixel, p)).rgb); };
    const float2 gradient = central_difference(luminance, viewport::sample_position(id), 1.0F);
    output.write(float4(gradient * gradient, gradient.x * gradient.y, 1.0F), id);
}

[[kernel]] void finishing_ink_tensor_blur(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    texture2d<float, access::sample> tensor [[texture(1)]],
    const constant float4& settings [[buffer(0)]],
    const uint2 id [[thread_position_in_grid]]) {
    const float2 direction = settings.y > 0.0F ? float2(0.0F, 1.0F) : float2(1.0F, 0.0F);
    const float2 at = viewport::sample_position(id);
    const auto pair = [&](const float near) {
        const float2 lanes = float2(near, near + 1.0F);
        const float2 weights = gaussian_weight(lanes * lanes, settings.x);
        const float weight = weights.x + weights.y;
        const float2 reach = direction * (near + weights.y / max(weight, FLT_MIN));
        return (tensor.sample(artwork_pixel, at + reach) + tensor.sample(artwork_pixel, at - reach)) * weight;
    };
    const float4 result = tensor.read(id) + pair(1.0F) + pair(3.0F);
    output.write(float4(result.xyz / result.w, 1.0F), id);
}

// --- [INK_CONTOURS]

[[kernel]] void finishing_ink_dog(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    texture2d<float, access::sample> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> tensor [[texture(2)]],
    const constant float4& settings [[buffer(0)]],
    const uint2 id [[thread_position_in_grid]]) {
    const float3 form = tensor_direction(tensor.read(id).xyz);
    const float2 axis = bearing(0.5F * atan2(form.y, form.x));
    const float2 p = viewport::sample_position(id);
    const auto shade = [&](const auto i) {
        const float offset = 0.5F * float(i) * settings.x;
        const float2 weights = gaussian_weight(float2(offset * offset, offset * offset / 2.56F), settings.x * 0.7F);
        const float luma = 1.0F - ink_shade(source.sample(artwork_pixel, p + offset * axis));
        return float4(weights * luma, weights);
    };
    const auto sum = [&](const auto... i) { return (... + shade(i)); };
    const float4 mean = sum(-5, -4, -3, -2, -1, 0, 1, 2, 3, 4, 5);
    output.write(float4(mean.y / mean.w - mean.x / mean.z, float2(-axis.y, axis.x), form.z), id);
}

[[kernel]] void finishing_ink_contours(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    texture2d<float, access::sample> dog [[texture(2)]],
    const constant float4* const words [[buffer(0)]],
    const uint2 id [[thread_position_in_grid]]) {
    const float2 p = viewport::sample_position(id);
    const float4 local = dog.sample(artwork_pixel, p);
    const float4 settings = words[0];
    const float reach = settings.x * settings.w * local.w;
    const auto term = [&](const auto i) {
        const float weight = gaussian_weight(float(i * i), 1.25F);
        return float2(dog.sample(artwork_pixel, p + float(i) * reach * local.yz).x, 1.0F) * weight;
    };
    const auto sum = [&](const auto... i) { return (... + term(i)); };
    const float2 response = sum(-3, -2, -1, 0, 1, 2, 3);
    const float intensity = response.x / response.y;
    const float coverage = smoothstep(settings.y, settings.y + settings.z, intensity);
    output.write(ink_tone(words[1], words[2], coverage, source.read(id).a), id);
}

// --- [IMAGE_HATCH]

[[kernel]] void finishing_image_hatch(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> tensor [[texture(2)]],
    const constant float4* const words [[buffer(0)]],
    const uint2 id [[thread_position_in_grid]]) {
    const float4 input = source.read(id);
    const float3 form = tensor_direction(tensor.read(id).xyz);
    const float2 angle = mix(bearing(words[0].x * 2.0F), -form.xy, smoothstep(0.05F, 0.4F, form.z));
    const float tangent = 0.5F * atan2(angle.y, angle.x);
    const float2 at = viewport::sample_position(id);
    const float shade = ink_shade(input);
    const auto layered = [&](const auto& self, const float uncovered, const uint index) -> float {
        const auto stroke = [&] {
            const float4 plate = words[4U + index * 2U];
            const float4 controls = words[5U + index * 2U];
            const float2 canvas = rotation(-(plate.x + words[0].x)) * at;
            const float2 pitch(max(plate.y, plate.w * 0.85F), plate.y);
            const float turn = tangent - words[0].x;
            const float2 cell = floor(canvas / pitch);
            const float3 randomness = unit_draws(pcg(uint3(as_type<uint2>(int2(cell)), as_type<uint>(words[0].y) + index)));
            const float2 origin = (cell + 0.5F + (randomness.xy - 0.5F) * controls.y) * pitch;
            const float2 local = rotation(-turn) * (canvas - origin);
            const float tone = smoothstep(plate.z, plate.z + controls.x, shade);
            const float length = plate.w * mix(0.5F, 1.0F, randomness.z);
            const float mark = field_stroke(local.y, controls.z * mix(0.55F, 1.0F, randomness.y), 1.0F);
            const float cap = 1.0F - smoothstep(0.6F * length, length, abs(local.x) * 2.0F);
            return 1.0F - mark * cap * tone;
        };
        const auto inked = [&] { return shade > words[4U + index * 2U].z ? uncovered * stroke() : uncovered; };
        return index < uint(words[0].z) ? self(self, inked(), index + 1U) : uncovered;
    };
    output.write(ink_tone(words[1], words[2], 1.0F - layered(layered, 1.0F, 0U), input.a), id);
}

// --- [WATERCOLOR]

[[kernel]] void finishing_wash_flatten(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    texture2d<float, access::sample> source [[texture(1)]],
    const constant float& spacing [[buffer(0)]],
    const uint2 id [[thread_position_in_grid]]) {
    output.write(wash_flattened(source, viewport::sample_position(id), spacing, [](const float2) { return true; }), id);
}

[[kernel]] void finishing_wash_flatten_regions(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    texture2d<float, access::sample> source [[texture(1)]],
    texture2d<uint, access::read> regions [[texture(2)]],
    const constant float& spacing [[buffer(0)]],
    const uint2 id [[thread_position_in_grid]]) {
    const uint label = regions.read(id).r;
    const auto same = [&](const float2 p) { return regions.read(artwork_nearest, int2(floor(p))).r == label; };
    output.write(wash_flattened(source, viewport::sample_position(id), spacing, same), id);
}

[[kernel]] void finishing_watercolor(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    texture2d<float, access::sample> pigment [[texture(1)]],
    texture2d<float, access::sample> paper [[texture(2)]],
    const constant float4* const settings [[buffer(0)]],
    const uint2 id [[thread_position_in_grid]]) {
    output.write(wash_applied(pigment, paper, viewport::sample_position(id), settings[0], settings[1], [](const float2) { return 0.0F; }), id);
}

[[kernel]] void finishing_watercolor_regions(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    texture2d<float, access::sample> pigment [[texture(1)]],
    texture2d<float, access::sample> paper [[texture(2)]],
    texture2d<uint, access::read> regions [[texture(3)]],
    const constant float4* const settings [[buffer(0)]],
    const uint2 id [[thread_position_in_grid]]) {
    const auto edge = [&](const float2 p) {
        const int2 at = int2(floor(p));
        const uint label = regions.read(artwork_nearest, at).r;
        const auto differs = [&](const int2 direction) { return regions.read(artwork_nearest, at, direction).r != label; };
        return float(differs(int2(1, 0)) || differs(int2(0, 1)) || differs(int2(-1, 0)) || differs(int2(0, -1)));
    };
    output.write(wash_applied(pigment, paper, viewport::sample_position(id), settings[0], settings[1], edge), id);
}

// --- [SPOT_INK]

[[kernel]] void finishing_spot_ink(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    const constant float4* const settings [[buffer(0)]],
    const uint2 id [[thread_position_in_grid]]) {
    const float4 original = source.read(id);
    const float3 target = plate_density(unpremultiply(original).rgb, settings[0].rgb);
    const float4 options = settings[1];
    const uint count = uint(options.x);
    const auto density = [&](const uint i) { return plate_density(settings[2U + 2U * i].rgb, settings[0].rgb) * float(i < count); };
    const float4x3 plates(density(0U), density(1U), density(2U), density(3U));
    const float4 projected = target * plates;
    const float4x4 gram = transpose(plates) * plates + float4x4(0.002F);
    const float step_size = 1.0F / max(0.01F, length_squared(plates[0]) + length_squared(plates[1]) + length_squared(plates[2]) + length_squared(plates[3]));
    const auto solve = [&](const auto& self, const float4 value, const uint i) -> float4 {
        const float4 next = saturate(value + step_size * (projected - gram * value));
        return i < 17U ? self(self, next, i + 1U) : next;
    };
    const float4 coverage = solve(solve, float4(0.0F), 0U);
    const float2 position = viewport::sample_position(id);
    const float grain = options.y * gradient_noise(position * 0.65F, as_type<uint>(options.z));
    const auto screen = [&](const uint i) {
        const float4 plate = settings[3U + 2U * i];
        const float2 turn = bearing(plate.x) / plate.y;
        const rasm_metal_packed_float3x2 matrix{{packed_float2(turn), packed_float2(-turn.y, turn.x), packed_float2(0.0F)}};
        const auto shape = rasm_metal_spot_function_code(uint(settings[2U + 2U * i].w));
        return i < count ? plates[int(i)] * spot_coverage(shape, position - plate.zw, saturate(coverage[i] + grain), matrix, 0.0F) : float3(0.0F);
    };
    const float3 absorbed = screen(0U) + screen(1U) + screen(2U) + screen(3U);
    output.write(float4(settings[0].rgb * exp(-absorbed) * original.a, original.a), id);
}
