#include "graphics/effects/ocean.h"
#include "graphics/shading/color.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/numerics/fourier.h"
#include "graphics/shading/optics.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/surface_layers.h"
#include "materials/surface_words.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float ocean_gravity = 9.80665F;

// --- [OPERATIONS] ----------------------------------------------------------------------

static constexpr auto ocean_lines(const uint size) -> uint { return size >= 512U ? 1U : size < 512U / size ? size : 512U / size; }

static constexpr auto ocean_gain(const uint size) -> float { return float(size) / float(shader_ocean_fft_radix); }

static inline auto ocean_wave(const uint2 index, const uint resolution, const float size) -> float2 {
    const int2 frequency = int2(index) - metal::select(int2(0), int2(int(resolution)), index >= resolution / 2U);
    return float2(frequency) * (2.0F * M_PI_F / size);
}

static inline auto ocean_band(const uint cascade, const float wave, const float3 sizes, const uint resolution) -> float {
    const float nyquist = M_PI_F * float(resolution);
    const float high_limit = nyquist / sizes[cascade];
    const float low_window = cascade + 1U == shader_ocean_bands ? 1.0F : metal::smoothstep(0.22F, 0.39F, wave * sizes[cascade + 1U] / nyquist);
    const float high_window = 1.0F - metal::smoothstep(0.64F, 1.0F, wave / high_limit);
    return low_window * high_window;
}

static inline auto ocean_spectral_density(const float2 wave, const float k, constant shader_ocean_spectrum& sea) -> float {
    const float speed = metal::max(sea.minimum_wind_speed, metal::fast::length(sea.wind));
    const float nondimensional_fetch = ocean_gravity * sea.fetch / (speed * speed);
    const float peak = 22.0F * metal::fast::powr(ocean_gravity * ocean_gravity / (speed * sea.fetch), 1.0F / 3.0F);
    const float kh = k * sea.depth;
    const float tanh_kh = metal::precise::tanh(kh);
    const float omega = metal::fast::sqrt(ocean_gravity * k * tanh_kh);
    const float ratio = peak / omega;
    const float spread = omega < peak ? 0.07F : 0.09F;
    const float hump = (omega - peak) / (spread * peak);
    const float alpha = 0.076F * metal::fast::powr(nondimensional_fetch, -0.22F);
    const float peak_shape = metal::fast::powr(sea.peak_enhancement, metal::fast::exp(-0.5F * hump * hump));
    const float spectrum = alpha * (ocean_gravity * ocean_gravity) * metal::fast::powr(omega, -5.0F) * metal::fast::exp(-1.25F * ratio * ratio * ratio * ratio) * peak_shape;
    const float windward = metal::saturate(metal::dot(wave / k, safe_normalize(sea.wind)));
    const float aligned = sea.directional_spread > 0.0F ? metal::fast::powr(windward, sea.directional_spread) : 1.0F;
    const float direction = metal::mix(sea.isotropic_share, 1.0F, aligned);
    const float domega = ocean_gravity * (tanh_kh + kh * (1.0F - tanh_kh * tanh_kh)) / (2.0F * omega);
    return spectrum * direction * domega * tanh_kh / k;
}

static inline auto ocean_dispersion(const float wave, const float depth) -> float { return metal::fast::sqrt(ocean_gravity * wave * metal::precise::tanh(wave * depth)); }

static inline auto ocean_phase(const float omega, const float2 seconds) -> float2 {
    const float frequency = omega * (0.5F * M_1_PI_F);
    const float phase = 2.0F * (period_product(frequency, seconds.x) + period_product(frequency, seconds.y));
    return float2(metal::fast::cospi(phase), metal::fast::sinpi(phase));
}

