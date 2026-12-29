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

// --- [VALUES] --------------------------------------------------------------------------

constant bool objects_stated [[function_constant(reconstruction_frame_motion_constant_objects)]];

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto reflectance(const float3 share) -> float4 {
    constexpr float least = 0x1p-5F;
    return float4(metal::any(share > 0.0F) ? metal::max(share, least) : float3(1.0F), 1.0F);
}

static inline auto across_plane(const float3 point, const float3 place, const float3 axis) -> float3 { return point - (2.0F * metal::dot(axis, point - place)) * axis; }

static inline auto plane_depth(const shading_camera_pose& camera, const float2 pixel, const float3 place, const float3 axis) -> float {
    const Ray sight = world_ray(camera, pixel);
    const float3 apart = place - sight.origin;
    const float along = safe_div(metal::dot(axis, apart), metal::dot(axis, sight.direction), metal::length(apart));
    return camera_pixel(camera, float4(metal::fma(sight.direction, along, sight.origin), 1.0F)).depth;
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[host_name("reconstruction_frame_motion")]] [[kernel]] void frame_motion(metal::texture2d<float, metal::access::write> motion [[texture(0)]],
    metal::texture2d<float, metal::access::read> depth [[texture(1)]],
    metal::texture2d<uint, metal::access::read> identifiers [[texture(2), function_constant(objects_stated)]],
    metal::texture2d<float, metal::access::write> reactive [[texture(3)]],
    metal::texture2d<float, metal::access::read> normal [[texture(4)]],
    metal::texture2d<float, metal::access::read> roughness [[texture(5)]],
    metal::texture2d<float, metal::access::read> reflections [[texture(6)]],
    metal::texture2d<float, metal::access::read> changes [[texture(7)]],
    metal::texture2d<float, metal::access::read> diffuse [[texture(8)]],
    metal::texture2d<float, metal::access::read> specular [[texture(9)]],
    const constant reconstruction_frame_motion& record [[buffer(0)]],
    const device reconstruction_object_motion* const objects [[buffer(1), function_constant(objects_stated)]]) {
    const uint2 id = grid_position();
    const shading_camera_pose camera = record.current.camera;
    const shading_camera_pose earlier = record.previous;
    const shading_camera_depth meters = record.current.depth;
    const float2 steady = graphics::shading::sample_position(id) - float2(record.current.jitter);
    const float away = meters(depth.read(id).r);
    const bool surface = metal::isfinite(away);
    const bool near = surface || camera.lens.kind == shading_camera_projection_orthographic;
    const float3 toward = world_ray(camera, steady).direction;
    const float3 world = world_point(camera, steady, surface ? away : 1.0F);

    // --- [OBJECT]

    const bool objects_move = is_function_constant_defined(objects_stated) && objects_stated;
    const uint number = objects_move ? identifiers.read(id).r : 0U;
    const uint object = (objects_move ? partition_point(0U, record.objects, [&](const uint row) { return objects[row].first <= number; }) : 0U) - 1U;
    const bool moves = objects_move && object < record.objects && number - objects[object].first < objects[object].count;
    const metal::float4x4 carried = moves ? transform(objects[object].previous_from_current) : metal::float4x4(1.0F);
    const auto stood = [&](const float3 point) { return (carried * float4(point, 1.0F)).xyz; };
    const auto turned = [&](const float3 axis) {
        const metal::float3x3 facing(metal::cross(carried[1].xyz, carried[2].xyz), metal::cross(carried[2].xyz, carried[0].xyz), metal::cross(carried[0].xyz, carried[1].xyz));
        return safe_normalize(facing * axis);
    };

    // --- [REFLECTION]

    const bool reflects = surface && !metal::is_null_texture(reflections);
    const float rough = reflects ? metal::saturate(read_or(roughness, id, float4(0.0F)).r) : 1.0F;
    const float follows = (1.0F - rough) * (metal::sqrt(1.0F - rough) + rough);
    const auto strength = [&](const metal::texture2d<float, metal::access::read> albedo) { return metal::dot(read_or(albedo, id, float4(0.0F)).rgb, float3(1.0F)); };
    const bool mirrors = reflects && follows * strength(specular) >= strength(diffuse);
    const float3 axis = mirrors ? safe_normalize(read_or(normal, id, float4(0.0F)).xyz) : float3(0.0F);
    const auto bend = [&](const int2 step) {
        const float3 along = world_point(camera, steady + float2(step), metal::min(meters(clamped(depth, int2(id), step).r), depth_background_limit)) - world;
        const float3 side = safe_normalize(clamped(normal, int2(id), step).xyz);
        return safe_div(metal::dot(side - axis, along), metal::length_squared(along));
    };
    const auto flatter = [&](const int2 step) {
        const float2 sides(bend(step), bend(-step));
        return metal::abs(sides.y) < metal::abs(sides.x) ? sides.y : sides.x;
    };
    const auto image_distance = [&] {
        const float reach = reflections.read(id).r;
        const float curvature = metal::is_null_texture(normal) ? 0.0F : flatter(int2(1, 0)) + flatter(int2(0, 1));
        return follows * metal::clamp(safe_div(reach, 1.0F + curvature * reach, reach), -float(HALF_MAX), float(HALF_MAX));
    };
    const float3 image = mirrors ? world + image_distance() * toward : world;

    // --- [PLACES]

    const Projected now = camera_pixel(camera, near ? float4(image, 1.0F) : float4(toward, 0.0F));
    const float3 earlier_axis = mirrors && moves ? turned(axis) : axis;
    const float3 earlier_world = moves ? stood(world) : world;
    const float3 led = !moves ? image : mirrors ? across_plane(across_plane(image, world, axis), earlier_world, earlier_axis) : earlier_world;
    const Projected before = camera_pixel(earlier, near ? float4(led, 1.0F) : float4(toward, 0.0F));
    const float2 offset = before.point * (extent_of(camera.lens) / extent_of(earlier.lens)) - now.point;
    const bool found = present(offset) && (near || earlier.lens.kind != shading_camera_projection_orthographic);
    const auto receded = [&] { return mirrors ? plane_depth(earlier, before.point, earlier_world, earlier_axis) - plane_depth(camera, now.point, world, axis) : before.depth - now.depth; };
    const float kept = (1.0F - metal::saturate(moves ? objects[object].reactivity : 0.0F)) * (1.0F - metal::saturate(read_or(changes, id, float4(0.0F)).r));
    motion.write(found ? float4(offset, kept, surface ? receded() : 0.0F) : float4(0.0F), id);
    write_bound(reactive, float4(found && graphics::shading::inside_extent(steady + offset, texture_extent(motion)) ? 1.0F - kept : 1.0F), id);
}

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
    constant reconstruction_accumulation& settings [[buffer(0)]],
    constant shading_camera_depth& depth_coding [[buffer(1)]],
    constant shading_motion_field& field [[buffer(2)]]) {
    const uint2 id = grid_position();
    const float2 extent = float2(texture_extent(current));
    const shading_camera_depth meters = depth_coding;

    // --- [LIGHT]

    const auto cleared = [](const float4 light, const float4 apart, const float4 scattered, const float4 mirrored) {
        return float4(light.rgb - apart.rgb, light.a) / reflectance(scattered.rgb + mirrored.rgb);
    };
    const auto here = [&](const metal::texture2d<float, metal::access::read> plane) { return read_or(plane, id, float4(0.0F)); };
    const float4 center = current.read(id);
    const float4 reflection = here(reflected);
    const float4 scattered = here(diffuse);
    const float4 mirrored = here(specular);
    const auto around = [&](const metal::texture2d<float, metal::access::read> plane, const float4 middle)
                            __attribute__((always_inline)) { return metal::is_null_texture(plane) ? metal::array<float4, 9>{} : clamped_window(plane, int2(id), middle); };
    const auto window = [&]() __attribute__((always_inline)) {
        const auto light = clamped_window(current, int2(id), center);
        const auto apart = around(reflected, reflection);
        const auto diffuse_light = around(diffuse, scattered);
        const auto specular_light = around(specular, mirrored);
        return graphics::shading::Neighborhood<9U>{collected<9U>([&](const uint tap) { return cleared(light[tap], apart[tap], diffuse_light[tap], specular_light[tap]); })};
    };

    // --- [HISTORY]

    const graphics::shading::Surface shown{meters(depth.read(id).r), here(normal)};
    const auto matching = [](const auto first, const auto second) { return metal::all(texture_extent(first) == texture_extent(second)); };
    const bool retained =
        settings.half_life > 0.0F && !metal::is_null_texture(mean) && !metal::is_null_texture(surface) && matching(mean, surface) && (metal::is_null_texture(state) || matching(mean, state));
    const auto movement = [&] { return graphics::shading::Motion_reader::over(motion, field, extent)(graphics::shading::sample_position(id), field.span < 0.0F ? field.span : -settings.interval); };
    const auto [offset, confidence, recession] = retained ? movement() : graphics::shading::Motion{float2(0.0F), 0.0F, 0.0F};
    const bool covered = is_surface(shown.distance);
    const float previous = covered ? shown.distance + recession : shown.distance;
    const bool carries = confidence > 0.0F && (!covered || is_surface(previous));
    const float2 scale = retained ? float2(texture_extent(mean)) / extent : float2(1.0F);
    const float2 place = (graphics::shading::sample_position(id) + offset) * scale;
    const float2 lean = carries && covered ? graphics::shading::Surface::lean(depth, int2(id), [&](const float4 stored) { return meters(stored.r); }, shown.distance) : float2(0.0F);
    const auto matches = graphics::shading::Surface{previous, shown.normal}.matching(lean, settings);
    const auto agreement = [&](const uint2 texel) { return matches(graphics::shading::Surface::from(surface.read(texel).xy), (graphics::shading::sample_position(texel) - place) / scale); };
    const float4 level = cleared(center, reflection, scattered, mirrored);
    const graphics::shading::History history = graphics::shading::accumulated(settings, level, window, mean, state, place, agreement, carries ? confidence : 0.0F);
    output.write(history.mean, id);
    output_state.write(history.state(), id);
    write_bound(output_surface, uint4(shown.stored(), 0U, 0U), id);
}

