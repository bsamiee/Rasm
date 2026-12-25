#include "graphics/effects/environment/clouds.h"

#include "graphics/shading/accumulation.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/random/sequences.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant metal_octaves_parameters cloud_billows{2.0F, 0.51F, 2.07F};

// --- [TYPES] ---------------------------------------------------------------------------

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

// --- [SHAPE]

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
        const float lifted = relief(sample, place);
        const auto erosion = [&] { return 0.5F + fbm(place * 4.3F, {1.0F, 0.43F, 2.1F}, branch(clouds.seed, 1U)); };
        const bool eroded = resolved > 0.0F && lifted > -0.5F * resolved && lifted < 1.0F + 1.5F * resolved;
        return metal::saturate(eroded ? lifted - resolved * erosion() : lifted) * clouds.density * shape;
    };
    return shape > 0.0F ? filled() : 0.0F;
}

// --- [SHELL]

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

template <typename Relief>
struct Cloud_shell {
    shader_clouds clouds;
    float ground;
    Cloud_grid grid;
    Relief relief;

    auto path(const float3 origin, const float3 ray, const float farthest) const -> shading::Ray_path {
        const float radius = metal::precise::length(origin);
        const float projection = metal::dot(origin, ray);
        const shading::Ray_interval outer = shading::sphere_interval(radius, projection, ground + clouds.base.y);
        const shading::Ray_interval inner = shading::sphere_interval(radius, projection, ground + clouds.base.x);
        const float first = metal::max(0.0F, outer.first);
        const float last = metal::min3(outer.last, farthest, ground_distance(radius, projection, ground));
        return {{first, metal::min(last, inner.first)}, {metal::max(first, inner.last), inner.first <= inner.last ? last : first}};
    }

    auto across(const float3 world) const -> float3 { return grid.coordinate(cloud_point(world, ground)); }

    auto operator()(const float3 world, const float width) const -> shading::Medium {
        return shading::extinguishing(float3(cloud_density(float4(cloud_point(world, ground), width), clouds, relief)), float3(clouds.scattering_albedo));
    }
};

template <typename Relief>
Cloud_shell(shader_clouds, float, Cloud_grid, Relief) -> Cloud_shell<Relief>;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void cloud_shading(metal::texture3d<float, metal::access::write> output [[texture(0)]],
    constant shader_clouds& clouds [[buffer(0)]],
    constant shader_sky_air& air [[buffer(1)]],
    const uint3 voxel [[thread_position_in_grid]]) {
    const float3 size(output.get_width(), output.get_height(), output.get_depth());
    const Cloud_grid grid = Cloud_grid::covering(clouds, size.x);
    const float3 point = grid.point((float3(voxel) + 0.5F) / size);
    const auto relief = [&](const float4, const float3 place) { return cloud_relief(place, clouds); };
    const auto depths = shading::shadowing(Cloud_shell{shader_clouds(clouds), air.medium.planet_radius, grid, relief}, Steps<shader_cloud_most_shadow_steps>(clouds.shadow_steps), 1.0F, 0.5F, true);
    const auto buried = [&] { return depths(cloud_world(point, air.medium.planet_radius), air.sun, INFINITY).means(); };
    const float shape = clouds.density > 0.0F ? relief(float4(0.0F), cloud_place(point, clouds)) : 0.0F;
    output.write(float4(shape, clouds.density > 0.0F && metal::any(air.irradiance > 0.0F) ? buried() : float2(0.0F), 0.0F), voxel);
}

[[kernel]] void cloud_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture3d<float> stored [[texture(1)]],
    metal::texture2d<float> depth [[texture(2)]],
    metal::texture2d<float> scattered [[texture(3)]],
    metal::texture2d<float, metal::access::read> surfaces [[texture(4)]],
    constant shader_clouds& clouds [[buffer(0)]],
    constant shader_sky_air& air [[buffer(1)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const float3 heading = world_ray(clouds.view.camera, shading::sample_position(pixel) - float2(clouds.view.jitter)).direction;
    const Ray view{float3(0.0F, air.medium.planet_radius + air.altitude, 0.0F), heading};
    const Atmosphere atmosphere{air, depth, scattered};
    const float3 sun = air.sun;
    const float2 size(stored.get_width(), stored.get_height());
    const Cloud_grid grid = Cloud_grid::covering(clouds, size.x);
    const float3 frequency = cloud_frequency(clouds);
    const float band = clouds.turbulence / (4.0F * metal::powr(cloud_billows.lacunarity, cloud_billows.detail) * metal::max3(frequency.x, frequency.y, frequency.z));
    const auto relief = [&](const float4 sample, const float3 place) __attribute__((always_inline)) {
        const float broad = stored.sample(linear, grid.coordinate(sample.xyz), metal::level(0.0F)).x;
        const float resolved = metal::max(band, sample.w);
        const float detail = metal::smoothstep(resolved, 2.0F * resolved, grid.spacing(sample.xyz, size));
        return detail > 0.0F ? metal::mix(broad, cloud_relief(place, clouds), detail) : broad;
    };
    const Cloud_shell shell{shader_clouds(clouds), air.medium.planet_radius, grid, relief};
    const auto shadow = [&](const float3 point, const float3 toward, const float distance) {
        const auto held = shading::stored_shadow(shell, stored, float3(1.0F), 1U)(point, toward, distance);
        return shading::Optical_depths{held.toward, held.beyond, metal::abs(metal::dot(point, sun)) / metal::precise::length(point)};
    };
    const auto light = [&](const float3 point) {
        const float3 arriving = air.irradiance * atmosphere.transmission(view.origin, point, view.direction);
        const packed_float3 ambient(arriving * atmosphere.diffuse(point, sun));
        return shading::Daylight{{packed_float3(sun), packed_float3(arriving * atmosphere.direct(point, sun))}, {ambient, ambient}, safe_normalize(point)};
    };
    const shading::Lobed_phase phase{{{clouds.phase.y, 0.0F}, {clouds.phase.x, 0.0F}, clouds.phase.z}};
    const float jitter = metal::fract(clouds.jitter + sample_sequence(pixel, 0U, clouds.seed)(0U).square.x);
    const auto path = shell.path(view.origin, view.direction, clouds.density > 0.0F ? metal::min(shading::surface_distance(clouds.view, view, surfaces, pixel), clouds.reach) : 0.0F);
    const auto result = shading::seen(shell, view, path, {Steps<shader_cloud_most_steps>(clouds.steps).count, clouds.octaves, 1.0F, float(HALF_EPSILON)}, float2(jitter), shading::daylit(view, phase, clouds.octaves, light, shadow, shadow));
    output.write(float4(result.radiance, result.opacity()), pixel);
}

[[kernel]] void cloud_history(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> current [[texture(1)]],
    metal::texture2d<float> history [[texture(2)]],
    constant metal_accumulation& settings [[buffer(0)]],
    constant float2& offset [[buffer(1)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    const float2 moved = (shading::sample_position(pixel) / float2(texture_extent(current)) + offset) * float2(texture_extent(history));
    const auto agreement = [](const uint2) { return 1.0F; };
    output.write(shading::accumulated(settings, current, history, metal::texture2d<float>{}, pixel, moved, agreement).mean, pixel);
}

[[kernel]] void cloud_resolve(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], const metal::texture2d<float, metal::access::sample> cloud [[texture(1)]], const uint2 pixel [[thread_position_in_grid]]) {
    constexpr metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    output.write(cloud.sample(smooth, shading::sample_position(pixel) / float2(output.get_width(), output.get_height())), pixel);
}
