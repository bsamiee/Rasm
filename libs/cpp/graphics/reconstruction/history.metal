#include <metal_stdlib>

#include "graphics/shading/kernel.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/light/transport.h"
#include "history.h"

// --- [VALUES] --------------------------------------------------------------------------

constant bool motion_vectors_only [[function_constant(0)]];

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto stored_depth(const metal::texture2d<float, metal::access::read> depth, const int2 at, const int2 offset) -> float { return clamped(depth, at, offset).r; }

static inline auto stored_depth(const metal::depth2d<float, metal::access::read> depth, const int2 at, const int2 offset) -> float { return depth.read(edge_texels, at, offset); }

// --- [ENTRY_POINTS] --------------------------------------------------------------------

template <typename Depth>
[[kernel]] void accumulate_history(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> output_state [[texture(1)]],
    metal::texture2d<uint, metal::access::write> output_surface [[texture(2)]],
    metal::texture2d<float, metal::access::read> current [[texture(3)]],
    metal::texture2d<float, metal::access::read> motion [[texture(4)]],
    Depth depth [[texture(5)]],
    metal::texture2d<float, metal::access::read> normal [[texture(6)]],
    metal::texture2d<float> mean [[texture(7)]],
    metal::texture2d<float> state [[texture(8)]],
    metal::texture2d<uint> surface [[texture(9)]],
    constant History_parameters& parameters [[buffer(0)]]) {
    const uint2 id = grid_position();
    const metal_accumulation settings = parameters.accumulation;
    const metal_depth_coding meters = parameters.depth;
    const auto distance = [&](const int2 offset) { return meters(stored_depth(depth, int2(id), offset)); };
    const shading::Surface here{distance(int2(0)), metal::is_null_texture(normal) ? float4(0.0F) : normal.read(id)};
    const auto compatible = [&](const auto image) { return !metal::is_null_texture(image) && metal::all(texture_extent(image) == texture_extent(current)); };
    const bool retained = settings.half_life > 0.0F && compatible(mean) && compatible(surface) && (metal::is_null_texture(state) || compatible(state));
    const auto movement = [&] {
        const float4 value = motion.read(id);
        const bool vectors = is_function_constant_defined(motion_vectors_only) && motion_vectors_only;
        return vectors ? float4(value.xy, 1.0F, 0.0F) : value;
    };
    const float4 moved = retained && !metal::is_null_texture(motion) ? movement() : float4(0.0F, 0.0F, 1.0F, 0.0F);
    const float2 before = shading::sample_position(id) + moved.xy;
    const bool covered = surface_depth(here.distance);
    const float previous = covered ? here.distance + moved.w : here.distance;
    const bool carries = retained && present(moved) && (!covered || surface_depth(previous));
    const float slope = carries && covered ? shading::Surface::rise(distance, here.distance) : 0.0F;
    const auto matches = shading::Surface{previous, here.normal}.matching(slope, settings);
    const auto agreement = [&](const uint2 at) { return matches(shading::Surface::from(surface.read(at).xy)); };
    const shading::History history = shading::accumulated(settings, current, mean, state, id, before, agreement, carries ? moved.z : 0.0F);
    output.write(history.mean, id);
    output_state.write(history.state(), id);
    output_surface.write(uint4(here.stored(), 0U, 0U), id);
}

INSTANTIATE_KERNEL("history_accumulate", accumulate_history, metal::texture2d<float, metal::access::read>);
INSTANTIATE_KERNEL("history_accumulate_depth", accumulate_history, metal::depth2d<float, metal::access::read>);

