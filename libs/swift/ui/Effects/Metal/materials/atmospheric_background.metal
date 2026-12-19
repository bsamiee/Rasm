#include "graphics/effects/background.h"
#include "graphics/shading/color.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/noise.h"
#include "materials/surface_words.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto sphere_distance(const float3 point, const float3 ray, const float radius) -> float2 {
    const float projection = metal::dot(point, ray);
    const float distance = metal::fast::length(point);
    const float discriminant = projection * projection + (radius - distance) * (radius + distance);
    const float delta = metal::precise::sqrt(discriminant);
    return -projection + float2(-delta, delta);
}

static inline auto atmosphere_density(const float3 point, const shader_sky_air air) -> float2 {
    const float altitude = metal::max(0.0F, metal::fast::length(point) - air.planet_radius);
    return metal::fast::exp(-altitude / air.scale_heights);
}

static inline auto transmittance(const float2 depth, const shader_sky_air air) -> float3 {
    return metal::fast::exp(-depth.x * float3(0.005802F, 0.013558F, 0.033100F) - depth.y * (0.003996F * air.turbidity));
}

static inline auto scaled_complement(const float2 value) -> float2 {
    constexpr float fitted = 2.9110F;
    return fitted / ((fitted - 1.0F) * metal::fast::sqrt(M_PI_F) * value + metal::fast::sqrt(M_PI_F * value * value + fitted * fitted));
}

static inline auto optical_depth(const float3 point, const float3 sun, const shader_sky_air air) -> float2 {
    const float2 scale = air.scale_heights;
    const float radius = metal::fast::length(point);
    const float cosine = metal::dot(point, sun) / radius;
    const float closest = radius * metal::fast::sqrt(metal::max(0.0F, 1.0F - cosine * cosine));
    const float2 outward =
        metal::fast::sqrt(0.5F * M_PI_F * radius * scale) * scaled_complement(metal::fast::sqrt(0.5F * radius / scale) * metal::abs(cosine)) * metal::fast::exp((air.planet_radius - radius) / scale);
    const auto grazing = [&] { return 2.0F * metal::fast::sqrt(0.5F * M_PI_F * closest * scale) * metal::fast::exp((air.planet_radius - closest) / scale) - outward; };
    return cosine >= 0.0F ? outward : closest < air.planet_radius ? float2(1e4F) : grazing();
}

static inline auto anisotropic_phase(const float cosine, const float g) -> float {
    const float d = metal::max(1e-5F, 1.0F + g * g - 2.0F * g * cosine);
    return (1.0F - g * g) * (0.25F * M_1_PI_F) / (d * metal::fast::sqrt(d));
}

static inline auto sky_scattering(const float3 origin, const float3 ray, const float3 sun, const shader_sky_air air) -> float4 {
    const float samples = float(air.samples);
    const float ground = sphere_distance(origin, ray, air.planet_radius).x;
    const bool solid = ground > 0.0F;
    const float reach = solid ? ground : sphere_distance(origin, ray, air.planet_radius + air.atmosphere_height).y;
    const float cosine = metal::dot(ray, sun);
    const float rayleigh = (3.0F / 16.0F) * M_1_PI_F * (1.0F + cosine * cosine);
    const float3 air_scattering = float3(0.005802F, 0.013558F, 0.033100F) * rayleigh;
    const float aerosol_scattering = 0.00365F * air.turbidity * anisotropic_phase(cosine, air.aerosol_asymmetry);
    const auto arrived = [&](const float3 scattered, const float2 depth) {
        const float3 view = transmittance(depth, air);
        const auto ground_light = [&]() {
            const float3 point = origin + ray * reach;
            const float3 normal = safe_normalize(point);
            const float3 sunlight = transmittance(optical_depth(point + 0.02F * normal, sun, air), air);
            return air.ground * view * sunlight * (M_1_PI_F * metal::saturate(metal::dot(normal, sun)));
        };
        return float4((scattered + (solid ? ground_light() : float3(0.0F))) * 14.0F, solid ? 0.0F : rec709_luma(view));
    };
    const auto scatter = [&](const auto& self, const float3 scattered, const float2 depth, const uint index) -> float4 {
        const auto next = [&]() -> float4 {
            const float fraction = (float(index) + 0.5F) / samples;
            const float3 point = origin + ray * (reach * fraction * fraction);
            const float2 density = atmosphere_density(point, air) * (2.0F * reach * fraction / samples);
            const float3 light = transmittance(depth + 0.5F * density + optical_depth(point, sun, air), air);
            return self(self, scattered + light * (density.x * air_scattering + density.y * aerosol_scattering), depth + density, index + 1U);
        };
        return index < air.samples ? next() : arrived(scattered, depth);
    };
    return scatter(scatter, float3(0.0F), float2(0.0F), 0U);
}

