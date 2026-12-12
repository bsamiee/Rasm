#include "finish_lighting.h"
#include "graphics/shading/color.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/optics.h"

// --- [CONSTANTS] -------------------------------------------------------------------------

constexpr constant float ocean_gravity = 9.80665F;

// --- [OPERATIONS] ------------------------------------------------------------------------

static inline auto complex_product(const float2 a, const float2 b) -> float2 { return a.x * b + a.y * float2(-b.y, b.x); }

static inline auto ocean_wave(const uint2 index, const uint resolution, const float size) -> float2 {
    const int2 frequency = int2(index) - metal::select(int2(0), int2(int(resolution)), index >= resolution / 2U);
    return float2(frequency) * (2.0F * M_PI_F / size);
}

static inline auto ocean_dispersion(const float wave, const float depth) -> float { return metal::fast::sqrt(ocean_gravity * wave * metal::tanh(wave * depth)); }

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
    const float tanh_kh = metal::tanh(kh);
    const float domega = ocean_gravity * (tanh_kh + kh * (1.0F - tanh_kh * tanh_kh)) / (2.0F * omega);
    return spectrum * direction * domega * tanh_kh / wavelength;
}

static inline auto synthesized_surface(const metal::texture2d_array<float, metal::access::sample> waves, const float2 point, const float footprint, const float4 domain) -> metal::float2x4 {
    constexpr metal::sampler smooth(metal::coord::normalized, metal::address::repeat, metal::filter::linear);
    const float cell = 1.0F / float(waves.get_width());
    const auto contribution = [&](const uint cascade) {
        const float size = domain[cascade];
        const float2 uv = point / size;
        const uint layer = cascade * 3U;
        const float cutoff = footprint / (size * cell);
        const float close = 1.0F - metal::smoothstep(0.65F, 3.6F, cutoff);
        const float4 fine = waves.sample(smooth, uv, layer);
        const float4 slopes = waves.sample(smooth, uv, layer + 1U);
        const float4 curvature = waves.sample(smooth, uv, layer + 2U);
        const float surface_variance = (1.0F - close) * (0.07F + slopes.w * slopes.w + curvature.x * curvature.x);
        return metal::float2x4(float4(fine.x, fine.w, slopes.x, curvature.w) * close, float4(slopes.w * close, curvature.x * close, surface_variance, 0.0F));
    };
    return contribution(0U) + contribution(1U) + contribution(2U);
}

// --- [COMPOSITION] -----------------------------------------------------------------------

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
    const float4 sizes = words[0];
    const float4 motion = words[1];
    const uint width = initial.get_width();
    const uint reverse = 32U - uint(metal::ctz(width));
    const uint2 index = metal::reverse_bits(pixel.xy) >> reverse;
    const uint cascade = pixel.z / 3U;
    const uint kind = pixel.z % 3U;
    const float2 wave = ocean_wave(index, width, sizes[cascade]);
    const float k = metal::fast::length(wave);
    const float2 a = initial.read(index, cascade).xy;
    const float2 b = initial.read((width - index) % width, cascade).xy * float2(1.0F, -1.0F);
    const float2 phase = bearing(ocean_dispersion(k, motion.x) * motion.y);
    const float2 h = complex_product(a, phase) + complex_product(b, phase * float2(1.0F, -1.0F));
    const float2 h_i = float2(-h.y, h.x);
    const float2 directional = wave / metal::max(k, 1e-6F);
    const float2 chop = directional * motion.z;
    const float4 first = float4(h, chop.x * h_i);
    const float4 second = float4(chop.y * h_i, wave.x * h_i);
    const float4 third = float4(wave.y * h_i, -motion.z * k * h);
    output.write(kind == 0U ? first : kind == 1U ? second : third, pixel.xy, pixel.z);
}