[[kernel]] void history_filter(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> output_state [[texture(1)]],
    metal::texture2d<float, metal::access::read> mean [[texture(2)]],
    metal::texture2d<float, metal::access::read> state [[texture(3)]],
    metal::texture2d<uint, metal::access::read> surface [[texture(4)]],
    constant reconstruction_accumulation& accumulation [[buffer(0)]],
    constant float& settled [[buffer(1)]],
    constant uint& stride [[buffer(2)]]) {
    struct Neighbor {
        float4 level = float4(0.0F);
        float weight = 0.0F;
        float share = 0.0F;
        float error = 0.0F;
    };

    const uint2 id = grid_position();
    const uint2 extent = texture_extent(mean);
    const graphics::shading::History held = graphics::shading::History::from(mean.read(id), state.read(id).xyz);
    const float borrows = 1.0F - metal::smoothstep(0.5F * settled, settled, held.samples);
    const bool blends = held.samples < settled || (!metal::is_null_texture(output_state) && held.samples < 4.0F);
    const graphics::shading::Surface here = blends ? graphics::shading::Surface::from(surface.read(id).xy) : graphics::shading::Surface{1.0F, float4(0.0F)};
    const auto distance = [](const uint4 stored) { return graphics::shading::Surface::from(stored.xy).distance; };
    const auto matches = here.matching(blends && is_surface(here.distance) ? graphics::shading::Surface::lean(surface, int2(id), distance, here.distance) : float2(0.0F), accumulation);
    const auto measured = [](const float samples) { return metal::smoothstep(1.0F, 4.0F, samples); };
    const auto neighbor = [&](const uint tap) {
        const int2 step = graphics::shading::Neighborhood<9U>::offset(tap).xy;
        const int2 offset = step * int(stride);
        const uint2 at = as_type<uint2>(int2(id) + offset);
        const auto read = [&] {
            const graphics::shading::History other = tap == 4U ? held : graphics::shading::History::from(mean.read(at), state.read(at).xyz);
            const graphics::shading::Surface ground = tap == 4U ? here : graphics::shading::Surface::from(surface.read(at).xy);
            const int2 tent = 2 - int2(metal::abs(step));
            const float share = 0.25F * float(tent.x * tent.y) * matches(ground, float2(offset));
            const bool lit = other.samples > 0.0F && present(other.mean);
            return lit ? Neighbor{other.mean, metal::min(other.samples, settled), share, measured(other.samples) * other.variance / other.samples} : Neighbor{};
        };
        return tap == 4U || (blends && metal::all(at < extent)) ? read() : Neighbor{};
    };
    const metal::array<Neighbor, 9> window = collected<9U>(neighbor);
    const Neighbor own = window[4];
    const metal::float2x4 moments = fold(Steps<9U>(), metal::float2x4(0.0F), [&](const uint tap, const metal::float2x4 sum) {
        const float3 level = window[tap].level.rgb;
        return sum + metal::float2x4(float4(level, 1.0F), float4(graphics::shading::mean_square(level), 0.0F, 0.0F, 0.0F)) * window[tap].share;
    });
    const float scatter = metal::max(safe_div(moments[1].x, moments[0].w) - graphics::shading::mean_square(safe_div(moments[0].rgb, float3(moments[0].w))), 0.0F);
    const float samples = metal::max(held.samples, 1.0F);
    const float error = metal::mix(scatter, held.variance / samples, measured(held.samples));

    struct Shared {
        float4 level = float4(0.0F);
        float weight = 0.0F;
        float squared = 0.0F;
    };

    const Shared shared = fold(Steps<9U>(), Shared{}, [&](const uint tap, const Shared sum) {
        const Neighbor other = window[tap];
        const float noise = metal::max(accumulation.certainty * metal::sqrt(error + other.error + FLT_MIN), FLT_MIN);
        const float apart = metal::sqrt(graphics::shading::mean_square(other.level.rgb - own.level.rgb));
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
    const float4 surface = light.read(id) * reflectance(here(diffuse).rgb + here(specular).rgb);
    output.write(float4(surface.rgb + here(reflected).rgb * reflectance(here(mirroring).rgb).rgb, surface.a), id);
}

[[kernel]] void reconstruction_refine(metal::texture2d<float, metal::access::write> picture [[texture(0)]],
    metal::texture2d<uint, metal::access::write> gathered [[texture(1)]],
    metal::texture2d<float> moving [[texture(2)]],
    metal::texture2d<float, metal::access::read> light [[texture(3)]],
    metal::texture2d<uint, metal::access::read> before [[texture(4)]],
    constant reconstruction_refinement& settings [[buffer(0)]]) {
    constexpr float most_samples = 65535.0F;
    const uint2 at = grid_position();
    const uint2 id = at - uint2(settings.part.x, settings.part.y);
    const float2 extent(float(settings.part.width), float(settings.part.height));
    const float4 cleaned = moving.sample(edge_linear, graphics::shading::sample_position(id) * float2(texture_extent(moving)) / extent);
    const auto own = [&] {
        const float2 drawn = float2(texture_extent(light));
        const float2 pitch = drawn / extent;
        const float2 first = metal::fma(float2(id), pitch, float2(settings.jitter) - 0.5F);
        const float2 texel = metal::ceil(first);
        const bool falls = metal::all(texel < first + pitch && texel >= 0.0F && texel < drawn);
        const float4 level = falls ? light.read(uint2(texel)) : float4(NAN);
        const uint4 stored = settings.frame == 0U || metal::is_null_texture(before) ? uint4(0U) : before.read(id);
        const float4 mean(as_type<float3>(uint3(stored.xyz)), float(stored.w >> 16U) / most_samples);
        const float held = float(stored.w & 0xFFFFU);
        const float total = present(level) ? metal::min(held + settings.samples, most_samples) : held;
        const float4 next = present(level) ? metal::mix(mean, level, metal::min(settings.samples / total, 1.0F)) : mean;
        gathered.write(uint4(as_type<uint3>(float3(next.rgb)), (uint(metal::rint(metal::saturate(next.a) * most_samples)) << 16U) | uint(total)), id);
        return metal::mix(cleaned, next, metal::saturate(total / settings.settled));
    };
    picture.write(metal::is_null_texture(light) ? cleaned : own(), at);
}

[[kernel]] void froxels_accumulate(metal::texture3d<float, metal::access::write> output [[texture(0)]],
    metal::texture3d<float, metal::access::write> output_state [[texture(1)]],
    metal::texture3d<float, metal::access::read> current [[texture(2)]],
    metal::texture3d<float> mean [[texture(3)]],
    metal::texture3d<float> state [[texture(4)]],
    constant reconstruction_froxel_history& settings [[buffer(0)]]) {
    const uint3 id = grid_index();
    const auto extent = [](const auto volume) { return uint3(texture_extent(volume), volume.get_depth()); };
    const float3 size = float3(extent(current));
    const reconstruction_froxel_grid now = settings.current;
    const reconstruction_froxel_grid before = settings.previous;
    const Ray sight = world_ray(now.camera, graphics::shading::sample_position(id.xy) * extent_of(now.camera.lens) / size.xy);
    const float3 world = sight.origin + sight.direction * (now.reach * graphics::shading::step_edge(float(id.z + 1U) / size.z, now.growth));
    const Projected seen = camera_pixel(before.camera, float4(world, 1.0F));
    const bool parallel = before.camera.lens.kind == shading_camera_projection_orthographic;
    const float share = (parallel ? seen.depth : metal::distance(world, transform(before.camera.view_to_world)[3].xyz)) / before.reach;
    const float2 window_point = seen.point / extent_of(before.camera.lens);
    const float4 profile(now.reach, now.growth, before.reach, before.growth);
    const bool retained = settings.accumulation.half_life > 0.0F && !metal::is_null_texture(mean) && !metal::is_null_texture(state) && metal::all(extent(mean) == extent(state));
    const bool inside =
        retained && present(profile) && metal::all(profile > 0.0F) && seen.depth > 0.0F && share > 0.0F && share < 1.0F + 0.5F / size.z && metal::all(window_point >= 0.0F && window_point < 1.0F);
    const auto held = [&] {
        const float3 texel = 1.0F / float3(extent(mean));
        const float3 place(window_point, graphics::shading::step_edge(share, 1.0F / before.growth) - 0.5F * texel.z);
        const float3 corners = fold(
            Steps<8U>(), float3(0.0F), [&](const uint tap, const float3 sum) { return sum + mean.sample(unit_linear, place + (float3(uint3(tap, tap >> 1U, tap >> 2U) & 1U) - 0.5F) * texel).rgb; });
        return graphics::shading::Reprojected_history{
            graphics::shading::History::from(mean.sample(unit_linear, place), state.sample(unit_linear, place).xyz), graphics::shading::History::from(float4(corners / 8.0F, 1.0F), float3(0.0F))
        };
    };
    const graphics::shading::Neighborhood<27U> window{collected<27U>([&](const uint tap) { return current.read(edge_texels, int3(id), graphics::shading::Neighborhood<27U>::offset(tap)); })};
    const graphics::shading::History history = graphics::shading::accumulated(settings.accumulation, window, inside ? held() : graphics::shading::Reprojected_history{});
    output.write(history.mean, id);
    output_state.write(history.state(), id);
}
