#include "graphics/shading/camera.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "lighting.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float blind_shade = 0.45F;
constexpr constant float rim_start = 0.5F;
constexpr constant float rim_falloff = 1.4F;
constexpr constant float slope_reference_side = 96.0F;
constexpr constant float steepest_shading = 0.35F;
constexpr constant float outline_softness = 1.0F / 12.0F;
constexpr constant float facing_lobe = 60.0F;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [MEASUREMENTS]

[[kernel]] void lighting_levels(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> source [[texture(1)]], constant Lighting_levels& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 color = source.read(position);
    const float level = metal::max(metal::dot(color.rgb, float3(parameters.weights)), parameters.floor);
    output.write(color.a > 0.0F && present(color) && metal::isfinite(level) ? float4(level, level, 0.0F, 1.0F) : float4(0.0F, parameters.floor, 0.0F, 0.0F), position);
}

[[kernel]] void lighting_gradients(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> levels [[texture(1)]],
    metal::texture2d<float, metal::access::read> across [[texture(2)]],
    metal::texture2d<float, metal::access::read> down [[texture(3)]],
    constant Lighting_gradients& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const metal::float2x4 slopes(across.read(position), down.read(position));
    const float2 gradient(slopes[0].y, slopes[1].y);
    const float magnitude = metal::length(gradient);
    const float3 moment = parameters.steepest != 0U ? float3(metal::max(metal::abs(gradient.x), metal::abs(gradient.y))) : magnitude * float3(gradient, magnitude);
    const float covered = slopes[0].a == 0.0F && slopes[1].a == 0.0F ? levels.read(position).a : 0.0F;
    output.write(covered > 0.0F && present(moment) ? covered * float4(moment, 1.0F) : float4(0.0F), position);
}

[[kernel]] void lighting_band(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> sample [[texture(1)]],
    metal::texture2d<float, metal::access::read> levels [[texture(2)]],
    metal::texture2d<float, metal::access::read> ranks [[texture(3)]],
    constant Lighting_band& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 level = levels.read(position);
    const float2 band = metal::max(float2(ranks.read(uint2(uint(parameters.low), 0U)).x, ranks.read(uint2(uint(parameters.high), 0U)).x), parameters.floor);
    const bool banded = level.a > 0.0F && level.y >= band.x && level.y <= band.y;
    const float weight = banded ? metal::select(1.0F, level.y - band.x, parameters.excess != 0U) : 0.0F;
    const auto summed = [&] { return parameters.centroid != 0U ? float3(shading::clip_to_ndc(shading::sample_position(position), float2(texture_extent(output))), 0.0F) : sample.read(position).rgb; };
    output.write(weight > 0.0F ? weight * float4(summed(), 1.0F) : float4(0.0F), position);
}

// --- [LIGHT_OF_A_PICTURE]

[[kernel]] void imaging_light_slopes(
    metal::texture2d<float, metal::access::write> slopes [[texture(0)]], metal::texture2d<float, metal::access::read> lit [[texture(1)]], constant imaging_lighting& settings [[buffer(0)]]) {
    const uint2 position = grid_position();
    const uint2 extent = texture_extent(lit);

    struct Place {
        float3 substance;
        float stops;
        bool covered;
    };

    const auto beside = [&](const int2 offset) {
        const float4 color = clamped(lit, int2(position), offset);
        return Place{substance(unpremultiply(color).rgb), settings.light.stops(color), color.a > 0.0F};
    };
    const Place left = beside(int2(-1, 0));
    const Place right = beside(int2(1, 0));
    const Place above = beside(int2(0, -1));
    const Place below = beside(int2(0, 1));
    const float2 rise = 0.5F * float(metal::max(extent.x, extent.y)) / slope_reference_side * float2(right.stops - left.stops, above.stops - below.stops);
    const float steepness = metal::length(rise);
    const bool within = metal::all(position > 0U && position + 1U < extent) && left.covered && right.covered && above.covered && below.covered;
    const float alike = metal::min(same_substance(left.substance, right.substance, settings.likeness), same_substance(above.substance, below.substance, settings.likeness));
    const float shaded = metal::exp(-0.5F * steepness * steepness / (steepest_shading * steepest_shading));
    slopes.write(within ? float4(rise, alike * steepness, alike * shaded) : float4(0.0F), position);
}

