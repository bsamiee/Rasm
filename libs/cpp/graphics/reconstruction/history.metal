#include <metal_stdlib>

#include "accumulation.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/light/transport.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "history.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto reflectance(const float4 scattered, const float4 mirrored) -> float4 {
    constexpr float least = 0x1p-5F;
    const float3 share = scattered.rgb + mirrored.rgb;
    return float4(metal::any(share > 0.0F) ? metal::max(share, least) : float3(1.0F), 1.0F);
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void history_accumulate(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> output_state [[texture(1)]],
    metal::texture2d<uint, metal::access::write> output_surface [[texture(2)]],
    metal::texture2d<float, metal::access::read> current [[texture(3)]],
    metal::texture2d<float> motion [[texture(4)]],
    metal::texture2d<float, metal::access::read> depth [[texture(5)]],
    metal::texture2d<float, metal::access::read> normal [[texture(6)]],
    metal::texture2d<float> mean [[texture(7)]],
    metal::texture2d<float> state [[texture(8)]],
    metal::texture2d<uint> surface [[texture(9)]],
    metal::texture2d<float, metal::access::read> diffuse [[texture(10)]],
    metal::texture2d<float, metal::access::read> specular [[texture(11)]],
    metal::texture2d<float, metal::access::read> reflected [[texture(12)]],
    constant History_parameters& parameters [[buffer(0)]]) {
    const uint2 id = grid_position();
    const float2 extent = float2(texture_extent(current));
    const metal_accumulation settings = parameters.accumulation;
    const metal_depth_coding meters = parameters.depth;
    const motion_field field = parameters.motion;

    // --- [LIGHT]

    const auto cleared = [](const float4 light, const float4 apart, const float4 scattered, const float4 mirrored) {
        return float4(light.rgb - apart.rgb, light.a) / reflectance(scattered, mirrored);
    };
    const auto here = [&](const metal::texture2d<float, metal::access::read> plane) { return read_or(plane, id, float4(0.0F)); };
    const auto around = [&](const metal::texture2d<float, metal::access::read> plane) {
        return metal::is_null_texture(plane) ? metal::array<float4, 9>{} : clamped_window(plane, int2(id), plane.read(id));
    };
    const auto window = [&] {
        const auto light = around(current);
        const auto apart = around(reflected);
        const auto scattered = around(diffuse);
        const auto mirrored = around(specular);
        return shading::Neighborhood<9U>{collected<9U>([&](const uint tap) { return cleared(light[tap], apart[tap], scattered[tap], mirrored[tap]); })};
    };

    // --- [HISTORY]

    const auto distance = [&](const int2 offset) { return meters(clamped(depth, int2(id), offset).r); };
    const shading::Surface shown{distance(int2(0)), here(normal)};
    const auto matching = [](const auto first, const auto second) { return metal::all(texture_extent(first) == texture_extent(second)); };
    const bool retained =
        settings.half_life > 0.0F && !metal::is_null_texture(mean) && !metal::is_null_texture(surface) && matching(mean, surface) && (metal::is_null_texture(state) || matching(mean, state));
    const auto movement = [&] { return shading::Motion_reader::over(motion, field, extent)(shading::sample_position(id), field.span < 0.0F ? field.span : -settings.interval); };
    const auto [offset, confidence, recession] = retained ? movement() : shading::Motion{float2(0.0F), 0.0F, 0.0F};
    const bool covered = surface_depth(shown.distance);
    const float previous = covered ? shown.distance + recession : shown.distance;
    const bool carries = confidence > 0.0F && (!covered || surface_depth(previous));
    const float2 scale = retained ? float2(texture_extent(mean)) / extent : float2(1.0F);
    const float2 place = (shading::sample_position(id) + offset) * scale;
    const float2 lean = carries && covered ? shading::Surface::lean(distance, shown.distance) : float2(0.0F);
    const auto matches = shading::Surface{previous, shown.normal}.matching(lean, settings);
    const auto agreement = [&](const uint2 texel) { return matches(shading::Surface::from(surface.read(texel).xy), (shading::sample_position(texel) - place) / scale); };
    const float4 center = cleared(current.read(id), here(reflected), here(diffuse), here(specular));
    const shading::History history = shading::accumulated(settings, center, window, mean, state, place, agreement, carries ? confidence : 0.0F);
    output.write(history.mean, id);
    output_state.write(history.state(), id);
    write_bound(output_surface, uint4(shown.stored(), 0U, 0U), id);
}

