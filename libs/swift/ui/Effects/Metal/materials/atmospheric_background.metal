#include "graphics/shading/color.h"
#include "graphics/shading/noise.h"
#include "materials/surface_words.h"

// --- [MODELS] --------------------------------------------------------------------------

struct Atmosphere {
    float ground_radius;
    float ceiling_radius;
    float turbidity;
    float3 ground;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto sphere_distance(const float3 point, const float3 ray, const float radius) -> float2 {
    const float projection = metal::dot(point, ray);
    const float distance = metal::fast::length(point);
    const float discriminant = projection * projection + (radius - distance) * (radius + distance);
    const float delta = metal::sqrt(discriminant);
    return -projection + float2(-delta, delta);
}

static inline auto atmosphere_density(const float3 point, const Atmosphere atmosphere) -> float2 {
    const float altitude = metal::max(0.0F, metal::fast::length(point) - atmosphere.ground_radius);
    return metal::fast::exp(-altitude * float2(1.0F / 8.0F, 1.0F / 1.2F));
}

static inline auto transmittance(const float2 depth, const Atmosphere atmosphere) -> float3 {
    return metal::fast::exp(-depth.x * float3(0.005802F, 0.013558F, 0.033100F) - depth.y * (0.003996F * atmosphere.turbidity));
}

static inline auto optical_depth(const float3 point, const float3 sun, const Atmosphere atmosphere) -> float2 {
    const float reach = sphere_distance(point, sun, atmosphere.ceiling_radius).y;
    const float ground = sphere_distance(point, sun, atmosphere.ground_radius).x;
    const float step = reach / 8.0F;
    const auto density = [&](const auto... index) { return ((atmosphere_density(point + (float(index) + 0.5F) * step * sun, atmosphere)) + ...) * step; };
    return ground <= 0.0F || metal::isnan(ground) ? density(0U, 1U, 2U, 3U, 4U, 5U, 6U, 7U) : float2(1e4F);
}

static inline auto anisotropic_phase(const float cosine, const float g) -> float {
    const float d = metal::max(1e-5F, 1.0F + g * g - 2.0F * g * cosine);
    return (1.0F - g * g) * (0.25F * M_1_PI_F) / (d * metal::fast::sqrt(d));
}

static inline auto sky_scattering(const float3 origin, const float3 ray, const float3 sun, const Atmosphere atmosphere) -> float4 {
    const float ground = sphere_distance(origin, ray, atmosphere.ground_radius).x;
    const bool solid = ground > 0.0F;
    const float reach = solid ? ground : sphere_distance(origin, ray, atmosphere.ceiling_radius).y;
    const float step = reach / 24.0F;
    const float cosine = metal::dot(ray, sun);
    const float rayleigh = (3.0F / 16.0F) * M_1_PI_F * (1.0F + cosine * cosine);
    const float mie = anisotropic_phase(cosine, 0.76F);
    const float3 air_scattering = float3(0.005802F, 0.013558F, 0.033100F) * rayleigh;
    const float aerosol_scattering = 0.00365F * atmosphere.turbidity * mie;
    const auto finished = [](const metal::float2x3 state) { return state; };
    const auto scatter = [&](const auto& self, const metal::float2x3 accumulated, const uint index) -> metal::float2x3 {
        const float3 point = origin + ray * ((float(index) + 0.5F) * step);
        const float2 density = atmosphere_density(point, atmosphere) * step;
        const float2 view = accumulated[1].xy + 0.5F * density;
        const float3 light = transmittance(view + optical_depth(point, sun, atmosphere), atmosphere);
        const metal::float2x3 next = accumulated + metal::float2x3(light * (density.x * air_scattering + density.y * aerosol_scattering), float3(density, 0.0F));
        return index + 1U < 24U ? self(self, next, index + 1U) : finished(next);
    };
    const auto integrated = scatter(scatter, metal::float2x3(float3(0.0F), float3(0.0F)), 0U);
    const float3 view = transmittance(integrated[1].xy, atmosphere);
    const auto ground_light = [&]() {
        const float3 point = origin + ray * reach;
        const float3 normal = safe_normalize(point);
        const float3 sunlight = transmittance(optical_depth(point + 0.02F * normal, sun, atmosphere), atmosphere);
        return atmosphere.ground * view * sunlight * (M_1_PI_F * metal::saturate(metal::dot(normal, sun)));
    };
    return float4((integrated[0] + (solid ? ground_light() : float3(0.0F))) * 14.0F, solid ? 0.0F : rec709_luma(view));
}

static inline auto cloud_density(const float3 p, const float4 form, const float4 travel, const float footprint, const uint seed) -> float {
    const float altitude = (p.y - form.x) / (form.y - form.x);
    const float3 place = (p + float3(travel.x, 0.0F, travel.y) * travel.z) / travel.w;
    const float shape = metal::smoothstep(0.0F, 0.14F, altitude) * (1.0F - metal::smoothstep(0.49F, 1.0F, altitude));
    const auto filled = [&]() -> float {
        constexpr float erosion_weight = 0.23F;
        const float resolved = erosion_weight * metal::saturate(1.0F - 3.0F * footprint / travel.w);
        const float broad = 0.5F + 0.7F * fbm(3, float4(place * float3(0.72F, 0.6F, 0.72F), 0.0F), {2.0F, 0.51F, 2.07F}, seed);
        const float lifted = (broad - (1.0F - form.z)) * 3.1F;
        const auto erosion = [&] { return 0.5F + fbm(3, float4(place * 4.3F, 0.0F), {1.0F, 0.43F, 2.1F}, branch(seed, 1U)); };
        const bool eroded = resolved > 0.0F && lifted > -0.5F * resolved && lifted < 1.0F + 1.5F * resolved;
        return metal::saturate(eroded ? lifted - resolved * erosion() : lifted) * form.w * shape;
    };
    return shape > 0.0F ? filled() : 0.0F;
}

static inline auto cloud_transmission(const float3 p, const float3 sun, const float4 form, const float4 travel, const uint seed) -> float {
    const float step = 0.22F * (form.y - form.x);
    const auto probes = [&](const auto... index) { return (... + cloud_density(p + (float(index) + 0.5F) * step * sun, form, travel, step, seed)); };
    return metal::fast::exp(-step * probes(0U, 1U, 2U, 3U));
}

static inline auto cloud_opacity(const float3 ray, const float2 pixel, const Surface_words words) -> float4 {
    const float4 form = words[0];
    const float4 travel = words[1];
    const float4 light = words[2];
    const float4 quality = words[3];
    const uint seed = surface_seed(words[5].xy);
    const float aspect = ray.y;
    const float near = (form.x - quality.x) / aspect;
    const float far = (form.y - quality.x) / aspect;
    const float entry = metal::max(0.0F, metal::min(near, far));
    const float exit = metal::min(quality.z, metal::max(near, far));
    const float3 sun = safe_normalize(light.xyz);
    const float facing = metal::dot(ray, sun);
    const float phase = 0.78F * anisotropic_phase(facing, 0.61F) + 0.22F * anisotropic_phase(facing, -0.27F);
    const float jitter = ign_dither(pixel + words[5].xy);
    const uint count = uint(quality.y);
    const float step = (exit - entry) / float(count);
    const float3 start = float3(0.0F, quality.x, 0.0F) + ray * (entry + step * jitter);
    const auto march = [&](const auto& self, const float4 result, const uint index) -> float4 {
        const float3 point = start + ray * (float(index) * step);
        const auto incident = [&](const float density) {
            const float shadow = cloud_transmission(point, sun, form, travel, seed);
            const float optical = density * step;
            const float transmission = metal::fast::exp(-optical);
            const float powder = 1.0F - metal::fast::exp(-2.0F * optical);
            const float3 scattered = float3(0.34F, 0.44F, 0.62F) * 0.37F + float3(1.0F, 0.87F, 0.67F) * (light.w * phase * shadow * (0.65F + 0.35F * powder));
            return float4(result.rgb + result.a * scattered * (1.0F - transmission), result.a * transmission);
        };
        const float density = cloud_density(point, form, travel, step, seed);
        const float4 next = density > 1e-4F ? incident(density) : result;
        return index + 1U < count && next.a > 0.008F ? self(self, next, index + 1U) : next;
    };
    const float4 result = metal::abs(aspect) >= 1e-5F && exit > entry ? march(march, float4(0.0F, 0.0F, 0.0F, 1.0F), 0U) : float4(0.0F, 0.0F, 0.0F, 1.0F);
    return float4(result.rgb, 1.0F - result.a);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void prepare_clear_sky(metal::texture2d<float, metal::access::write> output [[texture(0)]], const device float* const values [[buffer(0)]], const uint2 pixel [[thread_position_in_grid]]) {
    const Surface_words words{values};
    const float4 setting = words[0];
    const Atmosphere atmosphere{6360.0F, 6460.0F, setting.y, words[1].rgb};
    const float2 uv = (float2(pixel) + 0.5F) / float2(output.get_width(), output.get_height());
    const float altitude = 2.0F * uv.y - 1.0F;
    const float vertical = metal::copysign(altitude * altitude, altitude);
    const float level = metal::fast::sqrt(metal::max(0.0F, 1.0F - vertical * vertical));
    const float3 ray = float3(level * metal::fast::sinpi(uv.x), vertical, level * metal::fast::cospi(uv.x));
    const float3 sun = float3(0.0F, setting.z, metal::fast::sqrt(metal::max(0.0F, 1.0F - setting.z * setting.z)));
    const float3 origin = float3(0.0F, atmosphere.ground_radius + setting.x, 0.0F);
    output.write(sky_scattering(origin, ray, sun, atmosphere), pixel);
}

template <bool Mask>
[[kernel]] void clear_sky(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> lookup [[texture(1)]],
    metal::texture2d<float, metal::access::sample> mask [[texture(2)]],
    const device float* const values [[buffer(0)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    constexpr metal::sampler interpolate(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const Surface_words words{values};
    const float2 extent = float2(output.get_width(), output.get_height());
    const float2 uv = (float2(pixel) + 0.5F) / extent;
    const float3 ray = view_ray(uv, extent.x / extent.y, words[0]);
    const float4 light = words[1];
    const float3 sun = safe_normalize(light.xyz);
    const float4 scattered = lookup.sample(interpolate, sky_coordinate(ray, sun));
    const float angle = metal::dot(ray, sun);
    const float width = 0.8F / extent.y;
    const float sun_disc = metal::smoothstep(metal::cos(0.00465F + width), metal::cos(metal::max(0.0F, 0.00465F - width)), angle);
    const float coverage = Mask ? metal::saturate(mask.sample(interpolate, uv).x) : 1.0F;
    const float3 color = (scattered.rgb + sun_disc * scattered.a * float3(18.0F, 16.4F, 13.0F)) * light.w;
    output.write(premultiply(float4(display_encoded(color, uint(words[2].x)), coverage)), pixel);
}

template [[host_name("render_clear_sky")]] [[kernel]] decltype(clear_sky<false>) clear_sky<false>;
template [[host_name("render_clear_sky_masked")]] [[kernel]] decltype(clear_sky<true>) clear_sky<true>;

template <bool History>
[[kernel]] void volumetric_clouds(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> history [[texture(1)]],
    const device float* const values [[buffer(0)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    constexpr metal::sampler interpolate(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const Surface_words words{values};
    const float2 extent = float2(output.get_width(), output.get_height());
    const float2 uv = (float2(pixel) + 0.5F) / extent;
    const float3 ray = view_ray(uv, extent.x / extent.y, words[4]);
    const float4 live = cloud_opacity(ray, float2(pixel), words);
    const auto temporal = [&]() {
        const float4 previous = history.sample(interpolate, uv);
        const float agreement = 1.0F - metal::smoothstep(0.045F, 0.35F, metal::abs(previous.a - live.a));
        return metal::mix(live, previous, words[3].w * agreement);
    };
    output.write(History ? temporal() : live, pixel);
}

template [[host_name("render_cloud_layer")]] [[kernel]] decltype(volumetric_clouds<false>) volumetric_clouds<false>;
template [[host_name("render_cloud_layer_temporal")]] [[kernel]] decltype(volumetric_clouds<true>) volumetric_clouds<true>;