[[kernel]] void imaging_light_normals(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float, metal::access::read> subject [[texture(2)]],
    metal::texture2d<float, metal::access::read> normals [[texture(3)]],
    metal::texture2d<float, metal::access::read> depth [[texture(4)]],
    constant imaging_lighting& settings [[buffer(0)]]) {
    const uint2 position = grid_position();
    const uint2 extent = texture_extent(output);
    const float2 uv = shading::sample_position(position) / float2(extent);
    const shading_camera_view view = settings.view;
    const metal::float4x4 axes = transform(view.camera.view_to_world);
    const bool turned = metal::length_squared(axes[0].xyz) > 0.0F;
    const auto toward = [&](const float3 way) { return turned ? float3(metal::dot(axes[0].xyz, way), metal::dot(axes[1].xyz, way), metal::dot(axes[2].xyz, way)) : way; };
    const auto placed = [&](const uint2 size) { return metal::min(uint2(uv * float2(size)), size - 1U); };
    const auto stated = [&] { return toward(sampled_normal(normals, placed(texture_extent(normals)))); };
    const auto found = [&] {
        const uint2 size = texture_extent(depth);
        const uint2 at = placed(size);
        const float3 facing = -world_ray(view.camera, shading::sample_position(at) - float2(view.jitter)).direction;
        return toward(depth_normal([&](const uint2 pixel) { return view.depth(depth.read(pixel).r); }, view, at, size, facing));
    };
    const auto rounded = [&] {
        constexpr uint side = 15U;
        const float softness = outline_softness * float(metal::max(extent.x, extent.y));
        const float3 sum = fold(Steps<side * side>(), float3(0.0F), [&](const uint tap, const float3 held) {
            const float2 step = (float2(tap % side, tap / side) - 7.0F) / 3.0F;
            const float share = clamped(subject, int2(position), int2(metal::rint(softness * step))).r;
            return held + metal::exp(-0.5F * metal::length_squared(step)) * float3(share * step, 1.0F);
        });
        const float2 lean = metal::sqrt(2.0F * M_PI_F) * float2(-sum.x, sum.y) / sum.z;
        const float2 kept = lean * metal::min(safe_div(1.0F, metal::length(lean), 1.0F), 1.0F);
        return float3(kept, metal::sqrt(metal::saturate(1.0F - metal::length_squared(kept))));
    };
    const float3 way = !metal::is_null_texture(normals) ? stated() : !metal::is_null_texture(depth) ? found() : rounded();
    const float3 normal = way.z < 0.0F ? -way : way;
    const float share = (picture.read(position).a > 0.0F ? 1.0F : 0.0F) * (metal::is_null_texture(subject) ? 1.0F : metal::saturate(subject.read(position).r));
    output.write(present(normal) && metal::length_squared(normal) > 0.0F ? float4(normal, share * (1.001F - normal.z * normal.z)) : float4(0.0F), position);
}

[[kernel]] void imaging_light_facings(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float, metal::access::read> normals [[texture(2)]]) {
    const uint2 position = grid_position();
    const uint2 extent = texture_extent(picture);
    const float2 place = shading::clip_to_ndc(shading::sample_position(position), float2(texture_extent(output)));
    const float squared = metal::length_squared(place);
    const float3 way = float3(2.0F * place, 1.0F - squared) / (1.0F + squared);
    const Steps<uint(imaging_light_longest_side) * uint(imaging_light_longest_side)> pixels(extent.x * extent.y);
    const auto gathered = [&] {
        const float4 sum = fold(pixels, float4(0.0F), [&](const uint index, const float4 held) {
            const uint2 at(index % extent.x, index / extent.x);
            const float4 facing = normals.read(at);
            const float share = facing.w * metal::exp(facing_lobe * (metal::dot(facing.xyz, way) - 1.0F));
            return share > 0.0F ? held + share * float4(unpremultiply(picture.read(at)).rgb, 1.0F) : held;
        });
        return sum.a > 1e-6F * float(pixels.count) ? float4(sum.rgb / sum.a, sum.a / float(pixels.count)) : float4(0.0F);
    };
    output.write(squared <= 1.0F ? gathered() : float4(0.0F), position);
}

// --- [SCENES]

[[kernel]] void reference_scene(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> highlights [[texture(1)]], constant Reference_scene& scene [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 point = shading::clip_to_ndc(shading::sample_position(position), float2(texture_extent(output)));
    const float squared = metal::length_squared(point);
    const float3 ambient = (scene.level + 0.5F * metal::max(metal::dot(point + 1.0F, float2(scene.gradient)), 0.0F)) * float3(scene.tint);
    const float3 light = fold(Steps<uint(reference_scene_lights)>(highlights.get_width() / 2U), ambient, [&](const uint index, const float3 held) {
        const float4 shape = highlights.read(uint2(2U * index, 0U));
        return held + shape.w * metal::fast::exp(-metal::distance_squared(point, shape.xy) * shape.z) * highlights.read(uint2(2U * index + 1U, 0U)).rgb;
    });
    const float phase = metal::fract(0.5F * point.y * scene.blinds);
    const float shade = scene.blinds > 0.0F && (phase >= 0.5F || phase <= 0.0F) ? blind_shade : 1.0F;
    const float rim = scene.rim * metal::fast::powr(metal::max(metal::fast::sqrt(squared) - rim_start, 0.0F), rim_falloff);
    output.write(float4((light * shade + rim) * (1.0F - metal::min(squared, 1.0F) * scene.vignette), 1.0F), position);
}