[[kernel]] void history_filter(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> output_state [[texture(1)]],
    metal::texture2d<float, metal::access::read> mean [[texture(2)]],
    metal::texture2d<float, metal::access::read> state [[texture(3)]],
    metal::texture2d<uint, metal::access::read> surface [[texture(4)]],
    constant History_filter& settings [[buffer(0)]]) {
    struct Neighbor {
        float4 level = float4(0.0F);
        float weight = 0.0F;
        float share = 0.0F;
        float error = 0.0F;
    };

    const uint2 id = grid_position();
    const uint2 extent = texture_extent(mean);
    const metal_accumulation accumulation = settings.accumulation;
    const shading::History held = shading::History::from(mean.read(id), state.read(id).xyz);
    const shading::Surface here = shading::Surface::from(surface.read(id).xy);
    const auto distance = [&](const int2 offset) { return shading::Surface::from(clamped(surface, int2(id), offset).xy).distance; };
    const auto matches = here.matching(surface_depth(here.distance) ? shading::Surface::lean(distance, here.distance) : float2(0.0F), accumulation);
    const auto measured = [](const float samples) { return metal::smoothstep(1.0F, 4.0F, samples); };
    const auto neighbor = [&](const uint tap) {
        const int2 step = shading::Neighborhood<9U>::offset(tap).xy;
        const int2 offset = step * int(settings.stride);
        const uint2 at = as_type<uint2>(int2(id) + offset);
        const int2 tent = 2 - int2(metal::abs(step));
        const auto read = [&] {
            const shading::History other = shading::History::from(mean.read(at), state.read(at).xyz);
            const float share = 0.25F * float(tent.x * tent.y) * matches(shading::Surface::from(surface.read(at).xy), float2(offset));
            const bool lit = other.samples > 0.0F && present(other.mean);
            return lit ? Neighbor{other.mean, metal::min(other.samples, settings.settled), share, measured(other.samples) * other.variance / other.samples} : Neighbor{};
        };
        return metal::all(at < extent) ? read() : Neighbor{};
    };
    const metal::array<Neighbor, 9> window = collected<9U>(neighbor);
    const Neighbor own = window[4];
    const metal::float2x4 moments = fold(Steps<9U>(), metal::float2x4(0.0F), [&](const uint tap, const metal::float2x4 sum) {
        const float3 level = window[tap].level.rgb;
        return sum + metal::float2x4(float4(level, 1.0F), float4(shading::mean_square(level), 0.0F, 0.0F, 0.0F)) * window[tap].share;
    });
    const float scatter = metal::max(safe_div(moments[1].x, moments[0].w) - shading::mean_square(safe_div(moments[0].rgb, float3(moments[0].w))), 0.0F);
    const float samples = metal::max(held.samples, 1.0F);
    const float error = metal::mix(scatter, held.variance / samples, measured(held.samples));
    const float borrows = 1.0F - metal::smoothstep(0.5F * settings.settled, settings.settled, held.samples);

    struct Shared {
        float4 level = float4(0.0F);
        float weight = 0.0F;
        float squared = 0.0F;
    };

    const Shared shared = fold(Steps<9U>(), Shared{}, [&](const uint tap, const Shared sum) {
        const Neighbor other = window[tap];
        const float noise = metal::max(accumulation.certainty * metal::sqrt(error + other.error + FLT_MIN), FLT_MIN);
        const float apart = metal::sqrt(shading::mean_square(other.level.rgb - own.level.rgb));
        const float alike = own.weight > 0.0F ? 1.0F - metal::smoothstep(0.5F, 1.0F, apart / noise) : 1.0F;
        const float share = tap == 4U ? 1.0F : borrows * other.share * alike;
        return Shared{sum.level + (share * other.weight) * other.level, sum.weight + share * other.weight, sum.squared + share * share * other.weight};
    });
    const bool found = shared.weight > 0.0F;
    const float gathered = metal::min(metal::max(safe_div(shared.weight * shared.weight, shared.squared), held.samples), float(HALF_MAX));
    output.write(found ? shared.level / shared.weight : held.mean, id);
    write_bound(output_state, found ? float4(gathered, held.drift, metal::sqrt(error * samples), 0.0F) : held.state(), id);
}