static inline auto cloud_relief(const float3 place, const shader_clouds clouds) -> float {
    const float broad = 0.5F + 0.7F * fbm(place * float3(clouds.profile.z, 0.6F, clouds.profile.w), {2.0F, 0.51F, 2.07F}, clouds.seed);
    return (broad - (1.0F - clouds.coverage)) * 3.1F;
}

static inline auto cloud_place(const float3 point, const shader_clouds clouds) -> float3 { return (point + float3(clouds.travel.x, 0.0F, clouds.travel.y)) / clouds.turbulence; }

template <typename Relief>
static inline auto cloud_density(const float4 sample, const shader_clouds clouds, const Relief relief) -> float {
    const float altitude = (sample.y - clouds.base.x) / (clouds.base.y - clouds.base.x);
    const float shape = metal::smoothstep(0.0F, clouds.profile.x, altitude) * (1.0F - metal::smoothstep(clouds.profile.y, 1.0F, altitude));
    const auto filled = [&]() -> float {
        const float3 place = cloud_place(sample.xyz, clouds);
        const float resolved = clouds.erosion * metal::saturate(1.0F - 3.0F * sample.w / clouds.turbulence);
        const float lifted = relief(place);
        const auto erosion = [&] { return 0.5F + fbm(place * 4.3F, {1.0F, 0.43F, 2.1F}, branch(clouds.seed, 1U)); };
        const bool eroded = resolved > 0.0F && lifted > -0.5F * resolved && lifted < 1.0F + 1.5F * resolved;
        return metal::saturate(eroded ? lifted - resolved * erosion() : lifted) * clouds.density * shape;
    };
    return shape > 0.0F ? filled() : 0.0F;
}

static inline auto cloud_transmission(const float3 p, const float3 sun, const shader_clouds clouds) -> float {
    const float step = 0.22F * (clouds.base.y - clouds.base.x);
    const auto relief = [&](const float3 place) { return cloud_relief(place, clouds); };
    const auto probes = [&](const auto... index) { return (... + cloud_density(float4(p + (float(index) + 0.5F) * step * sun, step), clouds, relief)); };
    return metal::fast::exp(-step * probes(0U, 1U, 2U, 3U));
}

struct Cloud_grid {
    float2 base;
    float scale;
    float span;

    static auto covering(const shader_clouds clouds, const float width) -> Cloud_grid {
        const float scale = metal::clamp(clouds.turbulence, clouds.reach / width, clouds.reach);
        return {clouds.base, scale, metal::fast::log2(1.0F + clouds.reach / scale)};
    }

    auto point(const float3 uv) const -> float3 {
        const float2 centered = 2.0F * uv.xz - 1.0F;
        const float2 across = metal::copysign(scale * (metal::fast::exp2(metal::abs(centered) * span) - 1.0F), centered);
        return float3(across.x, metal::mix(base.x, base.y, uv.y), across.y);
    }

    auto coordinate(const float3 point) const -> float3 {
        const float2 across = metal::copysign(metal::fast::log2(1.0F + metal::abs(point.xz) / scale) / span, point.xz);
        return float3(0.5F + 0.5F * across.x, (point.y - base.x) / (base.y - base.x), 0.5F + 0.5F * across.y);
    }

    auto spacing(const float3 point, const float2 size) const -> float {
        const float horizontal = (2.0F * M_LN2_F * span) * (scale + metal::max(metal::abs(point.x), metal::abs(point.z))) / size.x;
        return metal::max(horizontal, (base.y - base.x) / size.y);
    }
};

struct Cloud_field {
    shader_clouds clouds;
    metal::texture3d<float> shading;
};

