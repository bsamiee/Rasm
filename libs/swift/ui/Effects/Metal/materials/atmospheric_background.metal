#include "atmosphere_transport.h"
#include "graphics/shading/color.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/noise.h"
#include "materials/surface_words.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Atmosphere {
    shader_sky_air air;
    metal::texture2d<float> depth;
    metal::texture2d<float> scattered;

    auto diffuse(const float3 point, const float3 sun) const -> float3 {
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        const float radius = metal::precise::length(point);
        const float height = metal::saturate((radius - air.medium.planet_radius) / air.medium.atmosphere_height);
        const float cosine = metal::dot(point, sun) / radius;
        const float turn = 0.5F + 0.5F * metal::copysign(metal::fast::sqrt(metal::abs(cosine)), cosine);
        const float2 extent(scattered.get_width(), scattered.get_height());
        return scattered.sample(linear, texture_center(float2(turn, metal::fast::sqrt(height)), extent)).rgb;
    }

    auto direct(const float3 point, const float3 sun) const -> float3 { return solar_transport(point, sun, air.medium, depth, air.solar_radius); }
};

struct Scattering {
    Radiance ray;
    float3 feedback;
};

struct Cloud_intervals {
    Ray_interval near;
    Ray_interval far;

    static auto along(const float3 origin, const float3 ray, const float ground, const shader_clouds clouds, const float reach) -> Cloud_intervals {
        const float radius = metal::precise::length(origin);
        const float projection = metal::dot(origin, ray);
        const Ray_interval outer = sphere_interval(radius, projection, ground + clouds.base.y);
        const Ray_interval inner = sphere_interval(radius, projection, ground + clouds.base.x);
        const float first = metal::max(0.0F, outer.first);
        const float last = metal::min(metal::min(outer.last, reach), ground_distance(radius, projection, ground));
        return {{first, metal::min(last, inner.first)}, {metal::max(first, inner.last), inner.first <= inner.last ? last : first}};
    }
};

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

// --- [OPERATIONS] ----------------------------------------------------------------------

template <bool Multiple>
static inline auto sky_scattering(const float3 origin, const float3 ray, const float3 sun, const Atmosphere atmosphere) -> Scattering {
    const shader_sky_medium medium = atmosphere.air.medium;
    const Optical_chart chart = Optical_chart::covering(medium);
    const float radius = metal::precise::length(origin);
    const float projection = metal::dot(origin, ray);
    const Ray_interval shell = sphere_interval(radius, projection, chart.ceiling);
    const float ground = ground_distance(radius, projection, chart.ground);
    const Ray_interval visible{metal::max(0.0F, shell.first), metal::min(shell.last, ground)};
    const bool solid = ground <= shell.last;
    const float cosine = metal::dot(ray, sun);
    const float isotropic = 0.25F * M_1_PI_F;
    const float molecular_phase = Multiple ? isotropic : rayleigh_phase(cosine);
    const float aerosol_phase = Multiple ? isotropic : anisotropic_phase(cosine, medium.aerosol_asymmetry);
    const Scattering initial{{float3(0.0F), float3(1.0F)}, float3(0.0F)};
    const auto integrated = integrate_air(visible, projection, atmosphere.air.samples, initial, [&](const Scattering state, const float distance, const float width) {
        const float3 point = origin + ray * distance;
        const Optical_sample sample = optical_sample(altitude_along(radius, projection, distance, chart.ground), medium);
        const float3 depth = sample.extinction * width;
        const float3 transmission = metal::fast::exp(-depth);
        const float3 weight = width * survival_integral(depth, transmission);
        const float3 source = atmosphere.direct(point, sun) * (sample.rayleigh * molecular_phase + sample.aerosol * aerosol_phase);
        const float3 scattering = sample.rayleigh + sample.aerosol;
        const float3 indirect = Multiple ? float3(0.0F) : atmosphere.diffuse(point, sun) * scattering;
        return Scattering{state.ray.then({(source + indirect) * weight, transmission}), state.feedback + (Multiple ? state.ray.transmission * weight * scattering : float3(0.0F))};
    });
    const auto reflected = [&] {
        const float3 normal = safe_normalize(origin + ray * ground);
        const float3 point = normal * chart.ground;
        const float3 direct = atmosphere.direct(point, sun) * (M_1_PI_F * metal::saturate(metal::dot(normal, sun)));
        const float3 indirect = Multiple ? float3(0.0F) : atmosphere.diffuse(point, sun);
        return Scattering{integrated.ray.then({medium.ground * (direct + indirect), float3(0.0F)}), integrated.feedback + (Multiple ? integrated.ray.transmission * medium.ground : float3(0.0F))};
    };
    return solid ? reflected() : integrated;
}