[[kernel]] void inverse_ocean_transform(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::read> input [[texture(1)]],
    const device float* const values [[buffer(0)]],
    const uint3 pixel [[thread_position_in_grid]]) {
    const Surface_words words{values};
    const float4 stage = words[0];
    const uint axis = uint(stage.x);
    const uint count = 2U << uint(stage.y);
    const uint half_count = count >> 1U;
    const uint along = pixel[axis];
    const uint local = along & (count - 1U);
    const uint2 step = axis == 0U ? uint2(1U, 0U) : uint2(0U, 1U);
    const uint2 start = pixel.xy - step * (local & half_count);
    const float4 a = input.read(start, pixel.z);
    const float4 b = input.read(start + step * half_count, pixel.z);
    const float2 phase = bearing(2.0F * M_PI_F * float(local) / float(count));
    const float4 transformed = a + float4(complex_product(phase, b.xy), complex_product(phase, b.zw));
    output.write(transformed, pixel.xy, pixel.z);
}

template <bool Sky>
[[kernel]] void shade_ocean(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::sample> wave [[texture(1)]],
    metal::texture2d<float, metal::access::sample> sky [[texture(2)]],
    const device float* const values [[buffer(0)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    constexpr metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const Surface_words words{values};
    const float4 domain = words[0];
    const float4 observer = words[1];
    const float4 light = words[2];
    const float3 sun = safe_normalize(light.xyz);
    const float2 size = float2(output.get_width(), output.get_height());
    const float2 uv = (float2(pixel) + 0.5F) / size;
    const float aspect = size.x / size.y;
    const float3 ray = view_ray(uv, aspect, words[3]);
    const auto environment = [&](const float3 heading) {
        const float azimuth = metal::acos(metal::clamp(metal::dot(safe_normalize(heading.xz), safe_normalize(sun.xz)), -1.0F, 1.0F)) * M_1_PI_F;
        const float height = 0.5F + 0.5F * metal::copysign(metal::fast::sqrt(metal::abs(heading.y)), heading.y);
        return Sky ? sky.sample(smooth, float2(azimuth, height)).rgb : studio_environment(heading, float2(domain.w, 1.0F));
    };
    const auto surface = [&]() {
        const auto distance = [&](const float3 bearing) { return observer.z / metal::max(-bearing.y, 0.0001F); };
        const float reach = distance(ray);
        const float2 point = observer.xy + ray.xz * reach;
        const float3 ahead = view_ray(uv + float2(1.0F / size.x, 0.0F), aspect, words[3]);
        const float3 down = view_ray(uv + float2(0.0F, 1.0F / size.y), aspect, words[3]);
        const float footprint = metal::max(metal::fast::length(ahead.xz * distance(ahead) - ray.xz * reach), metal::fast::length(down.xz * distance(down) - ray.xz * reach));
        const auto waves = synthesized_surface(wave, point, footprint, domain);
        const auto displaced = synthesized_surface(wave, point - waves[0].yz, footprint, domain);
        const float3 normal = safe_normalize(float3(-displaced[1].x, 1.0F, -displaced[1].y));
        const float3 reflection = metal::reflect(ray, normal);
        const float fresnel = fresnel_schlick(metal::saturate(-metal::dot(ray, normal)), 0.02037F);
        const float roughness = metal::saturate(domain.w + metal::fast::sqrt(displaced[1].z));
        const float3 reflected = metal::mix(environment(reflection), environment(safe_normalize(reflection + float3(0.0F, roughness, 0.0F))), roughness);
        const float3 half_vector = safe_normalize(sun - ray);
        const float azimuth = metal::saturate(metal::dot(normal, half_vector));
        const float sunlight = metal::fast::powr(azimuth, 2.0F / metal::max(0.0004F, roughness * roughness)) * light.w;
        const float foam = observer.w * metal::smoothstep(0.26F, 0.92F, -displaced[0].w);
        const float3 liquid = metal::mix(words[4].rgb * (0.5F + 0.5F * normal.y), reflected, fresnel) + sunlight * fresnel;
        return metal::mix(liquid, words[5].rgb * (0.5F + 0.5F * metal::saturate(metal::dot(normal, sun))), foam);
    };
    const float fade = metal::smoothstep(0.0F, 0.025F, -ray.y);
    const float3 color = ray.y < 0.0F ? metal::mix(environment(ray), surface(), fade) : environment(ray);
    output.write(float4(color, 1.0F), pixel);
}

template [[host_name("render_ocean")]] [[kernel]] decltype(shade_ocean<false>) shade_ocean<false>;
template [[host_name("render_ocean_with_sky")]] [[kernel]] decltype(shade_ocean<true>) shade_ocean<true>;
