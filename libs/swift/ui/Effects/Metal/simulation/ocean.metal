#include "graphics/shading/color.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/optics.h"
#include "materials/finish_lighting.h"

#pragma METAL fp math_mode(relaxed)

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr constant float ocean_gravity = 9.80665F;
constexpr constant uint sixteenth_turns = 8U;
constexpr constant float2 sixteenth_roots[sixteenth_turns] = {float2(1.0F, 0.0F),
    float2(0.92387953F, 0.38268343F),
    float2(M_SQRT1_2_F, M_SQRT1_2_F),
    float2(0.38268343F, 0.92387953F),
    float2(0.0F, 1.0F),
    float2(-0.38268343F, 0.92387953F),
    float2(-M_SQRT1_2_F, M_SQRT1_2_F),
    float2(-0.92387953F, 0.38268343F)};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto turned(const float2 phase, const float4 waves) -> float4 { return phase.x * waves + phase.y * float4(-waves.y, waves.x, -waves.w, waves.z); }

template <typename Value, uint... At>
static inline auto collected(const Value value, metal::integer_sequence<uint, At...>) -> metal::array<float4, sizeof...(At)> {
    return {{value(At)...}};
}

template <typename Store, uint... At>
static inline auto each(const Store store, metal::integer_sequence<uint, At...>) -> void {
    (store(At), ...);
}

template <typename Wave>
static inline auto synthesized(const Wave wave, metal::integral_constant<uint, 1U>) -> metal::array<float4, 1U> {
    return {{wave(0U)}};
}

template <typename Wave, uint Count>
static inline auto synthesized(const Wave wave, metal::integral_constant<uint, Count>) -> metal::array<float4, Count> {
    constexpr uint middle = Count / 2U;
    const auto even = synthesized([&](const uint at) { return wave(2U * at); }, metal::integral_constant<uint, middle>{});
    const auto odd = synthesized([&](const uint at) { return wave(2U * at + 1U); }, metal::integral_constant<uint, middle>{});
    const auto joined = [&](const uint at) {
        const uint pair = at % middle;
        const float4 phased = turned(sixteenth_roots[pair * (sixteenth_turns / middle)], odd[pair]);
        return at < middle ? even[pair] + phased : even[pair] - phased;
    };
    return collected(joined, metal::make_integer_sequence<uint, Count>{});
}

static inline auto ocean_wave(const uint2 index, const uint resolution, const float size) -> float2 {
    const int2 frequency = int2(index) - metal::select(int2(0), int2(int(resolution)), index >= resolution / 2U);
    return float2(frequency) * (2.0F * M_PI_F / size);
}

static inline auto ocean_dispersion(const float wave, const float depth) -> float { return metal::fast::sqrt(ocean_gravity * wave * metal::fast::tanh(wave * depth)); }

static inline auto ocean_band(const uint cascade, const float wave, const float4 sizes) -> float {
    const float high_limit = 2.0F * M_PI_F * sizes.w / sizes[cascade];
    const float low_window = cascade == 2U ? 1.0F : metal::smoothstep(0.22F, 0.39F, wave / (2.0F * M_PI_F * sizes.w / sizes[cascade + 1U]));
    const float high_window = 1.0F - metal::smoothstep(0.64F, 1.0F, wave / high_limit);
    return low_window * high_window;
}