static inline auto hemisphere_direction(const float cosine, const float turn) -> float3 {
    const float horizontal = metal::fast::sqrt(metal::max(0.0F, 1.0F - cosine * cosine));
    return float3(horizontal * metal::fast::sinpi(turn), cosine, horizontal * metal::fast::cospi(turn));
}

static inline auto disc_quadrant(const float2 corner) -> float {
    const float2 extent = metal::min(metal::abs(corner), 1.0F);
    const float crossing = metal::min(extent.x, metal::precise::sqrt(1.0F - extent.y * extent.y));
    const auto integral = [](const float x) { return 0.5F * (x * metal::precise::sqrt(1.0F - x * x) + metal::asin(x)); };
    return metal::copysign(1.0F, corner.x) * metal::copysign(1.0F, corner.y) * (crossing * extent.y + integral(extent.x) - integral(crossing));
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

static inline auto cloud_point(const float3 world, const float ground) -> float3 {
    const float arc = ground * metal::precise::atan2(metal::precise::length(world.xz), world.y);
    const float2 across = safe_normalize(world.xz) * arc;
    return float3(across.x, metal::precise::length(world) - ground, across.y);
}

static inline auto cloud_world(const float3 point, const float ground) -> float3 {
    const float angle = metal::precise::length(point.xz) / ground;
    const float2 across = safe_normalize(point.xz) * metal::fast::sin(angle);
    return (ground + point.y) * float3(across.x, metal::fast::cos(angle), across.y);
}

template <typename State, typename Sample>
static inline auto integrate_cloud(const Cloud_intervals intervals, const uint samples, const float jitter, const State initial, const Sample sample) -> State {
    const float near_length = intervals.near.length();
    const float far_length = intervals.far.length();
    const float share = near_length / metal::max(near_length + far_length, FLT_MIN);
    const uint near_samples = uint(metal::clamp(metal::round(share * float(samples)), float(near_length > 0.0F), float(samples - uint(far_length > 0.0F))));
    const auto march = [&](const Ray_interval interval, const uint count, const State state) {
        const float step = interval.length() / float(metal::max(1U, count));
        return fold(0U, count, 1U, state, [&](const uint index, const State held) { return sample(held, interval.first + (float(index) + jitter) * step, step); });
    };
    return near_length + far_length > 0.0F ? march(intervals.far, samples - near_samples, march(intervals.near, near_samples, initial)) : initial;
}

static inline auto cloud_shadow(const float3 world, const float3 sun, const float ground, const shader_clouds clouds) -> float {
    const Cloud_intervals intervals = Cloud_intervals::along(world, sun, ground, clouds, INFINITY);
    const auto relief = [&](const float3 place) { return cloud_relief(place, clouds); };
    return integrate_cloud(intervals, clouds.shadow_steps, 0.5F, 0.0F, [&](const float depth, const float distance, const float step) {
        const float3 point = cloud_point(world + sun * distance, ground);
        return depth + cloud_density(float4(point, step), clouds, relief) * step;
    });
}

static inline auto cloud_opacity(const float3 ray, const float2 pixel, const Cloud_field field, const Atmosphere atmosphere) -> float4 {
    constexpr metal::sampler interpolate(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const shader_clouds clouds = field.clouds;
    const float ground = atmosphere.air.medium.planet_radius;
    const float2 size(field.shading.get_width(), field.shading.get_height());
    const Cloud_grid grid = Cloud_grid::covering(clouds, size.x);
    const float3 origin(0.0F, ground + atmosphere.air.altitude, 0.0F);
    const Cloud_intervals intervals = Cloud_intervals::along(origin, ray, ground, clouds, clouds.reach);
    const float3 sun = atmosphere.air.sun;
    const float cosine = metal::dot(ray, sun);
    const float phase = metal::mix(anisotropic_phase(cosine, clouds.phase.y), anisotropic_phase(cosine, clouds.phase.x), clouds.phase.z);
    const float jitter = metal::fract(clouds.jitter + ign_dither(pixel + float2(float(clouds.seed & 0xFFFFU), float(clouds.seed >> 16U))));
    const float band = clouds.turbulence / (4.0F * 2.07F * 2.07F * metal::max3(clouds.profile.z, 0.6F, clouds.profile.w));
    const float4 result = integrate_cloud(intervals, clouds.steps, jitter, float4(0.0F, 0.0F, 0.0F, 1.0F), [&](const float4 held, const float distance, const float step) {
        const auto scatter = [&] {
            const float3 world = origin + ray * distance;
            const float3 point = cloud_point(world, ground);
            const float2 sample = field.shading.sample(interpolate, grid.coordinate(point)).xy;
            const auto relief = [&](const float3 place) __attribute__((always_inline)) {
                const float resolved = metal::max(band, step);
                const float detail = metal::smoothstep(resolved, 2.0F * resolved, grid.spacing(point, size));
                return detail > 0.0F ? metal::mix(sample.x, cloud_relief(place, clouds), detail) : sample.x;
            };
            const float density = cloud_density(float4(point, step), clouds, relief);
            const auto incident = [&] {
                const float depth = density * step;
                const float shadow = metal::fast::exp(-sample.y);
                const float diffuse_phase = clouds.scattering_albedo * (0.25F * M_1_PI_F) * (metal::fast::sqrt(shadow) - shadow);
                const float3 direct = atmosphere.direct(world, sun) * (phase * shadow + diffuse_phase);
                const float3 ambient = atmosphere.diffuse(world, sun);
                const float3 view = air_transmission(origin, world, ray, atmosphere.air.medium, atmosphere.depth);
                const float3 radiance = (direct + ambient) * atmosphere.air.irradiance * view * clouds.scattering_albedo;
                const float transmission = metal::fast::exp(-depth);
                return float4(held.rgb + held.a * radiance * (depth * survival_integral(depth, transmission)), held.a * transmission);
            };
            return density > 0.0F ? incident() : held;
        };
        return held.a > 0.001F && clouds.density > 0.0F ? scatter() : held;
    });
    return float4(result.rgb, 1.0F - result.a);
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void atmosphere_optical_depth(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], constant shader_sky_medium& medium [[buffer(0)]], const uint2 pixel [[thread_position_in_grid]]) {
    const float2 extent(output.get_width(), output.get_height());
    const Optical_chart chart = Optical_chart::covering(medium);
    const float3 path = chart.path(endpoints(pixel, extent));
    const float3 depth = integrate_air({0.0F, path.z}, path.y, 64U, float3(0.0F), [&](const float3 state, const float distance, const float width) {
        return state + optical_sample(altitude_along(path.x, path.y, distance, chart.ground), medium).extinction * width;
    });
    output.write(float4(depth, 0.0F), pixel);
}

[[kernel]] void atmosphere_multiple_scattering(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> depth [[texture(1)]],
    constant shader_sky_medium& medium [[buffer(0)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    const float2 uv = endpoints(pixel, float2(output.get_width(), output.get_height()));
    const float turn = 2.0F * uv.x - 1.0F;
    const float3 sun = hemisphere_direction(metal::copysign(turn * turn, turn), 0.0F);
    const float altitude = uv.y * uv.y * medium.atmosphere_height;
    const float3 origin(0.0F, medium.planet_radius + altitude, 0.0F);
    const Atmosphere atmosphere{{medium, float3(1.0F), sun, altitude, 0.0F, 16U}, depth, depth};
    constexpr uint directions = 32U;
    const auto average = fold(0U, directions, 1U, metal::float2x3(0.0F), [&](const uint index, const metal::float2x3 state) {
        const float latitude = 2.0F * (float(index) + 0.5F) / float(directions) - 1.0F;
        const float azimuth = 2.0F * metal::fract(float(index) * 0.61803398875F);
        const Scattering sample = sky_scattering<true>(origin, hemisphere_direction(latitude, azimuth), sun, atmosphere);
        return metal::float2x3(state[0] + sample.ray.light, state[1] + sample.feedback);
    });
    output.write(float4(average[0] / metal::max(float(directions) - average[1], 0.02F * float(directions)), 0.0F), pixel);
}

[[kernel]] void clear_sky_scattering(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> depth [[texture(1)]],
    metal::texture2d<float> scattered [[texture(2)]],
    constant shader_sky_air& air [[buffer(0)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    const float2 uv = (float2(pixel) + 0.5F) / float2(output.get_width(), output.get_height());
    const float radius = air.medium.planet_radius + air.altitude;
    const float3 ray = sky_direction(uv, horizon_angle(radius, air.medium.planet_radius));
    const float3 sun = hemisphere_direction(air.sun.y, 0.0F);
    const float3 origin(0.0F, radius, 0.0F);
    output.write(float4(sky_scattering<false>(origin, ray, sun, Atmosphere{air, depth, scattered}).ray.light * air.irradiance, 1.0F), pixel);
}

template <bool Mask>
[[kernel]] void clear_sky(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> lookup [[texture(1)]],
    metal::texture2d<float> mask [[texture(2)]],
    metal::texture2d<float> depth [[texture(3)]],
    constant shader_clear_sky& sky [[buffer(0)]],
    constant shader_sky_medium& medium [[buffer(1)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    constexpr metal::sampler interpolate(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const float2 extent(output.get_width(), output.get_height());
    const float2 uv = (float2(pixel) + 0.5F) / extent;
    const auto direction = [&](const float2 offset) { return view_ray(uv + offset / extent, extent.x / extent.y, float4(sky.camera.direction, sky.camera.spread)); };
    const float3 ray = direction(float2(0.0F));
    const float horizon = horizon_angle(sky.observer_radius, medium.planet_radius);
    const float3 scattered = lookup.sample(interpolate, sky_coordinate(ray, sky.sun, horizon)).rgb;
    const float width_limit = sky.camera.spread * M_SQRT2_F / extent.y;
    const float chord = metal::precise::length(ray - sky.sun);
    const float radius = 2.0F * metal::fast::sin(0.5F * sky.solar_radius);
    const auto disc = [&] {
        const float3 origin(0.0F, sky.observer_radius, 0.0F);
        const float3 horizontal = direction(float2(0.5F, 0.0F)) - direction(float2(-0.5F, 0.0F));
        const float3 vertical = direction(float2(0.0F, 0.5F)) - direction(float2(0.0F, -0.5F));
        const float3 across = safe_normalize(horizontal);
        const float3 down = safe_normalize(vertical - across * metal::dot(vertical, across));
        const float2 half_extent(0.5F * metal::precise::length(horizontal), 0.5F * metal::dot(vertical, down));
        const float3 shift = sky.sun - ray;
        const float2 center(metal::dot(shift, across), metal::dot(shift, down));
        const float horizon_y = metal::fast::sin(horizon) - ray.y - metal::clamp(center.x, -half_extent.x, half_extent.x) * across.y;
        const float boundary = horizon_y / metal::copysign(metal::max(metal::abs(down.y), FLT_EPSILON), down.y);
        const float clipped = metal::clamp(boundary, -half_extent.y, half_extent.y);
        const float first_y = down.y > 0.0F ? clipped : -half_extent.y;
        const float last_y = down.y > 0.0F ? half_extent.y : clipped;
        const float2 lower = (float2(-half_extent.x, first_y) - center) / radius;
        const float2 upper = (float2(half_extent.x, last_y) - center) / radius;
        const float area = metal::max(4.0F * half_extent.x * half_extent.y, FLT_MIN);
        const float2 corner = metal::max(metal::abs(lower), metal::abs(upper));
        const float overlap = metal::length_squared(corner) <= 1.0F ? (upper.x - lower.x) * (upper.y - lower.y)
                                                                    : disc_quadrant(upper) + disc_quadrant(lower) - disc_quadrant(float2(upper.x, lower.y)) - disc_quadrant(float2(lower.x, upper.y));
        const float covered = metal::saturate(overlap * radius * radius / area);
        const float resolved = metal::saturate(M_PI_F * radius * radius / area);
        const float sampled_y = 0.5F * (first_y + last_y);
        const float3 sample = safe_normalize(ray + down * metal::select(sampled_y, 0.0F, ray.y > metal::fast::sin(horizon)));
        const float projected = metal::fast::sin(sky.solar_radius);
        const float sine = metal::precise::length(metal::cross(sample, sky.sun));
        const float limb = metal::fast::sqrt(metal::saturate(1.0F - (sine * sine) / (projected * projected)));
        const float profile = metal::mix(1.0F, metal::mix(2.0F / 3.0F, limb, resolved), sky.limb_darkening);
        return covered > 0.0F ? sky.solar_radiance * (covered * profile) * solar_transport(origin, sample, medium, depth) : float3(0.0F);
    };
    const float coverage = Mask ? metal::saturate(mask.sample(interpolate, uv).x) : 1.0F;
    const float3 solar = radius > 0.0F && chord < radius + 2.0F * width_limit ? disc() : float3(0.0F);
    const float3 color = metal::min(sky.output_limit, (scattered + solar) * sky.exposure);
    output.write(premultiply(float4(display_encoded(color, sky.encoding), coverage)), pixel);
}

INSTANTIATE_KERNEL("clear_sky", clear_sky, false);
INSTANTIATE_KERNEL("clear_sky_masked", clear_sky, true);

[[kernel]] void cloud_shading(metal::texture3d<float, metal::access::write> output [[texture(0)]],
    constant shader_clouds& clouds [[buffer(0)]],
    constant shader_sky_air& air [[buffer(1)]],
    const uint3 voxel [[thread_position_in_grid]]) {
    const float3 size(output.get_width(), output.get_height(), output.get_depth());
    const Cloud_grid grid = Cloud_grid::covering(clouds, size.x);
    const float3 point = grid.point((float3(voxel) + 0.5F) / size);
    const float ground = air.medium.planet_radius;
    const float shape = clouds.density > 0.0F ? cloud_relief(cloud_place(point, clouds), clouds) : 0.0F;
    const float optical_depth = clouds.density > 0.0F && metal::any(air.irradiance > 0.0F) ? cloud_shadow(cloud_world(point, ground), air.sun, ground, clouds) : 0.0F;
    output.write(float4(shape, optical_depth, 0.0F, 0.0F), voxel);
}

template <bool History>
[[kernel]] void cloud_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture3d<float> shading [[texture(1)]],
    metal::texture2d<float, metal::access::sample> history [[texture(2)]],
    metal::texture2d<float> depth [[texture(3)]],
    metal::texture2d<float> scattered [[texture(4)]],
    constant shader_clouds& clouds [[buffer(0)]],
    constant shader_sky_air& air [[buffer(1)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    constexpr metal::sampler interpolate(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const float2 extent = float2(output.get_width(), output.get_height());
    const float2 uv = (float2(pixel) + 0.5F) / extent;
    const float4 live =
        cloud_opacity(view_ray(uv, extent.x / extent.y, float4(clouds.camera.direction, clouds.camera.spread)), float2(pixel), Cloud_field{clouds, shading}, Atmosphere{air, depth, scattered});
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

INSTANTIATE_KERNEL("cloud_layer", cloud_layer, false);
INSTANTIATE_KERNEL("cloud_layer_temporal", cloud_layer, true);

[[kernel]] void cloud_resolve(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], const metal::texture2d<float, metal::access::sample> cloud [[texture(1)]], const uint2 pixel [[thread_position_in_grid]]) {
    constexpr metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const float2 uv = (float2(pixel) + 0.5F) / float2(output.get_width(), output.get_height());
    output.write(cloud.sample(smooth, uv), pixel);
}
