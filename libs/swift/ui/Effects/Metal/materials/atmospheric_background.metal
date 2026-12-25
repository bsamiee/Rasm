#include "graphics/effects/atmosphere.h"
#include "graphics/shading/accumulation.h"
#include "graphics/shading/color.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/transport.h"
#include "materials/surface_words.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant metal_octaves_parameters cloud_billows{2.0F, 0.51F, 2.07F};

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
    shading::Transported ray;
    float3 feedback;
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

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto cloud_path(const float3 origin, const float3 ray, const float ground, const shader_clouds clouds, const float reach) -> shading::Ray_path {
    const float radius = metal::precise::length(origin);
    const float projection = metal::dot(origin, ray);
    const shading::Ray_interval outer = shading::sphere_interval(radius, projection, ground + clouds.base.y);
    const shading::Ray_interval inner = shading::sphere_interval(radius, projection, ground + clouds.base.x);
    const float first = metal::max(0.0F, outer.first);
    const float last = metal::min(metal::min(outer.last, reach), ground_distance(radius, projection, ground));
    return {{first, metal::min(last, inner.first)}, {metal::max(first, inner.last), inner.first <= inner.last ? last : first}};
}

template <typename Diffuse>
static inline auto sky_scattering(const float3 origin, const float3 ray, const float3 sun, const Atmosphere atmosphere, const float2 phases, const Diffuse diffuse) -> Scattering {
    const shader_sky_medium medium = atmosphere.air.medium;
    const Optical_chart chart = Optical_chart::covering(medium);
    const float radius = metal::precise::length(origin);
    const float projection = metal::dot(origin, ray);
    const shading::Ray_interval shell = shading::sphere_interval(radius, projection, chart.ceiling);
    const float ground = ground_distance(radius, projection, chart.ground);
    const shading::Ray_interval visible{metal::max(0.0F, shell.first), metal::min(shell.last, ground)};
    const Scattering initial{shading::Transported::clear(), float3(0.0F)};
    const Scattering air = integrate_air(visible, projection, atmosphere.air.samples, initial, [&](const Scattering state, const float distance, const float width) {
        const float3 point = origin + ray * distance;
        const Optical_sample sample = optical_sample(altitude_along(radius, projection, distance, chart.ground), medium);
        const float3 scattering = sample.rayleigh + sample.aerosol;
        const float3 depth = sample.extinction * width;
        const float3 transmission = metal::fast::exp(-depth);
        const float3 weight = width * shading::survival_integral(depth, transmission);
        const float3 source = atmosphere.direct(point, sun) * (sample.rayleigh * phases.x + sample.aerosol * phases.y) + diffuse(point) * scattering;
        return Scattering{state.ray.then({source * weight, transmission, float2(0.0F)}), state.feedback + state.ray.transmission * weight * scattering};
    });
    const auto reflected = [&] {
        const float3 normal = safe_normalize(origin + ray * ground);
        const float3 point = normal * chart.ground;
        const float3 arriving = atmosphere.direct(point, sun) * (M_1_PI_F * metal::saturate(metal::dot(normal, sun))) + diffuse(point);
        return Scattering{air.ray.then({medium.ground * arriving, float3(0.0F), float2(0.0F)}), air.feedback + air.ray.transmission * medium.ground};
    };
    return ground <= shell.last ? reflected() : air;
}

static inline auto hemisphere_direction(const float cosine, const float turn) -> float3 {
    const float horizontal = metal::fast::sqrt(metal::max(0.0F, 1.0F - cosine * cosine));
    return float3(horizontal * metal::fast::sinpi(turn), cosine, horizontal * metal::fast::cospi(turn));
}

static inline auto disc_quadrant(const float2 corner) -> float {
    const float2 extent = metal::min(metal::abs(corner), 1.0F);
    const float crossing = metal::min(extent.x, metal::precise::sqrt(1.0F - extent.y * extent.y));
    return metal::copysign(1.0F, corner.x) * metal::copysign(1.0F, corner.y) * (crossing * extent.y + disc_integral(extent.x) - disc_integral(crossing));
}