[[kernel]] void history_filter(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> output_state [[texture(1)]],
    metal::texture2d<float, metal::access::read> mean [[texture(2)]],
    metal::texture2d<float, metal::access::read> state [[texture(3)]],
    metal::texture2d<uint, metal::access::read> surface [[texture(4)]],
    constant History_filter& settings [[buffer(0)]]) {
    struct Neighbor {
        float4 level = float4(0.0F);
        float light = 0.0F;
        float samples = 0.0F;
        float share = 0.0F;
        float error = 0.0F;
    };

    const uint2 id = grid_position();
    const uint2 extent = texture_extent(mean);
    const metal_accumulation accumulation = settings.accumulation;
    const shading::History held = shading::History::from(mean.read(id), state.read(id).xyz);
    const shading::Surface here = shading::Surface::from(surface.read(id).xy);
    const auto distance = [&](const int2 offset) { return shading::Surface::from(clamped(surface, int2(id), offset).xy).distance; };
    const float slope = surface_depth(here.distance) ? float(settings.stride) * shading::Surface::rise(distance, here.distance) : 0.0F;
    const auto matches = here.matching(slope, accumulation);
    const auto measured = [](const float samples) { return metal::smoothstep(1.0F, 4.0F, samples); };
    const auto neighbor = [&](const uint tap) {
        const int2 offset = int2(tap % 3U, tap / 3U) - 1;
        const uint2 at = as_type<uint2>(int2(id) + offset * int(settings.stride));
        const uint2 tent = 2U - uint2(metal::abs(offset));
        const auto read = [&] {
            const shading::History other = shading::History::from(mean.read(at), state.read(at).xyz);
            const bool lit = other.samples > 0.0F && present(other.mean);
            const float share = 0.25F * float(tent.x * tent.y) * matches(shading::Surface::from(surface.read(at).xy));
            return lit ? Neighbor{other.mean, rec709_luma(other.mean.rgb), other.samples, share, measured(other.samples) * other.variance / other.samples} : Neighbor{};
        };
        return metal::all(at < extent) ? read() : Neighbor{};
    };
    const auto gathered = [&](const auto... tap) { return metal::array<Neighbor, 9>{{neighbor(tap)...}}; };
    const metal::array<Neighbor, 9> window = gathered(0U, 1U, 2U, 3U, 4U, 5U, 6U, 7U, 8U);
    const float3 moments = fold(Steps<9U>(), float3(0.0F), [&](const uint tap, const float3 sum) {
        const float light = window[tap].light;
        return sum + window[tap].share * float3(1.0F, light, light * light);
    });
    const float light = safe_div(moments.y, moments.x);
    const float scatter = metal::max(safe_div(moments.z, moments.x) - light * light, 0.0F);
    const float own = metal::max(held.samples, 1.0F);
    const float error = metal::mix(scatter, held.variance / own, measured(held.samples));
    const float borrows = 1.0F - metal::smoothstep(0.5F * settings.settled, settings.settled, held.samples);
    const bool lit = window[4].samples > 0.0F;

    struct Shared {
        float4 level = float4(0.0F);
        float weight = 0.0F;
        float squared = 0.0F;
    };

    const Shared shared = fold(Steps<9U>(), Shared{}, [&](const uint tap, const Shared sum) {
        const Neighbor other = window[tap];
        const float noise = metal::max(accumulation.certainty * metal::sqrt(error + other.error + FLT_MIN), FLT_MIN);
        const float alike = lit ? 1.0F - metal::smoothstep(0.5F, 1.0F, metal::abs(other.light - window[4].light) / noise) : 1.0F;
        const float share = tap == 4U ? 1.0F : borrows * other.share * alike;
        return Shared{sum.level + (share * other.samples) * other.level, sum.weight + share * other.samples, sum.squared + share * share * other.samples};
    });
    const bool found = shared.weight > 0.0F;
    output.write(found ? shared.level / shared.weight : held.mean, id);
    output_state.write(found ? float4(shared.weight * shared.weight / shared.squared, held.drift, metal::sqrt(error * own), 0.0F) : held.state(), id);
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
    const metal_camera_parameters previous = settings.previous;
    const Ray sight = world_ray(settings.current, shading::sample_position(id.xy) * extent_of(settings.current.lens) / size.xy);
    const float current_distance = settings.reach * shading::step_edge(float(id.z + 1U) / size.z, settings.growth);
    const float3 world = sight.origin + sight.direction * current_distance;
    const Projected seen = camera_pixel(previous, float4(world, 1.0F));
    const float previous_distance = previous.lens.kind == metal_projection_code_orthographic ? seen.depth : metal::distance(world, transform(previous.view_to_world)[3].xyz);
    const float2 window_point = seen.point / extent_of(previous.lens);
    const float4 profile(settings.reach, settings.growth, settings.previous_reach, settings.previous_growth);
    const bool retained = settings.accumulation.half_life > 0.0F && !metal::is_null_texture(mean) && !metal::is_null_texture(state) && metal::all(extent(mean) == extent(state));
    const bool inside = retained && present(profile) && metal::all(profile > 0.0F) && seen.depth > 0.0F && previous_distance > 0.0F && previous_distance <= settings.previous_reach
                        && metal::all(window_point >= 0.0F && window_point < 1.0F);
    const auto reproject_history = [&] {
        const float3 previous_size = float3(extent(mean));
        const float slice = shading::step_edge(previous_distance / settings.previous_reach, 1.0F / settings.previous_growth);
        const float3 place(window_point, slice - 0.5F / previous_size.z);
        const auto level = [&](const auto... corner) {
            const auto at = [&](const uint tap) { return rec709_luma(mean.sample(linear, place + float3((float2(tap & 1U, tap >> 1U) - 0.5F) / previous_size.xy, 0.0F)).rgb); };
            return (... + at(corner)) * 0.25F;
        };
        return shading::Reprojected_history{shading::History::from(mean.sample(linear, place), state.sample(linear, place).xyz), level(0U, 1U, 2U, 3U)};
    };
    const auto window = [&](const auto... tap) { return metal::array<float4, 9>{{current.read(edge_texels, int3(id), int3(tap % 3 - 1, tap / 3 - 1, 0))...}}; };
    const auto [prior, blurred] = inside ? reproject_history() : shading::Reprojected_history{};
    const shading::History history = shading::accumulated(settings.accumulation, window(0, 1, 2, 3, 4, 5, 6, 7, 8), prior, blurred);
    output.write(history.mean, id);
    output_state.write(history.state(), id);
}