static inline auto cloud_opacity(const float3 ray, const float2 pixel, const Cloud_field field) -> float4 {
    constexpr metal::sampler interpolate(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const shader_clouds clouds = field.clouds;
    const float earth_radius = clouds.planet_radius;
    const float2 size(field.shading.get_width(), field.shading.get_height());
    const Cloud_grid grid = Cloud_grid::covering(clouds, size.x);
    const float3 origin(0.0F, earth_radius + clouds.altitude, 0.0F);
    const float ground_hit = sphere_distance(origin, ray, earth_radius).x;
    const float far_limit = ground_hit > 0.0F ? metal::min(clouds.reach, ground_hit) : clouds.reach;
    const float2 low_hits = sphere_distance(origin, ray, earth_radius + clouds.base.x);
    const float2 high_hits = sphere_distance(origin, ray, earth_radius + clouds.base.y);
    const bool below = clouds.altitude < clouds.base.x;
    const bool above = clouds.altitude > clouds.base.y;
    const float raw_entry = below ? low_hits.y : above ? (metal::isfinite(high_hits.x) ? metal::max(0.0F, high_hits.x) : far_limit) : 0.0F;
    const float raw_exit = below || !(low_hits.x > 0.0F) ? high_hits.y : low_hits.x;
    const float entry = metal::isfinite(raw_entry) ? metal::max(0.0F, raw_entry) : far_limit;
    const float exit = metal::isfinite(raw_exit) ? metal::min(far_limit, raw_exit) : 0.0F;
    const float3 sun = safe_normalize(clouds.sun);
    const float facing = metal::dot(ray, sun);
    const float phase = 0.55F * anisotropic_phase(facing, 0.50F) + 0.30F * anisotropic_phase(facing, 0.18F) + 0.15F * anisotropic_phase(facing, -0.25F);
    const float3 sunlight = float3(1.0F, 0.90F, 0.74F) * (clouds.sunlight * phase);
    const float jitter = metal::fract(clouds.jitter + ign_dither(pixel + float2(float(clouds.seed & 0xFFFFU), float(clouds.seed >> 16U))));
    const float step = (exit - entry) / float(clouds.steps);
    const float band = clouds.turbulence / (4.0F * 2.07F * 2.07F * metal::max3(clouds.profile.z, 0.6F, clouds.profile.w));
    const float resolved = metal::max(band, step);
    const auto march = [&](const auto& self, const float4 result, const uint index) __attribute__((always_inline)) -> float4 {
        const float distance = entry + (float(index) + jitter) * step;
        const float3 world = origin + ray * distance;
        const float altitude = metal::fast::length(world) - earth_radius;
        const float3 point(world.x, altitude, world.z);
        const float2 sample = field.shading.sample(interpolate, grid.coordinate(point)).xy;
        const auto relief = [&](const float3 place) __attribute__((always_inline)) {
            const float detail = metal::smoothstep(resolved, 2.0F * resolved, grid.spacing(point, size));
            return detail > 0.0F ? metal::mix(sample.x, cloud_relief(place, clouds), detail) : sample.x;
        };
        const auto incident = [&](const float density) __attribute__((always_inline)) {
            const float transmission = metal::fast::exp(-density * step);
            const float powder = 1.0F - transmission * transmission;
            const float height_share = metal::saturate((altitude - clouds.base.x) / metal::max(clouds.base.y - clouds.base.x, 1e-4F));
            const float3 ambient = metal::mix(float3(0.24F, 0.31F, 0.44F), float3(0.44F, 0.56F, 0.76F), height_share) * 0.42F;
            const float3 scattered = ambient + sunlight * (sample.y * (0.58F + 0.42F * powder));
            return float4(result.rgb + result.a * scattered * (1.0F - transmission), result.a * transmission);
        };
        const float density = cloud_density(float4(point, step), clouds, relief);
        const float4 next = density > 1e-4F ? incident(density) : result;
        return index + 1U < clouds.steps && next.a > 0.008F ? self(self, next, index + 1U) : next;
    };
    const float4 clear(0.0F, 0.0F, 0.0F, 1.0F);
    const float4 result = exit > entry && clouds.density > 0.0F ? march(march, clear, 0U) : clear;
    const float horizon = (1.0F - metal::smoothstep(0.55F * clouds.reach, clouds.reach, entry)) * metal::fast::exp(-entry / metal::max(clouds.reach * 0.85F, 1.0F));
    const float alpha = (1.0F - result.a) * horizon;
    return float4(result.rgb * horizon, alpha);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void clear_sky_scattering(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant shader_sky_air& air [[buffer(0)]], const uint2 pixel [[thread_position_in_grid]]) {
    const float2 uv = (float2(pixel) + 0.5F) / float2(output.get_width(), output.get_height());
    const float altitude = 2.0F * uv.y - 1.0F;
    const float vertical = metal::copysign(altitude * altitude, altitude);
    const float level = metal::fast::sqrt(metal::max(0.0F, 1.0F - vertical * vertical));
    const float3 ray = float3(level * metal::fast::sinpi(uv.x), vertical, level * metal::fast::cospi(uv.x));
    const float3 sun = float3(0.0F, air.sun, metal::fast::sqrt(metal::max(0.0F, 1.0F - air.sun * air.sun)));
    output.write(sky_scattering(float3(0.0F, air.planet_radius + air.altitude, 0.0F), ray, sun, air), pixel);
}

template <bool Mask>
[[kernel]] void clear_sky(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> lookup [[texture(1)]],
    metal::texture2d<float, metal::access::sample> mask [[texture(2)]],
    constant shader_clear_sky& sky [[buffer(0)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    constexpr metal::sampler interpolate(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const float2 extent = float2(output.get_width(), output.get_height());
    const float2 uv = (float2(pixel) + 0.5F) / extent;
    const float3 ray = view_ray(uv, extent.x / extent.y, float4(sky.camera.direction, sky.camera.spread));
    const float4 scattered = lookup.sample(interpolate, sky_coordinate(ray, sky.sun));
    const float angle = metal::dot(ray, sky.sun);
    const float width = 0.8F / extent.y;
    const float sun_disc = sky.solar_radius > 0.0F ? metal::smoothstep(metal::cos(sky.solar_radius + width), metal::cos(metal::max(0.0F, sky.solar_radius - width)), angle) : 0.0F;
    const float coverage = Mask ? metal::saturate(mask.sample(interpolate, uv).x) : 1.0F;
    const float3 color = (scattered.rgb + sun_disc * scattered.a * sky.solar_radiance) * sky.exposure;
    output.write(premultiply(float4(display_encoded(color, sky.encoding), coverage)), pixel);
}

[[kernel]] void cloud_shading(metal::texture3d<float, metal::access::write> output [[texture(0)]], constant shader_clouds& clouds [[buffer(0)]], const uint3 voxel [[thread_position_in_grid]]) {
    const float3 size(output.get_width(), output.get_height(), output.get_depth());
    const Cloud_grid grid = Cloud_grid::covering(clouds, size.x);
    const float3 point = grid.point((float3(voxel) + 0.5F) / size);
    const float shape = clouds.density > 0.0F ? cloud_relief(cloud_place(point, clouds), clouds) : 0.0F;
    const float transmittance = clouds.density > 0.0F && clouds.sunlight > 0.0F ? cloud_transmission(point, safe_normalize(clouds.sun), clouds) : 1.0F;
    output.write(float4(shape, transmittance, 0.0F, 0.0F), voxel);
}

template <bool History>
[[kernel]] void cloud_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture3d<float> shading [[texture(1)]],
    metal::texture2d<float, metal::access::sample> history [[texture(2)]],
    constant shader_clouds& clouds [[buffer(0)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    constexpr metal::sampler interpolate(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const float2 extent = float2(output.get_width(), output.get_height());
    const float2 uv = (float2(pixel) + 0.5F) / extent;
    const float4 live = cloud_opacity(view_ray(uv, extent.x / extent.y, float4(clouds.camera.direction, clouds.camera.spread)), float2(pixel), Cloud_field{clouds, shading});
    const auto temporal = [&]() {
        const float2 reprojected = uv + clouds.history_offset;
        const auto reconstructed = [&] {
            const float4 previous = history.sample(interpolate, reprojected);
            const float3 peak = metal::max(metal::abs(previous.rgb), metal::abs(live.rgb));
            const float3 relative = metal::abs(previous.rgb - live.rgb) / (1.0F + peak);
            const float difference = metal::max(metal::abs(previous.a - live.a), clouds.history_rejection * metal::max3(relative.x, relative.y, relative.z));
            const float agreement = 1.0F - metal::smoothstep(0.045F, 0.35F, difference);
            return present(previous) && agreement > 0.0F ? metal::mix(live, previous, clouds.history * agreement) : live;
        };
        return metal::all(reprojected >= 0.0F && reprojected <= 1.0F) && clouds.history > 0.0F ? reconstructed() : live;
    };
    output.write(History ? temporal() : live, pixel);
}

INSTANTIATE_KERNEL("clear_sky", clear_sky, false);
INSTANTIATE_KERNEL("clear_sky_masked", clear_sky, true);
INSTANTIATE_KERNEL("cloud_layer", cloud_layer, false);
INSTANTIATE_KERNEL("cloud_layer_temporal", cloud_layer, true);

[[kernel]] void cloud_resolve(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], const metal::texture2d<float, metal::access::sample> cloud [[texture(1)]], const uint2 pixel [[thread_position_in_grid]]) {
    constexpr metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const float2 uv = (float2(pixel) + 0.5F) / float2(output.get_width(), output.get_height());
    output.write(cloud.sample(smooth, uv), pixel);
}