static inline auto cloud_frequency(const shader_clouds clouds) -> float3 { return float3(clouds.profile.z, 0.6F, clouds.profile.w); }

static inline auto cloud_relief(const float3 place, const shader_clouds clouds) -> float {
    const float broad = 0.5F + 0.7F * fbm(place * cloud_frequency(clouds), cloud_billows, clouds.seed);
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

static inline auto cloud_medium(const shader_clouds clouds, const float density) -> shading::Medium { return shading::extinguishing(float3(density), float3(clouds.scattering_albedo)); }

static inline auto cloud_shadow(const float3 world, const float3 sun, const float ground, const shader_clouds clouds) -> float {
    const auto relief = [&](const float3 place) { return cloud_relief(place, clouds); };
    return shading::optical_depth(cloud_path(world, sun, ground, clouds, INFINITY), clouds.shadow_steps, 1.0F, 0.5F, [&](const float distance, const float step) {
        return cloud_medium(clouds, cloud_density(float4(cloud_point(world + sun * distance, ground), step), clouds, relief));
    }).x;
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
    const auto average = fold(Steps<directions>(), metal::float2x3(0.0F), [&](const uint index, const metal::float2x3 state) {
        const float latitude = 2.0F * (float(index) + 0.5F) / float(directions) - 1.0F;
        const float azimuth = 2.0F * metal::fract(float(index) * (math_golden_angle / math_tau));
        const Scattering sample = sky_scattering(origin, hemisphere_direction(latitude, azimuth), sun, atmosphere, float2(shading::isotropic_phase), [](const float3) { return float3(0.0F); });
        return metal::float2x3(state[0] + sample.ray.radiance, state[1] + sample.feedback);
    });
    output.write(float4(average[0] / metal::max(float(directions) - average[1], 0.02F * float(directions)), 0.0F), pixel);
}

[[kernel]] void clear_sky_scattering(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> depth [[texture(1)]],
    metal::texture2d<float> scattered [[texture(2)]],
    constant shader_sky_air& air [[buffer(0)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    const float2 uv = shading::sample_position(pixel) / float2(output.get_width(), output.get_height());
    const float radius = air.medium.planet_radius + air.altitude;
    const float3 ray = sky_direction(uv, horizon_angle(radius, air.medium.planet_radius));
    const float3 sun = hemisphere_direction(air.sun.y, 0.0F);
    const float3 origin(0.0F, radius, 0.0F);
    const Atmosphere atmosphere{air, depth, scattered};
    const float cosine = metal::dot(ray, sun);
    const float2 phases(shading::draine(cosine, {0.0F, 1.0F}), shading::draine(cosine, {air.medium.aerosol_asymmetry, 0.0F}));
    const Scattering seen = sky_scattering(origin, ray, sun, atmosphere, phases, [&](const float3 point) { return atmosphere.diffuse(point, sun); });
    output.write(float4(seen.ray.radiance * air.irradiance, 1.0F), pixel);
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
    const float2 uv = shading::sample_position(pixel) / extent;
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
    const bool shaded = clouds.density > 0.0F && metal::any(air.irradiance > 0.0F);
    const auto depth = [&](const float3 toward) { return shaded ? cloud_shadow(cloud_world(point, ground), toward, ground, clouds) : 0.0F; };
    output.write(float4(shape, depth(air.sun), depth(-air.sun), 0.0F), voxel);
}

[[kernel]] void cloud_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture3d<float> stored [[texture(1)]],
    metal::texture2d<float> depth [[texture(2)]],
    metal::texture2d<float> scattered [[texture(3)]],
    constant shader_clouds& clouds [[buffer(0)]],
    constant shader_sky_air& air [[buffer(1)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const float2 extent(output.get_width(), output.get_height());
    const float3 ray = view_ray(shading::sample_position(pixel) / extent, extent.x / extent.y, float4(clouds.camera.direction, clouds.camera.spread));
    const Atmosphere atmosphere{air, depth, scattered};
    const float ground = air.medium.planet_radius;
    const float2 size(stored.get_width(), stored.get_height());
    const Cloud_grid grid = Cloud_grid::covering(clouds, size.x);
    const float3 origin(0.0F, ground + air.altitude, 0.0F);
    const float3 sun = air.sun;
    const shading::Lobed_phase phase{{{clouds.phase.y, 0.0F}, {clouds.phase.x, 0.0F}, clouds.phase.z}};
    const shading::Diffusion diffusion = shading::Diffusion::through(cloud_medium(clouds, 1.0F), phase.asymmetry());
    const float jitter = metal::fract(clouds.jitter + sample_sequence(pixel, 0U, clouds.seed)(0U).square.x);
    const float3 frequency = cloud_frequency(clouds);
    const float band = clouds.turbulence / (4.0F * metal::powr(cloud_billows.lacunarity, cloud_billows.detail) * metal::max3(frequency.x, frequency.y, frequency.z));
    const auto shaded = [&](const float3 point) { return stored.sample(linear, grid.coordinate(point)).xyz; };
    const auto media = [&](const float distance, const float step) {
        const float3 point = cloud_point(origin + ray * distance, ground);
        const auto relief = [&](const float3 place) __attribute__((always_inline)) {
            const float broad = shaded(point).x;
            const float resolved = metal::max(band, step);
            const float detail = metal::smoothstep(resolved, 2.0F * resolved, grid.spacing(point, size));
            return detail > 0.0F ? metal::mix(broad, cloud_relief(place, clouds), detail) : broad;
        };
        return cloud_medium(clouds, cloud_density(float4(point, step), clouds, relief));
    };
    const auto source = [&](const shading::Medium medium, const shading::Segment segment) {
        const float3 world = origin + ray * segment.place;
        const float2 depths = shaded(cloud_point(world, ground)).yz;
        const shading::Optical_depths buried{float3(depths.x), float3(depths.y), metal::abs(metal::dot(world, sun)) / metal::precise::length(world)};
        const shading::Slab slab = shading::Slab::holding(diffusion, buried);
        const float3 direct = atmosphere.direct(world, sun) * shading::scattered_toward(phase, diffusion, buried, metal::dot(ray, sun), clouds.octaves, [&] { return slab.beam(); });
        const packed_float3 ambient(atmosphere.diffuse(world, sun));
        const float3 view = air_transmission(origin, world, ray, air.medium, depth);
        return medium.scattering * (direct + slab.lit({ambient, ambient})) * air.irradiance * view * segment.attenuated();
    };
    const shading::Ray_path path = cloud_path(origin, ray, ground, clouds, clouds.density > 0.0F ? clouds.reach : 0.0F);
    const shading::Transported result = shading::transported(path, {clouds.steps, clouds.octaves, 1.0F, float(HALF_EPSILON)}, float2(jitter), media, source);
    output.write(float4(result.radiance, result.opacity()), pixel);
}

[[kernel]] void cloud_history(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> current [[texture(1)]],
    metal::texture2d<float> history [[texture(2)]],
    constant metal_accumulation& settings [[buffer(0)]],
    constant float2& offset [[buffer(1)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    const float2 moved = (shading::sample_position(pixel) / float2(texture_extent(current)) + offset) * float2(texture_extent(history));
    const auto agreement = [&](const int2 at) { return float(metal::all(uint2(at) < texture_extent(history))); };
    output.write(shading::accumulated(settings, current, history, metal::texture2d<float>{}, pixel, moved, agreement).mean, pixel);
}

[[kernel]] void cloud_resolve(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], const metal::texture2d<float, metal::access::sample> cloud [[texture(1)]], const uint2 pixel [[thread_position_in_grid]]) {
    constexpr metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    output.write(cloud.sample(smooth, shading::sample_position(pixel) / float2(output.get_width(), output.get_height())), pixel);
}