static inline auto ocean_spectral_density(const float2 wave, const float wavelength, const float4 weather) -> float {
    const float speed = metal::max(0.3F, metal::fast::length(weather.xy));
    const float nondimensional_fetch = ocean_gravity * weather.z / (speed * speed);
    const float peak = 22.0F * metal::fast::powr(ocean_gravity * ocean_gravity / (speed * weather.z), 1.0F / 3.0F);
    const float omega = ocean_dispersion(wavelength, weather.w);
    const float ratio = peak / omega;
    const float spread = omega < peak ? 0.07F : 0.09F;
    const float hump = (omega - peak) / (spread * peak);
    const float alpha = 0.076F * metal::fast::powr(nondimensional_fetch, -0.22F);
    const float peak_shape = metal::fast::powr(3.3F, metal::fast::exp(-0.5F * hump * hump));
    const float spectrum = alpha * (ocean_gravity * ocean_gravity) * metal::fast::powr(omega, -5.0F) * metal::fast::exp(-1.25F * ratio * ratio * ratio * ratio) * peak_shape;
    const float windward = metal::saturate(metal::dot(wave / wavelength, safe_normalize(weather.xy)));
    const float direction = 0.05F + 0.95F * windward * windward * windward;
    const float kh = wavelength * weather.w;
    const float tanh_kh = metal::fast::tanh(kh);
    const float domega = ocean_gravity * (tanh_kh + kh * (1.0F - tanh_kh * tanh_kh)) / (2.0F * omega);
    return spectrum * direction * domega * tanh_kh / wavelength;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void seed_ocean_spectrum(
    metal::texture2d_array<float, metal::access::write> output [[texture(0)]], const device float* const values [[buffer(0)]], const uint3 pixel [[thread_position_in_grid]]) {
    const Surface_words words{values};
    const float4 sizes = words[0];
    const float size = sizes[pixel.z];
    const float2 wave = ocean_wave(pixel.xy, output.get_width(), size);
    const float k = metal::fast::length(wave);
    const auto gaussian = [&]() {
        const uint seed = surface_seed(words[2].xy);
        const float band = ocean_band(pixel.z, k, sizes);
        const float density = ocean_spectral_density(wave, k, words[1]);
        const float variance = density * band * (0.5F * M_PI_F) / (size * size);
        const float2 sample = normal_draws(int4(int2(pixel.xy), int(pixel.z), 0), seed).xy;
        return sample * metal::fast::sqrt(variance);
    };
    output.write(float4(k > 0.0F ? gaussian() : float2(0.0F), 0.0F, 0.0F), pixel.xy, pixel.z);
}

[[kernel]] void evolve_ocean_spectrum(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::read> initial [[texture(1)]],
    const device float* const values [[buffer(0)]],
    const uint3 pixel [[thread_position_in_grid]]) {
    const Surface_words words{values};
    const float4 motion = words[1];
    const uint width = initial.get_width();
    const float2 wave = ocean_wave(pixel.xy, width, words[0][pixel.z]);
    const float k = metal::fast::length(wave);
    const float4 pair(initial.read(pixel.xy, pixel.z).xy, initial.read((width - pixel.xy) % width, pixel.z).xy * float2(1.0F, -1.0F));
    const float2 phase = bearing(ocean_dispersion(k, motion.x) * motion.y);
    const float2 h = turned(phase, pair).xy + turned(phase * float2(1.0F, -1.0F), pair).zw;
    const float2 h_i = float2(-h.y, h.x);
    const float2 chop = wave * (motion.z / metal::max(k, 1e-6F));
    output.write(float4(h * (1.0F - chop.x), chop.y * h_i - wave.x * h), pixel.xy, 2U * pixel.z);
    output.write(float4(h_i * (wave.y - motion.z * k), 0.0F, 0.0F), pixel.xy, 2U * pixel.z + 1U);
}

template <uint Radix>
[[kernel]] void inverse_transform(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::read> input [[texture(1)]],
    constant uint2& axis_span [[buffer(0)]],
    const uint3 butterfly [[thread_position_in_grid]]) {
    const uint axis = axis_span.x;
    const uint span = axis_span.y;
    const uint reach = input.get_width() / Radix;
    const uint within = butterfly.x % span;
    const uint first = (butterfly.x - within) * Radix + within;
    const float turn = 2.0F * float(within) / float(span * Radix);
    const auto at = [&](const uint along) { return axis == 0U ? uint2(along, butterfly.y) : uint2(butterfly.y, along); };
    const auto wave = [&](const uint tap) {
        const float angle = turn * float(tap);
        return turned(float2(metal::fast::cospi(angle), metal::fast::sinpi(angle)), input.read(at(butterfly.x + tap * reach), butterfly.z));
    };
    const auto waves = synthesized(wave, metal::integral_constant<uint, Radix>{});
    each([&](const uint tap) { output.write(waves[tap], at(first + tap * span), butterfly.z); }, metal::make_integer_sequence<uint, Radix>{});
}

template [[host_name("inverse_ocean_transform_2")]] [[kernel]] decltype(inverse_transform<2U>) inverse_transform<2U>;
template [[host_name("inverse_ocean_transform_4")]] [[kernel]] decltype(inverse_transform<4U>) inverse_transform<4U>;
template [[host_name("inverse_ocean_transform_8")]] [[kernel]] decltype(inverse_transform<8U>) inverse_transform<8U>;
template [[host_name("inverse_ocean_transform_16")]] [[kernel]] decltype(inverse_transform<16U>) inverse_transform<16U>;

template <bool Sky>
[[kernel]] void shade_ocean(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::sample> wave [[texture(1)]],
    metal::texture2d<float, metal::access::sample> sky [[texture(2)]],
    const device float* const values [[buffer(0)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    constexpr metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    constexpr metal::sampler tiled(metal::coord::normalized, metal::address::repeat, metal::filter::linear);
    const Surface_words words{values};
    const float4 domain = words[0];
    const float4 observer = words[1];
    const float4 light = words[2];
    const float3 sun = safe_normalize(light.xyz);
    const float2 size = float2(output.get_width(), output.get_height());
    const float2 uv = (float2(pixel) + 0.5F) / size;
    const float aspect = size.x / size.y;
    const float3 ray = view_ray(uv, aspect, words[3]);
    const auto environment = [&](const float3 heading) { return Sky ? sky.sample(smooth, sky_coordinate(heading, sun)).rgb : studio_environment(heading, float2(domain.w, 1.0F)); };
    const auto surface = [&]() {
        const auto distance = [&](const float3 bearing) { return observer.z / metal::max(-bearing.y, 0.0001F); };
        const float reach = distance(ray);
        const float2 point = observer.xy + ray.xz * reach;
        const float3 ahead = view_ray(uv + float2(1.0F / size.x, 0.0F), aspect, words[3]);
        const float3 down = view_ray(uv + float2(0.0F, 1.0F / size.y), aspect, words[3]);
        const float footprint = metal::max(metal::fast::length(ahead.xz * distance(ahead) - ray.xz * reach), metal::fast::length(down.xz * distance(down) - ray.xz * reach));
        const float3 close = 1.0F - metal::smoothstep(0.65F, 3.6F, footprint * float(wave.get_width()) / domain.xyz);
        const auto chop = [&](const uint cascade) { return wave.sample(tiled, point / domain[cascade], 2U * cascade).yz * close[cascade]; };
        const float2 origin = point - chop(0U) - chop(1U) - chop(2U);
        const auto relief = [&](const uint cascade) {
            const float2 tile = origin / domain[cascade];
            const float4 slope_fold(wave.sample(tiled, tile, 2U * cascade).w, wave.sample(tiled, tile, 2U * cascade + 1U).xy, 0.0F);
            return slope_fold * close[cascade] + float4(0.0F, 0.0F, 0.0F, (1.0F - close[cascade]) * (0.07F + metal::length_squared(slope_fold.xy)));
        };
        const float4 displaced = relief(0U) + relief(1U) + relief(2U);
        const float3 normal = safe_normalize(float3(-displaced.x, 1.0F, -displaced.y));
        const float3 reflection = metal::reflect(ray, normal);
        const float fresnel = fresnel_schlick(metal::saturate(-metal::dot(ray, normal)), 0.02037F);
        const float roughness = metal::saturate(domain.w + metal::fast::sqrt(displaced.w));
        const float3 reflected = metal::mix(environment(reflection), environment(safe_normalize(reflection + float3(0.0F, roughness, 0.0F))), roughness);
        const float3 half_vector = safe_normalize(sun - ray);
        const float azimuth = metal::saturate(metal::dot(normal, half_vector));
        const float sunlight = metal::fast::powr(azimuth, 2.0F / metal::max(0.0004F, roughness * roughness)) * light.w;
        const float foam = observer.w * metal::smoothstep(0.26F, 0.92F, -displaced.z);
        const float3 liquid = metal::mix(words[4].rgb * (0.5F + 0.5F * normal.y), reflected, fresnel) + sunlight * fresnel;
        return metal::mix(liquid, words[5].rgb * (0.5F + 0.5F * metal::saturate(metal::dot(normal, sun))), foam);
    };
    const float fade = metal::smoothstep(0.0F, 0.025F, -ray.y);
    const float3 color = ray.y < 0.0F ? metal::mix(environment(ray), surface(), fade) : environment(ray);
    output.write(float4(color, 1.0F), pixel);
}

template [[host_name("render_ocean")]] [[kernel]] decltype(shade_ocean<false>) shade_ocean<false>;
template [[host_name("render_ocean_with_sky")]] [[kernel]] decltype(shade_ocean<true>) shade_ocean<true>;