[[kernel]] void history_compose(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> light [[texture(1)]],
    metal::texture2d<float, metal::access::read> diffuse [[texture(2)]],
    metal::texture2d<float, metal::access::read> specular [[texture(3)]],
    metal::texture2d<float, metal::access::read> reflected [[texture(4)]],
    metal::texture2d<float, metal::access::read> mirroring [[texture(5)]]) {
    const uint2 id = grid_position();
    const auto here = [&](const metal::texture2d<float, metal::access::read> plane) { return read_or(plane, id, float4(0.0F)); };
    const float4 surface = light.read(id) * reflectance(here(diffuse), here(specular));
    output.write(float4(surface.rgb + here(reflected).rgb * reflectance(float4(0.0F), here(mirroring)).rgb, surface.a), id);
}

[[kernel]] void froxels_accumulate(metal::texture3d<float, metal::access::write> output [[texture(0)]],
    metal::texture3d<float, metal::access::write> output_state [[texture(1)]],
    metal::texture3d<float, metal::access::read> current [[texture(2)]],
    metal::texture3d<float> mean [[texture(3)]],
    metal::texture3d<float> state [[texture(4)]],
    constant Froxel_history& settings [[buffer(0)]]) {
    const uint3 id = grid_index();
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const auto extent = [](const auto volume) { return uint3(texture_extent(volume), volume.get_depth()); };
    const float3 size = float3(extent(current));
    const Froxel_grid now = settings.current;
    const Froxel_grid before = settings.previous;
    const Ray sight = world_ray(now.camera, shading::sample_position(id.xy) * extent_of(now.camera.lens) / size.xy);
    const float3 world = sight.origin + sight.direction * (now.reach * shading::step_edge(float(id.z + 1U) / size.z, now.growth));
    const Projected seen = camera_pixel(before.camera, float4(world, 1.0F));
    const bool parallel = before.camera.lens.kind == metal_projection_code_orthographic;
    const float share = (parallel ? seen.depth : metal::distance(world, transform(before.camera.view_to_world)[3].xyz)) / before.reach;
    const float2 window_point = seen.point / extent_of(before.camera.lens);
    const float4 profile(now.reach, now.growth, before.reach, before.growth);
    const bool retained = settings.accumulation.half_life > 0.0F && !metal::is_null_texture(mean) && !metal::is_null_texture(state) && metal::all(extent(mean) == extent(state));
    const bool inside =
        retained && present(profile) && metal::all(profile > 0.0F) && seen.depth > 0.0F && share > 0.0F && share < 1.0F + 0.5F / size.z && metal::all(window_point >= 0.0F && window_point < 1.0F);
    const auto held = [&] {
        const float3 texel = 1.0F / float3(extent(mean));
        const float3 place(window_point, shading::step_edge(share, 1.0F / before.growth) - 0.5F * texel.z);
        const float3 corners =
            fold(Steps<8U>(), float3(0.0F), [&](const uint tap, const float3 sum) { return sum + mean.sample(linear, place + (float3(uint3(tap, tap >> 1U, tap >> 2U) & 1U) - 0.5F) * texel).rgb; });
        return shading::Reprojected_history{shading::History::from(mean.sample(linear, place), state.sample(linear, place).xyz), shading::History::from(float4(corners / 8.0F, 1.0F), float3(0.0F))};
    };
    const shading::Neighborhood<27U> window{collected<27U>([&](const uint tap) { return current.read(edge_texels, int3(id), shading::Neighborhood<27U>::offset(tap)); })};
    const shading::History history = shading::accumulated(settings.accumulation, window, inside ? held() : shading::Reprojected_history{});
    output.write(history.mean, id);
    output_state.write(history.state(), id);
}