template <typename Value, uint... Band>
static inline auto ocean_sum(const Value value, metal::integer_sequence<uint, Band...>) -> decltype(value(0U)) {
    return (... + value(Band));
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void seed_ocean_spectrum(
    metal::texture2d_array<float, metal::access::write> output [[texture(0)]], constant shader_ocean_spectrum& sea [[buffer(0)]], const uint3 pixel [[thread_position_in_grid]]) {
    const float size = sea.sizes[pixel.z];
    const uint resolution = output.get_width();
    const float2 wave = ocean_wave(pixel.xy, resolution, size);
    const float k = metal::fast::length(wave);
    const auto gaussian = [&]() {
        const float band = ocean_band(pixel.z, k, sea.sizes, resolution);
        const float density = ocean_spectral_density(wave, k, sea);
        const float variance = density * band * (0.5F * M_PI_F) / (size * size);
        const float2 sample = normal_draws(int4(int2(pixel.xy), int(pixel.z), 0), sea.seed).xy;
        return sample * (metal::fast::sqrt(variance) * ocean_gain(resolution));
    };
    output.write(float4(k > 0.0F ? gaussian() : float2(0.0F), 0.0F, 0.0F), pixel.xy, pixel.z);
}

template <uint Size>
[[kernel]] void evolve_rows(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::read> initial [[texture(1)]],
    constant shader_ocean_evolution& motion [[buffer(0)]],
    const uint3 element [[thread_position_in_grid]],
    const uint3 local [[thread_position_in_threadgroup]]) {
    threadgroup float4 lines[2U * Size * ocean_lines(Size)];
    const uint cascade = element.z / shader_ocean_wave_maps_per_band;
    const float size = motion.sizes[cascade];
    const auto evolved = [&](const uint column) {
        const uint2 pixel(column, element.y);
        const float2 wave = ocean_wave(pixel, Size, size);
        const float k = metal::fast::length(wave);
        const float2 a = initial.read(pixel, cascade).xy;
        const float2 b = initial.read((Size - pixel) % Size, cascade).xy * float2(1.0F, -1.0F);
        const float2 phase = ocean_phase(ocean_dispersion(k, motion.depth), motion.time);
        const float2 h = phase.x * (a + b) + phase.y * float2(b.y - a.y, a.x - b.x);
        const float2 h_i = float2(-h.y, h.x);
        const float2 slope = metal::select(wave, float2(0.0F), pixel == Size / 2U);
        const float2 chop = k > 0.0F ? slope * (motion.choppiness / k) : float2(0.0F);
        return element.z % shader_ocean_wave_maps_per_band == 0U ? float4(h * (1.0F - chop.x), chop.y * h_i - slope.x * h) : float4(h_i * (slope.y - metal::dot(slope, chop)), 0.0F, 0.0F);
    };
    const auto store = [&](const uint column, const float4 value) { output.write(value, uint2(column, element.y), element.z); };
    const Fourier_line line{Size, local.x, Size / uint(shader_ocean_fft_radix)};
    const Fourier_waves waves = line(Fourier_line::storage(lines, Size, local.y), -1.0F, evolved);
    each(line.lane, Size, line.lanes, [&](const uint at) { store(at, waves(at)); });
}

template <uint Size>
[[kernel]] void transform_columns(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::read> input [[texture(1)]],
    const uint3 element [[thread_position_in_grid]],
    const uint3 local [[thread_position_in_threadgroup]]) {
    threadgroup float4 lines[2U * Size * ocean_lines(Size)];
    const auto read = [&](const uint row) { return input.read(uint2(element.y, row), element.z); };
    const auto store = [&](const uint row, const float4 value) { output.write(value / ocean_gain(Size), uint2(element.y, row), element.z); };
    const Fourier_line line{Size, local.x, Size / uint(shader_ocean_fft_radix)};
    const Fourier_waves waves = line(Fourier_line::storage(lines, Size, local.y), -1.0F, read);
    each(line.lane, Size, line.lanes, [&](const uint at) { store(at, waves(at)); });
}

#define INSTANTIATE_OCEAN_FFT(size) \
    INSTANTIATE_KERNEL("evolve_ocean_rows_" #size, evolve_rows, uint(size)); \
    INSTANTIATE_KERNEL("transform_ocean_columns_" #size, transform_columns, uint(size))

INSTANTIATE_OCEAN_FFT(16);
INSTANTIATE_OCEAN_FFT(32);
INSTANTIATE_OCEAN_FFT(64);
INSTANTIATE_OCEAN_FFT(128);
INSTANTIATE_OCEAN_FFT(256);
INSTANTIATE_OCEAN_FFT(512);
INSTANTIATE_OCEAN_FFT(1024);

#undef INSTANTIATE_OCEAN_FFT

[[kernel]] void ocean_foam(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d_array<float, metal::access::read> waves [[texture(1)]],
    const metal::texture2d_array<float> history [[texture(2)]],
    constant shader_ocean_foam& foam [[buffer(0)]],
    const uint3 at [[thread_position_in_grid]]) {
    constexpr metal::sampler tiled(metal::coord::normalized, metal::address::repeat, metal::filter::linear);
    const float2 uv = (float2(at.xy) + 0.5F) / float2(output.get_width(), output.get_height());
    const float live = metal::smoothstep(foam.breaking.x, foam.breaking.y, -waves.read(at.xy, shader_ocean_wave_maps_per_band * at.z + 1U).y);
    const float retained = foam.retention > 0.0F && !metal::is_null_texture(history) ? history.sample(tiled, uv - foam.displacement / foam.sizes[at.z], at.z).r * foam.retention : 0.0F;
    output.write(float4(metal::max(live, retained)), at.xy, at.z);
}

template <bool Sky>
[[kernel]] void shade_ocean(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::sample> wave [[texture(1)]],
    metal::texture2d<float, metal::access::sample> sky [[texture(2)]],
    metal::texture2d_array<float, metal::access::sample> foam_map [[texture(3)]],
    metal::texture2d<float> depth [[texture(4)]],
    constant shader_ocean_surface& sea [[buffer(0)]],
    constant shader_sky_air& air [[buffer(1)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    constexpr metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    constexpr metal::sampler tiled(metal::coord::normalized, metal::address::repeat, metal::filter::linear);
    constexpr metal::make_integer_sequence<uint, shader_ocean_bands> bands{};
    const float3 sun = Sky ? air.sun : safe_normalize(sea.sun);
    const float horizon = Sky ? horizon_angle(air.medium.planet_radius + air.altitude, air.medium.planet_radius) : 0.0F;
    const float2 size = float2(output.get_width(), output.get_height());
    const float2 uv = (float2(pixel) + 0.5F) / size;
    const float aspect = size.x / size.y;
    const auto direction = [&](const float2 offset) { return view_ray(uv + offset / size, aspect, float4(sea.camera.direction, sea.camera.spread)); };
    const float3 ray = direction(float2(0.0F));
    const auto environment = [&](const float3 heading) { return Sky ? sky.sample(smooth, sky_coordinate(heading, sun, horizon)).rgb : studio_environment(heading, float2(sea.roughness, 1.0F)); };
    const auto water = [&] {
        const auto intersection = [&](const float3 bearing) { return sea.observer.xy + bearing.xz * (sea.observer.z / metal::max(-bearing.y, 0.0001F)); };
        const float2 point = intersection(ray);
        const float3 ahead = direction(float2(1.0F, 0.0F));
        const float3 down = direction(float2(0.0F, 1.0F));
        const float footprint = metal::max(metal::fast::length(intersection(ahead) - point), metal::fast::length(intersection(down) - point));
        const float3 close = 1.0F - metal::smoothstep(0.65F, 3.6F, footprint * float(wave.get_width()) / sea.sizes);
        const auto chop = [&](const uint band) { return wave.sample(tiled, point / sea.sizes[band], shader_ocean_wave_maps_per_band * band).yz * close[band]; };
        const float2 origin = point - ocean_sum(chop, bands);
        const auto relief = [&](const uint band) {
            const float2 tile = origin / sea.sizes[band];
            const uint plane = shader_ocean_wave_maps_per_band * band;
            const float3 slopes(wave.sample(tiled, tile, plane).w, wave.sample(tiled, tile, plane + 1U).xy);
            const float unresolved = (1.0F - close[band]) * (0.07F + metal::length_squared(slopes.xy));
            return float4(slopes * close[band], unresolved);
        };
        const float4 displaced = ocean_sum(relief, bands);
        const float3 normal = safe_normalize(float3(-displaced.x, 1.0F, -displaced.y));
        const float3 reflection = metal::reflect(ray, normal);
        const float fresnel = dielectric_fresnel(metal::saturate(-metal::dot(ray, normal)), sea.refractive_index);
        const float roughness = metal::saturate(metal::fast::sqrt(sea.roughness * sea.roughness + displaced.w));
        const float3 tangent = safe_normalize(metal::cross(normal, float3(0.0F, 0.0F, 1.0F)));
        const auto wet = [&] {
            auto surface = dielectric_surface(float3(0.0F), roughness);
            surface.ior = sea.refractive_index;
            return surface;
        };
        const auto surface = shading::viewed(shading::Base{wet(), shading::basis(normal, tangent)}, {-ray});
        const float3 reflected = Sky ? surface.gathered([&](const float3 heading, const float) { return environment(heading); }, sample_sequence(uint2(0U), 0U, 0U, 16U)) : fresnel * studio_environment(reflection, float2(roughness, 1.0F));
        const auto sun_at_surface = [&] {
            const float3 air_origin(0.0F, air.medium.planet_radius, 0.0F);
            return air.irradiance * solar_transport(air_origin, sun, air.medium, depth, air.solar_radius);
        };
        const float3 irradiance = Sky ? sun_at_surface() : float3(sea.sunlight);
        const float3 sunlight = irradiance * surface(float4(sun, Sky ? metal::fast::sin(air.solar_radius) : 0.0F));
        const float cap = metal::smoothstep(sea.breaking.x, sea.breaking.y, -displaced.z);
        const auto crest = [&](const uint band) { return foam_map.sample(tiled, origin / sea.sizes[band], band).r * close[band]; };
        const float foam = sea.foam_coverage * (metal::is_null_texture(foam_map) ? cap : metal::max(cap, metal::max3(crest(0U), crest(1U), crest(2U))));
        const auto attenuated = [&] {
            const float3 transmitted = metal::refract(ray, normal, 1.0F / sea.refractive_index);
            const float distance = sea.depth / metal::max(-transmitted.y, 0.0001F);
            return sea.water * metal::fast::exp(-sea.absorption * distance);
        };
        const float3 body = metal::any(sea.absorption > 0.0F) ? attenuated() : sea.water;
        const float3 liquid = (1.0F - fresnel) * body * (0.5F + 0.5F * normal.y) + reflected + sunlight;
        const float fade = metal::smoothstep(0.0F, metal::max(sea.horizon, sea.camera.spread / size.y), -ray.y);
        const float3 color = metal::mix(liquid, sea.foam * (0.5F + 0.5F * metal::saturate(metal::dot(normal, sun))), foam);
        return fade >= 1.0F ? color : metal::mix(environment(ray), color, fade);
    };
    const float3 color = ray.y >= 0.0F ? environment(ray) : water();
    output.write(float4(display_encoded(color, sea.encoding), 1.0F), pixel);
}

INSTANTIATE_KERNEL("render_ocean", shade_ocean, false);
INSTANTIATE_KERNEL("render_ocean_with_sky", shade_ocean, true);
